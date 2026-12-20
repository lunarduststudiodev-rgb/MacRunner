import SwiftUI
import UIKit
import ImageIO
import AppIntents

// MARK: - Real macOS .icns Icon Loader & Cache

final class MacAppIconCache {
    static let shared = MacAppIconCache()
    private let cache = NSCache<NSString, UIImage>()

    func icon(for app: MacApp) -> UIImage? {
        let key = app.url.path as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard app.url.pathExtension.lowercased() == "app" else { return nil }
        guard let img = loadAppBundleIcon(appURL: app.url) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }

    private func loadAppBundleIcon(appURL: URL) -> UIImage? {
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        let plistURL = contents.appendingPathComponent("Info.plist")

        var candidates: [URL] = []
        if let dict = NSDictionary(contentsOf: plistURL) {
            for key in ["CFBundleIconFile", "CFBundleIconName"] {
                if let raw = dict[key] as? String, !raw.isEmpty {
                    let exact = resources.appendingPathComponent(raw)
                    candidates.append(exact)
                    if !raw.lowercased().hasSuffix(".icns") {
                        candidates.append(resources.appendingPathComponent(raw + ".icns"))
                    }
                    if !raw.lowercased().hasSuffix(".png") {
                        candidates.append(resources.appendingPathComponent(raw + ".png"))
                    }
                }
            }
        }

        if let items = try? FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil) {
            let icns = items.filter { $0.pathExtension.lowercased() == "icns" }
            candidates.append(contentsOf: icns)
        }

        let fm = FileManager.default
        for url in candidates where fm.fileExists(atPath: url.path) {
            if let img = decodeBestIcon(at: url) {
                return img
            }
        }
        return nil
    }

    private func decodeBestIcon(at url: URL) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return UIImage(contentsOfFile: url.path)
        }
        let count = CGImageSourceGetCount(src)
        if count <= 0 { return UIImage(contentsOfFile: url.path) }

        var bestIndex = 0
        var bestPixels = 0
        for i in 0..<count {
            if let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? Int,
               let h = props[kCGImagePropertyPixelHeight] as? Int {
                let pixels = w * h
                if pixels > bestPixels && w <= 512 {
                    bestPixels = pixels
                    bestIndex = i
                }
            }
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 256,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, bestIndex, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(src, bestIndex, nil) {
            return UIImage(cgImage: cg)
        }
        return UIImage(contentsOfFile: url.path)
    }
}

struct MacAppIconView: View {
    let app: MacApp
    let size: CGFloat
    let cornerRadius: CGFloat
    let fallbackBg: Color
    let fallbackFg: Color

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(fallbackBg)
                        .frame(width: size, height: size)
                    Image(systemName: app.kindSymbol)
                        .font(.system(size: size * 0.44, weight: .semibold))
                        .foregroundStyle(fallbackFg)
                }
            }
        }
        .task(id: app.id) {
            if let cached = MacAppIconCache.shared.icon(for: app) {
                image = cached
            } else {
                let loaded = await Task.detached(priority: .utility) {
                    MacAppIconCache.shared.icon(for: app)
                }.value
                image = loaded
            }
        }
    }
}

// MARK: - Launch Router (URL Scheme + Quick Actions + AppIntents)

@MainActor
final class MacRunnerLaunchRouter: ObservableObject {
    static let shared = MacRunnerLaunchRouter()
    @Published var pendingLaunchQuery: String?

    func shortcutURL(for app: MacApp) -> URL {
        let key = app.identifier.isEmpty ? app.name : app.identifier
        var comps = URLComponents()
        comps.scheme = "macrunner"
        comps.host = "launch"
        comps.queryItems = [URLQueryItem(name: "app", value: key)]
        return comps.url ?? URL(string: "macrunner://launch")!
    }

    func handleURL(_ url: URL) {
        guard url.scheme?.lowercased() == "macrunner",
              url.host?.lowercased() == "launch" else { return }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if let value = comps?.queryItems?.first(where: { $0.name == "app" || $0.name == "id" })?.value, !value.isEmpty {
            HengeLog.log("shortcut", "received launch URL for \(value)")
            pendingLaunchQuery = value
        }
    }

    func requestLaunch(query: String) {
        HengeLog.log("shortcut", "requested launch for \(query)")
        pendingLaunchQuery = query
    }

    func resolveApp(for query: String, in apps: [MacApp]) -> MacApp? {
        apps.first(where: { !$0.identifier.isEmpty && $0.identifier.caseInsensitiveCompare(query) == .orderedSame })
            ?? apps.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame })
            ?? apps.first(where: { $0.id == query })
    }

    func updateHomeScreenQuickActions(apps: [MacApp]) {
        let items = apps.prefix(4).map { app in
            UIApplicationShortcutItem(
                type: "com.lunardust.macrunner.launch",
                localizedTitle: app.name,
                localizedSubtitle: app.canRun ? "Run CLI Tool" : "Launch Mac App",
                icon: UIApplicationShortcutIcon(systemImageName: app.canRun ? "terminal" : "macwindow"),
                userInfo: ["app": (app.identifier.isEmpty ? app.name : app.identifier) as NSSecureCoding]
            )
        }
        UIApplication.shared.shortcutItems = items
    }
}

// MARK: - iOS AppIntents (Apple Shortcuts -> Add to Home Screen)

@available(iOS 16.0, *)
struct MacAppEntity: AppEntity, Identifiable {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Mac App"
    static var defaultQuery = MacAppEntityQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

@available(iOS 16.0, *)
struct MacAppEntityQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [MacAppEntity] {
        let all = await loadEntities()
        return all.filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [MacAppEntity] {
        await loadEntities()
    }

    private func loadEntities() async -> [MacAppEntity] {
        let apps = await MainActor.run { MacAppsStore.shared.apps }
        if !apps.isEmpty {
            return apps.map { MacAppEntity(id: $0.identifier.isEmpty ? $0.name : $0.identifier, name: $0.name) }
        }
        let folder = MacAppsStore.folder
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.pathExtension != "txt" }
            .compactMap(MacApp.init(url:))
            .map { MacAppEntity(id: $0.identifier.isEmpty ? $0.name : $0.identifier, name: $0.name) }
    }
}

@available(iOS 16.0, *)
struct LaunchMacAppIntent: AppIntent {
    static var title: LocalizedStringResource = "Launch Mac App"
    static var description = IntentDescription("Opens an imported macOS app directly in MacRunner.")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Mac App")
    var app: MacAppEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        MacRunnerLaunchRouter.shared.requestLaunch(query: app.id)
        return .result()
    }
}

@available(iOS 16.0, *)
struct MacRunnerAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: LaunchMacAppIntent(),
            phrases: [
                "Open \(\.$app) in \(.applicationName)",
                "Launch \(\.$app) with \(.applicationName)"
            ],
            shortTitle: "Launch Mac App",
            systemImageName: "macwindow"
        )
    }
}
