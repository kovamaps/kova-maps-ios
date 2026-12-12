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
    static let shared = LiveETA(backend: SupabaseBackend.shared, defaults: .standard) {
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
    private static let key = "liveETA.pendingStops"
    // Record the handle before presenting the link. After termination every handle is a stop.
    private var handles: [Handle] {
        didSet { defaults.set(try? JSONEncoder().encode(handles), forKey: Self.key) }
    }
    private var active: Handle?
    private var estimate: (() -> Date?)?
    private var session = 0
    private var running: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private(set) var link: Link?
    private(set) var failed = false
    private(set) var delayed = false
    var sharing: Bool { estimate != nil }
    var creating: Bool { sharing && active == nil }
    var stopping: Bool { !sharing && handles.contains { $0.owner == owner() && $0.expiry > Date() } }
    var signedIn: Bool { owner() != nil }

    init(backend: any ETABackend, defaults: UserDefaults, owner: @escaping () -> UUID?) {
        self.backend = backend
        self.defaults = defaults
        self.owner = owner
        handles = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Handle].self, from: $0) } ?? []
    }

    func start(estimate: @escaping () -> Date?) {
        guard !sharing, !stopping, running == nil else { return }
        failed = false
        guard let owner = owner(), let arrival = estimate(), arrival > Date(),
              arrival.timeIntervalSinceNow <= 43200 else { failed = true; return }
        session = AccountSession.generation
        self.estimate = estimate
        running = Task {
            do {
                guard current(owner) else { clear(); await drainStops(); return }
                let result = try await backend.createETA(owner: owner, arrival: arrival)
                let handle = Handle(owner: owner, id: result.id, expiry: result.expires_at)
                handles.append(handle)
                if current(owner), let url = result.viewerURL, handle.expiry > Date(), self.estimate?() != nil {
                    active = handle
                    link = Link(id: handle.id, url: url)
                } else {
                    failed = sharing
                    clear()
                }
            } catch {
                failed = sharing
                clear()
            }
            await drainStops()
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
        estimate = nil
        active = nil
        link = nil
        delayed = false
    }

    func stop() {
        clear()
        resume()
    }

    func waitForRequests() async { await running?.value }

    func beforeSignOut() async {
        stop()
        await waitForRequests()
    }

    // Stop never cancels an in-flight POST. Its completion drains revocations before
    // scheduling the next tick, including a create that finished after cancellation.
    func resume() {
        guard running == nil, !handles.isEmpty else { return }
        timer?.cancel()
        running = Task {
            if let active {
                if current(active.owner), let arrival = estimate?(), arrival > Date(), arrival < active.expiry {
                    do {
                        let ok = try await backend.updateETA(owner: active.owner, update: .init(id: active.id, arrival: arrival))
                        if sharing && !ok { failed = true; clear() }
                        delayed = false
                    } catch { delayed = sharing }
                } else {
                    failed = true
                    clear()
                }
            }
            await drainStops()
        }
    }

    private func drainStops() async {
        if let active, active.expiry <= Date() || !current(active.owner) {
            failed = true
            clear()
        }
        handles.removeAll { $0.expiry <= Date() }
        for handle in handles where handle != active && handle.owner == owner() {
            do {
                // false on a null update means already stopped, expired or missing.
                _ = try await backend.updateETA(owner: handle.owner, update: .init(id: handle.id, arrival: nil))
                handles.removeAll { $0 == handle }
            } catch { /* Retain for the next tick or the owner's next sign-in. */ }
        }
        running = nil
        guard handles.contains(where: { $0.owner == owner() }) else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            self?.resume()
        }
    }
}
