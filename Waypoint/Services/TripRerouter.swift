import CoreLocation
import MapKit
import Observation

/// The one place a trip in progress gets a new route: off the route, or a stop added.
///
/// The phone's screen and the car each used to do this themselves, and six rounds of review
/// each found a new fault where the two met: a stop added while a reroute was running was never
/// routed through, a failure took off a stop it had never tried, one screen's settings were not
/// the other's, an answer for one trip landed on the next. Here there is one request at a time;
/// a request that arrives while one is running waits and runs after it; each request knows the
/// trip it was for and the stops it carried, and commits or takes back only those.
@Observable
@MainActor
final class TripRerouter {
    enum Reason: Equatable { case offRoute, stopAdded }

    struct Request: Sendable {
        var origin: CLLocationCoordinate2D
        /// Which way the car faces at `origin`, for providers that take one (MapKit does not;
        /// it is carried so a provider that does gets it).
        var heading: CLLocationDirection? = nil
        var destination: CLLocationCoordinate2D
        var stops: [CLLocationCoordinate2D]
        var mode: DirectionsViewModel.Mode
        var avoidTolls: Bool
        var avoidHighways: Bool
        var avoidFerries: Bool
        var blocked: [CLLocationCoordinate2D]
    }

    typealias Fetch = @MainActor (Request) async -> RouteOption?

    /// Replaced in tests.
    @ObservationIgnored var fetch: Fetch = TripRerouter.liveFetch
    /// Waits out the fetch timeout and the five-second retries. Replaced in tests, so nothing
    /// waits in real time.
    @ObservationIgnored var sleep: @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    /// Roads to keep off (reported incidents and roadworks), from the phone's screen when it
    /// is running.
    @ObservationIgnored var blocked: () -> [CLLocationCoordinate2D] = { [] }
    @ObservationIgnored var avoidsFerries: () -> Bool = { false }
    /// Puts the new route in place. The phone's screen sets this, because it has more to do
    /// than swap the route (speed limits, the saved trip, the Live Activity); without it the
    /// route is swapped and nothing else.
    @ObservationIgnored var adopt: ((RouteOption) -> Void)?
    /// What went wrong, for whoever is showing the trip: why the route was asked for, and how
    /// many added stops had to come off again.
    /// `wasOffRoute`: the car had also left the route. A stop added while an off-route request
    /// was waiting makes one request of the two, said as the stop's; the driver is still off
    /// the route with no new one, which the phone has to say and try again.
    struct Failure: Equatable { var reason: Reason; var stopsRemoved: Int; var wasOffRoute = false }
    @ObservationIgnored var failureHandlers: [UUID: (Failure) -> Void] = [:]
    /// Why the route now in place was asked for.
    private(set) var lastApplied: Reason?

    private(set) var isRunning = false
    @ObservationIgnored private var isQueued = false
    @ObservationIgnored private var queuedReason = Reason.offRoute
    @ObservationIgnored private var queuedOffRoute = false
    @ObservationIgnored private var queuedTrip = -1
    /// The queued request may be left alone when its answer is the route already driven.
    @ObservationIgnored private var queuedKeep = false
    /// Stale answers in a row for one chain of requests (an added stop, a refresh).
    @ObservationIgnored private var staleChain = 0
    @ObservationIgnored private var staleChainTrip = -1
    /// The chain a scheduled stale retry belongs to; any newer request or settled answer ends it.
    @ObservationIgnored private var staleChainToken = UUID()
    @ObservationIgnored private var noFixRetries = 0
    /// Longest a route request may take before it counts as failed: the car is moving on.
    nonisolated static let fetchTimeout: TimeInterval = 10
    /// No-fix answers asked again before the request gives up: each retry is a new route
    /// request, so a long canyon must not fetch one every five seconds for a minute.
    nonisolated static let maximumNoFixRetries = 3
    @ObservationIgnored private weak var owner: NavigationViewModel?
    /// The request under way, if any (a queued one runs from inside it when it is done).
    @ObservationIgnored private var runTask: Task<Void, Never>?
    /// The latest scheduled retry (stale answer, or no fix to judge one by), waiting to ask.
    @ObservationIgnored private var retryTask: Task<Void, Never>?

    func cancelTrip() {
        runTask?.cancel()
        retryTask?.cancel()
        staleChainToken = UUID()
        isRunning = false
        isQueued = false
    }

    init(navigation: NavigationViewModel) { owner = navigation }

    /// `keepIfUnchanged`: an off-route request from the trip itself. If the answer's first few
    /// hundred metres are the route already being driven, or it starts somewhere the car no
    /// longer is, the trip keeps its route without a word.
    /// `offRoute`: carried by a scheduled retry, so a stop request that absorbed an off-route
    /// one is still judged (and fails) as off the route.
    func request(_ reason: Reason, keepIfUnchanged: Bool = false, retrying: Bool = false, offRoute: Bool? = nil) {
        guard let navigation = owner, navigation.isActive, !navigation.hasAnnouncedArrival else { return }
        // A fresh request (not a scheduled retry) supersedes any retry still waiting, and
        // starts its own count of no-fix retries.
        if !retrying {
            staleChainToken = UUID()
            noFixRetries = 0
        }
        let asOffRoute = offRoute ?? (reason == .offRoute)
        // One at a time. This one runs when the one in flight is done, with whatever the
        // trip's stops are by then.
        if isRunning {
            // Remembered with the trip that asked. A request left waiting by a trip that has
            // since been replaced must not reroute the trip that replaced it.
            if !isQueued || queuedTrip != navigation.tripGeneration {
                queuedReason = reason
                queuedOffRoute = asOffRoute
                queuedKeep = keepIfUnchanged
            } else {
                if reason == .stopAdded { queuedReason = .stopAdded }
                if asOffRoute { queuedOffRoute = true }
                queuedKeep = queuedKeep && keepIfUnchanged
            }
            isQueued = true
            queuedTrip = navigation.tripGeneration
            return
        }
        run(reason, offRoute: asOffRoute, keepIfUnchanged: keepIfUnchanged)
    }

    /// Stops that could not be added without a route ever being tried or finished: no trip
    /// under way, already arrived, or arrived while the route was still being worked out.
    func reportStopsNotAdded(_ count: Int) {
        let failure = Failure(reason: .stopAdded, stopsRemoved: count)
        for handler in failureHandlers.values { handler(failure) }
    }

    private func fail(_ reason: Reason, offRoute: Bool, taking stops: [NavigationViewModel.PendingStop], from navigation: NavigationViewModel) {
        // Only the stops this request carried: one added since has not been tried yet.
        navigation.rollBack(stops: stops)
        let failure = Failure(reason: reason, stopsRemoved: stops.count, wasOffRoute: offRoute)
        // Off the route with no new one: said here, through the trip's own voice, so the car
        // alone (phone screen never opened) says it too.
        if reason != .stopAdded || offRoute { navigation.sayRerouteFailed() }
        for handler in failureHandlers.values { handler(failure) }
    }

    private func run(_ reason: Reason, offRoute wasOffRoute: Bool? = nil, keepIfUnchanged: Bool = false) {
        guard let navigation = owner else { return }
        if staleChainTrip != navigation.tripGeneration { staleChain = 0; noFixRetries = 0; staleChainTrip = navigation.tripGeneration }
        let offRoute = wasOffRoute ?? (reason == .offRoute)
        // A stop to route through is never "unchanged".
        let mayKeep = keepIfUnchanged && reason == .offRoute && navigation.pendingStops.isEmpty
        guard let start = navigation.rerouteOrigin() else {
            // No fix yet to route from. Said, not swallowed: the stop comes off again.
            fail(reason, offRoute: offRoute, taking: navigation.pendingStops, from: navigation)
            return
        }
        isRunning = true
        let generation = navigation.tripGeneration
        let carried = navigation.pendingStops
        // The stops as they are now. If they have changed by the time the answer is in (one
        // passed, one added), the route is for a trip that no longer exists.
        let stopsAsked = navigation.itineraryRevision
        let defaults = UserDefaults.standard
        let request = Request(
            origin: start.coordinate, heading: start.heading, destination: navigation.destinationCoordinate, stops: navigation.remainingStops,
            mode: navigation.travelMode,
            avoidTolls: defaults.bool(forKey: Preferences.avoidTollsKey),
            avoidHighways: defaults.bool(forKey: Preferences.avoidHighwaysKey),
            avoidFerries: avoidsFerries(), blocked: blocked())
        runTask = Task { [weak self] in
            guard let self else { return }
            let started = self.owner?.clock() ?? Date()
            let route = await Self.withTimeout(Self.fetchTimeout, sleep: self.sleep) { await self.fetch(request) }
            guard !Task.isCancelled else { return }
            self.isRunning = false
            SpeedLimitService.diag("reroute answer \(reason) \(route == nil ? "none" : "route") in \(String(format: "%.1f", (self.owner?.clock() ?? Date()).timeIntervalSince(started)))s")
            guard let navigation = self.owner else { return }
            let live = navigation.isActive && !navigation.hasAnnouncedArrival
            // For the trip it was asked for, still under way. Anything else is dropped
            // without a word.
            if live, navigation.tripGeneration == generation, navigation.itineraryRevision != stopsAsked {
                // Not adopted and nothing settled: asked again for the stops as they are now.
                // Put in place, a route through a stop already passed counted the next stop
                // as done when the car reached the passed one's place on it.
                if !self.isQueued || self.queuedTrip != generation {
                    self.queuedReason = reason
                    self.queuedOffRoute = offRoute
                } else if offRoute {
                    self.queuedOffRoute = true
                }
                self.isQueued = true
                self.queuedTrip = generation
            } else if live, navigation.tripGeneration == generation {
                let verdict = route.map {
                    navigation.rerouteVerdict(for: $0, origin: request.origin, askedAt: started, allowSame: mayKeep,
                                              checkCourse: reason != .stopAdded, offRoute: offRoute)
                } ?? .adopt
                if route != nil, verdict == .noFix, reason == .stopAdded || !mayKeep {
                    // No good fix to judge the answer by: asked again in five seconds, not
                    // counted as stale, at most three times (each is a whole new route
                    // request); the stop is not dropped for a short canyon.
                    self.noFixRetries += 1
                    if self.noFixRetries > Self.maximumNoFixRetries {
                        self.noFixRetries = 0
                        self.fail(reason, offRoute: offRoute, taking: carried, from: navigation)
                    } else {
                        let token = UUID()
                        self.staleChainToken = token
                        let sleep = self.sleep
                        self.retryTask = Task { @MainActor [weak self] in
                            await sleep(5)
                            guard let self, self.staleChainToken == token, let navigation = self.owner,
                                  navigation.tripGeneration == generation else { return }
                            self.request(reason, keepIfUnchanged: keepIfUnchanged, retrying: true, offRoute: offRoute)
                        }
                    }
                } else if route != nil, verdict == .stale, reason == .stopAdded || !mayKeep {
                    // For a place the car has left: asked again from where it is now, with the
                    // same stops, on the same schedule as any stale answer (at once, then after
                    // five seconds); after the third, the stops come off and it is said.
                    SpeedLimitService.diag("reroute answer stale (\(reason)), asking again")
                    // Counted per chain of requests here (a trusted fix between answers must not
                    // reset it, or a stop behind the car loops for ever).
                    // A stale answer had a good fix to judge it by: the no-fix series is over.
                    self.noFixRetries = 0
                    self.staleChain += 1
                    let attempt = self.staleChain
                    if attempt >= 3 {
                        self.staleChain = 0
                        self.fail(reason, offRoute: offRoute, taking: carried, from: navigation)
                    } else {
                        let delay: TimeInterval = attempt == 1 ? 0 : 5
                        let token = UUID()
                        self.staleChainToken = token
                        let sleep = self.sleep
                        self.retryTask = Task { @MainActor [weak self] in
                            if delay > 0 { await sleep(delay) }
                            guard let self, self.staleChainToken == token, let navigation = self.owner,
                                  navigation.tripGeneration == generation else { return }
                            self.request(reason, keepIfUnchanged: keepIfUnchanged, retrying: true, offRoute: offRoute)
                        }
                    }
                } else if route != nil, verdict != .adopt {
                    self.staleChain = 0
                    self.noFixRetries = 0
                    self.staleChainToken = UUID()
                    // The car was never really off it (the same route), or the answer is for
                    // where it was (stale; asked again at once).
                    SpeedLimitService.diag("reroute kept current route: \(verdict)")
                    navigation.keptCurrentRoute(verdict)
                } else if let route {
                    self.noFixRetries = 0
                    self.staleChain = 0
                    self.staleChainToken = UUID()
                    navigation.rerouteAdopted()
                    navigation.confirm(stops: carried)
                    self.lastApplied = reason
                    if let adopt = self.adopt { adopt(route) } else { navigation.reroute(to: route) }
                } else {
                    self.staleChain = 0
                    self.noFixRetries = 0
                    self.staleChainToken = UUID()
                    self.fail(reason, offRoute: offRoute, taking: carried, from: navigation)
                }
            }
            // What was asked for while this ran, whichever trip asked: a request queued by
            // the trip that replaced this one used to be thrown away with the stale answer.
            if self.isQueued {
                self.isQueued = false
                let next = self.queuedReason
                let nextOffRoute = self.queuedOffRoute
                let nextKeep = self.queuedKeep
                self.queuedReason = .offRoute
                self.queuedOffRoute = false
                self.queuedKeep = false
                if live, navigation.tripGeneration == self.queuedTrip { self.run(next, offRoute: nextOffRoute, keepIfUnchanged: nextKeep) }
            }
        }
    }

    /// The fetch's answer, or nil once `seconds` pass without one. The fetch is cancelled then;
    /// a provider that ignores cancellation finishes in the background and is not waited for.
    /// `sleep` waits out the timeout; tests pass their own, so nothing waits in real time.
    static func withTimeout(_ seconds: TimeInterval,
                            sleep: @escaping @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
                            _ work: @escaping @MainActor () async -> RouteOption?) async -> RouteOption? {
        let gate = TimeoutGate()
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<TimeoutGate.Answer, Never>) in
                MainActor.assumeIsolated {
                    gate.continuation = continuation
                    gate.work = Task { @MainActor in
                        let route = await work()
                        gate.finish(TimeoutGate.Answer(route: route))
                    }
                    gate.timer = Task { @MainActor in
                        await sleep(seconds)
                        guard !Task.isCancelled else { return }
                        gate.work?.cancel()
                        gate.finish(TimeoutGate.Answer(route: nil))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                gate.work?.cancel()
                gate.finish(TimeoutGate.Answer(route: nil))
            }
        }
        return answer.route
    }

    @MainActor
    private final class TimeoutGate {
        struct Answer: @unchecked Sendable { let route: RouteOption? }
        var continuation: CheckedContinuation<Answer, Never>?
        var work: Task<Void, Never>?
        var timer: Task<Void, Never>?
        func finish(_ answer: Answer) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            continuation.resume(returning: answer)
        }
    }

    static let liveFetch: Fetch = { request in
        let destination = MKMapItem(placemark: MKPlacemark(coordinate: request.destination))
        let stops = request.stops.map { MKMapItem(placemark: MKPlacemark(coordinate: $0)) }
        let options: [RouteOption]?
        switch request.mode {
        case .cycling:
            options = try? await BicycleRoutesService().routes(from: request.origin, to: destination, stops: stops)
        case .transit:
            options = try? await GoogleTransitService().routes(from: request.origin, to: request.destination, departureDate: nil)
        case .automobile, .ride:
            // Through the same service a planned drive uses, so the route keeps its traffic
            // colours and the driver's settings.
            //
            // (`.ride` is here only so the switch stays exhaustive: a ride never navigates in
            // Kova Maps, the provider's driver does.)
            options = try? await DrivingRoutesService().routes(
                from: request.origin, to: destination, stops: stops,
                avoidTolls: request.avoidTolls, avoidHighways: request.avoidHighways, avoidFerries: request.avoidFerries,
                departureDate: nil, arrivalDate: nil, avoiding: request.blocked,
                // Only the route it takes, and quickly: the car is moving off the old one.
                matching: .firstOnly(budget: 2))
        case .walking:
            options = try? await AppleRoutesService().computeRoutes(from: request.origin, to: destination, stops: stops,
                                                                    transportType: .walking)
        }
        return options?.first
    }
}

#if DEBUG
extension TripRerouter {
    /// For tests only: until the request under way, any it queued and any retry it scheduled
    /// (and what those started in turn) have finished. With `sleep` replaced, a retry chain
    /// runs to its end at once.
    func finished() async {
        while true {
            let run = runTask, retry = retryTask
            if let run { await run.value }
            if let retry { await retry.value }
            if runTask == run, retryTask == retry { return }
        }
    }
}
#endif
