import CoreLocation
import MapKit
import Observation

@Observable
@MainActor
final class DirectionsViewModel {
    enum Mode: String, CaseIterable, Hashable {
        case automobile, walking, transit, cycling

        var symbolName: String {
            switch self {
            case .automobile: "car.fill"
            case .walking: "figure.walk"
            case .transit: "tram.fill"
            case .cycling: "bicycle"
            }
        }

        var label: String {
            switch self {
            case .automobile: "Drive"
            case .walking: "Walk"
            case .transit: "Transit"
            case .cycling: "Bike"
            }
        }

        var mkTransportType: MKDirectionsTransportType {
            switch self {
            case .automobile: return .automobile
            case .walking: return .walking
            case .transit: return .transit
            case .cycling: return .cycling
            }
        }

        /// Driving and cycling both travel roads at speed, so they get the tilted, speed-linked
        /// follow camera. Walking and transit get the flat overhead view instead.
        var usesRoadCamera: Bool { self == .automobile || self == .cycling }
    }

    var mode: Mode = Mode(rawValue: UserDefaults.standard.string(forKey: Preferences.preferredTravelModeKey) ?? "") ?? .automobile {
        didSet { scheduleCalculation() }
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
    private struct RouteCacheKey: Hashable {
        let mode: Mode
        let points: [Double]
        let flags: [Bool]
        let times: [Double]
    }
    private var routeCache: [RouteCacheKey: (storedAt: Date, options: [RouteOption], selected: RouteOption.ID?)] = [:]
    private let routeCacheLifetime: TimeInterval = 120

    private var routeCacheKey: RouteCacheKey? {
        guard let destination, let origin else { return nil }
        // Three decimals of origin (~100m): a few seconds of walking is still the same trip.
        func round(_ value: Double, _ places: Double) -> Double { (value * places).rounded() / places }
        let end = destination.placemark.coordinate
        var points = [round(origin.coordinate.latitude, 1e3), round(origin.coordinate.longitude, 1e3),
                      round(end.latitude, 1e5), round(end.longitude, 1e5)]
        for stop in stops { points += [round(stop.coordinate.latitude, 1e5), round(stop.coordinate.longitude, 1e5)] }
        return RouteCacheKey(
            mode: mode,
            points: points,
            flags: [avoidTolls, avoidHighways, avoidFerries],
            times: [departureDate.map { ($0.timeIntervalSince1970 / 60).rounded() } ?? -1,
                    arrivalDate.map { ($0.timeIntervalSince1970 / 60).rounded() } ?? -1]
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
        if let preferred = Mode(rawValue: UserDefaults.standard.string(forKey: Preferences.preferredTravelModeKey) ?? ""),
           preferred != mode, self.destination == nil {
            mode = preferred
        }
        self.destination = destination
        self.origin = origin
        // Directions asked for on the phone: the car screen previews the same trip.
        CarHandoff.shared.post(name: destination.name ?? "Destination", coordinate: destination.placemark.coordinate)
        scheduleCalculation()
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
        guard mode == .automobile, arrivalDate == nil,
              let route = routeOptions.first(where: { $0.id == routeID }),
              route.congestionSpans.isEmpty else { return }
        trafficTask?.cancel()
        let departure = departureDate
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
            applyOptions(options, emptyMessage: "No \(mode.label.lowercased()) route found.")
        } catch BicycleRoutingError.apiNotEnabled {
            guard !Task.isCancelled else { return }
            // Naming the actual cause beats a generic failure someone can't act on.
            errorMessage = "Bike routing isn't available right now."
        } catch BicycleRoutingError.tooManyStops(let max) {
            guard !Task.isCancelled else { return }
            errorMessage = "Bike routes can have up to \(max) stops. Remove a stop to get a route."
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
                ? "Bike routing isn't set up in this build."
                : "Couldn't calculate a \(mode.label.lowercased()) route."
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = "Couldn't calculate a \(mode.label.lowercased()) route."
        }

        if Task.isCancelled { return }
        isCalculating = false
    }

    private func applyOptions(_ options: [RouteOption], emptyMessage: String) {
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
