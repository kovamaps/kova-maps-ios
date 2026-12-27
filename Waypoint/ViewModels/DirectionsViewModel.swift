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

        /// The tabs the Directions card shows. Ride only while `FeatureFlags.rideHailing` is on
        /// (Debug builds); Release shows Drive, Walk, Transit and Bike.
        static func available(rideHailing: Bool = FeatureFlags.rideHailing) -> [Mode] {
            rideHailing ? allCases : preferable
        }

        /// `mode`, or Drive when it's a tab that isn't shown: whatever asks for a hidden Ride
        /// (a saved trip, a test hook, a future deep link) lands on Drive instead.
        static func allowed(_ mode: Mode, rideHailing: Bool = FeatureFlags.rideHailing) -> Mode {
            available(rideHailing: rideHailing).contains(mode) ? mode : .automobile
        }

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

    /// The selected tab. Every write goes through `Mode.allowed`, so with Ride hidden nothing can
    /// select it, and none of Ride's country lookups (all of which check for `.ride`) ever run.
    var mode: Mode {
        get { selectedMode }
        set { selectedMode = Mode.allowed(newValue, rideHailing: ridesEnabled) }
    }

    /// The tabs this card shows (see `Mode.available`).
    var availableModes: [Mode] { Mode.available(rideHailing: ridesEnabled) }

    /// Whether the Ride tab is offered. `FeatureFlags.rideHailing` unless a test turns it off;
    /// nothing can turn it on where the flag is off, so a Release build never offers it.
    let ridesEnabled: Bool

    private var selectedMode: Mode {
        didSet {
            let mode = selectedMode
            if mode != oldValue {
                ridePreviewID &+= 1
                stopOrderNotice = nil
            }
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

    init(defaults: UserDefaults = .standard, carHandoff: CarHandoff = .shared,
         rideHailing: Bool = FeatureFlags.rideHailing) {
        self.carHandoff = carHandoff
        self.defaults = defaults
        ridesEnabled = FeatureFlags.rideHailing && rideHailing
        selectedMode = Mode.preferred(defaults) ?? .automobile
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
        guard let destination else { return nil }
        let coordinate = destination.location.coordinate
        return RideRequest(
            pickup: .currentLocation,
            dropoff: RidePlace(coordinate: coordinate, name: destination.name, address: destination.address?.fullAddress,
                               countryCode: Self.countryCode(of: destination) ?? rideCountryCode),
            // No fix: only when location is off (denied, restricted) does the drop-off decide
            // alone; otherwise one is on its way and Open waits for its country.
            pickupCountry: !hasRidePickupFix ? (locationIsAvailable() && !noFixWaitIsOver ? .lookingUp : .noFix)
                : ridePickupCountryAnswered && !ridePickupAnswerIsStale ? .known(ridePickupCountryCode)
                // The geocoder failed for where the rider is now: rather than Open waiting through
                // every retry, the last answer counts if there is one, else the drop-off decides
                // (retries go on). Not while waiting on a fresh fix after returning to the app.
                : ridePickupGivesWay && !ridePickupAwaitsFreshFix
                    ? (ridePickupCountryAnswered ? .known(ridePickupCountryCode) : .noFix)
                    : .lookingUp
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
    /// The country of the rider's latest fix (where a provider would pick them up), so a
    /// provider is only offered where it serves both ends. Kept across trips while the rider
    /// stays within `ridePickupRefreshDistance` of where it was looked up. Looked up only once the drop-off is
    /// known to be somewhere a country-limited provider serves: for a trip to Paris nothing could
    /// change, so the fix isn't sent.
    private(set) var ridePickupCountryCode: String?
    /// The latest fix, kept fresh (unlike `origin`, which the route keeps). Ride's pickup is
    /// wherever the rider is when they tap, not where directions were first asked for.
    /// Not observed: it changes on every fix, and the card only needs to know whether there is
    /// one (`hasRidePickupFix`) and whether the answer still holds (`ridePickupAnswerIsStale`).
    @ObservationIgnored private var ridePickupLocation: CLLocation? {
        didSet {
            if hasRidePickupFix != (ridePickupLocation != nil) { hasRidePickupFix = ridePickupLocation != nil }
            updateRidePickupStaleness()
            updateRidePickupGiveWay()
        }
    }
    private var hasRidePickupFix = false
    /// Whether the app may get a fix at all. Replaced in tests.
    var locationIsAvailable: () -> Bool = {
        // Not yet asked counts as off: no fix is coming until the rider answers the prompt.
        let status = DirectionsViewModel.authorizationProbe.authorizationStatus
        return status == .authorizedWhenInUse || status == .authorizedAlways
    }
    private static let authorizationProbe = CLLocationManager()
    /// Back from the background: the last fix may be far behind the rider, so the pickup's
    /// answer doesn't count until a fix arrives after returning.
    // Observed: `rideRequest` reads it, and its clearing must redraw the rows.
    private var ridePickupAwaitsFreshFix = false {
        didSet { updateRidePickupStaleness() }
    }

    /// Called when the app returns to the foreground.
    /// Only a real absence counts: a trip to Uber to compare prices, Control Center or a call
    /// banner leave the rider where they were.
    func appDidBecomeActive() {
        let away = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
        backgroundedAt = nil
        // (Not for an answer set up front by a UI test, which has no place to go stale from.)
        if mode == .ride, away > staleAfterBackground, ridePickupCountryAnswered, ridePickupLookedUpAt != nil {
            ridePickupAwaitsFreshFix = true
            // A still phone may send no new fix for a while (or only a cached one): after a few
            // seconds without one, the old answer counts again rather than leaving Open waiting.
            freshFixTask?.cancel()
            freshFixTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.ridePickupAwaitsFreshFix = false
            }
        }
        resolveRideCountryIfNeeded(networkIsBack: true)
    }

    func appDidEnterBackground() { backgroundedAt = Date() }
    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored private var freshFixTask: Task<Void, Never>?
    /// Shortened in tests.
    var staleAfterBackground: TimeInterval = 60

    /// Set a few seconds into a trip with location allowed but no fix yet: from then on the
    /// drop-off decides alone (the provider app finds the rider itself), rather than Open
    /// waiting indefinitely indoors or in a car park.
    private var noFixWaitIsOver = false
    /// Failed pickup lookups this trip (see `rideRequest`).
    @ObservationIgnored private var ridePickupFailures = 0 {
        didSet { updateRidePickupGiveWay() }
    }
    /// Where the last failed pickup lookup was for: giving way only counts near there.
    @ObservationIgnored private var ridePickupFailedAt: CLLocation? {
        didSet { updateRidePickupGiveWay() }
    }
    /// Observed, and written only when it flips (like `ridePickupAnswerIsStale`), so the rows
    /// redraw when the rider walks into or out of where the lookup failed.
    private var ridePickupGivesWay = false

    private func updateRidePickupGiveWay() {
        var givesWay = false
        if ridePickupFailures >= Self.pickupFailuresBeforeGivingWay,
           let fix = ridePickupLocation, let failedAt = ridePickupFailedAt {
            givesWay = fix.distance(from: failedAt) <= Self.ridePickupRefreshDistance
        }
        if givesWay != ridePickupGivesWay { ridePickupGivesWay = givesWay }
    }
    private static let pickupFailuresBeforeGivingWay = 1
    @ObservationIgnored private var noFixWaitTask: Task<Void, Never>?
    var noFixWait: Duration = .seconds(8)
    /// Where the pickup's country was last looked up. A fix this far from it asks again, keeping
    /// the old answer until the new one arrives.
    @ObservationIgnored private var ridePickupLookedUpAt: CLLocation? {
        didSet { updateRidePickupStaleness() }
    }
    /// Where the pickup's country was last asked about, answered or not.
    @ObservationIgnored private var ridePickupAskedAt: CLLocation?
    @ObservationIgnored private var ridePickupAskedTime: Date?
    /// Shortened in tests.
    var ridePickupMinInterval: TimeInterval = 10
    /// A lookup that hangs counts as failed after this. Shortened in tests.
    var lookupTimeout: Duration = .seconds(8)
    @ObservationIgnored private var intervalRetryTask: Task<Void, Never>?
    /// Kept short: a pedestrian border crossing (San Ysidro, say) is a few hundred metres, and
    /// past this the answer stops counting (`ridePickupAnswerIsStale`) until it's asked again.
    /// Only asked while Ride is showing, so a rider waiting for a car costs one lookup.
    private static let ridePickupRefreshDistance: CLLocationDistance = 200

    /// The rider has moved on from where the pickup's country was answered, so the answer is
    /// only a guess until it's asked again: an Open row waits meanwhile. Stored (and written only
    /// when it flips) so the card redraws on that, not on every fix.
    private var ridePickupAnswerIsStale = false

    private func updateRidePickupStaleness() {
        var stale = ridePickupAwaitsFreshFix
        if !stale, let fix = ridePickupLocation, let last = ridePickupLookedUpAt {
            stale = fix.distance(from: last) > Self.ridePickupRefreshDistance
        }
        if stale != ridePickupAnswerIsStale { ridePickupAnswerIsStale = stale }
    }
    private var rideCountryTask: Task<Void, Never>?
    /// The next delayed retry of a failed lookup; they back off and go on while Ride is showing
    /// (see `rideCountryRetryDelay` and `rideCountryDelayedRetries`).
    private var rideCountryRetryTask: Task<Void, Never>?
    /// A country lookup is in flight. Read by tests, which wait on it rather than guessing.
    var isLookingUpRideCountry: Bool { rideCountryTask != nil }
    /// Set once the geocoder has answered for this destination (or fix), a definite "no country"
    /// (a pin in the sea) included, so it isn't asked again on every route and every return to
    /// the app. Cleared with a new destination. Only a failed lookup (offline) leaves it unset.
    private var rideCountryAnswered = false
    private var ridePickupCountryAnswered = false
    /// Asked for a lookup while one was out; a failure then retries at once.
    private var rideCountryRetryAfterFailure = false
    /// Delayed retries so far for this trip; each waits twice as long, up to 6x the first.
    /// They go on while Ride is showing, so a disabled Lyft row is never left with nothing
    /// checking (leaving Ride or the trip cancels them).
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

    /// Looks up the countries Ride needs (the drop-off's, when its map item doesn't say, and the
    /// fix's) if any is missing and no lookup is running. Asked on entering Ride, on a first fix,
    /// when a route arrives or comes from the cache, and when the app comes back to the
    /// foreground, so a lookup that failed offline (Lyft hidden) is retried once the network is
    /// back, without leaving Ride. A failure also gets one retry of its own after a delay.
    /// `networkIsBack`: called because something just came over the network (a route arrived,
    /// the app returned to the foreground). Only then does a lookup still out get retried at
    /// once if it fails; a cache hit or a mode change says nothing about the network.
    func resolveRideCountryIfNeeded(networkIsBack: Bool = false) {
        guard mode == .ride, let destination else { return }
        let dropoff = Self.countryCode(of: destination) == nil && !rideCountryAnswered ? destination.location : nil
        // At most one pickup ask per `ridePickupMinInterval` once there's an answer: in a moving
        // car a refresh every 200 m would otherwise run back to back.
        let pickupDue = !ridePickupCountryAnswered
            || ridePickupAskedTime.map { Date().timeIntervalSince($0) >= ridePickupMinInterval } ?? true
        let pickup = pickupNeedsLookUp && pickupDue ? ridePickupLocation : nil
        if pickupNeedsLookUp, !pickupDue, let asked = ridePickupAskedTime, intervalRetryTask == nil {
            // Held back only by the interval: ask once it's up, not on some later fix.
            let wait = max(0, ridePickupMinInterval - Date().timeIntervalSince(asked))
            intervalRetryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                self?.intervalRetryTask = nil
                self?.resolveRideCountryIfNeeded()
            }
        }
        guard dropoff != nil || pickup != nil else { return }
        guard rideCountryTask == nil else {
            // A route arrived (or the app came back) while a lookup was still out: if that one
            // fails, try again straight away rather than waiting for the next such moment.
            if networkIsBack { rideCountryRetryAfterFailure = true }
            return
        }
        rideCountryRetryAfterFailure = false
        rideCountryRetryTask?.cancel()
        rideCountryRetryTask = nil
        if let pickup { ridePickupAskedAt = pickup; ridePickupAskedTime = Date() }
        // Cancellation is the only thing stopping a lookup for an old destination from writing
        // its country onto a new one: the task doesn't check which destination it was for. It
        // relies on every change of destination (`start`, `stop`) going through
        // `resetRideCountry()`, which cancels it. A new way to set `destination` must too.
        // The view model is held weakly, and only between awaits.
        rideCountryTask = Task { [weak self, lookUp = lookUpCountry, timeout = lookupTimeout] in
            // Closed, replaced or off Ride before this even ran: ask nothing.
            guard !Task.isCancelled else { return }
            var failed = false
            if let dropoff {
                do {
                    let code = try await Self.withTimeout(timeout) { try await lookUp(dropoff) }
                    guard !Task.isCancelled else { return }
                    self?.rideCountryAnswered = true
                    self?.rideCountryCode = code
                } catch {
                    // Cancelled (a new destination): ask nothing more for the old one.
                    guard !Task.isCancelled else { return }
                    failed = true
                }
            }
            if let pickup {
                do {
                    // A lookup that hangs counts as a failure after 8 s, so Open never waits on it.
                    let code = try await Self.withTimeout(timeout) { try await lookUp(pickup) }
                    guard !Task.isCancelled else { return }
                    // An answer for a fix the rider has since moved well away from is for
                    // somewhere they no longer are: dropped, and the newer fix asked about
                    // (finishing rechecks what's missing).
                    if let current = self?.ridePickupLocation,
                       current.distance(from: pickup) <= Self.ridePickupRefreshDistance {
                        self?.ridePickupCountryAnswered = true
                        self?.ridePickupCountryCode = code
                        self?.ridePickupLookedUpAt = pickup
                    }
                    self?.ridePickupFailures = 0
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.ridePickupFailures += 1
                    self?.ridePickupFailedAt = pickup
                    failed = true
                }
            }
            guard !Task.isCancelled else { return }
            self?.finishRideCountryLookup(failed: failed)
        }
    }

    /// Whether the pickup's country is wanted and missing or stale: only once the drop-off's
    /// country is known to be one a country-limited provider serves (a drop-off still being
    /// looked up is asked about first, and this is checked again when it answers).
    private var pickupNeedsLookUp: Bool {
        guard let destination, let fix = ridePickupLocation,
              let code = Self.countryCode(of: destination) ?? (rideCountryAnswered ? rideCountryCode : nil),
              RideProvider.allCases.contains(where: { $0.countries?.contains(code.uppercased()) == true })
        else { return false }
        guard ridePickupCountryAnswered else { return true }
        // No place to measure from: set up front by a UI test, never refreshed.
        guard let last = ridePickupLookedUpAt else { return false }
        return fix.distance(from: last) > Self.ridePickupRefreshDistance
    }

    private func finishRideCountryLookup(failed: Bool) {
        rideCountryTask = nil
        // Whatever came in may make another lookup worth asking: the drop-off's country decides
        // whether the pickup's matters, and a fix may have arrived or moved on meanwhile.
        guard failed else { resolveRideCountryIfNeeded(); return }
        // The failure was for a place the rider has since left (they moved on while it was out):
        // ask about where they are now, as soon as the interval allows, rather than leaving
        // Open waiting through the retry delay.
        if let fix = ridePickupLocation, let failedAt = ridePickupFailedAt,
           fix.distance(from: failedAt) > Self.ridePickupRefreshDistance, pickupNeedsLookUp {
            resolveRideCountryIfNeeded()
            if rideCountryTask != nil || intervalRetryTask != nil { return }
        }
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
        ridePickupFailures = 0
        ridePickupFailedAt = nil
        intervalRetryTask?.cancel()
        intervalRetryTask = nil
        rideCountryTask?.cancel()
        rideCountryTask = nil
        rideCountryRetryTask?.cancel()
        rideCountryRetryTask = nil
        rideCountryRetryAfterFailure = false
        // A pickup lookup cut off here was never answered: the next fix may ask again.
        ridePickupAskedAt = ridePickupLookedUpAt
    }

    private func resetRideCountry() {
        ridePickupFailures = 0
        ridePickupFailedAt = nil
        freshFixTask?.cancel()
        // Its timer was what would have cleared this on a still phone.
        ridePickupAwaitsFreshFix = false
        intervalRetryTask?.cancel()
        intervalRetryTask = nil
        rideCountryTask?.cancel()
        rideCountryTask = nil
        rideCountryRetryTask?.cancel()
        rideCountryRetryTask = nil
        rideCountryCode = nil
        rideCountryAnswered = false
        // The pickup's country is kept: it belongs to where the rider is, not to the trip, and is
        // refreshed when they move (`pickupNeedsLookUp`). Only a lookup cut off here is redone.
        ridePickupAskedAt = ridePickupLookedUpAt
        rideCountryRetryAfterFailure = false
        rideCountryDelayedRetries = 0
    }

    /// Ride mode routes as a drive, but as one hailed now, straight to the destination, on the
    /// driver's choice of roads: none of the card's stops, times or avoidances reach the provider,
    /// so they don't shape the time and distance shown either.
    private var routesForRide: Bool { mode == .ride }
    /// Transit and Ride both plan directly to the destination.
    /// `stops` itself is kept, so switching back to Drive brings them straight back.
    var routedStops: [RouteStop] { routesForRide || mode == .transit ? [] : stops }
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
        if let origin { ridePickupLocation = origin }
        // A new trip waits a few seconds for a first fix before Open stops waiting on one.
        noFixWaitIsOver = false
        noFixWaitTask?.cancel()
        noFixWaitTask = Task { [weak self, wait = noFixWait] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.noFixWaitIsOver = true
        }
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
    /// The card and map for a fixed trip, without a directions request.
    func debugShow(_ route: RouteOption, alternates: [RouteOption] = [], to destination: MKMapItem, from origin: CLLocation?, mode: Mode) {
        start(destination: destination, from: origin)
        let previous = calculatesRoutes
        defer { calculatesRoutes = previous }
        calculatesRoutes = false
        self.mode = mode
        calcTask?.cancel()
        isCalculating = false
        var options = [route] + alternates
        if mode == .automobile {
            // Alternates lie by turns to the west and to the east, each further out and slower.
            for index in 1..<max(1, DebugTrips.CameraDrive.routeCount) {
                let west = index % 2 == 1, step = (index + 1) / 2
                var points = route.coordinates
                for i in 2..<(points.count - 2) { points[i].longitude += Double(west ? -step : step) * 0.001 }
                options.append(RouteOption(coordinates: points, travelTime: 240 + Double(index) * 60, distanceMeters: 1_500,
                                           summary: (west ? "West" : "East") + (step > 1 ? " \(step)" : ""), transitSteps: []))
            }
            if DebugTrips.CameraDrive.routeCount == 0 { options = [] }
        }
        applyOptions(options, emptyMessage: "")
    }

    /// UI tests (`-WaypointDebugRideDestination`): the trip's country (both ends) is known up
    /// front, so Ride never asks the geocoder, and no route is asked for either.
    func debugSetRideCountry(_ code: String) {
        resetRideCountry()
        calculatesRoutes = false
        // `start()` already scheduled one; it goes too.
        calcTask?.cancel()
        isCalculating = false
        rideCountryCode = code
        rideCountryAnswered = true
        ridePickupCountryCode = code
        ridePickupCountryAnswered = true
    }
    #endif

    /// Whether the card just closed for a car-screen trip; clears the flag.
    func consumeEndedForCarTrip() -> Bool {
        defer { endedForCarTrip = false }
        return endedForCarTrip
    }

    func updateOrigin(_ location: CLLocation) {
        // Every fix, not just the first: Ride's pickup country follows the rider. A fix only asks
        // the geocoder itself when it's the first or has moved on from the last one asked about,
        // so fixes arriving every second while offline don't each send a request (a failure is
        // retried on the next route, foreground or the delayed retry instead).
        if ridePickupAwaitsFreshFix { ridePickupAwaitsFreshFix = false; freshFixTask?.cancel() }
        ridePickupLocation = location
        // Only ever for the pickup: a drop-off lookup that failed waits for a route, the
        // foreground or its delayed retry, never for the next fix (which would be every second).
        if mode == .ride, rideCountryTask == nil, pickupNeedsLookUp,
           ridePickupAskedAt.map({ location.distance(from: $0) > Self.ridePickupRefreshDistance }) ?? true {
            resolveRideCountryIfNeeded()
        }
        guard destination != nil, origin == nil else { return }
        origin = location
        scheduleCalculation()
    }

    func stop() {
        ridePreviewID &+= 1
        // Everything below is torn down here, once (see `suppressesCalculation`).
        suppressesCalculation = true
        defer { suppressesCalculation = false }
        noFixWaitTask?.cancel()
        calcTask?.cancel()
        trafficTask?.cancel()
        isCalculating = false
        destination = nil
        departureDate = nil
        arrivalDate = nil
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

        let requestedChoices = choices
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
        guard !Task.isCancelled, choices == requestedChoices, self.destination === destination else { return }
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

    /// What has been chosen in the preview by hand, not what arrives by itself (a route worked
    /// out, a first fix): unchanged, nobody has touched it.
    struct Choices: Equatable {
        /// Changes with every start, close and mode.
        let preview: Int
        let routePicks: Int
        let stops: [RouteStop.ID]
        let departure: Date?
        let arrival: Date?
        let avoids: [Bool]
    }

    var choices: Choices {
        Choices(preview: ridePreviewID, routePicks: routePicks, stops: stops.map(\.id), departure: departureDate,
                arrival: arrivalDate, avoids: [avoidTolls, avoidHighways, avoidFerries])
    }
    @ObservationIgnored private var routePicks = 0

    /// A route to this very place is on the map.
    func hasRoute(to coordinate: CLLocationCoordinate2D) -> Bool {
        guard selectedRoute != nil, let end = destination?.placemark.coordinate else { return false }
        return end.latitude == coordinate.latitude && end.longitude == coordinate.longitude
    }

    func containsRoute(_ option: RouteOption) -> Bool {
        routeOptions.contains { $0.id == option.id }
    }

    func select(_ option: RouteOption) {
        guard containsRoute(option) else { return }
        routePicks += 1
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
