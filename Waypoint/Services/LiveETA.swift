import Foundation
import Observation

struct ETACreation: Decodable, Sendable {
    let id: UUID
    let token: String
    let expires_at: Date

    var viewerURL: URL? {
        guard token.utf8.count == 64, token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return URL(string: "https://app.kovamaps.com/eta.html#\(token)")
    }
}

struct ETAUpdate: Encodable, Sendable {
    let id: UUID
    let arrival: Date?

    enum CodingKeys: String, CodingKey { case p_id, p_arrival }

    func encode(to encoder: Encoder) throws {
        var body = encoder.container(keyedBy: CodingKeys.self)
        try body.encode(id, forKey: .p_id)
        if let arrival {
            try body.encode(arrival.ISO8601Format(), forKey: .p_arrival)
        } else {
            try body.encodeNil(forKey: .p_arrival)
        }
    }
}

protocol ETABackend: Sendable {
    func createETA(owner: UUID, arrival: Date) async throws -> ETACreation
    func updateETA(owner: UUID, update: ETAUpdate) async throws -> Bool
}

@MainActor @Observable
final class LiveETA {
    static let shared = LiveETA(backend: SupabaseBackend.shared, defaults: .standard, enabled: FeatureFlags.liveETA) {
        AccountStore.shared.account.flatMap { UUID(uuidString: $0.id) }
    }

    struct Link: Identifiable {
        let id: UUID
        let url: URL
    }

    private struct Handle: Codable, Equatable {
        let owner: UUID
        let id: UUID
        let expiry: Date
    }

    private let backend: any ETABackend
    private let defaults: UserDefaults
    private let owner: () -> UUID?
    /// `FeatureFlags.liveETA`. Off, nothing is created, refreshed or revoked: the RPCs it would
    /// call aren't deployed. `stop()` still clears local state.
    let enabled: Bool
    /// `update_eta` refuses a refresh (PT429) within ten seconds of the link's creation or last
    /// successful refresh. A resume inside that window waits for the regular minute tick.
    private let refreshCooldown: TimeInterval
    private var lastWrite: Date?
    private static let key = "liveETA.pendingStops"
    // Record the handle before presenting the link. After termination every handle is a stop.
    private var handles: [Handle] {
        didSet { defaults.set(try? JSONEncoder().encode(handles), forKey: Self.key) }
    }
    private var active: Handle?
    private var estimate: (() -> Date?)?
    private var session = 0
    private var running: Task<Void, Never>?
    private var refreshing: UUID?
    private var revocations: [UUID: Task<Void, Never>] = [:]
    private var retryTimer: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private(set) var link: Link?
    private(set) var failed = false
    /// The estimate moved past the server-fixed expiry. Distinct from `failed` so the row can
    /// ask for a new link instead of the generic unavailable message.
    private(set) var expired = false
    private(set) var delayed = false
    var sharing: Bool { estimate != nil }
    var creating: Bool { sharing && active == nil }
    /// A revoke is still outstanding. It does not block `start`: old handles keep retrying.
    var stopping: Bool { !sharing && handles.contains { $0.owner == owner() && $0.expiry > Date() } }
    var signedIn: Bool { owner() != nil }

    init(backend: any ETABackend, defaults: UserDefaults, enabled: Bool = true,
         refreshCooldown: TimeInterval = 10, owner: @escaping () -> UUID?) {
        self.backend = backend
        self.defaults = defaults
        self.enabled = enabled
        self.refreshCooldown = refreshCooldown
        self.owner = owner
        handles = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Handle].self, from: $0) } ?? []
    }

    func start(estimate: @escaping () -> Date?) {
        // Pending revokes stay in `handles` and retry from `drainStops`. One failed stop must
        // not block a new link for the rest of the expiry window.
        guard enabled, !sharing, running == nil else { return }
        drainStops()
        failed = false
        expired = false
        guard let owner = owner(), let arrival = estimate(), arrival > Date(),
              arrival.timeIntervalSinceNow <= 43200 else { failed = true; return }
        session = AccountSession.generation
        self.estimate = estimate
        running = Task {
            defer { finishRequest() }
            do {
                guard current(owner) else { clear(); return }
                let result = try await backend.createETA(owner: owner, arrival: arrival)
                let handle = Handle(owner: owner, id: result.id, expiry: result.expires_at)
                handles.append(handle)
                lastWrite = Date()
                if current(owner), let url = result.viewerURL, let latest = self.estimate?(), latest > Date() {
                    guard latest < handle.expiry else { expired = true; clear(); return }
                    active = handle
                    link = Link(id: handle.id, url: url)
                } else {
                    failed = current(owner)
                    clear()
                }
            } catch {
                failed = current(owner)
                clear()
            }
        }
    }

    func finished(id: UUID, sent: Bool) {
        guard link?.id == id else { return }
        link = nil
        if !sent { stop() }
    }

    private func current(_ id: UUID) -> Bool {
        sharing && owner() == id && session == AccountSession.generation
    }

    private func clear() {
        timer?.cancel()
        estimate = nil
        active = nil
        link = nil
        delayed = false
    }

    func stop() {
        failed = false
        expired = false
        clear()
        resume()
    }

    func waitForRequests() async {
        await running?.value
        for task in revocations.values { await task.value }
    }

    /// Revokes the live link before the session goes away, waiting at most `deadline` so a
    /// stalled network can't hold up sign-out. A revoke still outstanding stays queued for when
    /// this owner signs in again, or lapses at the link's expiry.
    func beforeSignOut(deadline: Duration = .seconds(3)) async {
        stop()
        let gate = Gate()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            gate.continuation = done
            gate.timeout = Task { try? await Task.sleep(for: deadline); gate.open() }
            Task { await self.waitForRequests(); gate.open() }
        }
    }

    @MainActor private final class Gate {
        var continuation: CheckedContinuation<Void, Never>?
        var timeout: Task<Void, Never>?
        func open() {
            timeout?.cancel()
            continuation?.resume()
            continuation = nil
        }
    }

    // Serialize a link's refresh and revoke. Unrelated revocations never own the
    // foreground request slot, even while the network is stalled.
    func resume() {
        guard enabled else { return }
        drainStops()
        refresh()
    }

    private func refresh() {
        guard running == nil, let active else { return }
        // Inside the server's cooldown the scheduled tick stays in place and sends this instead.
        if let lastWrite, Date().timeIntervalSince(lastWrite) < refreshCooldown, timer != nil { return }
        timer?.cancel()
        refreshing = active.id
        running = Task {
            defer { finishRequest() }
            guard current(active.owner), let arrival = estimate?(), arrival > Date() else {
                clear()
                return
            }
            guard arrival < active.expiry else { expired = true; clear(); return }
            do {
                let ok = try await backend.updateETA(owner: active.owner, update: .init(id: active.id, arrival: arrival))
                guard current(active.owner) else { clear(); return }
                if !ok { failed = true; clear() }
                lastWrite = Date()
                delayed = false
            } catch { delayed = current(active.owner) }
        }
    }

    private func finishRequest() {
        refreshing = nil
        running = nil
        if let active {
            if !current(active.owner) {
                clear()
            } else if active.expiry <= Date() || (estimate?() ?? .distantPast) >= active.expiry {
                expired = true
                clear()
            }
        }
        if active == nil {
            drainStops()
        } else {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                self?.refresh()
            }
        }
    }

    private func drainStops() {
        retryTimer?.cancel()
        guard enabled else { return }
        handles.removeAll { $0.expiry <= Date() }
        let pending = handles.filter { $0 != active && $0.id != refreshing && $0.owner == owner() }
        guard !pending.isEmpty else { return }
        for handle in pending where revocations[handle.id] == nil {
            revocations[handle.id] = Task {
                defer { revocations[handle.id] = nil }
                guard owner() == handle.owner, handle.expiry > Date() else { return }
                do {
                    // A false reply also confirms the link is no longer live.
                    _ = try await backend.updateETA(owner: handle.owner, update: .init(id: handle.id, arrival: nil))
                    handles.removeAll { $0 == handle }
                } catch { /* Retry on the next tick or when this owner returns. */ }
            }
        }
        retryTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            self?.drainStops()
        }
    }
}
