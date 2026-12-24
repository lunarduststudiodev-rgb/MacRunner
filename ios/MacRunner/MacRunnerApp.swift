import SwiftUI
import UIKit
import AVFAudio
import Darwin

final class MacRunnerSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let item = connectionOptions.shortcutItem {
            handleShortcutItem(item)
        }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        handleShortcutItem(shortcutItem)
        completionHandler(true)
    }

    private func handleShortcutItem(_ item: UIApplicationShortcutItem) {
        guard item.type == "com.lunardust.macrunner.launch",
              let appQuery = item.userInfo?["app"] as? String,
              !appQuery.isEmpty else { return }
        Task { @MainActor in
            MacRunnerLaunchRouter.shared.requestLaunch(query: appQuery)
        }
    }
}

final class MacRunnerAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let item = options.shortcutItem,
           item.type == "com.lunardust.macrunner.launch",
           let appQuery = item.userInfo?["app"] as? String,
           !appQuery.isEmpty {
            Task { @MainActor in
                MacRunnerLaunchRouter.shared.requestLaunch(query: appQuery)
            }
        }
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = MacRunnerSceneDelegate.self
        return config
    }
}

@main
struct MacRunnerApp: App {
    @UIApplicationDelegateAdaptor(MacRunnerAppDelegate.self) private var appDelegate

    init() {
        HengeLog.start()
        var rl = rlimit()
        if getrlimit(RLIMIT_NOFILE, &rl) == 0 {
            let target: rlim_t = 4096
            let desired = min(target, rl.rlim_max)
            if rl.rlim_cur < desired {
                var updated = rlimit(rlim_cur: desired, rlim_max: rl.rlim_max)
                if setrlimit(RLIMIT_NOFILE, &updated) == 0 {
                    HengeLog.log("app", "raised RLIMIT_NOFILE \(rl.rlim_cur) -> \(desired)")
                }
            }
        }
        HengeLog.logFootprint("app-launch")
        JITBootstrap.noteLaunchState()
        HengeLog.log("app", "increased memory limit: \(Entitlements.increasedMemory ? "yes" : "no"); extended addressing: \(Entitlements.extendedAddressing ? "yes" : "no"); limit \(Entitlements.memoryLimitAtLaunch >> 20) MB")
        if !Entitlements.extendedAddressing && getenv("HENGE_TL_ELECTRON_MULTI") == nil {
            setenv("HENGE_TL_ELECTRON_SINGLE", "1", 0)
            HengeLog.log("app", "extended addressing absent: defaulting Electron apps to --single-process")
        }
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
                if url.isFileURL {
                    let ext = url.pathExtension.lowercased()
                    let isAppOrInstaller = ext == "dmg" || ext == "pkg" || ext == "app" || MacAppsStore.isTarArchive(url)
                    if isAppOrInstaller {
                        MacAppsStore.shared.bring(in: url)
                    } else {
                        var isDir: ObjCBool = false
                        let scoped = url.startAccessingSecurityScopedResource()
                        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                        if scoped { url.stopAccessingSecurityScopedResource() }
                        if exists && isDir.boolValue {
                            MacLinkedFoldersStore.shared.linkFolder(url)
                        } else {
                            MacLinkedFoldersStore.shared.importDocumentFile(url)
                        }
                    }
                } else {
                    MacRunnerLaunchRouter.shared.handleURL(url)
                }
            }
            .onAppear {
                MacLinkedFoldersStore.shared.prepare()
            }
        }
    }
}

private struct MacRunnerRootView: View {
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var moreRam = MoreRamCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system

    private var preferredScheme: ColorScheme? {
        switch appearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var body: some View {
        ZStack {
            MacRunnerShellView()

            if jit.showSetup {
                MacRunnerModalOverlay(onDismiss: { jit.showSetup = false }) {
                    JITSetupFlow()
                }
                .zIndex(200)
            }

            if moreRam.showSheet {
                MacRunnerModalOverlay(onDismiss: { moreRam.showSheet = false }) {
                    MoreRamView()
                }
                .zIndex(210)
            }
        }
        .toggleStyle(MacRunnerSwitchToggleStyle())
        .preferredColorScheme(preferredScheme)
        .background(WindowStyle(style: appearance.style))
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

private struct MacRunnerModalOverlay<Content: View>: View {
    let onDismiss: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            Color.black.opacity(0.5)
                .ignoresSafeArea()
                .onTapGesture { onDismiss() }

            content()
                .frame(maxWidth: 620, maxHeight: 720)
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.32), radius: 28, y: 12)
                .padding(24)
        }
        .transition(.opacity)
    }
}

/// Custom pill switch toggle style that always renders a crisp thumb knob and
/// clear ON/OFF state on iPadOS 27 (where native UISwitch Liquid Glass pills
/// can lose their white knob).
struct MacRunnerSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 12)
            Button {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.78)) {
                    configuration.isOn.toggle()
                }
            } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(configuration.isOn ? Color.accentColor : Color.secondary.opacity(0.28))
                        .frame(width: 50, height: 30)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 24, height: 24)
                        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                        .padding(3)
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(configuration.isOn ? "On" : "Off")
        }
    }
}

