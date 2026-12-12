import Foundation
import Observation
import WatchConnectivity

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
        let trip = NavigationViewModel.shared
        if !observing {
            observing = true
            withObservationTracking {
                _ = trip.route
                _ = trip.tripGeneration
                _ = trip.currentLocation
                _ = trip.hasAnnouncedArrival
                _ = trip.rerouter.isRunning
                _ = trip.remainingTime
                _ = trip.currentStepIndex
            } onChange: {
                Task { @MainActor [self] in
                    observing = false
                    publish()
                }
            }
        }

        let now = Date()
        let newTrip = generation != trip.tripGeneration
        if newTrip {
            generation = trip.tripGeneration
            started = now
        }
        let state: WatchGuidance.State
        var observed = now
        var underground = false
        if !trip.isActive || trip.hasAnnouncedArrival {
            state = previous == nil || previous?.state == .idle ? .idle : .ended
        } else if trip.rerouter.isRunning {
            state = .rerouting
        } else {
            let ride = trip.currentRide
            underground = ride?.vehicle.uppercased() == "SUBWAY"
            observed = trip.currentLocation?.timestamp ?? (underground ? .distantPast : started)
            let step = WatchGuidance.Step(
                instruction: trip.currentStep?.instruction ?? "",
                symbol: trip.currentStep?.maneuverIcon ?? "arrow.up",
                distance: trip.formattedDistanceToNextStep,
                arrival: observed.addingTimeInterval(trip.remainingTime),
                line: ride?.displayLine, exit: ride?.arrivalStop)
            state = .active(step)
        }
        setHeartbeat(underground)
        if !force, !newTrip, let previous {
            if case .active(let old) = previous.state, case .active(let next) = state {
                if old.instruction == next.instruction, old.symbol == next.symbol,
                   old.line == next.line, old.exit == next.exit,
                   now.timeIntervalSince(previous.sent) < 3 { return }
            } else if state == previous.state { return }
        }

        let value = WatchGuidance(sent: now, observed: observed, state: state, subway: underground)
        guard let data = try? JSONEncoder().encode(value) else { return }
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
