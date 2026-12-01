import AuthenticationServices
import GoogleSignInSwift
import SwiftUI

/// The account and settings sheet: sign in, see whether sync is working, then Home and Work and
/// one row per settings page (Navigation & Voice, Map, CarPlay, Notifications, Privacy & Data,
/// Accessibility), help, and About. Laid out like Apple Maps' settings: short top level, detail
/// one tap in.
struct ProfileSheet: View {
    @Environment(\.dismiss) private var dismiss
    var coordinator: SyncCoordinator
    var favorites: FavoritesStore
    var recents: RecentSearchesStore? = nil

    private let diagnostics = CrashReportingService.shared
    @State private var isConfirmingDelete = false
    @State private var isDeletingAccount = false
    @State private var deleteError: String?

    var body: some View {
        NavigationStack {
            List {
                accountSection
                SettingsSection(favorites: favorites, recents: recents)
                helpSection
                Section {
                    NavigationLink { AboutSettingsView(isSignedIn: coordinator.account != nil) } label: {
                        SettingsIconLabel("About Kova Maps", symbol: "info", tint: .gray)
                    }
                    .accessibilityIdentifier("settingsAboutRow")
                } footer: {
                    Text("Version \(AppVersion.current.version) (\(AppVersion.current.build))")
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("profileVersionFooter")
                }
            }
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        // Settings and every page pushed from it keep a readable column on a wide window.
        .readableListWidth()
        .presentationDetents([.medium, .large])
    }

    static let privacyPolicyURL = URL(string: "https://kovamaps.com/privacy")!
    static let termsURL = URL(string: "https://kovamaps.com/terms")!

    @ViewBuilder
    private var accountSection: some View {
        if let account = coordinator.account {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.displayName ?? account.provider.label)
                            .font(.headline)
                        Text(account.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)

                syncStatusRow

                Button("Sign Out", role: .destructive) { coordinator.signOut() }
                Button(role: .destructive) { isConfirmingDelete = true } label: {
                    HStack {
                        Text("Delete Account")
                        if isDeletingAccount { Spacer(); ProgressView() }
                    }
                }
                .disabled(isDeletingAccount)
                .confirmationDialog("Delete your account?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
                    Button("Delete Account", role: .destructive) {
                        isDeletingAccount = true
                        Task {
                            do { try await coordinator.deleteAccount() } catch { deleteError = error.localizedDescription }
                            isDeletingAccount = false
                        }
                    }
                } message: {
                    Text("This removes your account and the Favorites and Recents backed up to it. Saved places stay on this phone and in your iCloud.")
                }
                .alert("Couldn't delete account", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(deleteError ?? "")
                }
            } footer: {
                if !coordinator.isBackendConfigured {
                    Text("Signed in on this device only — Kova Maps has no server configured yet, so this account isn't syncing Favorites or Recents anywhere. They still sync between your own Apple devices via iCloud.")
                }
            }
        } else {
            Section {
                VStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(.secondary)
                    Text("Sign in to sync")
                        .font(.headline)
                    Text("Favorites and Recents already sync across your own Apple devices via iCloud. Signing in additionally backs them up to your account.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    SignInWithAppleButton(.signIn) { request in
                        request.requestedScopes = [.fullName, .email]
                    } onCompletion: { result in
                        switch result {
                        case .success(let authorization):
                            Task { await coordinator.signIn(with: authorization) }
                        case .failure:
                            // The user canceled, or Apple's own sheet failed outright and already
                            // told them — nothing left for this screen to say.
                            break
                        }
                    }
                    .signInWithAppleButtonStyle(.black)
                    .frame(height: 44)
                    .padding(.top, 4)

                    GoogleSignInButton(scheme: .dark, style: .wide) {
                        guard let presenter = topViewController() else { return }
                        Task { await coordinator.signInWithGoogle(presenting: presenter) }
                    }
                    .frame(height: 44)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .listRowSeparator(.hidden)
            }
        }
    }

    /// `GIDSignIn` needs a `UIViewController` to present its sheet from — SwiftUI has no direct
    /// equivalent, so this reaches into the key window the same way `UIApplication` itself would.
    private func topViewController() -> UIViewController? {
        guard
            let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
            let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController
        else { return nil }
        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }

    @ViewBuilder
    private var syncStatusRow: some View {
        switch coordinator.status {
        case .idle:
            Label("Synced", systemImage: "checkmark.icloud")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .syncing:
            Label("Syncing…", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .error(let message):
            Label(message, systemImage: "exclamationmark.icloud")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private var helpSection: some View {
        Section {
            NavigationLink {
                FeedbackForm(isSignedIn: coordinator.account != nil)
            } label: {
                SettingsIconLabel("Send Feedback", symbol: "bubble.left.and.exclamationmark.bubble.right.fill", tint: .orange)
            }
            .accessibilityIdentifier("sendFeedbackRow")
            NavigationLink {
                List { diagnosticsSection }
                    .navigationTitle("Diagnostics")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                SettingsIconLabel("Diagnostics", symbol: "stethoscope", tint: .pink)
            }
            .accessibilityIdentifier("diagnosticsRow")
        } header: {
            Text("Help")
        } footer: {
            Text("Report a bug, wrong map or transit data, or share an idea. Shaking your phone opens the form too.")
        }
    }

    private var diagnosticsSection: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: lastRunSymbol)
                    .foregroundStyle(lastRunTint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Last Session").font(.subheadline.weight(.medium))
                    Text(lastRunDescription).font(.caption).foregroundStyle(.secondary)
                }
            }

            if diagnostics.reports.isEmpty {
                Text("No crash or hang reports recorded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(diagnostics.reports) { report in
                    HStack(spacing: 10) {
                        Image(systemName: report.kind.symbol).foregroundStyle(.red).frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(report.kind.label).font(.subheadline.weight(.medium))
                            Text(report.summary).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            Text("\(report.date.formatted(date: .abbreviated, time: .shortened)) · v\(report.appVersion) · iOS \(report.osVersion)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                ShareLink("Share Reports", item: diagnostics.reportsFileURL)
                    .font(.caption)
                Button("Clear Reports", role: .destructive) { diagnostics.clearReports() }
                    .font(.caption)
            }

            if !diagnostics.isDetailedReportingAvailable {
                Text("Detailed crash/hang diagnostics need iOS 27 or later. The last-session status above still works on this OS version.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        } header: {
            Text("Crash & Hang Reports")
        } footer: {
            Text("Collected on-device via MetricKit — nothing is sent off this phone.")
        }
    }

    private var lastRunSymbol: String {
        switch diagnostics.lastRunEndedCleanly {
        case .some(true): "checkmark.circle.fill"
        case .some(false): "exclamationmark.triangle.fill"
        case nil: "questionmark.circle"
        }
    }

    private var lastRunTint: Color {
        switch diagnostics.lastRunEndedCleanly {
        case .some(true): .green
        case .some(false): .orange
        case nil: .secondary
        }
    }

    private var lastRunDescription: String {
        switch diagnostics.lastRunEndedCleanly {
        case .some(true): "Ended normally"
        case .some(false): "Didn't shut down normally — may have crashed or been force-quit"
        case nil: "Not enough history yet"
        }
    }
}
