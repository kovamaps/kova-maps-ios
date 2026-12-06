import AuthenticationServices
import GoogleSignInSwift
import SwiftUI

/// The account sheet: sign in with Apple, see who's signed in and whether sync is working, or
/// sign out. Diagnostics share this sheet because there's nowhere else in the app a user would
/// think to look for either one.
struct ProfileSheet: View {
    @Environment(\.dismiss) private var dismiss
    var coordinator: SyncCoordinator

    private let diagnostics = CrashReportingService.shared

    @State private var isConfirmingDeletion = false
    @State private var isDeletingAccount = false
    @State private var deletionError: String?
    @State private var isConfirmingSignOut = false
    @State private var isConfirmingDiscard = false

    var body: some View {
        NavigationStack {
            List {
                accountSection
                diagnosticsSection
                legalSection
                DataSourcesSection()

                Section {
                    Text("Waypoint \(AppInfo.versionDescription)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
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
        .presentationDetents([.medium, .large])
        .alert("Add this phone's places to your account?",
               isPresented: Binding(get: { coordinator.pendingGuestImport != nil },
                                    set: { if !$0 && coordinator.pendingGuestImport != nil { coordinator.declineGuestImport() } })) {
            Button("Add to Account") { coordinator.importGuestData() }
            Button("Not Now", role: .cancel) { coordinator.declineGuestImport() }
        } message: {
            Text(Self.guestImportMessage(coordinator.pendingGuestImport))
        }
    }

    static func guestImportMessage(_ offer: SyncCoordinator.GuestImport?) -> String {
        guard let offer else { return "" }
        var parts: [String] = []
        if offer.favorites > 0 { parts.append(offer.favorites == 1 ? "1 favorite" : "\(offer.favorites) favorites") }
        if offer.recents > 0 { parts.append(offer.recents == 1 ? "1 recent search" : "\(offer.recents) recent searches") }
        return "\(parts.joined(separator: " and ")) saved while signed out. Not now keeps them on this phone for when you're signed out."
    }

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

                Button("Sign Out", role: .destructive) { isConfirmingSignOut = true }
                    .disabled(isDeletingAccount)
                .confirmationDialog("Sign out?", isPresented: $isConfirmingSignOut, titleVisibility: .visible) {
                    Button("Sign Out", role: .destructive) {
                        Task {
                            if await coordinator.signOut() == .wouldDiscardUnsynced { isConfirmingDiscard = true }
                        }
                    }
                } message: {
                    Text(coordinator.isBackendConfigured
                         ? "This account's Favorites and Recents are removed from this phone. They stay in your account and come back when you sign in again."
                         : "This account's Favorites and Recents are removed from this phone, and this build has no server to keep a copy.")
                }
                .confirmationDialog("Places not saved to your account", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
                    Button("Sign Out and Remove Them", role: .destructive) {
                        Task { _ = await coordinator.signOut(discardingUnsynced: true) }
                    }
                    Button("Stay Signed In", role: .cancel) {}
                } message: {
                    Text("Some Favorites or Recents on this phone haven't reached your account yet, so signing out now removes them. Stay signed in and try again when you're online to keep them.")
                }

                Button(role: .destructive) {
                    isConfirmingDeletion = true
                } label: {
                    HStack {
                        Text("Delete Account")
                        if isDeletingAccount {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(isDeletingAccount)
                .accessibilityIdentifier("deleteAccountButton")
                .confirmationDialog(
                    "Delete your Waypoint account?",
                    isPresented: $isConfirmingDeletion,
                    titleVisibility: .visible
                ) {
                    Button("Delete Account", role: .destructive) { deleteAccount() }
                } message: {
                    Text("This permanently deletes your account, the Favorites and Recents backed up to it, and any traffic reports you've filed, and removes them from this phone. It can't be undone.")
                }
                .alert(
                    "Couldn't Delete Account",
                    isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })
                ) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(deletionError ?? "")
                }
            } footer: {
                if !coordinator.isBackendConfigured {
                    Text("Signed in on this device only — Waypoint has no server configured yet, so this account's Favorites and Recents stay on this phone.")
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
                    Text("Signed out, Favorites and Recents sync across your own Apple devices via iCloud. Signed in, your account keeps its own and syncs them to every device you sign in on.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    SignInWithAppleButton(.signIn) { request in
                        coordinator.prepare(request)
                    } onCompletion: { result in
                        switch result {
                        case .success(let authorization):
                            Task { await coordinator.signIn(with: authorization) }
                        case .failure(let error):
                            // The user canceled, or Apple's own sheet failed outright and already
                            // told them — nothing left for this screen to say.
                            print("Sign in with Apple failed: \(error.localizedDescription)")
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

    private func deleteAccount() {
        isDeletingAccount = true
        Task {
            defer { isDeletingAccount = false }
            do {
                try await coordinator.deleteAccount()
            } catch ASAuthorizationError.canceled {
                // They backed out at Apple's confirmation prompt; nothing was deleted.
            } catch {
                deletionError = "Your account is still active. Check your connection and try again, or contact support. (\(error.localizedDescription))"
            }
        }
    }

    private var legalSection: some View {
        Section("Legal & Support") {
            Link("Privacy Policy", destination: AppInfo.privacyPolicyURL)
            Link("Terms of Use", destination: AppInfo.termsURL)
            Link("Support", destination: AppInfo.supportURL)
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
                            Text(report.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            Text("\(report.date.formatted(date: .abbreviated, time: .shortened)) · v\(report.appVersion) · iOS \(report.osVersion)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                Button("Clear Reports", role: .destructive) { diagnostics.clearReports() }
                    .font(.caption)
            }

            if !diagnostics.isDetailedReportingAvailable {
                Text("Detailed crash/hang diagnostics need iOS 27 or later. The last-session status above still works on this OS version.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        } header: {
            Text("Diagnostics")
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
