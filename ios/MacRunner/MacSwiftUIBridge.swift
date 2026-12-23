import SwiftUI
import UIKit

/// Native iOS SwiftUI bridge for guest macOS SwiftUI apps.
/// Intercepts `SwiftUI.App.main()`, `Color(nsColor:)`, and `Image(nsImage:)` with 100% ABI-exact Swift entry points,
/// extracts the guest Scene's root `View`, mounts a live `UIHostingController` into MacRunner's stage, and runs the
/// AppKit run loop so the guest app stays responsive.
enum MacSwiftUIBridge {
    @MainActor
    private static var retainedControllers: [UIViewController] = []

    /// Recursively inspects a `SwiftUI.Scene` value via `Mirror` to extract its primary `View`.
    /// Prioritizes `WindowGroup` / `Window` / `DocumentGroup` children over auxiliary scenes like `Settings` or `MenuBarExtra`.
    static func extractPrimaryView(from value: Any, depth: Int = 0) -> AnyView? {
        guard depth < 24 else { return nil }
        if let view = value as? any View {
            return eraseToAnyView(view)
        }
        let mirror = Mirror(reflecting: value)
        let children = Array(mirror.children)
        if children.isEmpty { return nil }

        // First pass: prefer main window scenes over auxiliary ones (Settings / MenuBarExtra).
        var deferred: [Any] = []
        for (label, child) in children {
            let typeName = String(describing: type(of: child))
            if typeName.contains("Settings") || typeName.contains("MenuBarExtra") || label == "settings" {
                deferred.append(child)
                continue
            }
            if let found = extractPrimaryView(from: child, depth: depth + 1) {
                return found
            }
        }
        for child in deferred {
            if let found = extractPrimaryView(from: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func eraseToAnyView<V: View>(_ view: V) -> AnyView {
        AnyView(view)
    }

    @MainActor
    static func runGuestScene<S: Scene>(_ scene: S) {
        let rootView = extractPrimaryView(from: scene) ?? AnyView(
            VStack(spacing: 12) {
                Image(systemName: "macwindow")
                    .font(.largeTitle)
                Text("SwiftUI App Active")
                    .font(.headline)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .foregroundColor(.white)
        )
        let controller = UIHostingController(rootView: rootView)
        controller.view.backgroundColor = .systemBackground
        retainedControllers.append(controller)
        let rawView = Unmanaged.passUnretained(controller.view).toOpaque()
        hk_swiftui_mount_hosted_view(rawView)
        hk_swiftui_run_app()
    }
}

public extension SwiftUI.App {
    /// ABI-identical replacement for `SwiftUI.App.main()` (`_$s7SwiftUI3AppPAAE4mainyyFZ`).
    @MainActor
    @_silgen_name("hk_swiftui_app_main")
    static func _hk_appMain() {
        let app = Self()
        MacSwiftUIBridge.runGuestScene(app.body)
    }
}

/// ABI-identical replacement for `SwiftUI.Color.init(nsColor:)` (`_$s7SwiftUI5ColorV7nsColorACSo7NSColorC_tcfC`).
@_silgen_name("hk_swiftui_color_from_nscolor")
public func _hk_colorFromNSColor(_ nsColor: __owned AnyObject) -> SwiftUI.Color {
    if let cg = hk_object_cgcolor(nsColor) {
        return SwiftUI.Color(cgColor: cg)
    }
    return SwiftUI.Color.clear
}

/// ABI-identical replacement for `SwiftUI.Image.init(nsImage:)` (`_$s7SwiftUI5ImageV7nsImageACSo7NSImageC_tcfC`).
@_silgen_name("hk_swiftui_image_from_nsimage")
public func _hk_imageFromNSImage(_ nsImage: __owned AnyObject) -> SwiftUI.Image {
    if let cg = hk_object_cgimage(nsImage) {
        return SwiftUI.Image(decorative: cg, scale: 1.0)
    }
    return SwiftUI.Image(systemName: "photo")
}
