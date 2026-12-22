import SwiftUI
import UIKit
import Foundation

// MARK: - Catalog model

struct StoreCatalog: Codable {
    let name: String?
    let version: Int?
    let updated: String?
    let apps: [StoreApp]
}

struct StoreApp: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let bundleID: String?
    let subtitle: String?
    let description: String?
    let category: String?
    let version: String?
    let size: Int64?
    let downloadURL: String
    let icon: String?
    let tint: String?
    let featured: Bool?
    let verified: String?
    let sourceName: String?
}

enum StoreInstallState: Equatable {
    case downloading(received: Int64, expected: Int64)
    case importing
    case failed(String)
}

// MARK: - Store manager

@MainActor
final class MacStore: ObservableObject {
    static let shared = MacStore()
    static let defaultCatalogURL = URL(string: "https://raw.githubusercontent.com/lunarduststudiodev-rgb/MacRunner/main/store.json")!

    @Published private(set) var apps: [StoreApp] = []
    @Published private(set) var states: [String: StoreInstallState] = [:]
    @Published private(set) var loading = false
    @Published private(set) var refreshedAt: Date?
    @Published var error: String?

    private var downloads: [String: StoreDownload] = [:]
    private var tokens: [String: Int] = [:]
    private var didLoad = false

    private var cacheURL: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("MacRunnerStore", isDirectory: true).appendingPathComponent("catalog.json")
    }

    private var catalogURL: URL {
        if let s = UserDefaults.standard.string(forKey: "henge.store.catalogURL"),
           !s.isEmpty, let url = URL(string: s) {
            return url
        }
        return Self.defaultCatalogURL
    }

    func load(force: Bool = false) async {
        guard !loading else { return }
        if apps.isEmpty, let data = try? Data(contentsOf: cacheURL),
           let catalog = try? JSONDecoder().decode(StoreCatalog.self, from: data) {
            apps = catalog.apps
        }
        if !force, didLoad, !apps.isEmpty { return }
        loading = true
        error = nil
        defer { loading = false }

        var request = URLRequest(url: catalogURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 25
        request.setValue("MacRunner Store", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw NSError(domain: "MacStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "The store returned an unexpected response."])
            }
            let catalog = try JSONDecoder().decode(StoreCatalog.self, from: data)
            apps = catalog.apps
            refreshedAt = Date()
            didLoad = true
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: .atomic)
        } catch {
            if apps.isEmpty {
                self.error = "Couldn't load the store: \(error.localizedDescription)"
            }
        }
    }

    func state(for app: StoreApp) -> StoreInstallState? { states[app.id] }

    func install(_ app: StoreApp) {
        guard downloads[app.id] == nil else { return }
        guard let url = URL(string: app.downloadURL) else {
            states[app.id] = .failed("Invalid download link.")
            return
        }
        let token = (tokens[app.id] ?? 0) + 1
        tokens[app.id] = token
        states[app.id] = .downloading(received: 0, expected: app.size ?? 0)
        error = nil

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MacRunnerStoreDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(Self.fileName(for: app, url: url))
        try? FileManager.default.removeItem(at: dest)

        let download = StoreDownload(
            url: url,
            destination: dest,
            onProgress: { [weak self] received, expected in
                Task { @MainActor in
                    guard let self, self.tokens[app.id] == token, case .downloading = self.states[app.id] else { return }
                    let expectedSize = expected > 0 ? expected : (app.size ?? 0)
                    self.states[app.id] = .downloading(received: received, expected: expectedSize)
                }
            },
            completion: { [weak self] result in
                Task { @MainActor in self?.finished(app, token: token, result: result) }
            }
        )
        downloads[app.id] = download
        download.start()
        HengeLog.log("store", "download start \(app.name) \(url.absoluteString)")
    }

    func cancel(_ app: StoreApp) {
        tokens[app.id] = (tokens[app.id] ?? 0) + 1
        downloads[app.id]?.cancel()
        downloads[app.id] = nil
        states[app.id] = nil
        HengeLog.log("store", "download cancelled \(app.name)")
    }

    private func finished(_ app: StoreApp, token: Int, result: Result<URL, Error>) {
        guard tokens[app.id] == token else { return }
        downloads[app.id] = nil
        switch result {
        case .success(let file):
            states[app.id] = .importing
            HengeLog.log("store", "download complete \(app.name) -> \(file.lastPathComponent); importing")
            Task { @MainActor in
                let trouble = await MacAppsStore.shared.importDownloaded(file, deleteAfter: true)
                guard self.tokens[app.id] == token else { return }
                if let trouble {
                    self.states[app.id] = .failed(trouble)
                    HengeLog.log("store", "import failed \(app.name): \(trouble)")
                } else {
                    self.states[app.id] = nil
                    HengeLog.log("store", "installed \(app.name)")
                }
            }
        case .failure(let error):
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                states[app.id] = nil
            } else {
                states[app.id] = .failed(error.localizedDescription)
                HengeLog.log("store", "download failed \(app.name): \(error.localizedDescription)")
            }
        }
    }

    nonisolated static func fileName(for app: StoreApp, url: URL) -> String {
        var name = url.lastPathComponent
        if name.isEmpty { name = app.id + ".dmg" }
        if !name.contains(".") { name += ".dmg" }
        let safe = name.map { c -> Character in
            "/\\:\0".contains(c) ? "_" : c
        }
        return String(safe)
    }

    nonisolated static func installedApp(for item: StoreApp, in library: [MacApp]) -> MacApp? {
        library.first { app in
            if let bid = item.bundleID, !bid.isEmpty, app.identifier.caseInsensitiveCompare(bid) == .orderedSame {
                return true
            }
            return app.name.caseInsensitiveCompare(item.name) == .orderedSame
        }
    }
}

// MARK: - Downloader

final class StoreDownload: NSObject, URLSessionDownloadDelegate {
    private let url: URL
    private let destination: URL
    private let onProgress: (Int64, Int64) -> Void
    private let completion: (Result<URL, Error>) -> Void
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var finished = false

    init(url: URL, destination: URL, onProgress: @escaping (Int64, Int64) -> Void,
         completion: @escaping (Result<URL, Error>) -> Void) {
        self.url = url
        self.destination = destination
        self.onProgress = onProgress
        self.completion = completion
    }

    func start() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        self.session = session
        let task = session.downloadTask(with: url)
        self.task = task
        task.resume()
    }

    func cancel() {
        task?.cancel()
        session?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: location, to: destination)
            complete(.success(destination))
        } catch {
            complete(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if finished { return }
        if let error {
            complete(.failure(error))
        } else {
            complete(.failure(NSError(domain: "MacStore", code: 2,
                                      userInfo: [NSLocalizedDescriptionKey: "The download finished without a file."])))
        }
    }

    private func complete(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        session?.finishTasksAndInvalidate()
        let callback = completion
        DispatchQueue.main.async { callback(result) }
    }
}

// MARK: - Store UI

private func storeColor(_ hex: String?, fallback: Color) -> Color {
    guard let raw = hex?.trimmingCharacters(in: CharacterSet(charactersIn: "#")),
          raw.count == 6, let value = UInt32(raw, radix: 16) else { return fallback }
    return Color(.sRGB,
                 red: Double((value >> 16) & 0xFF) / 255.0,
                 green: Double((value >> 8) & 0xFF) / 255.0,
                 blue: Double(value & 0xFF) / 255.0,
                 opacity: 1.0)
}

struct StoreAppIcon: View {
    let app: StoreApp
    let size: CGFloat

    var body: some View {
        let base = storeColor(app.tint, fallback: Color(red: 0.10, green: 0.45, blue: 0.91))
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(LinearGradient(colors: [base, base.opacity(0.72)], startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: app.icon ?? "shippingbox.fill")
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
        }
        .frame(width: size, height: size)
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
    }
}

struct StoreInstallRow: View {
    let app: StoreApp
    let p: M3Palette
    @ObservedObject private var store = MacStore.shared
    @ObservedObject private var library = MacAppsStore.shared

    var body: some View {
        if let state = store.state(for: app) {
            switch state {
            case .downloading(let received, let expected):
                HStack(spacing: 8) {
                    if expected > 0 {
                        ProgressView(value: Double(min(received, expected)), total: Double(expected))
                            .tint(p.primary)
                            .frame(width: 110)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(downloadText(received: received, expected: expected))
                        .font(.system(size: 11))
                        .foregroundStyle(p.textSecondary)
                        .lineLimit(1)
                    Button { store.cancel(app) } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 17))
                            .foregroundStyle(p.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel download")
                }
            case .importing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Installing…")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(p.textSecondary)
                }
            case .failed(let message):
                VStack(alignment: .leading, spacing: 5) {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(p.dangerFg)
                        .lineLimit(3)
                    Button { store.install(app) } label: {
                        Label("Try Again", systemImage: "arrow.clockwise")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(p.onPrimary)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(p.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        } else if MacStore.installedApp(for: app, in: library.apps) != nil {
            Label("Installed in Library", systemImage: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.successFg)
        } else {
            Button { store.install(app) } label: {
                Label("Get", systemImage: "arrow.down.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.onPrimary)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(p.primary, in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private func downloadText(received: Int64, expected: Int64) -> String {
        let rx = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
        if expected > 0 {
            let pct = Int((Double(min(received, expected)) / Double(expected)) * 100.0)
            return "\(pct)% of \(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file))"
        }
        return rx
    }
}

struct StoreAppCard: View {
    let app: StoreApp
    let p: M3Palette
    let onOpen: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Button(action: onOpen) {
                StoreAppIcon(app: app, size: 60)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 6) {
                Button(action: onOpen) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(app.name)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(p.textPrimary)
                            .lineLimit(1)
                        if app.featured == true {
                            Text("FEATURED")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(p.onPrimaryContainer)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(p.primaryContainer, in: Capsule())
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(p.textSecondary)
                    }
                }
                .buttonStyle(.plain)

                if let subtitle = app.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(p.textSecondary)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    if let category = app.category, !category.isEmpty {
                        metaChip(category)
                    }
                    if let version = app.version, !version.isEmpty {
                        metaChip("v\(version)")
                    }
                    if let size = app.size, size > 0 {
                        metaChip(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    }
                    if let source = app.sourceName, !source.isEmpty {
                        metaChip(source)
                    }
                }

                if let description = app.description, !description.isEmpty {
                    Text(description)
                        .font(.system(size: 12))
                        .foregroundStyle(p.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                StoreInstallRow(app: app, p: p).padding(.top, 2)
            }
        }
        .padding(16)
        .background(p.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(p.outline, lineWidth: 1))
    }

    private func metaChip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(p.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(p.surfaceHigh, in: Capsule())
    }
}

struct StoreAppDetail: View {
    let app: StoreApp
    let p: M3Palette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 16) {
                        StoreAppIcon(app: app, size: 84)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(app.name)
                                .font(.system(size: 25, weight: .bold))
                                .foregroundStyle(p.textPrimary)
                            if let subtitle = app.subtitle, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.system(size: 14))
                                    .foregroundStyle(p.textSecondary)
                            }
                            if let verified = app.verified, !verified.isEmpty {
                                Label(verified, systemImage: "checkmark.seal.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(p.successFg)
                            }
                        }
                        Spacer(minLength: 0)
                    }

                    StoreInstallRow(app: app, p: p)

                    if let description = app.description, !description.isEmpty {
                        Text(description)
                            .font(.system(size: 14))
                            .foregroundStyle(p.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        if let version = app.version, !version.isEmpty {
                            infoRow("Version", version)
                        }
                        if let category = app.category, !category.isEmpty {
                            infoRow("Category", category)
                        }
                        if let size = app.size, size > 0 {
                            infoRow("Download", ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        }
                        if let bundleID = app.bundleID, !bundleID.isEmpty {
                            infoRow("Bundle ID", bundleID)
                        }
                        if let source = app.sourceName, !source.isEmpty {
                            infoRow("Source", source)
                        }
                    }
                    .padding(15)
                    .background(p.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    Text("Downloads come directly from the developer's official release. The app is imported into your Mac Apps library after downloading and can be launched from MacRunner like any other imported app.")
                        .font(.system(size: 12))
                        .foregroundStyle(p.textSecondary)
                }
                .padding(20)
            }
            .background(p.canvas)
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func infoRow(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name)
                .font(.system(size: 12))
                .foregroundStyle(p.textSecondary)
                .frame(width: 78, alignment: .leading)
            Text(value)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(p.textPrimary)
            Spacer(minLength: 0)
        }
    }
}

struct MacStoreView: View {
    let p: M3Palette
    @ObservedObject private var store = MacStore.shared
    @State private var query = ""
    @State private var category = "All"
    @State private var selected: StoreApp?

    private var categories: [String] {
        var seen = Set<String>()
        var out = ["All"]
        for app in store.apps {
            let c = (app.category ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !c.isEmpty && seen.insert(c).inserted { out.append(c) }
        }
        return out
    }

    private var filteredApps: [StoreApp] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.apps.filter { app in
            let matchesCategory = category == "All" || (app.category ?? "").caseInsensitiveCompare(category) == .orderedSame
            let matchesQuery = q.isEmpty
                || app.name.localizedCaseInsensitiveContains(q)
                || (app.subtitle ?? "").localizedCaseInsensitiveContains(q)
                || (app.description ?? "").localizedCaseInsensitiveContains(q)
                || (app.category ?? "").localizedCaseInsensitiveContains(q)
            return matchesCategory && matchesQuery
        }.sorted { a, b in
            let fa = a.featured ?? false, fb = b.featured ?? false
            if fa != fb { return fa }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Mac Apps Store")
                            .font(.system(size: 25, weight: .bold))
                            .foregroundStyle(p.textPrimary)
                        Text("Curated Mac apps for MacRunner, downloaded from each developer's official release.")
                            .font(.system(size: 13))
                            .foregroundStyle(p.textSecondary)
                    }
                    Spacer()
                    Button {
                        Task { await store.load(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(p.primary)
                            .frame(width: 38, height: 38)
                            .background(p.surface, in: Circle())
                            .overlay(Circle().stroke(p.outline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.loading)
                }

                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(p.textSecondary)
                    TextField("Search the store…", text: $query)
                        .font(.system(size: 14))
                        .foregroundStyle(p.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(p.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(p.surface, in: Capsule())
                .overlay(Capsule().stroke(p.outline, lineWidth: 1))

                if categories.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(categories, id: \.self) { item in
                                let active = category == item
                                Button { category = item } label: {
                                    Text(item)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(active ? p.onPrimaryContainer : p.textSecondary)
                                        .padding(.horizontal, 12).padding(.vertical, 7)
                                        .background(active ? p.primaryContainer : p.surface, in: Capsule())
                                        .overlay(Capsule().stroke(active ? Color.clear : p.outline, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if store.loading && store.apps.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView().tint(p.primary)
                        Text("Loading the store…")
                            .font(.system(size: 13))
                            .foregroundStyle(p.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                    .background(p.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }

                if let error = store.error, store.apps.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(p.dangerFg)
                        Button("Try Again") {
                            Task { await store.load(force: true) }
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(p.onPrimary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(p.primary, in: Capsule())
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                    .background(p.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }

                if filteredApps.isEmpty && !store.loading && store.error == nil {
                    VStack(spacing: 8) {
                        Image(systemName: "bag")
                            .font(.system(size: 30))
                            .foregroundStyle(p.textSecondary)
                        Text(store.apps.isEmpty ? "No apps in the store yet" : "No apps match your search")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(p.textPrimary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                }

                ForEach(filteredApps) { app in
                    StoreAppCard(app: app, p: p) { selected = app }
                }

                Text("Store catalog format v1 · Updates are delivered from the MacRunner repository. Only download apps you trust.")
                    .font(.system(size: 11))
                    .foregroundStyle(p.textSecondary)
                    .padding(.top, 4)
            }
            .padding(20)
        }
        .background(p.canvas)
        .onAppear { Task { await store.load() } }
        .sheet(item: $selected) { app in
            StoreAppDetail(app: app, p: p)
        }
    }
}
