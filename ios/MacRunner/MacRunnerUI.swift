import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Material 3 Expressive Palette (Light & Dark)

struct M3Palette {
    let scheme: ColorScheme
    private var isDark: Bool { scheme == .dark }

    var canvas: Color { isDark ? Color(hex: 0x121316) : Color(hex: 0xF8F9FA) }
    var rail: Color { isDark ? Color(hex: 0x17191E) : Color(hex: 0xEFF3FA) }
    var surface: Color { isDark ? Color(hex: 0x1E2025) : Color(hex: 0xFFFFFF) }
    var surfaceHigh: Color { isDark ? Color(hex: 0x282B33) : Color(hex: 0xEEF2F8) }
    var outline: Color { isDark ? Color(hex: 0x313540) : Color(hex: 0xDCE2EC) }

    var primary: Color { isDark ? Color(hex: 0xA8C7FA) : Color(hex: 0x1A73E8) }
    var onPrimary: Color { isDark ? Color(hex: 0x062E6F) : Color(hex: 0xFFFFFF) }
    var primaryContainer: Color { isDark ? Color(hex: 0x1F3760) : Color(hex: 0xD3E3FD) }
    var onPrimaryContainer: Color { isDark ? Color(hex: 0xD3E3FD) : Color(hex: 0x041E49) }

    var textPrimary: Color { isDark ? Color(hex: 0xE6E8EE) : Color(hex: 0x1F1F1F) }
    var textSecondary: Color { isDark ? Color(hex: 0x9AA0A6) : Color(hex: 0x5F6368) }

    var successBg: Color { isDark ? Color(hex: 0x133A27) : Color(hex: 0xE6F4EA) }
    var successFg: Color { isDark ? Color(hex: 0x81C995) : Color(hex: 0x137333) }
    var warnBg: Color { isDark ? Color(hex: 0x3D2E14) : Color(hex: 0xFEF7E0) }
    var warnFg: Color { isDark ? Color(hex: 0xFDD663) : Color(hex: 0xB06000) }
    var dangerFg: Color { isDark ? Color(hex: 0xF28B82) : Color(hex: 0xD93025) }
}

private extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: 1.0
        )
    }
}

// MARK: - Navigation Sections

enum MacRunnerSection: String, CaseIterable, Identifiable {
    case apps
    case store
    case archives
    case jit
    case ram
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apps: return "Apps"
        case .store: return "Store"
        case .archives: return "Archives"
        case .jit: return "JIT"
        case .ram: return "RAM"
        case .settings: return "Settings"
        }
    }

    var icon: String {
        switch self {
        case .apps: return "square.grid.2x2"
        case .store: return "bag"
        case .archives: return "archivebox"
        case .jit: return "bolt"
        case .ram: return "memorychip"
        case .settings: return "gearshape"
        }
    }

    var activeIcon: String {
        switch self {
        case .apps: return "square.grid.2x2.fill"
        case .store: return "bag.fill"
        case .archives: return "archivebox.fill"
        case .jit: return "bolt.fill"
        case .ram: return "memorychip.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

private enum AppFilterKind: String, CaseIterable, Identifiable {
    case all = "All"
    case gui = "GUI"
    case cli = "CLI"
    var id: String { rawValue }
}

// MARK: - Main Concept D Shell

struct MacRunnerShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject private var store = MacAppsStore.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var moreRam = MoreRamCoordinator.shared
    @ObservedObject private var router = MacRunnerLaunchRouter.shared

    @State private var section: MacRunnerSection = .apps
    @State private var selectedAppID: String?
    @State private var searchText = ""
    @State private var filterKind: AppFilterKind = .all
    @State private var picking = false
    @State private var pendingTar: MacTarArchive?
    @State private var activeGUIApp: MacApp?
    @State private var isGUIMinimized = false
    @State private var autoLaunchBanner: String?
    @State private var shortcutModalApp: MacApp?
    @State private var pendingDeleteApp: MacApp?
    @State private var compactPath = NavigationPath()

    private var p: M3Palette { M3Palette(scheme: colorScheme) }
    private var isRegular: Bool { sizeClass == .regular }

    private var filteredApps: [MacApp] {
        store.apps.filter { app in
            let matchesKind: Bool
            switch filterKind {
            case .all: matchesKind = true
            case .gui: matchesKind = !app.canRun
            case .cli: matchesKind = app.canRun
            }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchesQuery = q.isEmpty
                || app.name.localizedCaseInsensitiveContains(q)
                || app.identifier.localizedCaseInsensitiveContains(q)
            return matchesKind && matchesQuery
        }
    }

    private var selectedApp: MacApp? {
        if let id = selectedAppID, let match = store.apps.first(where: { $0.id == id }) {
            return match
        }
        return filteredApps.first ?? store.apps.first
    }

    var body: some View {
        ZStack {
            Group {
                if isRegular {
                    HStack(spacing: 0) {
                        navigationRail
                        Rectangle().fill(p.outline).frame(width: 1)
                        VStack(spacing: 0) {
                            activeSessionBanner
                            mainContent
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                } else {
                    VStack(spacing: 0) {
                        activeSessionBanner
                        mainContent
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Rectangle().fill(p.outline).frame(height: 1)
                        compactBottomBar
                    }
                }
            }
            .background(p.canvas.ignoresSafeArea())

            if let modalApp = shortcutModalApp {
                ZStack {
                    Color.black.opacity(0.55)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.16)) { shortcutModalApp = nil }
                        }

                    M3ShortcutSheet(app: modalApp, p: p, onClose: {
                        withAnimation(.easeInOut(duration: 0.16)) { shortcutModalApp = nil }
                    })
                    .frame(maxWidth: 480)
                    .frame(maxHeight: 560)
                    .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .stroke(p.outline, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.35), radius: 28, y: 12)
                    .padding(24)
                }
                .zIndex(50)
                .transition(.opacity)
            }

            if let active = activeGUIApp {
                MacAppScreen(
                    app: active,
                    isMinimized: isGUIMinimized,
                    onMinimize: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isGUIMinimized = true
                        }
                    },
                    onClose: {
                        activeGUIApp = nil
                        isGUIMinimized = false
                    }
                )
                .id(active.id)
                .opacity(isGUIMinimized ? 0 : 1)
                .allowsHitTesting(!isGUIMinimized)
                .accessibilityHidden(isGUIMinimized)
                .zIndex(100)
            }

            if let pending = pendingDeleteApp {
                M3DeleteConfirmOverlay(app: pending, p: p) {
                    withAnimation(.easeInOut(duration: 0.16)) { pendingDeleteApp = nil }
                } onConfirm: {
                    HengeLog.log("macapps", "delete confirmed: \(pending.name)")
                    let next = store.apps.first(where: { $0.id != pending.id })?.id
                    store.delete(pending)
                    withAnimation(.easeInOut(duration: 0.16)) { pendingDeleteApp = nil }
                    if isRegular {
                        selectedAppID = next
                    } else {
                        compactPath = NavigationPath()
                    }
                    if activeGUIApp?.id == pending.id {
                        activeGUIApp = nil
                        isGUIMinimized = false
                    }
                }
                .zIndex(300)
                .transition(.opacity)
            }
        }
        .fileImporter(
            isPresented: $picking,
            allowedContentTypes: [.diskImage, .applicationBundle, .folder, .unixExecutable, .gzip, .bz2, .data]
                + ["tar", "tgz", "tbz2", "pkg"].compactMap { UTType(filenameExtension: $0) }
        ) { result in
            if case let .success(url) = result {
                store.bring(in: url)
                section = .apps
            }
        }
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
        .onAppear {
            store.reload()
            if !store.apps.isEmpty {
                router.updateHomeScreenQuickActions(apps: store.apps)
            }
        }
        .onChange(of: store.apps) { apps in
            if selectedAppID == nil || !apps.contains(where: { $0.id == selectedAppID }) {
                selectedAppID = apps.first?.id
            }
            router.updateHomeScreenQuickActions(apps: apps)
        }
        .task(id: router.pendingLaunchQuery) {
            guard let query = router.pendingLaunchQuery, !query.isEmpty else { return }
            router.pendingLaunchQuery = nil
            await handleShortcutLaunch(query: query)
        }
    }

    @ViewBuilder
    private var activeSessionBanner: some View {
        if let active = activeGUIApp, isGUIMinimized {
            HStack(spacing: 12) {
                MacAppIconView(
                    app: active,
                    size: 28,
                    cornerRadius: 7,
                    fallbackBg: p.primary.opacity(0.2),
                    fallbackFg: p.onPrimaryContainer
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text("Running in background: \(active.name)")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(p.onPrimaryContainer)
                        .lineLimit(1)
                    Text("CLI tools can run concurrently while minimized")
                        .font(.system(size: 11))
                        .foregroundStyle(p.onPrimaryContainer.opacity(0.8))
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isGUIMinimized = false
                    }
                } label: {
                    Label("Resume", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(p.onPrimary)
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(p.primary, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(p.primaryContainer)
            Rectangle().fill(p.outline).frame(height: 1)
        } else if let autoLaunchBanner {
            HStack(spacing: 10) {
                ProgressView()
                    .tint(p.onPrimaryContainer)
                Text(autoLaunchBanner)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.onPrimaryContainer)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(p.primaryContainer)
            Rectangle().fill(p.outline).frame(height: 1)
        }
    }

    private func handleShortcutLaunch(query: String) async {
        if store.apps.isEmpty {
            store.reload()
        }
        guard let app = router.resolveApp(for: query, in: store.apps) else {
            HengeLog.log("shortcut", "no imported app matched \(query)")
            return
        }
        section = .apps
        selectedAppID = app.id

        if activeGUIApp?.id == app.id {
            withAnimation(.easeInOut(duration: 0.2)) {
                isGUIMinimized = false
            }
            return
        }

        if app.canOpenWindowed && activeGUIApp == nil && henge_tl_ran_program() == 0 {
            if await waitForJIT(toLaunch: app, grace: 1.5), activeGUIApp == nil {
                MacAppLaunchProfile.applySaved(for: app)
                activeGUIApp = app
                isGUIMinimized = false
            }
        }
    }

    /// Turns JIT on first when it is off, with a banner while that takes. False when it did not come on.
    private func waitForJIT(toLaunch app: MacApp, grace: TimeInterval = 0) async -> Bool {
        if JITBootstrap.ready { return true }
        guard autoLaunchBanner == nil else { return false }
        autoLaunchBanner = "Turning on JIT to launch \(app.name)…"
        defer { autoLaunchBanner = nil }
        return await jit.ensureReady(grace: grace)
    }

    private func launchGUI(_ app: MacApp) {
        if JITBootstrap.ready {
            activeGUIApp = app
            isGUIMinimized = false
            return
        }
        Task { @MainActor in
            guard await waitForJIT(toLaunch: app), activeGUIApp == nil else { return }
            // Another app may have been looked at meanwhile, which applies its own settings.
            MacAppLaunchProfile.applySaved(for: app)
            activeGUIApp = app
            isGUIMinimized = false
        }
    }

    // MARK: - Left Material 3 Navigation Rail (iPad)

    private var navigationRail: some View {
        VStack(spacing: 14) {
            Button { picking = true } label: {
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(p.onPrimary)
                    .frame(width: 56, height: 56)
                    .background(p.primary, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("Import Mac App"))
            .padding(.top, 16)
            .padding(.bottom, 8)

            ForEach(MacRunnerSection.allCases) { item in
                let active = section == item
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { section = item }
                } label: {
                    VStack(spacing: 5) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: active ? item.activeIcon : item.icon)
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(active ? p.onPrimaryContainer : p.textSecondary)
                                .frame(width: 56, height: 32)
                                .background(active ? p.primaryContainer : Color.clear, in: Capsule())

                            if item == .archives && !store.archives.isEmpty {
                                Text("\(store.archives.count)")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(p.onPrimary)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(p.primary, in: Capsule())
                                    .offset(x: 2, y: -3)
                            } else if item == .jit {
                                Circle()
                                    .fill(JITBootstrap.ready ? p.successFg : p.warnFg)
                                    .frame(width: 8, height: 8)
                                    .offset(x: -6, y: 3)
                            }
                        }
                        Text(item.title)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? p.textPrimary : p.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Spacer()

            VStack(spacing: 4) {
                Circle()
                    .fill(JITBootstrap.ready ? p.successFg : p.warnFg)
                    .frame(width: 9, height: 9)
                Text(JITBootstrap.ready ? "JIT ON" : "NO JIT")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(p.textSecondary)
            }
            .padding(.bottom, 18)
        }
        .frame(width: 84)
        .background(p.rail.ignoresSafeArea(edges: .vertical))
    }

    // MARK: - Compact Bottom Navigation Bar (iPhone)

    private var compactBottomBar: some View {
        HStack(spacing: 0) {
            ForEach(MacRunnerSection.allCases) { item in
                let active = section == item
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { section = item }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: active ? item.activeIcon : item.icon)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(active ? p.onPrimaryContainer : p.textSecondary)
                            .frame(width: 52, height: 30)
                            .background(active ? p.primaryContainer : Color.clear, in: Capsule())
                        Text(item.title)
                            .font(.system(size: 10, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? p.textPrimary : p.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
            }
        }
        .background(p.rail.ignoresSafeArea(edges: .bottom))
    }

    // MARK: - Main Content Router

    @ViewBuilder
    private var mainContent: some View {
        switch section {
        case .apps:
            if isRegular {
                regularAppsSplitView
            } else {
                compactAppsStack
            }
        case .store:
            MacStoreView(p: p)
        case .archives:
            M3ArchivesView(
                p: p,
                onImport: { picking = true },
                onSelectTar: { pendingTar = $0 }
            )
        case .jit:
            M3JITPanelView(p: p)
        case .ram:
            M3RAMPanelView(p: p)
        case .settings:
            M3SettingsPanelView(p: p)
        }
    }

    // MARK: - iPad Split View (Concept D)

    private var regularAppsSplitView: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("MacRunner")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(p.textPrimary)
                    Text("Library › macOS Apps")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(p.textSecondary)
                }
                Spacer()
                Button { jit.showSetup = true } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(JITBootstrap.ready ? p.successFg : p.warnFg)
                            .frame(width: 8, height: 8)
                        Text(JITBootstrap.ready ? "JIT Active" : "Enable JIT")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(JITBootstrap.ready ? p.successFg : p.warnFg)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(JITBootstrap.ready ? p.successBg : p.warnBg, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(p.canvas)

            Rectangle().fill(p.outline).frame(height: 1)

            HStack(spacing: 0) {
                // Center list column
                appsListColumn(isSplit: true)
                    .frame(width: 340)

                Rectangle().fill(p.outline).frame(width: 1)

                // Right inspector column
                if let app = selectedApp {
                    M3AppInspectorView(
                        app: app,
                        p: p,
                        activeGUIApp: activeGUIApp,
                        onLaunchGUI: { launchGUI($0) },
                        onResumeGUI: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isGUIMinimized = false
                            }
                        },
                        onShowShortcut: { target in
                            withAnimation(.easeInOut(duration: 0.16)) {
                                shortcutModalApp = target
                            }
                        },
                        onRequestDelete: { target in
                            HengeLog.log("macapps", "delete requested: \(target.name)")
                            pendingDeleteApp = target
                        }
                    )
                    .id(app.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    emptyInspectorView
                }
            }
        }
    }

    // MARK: - iPhone NavigationStack

    private var compactAppsStack: some View {
        NavigationStack(path: $compactPath) {
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("MacRunner")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(p.textPrimary)
                        Text("macOS Apps")
                            .font(.system(size: 12))
                            .foregroundStyle(p.textSecondary)
                    }
                    Spacer()
                    Button { picking = true } label: {
                        Label("Import", systemImage: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(p.onPrimary)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(p.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                appsListColumn(isSplit: false)
            }
            .background(p.canvas)
            .navigationDestination(for: MacApp.self) { app in
                M3AppInspectorView(
                    app: app,
                    p: p,
                    activeGUIApp: activeGUIApp,
                    onLaunchGUI: { launchGUI($0) },
                    onResumeGUI: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isGUIMinimized = false
                        }
                    },
                    onShowShortcut: { target in
                        withAnimation(.easeInOut(duration: 0.16)) {
                            shortcutModalApp = target
                        }
                    },
                    onRequestDelete: { target in
                        HengeLog.log("macapps", "delete requested: \(target.name)")
                        pendingDeleteApp = target
                    }
                )
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    // MARK: - Apps List Column

    private func appsListColumn(isSplit: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Pill search bar
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(p.textSecondary)
                    TextField("Search macOS apps...", text: $searchText)
                        .font(.system(size: 14))
                        .foregroundStyle(p.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(p.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(p.surface, in: Capsule())
                .overlay(Capsule().stroke(p.outline, lineWidth: 1))

                // Filter chips
                HStack(spacing: 8) {
                    ForEach(AppFilterKind.allCases) { kind in
                        let active = filterKind == kind
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) { filterKind = kind }
                        } label: {
                            Text(kind.rawValue)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(active ? p.onPrimaryContainer : p.textSecondary)
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(active ? p.primaryContainer : p.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(active ? Color.clear : p.outline, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }

                if let busy = store.busy {
                    m3Banner(icon: "arrow.down.circle.fill", text: busy, bg: p.primaryContainer, fg: p.onPrimaryContainer)
                }
                if let problem = store.problem {
                    m3Banner(icon: "exclamationmark.triangle.fill", text: problem, bg: p.warnBg, fg: p.warnFg)
                }

                if filteredApps.isEmpty && store.busy == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "macwindow.badge.plus")
                            .font(.system(size: 32))
                            .foregroundStyle(p.primary)
                        Text(store.apps.isEmpty ? "No Imported Apps" : "No Matching Apps")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(p.textPrimary)
                        Text("Import a .dmg, .pkg, .app, .tar.gz, .tar.bz2, or ARM64 binary from Files.")
                            .font(.system(size: 13))
                            .foregroundStyle(p.textSecondary)
                            .multilineTextAlignment(.center)
                        Button { picking = true } label: {
                            Label("Import App", systemImage: "plus")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(p.onPrimary)
                                .padding(.horizontal, 18).padding(.vertical, 10)
                                .background(p.primary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                    .background(p.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(p.outline, lineWidth: 1))
                }

                ForEach(filteredApps) { app in
                    let isSelected = isSplit && selectedApp?.id == app.id
                    if isSplit {
                        Button {
                            selectedAppID = app.id
                        } label: {
                            appCard(app: app, selected: isSelected)
                        }
                        .buttonStyle(.plain)
                    } else {
                        NavigationLink(value: app) {
                            appCard(app: app, selected: false)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(16)
        }
        .background(p.canvas)
    }

    private func appCard(app: MacApp, selected: Bool) -> some View {
        let isRunningGUI = activeGUIApp?.id == app.id
        return HStack(spacing: 12) {
            MacAppIconView(
                app: app,
                size: 44,
                cornerRadius: 12,
                fallbackBg: selected ? p.primary.opacity(0.22) : p.surfaceHigh,
                fallbackFg: selected ? p.onPrimaryContainer : p.primary
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(selected ? p.onPrimaryContainer : p.textPrimary)
                    .lineLimit(1)
                Text(app.identifier.isEmpty ? (app.canRun ? "CLI Executable" : "macOS App") : app.identifier)
                    .font(.system(size: 12))
                    .foregroundStyle(selected ? p.onPrimaryContainer.opacity(0.8) : p.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isRunningGUI {
                Text("LIVE")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(p.successFg)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(p.successBg, in: Capsule())
            } else {
                Text(app.canRun ? "CLI" : (app.arm64 ? "ARM64" : "x86_64"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(selected ? p.onPrimaryContainer : p.textSecondary)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(selected ? p.primary.opacity(0.18) : p.surfaceHigh, in: Capsule())
            }
        }
        .padding(14)
        .background(selected ? p.primaryContainer : p.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(selected ? p.primary : p.outline, lineWidth: selected ? 1.5 : 1)
        )
    }

    private var emptyInspectorView: some View {
        VStack(spacing: 14) {
            Image(systemName: "macwindow")
                .font(.system(size: 44))
                .foregroundStyle(p.textSecondary.opacity(0.6))
            Text("Select a Mac App")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(p.textPrimary)
            Text("Choose an app from the library or tap + to import a .dmg, .pkg, .app, or .tar.gz archive.")
                .font(.system(size: 14))
                .foregroundStyle(p.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(p.canvas)
    }

    private func m3Banner(icon: String, text: String, bg: Color, fg: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(fg)
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(fg)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(bg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Saved Launch Profile Helper

enum MacAppLaunchProfile {
    static func keyPrefix(for app: MacApp) -> String {
        let raw = app.identifier.isEmpty ? app.name : app.identifier
        let safe = raw.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" ? String($0) : "_" }.joined()
        return "henge.tl.profile.\(safe)."
    }

    static func isolatedHomeDirectory(for app: MacApp) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let raw = app.identifier.isEmpty ? app.name : app.identifier
        let safe = raw.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" ? String($0) : "_" }.joined()
        return docs.appendingPathComponent("Mac Apps Data", isDirectory: true).appendingPathComponent(safe, isDirectory: true)
    }

    static func applySaved(for app: MacApp) {
        let d = UserDefaults.standard
        let k = keyPrefix(for: app)
        let poolMB = d.object(forKey: k + "poolMB") != nil ? d.integer(forKey: k + "poolMB") : max(4096, d.integer(forKey: "henge.tl.poolMB"))
        let cpuCores = d.object(forKey: k + "cpuCores") != nil ? d.integer(forKey: k + "cpuCores") : (d.object(forKey: "henge.tl.cpuCores") != nil ? d.integer(forKey: "henge.tl.cpuCores") : 4)
        let gpuCores = d.object(forKey: k + "gpuCores") != nil ? d.integer(forKey: k + "gpuCores") : (d.object(forKey: "henge.tl.gpuCores") != nil ? d.integer(forKey: "henge.tl.gpuCores") : 6)
        let isolatedHome = d.object(forKey: k + "isolatedHome") == nil ? true : d.bool(forKey: k + "isolatedHome")
        let spoofXbox = d.object(forKey: k + "spoofXboxController") == nil ? true : d.bool(forKey: k + "spoofXboxController")
        let customArgs = d.string(forKey: k + "customArgs") ?? ""
        let customEnv = d.string(forKey: k + "customEnv") ?? ""

        apply(
            app: app,
            poolMB: poolMB,
            cpuCores: cpuCores,
            gpuCores: gpuCores,
            isolatedHome: isolatedHome,
            spoofXboxController: spoofXbox,
            customArgs: customArgs,
            customEnv: customEnv
        )
    }

    static func apply(
        app: MacApp,
        poolMB: Int,
        cpuCores: Int,
        gpuCores: Int,
        isolatedHome: Bool,
        spoofXboxController: Bool,
        customArgs: String,
        customEnv: String
    ) {
        let clampedMB = min(max(Device.memoryChoicesMB.lowerBound, poolMB), Device.memoryChoicesMB.upperBound)
        setenv("TL_MEM_MB", String(clampedMB), 1)
        setenv("TL_MEM_GB", String(max(1, clampedMB / 1024)), 1)
        setenv("TL_CYBERPUNK_POOL_MB", String(clampedMB), 1)
        setenv("TL_CYBERPUNK_POOL_GB", String(max(4, min(16, (clampedMB / 4096) * 4))), 1)
        if cpuCores > 0 { setenv("TL_CPU_CORES", String(cpuCores), 1) } else { unsetenv("TL_CPU_CORES") }
        if gpuCores > 0 { setenv("TL_GPU_CORES", String(gpuCores), 1) } else { unsetenv("TL_GPU_CORES") }
        setenv("HENGE_TL_GC_SPOOF", spoofXboxController ? "1" : "0", 1)
        if isolatedHome {
            let homeURL = isolatedHomeDirectory(for: app)
            try? FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
            setenv("HENGE_TL_HOME", homeURL.path, 1)
        } else {
            unsetenv("HENGE_TL_HOME")
        }
        let trimmedArgs = customArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedArgs.isEmpty { setenv("HENGE_TL_EXTRA_ARGS", trimmedArgs, 1) } else { unsetenv("HENGE_TL_EXTRA_ARGS") }
        setenv("RUST_BACKTRACE", "1", 0)
        for rawLine in customEnv.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { setenv(key, val, 1) }
        }
    }
}

// MARK: - Concept D App Inspector & Launcher

private struct M3DeleteConfirmOverlay: View {
    let app: MacApp
    let p: M3Palette
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.5)
                .ignoresSafeArea()
                .onTapGesture(perform: onCancel)

            VStack(spacing: 16) {
                ZStack {
                    Circle().fill(p.dangerFg.opacity(0.15)).frame(width: 54, height: 54)
                    Image(systemName: "trash.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(p.dangerFg)
                }
                Text(L10n.format("Delete \"%@\"?", app.name))
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(p.textPrimary)
                    .multilineTextAlignment(.center)
                Text(L10n.text("This removes the imported app and its Mac Apps data from MacRunner. The original installer is kept."))
                    .font(.system(size: 13))
                    .foregroundStyle(p.textSecondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    Button(action: onCancel) {
                        Text(L10n.text("Cancel"))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(p.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(p.surfaceHigh, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Button(action: onConfirm) {
                        Text(L10n.text("Delete"))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.red, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(22)
            .frame(maxWidth: 360)
            .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))
            .shadow(color: .black.opacity(0.32), radius: 28, y: 12)
            .padding(24)
        }
    }
}

private struct M3AppInspectorView: View {
    let app: MacApp
    let p: M3Palette
    let activeGUIApp: MacApp?
    let onLaunchGUI: (MacApp) -> Void
    let onResumeGUI: () -> Void
    let onShowShortcut: (MacApp) -> Void
    let onRequestDelete: (MacApp) -> Void

    @ObservedObject private var store = MacAppsStore.shared

    @State private var running = false
    @State private var output = ""
    @State private var resultText: String?

    @AppStorage("henge.tl.poolMB") private var poolMB = 4096
    @AppStorage("henge.tl.cpuCores") private var cpuCores = 4
    @AppStorage("henge.tl.gpuCores") private var gpuCores = 6
    @AppStorage("henge.tl.resAuto") private var resAuto = true
    @AppStorage("henge.tl.resW") private var resW = 0
    @AppStorage("henge.tl.resH") private var resH = 0
    @AppStorage("henge.tl.resRetina") private var resRetina = false
    @State private var isolatedHome = true
    @State private var spoofXboxController = true
    @State private var customArgs = ""
    @State private var customEnv = ""
    @State private var profileLoaded = false

    private var profileKeyPrefix: String {
        MacAppLaunchProfile.keyPrefix(for: app)
    }

    private func loadAppProfile() {
        guard !profileLoaded else { return }
        profileLoaded = true
        let d = UserDefaults.standard
        let k = profileKeyPrefix
        if d.object(forKey: k + "poolMB") != nil { poolMB = d.integer(forKey: k + "poolMB") }
        if d.object(forKey: k + "cpuCores") != nil { cpuCores = d.integer(forKey: k + "cpuCores") }
        if d.object(forKey: k + "gpuCores") != nil { gpuCores = d.integer(forKey: k + "gpuCores") }
        if d.object(forKey: k + "resAuto") != nil { resAuto = d.bool(forKey: k + "resAuto") }
        if d.object(forKey: k + "resW") != nil { resW = d.integer(forKey: k + "resW") }
        if d.object(forKey: k + "resH") != nil { resH = d.integer(forKey: k + "resH") }
        if d.object(forKey: k + "resRetina") != nil { resRetina = d.bool(forKey: k + "resRetina") }
        isolatedHome = d.object(forKey: k + "isolatedHome") == nil ? true : d.bool(forKey: k + "isolatedHome")
        spoofXboxController = d.object(forKey: k + "spoofXboxController") == nil ? true : d.bool(forKey: k + "spoofXboxController")
        customArgs = d.string(forKey: k + "customArgs") ?? ""
        customEnv = d.string(forKey: k + "customEnv") ?? ""
    }

    private func saveAppProfile() {
        let d = UserDefaults.standard
        let k = profileKeyPrefix
        d.set(poolMB, forKey: k + "poolMB")
        d.set(cpuCores, forKey: k + "cpuCores")
        d.set(gpuCores, forKey: k + "gpuCores")
        d.set(resAuto, forKey: k + "resAuto")
        d.set(resW, forKey: k + "resW")
        d.set(resH, forKey: k + "resH")
        d.set(resRetina, forKey: k + "resRetina")
        d.set(isolatedHome, forKey: k + "isolatedHome")
        d.set(spoofXboxController, forKey: k + "spoofXboxController")
        d.set(customArgs, forKey: k + "customArgs")
        d.set(customEnv, forKey: k + "customEnv")
    }

    private var isThisGUIRunning: Bool {
        activeGUIApp?.id == app.id
    }

    private var isAnotherGUIRunning: Bool {
        if let activeGUIApp, activeGUIApp.id != app.id { return true }
        return app.canOpenWindowed && henge_tl_ran_program() != 0 && !isThisGUIRunning
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Hero header
                    HStack(spacing: 16) {
                        MacAppIconView(
                            app: app,
                            size: 64,
                            cornerRadius: 18,
                            fallbackBg: p.primaryContainer,
                            fallbackFg: p.onPrimaryContainer
                        )
                        VStack(alignment: .leading, spacing: 4) {
                            Text(app.name)
                                .font(.system(size: 24, weight: .bold))
                                .foregroundStyle(p.textPrimary)
                            Text([app.identifier.isEmpty ? nil : app.identifier, app.arm64 ? "Apple Silicon" : "Intel", app.minMacOS.isEmpty ? nil : "macOS \(app.minMacOS)+"].compactMap { $0 }.joined(separator: " • "))
                                .font(.system(size: 13))
                                .foregroundStyle(p.textSecondary)
                            HStack(spacing: 8) {
                                statusChip(
                                    text: isThisGUIRunning ? "Running Live" : (app.canRun ? "CLI Ready" : (app.canOpenWindowed ? "GUI AppKit" : "Experimental")),
                                    bg: (isThisGUIRunning || app.canRun || app.canOpenWindowed) ? p.successBg : p.warnBg,
                                    fg: (isThisGUIRunning || app.canRun || app.canOpenWindowed) ? p.successFg : p.warnFg
                                )
                                if !Entitlements.increasedMemory {
                                    statusChip(text: "Standard RAM", bg: p.warnBg, fg: p.warnFg)
                                }
                            }
                            .padding(.top, 2)
                        }
                        Spacer()
                        HStack(spacing: 8) {
                            Button {
                                onShowShortcut(app)
                            } label: {
                                Image(systemName: "plus.app")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(p.primary)
                                    .frame(width: 40, height: 40)
                                    .background(p.surface, in: Circle())
                                    .overlay(Circle().stroke(p.outline, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Add Home Screen Shortcut")

                            Button {
                                onRequestDelete(app)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(p.dangerFg)
                                    .frame(width: 40, height: 40)
                                    .background(p.surface, in: Circle())
                                    .overlay(Circle().stroke(p.outline, lineWidth: 1))
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Delete App")
                        }
                    }

                    if app.canOpenWindowed {
                        launchProfileCard
                    }

                    if app.canOpenWindowed || app.canRun {
                        advancedCard
                    }

                    if app.canRun {
                        cliOutputCard
                    }
                }
                .padding(20)
            }

            // Pinned bottom launch bar
            if app.canOpenWindowed || app.canRun {
                VStack(spacing: 0) {
                    Rectangle().fill(p.outline).frame(height: 1)
                    VStack(spacing: 8) {
                        if isAnotherGUIRunning, let activeGUIApp {
                            Text("Another GUI app (\(activeGUIApp.name)) is currently active. Close MacRunner to switch GUI apps, or run CLI tools concurrently.")
                                .font(.system(size: 12))
                                .foregroundStyle(p.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        Button {
                            if app.canOpenWindowed {
                                if isThisGUIRunning {
                                    onResumeGUI()
                                } else {
                                    launchWindowed()
                                }
                            } else {
                                runCLI()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isThisGUIRunning ? "arrow.up.left.and.arrow.down.right" : (running ? "hourglass" : "play.fill"))
                                Text(isThisGUIRunning ? "Resume \(app.name)" : (running ? "Running…" : (app.canRun ? "Run \(app.name)" : "Launch \(app.name)")))
                                    .font(.system(size: 16, weight: .semibold))
                            }
                            .foregroundStyle(p.onPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(p.primary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(app.canOpenWindowed ? isAnotherGUIRunning : running)
                        .opacity((app.canOpenWindowed ? isAnotherGUIRunning : running) ? 0.5 : 1.0)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .background(p.canvas)
                }
            }
        }
        .background(p.canvas)
        .onAppear { loadAppProfile() }
        .onDisappear { saveAppProfile() }
    }

    private var launchProfileCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Launch Profile")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(p.textPrimary)

            // Memory slider + quick chips
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Memory")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(p.textSecondary)
                    Spacer()
                    let clamped = min(max(Device.memoryChoicesMB.lowerBound, poolMB), Device.memoryChoicesMB.upperBound)
                    Text(GuestRAMBudget.text(clamped))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(p.onPrimaryContainer)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(p.primaryContainer, in: Capsule())
                }
                Slider(
                    value: Binding(
                        get: { Double(min(max(Device.memoryChoicesMB.lowerBound, poolMB), Device.memoryChoicesMB.upperBound)) },
                        set: { poolMB = Int(($0 / 256.0).rounded()) * 256 }
                    ),
                    in: Double(Device.memoryChoicesMB.lowerBound)...Double(Device.memoryChoicesMB.upperBound),
                    step: 256
                )
                .tint(p.primary)

                HStack(spacing: 8) {
                    ForEach(Device.quickRAMChoicesGB, id: \.self) { gb in
                        let selected = abs(poolMB - gb * 1024) < 256
                        Button("\(gb) GB") { poolMB = gb * 1024 }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(selected ? p.onPrimaryContainer : p.textSecondary)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(selected ? p.primaryContainer : p.surfaceHigh, in: Capsule())
                            .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }

            Divider().overlay(p.outline)

            // CPU Cores segmented
            VStack(alignment: .leading, spacing: 8) {
                Text("CPU Cores")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(p.textSecondary)
                HStack(spacing: 0) {
                    ForEach([0, 4, 6, 8], id: \.self) { cores in
                        let selected = cpuCores == cores
                        Button {
                            cpuCores = cores
                        } label: {
                            Text(cores == 0 ? "Auto" : "\(cores) Cores")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(selected ? p.onPrimaryContainer : p.textSecondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(selected ? p.primaryContainer : Color.clear)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .background(p.surfaceHigh, in: Capsule())
                .clipShape(Capsule())
                .overlay(Capsule().stroke(p.outline, lineWidth: 1))
            }

            Divider().overlay(p.outline)

            Toggle(isOn: $resRetina) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Retina 2× Rendering")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(p.textPrimary)
                    Text("Sharper HiDPI scaling for GUI apps")
                        .font(.system(size: 12))
                        .foregroundStyle(p.textSecondary)
                }
            }
            .tint(p.primary)

            Toggle(isOn: $isolatedHome) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Isolated Home Directory")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(p.textPrimary)
                    Text("Keep this app's data & preferences sandboxed")
                        .font(.system(size: 12))
                        .foregroundStyle(p.textSecondary)
                }
            }
            .tint(p.primary)

            Toggle(isOn: $spoofXboxController) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Spoof Gamepad as Xbox One")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(p.textPrimary)
                    Text("Improves third-party controller compatibility")
                        .font(.system(size: 12))
                        .foregroundStyle(p.textSecondary)
                }
            }
            .tint(p.primary)
        }
        .padding(20)
        .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))
    }

    private var advancedCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Arguments & Environment")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(p.textPrimary)

            VStack(alignment: .leading, spacing: 6) {
                Text("Custom Launch Arguments")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
                TextField("--windowed --verbose", text: $customArgs)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(p.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(p.surfaceHigh, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Environment Variables (KEY=VALUE per line)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
                TextField("RUST_BACKTRACE=1", text: $customEnv, axis: .vertical)
                    .lineLimit(2...5)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(p.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(p.surfaceHigh, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .padding(20)
        .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))
    }

    private var cliOutputCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Console Output")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(p.textPrimary)
            if let resultText {
                Text(resultText)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.primary)
            }
            Text(output.isEmpty ? "Tap Run below to execute this CLI tool. CLI tools can run alongside a minimized GUI app (e.g. tsh proxy db --tunnel + DBX)." : output)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(p.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(p.surfaceHigh, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .textSelection(.enabled)
        }
        .padding(20)
        .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))
    }

    private func statusChip(text: String, bg: Color, fg: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(fg)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(bg, in: Capsule())
    }

    private func applyCurrentProfile() {
        saveAppProfile()
        MacAppLaunchProfile.apply(
            app: app,
            poolMB: poolMB,
            cpuCores: cpuCores,
            gpuCores: gpuCores,
            isolatedHome: isolatedHome,
            spoofXboxController: spoofXboxController,
            customArgs: customArgs,
            customEnv: customEnv
        )
    }

    private func launchWindowed() {
        applyCurrentProfile()
        onLaunchGUI(app)
    }

    private func runCLI() {
        applyCurrentProfile()
        running = true
        resultText = nil
        output = ""
        let exe = app.executable, out = MacAppsStore.output(for: app)
        Task { @MainActor in
            guard await JITCoordinator.shared.ensureReady() else {
                resultText = "JIT is not on, so this tool cannot run yet."
                running = false
                return
            }
            startCLI(exe: exe, out: out)
        }
    }

    private func startCLI(exe: String, out: URL) {
        applyCurrentProfile()
        Task.detached(priority: .userInitiated) {
            var err = [CChar](repeating: 0, count: 512)
            let rc = henge_tl_run(exe, out.path, &err, err.count)
            let text = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
            let why = String(cString: err)
            await MainActor.run {
                output = String(text.suffix(20000))
                resultText = rc == -1 && !why.isEmpty ? "Unable to run: \(why)" : "Exited (code \(rc))."
                running = false
            }
        }
    }
}

// MARK: - Home Screen Shortcut Sheet

private struct M3ShortcutSheet: View {
    let app: MacApp
    let p: M3Palette
    let onClose: () -> Void
    @State private var copied = false

    private var launchURL: URL {
        MacRunnerLaunchRouter.shared.shortcutURL(for: app)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Add Shortcut")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(p.textPrimary)
                Spacer()
                Button {
                    onClose()
                } label: {
                    Text("Done")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(p.onPrimaryContainer)
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(p.primaryContainer, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .background(p.canvas)

            Rectangle().fill(p.outline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 14) {
                        MacAppIconView(
                            app: app,
                            size: 56,
                            cornerRadius: 14,
                            fallbackBg: p.primaryContainer,
                            fallbackFg: p.onPrimaryContainer
                        )
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Home Screen Shortcut")
                                .font(.system(size: 19, weight: .bold))
                                .foregroundStyle(p.textPrimary)
                            Text("Launch \(app.name) directly with one tap.")
                                .font(.system(size: 13))
                                .foregroundStyle(p.textSecondary)
                        }
                        Spacer()
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Direct Launch URL")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(p.textSecondary)

                        Text(launchURL.absoluteString)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(p.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(p.surfaceHigh, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .textSelection(.enabled)

                        HStack(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = launchURL.absoluteString
                                copied = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                            } label: {
                                Label(copied ? "Copied!" : "Copy URL", systemImage: copied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(p.onPrimaryContainer)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(p.primaryContainer, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                if let shortcutsURL = URL(string: "shortcuts://create-shortcut") {
                                    UIApplication.shared.open(shortcutsURL)
                                }
                            } label: {
                                Label("Open Shortcuts", systemImage: "square.2.layers.3d")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(p.onPrimary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(p.primary, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(18)
                    .background(p.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(p.outline, lineWidth: 1))

                    VStack(alignment: .leading, spacing: 10) {
                        Text("How to Add to Home Screen")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(p.textPrimary)
                        shortcutStep(number: "1", text: "Tap Open Shortcuts above to create a new Shortcut.")
                        shortcutStep(number: "2", text: "Search for MacRunner → \"Launch Mac App\" and select \(app.name) (or add \"Open URLs\" with the copied URL).")
                        shortcutStep(number: "3", text: "Tap the Share icon → \"Add to Home Screen\" and choose a name & icon.")
                    }
                    .padding(18)
                    .background(p.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(p.outline, lineWidth: 1))
                }
                .padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(p.canvas)
    }

    private func shortcutStep(number: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(p.onPrimaryContainer)
                .frame(width: 22, height: 22)
                .background(p.primaryContainer, in: Circle())
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(p.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Archives Panel

private struct M3ArchivesView: View {
    let p: M3Palette
    let onImport: () -> Void
    let onSelectTar: (MacTarArchive) -> Void
    @ObservedObject private var store = MacAppsStore.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Archives")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(p.textPrimary)
                        Text(".tar, .tar.gz, .tgz, .tar.bz2")
                            .font(.system(size: 13))
                            .foregroundStyle(p.textSecondary)
                    }
                    Spacer()
                    Button(action: onImport) {
                        Label("Import Archive", systemImage: "plus")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(p.onPrimary)
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(p.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if store.archives.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "archivebox")
                            .font(.system(size: 36))
                            .foregroundStyle(p.primary)
                        Text("No Archives Found")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(p.textPrimary)
                        Text("Import a .tar, .tar.gz, or .tar.bz2 archive to unpack macOS apps with symlinks and permissions preserved.")
                            .font(.system(size: 13))
                            .foregroundStyle(p.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(32)
                    .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))
                } else {
                    ForEach(store.archives) { tar in
                        Button { onSelectTar(tar) } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "doc.zipper")
                                    .font(.system(size: 22))
                                    .foregroundStyle(p.primary)
                                    .frame(width: 44, height: 44)
                                    .background(p.primaryContainer, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(tar.name)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(p.textPrimary)
                                    Text("Tap to extract • \(tar.sizeText)")
                                        .font(.system(size: 12))
                                        .foregroundStyle(p.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.down.doc")
                                    .foregroundStyle(p.textSecondary)
                            }
                            .padding(16)
                            .background(p.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(p.outline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(20)
        }
        .background(p.canvas)
    }
}

// MARK: - JIT Panel

private struct M3JITPanelView: View {
    let p: M3Palette
    @ObservedObject private var jit = JITCoordinator.shared
    @AppStorage(JITCoordinator.autoEnableKey) private var jitAtLaunch = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("JIT Acceleration")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(p.textPrimary)

                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Status")
                                .font(.system(size: 13))
                                .foregroundStyle(p.textSecondary)
                            Text(JITBootstrap.ready ? "JIT Enabled & Ready" : "Not Enabled")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(JITBootstrap.ready ? p.successFg : p.warnFg)
                        }
                        Spacer()
                        Circle()
                            .fill(JITBootstrap.ready ? p.successFg : p.warnFg)
                            .frame(width: 12, height: 12)
                    }

                    Toggle(isOn: $jitAtLaunch) {
                        Text("Enable JIT automatically at launch")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(p.textPrimary)
                    }
                    .tint(p.primary)

                    HStack {
                        Text("JIT Method")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(p.textPrimary)
                        Spacer()
                        Picker("JIT Method", selection: $jit.method) {
                            ForEach(JITMethod.allCases) { method in
                                Text(method.title).tag(method)
                            }
                        }
                        .tint(p.primary)
                    }

                    Button {
                        jit.showSetup = true
                    } label: {
                        Label(JITBootstrap.ready ? "JIT Setup & Pairing" : "Enable JIT Now", systemImage: "bolt.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(p.onPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(p.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(20)
                .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))
            }
            .padding(20)
        }
        .background(p.canvas)
    }
}

// MARK: - RAM Panel

private struct M3RAMPanelView: View {
    let p: M3Palette
    @ObservedObject private var moreRam = MoreRamCoordinator.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Memory & More RAM")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(p.textPrimary)

                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("App Memory Limit")
                                .font(.system(size: 13))
                                .foregroundStyle(p.textSecondary)
                            Text("\(Entitlements.memoryLimitAtLaunch >> 20) MB")
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(p.textPrimary)
                        }
                        Spacer()
                        Text(Entitlements.increasedMemory ? "Unlocked" : "Standard")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Entitlements.increasedMemory ? p.successFg : p.warnFg)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Entitlements.increasedMemory ? p.successBg : p.warnBg, in: Capsule())
                    }

                    LabeledContent("Device Physical RAM", value: "\(Device.physicalMemoryGB) GB")
                        .font(.system(size: 15))
                        .foregroundStyle(p.textPrimary)

                    Button {
                        moreRam.showSheet = true
                    } label: {
                        Label(
                            Entitlements.increasedMemory ? "Manage Memory Entitlement" : "Unlock Max Memory (More RAM)",
                            systemImage: "memorychip"
                        )
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.onPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(p.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(20)
                .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))
            }
            .padding(20)
        }
        .background(p.canvas)
    }
}

// MARK: - Settings Panel (Light/Dark Mode + Share/Copy Log + Attribution)

private enum M3SettingsSheetItem: Identifiable {
    case shareLog(URL)
    case linkFolder
    case importFile
    case chooseInstallDrive

    var id: String {
        switch self {
        case .shareLog(let url): return "share:\(url.path)"
        case .linkFolder: return "linkFolder"
        case .importFile: return "importFile"
        case .chooseInstallDrive: return "chooseInstallDrive"
        }
    }
}

private struct M3SettingsPanelView: View {
    let p: M3Palette
    @ObservedObject private var linkedFolders = MacLinkedFoldersStore.shared
    @ObservedObject private var store = MacAppsStore.shared
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @AppStorage("henge.tl.showFPS") private var showFPS = false
    @State private var activeSheet: M3SettingsSheetItem?
    @State private var copiedLog = false
    @State private var shareErrorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Settings")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(p.textPrimary)

                // Linked iPad Folders card
                VStack(alignment: .leading, spacing: 12) {
                    Text("iPad Folders & Files")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(p.textPrimary)
                    Text("Link folders from On My iPad, Downloads, iCloud Drive, or USB drives so Blender and other Mac apps can browse and save files directly.")
                        .font(.system(size: 13))
                        .foregroundStyle(p.textSecondary)

                    HStack(spacing: 10) {
                        Button {
                            activeSheet = .linkFolder
                        } label: {
                            Label("Link iPad Folder", systemImage: "folder.badge.plus")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(p.onPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(p.primary, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            activeSheet = .importFile
                        } label: {
                            Label("Import File", systemImage: "doc.badge.plus")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(p.onPrimaryContainer)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(p.primaryContainer, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    if let notice = linkedFolders.lastNotice {
                        Text(notice)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(p.successFg)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(p.successBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    if let err = linkedFolders.lastError {
                        Text(err)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(p.warnFg)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(p.warnBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if linkedFolders.folders.isEmpty {
                        Text("No external iPad folders linked yet. You can also drop files in the Files app under On My iPad › MacRunner › Files.")
                            .font(.system(size: 12))
                            .foregroundStyle(p.textSecondary)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(p.surfaceHigh, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    } else {
                        VStack(spacing: 8) {
                            ForEach(linkedFolders.folders) { folder in
                                HStack(spacing: 10) {
                                    Image(systemName: "externaldrive.fill.badge.checkmark")
                                        .font(.system(size: 16))
                                        .foregroundStyle(p.primary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(folder.name)
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(p.textPrimary)
                                                .lineLimit(1)
                                            if !folder.isPersistent {
                                                Text("Session")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(p.warnFg)
                                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                                    .background(p.warnBg, in: Capsule())
                                            }
                                        }
                                        Text(folder.url.path)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(p.textSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer()
                                    Button {
                                        linkedFolders.unlinkFolder(folder)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 13))
                                            .foregroundStyle(p.dangerFg)
                                            .frame(width: 30, height: 30)
                                            .background(p.surface, in: Circle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(12)
                                .background(p.surfaceHigh, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                    }

                    Divider().overlay(p.outline)

                    HStack(spacing: 10) {
                        Image(systemName: store.externalFolder != nil ? "externaldrive.fill" : "internaldrive")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(store.externalFolder != nil ? p.successFg : p.primary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("App Install Location")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(p.textSecondary)
                            Text(store.externalFolder.map { "External: \($0.lastPathComponent)" } ?? "Internal Storage")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(p.textPrimary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if store.externalFolder != nil {
                            Button("Internal") {
                                store.clearExternalFolder()
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(p.textSecondary)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(p.surfaceHigh, in: Capsule())
                            .buttonStyle(.plain)
                        }
                        Button("Choose Drive") {
                            activeSheet = .chooseInstallDrive
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(p.onPrimaryContainer)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(p.primaryContainer, in: Capsule())
                        .buttonStyle(.plain)
                    }
                }
                .padding(20)
                .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))

                // Appearance card
                VStack(alignment: .leading, spacing: 12) {
                    Text("Appearance")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(p.textPrimary)

                    HStack(spacing: 0) {
                        ForEach(DeskAppearance.allCases) { item in
                            let selected = appearance == item
                            Button {
                                appearance = item
                            } label: {
                                Text(item.title)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(selected ? p.onPrimaryContainer : p.textSecondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(selected ? p.primaryContainer : Color.clear)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .background(p.surfaceHigh, in: Capsule())
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(p.outline, lineWidth: 1))
                }
                .padding(20)
                .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))

                // Overlay card
                VStack(alignment: .leading, spacing: 12) {
                    Text("Display")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(p.textPrimary)
                    Toggle(isOn: $showFPS) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Show FPS Counter")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(p.textPrimary)
                            Text("Shows the running Mac app's frame rate in the top-left corner")
                                .font(.system(size: 12))
                                .foregroundStyle(p.textSecondary)
                        }
                    }
                    .tint(p.primary)
                }
                .padding(20)
                .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))

                // Diagnostics card
                VStack(alignment: .leading, spacing: 12) {
                    Text("Diagnostics")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(p.textPrimary)
                    Text("Export or copy a snapshot of the runtime log for debugging macOS app compatibility.")
                        .font(.system(size: 13))
                        .foregroundStyle(p.textSecondary)

                    HStack(spacing: 10) {
                        Button {
                            shareLog()
                        } label: {
                            Label("Share Log", systemImage: "square.and.arrow.up")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(p.onPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(p.primary, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            copyLog()
                        } label: {
                            Label(copiedLog ? "Copied!" : "Copy Log", systemImage: copiedLog ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(p.onPrimaryContainer)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(p.primaryContainer, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(20)
                .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))

                // About & Attribution card
                VStack(alignment: .leading, spacing: 10) {
                    Text("About MacRunner")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(p.textPrimary)
                    LabeledContent("Version", value: appVersion)
                        .font(.system(size: 14))
                        .foregroundStyle(p.textPrimary)
                    LabeledContent("License", value: "GPL-3.0-or-later")
                        .font(.system(size: 14))
                        .foregroundStyle(p.textPrimary)
                    Divider().overlay(p.outline)
                    Text("Standalone macOS arm64 app runner derived from iDream (Jacob Salih) and Henge (Leviidev).")
                        .font(.system(size: 13))
                        .foregroundStyle(p.textSecondary)
                }
                .padding(20)
                .background(p.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(p.outline, lineWidth: 1))
            }
            .padding(20)
        }
        .background(p.canvas)
        .sheet(item: $activeSheet) { item in
            switch item {
            case .shareLog(let url):
                M3ActivityShareSheet(items: [url])
                    .ignoresSafeArea()
            case .linkFolder:
                MacDocumentPickerSheet(
                    contentTypes: [.folder],
                    onPick: { url in
                        activeSheet = nil
                        linkedFolders.linkFolder(url)
                    },
                    onCancel: { activeSheet = nil }
                )
                .ignoresSafeArea()
            case .importFile:
                MacDocumentPickerSheet(
                    contentTypes: [.item],
                    onPick: { url in
                        activeSheet = nil
                        linkedFolders.importDocumentFile(url)
                    },
                    onCancel: { activeSheet = nil }
                )
                .ignoresSafeArea()
            case .chooseInstallDrive:
                MacDocumentPickerSheet(
                    contentTypes: [.folder],
                    onPick: { url in
                        activeSheet = nil
                        store.setExternalFolder(url)
                    },
                    onCancel: { activeSheet = nil }
                )
                .ignoresSafeArea()
            }
        }
        .alert("Unable to Share Log", isPresented: Binding(
            get: { shareErrorMessage != nil },
            set: { if !$0 { shareErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { shareErrorMessage = nil }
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
            activeSheet = .shareLog(snapshotURL)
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedLog = false }
        } catch {
            shareErrorMessage = error.localizedDescription
        }
    }
}

private struct M3ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
