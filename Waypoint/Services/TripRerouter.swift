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
    @ObservationIgnored private weak var owner: NavigationViewModel?

    init(navigation: NavigationViewModel) { owner = navigation }

    func request(_ reason: Reason) {
        guard let navigation = owner, navigation.isActive, !navigation.hasAnnouncedArrival else { return }
        // One at a time. This one runs when the one in flight is done, with whatever the
        // trip's stops are by then.
        if isRunning {
            // Remembered with the trip that asked. A request left waiting by a trip that has
            // since been replaced must not reroute the trip that replaced it.
            if !isQueued || queuedTrip != navigation.tripGeneration {
                queuedReason = reason
                queuedOffRoute = reason == .offRoute
            } else {
                if reason == .stopAdded { queuedReason = .stopAdded }
                if reason == .offRoute { queuedOffRoute = true }
            }
            isQueued = true
            queuedTrip = navigation.tripGeneration
            return
        }
        run(reason)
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
        for handler in failureHandlers.values { handler(failure) }
    }

    private func run(_ reason: Reason, offRoute wasOffRoute: Bool? = nil) {
        guard let navigation = owner else { return }
        let offRoute = wasOffRoute ?? (reason == .offRoute)
        guard let origin = navigation.currentLocation?.coordinate else {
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
            origin: origin, destination: navigation.destinationCoordinate, stops: navigation.remainingStops,
            mode: navigation.travelMode,
            avoidTolls: defaults.bool(forKey: Preferences.avoidTollsKey),
            avoidHighways: defaults.bool(forKey: Preferences.avoidHighwaysKey),
            avoidFerries: avoidsFerries(), blocked: blocked())
        Task { [weak self] in
            guard let self else { return }
            let route = await self.fetch(request)
            self.isRunning = false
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
                if let route {
                    navigation.confirm(stops: carried)
                    self.lastApplied = reason
                    if let adopt = self.adopt { adopt(route) } else { navigation.reroute(to: route) }
                } else {
                    self.fail(reason, offRoute: offRoute, taking: carried, from: navigation)
                }
            }
            // What was asked for while this ran, whichever trip asked: a request queued by
            // the trip that replaced this one used to be thrown away with the stale answer.
            if self.isQueued {
                self.isQueued = false
                let next = self.queuedReason
                let nextOffRoute = self.queuedOffRoute
                self.queuedReason = .offRoute
                self.queuedOffRoute = false
                if live, navigation.tripGeneration == self.queuedTrip { self.run(next, offRoute: nextOffRoute) }
            }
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
        case .automobile:
            // Through the same service a planned drive uses, so the route keeps its traffic
            // colours and the driver's settings.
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
