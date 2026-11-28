import Network
import Observation
import Synchronization

/// Tracks whether the device currently has a usable network path.
///
/// The app leans hard on disk-cached data by design, so it stays mostly usable offline — but a
/// place search, a fresh route, or a photo that isn't cached yet will just spin silently with no
/// explanation. Surfacing connectivity lets the UI say so instead.
@Observable
@MainActor
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    private(set) var isConnected = true {
        didSet { if isConnected, !oldValue { reconnects += 1 } }
    }
    /// How many times the phone has come back online. A load notes it when it starts, so a
    /// reconnect during the attempt (before its failure is known) still counts as one after it.
    private(set) var reconnects = 0

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.danielguzman.waypoint.network-monitor")

    /// The same answer, readable from any isolation domain.
    ///
    /// `isConnected` is main-actor state because it drives the UI. The caches and services that
    /// need to know whether to fall back to stale data run off the main actor and can't await a
    /// hop just to read a flag, and they only need the last known answer rather than a
    /// guaranteed-current one — a fetch attempted a moment after the path dropped just fails and
    /// falls back anyway. Written only from `pathUpdateHandler`, which NWPathMonitor serialises
    /// onto one queue.
    nonisolated(unsafe) private(set) static var isOffline = false
    /// `reconnects`, readable from any isolation domain (the photo fetcher's actor): bumped on
    /// the monitor's queue the moment the path comes back, before the main actor hears of it.
    nonisolated static var reconnectCount: Int { reconnectCounter.load(ordering: .relaxed) }
    nonisolated private static let reconnectCounter = Atomic<Int>(0)

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            if connected, NetworkMonitor.isOffline { NetworkMonitor.reconnectCounter.add(1, ordering: .relaxed) }
            NetworkMonitor.isOffline = !connected
            Task { @MainActor in
                self?.isConnected = connected
            }
        }
        monitor.start(queue: queue)
    }
}
