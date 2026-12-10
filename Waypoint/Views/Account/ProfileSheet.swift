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
    @State private var isConfirmingSignOut = false
    @State private var isConfirmingDiscard = false
    @State private var isConfirmingLegacyImport = false
    @State private var isConfirmingLegacyDiscard = false

    var body: some View {
        NavigationStack {
            List {
                accountSection
                legacySection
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
        .alert("Add this phone's places to your account?",
               isPresented: Binding(get: { coordinator.pendingGuestImport != nil },
                                    set: { if !$0 && coordinator.pendingGuestImport != nil { coordinator.declineGuestImport() } })) {
            Button("Add to Account") { coordinator.importGuestData() }
            Button("Not Now", role: .cancel) { coordinator.declineGuestImport() }
        } message: {
            Text(Self.guestImportMessage(coordinator.pendingGuestImport))
        }
        .alert("Already in Your Account",
               isPresented: Binding(get: { coordinator.pendingGuestImport == nil && coordinator.pendingGuestConflict != nil },
                                    set: { if !$0 && coordinator.pendingGuestConflict != nil { coordinator.declineGuestConflict() } })) {
            Button("Keep Account Version") { coordinator.keepAccountVersion() }
            Button("Use This Phone's Version") { coordinator.useGuestVersion() }
            Button("Not Now", role: .cancel) { coordinator.declineGuestConflict() }
        } message: {
            Text(Self.guestConflictMessage(coordinator.pendingGuestConflict))
        }
    }

    /// Names each favorite the choice concerns and, when the account shows it under another
    /// name, the name it is saved as there, so the person knows which favorite "Use This Phone's
    /// Version" changes: "“100 Main Street” is already in your account as “102 Main St”." At most
    /// `conflictNamesShown` are named, then "and N more", so a long list keeps the alert readable.
    static func guestConflictMessage(_ conflict: SyncCoordinator.GuestConflict?) -> String {
        guard let conflict else { return "" }
        func quoted(_ name: String) -> String { "\u{201C}\(name)\u{201D}" }
        let pairs = zip(conflict.favorites.map(\.displayTitle), conflict.accountNames).map { (guest: $0, account: $1) }
        if pairs.count == 1, let pair = pairs.first {
            let how = pair.guest == pair.account ? "with another pin" : "as \(quoted(pair.account))"
            return "\(quoted(pair.guest)) is already in your account \(how)."
        }
        let how = pairs.contains { $0.guest != $0.account } ? "under another name" : "with another pin"
        var list = pairs.prefix(conflictNamesShown)
            .map { $0.guest == $0.account ? quoted($0.guest) : "\(quoted($0.guest)) as \(quoted($0.account))" }
        let more = pairs.count - list.count
        if more > 0 { list.append("and \(more) more") }
        return "\(pairs.count) favorites are already in your account \(how): \(list.joined(separator: ", "))."
    }

    /// How many favorites the conflict prompt names before "and N more".
    static let conflictNamesShown = 3

    static func guestImportMessage(_ offer: SyncCoordinator.GuestImport?) -> String {
        guard let offer else { return "" }
        var parts: [String] = []
        if offer.favorites > 0 { parts.append(offer.favorites == 1 ? "1 favorite" : "\(offer.favorites) favorites") }
        if offer.recents > 0 { parts.append(offer.recents == 1 ? "1 recent search" : "\(offer.recents) recent searches") }
        return "\(parts.joined(separator: " and ")) saved while signed out. Not now keeps them on this phone for when you're signed out."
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

                Button("Sign Out", role: .destructive) { isConfirmingSignOut = true }
                .disabled(coordinator.isChangingAccount)
                .confirmationDialog("Sign out?", isPresented: $isConfirmingSignOut, titleVisibility: .visible) {
                    Button("Sign Out", role: .destructive) {
                        Task {
                            switch await coordinator.signOut() {
                            case .wouldDiscardUnsynced: isConfirmingDiscard = true
                            case .busy, .signedOut: break
                            }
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
                Button(role: .destructive) { isConfirmingDelete = true } label: {
                    HStack {
                        Text("Delete Account")
                        if isDeletingAccount { Spacer(); ProgressView() }
                    }
                }
                .disabled(isDeletingAccount || coordinator.isChangingAccount)
                .confirmationDialog("Delete your account?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
                    Button("Delete Account", role: .destructive) {
                        isDeletingAccount = true
                        Task {
                            do {
                                try await coordinator.deleteAccount()
                            } catch ASAuthorizationError.canceled {
                                // Backed out at Apple's confirmation: nothing was deleted.
                            } catch {
                                deleteError = error.localizedDescription
                            }
                            isDeletingAccount = false
                        }
                    }
                } message: {
                    Text("This removes your account and the Favorites and Recents saved to it, on the server and on this phone.")
                }
                .alert("Couldn't delete account", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(deleteError ?? "")
                }
            } footer: {
                if !coordinator.isBackendConfigured {
                    Text("Signed in on this device only — Kova Maps has no server configured yet, so this account's Favorites and Recents stay on this phone.")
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

    /// The list older builds kept for whoever used this phone, quarantined at the upgrade: whose
    /// it is isn't known, so it's in nobody's places until someone says it's theirs.
    @ViewBuilder
    private var legacySection: some View {
        if let legacy = coordinator.legacyPlaces {
            Section {
                Button("Add to My Places") { isConfirmingLegacyImport = true }
                    .disabled(coordinator.isChangingAccount)
                    .confirmationDialog("Are these your places?", isPresented: $isConfirmingLegacyImport, titleVisibility: .visible) {
                        Button(coordinator.account == nil ? "Add to This Phone's Places" : "Add to My Account") {
                            coordinator.importLegacyPlaces()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("They were saved on this phone by an earlier version of Kova Maps, which kept one list for whoever used the app. Add them only if they're yours.")
                    }
                Button("Delete from This Phone", role: .destructive) { isConfirmingLegacyDiscard = true }
                    .confirmationDialog("Delete these places?", isPresented: $isConfirmingLegacyDiscard, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) { coordinator.discardLegacyPlaces() }
                        Button("Cancel", role: .cancel) {}
                    }
            } header: {
                Text("From an Earlier Version")
            } footer: {
                Text("\(Self.placesSummary(legacy)) from before Kova Maps kept places per account. They aren't shown anywhere until you add them.")
            }
        }
    }

    static func placesSummary(_ offer: SyncCoordinator.GuestImport) -> String {
        var parts: [String] = []
        if offer.favorites > 0 { parts.append(offer.favorites == 1 ? "1 favorite" : "\(offer.favorites) favorites") }
        if offer.recents > 0 { parts.append(offer.recents == 1 ? "1 recent search" : "\(offer.recents) recent searches") }
        return parts.joined(separator: " and ").capitalizedFirst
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

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
