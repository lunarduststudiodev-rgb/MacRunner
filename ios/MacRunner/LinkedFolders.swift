import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MacLinkedFolder: Identifiable, Hashable {
    let id: UUID
    let name: String
    let url: URL
    let isPersistent: Bool
    let isRemovable: Bool
}

private struct StoredLinkedFolderRecord: Codable {
    let id: UUID
    let name: String
    let bookmarkData: Data
}

/// Manages persistent security-scoped iPadOS folders shared with all translated macOS apps
/// (including Blender's custom File Browser), plus a quick-import `Documents/Files` staging folder.
@MainActor
final class MacLinkedFoldersStore: ObservableObject {
    static let shared = MacLinkedFoldersStore()

    @Published private(set) var folders: [MacLinkedFolder] = []
    @Published var lastNotice: String?
    @Published var lastError: String?

    private static let storageKey = "macrunner.linkedFolders.v1"
    private var records: [StoredLinkedFolderRecord] = []
    private var scopedURLs: [UUID: URL] = [:]
    private var sessionOnlyFolders: [MacLinkedFolder] = []

    static var documentsRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var filesFolder: URL {
        documentsRoot.appendingPathComponent("Files", isDirectory: true)
    }

    static var symlinksFolder: URL {
        documentsRoot.appendingPathComponent("iPad Folders", isDirectory: true)
    }

    static var sharedHomeFolder: URL {
        documentsRoot.appendingPathComponent("Shared/MacHome", isDirectory: true)
    }

    private init() {
        loadSavedRecords()
        restoreBookmarks()
        syncAll()
    }

    func prepare() {
        syncAll()
    }

    private func loadSavedRecords() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([StoredLinkedFolderRecord].self, from: data) else {
            records = []
            return
        }
        records = decoded
    }

    private func saveRecords() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    private func restoreBookmarks() {
        var active: [MacLinkedFolder] = []
        var updatedRecords = records
        var dirty = false

        for idx in updatedRecords.indices {
            let rec = updatedRecords[idx]
            var stale = false
            guard let url = try? URL(
                resolvingBookmarkData: rec.bookmarkData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) else {
                HengeLog.log("folders", "could not resolve saved bookmark for \(rec.name)")
                continue
            }

            let scoped = url.startAccessingSecurityScopedResource()
            if FileManager.default.fileExists(atPath: url.path) {
                if scoped { scopedURLs[rec.id] = url }
                if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                    updatedRecords[idx] = StoredLinkedFolderRecord(id: rec.id, name: rec.name, bookmarkData: fresh)
                    dirty = true
                }
                let removable = Self.detectRemovable(url)
                active.append(MacLinkedFolder(
                    id: rec.id,
                    name: rec.name,
                    url: url,
                    isPersistent: true,
                    isRemovable: removable
                ))
                HengeLog.log("folders", "restored linked iPad folder '\(rec.name)' -> \(url.path)")
            } else if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        if dirty {
            records = updatedRecords
            saveRecords()
        }
        folders = active + sessionOnlyFolders
    }

    @discardableResult
    func linkFolder(_ url: URL) -> Bool {
        lastError = nil
        lastNotice = nil

        let scoped = url.startAccessingSecurityScopedResource()
        let standardized = url.standardizedFileURL.path

        if let existing = folders.first(where: { $0.url.standardizedFileURL.path == standardized }) {
            if scoped && scopedURLs[existing.id] == nil {
                scopedURLs[existing.id] = url
            } else if scoped {
                url.stopAccessingSecurityScopedResource()
            }
            lastNotice = "“\(existing.name)” is already linked."
            syncAll()
            return true
        }

        // Verify directory access right away so we can surface any sandbox error clearly.
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            lastError = "Selected item is not an accessible folder."
            return false
        }

        let id = UUID()
        let displayName = uniqueName(for: url)
        let removable = Self.detectRemovable(url)

        if scoped { scopedURLs[id] = url }

        if let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            records.append(StoredLinkedFolderRecord(id: id, name: displayName, bookmarkData: bookmark))
            saveRecords()
            let folder = MacLinkedFolder(id: id, name: displayName, url: url, isPersistent: true, isRemovable: removable)
            folders.append(folder)
            lastNotice = "Linked “\(displayName)”. Open it in Mac apps under Volumes or iPad Folders."
            HengeLog.log("folders", "linked persistent iPad folder '\(displayName)' -> \(url.path)")
        } else {
            // Some virtual iPadOS File Provider roots refuse persistent bookmark creation
            // while still allowing live security-scoped access for the current session.
            let folder = MacLinkedFolder(id: id, name: displayName, url: url, isPersistent: false, isRemovable: removable)
            sessionOnlyFolders.append(folder)
            folders.append(folder)
            lastNotice = "Linked “\(displayName)” for this session (pick a subfolder for permanent linking)."
            HengeLog.log("folders", "linked session-only iPad folder '\(displayName)' -> \(url.path)")
        }

        syncAll()
        return true
    }

    func unlinkFolder(_ folder: MacLinkedFolder) {
        lastError = nil
        if let activeURL = scopedURLs.removeValue(forKey: folder.id) {
            activeURL.stopAccessingSecurityScopedResource()
        }
        records.removeAll { $0.id == folder.id }
        sessionOnlyFolders.removeAll { $0.id == folder.id }
        folders.removeAll { $0.id == folder.id }
        saveRecords()
        syncAll()
        lastNotice = "Unlinked “\(folder.name)”."
        HengeLog.log("folders", "unlinked iPad folder '\(folder.name)'")
    }

    /// Copies a user document (e.g. `.blend`, `.obj`, `.fbx`, `.png`) into `Documents/Files`
    /// so every Mac app can immediately open it under `Volumes › Files` or `~/Files`.
    @discardableResult
    func importDocumentFile(_ url: URL) -> URL? {
        lastError = nil
        lastNotice = nil

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let destDir = Self.filesFolder
        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        let srcPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let dstDirPath = destDir.resolvingSymlinksInPath().standardizedFileURL.path
        if srcPath.hasPrefix(dstDirPath + "/") {
            lastNotice = "“\(url.lastPathComponent)” is ready in Files."
            syncAll()
            return url
        }

        let name = url.lastPathComponent.isEmpty ? "ImportedFile" : url.lastPathComponent
        let destURL = destDir.appendingPathComponent(name)
        do {
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: url, to: destURL)
            lastNotice = "Copied “\(name)” to Files — open it under Volumes › Files."
            HengeLog.log("folders", "imported document '\(name)' -> \(destURL.path)")
            syncAll()
            return destURL
        } catch {
            lastError = "Could not import \(name): \(error.localizedDescription)"
            HengeLog.log("folders", "failed to import '\(name)': \(error.localizedDescription)")
            return nil
        }
    }

    func syncAll() {
        ensureBaseDirectoriesAndSymlinks()
        pushToNativeBridge()
        syncBlenderBookmarks()
    }

    private func ensureBaseDirectoriesAndSymlinks() {
        let fm = FileManager.default
        let docs = Self.documentsRoot
        let filesDir = Self.filesFolder
        let symDir = Self.symlinksFolder
        let home = Self.sharedHomeFolder

        try? fm.createDirectory(at: filesDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: symDir, withIntermediateDirectories: true)

        for sub in ["Desktop", "Downloads", "Documents", "Movies", "Music", "Pictures",
                    "Library/Application Support", "Library/Preferences", "Library/Fonts"] {
            try? fm.createDirectory(at: home.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }

        // Keep symlinks inside Documents/iPad Folders exact.
        let desiredNames = Set(folders.map { Self.safeSymlinkName($0.name) })
        let existing = (try? fm.contentsOfDirectory(atPath: symDir.path)) ?? []
        for entry in existing where !desiredNames.contains(entry) {
            let p = symDir.appendingPathComponent(entry).path
            if let attrs = try? fm.attributesOfItem(atPath: p),
               (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                try? fm.removeItem(atPath: p)
            }
        }
        for folder in folders {
            let linkURL = symDir.appendingPathComponent(Self.safeSymlinkName(folder.name))
            Self.ensureSymlink(at: linkURL, destinationPath: folder.url.path)
        }

        // Expose MacRunner Documents, Files, and iPad Folders directly inside Shared/MacHome.
        Self.ensureSymlink(at: home.appendingPathComponent("Files"), destinationPath: filesDir.path)
        Self.ensureSymlink(at: home.appendingPathComponent("iPad Folders"), destinationPath: symDir.path)
        Self.ensureSymlink(at: home.appendingPathComponent("MacRunner"), destinationPath: docs.path)
    }

    private func pushToNativeBridge() {
        hk_linked_folders_clear()
        for folder in folders {
            folder.name.withCString { cName in
                folder.url.path.withCString { cPath in
                    hk_linked_folders_add(cName, cPath, folder.isRemovable ? 1 : 0)
                }
            }
        }
    }

    /// Writes/updates Blender's `config/bookmarks.txt` so `MacRunner`, `Files`, and every linked
    /// iPad folder show up as one-click bookmarks in Blender's File Browser sidebar.
    private func syncBlenderBookmarks() {
        let fm = FileManager.default
        let appSupportDirs = [
            fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
            Self.sharedHomeFolder.appendingPathComponent("Library/Application Support", isDirectory: true)
        ].compactMap { $0 }

        // Discover Blender version folders from installed Blender.app(s) as well as existing config folders.
        var versions = Set<String>()
        let appSearchRoots = [MacAppsStore.folder, Sharing.folder, MacAppsStore.shared.externalFolder].compactMap { $0 }
        for root in appSearchRoots {
            let items = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for item in items where item.lastPathComponent.lowercased().contains("blender") && item.pathExtension.lowercased() == "app" {
                let res = item.appendingPathComponent("Contents/Resources", isDirectory: true)
                let subs = (try? fm.contentsOfDirectory(atPath: res.path)) ?? []
                for s in subs where s.first?.isNumber == true {
                    let cfgCheck = res.appendingPathComponent(s).appendingPathComponent("datafiles")
                    if fm.fileExists(atPath: cfgCheck.path) {
                        versions.insert(s)
                    }
                }
            }
        }
        for appSupport in appSupportDirs {
            let blenderRoot = appSupport.appendingPathComponent("Blender", isDirectory: true)
            let subs = (try? fm.contentsOfDirectory(atPath: blenderRoot.path)) ?? []
            for s in subs where s.first?.isNumber == true {
                versions.insert(s)
            }
        }
        guard !versions.isEmpty else { return }

        var managedEntries: [(name: String, path: String)] = [
            ("MacRunner Files", Self.filesFolder.path),
            ("MacRunner Documents", Self.documentsRoot.path),
        ]
        for folder in folders {
            managedEntries.append((folder.name, folder.url.path))
        }

        for appSupport in appSupportDirs {
            for ver in versions {
                let cfgDir = appSupport
                    .appendingPathComponent("Blender", isDirectory: true)
                    .appendingPathComponent(ver, isDirectory: true)
                    .appendingPathComponent("config", isDirectory: true)
                try? fm.createDirectory(at: cfgDir, withIntermediateDirectories: true)
                let bookmarkFile = cfgDir.appendingPathComponent("bookmarks.txt")
                Self.mergeBlenderBookmarkFile(at: bookmarkFile, managed: managedEntries)
            }
        }
    }

    private static func mergeBlenderBookmarkFile(at fileURL: URL, managed: [(name: String, path: String)]) {
        var existingBookmarks: [(name: String?, path: String)] = []
        var existingRecent: [(name: String?, path: String)] = []

        if let raw = try? String(contentsOf: fileURL, encoding: .utf8) {
            enum Section { case bookmarks, recent }
            var section: Section = .bookmarks
            var pendingName: String?
            for line in raw.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .newlines)
                if trimmed.isEmpty { continue }
                if trimmed == "[Bookmarks]" {
                    section = .bookmarks
                    pendingName = nil
                } else if trimmed == "[Recent]" {
                    section = .recent
                    pendingName = nil
                } else if trimmed.hasPrefix("!") {
                    pendingName = String(trimmed.dropFirst())
                } else {
                    if section == .bookmarks {
                        existingBookmarks.append((pendingName, trimmed))
                    } else {
                        existingRecent.append((pendingName, trimmed))
                    }
                    pendingName = nil
                }
            }
        }

        let managedPaths = Set(managed.map { normalizedDir($0.path) })
        var outLines: [String] = ["[Bookmarks]"]
        var emitted = Set<String>()

        for entry in managed {
            let norm = normalizedDir(entry.path)
            if emitted.insert(norm).inserted {
                outLines.append("!\(entry.name)")
                outLines.append(entry.path)
            }
        }
        for entry in existingBookmarks {
            let norm = normalizedDir(entry.path)
            if managedPaths.contains(norm) || !emitted.insert(norm).inserted { continue }
            // Drop dead/nonexistent paths from previous app container UUIDs.
            if !FileManager.default.fileExists(atPath: entry.path) { continue }
            if let n = entry.name, !n.isEmpty { outLines.append("!\(n)") }
            outLines.append(entry.path)
        }

        if !existingRecent.isEmpty {
            outLines.append("[Recent]")
            for entry in existingRecent {
                if let n = entry.name, !n.isEmpty { outLines.append("!\(n)") }
                outLines.append(entry.path)
            }
        }

        let text = outLines.joined(separator: "\n") + "\n"
        try? text.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    private static func normalizedDir(_ path: String) -> String {
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    private static func safeSymlinkName(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "iPad Folder" : cleaned
    }

    private static func ensureSymlink(at linkURL: URL, destinationPath: String) {
        let fm = FileManager.default
        if let existing = try? fm.destinationOfSymbolicLink(atPath: linkURL.path) {
            if existing == destinationPath { return }
            try? fm.removeItem(at: linkURL)
        } else if fm.fileExists(atPath: linkURL.path) {
            return
        }
        try? fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: destinationPath)
    }

    private func uniqueName(for url: URL) -> String {
        var base = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base == "/" { base = "iPad Folder" }
        let existingNames = Set(folders.map(\.name))
        if !existingNames.contains(base) { return base }
        var n = 2
        while existingNames.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    private static func detectRemovable(_ url: URL) -> Bool {
        if url.path.contains("/LiveFiles/") { return true }
        if let vals = try? url.resourceValues(forKeys: [.volumeIsRemovableKey]),
           vals.volumeIsRemovable == true {
            return true
        }
        return false
    }
}

/// Native iPadOS document/folder picker wrapper that works reliably even when presented
/// on top of a running full-screen Mac app (`MacAppScreen`).
struct MacDocumentPickerSheet: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let first = urls.first {
                onPick(first)
            } else {
                onCancel()
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
