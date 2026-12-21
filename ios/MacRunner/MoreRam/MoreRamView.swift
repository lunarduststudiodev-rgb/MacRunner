import SwiftUI
import UniformTypeIdentifiers

struct MoreRamView: View {
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var coordinator = MoreRamCoordinator.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @State private var showJSONImporter = false
    @State private var showAnisetteEditor = false
    @State private var showAdvancedSignIn = false
    @State private var showManualAppIDs = false

    private var canNoFootprint: Bool { henge_vm_can_no_footprint() != 0 }
    private var surfaceColor: Color {
        colorScheme == .dark ? Color(white: 0.14) : Color(white: 0.96)
    }
    private var outlineColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    var body: some View {
        let _ = interfaceLocale
        let _ = jit.attachGeneration
        VStack(spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    statusCard
                    autoBehaviorCard

                    if case .unlockedPendingRefresh(let bundleID) = coordinator.autoState,
                       !Entitlements.increasedMemory {
                        pendingRefreshCard(bundleID: bundleID)
                    }

                    if let banner = coordinator.successBanner {
                        card {
                            Label {
                                Text(L10n.text(banner)).font(.subheadline)
                            } icon: {
                                Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                            }
                        }
                    }

                    if Entitlements.increasedMemory && !coordinator.isSignedIn {
                        card {
                            DisclosureGroup(L10n.text("Advanced: Re-authenticate or Manage App IDs"), isExpanded: $showAdvancedSignIn) {
                                VStack(alignment: .leading, spacing: 12) {
                                    signInControls
                                }
                                .padding(.top, 10)
                            }
                            .font(.subheadline.weight(.semibold))
                        }
                    } else if !coordinator.isSignedIn {
                        signInCard
                    } else {
                        teamAndAppIDsCard
                    }

                    if !coordinator.statusLogs.isEmpty {
                        logCard
                    }
                }
                .padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .fileImporter(
            isPresented: $showJSONImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let first = urls.first {
                coordinator.importSideStoreJSON(url: first)
            } else if case .failure(let error) = result {
                coordinator.errorMessage = error.localizedDescription
            }
        }
        .overlay {
            if coordinator.needsTwoFactor {
                ZStack {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                    VStack(alignment: .leading, spacing: 14) {
                        Text(L10n.text("Enter Apple 2FA Code"))
                            .font(.headline)
                        Text(L10n.text("Enter the 6-digit verification code sent to your trusted Apple devices."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        TextField(L10n.text("6-Digit Code"), text: $coordinator.twoFactorCode)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.numberPad)
                        HStack(spacing: 12) {
                            Spacer()
                            Button(L10n.text("Cancel"), role: .cancel) {
                                coordinator.cancelTwoFactor()
                            }
                            .buttonStyle(.bordered)
                            Button(L10n.text("Submit")) {
                                coordinator.submitTwoFactorCode()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(coordinator.twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 360)
                    .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .shadow(color: .black.opacity(0.25), radius: 20, y: 8)
                    .padding(24)
                }
            }
        }
        .onChange(of: coordinator.requiresManualAppIDSelection, initial: true) {
            if coordinator.requiresManualAppIDSelection {
                showManualAppIDs = true
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Text(L10n.text("Max Memory & GetMoreRam"))
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer()
            if coordinator.isSignedIn {
                Button {
                    coordinator.signOut(clearSavedCredentials: false)
                } label: {
                    Text(L10n.text("Sign Out"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(surfaceColor, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Button {
                coordinator.showSheet = false
                dismiss()
            } label: {
                Text(L10n.text("Done"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(surfaceColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(outlineColor, lineWidth: 1)
        )
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .bold))
            .tracking(0.6)
            .foregroundStyle(.secondary)
    }

    private func statusRow(_ label: String, value: String, color: Color = .primary) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 14))
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(color)
                .multilineTextAlignment(.trailing)
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel(L10n.text("Memory Unlock Status"))
            card {
                statusRow(
                    L10n.text("Increased Memory Entitlement"),
                    value: Entitlements.increasedMemory ? L10n.text("Active") : L10n.text("Not Enabled"),
                    color: Entitlements.increasedMemory ? .green : .orange
                )
                Divider()
                statusRow(
                    L10n.text("Extended Virtual Addressing"),
                    value: Entitlements.extendedAddressing ? L10n.text("Active") : L10n.text("Not Enabled"),
                    color: Entitlements.extendedAddressing ? .green : .orange
                )
                Divider()
                statusRow(L10n.text("Device Physical RAM"), value: "\(Device.physicalMemoryGB) GB")
                Divider()
                statusRow(L10n.text("Launch System Quota"), value: "\(Entitlements.memoryLimitAtLaunch >> 20) MB")
                Divider()
                statusRow(
                    L10n.text("JIT No-Footprint Bypass"),
                    value: canNoFootprint ? L10n.text("Supported & Available") : L10n.text("Standby"),
                    color: canNoFootprint ? .green : .secondary
                )
            }
            Text(
                Entitlements.increasedMemory
                    ? L10n.text("This build already has Apple's increased memory entitlement—no extra setup needed.")
                    : L10n.text("Sign in with your Apple ID below (or import a SideStore account JSON) to automatically locate your Bundle ID and enable Apple's max memory entitlement.")
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var autoBehaviorCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            card {
                Toggle(isOn: $coordinator.autoEnableOnLaunch) {
                    Text(L10n.text("Auto-check & unlock max memory on launch"))
                        .font(.system(size: 14, weight: .medium))
                }
                if !Entitlements.increasedMemory && coordinator.dismissedHomePromptBuild != coordinator.currentBuildTag {
                    Divider()
                    Button(L10n.text("Dismiss Home Screen Reminder")) {
                        coordinator.dismissHomePromptForThisBuild()
                        coordinator.showSheet = false
                        dismiss()
                    }
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                }
            }
            Text(L10n.text("Skips network checks if max memory is already active; if reinstalled with a free certificate without refreshed entitlements, requests them from Apple automatically in the background."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pendingRefreshCard(bundleID: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel(L10n.text("Final Step: Refresh Signature to Apply"))
            card {
                Label {
                    Text(L10n.format("Enabled `INCREASED_MEMORY_LIMIT` on your Apple account for %@.", String(describing: bundleID)))
                        .font(.subheadline)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                if let signer = coordinator.installedSignerApp {
                    Button {
                        openURL(signer.url)
                    } label: {
                        Label(L10n.format("Open %@ to Refresh Signature", String(describing: signer.name)), systemImage: "arrow.up.forward.app.fill")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                }
                Text(L10n.text("Because Apple embeds entitlements in the provisioning profile, open your signing app, tap Refresh once, and relaunch. The status above will then show Active."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var signInCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel(L10n.text("One-Tap Auto-Unlock (Sign In Once)"))
            card {
                signInControls
            }
            Text(L10n.text("After signing in, MacRunner automatically finds and unlocks max memory for its App ID without manual selection. Credentials are stored locally in Keychain only."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var signInControls: some View {
        TextField(L10n.text("Apple ID Email"), text: $coordinator.appleID)
            .textFieldStyle(.roundedBorder)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.emailAddress)
            .disabled(coordinator.isAuthenticating)

        SecureField(L10n.text("Apple ID Password"), text: $coordinator.password)
            .textFieldStyle(.roundedBorder)
            .disabled(coordinator.isAuthenticating)

        Toggle(isOn: $coordinator.rememberCredentials) {
            Text(L10n.text("Remember in Keychain (for auto-unlock on launch)"))
                .font(.system(size: 14))
        }
        .disabled(coordinator.isAuthenticating)

        DisclosureGroup(L10n.text("Advanced Anisette v3 Settings"), isExpanded: $showAnisetteEditor) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("Anisette Server URL"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(L10n.text("Anisette Server URL"), text: $coordinator.anisetteServerURL)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .disabled(coordinator.isAuthenticating)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("Client Info (X-Mme-Client-Info)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(L10n.text("Client Info"), text: $coordinator.anisetteClientInfo, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...3)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(coordinator.isAuthenticating)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("User Agent"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(L10n.text("User Agent"), text: $coordinator.anisetteUserAgent, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...3)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(coordinator.isAuthenticating)
                }
                Button(L10n.text("Reset Anisette Cache & Restore Defaults")) {
                    coordinator.anisetteServerURL = MoreRamAnisette.defaultServerURL
                    coordinator.anisetteClientInfo = MoreRamAnisette.defaultClientInfo
                    coordinator.anisetteUserAgent = MoreRamAnisette.defaultUserAgent
                    coordinator.resetAnisetteCache()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .disabled(coordinator.isAuthenticating)
            }
            .padding(.top, 8)
        }
        .font(.system(size: 14, weight: .medium))

        if let error = coordinator.errorMessage {
            Text(L10n.text(error))
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }

        Button {
            Task { await coordinator.signIn() }
        } label: {
            HStack(spacing: 8) {
                if coordinator.isAuthenticating {
                    ProgressView().tint(.white)
                }
                Text(coordinator.isAuthenticating ? L10n.text("Signing in & unlocking…") : L10n.text("Sign In & Unlock Max Memory"))
                    .font(.system(size: 15, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .disabled(coordinator.isAuthenticating)

        Button {
            showJSONImporter = true
        } label: {
            Label(L10n.text("Import SideStore Account JSON"), systemImage: "doc.badge.plus")
                .font(.system(size: 14, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .buttonStyle(.bordered)
        .disabled(coordinator.isAuthenticating)

        if coordinator.hasStoredCredentials || coordinator.hasStoredAnisette {
            Button(L10n.text("Clear Saved Credentials & Anisette"), role: .destructive) {
                coordinator.signOut(clearSavedCredentials: true)
                coordinator.resetAnisetteCache()
            }
            .font(.caption.weight(.medium))
        }
    }

    private var teamAndAppIDsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel(L10n.text("Apple Developer Account"))
            card {
                if coordinator.teams.count > 1 {
                    HStack {
                        Text(L10n.text("Developer Team"))
                            .font(.system(size: 14))
                        Spacer()
                        Picker(L10n.text("Developer Team"), selection: $coordinator.selectedTeamID) {
                            ForEach(coordinator.teams, id: \.identifier) { team in
                                Text("\(team.name) (\(team.identifier))").tag(team.identifier)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(coordinator.isAuthenticating || coordinator.updatingAppID != nil)
                        .onChange(of: coordinator.selectedTeamID) {
                            Task { await coordinator.loadAppIDs() }
                        }
                    }
                } else if let team = coordinator.selectedTeam {
                    statusRow(L10n.text("Developer Team"), value: "\(team.name) (\(team.identifier))")
                }

                Divider()

                DisclosureGroup(L10n.format("Manage App IDs (%@)", String(describing: coordinator.appIDs.count)), isExpanded: $showManualAppIDs) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(isOn: $coordinator.includeExtendedVirtualAddressing) {
                            Text(L10n.text("Also request Extended Virtual Addressing (paid accounts only)"))
                                .font(.system(size: 13))
                        }
                        .disabled(coordinator.isAuthenticating || coordinator.updatingAppID != nil)

                        Button {
                            Task { await coordinator.loadAppIDs() }
                        } label: {
                            Label(L10n.text("Refresh List"), systemImage: "arrow.clockwise")
                                .font(.system(size: 13, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .disabled(coordinator.isLoadingAppIDs || coordinator.isAuthenticating || coordinator.updatingAppID != nil)

                        if let error = coordinator.errorMessage {
                            Text(L10n.text(error)).font(.caption).foregroundStyle(.red)
                        }

                        if coordinator.isLoadingAppIDs && coordinator.appIDs.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text(L10n.text("Loading…")).foregroundStyle(.secondary)
                            }
                        } else {
                            ForEach(coordinator.appIDs) { item in
                                let enabled = item.isEffectivelyEnabled(unlockedBundleIDs: coordinator.unlockedBundleIDs)
                                Divider()
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(item.name).font(.subheadline.weight(.semibold))
                                            if item.isCurrentApp {
                                                Text(L10n.text("Current App"))
                                                    .font(.caption2.weight(.semibold))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                                                    .foregroundStyle(Color.accentColor)
                                            }
                                        }
                                        Text(item.bundleIdentifier)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Label(
                                            enabled ? L10n.text("Max Memory: Enabled") : L10n.text("Max Memory: Not Enabled"),
                                            systemImage: enabled ? "checkmark.circle.fill" : "exclamationmark.circle"
                                        )
                                        .font(.caption2)
                                        .foregroundStyle(enabled ? .green : .orange)
                                    }
                                    Spacer()
                                    if coordinator.updatingAppID == item.id {
                                        ProgressView()
                                    } else {
                                        Button(enabled ? L10n.text("Re-apply") : L10n.text("Enable")) {
                                            Task { await coordinator.enableIncreasedMemory(for: item) }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .disabled(coordinator.updatingAppID != nil || coordinator.isLoadingAppIDs || coordinator.isAuthenticating)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.top, 10)
                }
                .font(.system(size: 14, weight: .semibold))
            }
        }
    }

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel(L10n.text("Activity Log"))
            card {
                ForEach(Array(coordinator.statusLogs.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
