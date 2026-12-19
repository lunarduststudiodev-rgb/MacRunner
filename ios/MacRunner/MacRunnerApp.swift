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
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system

    var body: some View {
        TabView {
            MacAppsView()
                .tabItem {
                    Label(L10n.text("Mac Apps"), systemImage: "macwindow")
                }

            NavigationStack {
                MacRunnerSettingsView()
            }
            .tabItem {
                Label(L10n.text("Settings"), systemImage: "gearshape")
            }
        }
        .background(WindowStyle(style: appearance.style))
    }
}

private struct MacRunnerSettingsView: View {
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @State private var shareAnchorView: UIView?
    @State private var shareErrorMessage: String?

    var body: some View {
        Form {
            Section {
                HStack {
                    Text(L10n.text("JIT Status"))
                    Spacer()
                    let jitOn = henge_ios_jit_is_available()
                    Text(jitOn ? L10n.text("Enabled") : L10n.text("Not Enabled"))
                        .foregroundStyle(jitOn ? .green : .secondary)
                }
                NavigationLink(L10n.text("JIT Setup & Pairing")) {
                    JITSetupFlow()
                }
                NavigationLink(L10n.text("More RAM (Memory Quota)")) {
                    MoreRamView()
                }
            } header: {
                Text(L10n.text("Runtime"))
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
                    HStack {
                        Label(L10n.text("Share diagnostic log"), systemImage: "square.and.arrow.up")
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .background(
                    MacRunnerShareAnchorView { view in
                        shareAnchorView = view
                    }
                )
            } header: {
                Text(L10n.text("Diagnostics"))
            } footer: {
                Text(L10n.text("Exports a snapshot of the runtime log for debugging app compatibility."))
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
            MacRunnerLogSharePresenter.present(fileURL: snapshotURL, sourceView: shareAnchorView)
        } catch {
            shareErrorMessage = error.localizedDescription
        }
    }
}

private struct MacRunnerShareAnchorView: UIViewRepresentable {
    let onResolve: (UIView) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        DispatchQueue.main.async { onResolve(view) }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async { onResolve(uiView) }
    }
}

private enum MacRunnerLogSharePresenter {
    static func present(fileURL: URL, sourceView: UIView?) {
        guard let presenter = topViewController() else { return }
        let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            if let sourceView, sourceView.window != nil {
                popover.sourceView = presenter.view
                popover.sourceRect = sourceView.convert(sourceView.bounds, to: presenter.view)
            } else {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
        }
        presenter.present(activity, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.first(where: { $0.activationState == .foregroundActive })?.windows.first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
