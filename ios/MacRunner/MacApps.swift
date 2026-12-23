import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Mac apps without macOS (experimental): apps and programs brought in from a .dmg or an .app and run through
/// Henge's translation layer (tl/), inside Henge, with no Mac started. Today that is command-line programs; an app
/// that draws with AppKit, SwiftUI or Mac Catalyst is listed with what it would need.
enum MacAppsFeature {
    static let key = "henge.macApps"
}

struct MacApp: Identifiable, Hashable {
    let url: URL
    let name: String
    let identifier: String
    let minMacOS: String
    let executable: String
    let arm64: Bool
    let intel: Bool
    let kind: Int32
    var id: String { url.path }

    init?(url: URL) {
        var info = HengeTlInfo()
        var err = [CChar](repeating: 0, count: 256)
        guard henge_tl_info(url.path, &info, &err, err.count) == 0 else { return nil }
        self.url = url
        name = withUnsafeBytes(of: info.name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        identifier = withUnsafeBytes(of: info.identifier) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        minMacOS = withUnsafeBytes(of: info.min_macos) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        executable = withUnsafeBytes(of: info.executable) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        arm64 = info.arm64 != 0
        intel = info.x86_64 != 0
        kind = info.kind
    }

    var canRun: Bool { kind == Int32(HENGE_TL_PROGRAM.rawValue) }
    /// Any arm64 or x86_64 GUI app (AppKit, SwiftUI, Catalyst, Intel) can be launched experimentally through the translation layer.
    var canOpenWindowed: Bool { (arm64 || intel) && !canRun }

    var verdict: (title: String, detail: String) {
        switch UInt32(kind) {
        case HENGE_TL_PROGRAM.rawValue:
            return ("Run Without macOS (Experimental)",
                    "Headless command-line tool: MacRunner loads and runs it directly (native arm64 or translated x86_64) without booting a virtual machine.")
        case HENGE_TL_SWIFTUI.rawValue:
            return ("Experimental: SwiftUI App",
                    "MacRunner bridges macOS SwiftUI scenes and hosting views natively onto iOS; macOS-only modifiers fall back safely.")
        case HENGE_TL_CATALYST.rawValue:
            return ("Not Yet Supported: Mac Catalyst App",
                    "Standalone window translation is still in development. Open it inside a virtual Mac instead.")
        case HENGE_TL_APPKIT.rawValue:
            return ("Experimental: AppKit Windowed App",
                    "MacRunner emulates AppKit to render windows natively on iOS.")
        default:
            return ("Experimental: Intel (x86_64) App",
                    "Intel x86_64 binary: MacRunner translates x86_64 instructions in-process and bridges calls to native Apple Silicon frameworks.")
        }
    }

    var kindSymbol: String {
        switch UInt32(kind) {
        case HENGE_TL_PROGRAM.rawValue: return "terminal"
        case HENGE_TL_INTEL.rawValue: return "cpu"
        default: return "macwindow"
        }
    }
}

struct MacAppCompat {
    let score: Int32
    let hasArm64: Bool
    let hasArm64e: Bool
    let hasX86_64: Bool
    let totalDylibs: Int32
    let bundledDylibs: Int32
    let iosNativeDylibs: Int32
    let shimmedDylibs: Int32
    let missingDylibs: Int32
    let usesAppKit: Bool
    let usesMetal: Bool
    let usesOpenGL: Bool
    let usesCoreAudio: Bool
    let usesSwift: Bool
    let missingList: String
    let summary: String
    let importedSymbols: Int32
    let missingSymbols: Int32
    let gapSummary: String
    let gapList: String

    var badgeTitle: String {
        switch score {
        case 3: return "Native Ready"
        case 2: return "Shimmed Ready"
        case 1: return "Experimental"
        default: return "Intel Only"
        }
    }

    var badgeColor: Color {
        switch score {
        case 3: return Desk.good
        case 2: return Desk.accent
        case 1: return Desk.warn
        default: return .red
        }
    }

    var capabilityTags: [String] {
        var tags: [String] = []
        if hasArm64 { tags.append("arm64") }
        if hasArm64e && !hasArm64 { tags.append("arm64e (PAC-stripped)") }
        if hasX86_64 { tags.append("x86_64") }
        if usesAppKit { tags.append("AppKit") }
        if usesMetal { tags.append("Metal") }
        if usesOpenGL { tags.append("OpenGL") }
        if usesCoreAudio { tags.append("CoreAudio") }
        if usesSwift { tags.append("Swift") }
        return tags
    }

    func diagnosticText(for app: MacApp) -> String {
        var lines: [String] = [
            "MacRunner Compatibility Report",
            "App: \(app.name) (\(app.identifier.isEmpty ? "CLI" : app.identifier))",
            "Status: \(badgeTitle) — \(summary)",
            "Libraries: \(totalDylibs) total (\(iosNativeDylibs) iOS native, \(shimmedDylibs) shimmed, \(bundledDylibs) bundled, \(missingDylibs) missing)",
            "Capabilities: \(capabilityTags.joined(separator: ", "))",
        ]
        if !missingList.isEmpty {
            lines.append("Missing macOS libraries: \(missingList)")
        }
        if missingSymbols > 0 {
            lines.append("API gaps: \(missingSymbols) of \(importedSymbols) checked imports unresolved")
            if !gapSummary.isEmpty { lines.append("By framework: \(gapSummary)") }
            if !gapList.isEmpty { lines.append("Missing imports: \(gapList)") }
        } else if importedSymbols > 0 {
            lines.append("API coverage: all \(importedSymbols) checked imports resolved")
        }
        return lines.joined(separator: "\n")
    }

    static func inspect(url: URL) -> MacAppCompat? {
        var rep = HengeTlCompatReport()
        var err = [CChar](repeating: 0, count: 256)
        guard henge_tl_inspect_compat(url.path, &rep, &err, err.count) == 0 else { return nil }
        let missing = withUnsafeBytes(of: rep.missing_list) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let summary = withUnsafeBytes(of: rep.summary) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let gapSummary = withUnsafeBytes(of: rep.gap_summary) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let gapList = withUnsafeBytes(of: rep.gap_list) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        return MacAppCompat(
            score: rep.score,
            hasArm64: rep.has_arm64 != 0,
            hasArm64e: rep.has_arm64e != 0,
            hasX86_64: rep.has_x86_64 != 0,
            totalDylibs: rep.total_dylibs,
            bundledDylibs: rep.bundled_dylibs,
            iosNativeDylibs: rep.ios_native_dylibs,
            shimmedDylibs: rep.shimmed_dylibs,
            missingDylibs: rep.missing_dylibs,
            usesAppKit: rep.uses_appkit != 0,
            usesMetal: rep.uses_metal != 0,
            usesOpenGL: rep.uses_opengl != 0,
            usesCoreAudio: rep.uses_coreaudio != 0,
            usesSwift: rep.uses_swift != 0,
            missingList: missing,
            summary: summary,
            importedSymbols: rep.imported_symbols,
            missingSymbols: rep.missing_symbols,
            gapSummary: gapSummary,
            gapList: gapList
        )
    }
}

struct MacTarArchive: Identifiable, Hashable {
    let url: URL
    let size: Int64
    var id: String { url.path }
    var name: String { url.lastPathComponent }
    var sizeText: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
}

@MainActor
final class MacAppsStore: ObservableObject {
    static let shared = MacAppsStore()
    @Published private(set) var apps: [MacApp] = []
    @Published private(set) var archives: [MacTarArchive] = []
    @Published private(set) var externalFolder: URL?
    @Published var busy: String?
    @Published var problem: String?

    private static let externalBookmarkKey = "macrunner.externalFolderBookmark"
    private var externalScoped = false

    static var folder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Mac Apps", isDirectory: true)
    }

    var installFolder: URL { externalFolder ?? Self.folder }

    init() {
        restoreExternalFolder()
    }

    private func restoreExternalFolder() {
        guard let data = UserDefaults.standard.data(forKey: Self.externalBookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return
        }
        externalScoped = url.startAccessingSecurityScopedResource()
        if FileManager.default.fileExists(atPath: url.path) {
            externalFolder = url
            if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(fresh, forKey: Self.externalBookmarkKey)
            }
            HengeLog.log("macapps", "restored external install folder: \(url.path)")
        } else {
            if externalScoped { url.stopAccessingSecurityScopedResource(); externalScoped = false }
            externalFolder = nil
        }
    }

    func setExternalFolder(_ url: URL) {
        if let prev = externalFolder, externalScoped {
            prev.stopAccessingSecurityScopedResource()
            externalScoped = false
        }
        externalScoped = url.startAccessingSecurityScopedResource()
        do {
            let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: Self.externalBookmarkKey)
            externalFolder = url
            problem = nil
            HengeLog.log("macapps", "set external install folder: \(url.path)")
        } catch {
            if externalScoped { url.stopAccessingSecurityScopedResource(); externalScoped = false }
            problem = error.localizedDescription
        }
        reload()
    }

    func clearExternalFolder() {
        if let prev = externalFolder, externalScoped {
            prev.stopAccessingSecurityScopedResource()
            externalScoped = false
        }
        UserDefaults.standard.removeObject(forKey: Self.externalBookmarkKey)
        externalFolder = nil
        HengeLog.log("macapps", "reset install folder to internal storage")
        reload()
    }

    nonisolated private static func pkgBusyText(_ name: String) -> String {
        var done: UInt64 = 0, total: UInt64 = 0, entries: UInt64 = 0
        var stage: Int32 = 0
        henge_tl_pkg_progress(&done, &total, &stage, &entries)
        if stage == 2 { return L10n.format("Installing %@… %@ files", name, "\(entries)") }
        if stage == 1 && total > 0 {
            let pct = min(99, Int((Double(min(done, total)) / Double(total)) * 100.0))
            return L10n.format("Importing %@… %@", name, "\(pct)%")
        }
        return L10n.format("Importing %@…", name)
    }

    nonisolated static func isTarArchive(_ url: URL) -> Bool {
        let lower = url.lastPathComponent.lowercased()
        return lower.hasSuffix(".tar")
            || lower.hasSuffix(".tar.gz")
            || lower.hasSuffix(".tgz")
            || lower.hasSuffix(".tar.bz2")
            || lower.hasSuffix(".tbz2")
            || lower.hasSuffix(".tar.xz")
            || lower.hasSuffix(".txz")
    }

    nonisolated static func cleanupOrphans(in folder: URL, shared: URL) {
        let fm = FileManager.default
        var removedCount = 0
        for dir in [folder, shared] {
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for item in items {
                let name = item.lastPathComponent
                if name.hasPrefix(".macrunner_") || (dir == folder && name == "Contents") {
                    if (try? fm.removeItem(at: item)) != nil { removedCount += 1 }
                }
            }
        }
        let tmp = fm.temporaryDirectory
        let tmpItems = (try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
        for item in tmpItems where item.lastPathComponent != "idream-log-share" {
            if (try? fm.removeItem(at: item)) != nil { removedCount += 1 }
        }
        if removedCount > 0 {
            HengeLog.log("macapps", "cleaned up \(removedCount) orphaned temp/partial import item(s)")
        }
    }

    nonisolated static func runStagedImport(in folder: URL, work: (URL) -> Bool) {
        let fm = FileManager.default
        let staging = folder.appendingPathComponent(".macrunner_staging_\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        guard work(staging) else { return }
        let items = (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? []
        for item in items where !item.lastPathComponent.hasPrefix(".") {
            let dest = folder.appendingPathComponent(item.lastPathComponent)
            try? fm.removeItem(at: dest)
            try? fm.moveItem(at: item, to: dest)
        }
    }

    func reload() {
        let folder = Self.folder
        let shared = Sharing.folder
        let extFolder = externalFolder
        let isBusy = (busy != nil)
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try? fm.createDirectory(at: shared, withIntermediateDirectories: true)
            if !isBusy {
                Self.cleanupOrphans(in: folder, shared: shared)
                if let extFolder { Self.cleanupOrphans(in: extFolder, shared: shared) }
            }
            var candidates: [URL] = []
            var tarCandidates: [URL] = []
            var searchDirs = [folder, shared]
            if let extFolder { searchDirs.append(extFolder) }
            for dir in searchDirs {
                let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey])) ?? []
                for item in items where !item.lastPathComponent.hasPrefix(".") && item.pathExtension != "txt" {
                    if Self.isTarArchive(item) {
                        tarCandidates.append(item)
                        continue
                    }
                    candidates.append(item)
                    if item.pathExtension.lowercased() != "app" && item.lastPathComponent != "MacHome" {
                        let sub = (try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: [.fileSizeKey])) ?? []
                        for s in sub where !s.lastPathComponent.hasPrefix(".") {
                            let ext = s.pathExtension.lowercased()
                            if ext == "app" { candidates.append(s) }
                            else if Self.isTarArchive(s) { tarCandidates.append(s) }
                        }
                    }
                }
            }
            var seen = Set<String>()
            let found = candidates.filter { seen.insert($0.standardizedFileURL.path).inserted }
                .compactMap(MacApp.init(url:))
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            var seenTar = Set<String>()
            let foundTars = tarCandidates.filter { seenTar.insert($0.standardizedFileURL.path).inserted }
                .map { u -> MacTarArchive in
                    let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                    return MacTarArchive(url: u, size: sz)
                }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            await MainActor.run {
                self.apps = found
                self.archives = foundTars
            }
        }
    }

    func extractTar(_ url: URL, deleteAfter: Bool) {
        guard busy == nil else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        let name = url.lastPathComponent
        busy = L10n.format("Extracting %@…", name)
        problem = nil
        let folder = installFolder
        let srcDir = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let sharedPath = Sharing.folder.resolvingSymlinksInPath().standardizedFileURL.path
        let inShared = (srcDir == sharedPath || srcDir.hasPrefix(sharedPath + "/"))
        let dest = inShared ? url.deletingLastPathComponent() : folder
        Task.detached(priority: .userInitiated) {
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            let poller = Task {
                while !Task.isCancelled {
                    var d: UInt64 = 0
                    var t: UInt64 = 0
                    henge_tl_tar_progress(&d, &t)
                    if t > 0 {
                        let pct = min(100, Int((Double(d) / Double(t)) * 100.0))
                        let ds = ByteCountFormatter.string(fromByteCount: Int64(min(d, UInt64(Int64.max))), countStyle: .file)
                        let ts = ByteCountFormatter.string(fromByteCount: Int64(min(t, UInt64(Int64.max))), countStyle: .file)
                        await MainActor.run {
                            if !Task.isCancelled && self.busy != nil {
                                self.busy = L10n.format("Extracting %@… %@ (%@ / %@)", name, "\(pct)%", ds, ts)
                            }
                        }
                    }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            var err = [CChar](repeating: 0, count: 512)
            let n = henge_tl_import_tar(url.path, dest.path, &err, err.count)
            poller.cancel()
            var trouble: String?
            if n <= 0 {
                trouble = String(cString: err)
            } else if deleteAfter {
                try? FileManager.default.removeItem(at: url)
            }
            HengeLog.log("macapps", "tar \(name) -> \(dest.path): \(n) entries\(n <= 0 ? " (\(trouble ?? ""))" : "")\(n > 0 && deleteAfter ? " (deleted archive)" : "")")
            let found = trouble
            await MainActor.run {
                self.busy = nil
                self.problem = found
                self.reload()
            }
        }
    }

    /// A .dmg (its apps and programs are copied out), a .pkg (its Payload extracted), a .tar/.tar.gz/.tar.bz2 (unpacked preserving symlinks & +x), an .app, or a lone program.
    func bring(in url: URL) {
        if Self.isTarArchive(url) {
            extractTar(url, deleteAfter: false)
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        busy = L10n.format("Importing %@…", url.lastPathComponent)
        problem = nil
        let folder = installFolder
        Task.detached(priority: .userInitiated) {
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var trouble: String?
            if url.pathExtension.lowercased() == "dmg" {
                var err = [CChar](repeating: 0, count: 512)
                var copied: Int32 = 0
                Self.runStagedImport(in: folder) { staging in
                    copied = henge_tl_import_dmg(url.path, staging.path, &err, err.count)
                    return copied > 0
                }
                if copied <= 0 { trouble = String(cString: err) }
                HengeLog.log("macapps", "\(url.lastPathComponent): \(copied) items copied\(copied <= 0 ? " (\(String(cString: err)))" : "")")
            } else if url.pathExtension.lowercased() == "pkg" {
                HengeLog.log("macapps", "pkg \(url.lastPathComponent) import started")
                let name = url.lastPathComponent
                let poller = Task {
                    while !Task.isCancelled {
                        let text = Self.pkgBusyText(name)
                        await MainActor.run {
                            if !Task.isCancelled && self.busy != nil { self.busy = text }
                        }
                        try? await Task.sleep(nanoseconds: 300_000_000)
                    }
                }
                var err = [CChar](repeating: 0, count: 512)
                var extracted: Int32 = 0
                Self.runStagedImport(in: folder) { staging in
                    extracted = henge_tl_import_pkg(url.path, staging.path, &err, err.count)
                    return extracted > 0
                }
                poller.cancel()
                if extracted <= 0 { trouble = String(cString: err) }
                HengeLog.log("macapps", "pkg \(url.lastPathComponent): \(extracted) entries extracted\(extracted <= 0 ? " (\(String(cString: err)))" : "")")
            } else {
                let to = folder.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.removeItem(at: to)
                do { try FileManager.default.copyItem(at: url, to: to) } catch { trouble = error.localizedDescription }
                if trouble == nil, MacApp(url: to) == nil {
                    try? FileManager.default.removeItem(at: to)
                    trouble = L10n.format("%@ is not a valid Mac app or executable.", url.lastPathComponent)
                }
            }
            let found = trouble
            await MainActor.run {
                self.busy = nil
                self.problem = found
                self.reload()
            }
        }
    }

    /// Imports a file downloaded by the Store (or another local source) and optionally removes the source file.
    func importDownloaded(_ url: URL, deleteAfter: Bool) async -> String? {
        busy = L10n.format("Importing %@…", url.lastPathComponent)
        problem = nil
        let folder = installFolder
        let file = url
        let trouble: String? = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let ext = file.pathExtension.lowercased()
            var trouble: String?
            if ext == "dmg" {
                var err = [CChar](repeating: 0, count: 512)
                var copied: Int32 = 0
                MacAppsStore.runStagedImport(in: folder) { staging in
                    copied = henge_tl_import_dmg(file.path, staging.path, &err, err.count)
                    return copied > 0
                }
                if copied <= 0 { trouble = String(cString: err) }
                HengeLog.log("macapps", "store dmg \(file.lastPathComponent): \(copied) items copied")
            } else if ext == "pkg" {
                HengeLog.log("macapps", "store pkg \(file.lastPathComponent) import started")
                let name = file.lastPathComponent
                let poller = Task {
                    while !Task.isCancelled {
                        let text = MacAppsStore.pkgBusyText(name)
                        await MainActor.run {
                            if !Task.isCancelled && self.busy != nil { self.busy = text }
                        }
                        try? await Task.sleep(nanoseconds: 300_000_000)
                    }
                }
                var err = [CChar](repeating: 0, count: 512)
                var extracted: Int32 = 0
                MacAppsStore.runStagedImport(in: folder) { staging in
                    extracted = henge_tl_import_pkg(file.path, staging.path, &err, err.count)
                    return extracted > 0
                }
                poller.cancel()
                if extracted <= 0 { trouble = String(cString: err) }
                HengeLog.log("macapps", "store pkg \(file.lastPathComponent): \(extracted) entries extracted\(extracted <= 0 ? " (\(String(cString: err)))" : "")")
            } else if MacAppsStore.isTarArchive(file) {
                var err = [CChar](repeating: 0, count: 512)
                let n = henge_tl_import_tar(file.path, folder.path, &err, err.count)
                if n <= 0 { trouble = String(cString: err) }
            } else {
                let to = folder.appendingPathComponent(file.lastPathComponent)
                try? fm.removeItem(at: to)
                do { try fm.copyItem(at: file, to: to) } catch { trouble = error.localizedDescription }
                if trouble == nil, MacApp(url: to) == nil {
                    try? fm.removeItem(at: to)
                    trouble = L10n.format("%@ is not a valid Mac app or executable.", file.lastPathComponent)
                }
            }
            return trouble
        }.value
        busy = nil
        problem = trouble
        if deleteAfter { try? FileManager.default.removeItem(at: url) }
        reload()
        return trouble
    }

    func addSamples() {
        guard let samples = Bundle.main.url(forResource: "tl-samples", withExtension: "dmg") else {
            problem = "Sample programs are not included in this build."
            return
        }
        bring(in: samples)
    }

    func delete(_ app: MacApp) {
        var firstError: String?
        do {
            try FileManager.default.removeItem(at: app.url)
        } catch {
            if !FileManager.default.fileExists(atPath: app.url.path) { /* already gone */ }
            else { firstError = error.localizedDescription }
        }
        try? FileManager.default.removeItem(at: Self.output(for: app))
        try? FileManager.default.removeItem(at: MacAppLaunchProfile.isolatedHomeDirectory(for: app))
        if let firstError {
            HengeLog.log("macapps", "delete \(app.name) failed: \(firstError)")
            problem = L10n.format("Could not delete %@: %@", app.name, firstError)
        } else {
            HengeLog.log("macapps", "deleted \(app.name) (\(app.url.path))")
            problem = nil
        }
        reload()
    }

    /// What a program printed, beside it (visible in Files, for a run that ended Henge).
    static func output(for app: MacApp) -> URL {
        folder.appendingPathComponent("\(app.url.lastPathComponent) output.txt")
    }
}

/// The list: what was brought in, and a way to bring in more.
struct MacAppsView: View {
    var onOpenSettings: (() -> Void)? = nil
    @ObservedObject private var store = MacAppsStore.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @Environment(\.locale) private var interfaceLocale
    @State private var picking = false
    @State private var pickingExternal = false
    @State private var pendingTar: MacTarArchive?

    var body: some View {
        let _ = interfaceLocale
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Button { jit.showSetup = true } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(JITBootstrap.ready ? Color.green : Color.orange)
                                    .frame(width: 8, height: 8)
                                Text(JITBootstrap.ready ? L10n.text("JIT Ready") : L10n.text("Enable JIT"))
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Desk.text)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Desk.card, in: Capsule())
                            .overlay(Capsule().stroke(Desk.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        if let onOpenSettings {
                            Button(action: onOpenSettings) {
                                Label(L10n.text("Settings"), systemImage: "gearshape")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Desk.text)
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .background(Desk.card, in: Capsule())
                                    .overlay(Capsule().stroke(Desk.hairline, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }

                        Button { picking = true } label: {
                            Label(L10n.text("Import"), systemImage: "plus")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(Desk.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.bottom, 12)

                    Text(L10n.text("Run ARM64 macOS apps and command-line tools directly on iOS and iPadOS."))
                        .font(.system(size: 14)).foregroundStyle(Desk.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4).padding(.bottom, 10)

                    HStack(spacing: 10) {
                        Image(systemName: store.externalFolder != nil ? "externaldrive.fill" : "internaldrive")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(store.externalFolder != nil ? Desk.good : Desk.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.text("Install Location"))
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(Desk.dim)
                            Text(store.externalFolder.map { "External: \($0.lastPathComponent)" } ?? L10n.text("Internal Storage"))
                                .font(.system(size: 14, weight: .semibold)).foregroundStyle(Desk.text)
                                .lineLimit(1)
                        }
                        Spacer()
                        if store.externalFolder != nil {
                            Button(L10n.text("Internal")) { store.clearExternalFolder() }
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Desk.dim)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Desk.page, in: Capsule())
                                .buttonStyle(.plain)
                        }
                        Button(L10n.text("Choose Drive")) { pickingExternal = true }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Desk.accent)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Desk.accent.opacity(0.14), in: Capsule())
                            .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .deskCard()
                    .padding(.bottom, 12)
                    if let busy = store.busy { NoticeRow(symbol: "arrow.down.circle.fill", text: busy).padding(.bottom, 10) }
                    if let problem = store.problem { NoticeRow(symbol: "exclamationmark.triangle.fill", text: problem, tint: Desk.warn).padding(.bottom, 10) }
                    if !store.archives.isEmpty {
                        DeskHeading(L10n.text("Archives (.tar / .tar.gz / .tar.bz2)"))
                        ForEach(store.archives) { tar in
                            Button { pendingTar = tar } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "doc.zipper").font(.system(size: 22)).foregroundStyle(Desk.accent).frame(width: 34)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(tar.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(Desk.text).lineLimit(1)
                                        Text(L10n.format("Tap to extract (%@)", tar.sizeText)).font(.system(size: 13)).foregroundStyle(Desk.dim).lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "arrow.down.doc").font(.system(size: 15, weight: .semibold)).foregroundStyle(Desk.faint)
                                }
                                .padding(16).deskCard()
                            }
                            .buttonStyle(.plain)
                            .disabled(store.busy != nil)
                            .padding(.bottom, 10)
                        }
                    }
                    if store.apps.isEmpty && store.archives.isEmpty && store.busy == nil {
                        VStack(spacing: 12) {
                            Image(systemName: "macwindow.badge.plus").font(.system(size: 36)).foregroundStyle(Desk.accent)
                            Text(L10n.text("No Imported Mac Apps")).font(.system(size: 17, weight: .semibold))
                            Text(L10n.text("Import a .dmg, .pkg, .app, .tar.gz, .tar.bz2, or ARM64 binary from the Files app to get started."))
                                .font(.system(size: 14)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
                            Button(L10n.text("Import Mac App")) { picking = true }
                                .buttonStyle(DeskButtonStyle())
                                .padding(.top, 4)
                        }
                        .padding(28).frame(maxWidth: .infinity).deskCard()
                    }
                    ForEach(store.apps) { app in
                        NavigationLink(value: app) { MacAppRow(app: app) }.buttonStyle(.plain).padding(.bottom, 10)
                    }
                    if Bundle.main.url(forResource: "tl-samples", withExtension: "dmg") != nil {
                        Button(L10n.text("Add Sample Programs")) { store.addSamples() }
                            .buttonStyle(DeskButtonStyle()).padding(.top, 8)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12).deskColumn()
            }
            .background(Desk.page)
            .navigationTitle("MacRunner")
            .navigationDestination(for: MacApp.self) { MacAppRunView(app: $0) }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.diskImage, .applicationBundle, .folder, .unixExecutable, .gzip, .bz2, .data] + ["tar", "tgz", "tbz2", "pkg"].compactMap { UTType(filenameExtension: $0) }) { result in
                if case let .success(url) = result { store.bring(in: url) }
            }
            .background(
                Color.clear.fileImporter(isPresented: $pickingExternal, allowedContentTypes: [.folder]) { result in
                    if case let .success(url) = result { store.setExternalFolder(url) }
                }
            )
            .confirmationDialog(
                L10n.format("Extract \"%@\"?", pendingTar?.name ?? ""),
                isPresented: Binding(get: { pendingTar != nil }, set: { if !$0 { pendingTar = nil } }),
                titleVisibility: .visible
            ) {
                Button(L10n.text("Extract & Delete Archive")) {
                    if let tar = pendingTar { pendingTar = nil; store.extractTar(tar.url, deleteAfter: true) }
                }
                Button(L10n.text("Extract & Keep Archive")) {
                    if let tar = pendingTar { pendingTar = nil; store.extractTar(tar.url, deleteAfter: false) }
                }
                Button(L10n.text("Cancel"), role: .cancel) { pendingTar = nil }
            } message: {
                Text(L10n.text("Unpacks files, symlinks, and executable permissions right in place."))
            }
            .onAppear { store.reload() }
        }
    }
}

private struct MacAppRow: View {
    let app: MacApp
    @Environment(\.locale) private var interfaceLocale
    var body: some View {
        let _ = interfaceLocale
        HStack(spacing: 14) {
            Image(systemName: app.kindSymbol).font(.system(size: 22)).foregroundStyle(app.canRun ? Desk.accent : Desk.faint).frame(width: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.system(size: 17, weight: .semibold)).foregroundStyle(Desk.text).lineLimit(1)
                Text(L10n.text(app.verdict.title)).font(.system(size: 13)).foregroundStyle(app.canRun ? Desk.good : Desk.dim).lineLimit(1)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Desk.faint)
        }
        .padding(16).deskCard()
    }
}

/// One app or program: what it is, and Run for a program, with what it printed.
struct MacAppRunView: View {
    private enum RunResult {
        case failed(String)
        case finished(Int)

        var text: String {
            switch self {
            case .failed(let reason):
                return L10n.format("Unable to run: %@", reason)
            case .finished(let code):
                return L10n.format("Exited (code %@).", String(describing: code))
            }
        }
    }

    let app: MacApp
    @ObservedObject private var store = MacAppsStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var interfaceLocale
    @State private var running = false
    @State private var output = ""
    @State private var result: RunResult?
    @State private var confirmDelete = false
    @State private var showScreen = false
    @AppStorage("henge.tl.poolMB") private var poolMB = 8192
    @AppStorage("henge.tl.cpuCores") private var cpuCores = 6
    @AppStorage("henge.tl.gpuCores") private var gpuCores = 6
    @AppStorage("henge.tl.resAuto") private var resAuto = true
    @AppStorage("henge.tl.resW") private var resW = 0
    @AppStorage("henge.tl.resH") private var resH = 0
    @AppStorage("henge.tl.resRetina") private var resRetina = false
    @State private var customWidthText = ""
    @State private var customHeightText = ""
    @State private var isolatedHome = false
    @State private var spoofXboxController = true
    @State private var customArgs = ""
    @State private var customEnv = ""
    @State private var profileLoaded = false
    @State private var compat: MacAppCompat?
    @State private var copiedCompat = false

    private var profileKeyPrefix: String {
        let raw = app.identifier.isEmpty ? app.name : app.identifier
        let safe = raw.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" ? String($0) : "_" }.joined()
        return "henge.tl.profile.\(safe)."
    }

    private func loadAppProfile() {
        guard !profileLoaded else { return }
        profileLoaded = true
        let d = UserDefaults.standard
        let p = profileKeyPrefix
        if d.object(forKey: p + "poolMB") != nil { poolMB = d.integer(forKey: p + "poolMB") }
        if d.object(forKey: p + "cpuCores") != nil { cpuCores = d.integer(forKey: p + "cpuCores") }
        if d.object(forKey: p + "gpuCores") != nil { gpuCores = d.integer(forKey: p + "gpuCores") }
        if d.object(forKey: p + "resAuto") != nil { resAuto = d.bool(forKey: p + "resAuto") }
        if d.object(forKey: p + "resW") != nil { resW = d.integer(forKey: p + "resW") }
        if d.object(forKey: p + "resH") != nil { resH = d.integer(forKey: p + "resH") }
        if d.object(forKey: p + "resRetina") != nil { resRetina = d.bool(forKey: p + "resRetina") }
        isolatedHome = d.bool(forKey: p + "isolatedHome")
        spoofXboxController = d.object(forKey: p + "spoofXboxController") == nil ? true : d.bool(forKey: p + "spoofXboxController")
        customArgs = d.string(forKey: p + "customArgs") ?? ""
        customEnv = d.string(forKey: p + "customEnv") ?? ""
    }

    private func saveAppProfile() {
        let d = UserDefaults.standard
        let p = profileKeyPrefix
        d.set(poolMB, forKey: p + "poolMB")
        d.set(cpuCores, forKey: p + "cpuCores")
        d.set(gpuCores, forKey: p + "gpuCores")
        d.set(resAuto, forKey: p + "resAuto")
        d.set(resW, forKey: p + "resW")
        d.set(resH, forKey: p + "resH")
        d.set(resRetina, forKey: p + "resRetina")
        d.set(isolatedHome, forKey: p + "isolatedHome")
        d.set(spoofXboxController, forKey: p + "spoofXboxController")
        d.set(customArgs, forKey: p + "customArgs")
        d.set(customEnv, forKey: p + "customEnv")
    }

    private var isolatedHomeDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let raw = app.identifier.isEmpty ? app.name : app.identifier
        let safe = raw.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" ? String($0) : "_" }.joined()
        return docs.appendingPathComponent("Mac Apps Data", isDirectory: true).appendingPathComponent(safe, isDirectory: true)
    }

    private var defaultRes: (Int, Int) {
        let nb = UIScreen.main.nativeBounds
        let w = max(640, (Int((max(nb.width, nb.height) * 0.5).rounded()) / 2) * 2)
        let h = max(480, (Int((min(nb.width, nb.height) * 0.5).rounded()) / 2) * 2)
        return (w, h)
    }
    private var effectiveResW: Int { resW > 0 ? resW : defaultRes.0 }
    private var effectiveResH: Int { resH > 0 ? resH : defaultRes.1 }

    var body: some View {
        let _ = interfaceLocale
        ScrollView {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.text(app.verdict.title)).font(.system(size: 17, weight: .semibold)).foregroundStyle(app.canRun ? Desk.good : Desk.text)
                    Text(L10n.text(app.verdict.detail)).font(.system(size: 14)).foregroundStyle(Desk.dim)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(17).deskCard()

                DeskHeading(L10n.text("About"))
                VStack(alignment: .leading, spacing: 6) {
                    if !app.identifier.isEmpty { LabeledContent(L10n.text("Identifier"), value: app.identifier) }
                    LabeledContent(L10n.text("Architecture"), value: [app.arm64 ? "Apple Silicon" : nil, app.intel ? "Intel" : nil].compactMap { $0 }.joined(separator: L10n.text(" and ")))
                    if !app.minMacOS.isEmpty { LabeledContent(L10n.text("Minimum macOS"), value: L10n.format("%@ or later", app.minMacOS)) }
                }
                .font(.system(size: 15)).padding(17).deskCard()

                DeskHeading(L10n.text("Compatibility Inspector"))
                VStack(alignment: .leading, spacing: 10) {
                    if let c = compat {
                        HStack {
                            Text(c.badgeTitle)
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(c.badgeColor, in: Capsule())
                            Spacer()
                            Button(copiedCompat ? L10n.text("Copied") : L10n.text("Copy Report")) {
                                UIPasteboard.general.string = c.diagnosticText(for: app)
                                copiedCompat = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedCompat = false }
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Desk.accent)
                        }
                        Text(c.summary).font(.system(size: 13)).foregroundStyle(Desk.dim)
                        if !c.capabilityTags.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(c.capabilityTags, id: \.self) { tag in
                                        Text(tag)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .padding(.horizontal, 8).padding(.vertical, 3)
                                            .background(Desk.accent.opacity(0.14), in: Capsule())
                                            .foregroundStyle(Desk.text)
                                    }
                                }
                            }
                        }
                        HStack(spacing: 12) {
                            Text("iOS: \(c.iosNativeDylibs)").font(.system(size: 12)).foregroundStyle(Desk.good)
                            Text("Shimmed: \(c.shimmedDylibs)").font(.system(size: 12)).foregroundStyle(Desk.accent)
                            Text("Bundled: \(c.bundledDylibs)").font(.system(size: 12)).foregroundStyle(Desk.dim)
                            if c.missingDylibs > 0 {
                                Text("Missing: \(c.missingDylibs)").font(.system(size: 12, weight: .semibold)).foregroundStyle(Desk.warn)
                            }
                        }
                        if !c.missingList.isEmpty {
                            Text("Missing: \(c.missingList)")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Desk.warn)
                                .textSelection(.enabled)
                        }
                        if c.missingSymbols > 0 {
                            Text("API gaps: \(c.missingSymbols) of \(c.importedSymbols) imports unresolved")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Desk.warn)
                            if !c.gapSummary.isEmpty {
                                Text(c.gapSummary)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Desk.dim)
                                    .textSelection(.enabled)
                            }
                            if !c.gapList.isEmpty {
                                Text(c.gapList)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(Desk.warn)
                                    .textSelection(.enabled)
                            }
                        } else if c.importedSymbols > 0 {
                            Text("API coverage: all \(c.importedSymbols) checked imports resolved")
                                .font(.system(size: 12))
                                .foregroundStyle(Desk.good)
                        }
                    } else {
                        Text(L10n.text("Inspecting Mach-O imports…"))
                            .font(.system(size: 13)).foregroundStyle(Desk.dim)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(17).deskCard()
                .task(id: app.url) {
                    let url = app.url
                    let inspected = await Task.detached(priority: .utility) {
                        MacAppCompat.inspect(url: url)
                    }.value
                    await MainActor.run { self.compat = inspected }
                }

                if app.canRun {
                    HStack(spacing: 10) {
                        Button(running ? L10n.text("Running…") : L10n.text("Run")) { run() }
                            .buttonStyle(DeskButtonStyle()).disabled(running)
                        Button(L10n.text("Reset Slots")) {
                            henge_tl_reset_cli_slots()
                        }
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .background(Desk.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(Desk.accent)
                        .disabled(running)
                    }
                    .padding(.top, 16)
                    Text(L10n.text("CLI tools can run multiple times per session with automatic JIT slot recycling."))
                        .font(.system(size: 13)).foregroundStyle(Desk.dim).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                    if result != nil || !output.isEmpty {
                        DeskHeading(L10n.text("Output"))
                        VStack(alignment: .leading, spacing: 8) {
                            Text(output.isEmpty ? L10n.text("(No output)") : output)
                                .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let result { Text(result.text).font(.system(size: 13, weight: .semibold)).foregroundStyle(Desk.dim) }
                        }
                        .padding(17).deskCard()
                    }
                }
                if app.canOpenWindowed {
                    DeskHeading(L10n.text("Launch Profile"))
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 12) {
                            let currentRAMMB = min(max(Device.memoryChoicesMB.lowerBound, poolMB), Device.memoryChoicesMB.upperBound)
                            HStack(alignment: .firstTextBaseline) {
                                Text(GuestRAMBudget.text(currentRAMMB))
                                    .font(.system(size: 26, weight: .bold))
                                Spacer()
                                Text(Entitlements.increasedMemory ? L10n.text("Max memory active") : L10n.text("Max memory not unlocked"))
                                    .font(.system(size: 13))
                                    .foregroundStyle(Entitlements.increasedMemory ? Desk.dim : Desk.warn)
                                    .multilineTextAlignment(.trailing)
                            }
                            Stepper(
                                L10n.text("Memory Capacity"),
                                value: Binding(
                                    get: { currentRAMMB },
                                    set: { poolMB = $0 }
                                ),
                                in: Device.memoryChoicesMB,
                                step: GuestRAMBudget.stepMB
                            )
                            .font(.system(size: 16))
                            HStack(spacing: 8) {
                                ForEach(Device.quickRAMChoicesGB, id: \.self) { gb in
                                    let selected = currentRAMMB == gb * 1024
                                    Button("\(gb) GB") {
                                        poolMB = gb * 1024
                                    }
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(selected ? Desk.accent : Desk.raised.opacity(0.6), in: Capsule())
                                    .foregroundStyle(selected ? Color.white : Desk.text)
                                }
                            }
                            Button {
                                poolMB = Device.adaptiveGuestRAMMB
                            } label: {
                                Label(
                                    Device.memoryBudget.physicalRAMMB > Device.memoryChoicesMB.upperBound
                                        ? L10n.text("Allocate Max Limit (16 GB)")
                                        : L10n.format("Allocate All Physical RAM (%@)", String(describing: GuestRAMBudget.text(Device.adaptiveGuestRAMMB))),
                                    systemImage: "memorychip.fill"
                                )
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Desk.accentLight)
                            }
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 12) {
                            Stepper(
                                value: $cpuCores,
                                in: 0...16,
                                step: 1
                            ) {
                                HStack {
                                    Text(L10n.text("CPU Cores")).font(.system(size: 16))
                                    Spacer()
                                    Text(cpuCores == 0 ? L10n.text("Auto") : L10n.format("%@ Cores", String(describing: cpuCores)))
                                        .font(.system(size: 16, weight: .semibold))
                                }
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach([0, 4, 6, 8, 10], id: \.self) { count in
                                        let selected = cpuCores == count
                                        Button(count == 0 ? L10n.text("Auto") : L10n.format("%@ Cores", String(describing: count))) {
                                            cpuCores = count
                                        }
                                        .font(.system(size: 13, weight: .semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(selected ? Desk.accent : Desk.raised.opacity(0.6), in: Capsule())
                                        .foregroundStyle(selected ? Color.white : Desk.text)
                                    }
                                }
                            }
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 12) {
                            Stepper(
                                value: $gpuCores,
                                in: 0...20,
                                step: 1
                            ) {
                                HStack {
                                    Text(L10n.text("GPU Cores")).font(.system(size: 16))
                                    Spacer()
                                    Text(gpuCores == 0 ? L10n.text("Auto") : L10n.format("%@ Cores", String(describing: gpuCores)))
                                        .font(.system(size: 16, weight: .semibold))
                                }
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach([0, 6, 8, 10], id: \.self) { count in
                                        let selected = gpuCores == count
                                        Button(count == 0 ? L10n.text("Auto") : L10n.format("%@ Cores", String(describing: count))) {
                                            gpuCores = count
                                        }
                                        .font(.system(size: 13, weight: .semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(selected ? Desk.accent : Desk.raised.opacity(0.6), in: Capsule())
                                        .foregroundStyle(selected ? Color.white : Desk.text)
                                    }
                                }
                            }
                            Text(L10n.text("Hardware Metal cores cannot be disabled; GPU count spoofs system_profiler. Use resolution below to reduce real GPU load."))
                                .font(.system(size: 12)).foregroundStyle(Desk.dim)
                        }
                    }
                    .padding(17).deskCard()

                    DeskHeading(L10n.text("Display Resolution"))
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(L10n.text("Auto (Match Device)"), isOn: $resAuto)
                            .font(.system(size: 16))
                        if !resAuto {
                            Toggle(L10n.text("Retina Scaling (2×)"), isOn: $resRetina)
                                .font(.system(size: 15))
                            let resolutionGroups: [(String, [(String, Int, Int)])] = [
                                ("iPad Pro 13″ (M5)", [("100%", 2752, 2064), ("60%", 1652, 1238), ("50%", 1376, 1032)]),
                                ("iPad Pro 11″ (M5)", [("100%", 2420, 1668), ("60%", 1452, 1002), ("50%", 1210, 834)]),
                                ("iPad mini (A20 Pro)", [("100%", 2316, 1512), ("60%", 1390, 908), ("50%", 1158, 756)]),
                                ("iPhone Duo (Unfolded)", [("100%", 2670, 1878), ("60%", 1602, 1128), ("50%", 1336, 940)]),
                                ("iPhone 18 Pro", [("100%", 2622, 1206), ("60%", 1574, 724), ("50%", 1312, 604)]),
                                ("iPhone 18 Pro Max", [("100%", 2868, 1320), ("60%", 1720, 792), ("50%", 1434, 660)])
                            ]
                            ForEach(resolutionGroups, id: \.0) { group in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(group.0)
                                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Desk.dim)
                                    HStack(spacing: 8) {
                                        ForEach(group.1, id: \.0) { step in
                                            let isMatch = effectiveResW == step.1 && effectiveResH == step.2
                                            Button {
                                                resW = step.1
                                                resH = step.2
                                                customWidthText = "\(step.1)"
                                                customHeightText = "\(step.2)"
                                            } label: {
                                                VStack(spacing: 2) {
                                                    Text(step.0).font(.system(size: 12, weight: .bold))
                                                    Text("\(step.1)×\(step.2)").font(.system(size: 11, design: .monospaced))
                                                }
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 8)
                                                .background(isMatch ? Desk.accent : Desk.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                                .foregroundStyle(isMatch ? Color.white : Desk.text)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                            Divider().padding(.vertical, 2)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(L10n.text("Custom Resolution"))
                                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Desk.dim)
                                HStack(spacing: 8) {
                                    TextField("Width", text: $customWidthText)
                                        .keyboardType(.numberPad)
                                        .font(.system(size: 14, design: .monospaced))
                                        .padding(.horizontal, 10).padding(.vertical, 8)
                                        .background(Desk.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    Text("×").font(.system(size: 15, weight: .semibold)).foregroundStyle(Desk.dim)
                                    TextField("Height", text: $customHeightText)
                                        .keyboardType(.numberPad)
                                        .font(.system(size: 14, design: .monospaced))
                                        .padding(.horizontal, 10).padding(.vertical, 8)
                                        .background(Desk.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    Button(L10n.text("Apply")) {
                                        if let w = Int(customWidthText.trimmingCharacters(in: .whitespaces)),
                                           let h = Int(customHeightText.trimmingCharacters(in: .whitespaces)),
                                           w >= 640, w <= 5120, h >= 480, h <= 3200 {
                                            resW = w
                                            resH = h
                                        }
                                    }
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(.horizontal, 14).padding(.vertical, 8)
                                    .background(Desk.accent, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .foregroundStyle(Color.white)
                                }
                            }
                            .onAppear {
                                if customWidthText.isEmpty { customWidthText = "\(effectiveResW)" }
                                if customHeightText.isEmpty { customHeightText = "\(effectiveResH)" }
                            }
                            Text(L10n.format("Active resolution: %@ × %@ (%@).", String(effectiveResW), String(effectiveResH), resRetina ? "2× Retina" : "1:1 pixels"))
                                .font(.system(size: 13)).foregroundStyle(Desk.dim)
                        }
                    }
                    .padding(17).deskCard()

                    DeskHeading(L10n.text("Compatibility"))
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(L10n.text("Isolated Home Folder"), isOn: $isolatedHome)
                            .font(.system(size: 15))
                        Text(L10n.text("Stores this app's Documents, Preferences, and Application Support in its own folder instead of Shared/MacHome."))
                            .font(.system(size: 12)).foregroundStyle(Desk.dim)

                        Divider()

                        Toggle(L10n.text("Spoof Third-Party Gamepads as Xbox One"), isOn: $spoofXboxController)
                            .font(.system(size: 15))

                        Divider()

                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.text("Custom Launch Arguments"))
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Desk.dim)
                            TextField("--windowed --launcher-skip", text: $customArgs)
                                .font(.system(size: 13, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .background(Desk.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.text("Environment Variables (KEY=VALUE per line)"))
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Desk.dim)
                            TextField("SteamAppId=1091500", text: $customEnv, axis: .vertical)
                                .lineLimit(2...5)
                                .font(.system(size: 13, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .background(Desk.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                    }
                    .padding(17).deskCard()

                    Button(L10n.text("Open Window (Experimental)")) {
                        saveAppProfile()
                        let clampedMB = min(max(Device.memoryChoicesMB.lowerBound, poolMB), Device.memoryChoicesMB.upperBound)
                        setenv("TL_MEM_MB", String(clampedMB), 1)
                        setenv("TL_MEM_GB", String(max(1, clampedMB / 1024)), 1)
                        setenv("TL_CYBERPUNK_POOL_MB", String(clampedMB), 1)
                        setenv("TL_CYBERPUNK_POOL_GB", String(max(4, min(16, (clampedMB / 4096) * 4))), 1)
                        if cpuCores > 0 { setenv("TL_CPU_CORES", String(cpuCores), 1) } else { unsetenv("TL_CPU_CORES") }
                        if gpuCores > 0 { setenv("TL_GPU_CORES", String(gpuCores), 1) } else { unsetenv("TL_GPU_CORES") }
                        setenv("HENGE_TL_GC_SPOOF", spoofXboxController ? "1" : "0", 1)
                        if isolatedHome {
                            let homeURL = isolatedHomeDirectory
                            try? FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
                            setenv("HENGE_TL_HOME", homeURL.path, 1)
                        } else {
                            unsetenv("HENGE_TL_HOME")
                        }
                        let trimmedArgs = customArgs.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedArgs.isEmpty {
                            setenv("HENGE_TL_EXTRA_ARGS", trimmedArgs, 1)
                        } else {
                            unsetenv("HENGE_TL_EXTRA_ARGS")
                        }
                        for rawLine in customEnv.split(whereSeparator: \.isNewline) {
                            let line = rawLine.trimmingCharacters(in: .whitespaces)
                            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
                            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                            let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                            if !key.isEmpty { setenv(key, val, 1) }
                        }
                        HengeLog.log("macapps", "profile pool=\(GuestRAMBudget.text(clampedMB)) (\(clampedMB)MB) cpu=\(cpuCores) gpu=\(gpuCores) res=\(resAuto ? "auto" : "\(effectiveResW)x\(effectiveResH)") retina=\(resRetina) isolatedHome=\(isolatedHome)")
                        showScreen = true
                    }
                        .buttonStyle(DeskButtonStyle()).disabled(henge_tl_ran_program() != 0).padding(.top, 12)
                    Text(L10n.text("Only one app can run per iDream launch. Tap to left-click, scroll with one finger, drag with two fingers, and long-press to right-click; use the keyboard button to type. Swipe up to force-quit iDream when finished."))
                        .font(.system(size: 13)).foregroundStyle(Desk.dim).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                }
                Button(L10n.text("Delete"), role: .destructive) { confirmDelete = true }.padding(.top, 24)
            }
            .padding(.horizontal, 16).padding(.vertical, 12).deskColumn()
        }
        .background(Desk.page)
        .navigationTitle(app.name)
        .onAppear { loadAppProfile() }
        .onDisappear { saveAppProfile() }
        .fullScreenCover(isPresented: $showScreen) { MacAppScreen(app: app) }
        .confirmationDialog(L10n.format("Delete \"%@\"?", app.name), isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(L10n.text("Delete"), role: .destructive) { store.delete(app); dismiss() }
        }
    }

    private func run() {
        running = true
        result = nil
        output = ""
        let exe = app.executable, out = MacAppsStore.output(for: app)
        HengeLog.log("macapps", "running \(app.name) (\(exe))")
        Task.detached(priority: .userInitiated) {
            var err = [CChar](repeating: 0, count: 512)
            let rc = henge_tl_run(exe, out.path, &err, err.count)
            let text = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
            let why = String(cString: err)
            HengeLog.log("macapps", "\(exe) returned \(rc)\(why.isEmpty ? "" : ": \(why)")")
            await MainActor.run {
                output = String(text.suffix(20000))
                result = rc == -1 && !why.isEmpty ? .failed(why) : .finished(Int(rc))
                running = false
            }
        }
    }
}
