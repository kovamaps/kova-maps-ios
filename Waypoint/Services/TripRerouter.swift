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
    /// Told when no route was found, by whoever is showing the trip.
    @ObservationIgnored var failureHandlers: [UUID: () -> Void] = [:]

    private(set) var isRunning = false
    @ObservationIgnored private var isQueued = false
    @ObservationIgnored private unowned let navigation: NavigationViewModel

    init(navigation: NavigationViewModel) { self.navigation = navigation }

    func request(_ reason: Reason) {
        guard navigation.isActive, !navigation.hasAnnouncedArrival else { return }
        // One at a time. This one runs when the one in flight is done, with whatever the
        // trip's stops are by then.
        if isRunning { isQueued = true; return }
        run()
    }

    private func run() {
        guard let origin = navigation.currentLocation?.coordinate else {
            navigation.rollBack(stops: navigation.pendingStops)
            return
        }
        isRunning = true
        let generation = navigation.tripGeneration
        let carried = navigation.pendingStops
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
            // For another trip, or one that has ended or arrived: dropped without a word.
            guard self.navigation.isActive, self.navigation.tripGeneration == generation,
                  !self.navigation.hasAnnouncedArrival else {
                self.isQueued = false
                return
            }
            if let route {
                self.navigation.confirm(stops: carried)
                if let adopt = self.adopt { adopt(route) } else { self.navigation.reroute(to: route) }
            } else {
                // Only the stops this request carried: one added since has not been tried yet.
                self.navigation.rollBack(stops: carried)
                for handler in self.failureHandlers.values { handler() }
            }
            if self.isQueued {
                self.isQueued = false
                self.run()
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
                departureDate: nil, arrivalDate: nil, avoiding: request.blocked)
        case .walking:
            options = try? await AppleRoutesService().computeRoutes(from: request.origin, to: destination, stops: stops,
                                                                    transportType: .walking)
        }
        return options?.first
    }
}
