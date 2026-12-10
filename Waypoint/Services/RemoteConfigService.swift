import Foundation
import Observation
import OSLog
import Synchronization

/// The current remote config, readable from any isolation domain. Services on other actors
/// (the indoor map actor, background work) ask here instead of hopping to the main actor.
enum RemoteFlags {
    private static let current = Mutex(RemoteConfig.normal)

    static var config: RemoteConfig { current.withLock { $0 } }
    static func allows(_ feature: RemoteConfig.Feature) -> Bool { current.withLock { $0.allows(feature) } }
    /// Posted on the main thread after `set` changes the config, so what is already on screen
    /// (a toll banner on the car, the camera markers while parked) can follow a switch at once.
    static let didChange = Notification.Name("RemoteFlagsDidChange")

    static func set(_ config: RemoteConfig) {
        let changed = current.withLock { held -> Bool in
            defer { held = config }
            return held != config
        }
        guard changed else { return }
        if Thread.isMainThread {
            NotificationCenter.default.post(name: didChange, object: nil)
        } else {
            DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
        }
    }
}

/// Fetches Tower's switches and messages at launch and whenever the app comes back to the
/// foreground, keeps the last good copy on disk, and publishes it for the gate views.
///
/// Failure is always "keep what we had": offline, Supabase down, or a bad response leaves the
/// cached config (or the all-on default) in place.
@Observable
@MainActor
final class RemoteConfigService {
    static let shared = RemoteConfigService()

    private(set) var config: RemoteConfig
    /// Messages not yet shown on this device, oldest first.
    private(set) var pendingMessages: [RemoteMessage] = []
    private(set) var dismissedAnnouncement: String?

    private let backend: SupabaseBackend
    private let defaults: UserDefaults
    /// Tower's messages for whoever is signed in (`SupabaseBackend.appMessagesData`; a stub in
    /// tests).
    private let fetchMessages: @Sendable () async throws -> Data
    private var lastFetch = Date.distantPast
    private var fetching = false
    /// Signed in or out while a fetch was out: fetch again for the new account when it ends.
    private var refetchForNewAccount = false
    private var scopeObserver: NSObjectProtocol?

    private static let configKey = "remoteConfig.v1"
    private static let seenMessagesKey = "remoteConfig.seenMessages"
    private static let dismissedAnnouncementKey = "remoteConfig.dismissedAnnouncement"
    private static let dismissedUpdateKey = "remoteConfig.dismissedUpdate"
    private(set) var dismissedUpdate: String?
    /// Tells Tower this install is in use, once per UTC hour (`HourlyCheckIn`).
    let checkIn: HourlyCheckIn

    init(backend: SupabaseBackend = .shared, defaults: UserDefaults = .standard,
         fetchMessages: (@Sendable () async throws -> Data)? = nil,
         sendCheckIn: HourlyCheckIn.Send? = nil) {
        self.backend = backend
        self.defaults = defaults
        self.fetchMessages = fetchMessages ?? { try await backend.appMessagesData() }
        checkIn = HourlyCheckIn(defaults: defaults, send: sendCheckIn ?? Self.checkInSender(backend: backend, defaults: defaults))
        if let data = defaults.data(forKey: Self.configKey), let cached = try? JSONDecoder().decode(RemoteConfig.self, from: data) {
            config = cached
        } else {
            config = .normal
        }
        dismissedAnnouncement = defaults.string(forKey: Self.dismissedAnnouncementKey)
        dismissedUpdate = defaults.string(forKey: Self.dismissedUpdateKey)
        RemoteFlags.set(config)
        scopeObserver = NotificationCenter.default.addObserver(forName: UserDataScope.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.accountChanged() }
        }
    }

    /// Signed in, out, or into another account: messages addressed to the outgoing account
    /// come off the screen, and the new account's are fetched.
    func accountChanged() {
        pendingMessages = []
        if fetching {
            refetchForNewAccount = true
        } else {
            Task { await refreshMessages() }
        }
    }

    var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    var requiresUpdate: Bool { gate == .update }
    var isInMaintenance: Bool { gate == .maintenance }

    /// A trip in progress. Nothing from Tower goes over turn-by-turn directions: the screen a
    /// driver is steering by is not ours to cover, whatever the switch says.
    var isNavigating = false
    /// True once Tower has answered during this launch. The copy on disk can be days old.
    private(set) var confirmedThisLaunch = false

    enum Gate: Equatable { case update, maintenance }

    private var gate: Gate? {
        Self.gate(config: config, appVersion: appVersion, confirmed: confirmedThisLaunch, navigating: isNavigating)
    }

    /// The full-screen gate to show, if any. A gate needs Tower's word from this launch: a phone
    /// that last heard "maintenance" and has had no signal since (an airport, a tunnel, a drive
    /// on offline maps) would otherwise stay locked out long after the maintenance ended.
    nonisolated static func gate(config: RemoteConfig, appVersion: String, confirmed: Bool, navigating: Bool) -> Gate? {
        guard confirmed, !navigating else { return nil }
        if config.requiresUpdate(currentVersion: appVersion) { return .update }
        return config.maintenance.enabled ? .maintenance : nil
    }

    /// The "update available" nudge, until dismissed for this particular latest version.
    var showsUpdateNudge: Bool {
!isNavigating && config.updateAvailable(currentVersion: appVersion) && config.latestVersion.ios != dismissedUpdate
    }

    func dismissUpdateNudge() {
        dismissedUpdate = config.latestVersion.ios
        defaults.set(dismissedUpdate, forKey: Self.dismissedUpdateKey)
    }

    /// A random id for this install, kept across launches, so Tower can count installs per version.
    var installID: UUID { InstallIdentity.id(in: defaults) }

    var liveAnnouncement: RemoteConfig.Announcement? {
        let a = config.announcement
        guard !isNavigating, a.isLive(at: Date()), a.dismissalKey != dismissedAnnouncement else { return nil }
        return a
    }

    /// What a check-in sends: this install's id, version, build and OS, to `report_client_hour`
    /// with the offset, or to `report_client` without it.
    private static func checkInSender(backend: SupabaseBackend, defaults: UserDefaults) -> HourlyCheckIn.Send {
        return { route in
            let id = InstallIdentity.id(in: defaults)
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            let osVersion = ProcessInfo.processInfo.operatingSystemVersion
            let os = "iOS \(osVersion.majorVersion).\(osVersion.minorVersion)"
            switch route {
            case .hourly(let offset):
                try await backend.reportClientHour(installID: id, version: version, build: build, osVersion: os, utcOffsetMinutes: offset)
            case .legacy:
                try await backend.reportClient(installID: id, version: version, build: build, osVersion: os)
            }
        }
    }

    /// Checks in with Tower if this UTC hour has no check-in yet. Called at launch and at
    /// every return to the foreground (through `refresh`), outside its 30-second throttle.
    /// Settings → Privacy & Data can turn the install count off; config and messages still load.
    func checkInIfDue() {
        guard backend.isConfigured else { return }
        checkIn.checkInIfDue()
    }

    /// Refreshes unless it did so very recently; `force` skips that throttle (the "Try again"
    /// button on the maintenance screen). Checks in with Tower first, once per UTC hour.
    func refresh(force: Bool = false) async {
        checkInIfDue()
        guard backend.isConfigured, !fetching else { return }
        guard force || Date().timeIntervalSince(lastFetch) > 30 else { return }
        fetching = true
        defer { fetching = false }
        lastFetch = Date()
        do {
            let data = try await backend.appConfigData()
            if let parsed = RemoteConfig.parse(data) {
                apply(parsed)
                confirmedThisLaunch = true
            }
        } catch {
            Logger.remoteConfig.notice("Remote config fetch failed, keeping cached: \(error.localizedDescription, privacy: .public)")
        }
        await refreshMessagesLocked()
        if refetchForNewAccount {
            refetchForNewAccount = false
            await refreshMessagesLocked()
        }
    }

    /// Fetches the signed-in account's messages now (not throttled).
    func refreshMessages() async {
        guard !fetching else {
            refetchForNewAccount = true
            return
        }
        fetching = true
        defer { fetching = false }
        await refreshMessagesLocked()
        if refetchForNewAccount {
            refetchForNewAccount = false
            await refreshMessagesLocked()
        }
    }

    /// Messages are per account (Tower can address one person): a reply that arrives after a
    /// sign-in or sign-out is the outgoing account's, and is dropped.
    private func refreshMessagesLocked() async {
        let session = AccountSession.generation
        do {
            let data = try await fetchMessages()
            guard AccountSession.generation == session else { return }
            let messages = RemoteMessage.parse(data)
            let seen = Set(defaults.stringArray(forKey: Self.seenMessagesKey) ?? [])
            pendingMessages = messages.filter { !seen.contains($0.id.uuidString) }
        } catch {
            Logger.remoteConfig.notice("Messages fetch failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func apply(_ newConfig: RemoteConfig) {
        config = newConfig
        RemoteFlags.set(newConfig)
        if let data = try? JSONEncoder().encode(newConfig) { defaults.set(data, forKey: Self.configKey) }
    }

    func dismissAnnouncement() {
        let key = config.announcement.dismissalKey
        dismissedAnnouncement = key
        defaults.set(key, forKey: Self.dismissedAnnouncementKey)
    }

    /// Marks a message shown here and, when signed in, on the server so Tower counts the read.
    func markRead(_ message: RemoteMessage) {
        pendingMessages.removeAll { $0.id == message.id }
        var seen = defaults.stringArray(forKey: Self.seenMessagesKey) ?? []
        seen.append(message.id.uuidString)
        defaults.set(Array(seen.suffix(500)), forKey: Self.seenMessagesKey)
        Task { try? await backend.markMessageRead(message.id) }
    }
}

extension Logger {
    /// Kova Tower's remote switches and messages.
    static let remoteConfig = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.danielguzman.waypoint", category: "remote-config")
}
