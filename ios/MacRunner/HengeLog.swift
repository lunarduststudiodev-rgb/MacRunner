// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Darwin
import UIKit
import os

/// Everything Henge knows, in one chronological file.
///
/// The problem this solves: QEMU and Henge's own C code write diagnostics with
/// `fprintf(stderr, ...)`, and on iOS stderr goes nowhere a user can reach. So
/// before anything else runs, stdout and stderr are redirected into a pipe that a
/// reader thread drains, writing every line to three places at once:
///
///   * `Documents/idream.log`, retrievable over the Files app or the share sheet
///   * `os_log`, so Console.app shows it live with the device attached
///   * an in-memory ring buffer the app can display without leaving the device
///
/// Because QEMU's output and Henge's Swift logging both land in the same stream,
/// the ordering between "the JIT region was allocated" and "QEMU started
/// translating" is preserved, which is exactly the ordering that matters when
/// something goes wrong.
enum HengeLog {
    private static let osLog = Logger(subsystem: "com.henge.app", category: "henge")

    /// Exposed because a C signal handler closure cannot capture context.
    fileprivate static var rawLogFD: Int32 { logFD }
    private static var logFD: Int32 = -1
    fileprivate static var pipeReadFD: Int32 = -1

    /// Scratch space for the crash handler, taken before it is needed.
    /// Nothing inside a signal handler may allocate.
    fileprivate static let crashBuf =
        UnsafeMutableRawPointer.allocate(byteCount: 8192, alignment: 16)

    /// Frame pointers for the crash backtrace, taken before they are needed.
    fileprivate static let crashFrames =
        UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 64)
    private static var pipeWriteFD: Int32 = -1
    /// HV_LOG_CONSOLE: a copy of the original stderr, so `devicectl device process launch --console` (and Xcode's
    /// console) can follow the log live. `colorprobe` (any text) mirrors only lines containing it; `all` mirrors everything.
    private static var consoleFD: Int32 = -1
    private static var consoleFilter: String?
    private static var started = false
    private static let writeLock = NSLock()
    private static let startTime = Date()

    /// Recent lines, for the in-app viewer. Bounded so a long session cannot grow
    /// without limit.
    private static var nativeTail: NativeLogTail?
    private static var ring = RecentLogLines(capacity: 4000)
    private static let ringLock = NSLock()

    static var logFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("idream.log")
    }

    static func recentLines(_ n: Int = 400) -> [String] {
        ringLock.lock(); defer { ringLock.unlock() }
        return ring.suffix(n)
    }

    // MARK: - Startup

    static func start() {
        guard !started else { return }
        started = true

        // A write to a pipe whose read end has closed raises SIGPIPE, and the
        // default action for SIGPIPE is to terminate the process. Since stdout and
        // stderr are about to become that pipe, ignore it outright -- a logging
        // failure must never be able to kill the app it is trying to diagnose.
        signal(SIGPIPE, SIG_IGN)

        // Fresh file each launch. StikDebug relaunches us after attaching, so the
        // run that matters is always the most recent one; keeping the previous
        // run's noise would make the log harder to read, not easier.
        // ...but the previous run is kept as idream-prev.log, because when a game took Henge down with it, that run's log is
        // the crash report (CrashReport.swift).
        let url = logFileURL
        let prev = url.deletingLastPathComponent().appendingPathComponent("idream-prev.log")
        try? FileManager.default.removeItem(at: prev)
        try? FileManager.default.moveItem(at: url, to: prev)
        logFD = open(url.path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)

        redirectStdio()
        installCrashHandlers()
        logBanner()
        replayPreviousNativeLog()
        replayGuestCrashReports()
    }

    /// Bring forward crash reports written by guest apps themselves.
    ///
    /// A Mac app that installs its own SIGSEGV handler (Blender does, via signal(3)) replaces Henge's
    /// crash handler and writes its own symbolicated report into the app container's tmp directory
    /// before re-raising. That file is not reachable from the share sheet, so read the newest
    /// "*.crash.txt" reports into idream.log and rename them so they are only reported once.
    private static func replayGuestCrashReports() {
        let fm = FileManager.default
        var dirs = [fm.temporaryDirectory]
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first { dirs.append(docs) }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var found: [(url: URL, date: Date)] = []
        for dir in dirs {
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                                     options: [.skipsHiddenFiles])) ?? []
            for url in items where url.lastPathComponent.lowercased().hasSuffix(".crash.txt") {
                let values = try? url.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile != false else { continue }
                found.append((url, values?.contentModificationDate ?? .distantPast))
            }
        }
        guard !found.isEmpty else { return }
        let fmt = ISO8601DateFormatter()
        for item in found.sorted(by: { $0.date > $1.date }).prefix(3) {
            guard let data = try? Data(contentsOf: item.url), !data.isEmpty else { continue }
            let text = String(decoding: data.suffix(96 * 1024), as: UTF8.self)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(200)
            log("prev", "---- guest crash report \(item.url.lastPathComponent), written \(fmt.string(from: item.date)) ----")
            for line in lines { log("prev", String(line)) }
            log("prev", "---- end of \(item.url.lastPathComponent) ----")
            let reported = item.url.deletingLastPathComponent()
                .appendingPathComponent(item.url.lastPathComponent + ".reported")
            try? fm.removeItem(at: reported)
            try? fm.moveItem(at: item.url, to: reported)
        }
    }

    /// Put the last run's native output into this run's log.
    ///
    /// When QEMU aborts, its reason lands in idream-native.log and the process is
    /// gone before anything mirrors it -- and that file was not in the share
    /// sheet either, so the one artefact explaining a crash was the one nobody
    /// could retrieve. Replaying it here puts it in idream.log, which is the file
    /// people already know how to send.
    private static func replayPreviousNativeLog() {
        let lines = NativeLogTail.previousLines(at: previousNativeLogURL)
        guard !lines.isEmpty else { return }
        log("prev", "---- last \(lines.count) lines from the previous run "
                  + "(the one that may have crashed) ----")
        for line in lines { log("prev", String(line)) }
        log("prev", "---- end of the previous run ----")
    }

    /// QEMU's own stderr, this run and the one before it.
    static var nativeLogURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("idream-native.log")
    }
    static var previousNativeLogURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("idream-native-prev.log")
    }

    /// Force everything out to disk.
    static func flushNow() {
        if logFD >= 0 { fsync(logFD) }
    }

    /// Flushes `idream.log` and copies it to a fresh temporary snapshot so the
    /// share sheet reads a stable file while logging continues.
    static func prepareShareSnapshot() throws -> URL {
        let fm = FileManager.default
        let source = logFileURL
        guard fm.fileExists(atPath: source.path) else {
            throw NSError(
                domain: "HengeLog",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "idream.log has not been created yet."]
            )
        }
        writeLock.lock()
        flushNow()
        writeLock.unlock()

        let shareRoot = fm.temporaryDirectory.appendingPathComponent("idream-log-share", isDirectory: true)
        let now = Date()
        if let existing = try? fm.contentsOfDirectory(
            at: shareRoot,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey]
        ) {
            for item in existing {
                let values = try? item.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                let stamp = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
                if now.timeIntervalSince(stamp) > 300 {
                    try? fm.removeItem(at: item)
                }
            }
        }

        let attemptDir = shareRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: attemptDir, withIntermediateDirectories: true)
        let snapshot = attemptDir.appendingPathComponent(source.lastPathComponent)
        do {
            try fm.copyItem(at: source, to: snapshot)
            return snapshot
        } catch {
            try? fm.removeItem(at: attemptDir)
            throw error
        }
    }

    /// Point stdout and stderr at a pipe we drain ourselves.
    ///
    /// Uses raw pipe(2) descriptors held in statics rather than Foundation's Pipe.
    /// Pipe owns its FileHandles and closes their descriptors when it deallocates,
    /// so a locally-scoped Pipe tears down the read end the moment this function
    /// returns -- after which every write to stderr hits a reader-less pipe. These
    /// descriptors belong to no object and are never closed.
    /// A file, not a pipe.
    ///
    /// A pipe loses everything in it when the process dies: QEMU writes an
    /// assertion message, aborts before the reader thread is scheduled, and the
    /// log shows a fatal signal with nothing before it. A file cannot lose
    /// anything -- stderr is unbuffered, so every byte is on disk as it is
    /// written, whatever happens next.
    ///
    /// The previous run's copy is kept rather than overwritten, because the run
    /// that crashed is exactly the one worth reading, and it is replayed into
    /// the next run's idream.log by replayPreviousNativeLog().
    private static func redirectStdio() {
        let dir = FileManager.default.urls(for: .documentDirectory,
                                           in: .userDomainMask)[0]
        let cURL = dir.appendingPathComponent("idream-native.log")
        let prevURL = dir.appendingPathComponent("idream-native-prev.log")
        try? FileManager.default.removeItem(at: prevURL)
        try? FileManager.default.moveItem(at: cURL, to: prevURL)

        pipeWriteFD = open(cURL.path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        pipeReadFD = open(cURL.path, O_RDONLY)
        guard pipeWriteFD >= 0, pipeReadFD >= 0 else {
            log("boot", "WARNING: could not open idream-native.log (errno \(errno)); "
                      + "C-side stderr will not be captured")
            return
        }
        log("boot", "native stderr -> idream-native.log (mirrored here)")

        if let mode = ProcessInfo.processInfo.environment["HV_LOG_CONSOLE"], !mode.isEmpty {
            consoleFD = dup(STDERR_FILENO)
            consoleFilter = (mode == "all" || mode == "1") ? nil : mode
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        setvbuf(stderr, nil, _IONBF, 0)
        dup2(pipeWriteFD, STDOUT_FILENO)
        dup2(pipeWriteFD, STDERR_FILENO)

        nativeTail = NativeLogTail(fd: pipeReadFD) { line in
            emit(line, fromStream: true)
        }
    }

    /// Turn "the app vanished with no crash log" into a labelled last line.
    ///
    /// Deliberately does NOT touch SIGTRAP or SIGBUS: those belong to the JIT trap
    /// guard in henge-ios-jit.c, which needs to step over an unserviced brk rather
    /// than treat it as fatal. Stealing them here would break JIT detection.
    /// SIGPIPE is already set to SIG_IGN in start() and must stay that way.
    private static let altStackSize = 64 * 1024
    private static let altStackBuf = UnsafeMutableRawPointer.allocate(byteCount: altStackSize, alignment: 16)

    private static func installCrashHandlers() {
        var ss = stack_t(ss_sp: altStackBuf, ss_size: altStackSize, ss_flags: 0)
        _ = sigaltstack(&ss, nil)

        let fatal: [Int32] = [SIGSEGV, SIGABRT, SIGILL, SIGFPE, SIGSYS]
        for sig in fatal {
            var sa = sigaction()
            sa.__sigaction_u.__sa_sigaction = { received, info, ctx in
                // Async-signal-safe only: zero heap allocations, no locks.
                let prefix: StaticString = "\n*** FATAL SIGNAL "
                let mid: StaticString = " (fault=0x"
                let suffix: StaticString = ") -- process is dying ***\n--- backtrace ---\n"
                let hex: StaticString = "0123456789abcdef"
                let dst = HengeLog.crashBuf.assumingMemoryBound(to: UInt8.self)
                var pos = 0
                for i in 0..<prefix.utf8CodeUnitCount {
                    dst[pos] = prefix.utf8Start[i]; pos += 1
                }
                let v = received < 0 ? 0 : Int(received)
                if v >= 10 {
                    dst[pos] = UInt8(48 + (v / 10) % 10); pos += 1
                }
                dst[pos] = UInt8(48 + (v % 10)); pos += 1
                for i in 0..<mid.utf8CodeUnitCount {
                    dst[pos] = mid.utf8Start[i]; pos += 1
                }
                let addr = UInt64(UInt(bitPattern: info?.pointee.si_addr))
                for shift in stride(from: 60, through: 0, by: -4) {
                    let nib = Int((addr >> shift) & 0xF)
                    dst[pos] = hex.utf8Start[nib]; pos += 1
                }
                for i in 0..<suffix.utf8CodeUnitCount {
                    dst[pos] = suffix.utf8Start[i]; pos += 1
                }

                let nFrames = backtrace(HengeLog.crashFrames, 64)
                var sigPC: UInt64 = 0
                var sigLR: UInt64 = 0
                henge_ios_jit_signal_pc_lr(ctx, &sigPC, &sigLR)

                // Write to idream-native.log (pipeWriteFD) FIRST so replayPreviousNativeLog()
                // ALWAYS preserves the crash and backtrace on the next launch.
                if HengeLog.pipeWriteFD >= 0 {
                    _ = write(HengeLog.pipeWriteFD, dst, pos)
                    henge_ios_jit_log_signal_context(ctx, HengeLog.pipeWriteFD)
                    tl_gap_dump_fd(HengeLog.pipeWriteFD)
                    tl_dump_guest_frames_fd(HengeLog.crashFrames, nFrames, sigPC, sigLR, HengeLog.pipeWriteFD)
                    backtrace_symbols_fd(HengeLog.crashFrames, nFrames, HengeLog.pipeWriteFD)
                    fsync(HengeLog.pipeWriteFD)
                }

                if HengeLog.rawLogFD >= 0 {
                    _ = write(HengeLog.rawLogFD, dst, pos)
                    henge_ios_jit_log_signal_context(ctx, HengeLog.rawLogFD)
                    tl_gap_dump_fd(HengeLog.rawLogFD)
                    tl_dump_guest_frames_fd(HengeLog.crashFrames, nFrames, sigPC, sigLR, HengeLog.rawLogFD)
                    backtrace_symbols_fd(HengeLog.crashFrames, nFrames, HengeLog.rawLogFD)
                    fsync(HengeLog.rawLogFD)
                }

                signal(received, SIG_DFL)
                raise(received)
            }
            sa.sa_flags = SA_ONSTACK | SA_SIGINFO
            sigemptyset(&sa.sa_mask)
            sigaction(sig, &sa, nil)
        }
        NSSetUncaughtExceptionHandler { ex in
            let line = "[crash] uncaught exception: \(ex.name.rawValue) -- \(ex.reason ?? "")\n\(ex.callStackSymbols.prefix(20).joined(separator: "\n"))\n"
            if HengeLog.pipeWriteFD >= 0 {
                tl_gap_dump_fd(HengeLog.pipeWriteFD)
                line.withCString { p in _ = write(HengeLog.pipeWriteFD, p, strlen(p)) }
                fsync(HengeLog.pipeWriteFD)
            }
            if HengeLog.rawLogFD >= 0 {
                tl_gap_dump_fd(HengeLog.rawLogFD)
            }
            HengeLog.log("crash", "uncaught exception: \(ex.name.rawValue) -- \(ex.reason ?? "")")
            HengeLog.log("crash", ex.callStackSymbols.prefix(20).joined(separator: " | "))
            HengeLog.flushNow()
        }
        log("boot", "crash handlers installed (SEGV/ABRT/ILL/FPE/SYS; "
                  + "TRAP+BUS left to the JIT guard; SIGPIPE ignored)")
    }

    // MARK: - Emitting

    /// - Parameter fromStream: true when the line came out of the captured pipe,
    ///   meaning the C side already sent it to os_log itself.
    private static func emit(_ line: String, fromStream: Bool) {
        ringLock.lock()
        ring.append(line)
        ringLock.unlock()

        // The C side (henge-ios-jit.c, henge-display.c) writes to os_log itself as
        // well as stderr, because those are the lines most worth surviving a hard
        // crash. Mirroring them again here would double every one of them in
        // Console.app.
        if !fromStream || (!line.contains("[henge-jit]") && !line.contains("[henge-dpy]")) {
            osLog.log("\(line, privacy: .public)")
        }

        if consoleFD >= 0, consoleFilter == nil || line.contains(consoleFilter!),
           let console = (line + "\n").data(using: .utf8) {
            console.withUnsafeBytes { raw in _ = write(consoleFD, raw.baseAddress, raw.count) }
        }

        // Written synchronously with write(2) rather than queued. An async write
        // can still be pending when the process dies, which loses exactly the
        // lines that explain why it died -- and those are the whole point of this
        // file. write(2) to a file lands in the page cache and is cheap.
        guard logFD >= 0, let data = (line + "\n").data(using: .utf8) else { return }
        writeLock.lock()
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(logFD, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n <= 0 { break }
                off += n
            }
        }
        writeLock.unlock()
    }

    /// Log from Swift. Lands in the same stream as QEMU's own output.
    static func log(_ category: String, _ message: String) {
        let t = Date().timeIntervalSince(startTime) * 1000
        emit(String(format: "[%9.2fms][%@] %@", t, category, message), fromStream: false)
    }

    // MARK: - Context

    /// The hardware identifier, e.g. "iPhone18,1". Which JIT routes exist on
    /// this device is decided from it and the iOS version.
    static var deviceModel: String {
        var sysinfo = utsname(); uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }

    private static func logBanner() {
        let d = UIDevice.current
        let model = deviceModel
        let mem = ProcessInfo.processInfo.physicalMemory / (1024 * 1024)

        log("boot", "================ iDream starting ================")
        log("boot", "device      : \(model)")
        log("boot", "system      : \(d.systemName) \(d.systemVersion)")
        log("boot", "physical RAM: \(mem) MiB")
        log("boot", "processors  : \(ProcessInfo.processInfo.processorCount) "
                  + "(active \(ProcessInfo.processInfo.activeProcessorCount))")
        log("boot", "bundle      : \(Bundle.main.bundleIdentifier ?? "?")")
        // Which build this is, in the log itself.
        //
        // Without this a log cannot be told apart from one produced by an older
        // install, and a stale app on the phone reads exactly like a fix that
        // did not work -- which has now cost a debugging round trip. The commit
        // and date are stamped into Info.plist by package_ipa.sh.
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build   = info["CFBundleVersion"] as? String ?? "?"
        let commit  = info["HengeBuildCommit"] as? String ?? "unstamped"
        let built   = info["HengeBuildDate"] as? String ?? "?"
        log("boot", "build       : \(version) (\(build)) \(commit) built \(built)")
        log("boot", "pid         : \(getpid())")
        log("boot", "log file    : \(logFileURL.path)")
        // Every iOS 27 device except iPad8,11/8,12 enforces TXM, which is what makes
        // the debugger-assisted JIT path mandatory rather than optional.
        log("boot", "TXM expected: \(Self.expectsTXM(model: model) ? "YES" : "no")")
        log("boot", "===============================================")
    }

    static func expectsTXM(model: String) -> Bool {
        if #available(iOS 27.0, *) {
            return model != "iPad8,11" && model != "iPad8,12"
        }
        if #available(iOS 26.0, *) {
            // A14-era and newer: iPhone13,x is A14, so HW major >= 13 for phones.
            let digits = model.drop { !$0.isNumber }.prefix { $0.isNumber }
            if let major = Int(digits) {
                return model.hasPrefix("iPhone") ? major >= 13 : major >= 14
            }
        }
        return false
    }

    /// Snapshot of process memory, the figure jetsam kills on.
    static func logFootprint(_ tag: String) {
        henge_ios_jit_log_footprint(tag)
    }
}
