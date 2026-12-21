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
            let desired = rl.rlim_max == RLIM_INFINITY ? target : min(target, rl.rlim_max)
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
                    MacAppsStore.shared.bring(in: url)
                } else {
                    MacRunnerLaunchRouter.shared.handleURL(url)
                }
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
        MacRunnerShellView()
            .preferredColorScheme(preferredScheme)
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
