import CoreLocation
import MapKit
import Observation

@Observable
@MainActor
final class DirectionsViewModel {
    enum Mode: String, CaseIterable, Hashable {
        /// `ride` is Apple Maps' Ride tab: the trip is driven by someone else, so the card lists
        /// Uber and Lyft instead of a Go button. It routes like a drive, for the line on the map
        /// and the trip's time and distance.
        case automobile, walking, transit, cycling, ride

        var symbolName: String {
            switch self {
            case .automobile: "car.fill"
            case .walking: "figure.walk"
            case .transit: "tram.fill"
            case .cycling: "bicycle"
            case .ride: "figure.wave"
            }
        }

        var label: String {
            switch self {
            case .automobile: "Drive"
            case .walking: "Walk"
            case .transit: "Transit"
            case .cycling: "Bike"
            case .ride: "Ride"
            }
        }

        var mkTransportType: MKDirectionsTransportType {
            switch self {
            case .automobile, .ride: return .automobile
            case .walking: return .walking
            case .transit: return .transit
            case .cycling: return .cycling
            }
        }

        /// The modes Settings offers as the card's opening tab. A ride is handed to another app,
        /// so it isn't a way to travel the card should open on, as in Apple Maps.
        static var preferable: [Mode] { allCases.filter { $0 != .ride } }

        /// The saved preference, or nil when it's missing or not one Settings offers.
        static func preferred(_ defaults: UserDefaults = .standard) -> Mode? {
            Mode(rawValue: defaults.string(forKey: Preferences.preferredTravelModeKey) ?? "")
                .flatMap { preferable.contains($0) ? $0 : nil }
        }

        /// Kova Maps navigates every mode but a ride, which the provider's driver navigates.
        var startsNavigation: Bool { self != .ride }

        /// The mode a saved trip resumes in. A trip is only ever saved once navigation starts, so
        /// a stored `ride` can only be corrupt and resumes as a drive; so do records older than
        /// the field, which were all drives.
        static func restoring(_ rawValue: String?) -> Mode {
            guard let mode = rawValue.flatMap(Mode.init(rawValue:)), mode.startsNavigation else { return .automobile }
            return mode
        }

        /// Driving and cycling both travel roads at speed, so they get the tilted, speed-linked
        /// follow camera. Walking and transit get the flat overhead view instead.
        var usesRoadCamera: Bool { self == .automobile || self == .cycling }
    }

    var mode: Mode {
        didSet {
            if mode == .ride { resolveRideCountryIfNeeded() }
            scheduleCalculation()
        }
    }

    /// Where the preferred travel mode is read from: the app's settings, or a test's own suite.
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = Mode.preferred(defaults) ?? .automobile
    }

    /// Start from the Profile sheet's choices and remember changes made on the route card, so
    /// someone who avoids tolls doesn't re-tick the box on every trip.
    var avoidTolls = UserDefaults.standard.bool(forKey: Preferences.avoidTollsKey) {
        didSet {
            UserDefaults.standard.set(avoidTolls, forKey: Preferences.avoidTollsKey)
            scheduleCalculation()
        }
    }
    var avoidHighways = UserDefaults.standard.bool(forKey: Preferences.avoidHighwaysKey) {
        didSet {
            UserDefaults.standard.set(avoidHighways, forKey: Preferences.avoidHighwaysKey)
            scheduleCalculation()
        }
    }
    var avoidFerries = false {
        didSet { scheduleCalculation() }
    }
    
    var departureDate: Date? {
        didSet { scheduleCalculation() }
    }
    
    var arrivalDate: Date? {
        didSet { scheduleCalculation() }
    }

    var avoidSummary: String {
        let active = [
            avoidTolls ? "Tolls" : nil,
            avoidHighways ? "Highways" : nil,
            avoidFerries ? "Ferries" : nil,
        ].compactMap { $0 }
        switch active.count {
        case 0: return "Avoid"
        case 1: return "Avoid \(active[0])"
        default: return "Avoid (\(active.count))"
        }
    }

    var hasAvoidPreferences: Bool {
        avoidTolls || avoidHighways || avoidFerries
    }

    private(set) var routeOptions: [RouteOption] = []
    private(set) var selectedRouteID: RouteOption.ID?
    private(set) var isCalculating = false
    private(set) var errorMessage: String?
    private(set) var stops: [RouteStop] = []
    /// True while the stop order is being worked out, so the button can spin rather than look dead
    /// — the matrix of pairwise ETAs behind it is a real round trip per pair.
    private(set) var isOptimizingStops = false
    /// Set when a reorder was asked for and the order already in the card was the best one, so the
    /// card can say so instead of appearing to have ignored the tap.
    private(set) var stopOrderNotice: String?

    var isActive: Bool { destination != nil }
    var destinationTitle: String { destination?.name ?? "Destination" }
    var originCoordinate: CLLocationCoordinate2D? { origin?.coordinate }

    /// The trip as Uber and Lyft are asked for it: from wherever the rider is now (the origin is
    /// always My Location) to the destination. Stops are left out, since a ride link carries a
    /// single drop-off.
    var rideRequest: RideRequest? {
        guard let destination else { return nil }
        let coordinate = destination.location.coordinate
        return RideRequest(
            pickup: .currentLocation,
            dropoff: RidePlace(coordinate: coordinate, name: destination.name, address: destination.address?.fullAddress,
                               countryCode: Self.countryCode(of: destination) ?? rideCountryCode)
        )
    }

    /// The destination's country, when its map item says. A dropped pin or a saved coordinate
    /// doesn't, and Ride works it out instead (`rideCountryCode`).
    private static func countryCode(of item: MKMapItem) -> String? {
        item.addressRepresentations?.region?.identifier
    }

    /// The country of a destination whose map item doesn't name one, looked up from its
    /// coordinate on entering Ride. Only decides which providers are offered (Lyft is US and
    /// Canada only, and stays hidden until this is known); never sent anywhere but Apple's
    /// geocoder, which already serves the app's searches.
    private(set) var rideCountryCode: String?
    private var rideCountryTask: Task<Void, Never>?
    /// Reverse-geocodes a coordinate to an ISO country code. Replaced in tests.
    var lookUpCountry: @MainActor (CLLocation) async -> String? = { location in
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        return try? await request.mapItems.first?.addressRepresentations?.region?.identifier
    }

    private func resolveRideCountryIfNeeded() {
        guard let destination, Self.countryCode(of: destination) == nil,
              rideCountryCode == nil, rideCountryTask == nil else { return }
        let location = destination.location
        rideCountryTask = Task { [weak self] in
            guard let self else { return }
            let code = await lookUpCountry(location)
            // A destination replaced or a card closed meanwhile cancelled this lookup.
            guard !Task.isCancelled else { return }
            rideCountryCode = code
            rideCountryTask = nil
        }
    }

    private func resetRideCountry() {
        rideCountryTask?.cancel()
        rideCountryTask = nil
        rideCountryCode = nil
    }

    /// Ride mode routes as a drive, but as one hailed now, straight to the destination, on the
    /// driver's choice of roads: none of the card's stops, times or avoidances reach the provider,
    /// so they don't shape the time and distance shown either.
    private var routesForRide: Bool { mode == .ride }
    /// The stops the drawn route goes through, and so the ones the map pins: none in Ride.
    /// `stops` itself is kept, so switching back to Drive brings them straight back.
    var routedStops: [RouteStop] { routesForRide ? [] : stops }
    private var routedDeparture: Date? { routesForRide ? nil : departureDate }
    private var routedArrival: Date? { routesForRide ? nil : arrivalDate }

    var selectedRoute: RouteOption? {
        routeOptions.first { $0.id == selectedRouteID } ?? routeOptions.first
    }

    var onRoutesChanged: (([RouteOption], RouteOption?) -> Void)?
    /// Where the routing gets the list of spots to steer around. Supplied by the screen that owns
    /// the incident layer rather than held here, so this view model doesn't have to know reports
    /// exist to calculate a route.
    var reportedIncidentCoordinates: (() -> [CLLocationCoordinate2D])?

    private var destination: MKMapItem?
    private var origin: CLLocation?
    private var calcTask: Task<Void, Never>?
    private var trafficTask: Task<Void, Never>?

    /// Routes recently shown, so flipping Drive → Walk → Drive (or toggling an avoid option back)
    /// puts the line straight back up — traffic colours included — instead of blanking the map
    /// and asking MapKit again. Two minutes, because traffic moves on.
    struct RouteCacheKey: Hashable {
        let mode: Mode
        let points: [Double]
        let flags: [Bool]
        let times: [Double]
    }
    private var routeCache: [RouteCacheKey: (storedAt: Date, options: [RouteOption], selected: RouteOption.ID?)] = [:]
    private let routeCacheLifetime: TimeInterval = 120

    /// Internal for tests: a ride's key must not change with stops, times or avoidances.
    var routeCacheKey: RouteCacheKey? {
        guard let destination, let origin else { return nil }
        // Three decimals of origin (~100m): a few seconds of walking is still the same trip.
        func round(_ value: Double, _ places: Double) -> Double { (value * places).rounded() / places }
        let end = destination.placemark.coordinate
        var points = [round(origin.coordinate.latitude, 1e3), round(origin.coordinate.longitude, 1e3),
                      round(end.latitude, 1e5), round(end.longitude, 1e5)]
        for stop in routedStops { points += [round(stop.coordinate.latitude, 1e5), round(stop.coordinate.longitude, 1e5)] }
        return RouteCacheKey(
            mode: mode,
            points: points,
            flags: routesForRide ? [] : [avoidTolls, avoidHighways, avoidFerries],
            times: [routedDeparture.map { ($0.timeIntervalSince1970 / 60).rounded() } ?? -1,
                    routedArrival.map { ($0.timeIntervalSince1970 / 60).rounded() } ?? -1]
        )
    }

    private func rememberRoutes() {
        guard let key = routeCacheKey, !routeOptions.isEmpty else { return }
        if routeCache.count >= 12 { routeCache.removeAll() }
        routeCache[key] = (Date(), routeOptions, selectedRouteID)
    }
    private let routesService = AppleRoutesService()
    private let drivingService = DrivingRoutesService()
    private let transitService = GoogleTransitService()
    private let bicycleService = BicycleRoutesService()

    func start(destination: MKMapItem, from origin: CLLocation?) {
        // Every new trip opens in the preferred mode; switching modes on one trip doesn't
        // change the preference, the way Apple Maps keeps the two apart.
        let isNewTrip = self.destination == nil
        resetRideCountry()
        // The destination goes in before any mode change, so the change never schedules a
        // route to the old one.
        self.destination = destination
        self.origin = origin
        if isNewTrip, let preferred = Mode.preferred(defaults) {
            if preferred != mode { mode = preferred }
        } else if mode == .ride {
            // Ride is a hand-off to another app, not a way a trip opens: not a new one, and not
            // one that replaces the destination mid-preview (from Siri, a widget or a search).
            mode = Mode.preferred(defaults) ?? .automobile
        }
        // Directions asked for on the phone: the car screen previews the same trip.
        CarHandoff.shared.post(name: destination.name ?? "Destination", coordinate: destination.placemark.coordinate)
        scheduleCalculation()
    }

    /// A drive started on the car screen while the phone previewed a ride. The preview is for a
    /// trip that isn't happening, and leaving Ride selected would have the phone treat the drive
    /// as something other than a drive, so it goes, and the next trip opens normally.
    func endRidePreviewForCarTrip() {
        guard mode == .ride else { return }
        stop()
    }

    func updateOrigin(_ location: CLLocation) {
        guard destination != nil, origin == nil else { return }
        origin = location
        scheduleCalculation()
    }

    func stop() {
        calcTask?.cancel()
        trafficTask?.cancel()
        isCalculating = false
        destination = nil
        origin = nil
        stops = []
        stopOrderNotice = nil
        routeOptions = []
        selectedRouteID = nil
        errorMessage = nil
        onRoutesChanged?([], nil)
        // A closed card doesn't stay on Ride: whatever opens next (a trip on the car screen, a
        // Siri request, a resumed drive) must not be read as a ride.
        if mode == .ride { mode = Mode.preferred(defaults) ?? .automobile }
        resetRideCountry()
    }

    func addStop(_ item: MKMapItem) {
        stops.append(RouteStop(mapItem: item))
        stopOrderNotice = nil
        scheduleCalculation()
    }

    func removeStop(_ stop: RouteStop) {
        stops.removeAll { $0.id == stop.id }
        stopOrderNotice = nil
        scheduleCalculation()
    }

    func moveStops(fromOffsets: IndexSet, toOffset: Int) {
        stops.move(fromOffsets: fromOffsets, toOffset: toOffset)
        scheduleCalculation()
    }

    /// Reorders the stops into the quickest way round them all, keeping the origin where you are
    /// and the destination last.
    ///
    /// Explicitly asked for rather than applied automatically: the order someone typed often
    /// carries a reason the map can't see (the pharmacy shuts first), and Apple doesn't reshuffle
    /// a trip on its own either.
    func optimizeStopOrder() async {
        guard let destination, let origin, stops.count > 1, !isOptimizingStops else { return }
        isOptimizingStops = true
        stopOrderNotice = nil
        defer { isOptimizingStops = false }

        let order = try? await routesService.optimizedStopOrder(
            from: origin.coordinate,
            through: stops.map(\.mapItem),
            to: destination,
            transportType: mode.mkTransportType,
            avoidTolls: avoidTolls,
            avoidHighways: avoidHighways
        )

        guard let order, order.count == stops.count else {
            stopOrderNotice = "This is already the quickest order."
            return
        }
        stops = order.map { stops[$0] }
        Haptics.success()
        scheduleCalculation()
    }

    private func scheduleCalculation() {
        calcTask?.cancel()
        trafficTask?.cancel()
        // Invalidate immediately: during the debounce an old drive must not remain
        // selectable after the rider has switched to walking, transit, or cycling.
        routeOptions = []
        selectedRouteID = nil
        errorMessage = nil
        isCalculating = destination != nil && origin != nil
        if let key = routeCacheKey, let hit = routeCache[key],
           Date().timeIntervalSince(hit.storedAt) < routeCacheLifetime {
            routeOptions = hit.options
            selectedRouteID = hit.selected ?? hit.options.first?.id
            isCalculating = false
            onRoutesChanged?(routeOptions, selectedRoute)
            if let selectedRouteID { colorTraffic(on: selectedRouteID) }
            return
        }
        onRoutesChanged?([], nil)
        calcTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await calculateRoutes()
        }
    }

    func select(_ option: RouteOption) {
        selectedRouteID = option.id
        onRoutesChanged?(routeOptions, selectedRoute)
        rememberRoutes()
        colorTraffic(on: option.id)
    }

    /// Paints amber and red onto a driving route after it's already on screen — the estimate
    /// takes a second or two of MapKit requests, and the route shouldn't wait for it. Only the
    /// selected route is coloured, which is also all Apple colours.
    ///
    /// Updating `routeOptions` redraws the line without going through `onRoutesChanged`, which
    /// would refit the camera under someone who may already be panning the map.
    private func colorTraffic(on routeID: RouteOption.ID) {
        // Arrive-by has no single departure to measure traffic at.
        guard mode == .automobile || mode == .ride, routedArrival == nil,
              let route = routeOptions.first(where: { $0.id == routeID }),
              route.congestionSpans.isEmpty else { return }
        trafficTask?.cancel()
        let departure = routedDeparture
        trafficTask = Task { [weak self] in
            let spans = await AppleTrafficEstimator.shared.spans(along: route.coordinates, departureDate: departure)
            guard let self, !Task.isCancelled, let spans, !spans.isEmpty,
                  let index = self.routeOptions.firstIndex(where: { $0.id == routeID }) else { return }
            self.routeOptions[index].congestionSpans = spans
            if spans.contains(where: { $0.level == .jam }) { self.routeOptions[index].hasTraffic = true }
            self.rememberRoutes()
        }
    }

    private func calculateRoutes() async {
        guard let destination else { return }
        guard let origin else {
            errorMessage = "Finding your location…"
            return
        }
        isCalculating = true
        errorMessage = nil

        do {
            let options: [RouteOption]
            if mode == .cycling {
                options = try await bicycleService.routes(
                    from: origin.coordinate,
                    to: destination,
                    stops: stops.map(\.mapItem)
                )
            } else if mode == .transit {
                // MapKit can't do this at all — `MKDirections.calculate()` never returns transit
                // routes, so this mode always failed until it was moved to Google.
                options = try await transitService.routes(
                    from: origin.coordinate,
                    to: destination.placemark.coordinate,
                    departureDate: departureDate,
                    arrivalDate: arrivalDate
                )
            } else if mode == .ride {
                options = try await drivingService.routes(
                    from: origin.coordinate,
                    to: destination,
                    stops: [],
                    avoidTolls: false,
                    avoidHighways: false,
                    avoidFerries: false,
                    departureDate: nil,
                    arrivalDate: nil,
                    avoiding: []
                )
            } else if mode == .automobile {
                options = try await drivingService.routes(
                    from: origin.coordinate,
                    to: destination,
                    stops: stops.map(\.mapItem),
                    avoidTolls: avoidTolls,
                    avoidHighways: avoidHighways,
                    avoidFerries: avoidFerries,
                    departureDate: departureDate,
                    arrivalDate: arrivalDate,
                    avoiding: reportedIncidentCoordinates?() ?? []
                )
            } else {
                options = try await routesService.computeRoutes(
                    from: origin.coordinate,
                    to: destination,
                    stops: stops.map(\.mapItem),
                    transportType: mode.mkTransportType,
                    avoidTolls: avoidTolls,
                    avoidHighways: avoidHighways,
                    departureDate: departureDate,
                    arrivalDate: arrivalDate,
                    avoiding: reportedIncidentCoordinates?() ?? []
                )
            }
            guard !Task.isCancelled else { return }
            // In Ride the route only times the trip; the ride rows stay offered without it.
            applyOptions(options, emptyMessage: mode == .ride
                ? "Drive time unavailable"
                : "No \(mode.label.lowercased()) route found.")
        } catch BicycleRoutingError.apiNotEnabled {
            guard !Task.isCancelled else { return }
            // Naming the actual cause beats a generic failure someone can't act on.
            errorMessage = "Bike routing needs the Routes API enabled for this app's Google key."
        } catch GooglePlacesError.disabled {
            guard !Task.isCancelled else { return }
            // Google is paused by the spend gate: transit has no free planner, and bike only
            // gets here when Apple had no route either.
            errorMessage = mode == .transit
                ? "Transit directions are paused right now. Try again later."
                : "Couldn't calculate a \(mode.label.lowercased()) route."
        } catch GooglePlacesError.missingAPIKey {
            guard !Task.isCancelled else { return }
            errorMessage = mode == .cycling
                ? "Bike routing needs a Google API key."
                : "Couldn't calculate a \(mode.label.lowercased()) route."
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = mode == .ride
                ? "Drive time unavailable"
                : "Couldn't calculate a \(mode.label.lowercased()) route."
        }

        if Task.isCancelled { return }
        isCalculating = false
    }

    private func applyOptions(_ options: [RouteOption], emptyMessage: String) {
        // A ride takes the driver's way; only the quickest drive is drawn and timed, as in
        // Apple Maps' Ride tab, rather than alternates nobody will be choosing between.
        let options = mode == .ride ? Array(options.prefix(1)) : options
        guard !options.isEmpty else {
            errorMessage = emptyMessage
            return
        }
        routeOptions = options.map { option in
            guard !option.transitSteps.isEmpty else { return option }
            var beaded = option
            beaded.transitStationDots = TransitStationDotBuilder.dots(
                steps: option.transitSteps,
                segments: option.transitSegments,
                fallbackStops: option.transitStops
            )
            // Once, here — not in the map's content closure, which re-runs on every location fix.
            for index in beaded.transitSegments.indices {
                beaded.transitSegments[index].snapToTrackAlignment()
            }
            return beaded
        }
        selectedRouteID = routeOptions.first?.id
        onRoutesChanged?(routeOptions, routeOptions.first)
        rememberRoutes()
        if let first = routeOptions.first { colorTraffic(on: first.id) }
    }
}
