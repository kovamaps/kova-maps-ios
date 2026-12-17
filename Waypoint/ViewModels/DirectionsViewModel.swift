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
            if mode != oldValue { ridePreviewID &+= 1 }
            // Off Ride, nothing needs a country: what's queued or waiting to retry goes (answers
            // so far are kept for coming back).
            if oldValue == .ride, mode != .ride { cancelRideCountryLookups() }
            if mode == .ride { resolveRideCountryIfNeeded() }
            scheduleCalculation()
        }
    }

    /// Which Ride preview the card is showing. Bumped by every new or replaced destination, by
    /// closing the card and by changing mode, and never by the drop-off's country arriving. A
    /// ride row captures it when drawn, and an attempt (and its Try Again) opens nothing once it
    /// has moved on, even if the same trip comes back later: comparing trips alone let an old
    /// attempt become current again after A, B, A.
    private(set) var ridePreviewID = 0

    /// Where the preferred travel mode and the toll and highway choices are read from (and those
    /// two saved to): the app's settings, or a test's own suite.
    private let defaults: UserDefaults

    private let carHandoff: CarHandoff
    private var returningToParkedCar = false

    init(defaults: UserDefaults = .standard, carHandoff: CarHandoff = .shared) {
        self.carHandoff = carHandoff
        self.defaults = defaults
        mode = Mode.preferred(defaults) ?? .automobile
        avoidTolls = defaults.bool(forKey: Preferences.avoidTollsKey)
        avoidHighways = defaults.bool(forKey: Preferences.avoidHighwaysKey)
    }

    /// Start from the Profile sheet's choices and remember changes made on the route card, so
    /// someone who avoids tolls doesn't re-tick the box on every trip.
    var avoidTolls = false {
        didSet {
            defaults.set(avoidTolls, forKey: Preferences.avoidTollsKey)
            scheduleCalculation()
        }
    }
    var avoidHighways = false {
        didSet {
            defaults.set(avoidHighways, forKey: Preferences.avoidHighwaysKey)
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
    /// Whether the card's stops editor is open. Kept here rather than in the card: Add Stop swaps
    /// the card for its picker and back (and a fold or layout change rebuilds it), and a rebuilt
    /// card must find the editor as it was left. Adding a stop opens it, so the new stop shows.
    var showsStopEditor = false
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
        guard FeatureFlags.rideHailing, let destination else { return nil }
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
    /// coordinate on entering Ride. Only decides which providers are offered (Lyft, limited to
    /// the US, Canada and Puerto Rico, stays hidden until this is known; see
    /// `RideProvider.serves`); never sent anywhere but Apple's geocoder, which already
    /// serves the app's searches.
    private(set) var rideCountryCode: String?
    var lookupTimeout: Duration = .seconds(8)
    private var rideCountryTask: Task<Void, Never>?
    /// The next delayed retry of a failed lookup; they back off and go on while Ride is showing
    /// (see `rideCountryRetryDelay` and `rideCountryDelayedRetries`).
    private var rideCountryRetryTask: Task<Void, Never>?
    /// A country lookup is in flight. Read by tests, which wait on it rather than guessing.
    var isLookingUpRideCountry: Bool { rideCountryTask != nil }
    /// Set once the geocoder has answered for this destination, a definite "no country"
    /// (a pin in the sea) included, so it isn't asked again on every route and every return to
    /// the app. Cleared with a new destination. Only a failed lookup (offline) leaves it unset.
    private var rideCountryAnswered = false
    /// Asked for a lookup while one was out; a failure then retries at once.
    private var rideCountryRetryAfterFailure = false
    /// Delayed retries so far for this trip; each waits twice as long, up to 6x the first.
    private var rideCountryDelayedRetries = 0
    /// The first delayed retry after a failed lookup (later ones wait 2x, 4x, then 6x this),
    /// for a phone that comes back online without a route arriving or the app being reopened.
    /// Shortened in tests.
    var rideCountryRetryDelay: Duration = .seconds(20)
    /// Reverse-geocodes a coordinate to an ISO country code: nil when there is definitely none
    /// there, a thrown error when the lookup failed and should be retried. Replaced in tests.
    var lookUpCountry: @MainActor (CLLocation) async throws -> String? = { location in
        // An invalid coordinate can't become valid by asking again.
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        let items: [MKMapItem]
        do {
            // Cancelling the task cancels Apple's request too (a timeout, the card closing),
            // so no request is left running behind a new one.
            nonisolated(unsafe) let pending = request
            items = try await withTaskCancellationHandler {
                try await pending.mapItems
            } onCancel: {
                pending.cancel()
            }
        } catch let error as MKError where error.code == .placemarkNotFound {
            return nil  // Nowhere (out at sea): a definite answer.
        }
        // An answer with no country in it isn't "nowhere"; it's retried like a failure.
        guard let code = items.first?.addressRepresentations?.region?.identifier else {
            throw MKError(.serverFailure)
        }
        return code
    }

    func resolveRideCountryIfNeeded(networkIsBack: Bool = false) {
        guard FeatureFlags.rideHailing, mode == .ride, let destination else { return }
        guard Self.countryCode(of: destination) == nil, !rideCountryAnswered else { return }
        let dropoff = destination.location
        guard rideCountryTask == nil else {
            // A route arrived (or the app came back) while a lookup was still out: if that one
            // fails, try again straight away rather than waiting for the next such moment.
            if networkIsBack { rideCountryRetryAfterFailure = true }
            return
        }
        rideCountryRetryAfterFailure = false
        rideCountryRetryTask?.cancel()
        rideCountryRetryTask = nil
        // Cancellation is the only thing stopping a lookup for an old destination from writing
        // its country onto a new one: the task doesn't check which destination it was for. It
        // relies on every change of destination (`start`, `stop`) going through
        // `resetRideCountry()`, which cancels it. A new way to set `destination` must too.
        // The view model is held weakly, and only between awaits.
        rideCountryTask = Task { [weak self, lookUp = lookUpCountry, timeout = lookupTimeout] in
            // Closed, replaced or off Ride before this even ran: ask nothing.
            guard !Task.isCancelled else { return }
            do {
                let code = try await Self.withTimeout(timeout) { try await lookUp(dropoff) }
                guard !Task.isCancelled else { return }
                self?.rideCountryAnswered = true
                self?.rideCountryCode = code
                self?.rideCountryTask = nil
            } catch {
                guard !Task.isCancelled else { return }
                self?.retryRideCountryLookup()
            }
        }
    }

    private func retryRideCountryLookup() {
        rideCountryTask = nil
        if rideCountryRetryAfterFailure {
            resolveRideCountryIfNeeded()
        } else {
            let delay = rideCountryRetryDelay * min(1 << min(rideCountryDelayedRetries, 3), 6)
            rideCountryDelayedRetries += 1
            rideCountryRetryTask = Task { [weak self, delay] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.rideCountryRetryTask = nil
                self?.resolveRideCountryIfNeeded()
            }
        }
    }

    /// Set while `start()` or `stop()` changes several things at once, so the mode change among
    /// them doesn't schedule a calculation of its own (and send the map an extra, empty
    /// `onRoutesChanged`): `start()` schedules once at the end, `stop()` not at all.
    @ObservationIgnored private var suppressesCalculation = false
    #if DEBUG
    /// Off in tests (and the Ride UI tests' fixed destination) that exercise the card without
    /// wanting a real routing request: the card then shows no route, as if none was found.
    var calculatesRoutes = true
    /// Tests: stands in for the travel-time matrix behind `optimizeStopOrder()`, so a test can
    /// change the stops while the order is worked out.
    @ObservationIgnored var debugStopOrder: (@MainActor ([RouteStop]) async -> [Int]?)?
    #else
    private let calculatesRoutes = true
    #endif

    /// Runs `operation`, throwing `URLError(.timedOut)` if it takes longer than `limit`. Not a
    /// task group, which would wait for an operation that ignores cancellation: whichever of the
    /// operation and the timer finishes first resumes the caller and cancels the other, and
    /// cancelling the caller (the card closing, a new trip) cancels both and returns at once.
    static func withTimeout<T: Sendable>(_ limit: Duration,
                                         _ operation: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
        let race = TimeoutRace<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                let work = Task { @MainActor in
                    do { race.finish(.success(try await operation())) } catch { race.finish(.failure(error)) }
                }
                let timer = Task {
                    try? await Task.sleep(for: limit)
                    guard !Task.isCancelled else { return }
                    race.finish(.failure(URLError(.timedOut)))
                }
                race.start(continuation, work: work, timer: timer)
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    /// Stops what's queued or waiting to retry, keeping what has been answered.
    private func cancelRideCountryLookups() {
        rideCountryTask?.cancel()
        rideCountryTask = nil
        rideCountryRetryTask?.cancel()
        rideCountryRetryTask = nil
        rideCountryRetryAfterFailure = false
    }

    private func resetRideCountry() {
        cancelRideCountryLookups()
        rideCountryCode = nil
        rideCountryAnswered = false
        rideCountryDelayedRetries = 0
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
        cacheKey(mode: mode, stops: routedStops,
                 flags: routesForRide ? [] : [avoidTolls, avoidHighways, avoidFerries],
                 departure: routedDeparture, arrival: routedArrival)
    }

    /// The key a plain drive to the destination is cached under: now, no stops, no avoidances.
    /// That is exactly the request Ride makes, so Ride reuses such a drive rather than paying
    /// for the same route twice. Internal for tests.
    var plainDriveCacheKey: RouteCacheKey? {
        cacheKey(mode: .automobile, stops: [], flags: [false, false, false], departure: nil, arrival: nil)
    }

    private func cacheKey(mode: Mode, stops: [RouteStop], flags: [Bool], departure: Date?, arrival: Date?) -> RouteCacheKey? {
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
            flags: flags,
            times: [departure.map { ($0.timeIntervalSince1970 / 60).rounded() } ?? -1,
                    arrival.map { ($0.timeIntervalSince1970 / 60).rounded() } ?? -1]
        )
    }

    /// Fresh routes for the trip as it stands, if any were cached: its own, or in Ride the
    /// quickest of a plain drive's (the only one Ride shows).
    private var cachedRoutes: (options: [RouteOption], selected: RouteOption.ID?)? {
        func fresh(_ key: RouteCacheKey?) -> (storedAt: Date, options: [RouteOption], selected: RouteOption.ID?)? {
            guard let key, let hit = routeCache[key], Date().timeIntervalSince(hit.storedAt) < routeCacheLifetime else { return nil }
            return hit
        }
        if let hit = fresh(routeCacheKey) { return (hit.options, hit.selected) }
        if routesForRide, let drive = fresh(plainDriveCacheKey), let quickest = Self.rideRoute(from: drive.options) {
            return ([quickest], quickest.id)
        }
        return nil
    }

    /// The one drive Ride times: the quickest, whatever incident reports say (the provider's
    /// driver picks the roads, not Kova Maps). The same choice whether the routes are fresh or a
    /// plain drive's from the cache, whose order a reported incident may have changed.
    static func rideRoute(from options: [RouteOption]) -> RouteOption? {
        guard var quickest = options.min(by: { $0.travelTime < $1.travelTime }) else { return nil }
        // As a fresh Ride request (made without reports) has it. Nothing in Ride shows the flag:
        // its panel has no route tags, only the time and distance.
        quickest.passesReportedIncident = false
        return quickest
    }

    private func rememberRoutes() {
        guard let key = routeCacheKey, !routeOptions.isEmpty else { return }
        if routeCache.count >= 12 { routeCache.removeAll() }
        routeCache[key] = (Date(), routeOptions, selectedRouteID)
    }
    // Only the synchronous setup in start reads this. Keep ordinary starts (including
    // handoffs) independent of the last trip and of the user's preferred mode.
    @ObservationIgnored private var repeatingTrip: RecentTrip?

    func repeatTrip(_ trip: RecentTrip, from location: CLLocation?) {
        guard trip.valid else { return }
        repeatingTrip = trip
        defer { repeatingTrip = nil }
        let origin = location.flatMap {
            $0.horizontalAccuracy >= 0 && CLLocationCoordinate2DIsValid($0.coordinate) ? $0 : nil
        }
        start(destination: trip.destination.item(named: trip.name), from: origin)
    }

    private let routesService = AppleRoutesService()
    private let drivingService = DrivingRoutesService()
    private let transitService = GoogleTransitService()
    private let bicycleService = BicycleRoutesService()

    func start(destination result: SearchResult, from origin: CLLocation?) {
        start(destination: result.mapItem, from: origin, returningToCar: result.isParkedCar)
    }

    func start(destination: MKMapItem, from origin: CLLocation?, returningToCar: Bool = false) {
        ridePreviewID &+= 1
        // Every new trip opens in the preferred mode; switching modes on one trip doesn't
        // change the preference, the way Apple Maps keeps the two apart.
        let isNewTrip = self.destination == nil
        // Until the one calculation at the end (see `suppressesCalculation`).
        suppressesCalculation = true
        // A card reopened before the map saw it close: the car-trip close never happened.
        endedForCarTrip = false
        resetRideCountry()
        // The destination goes in before any mode change, so the change never schedules a
        // route to the old one.
        self.destination = destination
        self.origin = origin
        if let trip = repeatingTrip, let savedMode = trip.mode {
            // Leaving now. The route cache stays: its key holds the origin, stops, mode and
            // times, so it can only answer for this same trip, and then only for two minutes.
            departureDate = nil
            arrivalDate = nil
            mode = savedMode
            // History keeps no stop names; numbered, so the card and the map tell them apart.
            stops = trip.stops.enumerated().map { index, stop in
                RouteStop(mapItem: stop.item(named: String(localized: "Stop \(index + 1)")))
            }
        } else if isNewTrip, let preferred = Mode.preferred(defaults) {
            if preferred != mode { mode = preferred }
        } else if mode == .ride || returningToParkedCar {
            // Ride is a hand-off to another app, not a way a trip opens: not a new one, and not
            // one that replaces the destination mid-preview (from Siri, a widget or a search).
            mode = Mode.preferred(defaults) ?? .automobile
        }
        // The return walk stays on the phone and never changes the preferred travel mode.
        returningToParkedCar = returningToCar
        if returningToCar {
            mode = .walking
        } else {
            carHandoff.post(name: destination.name ?? "Destination", coordinate: destination.placemark.coordinate)
        }
        suppressesCalculation = false
        scheduleCalculation()
    }

    /// A drive started on the car screen while the phone previewed a ride. The preview is for a
    /// trip that isn't happening, and leaving Ride selected would have the phone treat the drive
    /// as something other than a drive, so it goes, and the next trip opens normally.
    func endRidePreviewForCarTrip() {
        guard mode == .ride, isActive else { return }
        stop()
        endedForCarTrip = true
    }

    /// Set only by `endRidePreviewForCarTrip()`, and read once by the map as the card closes:
    /// that close is the one where the car trip's follow camera is being set up and the map must
    /// not be flattened. Every other close (a phone Go included) flattens as usual.
    @ObservationIgnored private var endedForCarTrip = false

    #if DEBUG
    /// UI tests (`-WaypointDebugRideDestination`): the destination country is known up
    /// front, so Ride never asks the geocoder, and no route is asked for either.
    func debugSetRideCountry(_ code: String) {
        resetRideCountry()
        calculatesRoutes = false
        // `start()` already scheduled one; it goes too.
        calcTask?.cancel()
        isCalculating = false
        rideCountryCode = code
        rideCountryAnswered = true
    }
    #endif

    /// Whether the card just closed for a car-screen trip; clears the flag.
    func consumeEndedForCarTrip() -> Bool {
        defer { endedForCarTrip = false }
        return endedForCarTrip
    }

    func updateOrigin(_ location: CLLocation) {
        guard destination != nil, origin == nil else { return }
        origin = location
        scheduleCalculation()
    }

    func stop() {
        ridePreviewID &+= 1
        // Everything below is torn down here, once (see `suppressesCalculation`).
        suppressesCalculation = true
        defer { suppressesCalculation = false }
        calcTask?.cancel()
        trafficTask?.cancel()
        isCalculating = false
        destination = nil
        origin = nil
        stops = []
        showsStopEditor = false
        stopOrderNotice = nil
        routeOptions = []
        selectedRouteID = nil
        errorMessage = nil
        onRoutesChanged?([], nil)
        // A closed card doesn't stay on Ride: whatever opens next (a trip on the car screen, a
        // Siri request, a resumed drive) must not be read as a ride.
        // The countries go first, so nothing the mode change does can start a lookup for the
        // trip being closed (it couldn't anyway: `destination` is already nil).
        resetRideCountry()
        if mode == .ride || returningToParkedCar { mode = Mode.preferred(defaults) ?? .automobile }
        returningToParkedCar = false
    }

    func addStop(_ item: MKMapItem) {
        stops.append(RouteStop(mapItem: item))
        showsStopEditor = true
        stopOrderNotice = nil
        scheduleCalculation()
    }

    func removeStop(_ stop: RouteStop) {
        stops.removeAll { $0.id == stop.id }
        stopOrderNotice = nil
        scheduleCalculation()
    }

    /// Ignores offsets outside the stops (they'd trap in `Array.move`) and a move that leaves the
    /// order as it was, which would otherwise throw away the routes for a recalculation.
    func moveStops(fromOffsets: IndexSet, toOffset: Int) {
        guard let lowest = fromOffsets.first, let highest = fromOffsets.last,
              lowest >= 0, highest < stops.count, (0...stops.count).contains(toOffset) else { return }
        let before = stops.map(\.id)
        stops.move(fromOffsets: fromOffsets, toOffset: toOffset)
        guard stops.map(\.id) != before else { return }
        stopOrderNotice = nil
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

        let asked = stops
        let order: [Int]?
        #if DEBUG
        if let debugStopOrder {
            order = await debugStopOrder(asked)
        } else {
            order = try? await routesService.optimizedStopOrder(
                from: origin.coordinate, through: asked.map(\.mapItem), to: destination,
                transportType: mode.mkTransportType, avoidTolls: avoidTolls, avoidHighways: avoidHighways)
        }
        #else
        order = try? await routesService.optimizedStopOrder(
            from: origin.coordinate, through: asked.map(\.mapItem), to: destination,
            transportType: mode.mkTransportType, avoidTolls: avoidTolls, avoidHighways: avoidHighways)
        #endif

        // The order is for the stops as they were asked about. One moved, added or removed
        // meanwhile (or the trip closed or changed) and it no longer fits: applied anyway it
        // scrambled the new list, or indexed past its end. The rider's newer change wins.
        guard stops.map(\.id) == asked.map(\.id), self.destination === destination else { return }
        guard let order, order.count == asked.count, Set(order) == Set(asked.indices) else {
            stopOrderNotice = "This is already the quickest order."
            return
        }
        stops = order.map { asked[$0] }
        Haptics.success()
        scheduleCalculation()
    }

    private func scheduleCalculation() {
        guard !suppressesCalculation else { return }
        calcTask?.cancel()
        trafficTask?.cancel()
        // Invalidate immediately: during the debounce an old drive must not remain
        // selectable after the rider has switched to walking, transit, or cycling.
        routeOptions = []
        selectedRouteID = nil
        errorMessage = nil
        isCalculating = destination != nil && origin != nil
        if let hit = cachedRoutes {
            routeOptions = hit.options
            selectedRouteID = hit.selected ?? hit.options.first?.id
            isCalculating = false
            onRoutesChanged?(routeOptions, selectedRoute)
            if let selectedRouteID { colorTraffic(on: selectedRouteID) }
            // As when a route arrives: a chance to retry a country lookup that failed.
            resolveRideCountryIfNeeded()
            return
        }
        onRoutesChanged?([], nil)
        guard calculatesRoutes else {
            isCalculating = false
            return
        }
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
        let options = mode == .ride ? Self.rideRoute(from: options).map { [$0] } ?? [] : options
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
        // A route came back, so the network is up: retry a country lookup that failed.
        resolveRideCountryIfNeeded(networkIsBack: true)
    }
}

/// The state of one `withTimeout` race: the first result resumes the caller, and both tasks
/// are cancelled (the loser's result is dropped). Locked, since cancellation arrives off the
/// main actor.
private final class TimeoutRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var result: Result<T, Error>?

    func start(_ continuation: CheckedContinuation<T, Error>, work: Task<Void, Never>, timer: Task<Void, Never>) {
        lock.lock()
        if let result {
            // Cancelled before the race began.
            lock.unlock()
            work.cancel(); timer.cancel()
            continuation.resume(with: result)
            return
        }
        self.continuation = continuation
        self.work = work
        self.timer = timer
        lock.unlock()
    }

    func finish(_ outcome: Result<T, Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = outcome
        let continuation = self.continuation, work = self.work, timer = self.timer
        self.continuation = nil
        lock.unlock()
        work?.cancel()
        timer?.cancel()
        continuation?.resume(with: outcome)
    }
}
