import Foundation
import Observation
import WatchConnectivity

/// What the watch needs from the phone's trip, read in one place so the publishing decision
/// (`WatchGuidance.plan`) is a pure function of it.
struct WatchTrip: Equatable {
    var generation = 0
    var isActive = false
    var arrived = false
    var rerouting = false
    /// A trip with rides. Underground no fix arrives to republish it, so it keeps a heartbeat.
    var isTransit = false
    var instruction = ""
    var symbol = "arrow.up"
    var distance: String?
    var remaining: TimeInterval = 0
    /// The timestamp of the phone's latest fix, if any.
    var fixTime: Date?
    var line: String?
    var exit: String?
    var subway = false
}

extension WatchTrip {
    /// Everything `WatchNavigation` observes: reading this inside `withObservationTracking`
    /// registers each value it publishes, including the ride the timetable moves the rider onto.
    @MainActor
    init(_ trip: NavigationViewModel) {
        _ = trip.timetablePlacement
        let ride = trip.currentRide
        self.init(generation: trip.tripGeneration, isActive: trip.isActive, arrived: trip.hasAnnouncedArrival,
                  rerouting: trip.rerouter.isRunning,
                  isTransit: !(trip.route?.transitSteps.isEmpty ?? true),
                  instruction: trip.currentStep?.instruction ?? "",
                  symbol: trip.currentStep?.maneuverIcon ?? "arrow.up",
                  distance: trip.formattedDistanceToNextStep, remaining: trip.remainingTime,
                  fixTime: trip.currentLocation?.timestamp,
                  line: ride?.displayLine, exit: ride?.arrivalStop,
                  subway: ride?.vehicle.uppercased() == "SUBWAY")
    }
}

extension WatchGuidance {
    /// How long the watch shows "Navigation ended" (`Inbox.display`).
    static let endedWindow: TimeInterval = 60

    struct Plan: Equatable {
        /// The value to send, or nil when the watch already has it.
        var send: WatchGuidance?
        /// Republish every 20 s: on a transit trip, where underground no fix republishes and the
        /// timetable alone moves the rider, and during a reroute, which may outlast the watch's
        /// 45 s freshness window.
        var heartbeat: Bool
    }

    /// The phone side's state and dedupe decision.
    /// - Parameters:
    ///   - previous: the last value delivered to the application context.
    ///   - started: when this trip began, the observation time before any fix.
    ///   - newTrip: the trip generation changed since `previous`.
    ///   - force: a heartbeat or connectivity change asks to resend the current state.
    static func plan(for trip: WatchTrip, previous: WatchGuidance?, started: Date, newTrip: Bool,
                     force: Bool, now: Date) -> Plan {
        let ongoing = trip.isActive && !trip.arrived
        let heartbeat = ongoing && (trip.isTransit || trip.rerouting)
        let state: State
        var observed = now
        if !ongoing {
            switch previous?.state {
            case nil, .idle?:
                state = .idle
            case .ended?:
                // Resending "ended" with a fresh time would show it for another minute on every
                // reconnect: keep the first one and go idle once the watch would have.
                guard let previous, now.timeIntervalSince(previous.sent) >= endedWindow else {
                    return Plan(send: nil, heartbeat: false)
                }
                state = .idle
            case .active?, .rerouting?:
                state = .ended
            }
        } else if trip.rerouting {
            state = .rerouting
        } else {
            observed = trip.fixTime ?? (trip.subway ? .distantPast : started)
            state = .active(Step(instruction: trip.instruction, symbol: trip.symbol, distance: trip.distance,
                                 arrival: observed.addingTimeInterval(trip.remaining),
                                 line: trip.line, exit: trip.exit))
        }
        if !force, !newTrip, let previous {
            if case .active(let old) = previous.state, case .active(let next) = state {
                if old.instruction == next.instruction, old.symbol == next.symbol,
                   old.line == next.line, old.exit == next.exit,
                   now.timeIntervalSince(previous.sent) < 3 { return Plan(send: nil, heartbeat: heartbeat) }
            } else if state == previous.state {
                return Plan(send: nil, heartbeat: heartbeat)
            }
        }
        let subway = ongoing && !trip.rerouting && trip.subway
        return Plan(send: WatchGuidance(sent: now, observed: observed, state: state, subway: subway),
                    heartbeat: heartbeat)
    }
}

/// Observe the shared trip independently of ActivityKit authorization and screen lifetime.
@MainActor
final class WatchNavigation: NSObject, WCSessionDelegate {
    static let shared = WatchNavigation()
    private var previous: WatchGuidance?
    private var heartbeat: Task<Void, Never>?

    private func setHeartbeat(_ enabled: Bool) {
        guard enabled else {
            heartbeat?.cancel()
            heartbeat = nil
            return
        }
        guard heartbeat == nil else { return }
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self else { return }
                // The map's timetable timer may be suspended with its view: move the rider here too.
                NavigationViewModel.shared.refreshTimetablePlacement()
                self.publish(force: true)
            }
        }
    }

    private var observing = false
    private var started = Date()
    private var generation: Int?

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private func publish(force: Bool = false) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else {
            setHeartbeat(false)
            previous = nil
            return
        }
        let navigation = NavigationViewModel.shared
        let trip: WatchTrip
        if observing {
            trip = WatchTrip(navigation)
        } else {
            observing = true
            trip = withObservationTracking {
                WatchTrip(navigation)
            } onChange: {
                Task { @MainActor [self] in
                    observing = false
                    publish()
                }
            }
        }

        let now = Date()
        let newTrip = generation != trip.generation
        if newTrip {
            generation = trip.generation
            started = now
        }
        let plan = WatchGuidance.plan(for: trip, previous: previous, started: started, newTrip: newTrip,
                                      force: force, now: now)
        setHeartbeat(plan.heartbeat)
        guard let value = plan.send, let data = try? JSONEncoder().encode(value) else { return }
        // Context coalesces while asleep. The foreground fast path may arrive out of order.
        if session.isReachable { session.sendMessageData(data, replyHandler: nil) }
        do {
            try session.updateApplicationContext([WatchGuidance.key: data])
            previous = value
        } catch {
            // Recompute on the next fix or connectivity change. Never queue old turns.
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor in publish(force: true) }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in publish(force: true) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in publish(force: true) }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}
