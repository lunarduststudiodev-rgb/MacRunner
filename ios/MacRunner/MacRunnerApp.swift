import SwiftUI
import UIKit
import AVFAudio

@main
struct MacRunnerApp: App {
    init() {
        HengeLog.start()
        HengeLog.logFootprint("app-launch")
        JITBootstrap.noteLaunchState()
        HengeLog.log("app", "increased memory limit: \(Entitlements.increasedMemory ? "yes" : "no"); extended addressing: \(Entitlements.extendedAddressing ? "yes" : "no"); limit \(Entitlements.memoryLimitAtLaunch >> 20) MB")
        JITBootstrap.installTrapGuard()
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
    }

    var body: some Scene {
        WindowGroup {
            AppLanguageScope {
                MacRunnerRootView()
            }
            .onOpenURL { url in
                HengeLog.log("app", "opened with \(url.absoluteString)")
            }
        }
    }
}

private struct MacRunnerRootView: View {
    enum Tab: Hashable { case apps, settings }
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var moreRam = MoreRamCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @State private var tab = Tab.apps

    var body: some View {
        TabView(selection: $tab) {
            MacAppsView()
                .tabItem {
                    Label(L10n.text("Mac Apps"), systemImage: "macwindow")
                }
                .tag(Tab.apps)

            NavigationStack {
                MacRunnerSettingsView()
            }
            .tabItem {
                Label(L10n.text("Settings"), systemImage: "gearshape")
            }
            .tag(Tab.settings)
        }
        .background(WindowStyle(style: appearance.style))
        .sheet(isPresented: $jit.showSetup) { JITSetupFlow() }
        .sheet(isPresented: $moreRam.showSheet) { MoreRamView() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            Task { await moreRam.autoUnlockOnLaunchIfNeeded() }
            jit.enableAtLaunchIfAsked()
            for _ in 0..<100 {
                guard !Task.isCancelled else { return }
                if JITBootstrap.prewarmed || JITBootstrap.isLive {
                    jit.objectWillChange.send()
                    return
                }
                if JITBootstrap.debuggedFlag || JITBootstrap.canGrantOwnJIT {
                    JITBootstrap.prewarm()
                    jit.objectWillChange.send()
                    return
                }
                do { try await Task.sleep(nanoseconds: 100_000_000) }
                catch { return }
            }
        }
        .onChange(of: jit.attachGeneration) { _ in
            JITBootstrap.prewarm()
        }
    }
}

private struct MacRunnerSettingsView: View {
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @AppStorage(JITCoordinator.autoEnableKey) private var jitAtLaunch = false
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var moreRam = MoreRamCoordinator.shared
    @State private var shareItem: ShareLogItem?
    @State private var copiedLog = false
    @State private var shareErrorMessage: String?

    var body: some View {
        Form {
            Section {
                LabeledContent(L10n.text("Status"), value: JITBootstrap.ready ? L10n.text("Enabled") : L10n.text("Disabled"))
                Button {
                    jit.showSetup = true
                } label: {
                    Label(JITBootstrap.ready ? L10n.text("JIT Setup & Pairing…") : L10n.text("Enable JIT…"), systemImage: "bolt.fill")
                }
                Toggle(L10n.text("Enable JIT at Launch"), isOn: $jitAtLaunch)
                Picker(L10n.text("JIT Method"), selection: $jit.method) {
                    ForEach(JITMethod.allCases) { method in
                        Text(method.title).tag(method)
                    }
                }
            } header: {
                Text(L10n.text("JIT Acceleration"))
            }

            Section {
                LabeledContent(
                    L10n.text("Memory Limit"),
                    value: "\(Entitlements.memoryLimitAtLaunch >> 20) MB (\(Entitlements.increasedMemory ? "Unlocked" : "Standard"))"
                )
                Button {
                    moreRam.showSheet = true
                } label: {
                    Label(
                        Entitlements.increasedMemory
                            ? L10n.text("Manage Memory Entitlement & GetMoreRam…")
                            : L10n.text("Unlock Max Memory (More RAM)…"),
                        systemImage: "memorychip"
                    )
                }
            } header: {
                Text(L10n.text("Memory"))
            }

            Section {
                Picker(L10n.text("Appearance"), selection: $appearance) {
                    ForEach(DeskAppearance.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
            } header: {
                Text(L10n.text("Appearance"))
            }

            Section {
                Button {
                    shareLog()
                } label: {
                    Label(L10n.text("Share diagnostic log"), systemImage: "square.and.arrow.up")
                }

                Button {
                    copyLog()
                } label: {
                    Label(
                        copiedLog ? L10n.text("Copied log to clipboard") : L10n.text("Copy diagnostic log"),
                        systemImage: copiedLog ? "checkmark" : "doc.on.doc"
                    )
                }
            } header: {
                Text(L10n.text("Diagnostics"))
            } footer: {
                Text(L10n.text("Exports or copies a snapshot of the runtime log for debugging app compatibility."))
            }

            Section {
                LabeledContent(L10n.text("Version"), value: appVersion)
                LabeledContent(L10n.text("License"), value: "GPL-3.0-or-later")
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("Attribution"))
                        .font(.footnote.weight(.semibold))
                    Text("Standalone macOS arm64 app runner derived from iDream (Jacob Salih) and Henge (Leviidev).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            } header: {
                Text(L10n.text("About MacRunner"))
            }
        }
        .navigationTitle(L10n.text("Settings"))
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(items: [item.url])
                .ignoresSafeArea()
        }
        .alert(L10n.text("Unable to Share Log"), isPresented: Binding(
            get: { shareErrorMessage != nil },
            set: { if !$0 { shareErrorMessage = nil } }
        )) {
            Button(L10n.text("OK"), role: .cancel) { shareErrorMessage = nil }
        } message: {
            Text(shareErrorMessage ?? "")
        }
    }

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.1"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }

    private func shareLog() {
        do {
            let snapshotURL = try HengeLog.prepareShareSnapshot()
            shareItem = ShareLogItem(url: snapshotURL)
        } catch {
            shareErrorMessage = error.localizedDescription
        }
    }

    private func copyLog() {
        do {
            let snapshotURL = try HengeLog.prepareShareSnapshot()
            let text = try String(contentsOf: snapshotURL, encoding: .utf8)
            UIPasteboard.general.string = text
            copiedLog = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                copiedLog = false
            }
        } catch {
            shareErrorMessage = error.localizedDescription
        }
    }
}

private struct ShareLogItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
