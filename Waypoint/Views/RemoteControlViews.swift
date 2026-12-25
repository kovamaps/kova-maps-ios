import SwiftUI

/// Puts Tower's controls on screen: the update and maintenance gates over everything, the
/// announcement banner at the top, and unread messages one at a time.
struct RemoteControlsModifier: ViewModifier {
    @State private var remote = RemoteConfigService.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if remote.showsUpdateNudge, !remote.isInMaintenance {
                    UpdateNudge(message: remote.config.latestVersion.message, update: { UIApplication.shared.open(RemoteConfig.webURL(remote.config.storeURL.absoluteString) ?? RemoteConfig.defaultStoreURL) }, dismiss: { remote.dismissUpdateNudge() })
                        .padding(.horizontal, 12)
                        .padding(.bottom, 96)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .overlay(alignment: .top) {
                if let announcement = remote.liveAnnouncement, !remote.requiresUpdate, !remote.isInMaintenance {
                    AnnouncementBanner(announcement: announcement) { remote.dismissAnnouncement() }
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .overlay {
                if remote.requiresUpdate {
                    GateView(
                        symbol: "arrow.down.app",
                        title: "Update Kova Maps",
                        message: remote.config.minimumVersion.message.isEmpty
                            ? "This version is no longer supported. Please update to keep using Kova Maps."
                            : remote.config.minimumVersion.message,
                        actionTitle: "Open the App Store"
                    ) {
                        UIApplication.shared.open(RemoteConfig.webURL(remote.config.storeURL.absoluteString) ?? RemoteConfig.defaultStoreURL)
                    }
                } else if remote.isInMaintenance {
                    GateView(
                        symbol: "wrench.and.screwdriver",
                        title: "Back shortly",
                        message: remote.config.maintenance.message.isEmpty
                            ? "Kova Maps is down for maintenance."
                            : remote.config.maintenance.message,
                        actionTitle: "Try again"
                    ) {
                        Task { await remote.refresh(force: true) }
                    }
                }
            }
            .sheet(item: Binding(
                get: { remote.requiresUpdate || remote.isInMaintenance || remote.isNavigating ? nil : remote.pendingMessages.first },
                set: { _ in }
            )) { message in
                MessageCard(message: message) { remote.markRead(message) }
                    .presentationDetents([.medium])
                    .interactiveDismissDisabled()
            }
            .animation(reduceMotion ? nil : .snappy, value: remote.liveAnnouncement?.dismissalKey)
            .task { await remote.refresh(force: true) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await remote.refresh() } }
            }
    }
}

extension View {
    func remoteControls() -> some View { modifier(RemoteControlsModifier()) }
}

private extension RemoteConfig.Announcement.Level {
    var tint: Color {
        switch self {
        case .info: .blue
        case .warning: .orange
        case .critical: .red
        }
    }

    var symbol: String {
        switch self {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .critical: "exclamationmark.octagon.fill"
        }
    }
}

struct AnnouncementBanner: View {
    let announcement: RemoteConfig.Announcement
    let dismiss: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: announcement.level.symbol)
                .foregroundStyle(announcement.level.tint)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                if !announcement.title.isEmpty { Text(announcement.title).font(.subheadline.weight(.semibold)) }
                if !announcement.body.isEmpty { Text(announcement.body).font(.footnote).foregroundStyle(.secondary) }
                // Checked again at the tap, not only when the config was read.
                if let url = announcement.url.flatMap({ RemoteConfig.webURL($0.absoluteString) }) {
                    Button("Learn more") { openURL(url) }.font(.footnote.weight(.semibold))
                }
            }
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(.secondary).padding(6)
            }
            .accessibilityLabel("Dismiss announcement")
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .contain)
    }
}

struct UpdateNudge: View {
    let message: String
    let update: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.app.fill").font(.title3).foregroundStyle(.tint)
            Text(message.isEmpty ? "A new version of Kova Maps is available." : message)
                .font(.footnote.weight(.medium))
            Spacer(minLength: 0)
            Button("Update", action: update).font(.footnote.weight(.semibold)).buttonStyle(.borderedProminent).controlSize(.small)
            Button(action: dismiss) { Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary).padding(4) }
                .accessibilityLabel("Dismiss update notice")
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}

struct MessageCard: View {
    let message: RemoteMessage
    let done: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(message.title, systemImage: message.level.symbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(message.level.tint, .primary)
            ScrollView { Text(message.body).font(.body).frame(maxWidth: .infinity, alignment: .leading) }
            HStack {
                if let url = message.url.flatMap({ RemoteConfig.webURL($0.absoluteString) }) {
                    Button("Open link") { openURL(url) }.buttonStyle(.bordered)
                }
                Spacer()
                Button("Got it", action: done).buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
    }
}

struct GateView: View {
    let symbol: String
    let title: String
    let message: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: symbol).font(.system(size: 54, weight: .semibold)).foregroundStyle(.tint)
            Text(title).font(.title.bold())
            Text(message).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(actionTitle, action: action).buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .accessibilityElement(children: .contain)
    }
}
