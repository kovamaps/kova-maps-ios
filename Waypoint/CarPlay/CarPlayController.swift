import CarPlay
import Synchronization
import CoreLocation
import MapKit
import OSLog
import UIKit

/// Listens for the result of every change to the car screen's templates.
///
/// CarPlay tells the app whether a push, pop, present or dismiss worked. When the app passes no
/// listener and the change fails (popping with nothing to pop, presenting over an alert that is
/// already up), CarPlay raises the failure as an exception instead, and the app is closed.
/// Every call therefore passes one of these; a failed change is logged and the drive goes on.
enum CarPlayTemplateResult {
    static func logged(_ what: String) -> (Bool, Error?) -> Void {
        { success, error in
            guard !success || error != nil else { return }
            Logger.navigation.error("CarPlay template change failed (\(what, privacy: .public)): \(error?.localizedDescription ?? "no reason given", privacy: .public)")
        }
    }

    /// Logs the result, then runs `action` on the main actor.
    ///
    /// Built here, outside the main actor, on purpose. A closure written inside the
    /// main-actor controller is main-actor isolated, and Swift 6 checks that isolation when the
    /// closure runs: CarPlay does not promise to call template completions on the main thread,
    /// and one called anywhere else stops the app at that check. The hop is explicit instead.
    static func then(_ what: String, _ action: @escaping @MainActor @Sendable () -> Void) -> (Bool, Error?) -> Void {
        { success, error in
            logged(what)(success, error)
            Task { @MainActor in action() }
        }
    }

    /// For `dismissNavigationAlert`, whose completion carries only whether it went.
    static func afterDismiss(_ action: @escaping @MainActor @Sendable () -> Void = {}) -> (Bool) -> Void {
        { _ in Task { @MainActor in action() } }
    }
}

/// Everything the car screen does, driving the same engine the phone does.
///
/// `NavigationViewModel` is deliberately shared rather than reimplemented: it already owns step
/// advancement, remaining time and distance, off-route detection and rerouting. CarPlay is a
/// second front-end onto it, so guidance in the car can't drift out of step with guidance on the
/// phone. What lives here is only the translation — our `RouteStep`s into `CPManeuver`s, our
/// `RouteOption` into a `CPTrip`.
/// What the car screen should do about the shared trip, decided from plain values so it can
/// be tested without a car.
enum CarPlayTripSync {
    enum Action: Equatable { case none, adopt, redraw, finish, restart }

    /// `sessionTrip` is the trip the car's session was started for and `trip` the one running
    /// now. A different trip is a new session, not a redraw: redrawn, the new trip's guidance
    /// went to the old trip's session and the old session was never finished.
    static func action(tripActive: Bool, isDrivingTrip: Bool, hasSession: Bool,
                       shownRouteID: UUID?, routeID: UUID?, sessionTrip: Int = 0, trip: Int = 0) -> Action {
        if hasSession {
            // A walking or transit trip replacing the drive ends the car's guidance too.
            guard tripActive, isDrivingTrip else { return .finish }
            if sessionTrip != trip { return .restart }
            return shownRouteID == routeID ? .none : .redraw
        }
        return tripActive && isDrivingTrip ? .adopt : .none
    }

    /// Whether the turn after this one goes up beside it (CarPlay's "Then"): when the road
    /// between the two turns is short, and this turn is close. On under 300 m of approach and
    /// off over 400, so it does not flicker at the edge.
    static func showsThen(metresToTurn: Double, metresBetweenTurns: Double?, isShowing: Bool) -> Bool {
        guard let spacing = metresBetweenTurns, spacing <= 300 else { return false }
        return metresToTurn < (isShowing ? 400 : 300)
    }
}

@MainActor
final class CarPlayController: NSObject {
    private let interfaceController: CPInterfaceController
    private let mapViewController: CarPlayMapViewController
    private let mapTemplate = CPMapTemplate()

    private let locationManager = LocationManager()
    private let routesService = AppleRoutesService()
    private let navigation: NavigationViewModel
    /// Speaks the turns when the phone's own screen isn't running to do it.
    private let voice = VoiceGuidanceService()
    private let favorites = FavoritesStore()
    private let recents = RecentSearchesStore()
    private let alongRoute = SearchAlongRouteViewModel()
    private var trackingTask: Task<Void, Never>?
    private var ownsVoice = false
    private let ownerToken = UUID()
    private var arrivalTask: Task<Void, Never>?
    private var arrivalGeneration = -1
    private var sessionTrip = -1
    private var roadNameTrip = -1
    private var shownThen = false
    private var isTornDown = false
    private var dashboardObserver: NSObjectProtocol?
    private var flagObserver: NSObjectProtocol?
    /// Signing in or out (`UserDataScope.didChange`): lists and previews of the outgoing
    /// account's places come down.
    private var scopeObserver: NSObjectProtocol?
    private var gateObserver: NSObjectProtocol?
    private var presentedCameraBanner: (banner: CPNavigationAlert, type: SpeedCamera.CameraType)?
    private var limitGeneration = 0
    private var limitRequest: Task<Void, Never>?
    /// The car looks the posted limit up itself. It was read from the phone's screen, which
    /// only looks limits up while it is on show: with Kova opened from the car and the phone
    /// in a pocket, the car's map had no limit at all (seen on build 36).
    private let speedLimits = SpeedLimitService()

    private var navigationSession: CPNavigationSession?
    private var activeTrip: CPTrip?
    private var pendingRoute: RouteOption?
    /// The ways there on offer in the preview; `pendingRoute` is the one picked.
    private var pendingRoutes: [RouteOption] = []
    /// Counts asks for a preview; anything that makes an earlier ask stale moves it on.
    private var previewAsk = 0
    private var dashboardWait: Task<Void, Never>?
    /// Lane arrows for the junction ahead (OpenStreetMap's turn:lanes), the car's own lookup:
    /// the phone's screen may not be drawing while the car is.
    /// The phone's too: one lookup and one row latch for both screens.
    private let laneGuidance = LaneGuidanceService.shared
    private var shownLanes: (step: Int, signature: String)?
    /// The lane row on show, held so its identity can't be reused by another card.
    nonisolated private let laneRowID = Mutex<ObjectIdentifier?>(nil)
    private var laneRow: CPManeuver? {
        didSet {
            let id = laneRow.map(ObjectIdentifier.init)
            laneRowID.withLock { $0 = id }
        }
    }
    /// Every lane guidance linked to a turn card this trip, kept alive while the cards are:
    /// `linkedLaneGuidance` doesn't retain it. Released when the next trip's session starts.
    private var linkedGuidances: [CPLaneGuidance] = []
    private var pendingDestination: MKMapItem?
    /// Which of the route's steps is currently on the guidance card, so the maneuver is only
    /// rebuilt when it actually changes rather than on every GPS fix.
    private var shownStepIndex: Int?
    /// The guidance cards for the trip's steps, built once and registered with the session.
    /// Since iOS 17.4 every maneuver put on the card must first be handed to the session with
    /// `addManeuvers`; setting one it hasn't seen throws, and that crashed the app the moment a
    /// drive started with the phone in CarPlay (build 14 and earlier).
    private var maneuvers: [Int: CPManeuver] = [:]
    /// The route the car screen is drawing, to notice a reroute or a trip changed on the phone.
    private var shownRouteID: RouteOption.ID?
    /// The driver asked to see the whole route; the map stops following until they tap back.
    private var isShowingOverview = false
    /// The car keyboard's search: debounced, one handler answered per edit.
    private lazy var search = CarPlaySearch(lookup: CarPlaySearch.mapKitLookup { [weak self] in
        self?.locationManager.currentLocation
    })

    init(interfaceController: CPInterfaceController, mapViewController: CarPlayMapViewController,
         navigation: NavigationViewModel = .shared) {
        self.interfaceController = interfaceController
        self.mapViewController = mapViewController
        self.navigation = navigation
        super.init()

        mapTemplate.mapDelegate = self
        // Apple's dark card. Left alone, CarPlay painted the turn card in the app's accent
        // colour, which is red.
        mapTemplate.guidanceBackgroundColor = UIColor(white: 0.12, alpha: 1)
        mapTemplate.tripEstimateStyle = .dark
        configureButtons()
        observeFavorites()
        observeVoiceMute()
        // Shortcuts from the Dashboard card once the map is the root, so a list pushed for
        // one has something to go on top of.
        interfaceController.setRootTemplate(mapTemplate, animated: false,
                                             completion: CarPlayTemplateResult.then("set map") { [weak self] in
            self?.observeDashboardShortcuts()
        })
        // The phone's screen wires up the voice when it's running; plugged into a car with the
        // phone screen never opened, nothing would speak the turns.
        if navigation.onAnnouncement == nil {
            // The notification too, through the same service as the phone's screen (Settings →
            // Notifications → Turns and Alerts in Background). It posts only while the app is not
            // active; with the car screen in front iOS may count the app active, and then the
            // car's own guidance card is what shows the turn.
            navigation.onAnnouncement = { [voice] text in
                voice.speak(text)
                NavigationNotificationService.shared.postNextTurn(text)
            }
            navigation.onAlert = { [voice] text, alert in
                voice.speak(text, isAlert: true, isEnforcement: alert.isEnforcement)
                NavigationNotificationService.shared.postNextTurn(text, alert: alert)
            }
            ownsVoice = true
            navigation.voiceOwner = ownerToken
        }
        // The trip reroutes itself (`TripRerouter`), with the phone's screen running or not.
        // The car only needs to say so when a stop could not be added.
        navigation.rerouter.failureHandlers[ownerToken] = { [weak self] failure in
            // Only when a stop had to come off. Off the route with no signal, the same failure
            // comes round every fifteen seconds, and an alert each time is no help to a driver.
            guard failure.stopsRemoved > 0 else { return }
            self?.presentAlert("Couldn't add that stop right now.")
        }
        // Enforcement pins and toll banners on the car map. The voice comes
        // from `CameraAlertCenter` through whoever owns the trip's voice.
        gateObserver = NotificationCenter.default.addObserver(forName: CameraWarningRegion.gateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissCameraBannerIfDisallowed() }
        }
        CameraAlertCenter.shared.onNewAlert[ownerToken] = { [weak self] alert in
            self?.showCameraBanner(alert)
        }
        CameraAlertCenter.shared.onWarningChange[ownerToken] = { [weak self] in self?.refreshCameraBanner() }
        // Dead reckoning (a tunnel): the car's map and turn card keep moving without fixes.
        navigation.estimateHandlers[ownerToken] = { [weak self] in
            guard let self, !self.isTornDown, self.navigationSession != nil,
                  let location = self.navigation.currentLocation else { return }
            self.follow(location)
            // The junction ahead keeps its lane row through a tunnel, as the turn card does.
            self.refreshLanes(course: nil)
            self.refreshGuidance()
        }
        // The sign comes down on the service's clock too, with no fix to prompt it.
        speedLimits.onExpire = { [weak self] in self?.applySpeedLimit() }
        observeTrip()
        // Places chosen on the phone from now on; one chosen before the car connected is old news.
        handledHandoff = CarHandoff.shared.latest?.sequence ?? 0
        observeHandoff()
        // A trip already under way on the phone when the car connects.
        syncWithTrip()

        locationManager.requestPermission()
        trackingTask = Task { [weak self] in await self?.startTrackingLocation() }
    }

    // MARK: - Map template chrome

    private func configureButtons() {
        // Buttons stay on screen during a drive, as Apple's do; by default they fade out with
        // the bar and a driver had no way to zoom or see the whole route.
        mapTemplate.hidesButtonsWithNavigationBar = false

        let zoomIn = CPMapButton { [weak self] _ in self?.mapViewController.zoom(by: 0.5) }
        zoomIn.image = UIImage(systemName: "plus")

        let zoomOut = CPMapButton { [weak self] _ in self?.mapViewController.zoom(by: 2) }
        zoomOut.image = UIImage(systemName: "minus")

        guard navigationSession == nil else {
            // On a trip: whole route and back, and zoom in and out (on top of the automatic zoom,
            // as Apple's car map has them). The voice is in the bar.
            let overview = CPMapButton { [weak self] _ in self?.toggleOverview() }
            overview.image = UIImage(systemName: isShowingOverview
                                     ? "location.north.line.fill"
                                     : "point.topleft.down.to.point.bottomright.curvepath")
            // And the voice, as Apple's car map has it: the one control a driver reaches for
            // mid-trip that is not about the map.
            // In the bar with Add Stop, away from End, not on the map: Apple sets the size of map buttons, and a
            // column of four left no room for the speed limit sign above it (2026-11-19).
            let mute = CPBarButton(image: UIImage(systemName: CarScreen.shared.isVoiceMuted
                                                  ? "speaker.slash.fill" : "speaker.wave.2.fill")!) { [weak self] _ in
                // The trip's one mute state, kept in step with the phone's voice (MapScreen), so
                // the tap flips what is heard whichever screen owns the voice. The car's own voice
                // is set at once, not after the observer runs, so no prompt slips between.
                CarScreen.shared.isVoiceMuted.toggle()
                self?.voice.isMuted = CarScreen.shared.isVoiceMuted
            }
            // Zoom as on Apple's car map: on top of the automatic zoom, kept for the trip.
            mapTemplate.mapButtons = [overview, zoomIn, zoomOut]
            // Shown with End on a tap, as Apple's trip tray has Add Stop and End Route.
            let addStop = CPBarButton(title: "Add Stop") { [weak self] _ in self?.presentStopCategories() }
            mapTemplate.leadingNavigationBarButtons = [addStop, mute]
            // Alone on the trailing side of the bar, which shows on a tap and hides again. Found on Apple's
            // CarPlay Simulator on 2026-11-15: a trip could be started from the car and then
            // only ended from the phone. Apple and Google both end a trip from the car.
            let end = CPBarButton(title: "End") { [weak self] _ in
                // Ended by hand: directions asked for from the arrival card are not wanted now.
                self?.previewAsk += 1
                self?.navigationSession?.cancelTrip()
                self?.endNavigation()
            }
            mapTemplate.trailingNavigationBarButtons = [end]
            return
        }

        let recenter = CPMapButton { [weak self] _ in self?.recenter() }
        recenter.image = UIImage(systemName: "location.fill")
        mapTemplate.mapButtons = [recenter, zoomIn, zoomOut]

        // A trip preview on show: the one thing to offer is the way out of it. Without this
        // the only way off the preview was to start the trip.
        if pendingRoute != nil {
            mapTemplate.leadingNavigationBarButtons = [CPBarButton(title: "Cancel") { [weak self] _ in self?.cancelPreview() }]
            mapTemplate.trailingNavigationBarButtons = []
            return
        }

        // Symbols, not words: four titled buttons ran the full width of the screen across the
        // top of the map. Favorites and recents lead, because they're the two lists a driver
        // can use without typing; search is there for the cars that offer a keyboard. With a
        // Home saved, one tap on the house starts the drive home. CarPlay allows two a side.
        func bar(_ symbol: String, _ action: @escaping () -> Void) -> CPBarButton {
            CPBarButton(image: UIImage(systemName: symbol) ?? UIImage()) { _ in action() }
        }
        let favoritesButton = bar("star.fill") { [weak self] in self?.presentFavorites() }
        let recentsButton = bar("clock.fill") { [weak self] in self?.presentRecents() }
        let searchButton = bar("magnifyingglass") { [weak self] in self?.presentSearch() }
        if let home = favorites.favorite(with: .home) {
            let homeButton = bar("house.fill") { [weak self] in self?.previewTrip(to: home.coordinate, named: "Home") }
            mapTemplate.leadingNavigationBarButtons = [homeButton, favoritesButton]
            mapTemplate.trailingNavigationBarButtons = [recentsButton, searchButton]
        } else {
            mapTemplate.leadingNavigationBarButtons = [favoritesButton, recentsButton]
            mapTemplate.trailingNavigationBarButtons = [searchButton]
        }
    }

    /// A shortcut tapped on the dashboard card: the trip to that place, or the saved places.
    private func observeDashboardShortcuts() {
        // The car may have gone before the root template finished going up.
        guard !isTornDown else { return }
        if flagObserver == nil {
            flagObserver = NotificationCenter.default.addObserver(forName: RemoteFlags.didChange, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismissCameraBannerIfDisallowed() }
            }
        }
        if scopeObserver == nil {
            scopeObserver = NotificationCenter.default.addObserver(forName: UserDataScope.didChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.accountChanged() }
            }
        }
        dashboardObserver = NotificationCenter.default.addObserver(forName: CarDashboardShortcut.notification, object: nil,
                                                                   queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.takeDashboardShortcut() }
        }
        takeDashboardShortcut()
    }

    private func takeDashboardShortcut() {
        Logger(subsystem: "com.danielguzman.waypoint", category: "CarPlayDashboard").notice("Car controller checking for a Dashboard shortcut")
        // Taken either way: one tapped as a trip began is not kept to run on some later connect.
        guard !isTornDown, let action = CarDashboardShortcut.take(), navigationSession == nil else { return }
        switch action {
        case let .place(coordinate, name):
            // Fresh from the Dashboard there may be no fix yet: wait for one (10 s at most)
            // rather than spend the tap on "Waiting for your location".
            // Given up if the driver asks for anything else meanwhile (each preview bumps
            // `previewAsk`), so a late Home never replaces a newer choice.
            let ask = previewAsk
            dashboardWait?.cancel()
            dashboardWait = Task { @MainActor [weak self] in
                for attempt in 0...20 {
                    guard let self, !Task.isCancelled, !self.isTornDown, self.navigationSession == nil,
                          self.previewAsk == ask else { return }
                    if self.locationManager.currentLocation != nil || attempt == 20 {
                        self.previewTrip(to: coordinate, named: name)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        case .favorites: presentFavorites()
        }
    }

    /// The trip's mute state, from whichever screen changed it: the car's own voice follows it
    /// and the speaker button is redrawn, including for a trip the phone started or one already
    /// running when the car connected.
    /// Stops once the car disconnects: a torn-down controller kept alive elsewhere would
    /// otherwise go on setting a voice nothing uses and redrawing a bar no car shows.
    private func observeVoiceMute() {
        guard !isTornDown else { return }
        withObservationTracking {
            _ = CarScreen.shared.isVoiceMuted
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isTornDown else { return }
                self.voice.isMuted = CarScreen.shared.isVoiceMuted
                self.configureButtons()
                self.observeVoiceMute()
            }
        }
    }

    /// Re-lays the bar out when Home is set or cleared on the phone while the car is connected.
    private func observeFavorites() {
        guard !isTornDown else { return }
        withObservationTracking {
            _ = favorites.favorites
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isTornDown else { return }
                self.configureButtons()
                self.observeFavorites()
            }
        }
    }

    /// Watches the shared trip, so one started, rerouted or ended on the phone shows here too.
    private func observeTrip() {
        guard !isTornDown else { return }
        withObservationTracking {
            _ = navigation.route?.id
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isTornDown else { return }
                self.syncWithTrip()
                self.observeTrip()
            }
        }
    }

    /// Watches places chosen on the phone, so the driver gets the trip there without typing.
    private func observeHandoff() {
        guard !isTornDown else { return }
        withObservationTracking {
            _ = CarHandoff.shared.latest
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isTornDown else { return }
                self.observeHandoff()
                // Tapping through results on the phone settles on one before the car is told.
                self.handoffWait?.cancel()
                self.handoffWait = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, let self, !self.isTornDown else { return }
                    self.takeHandoff()
                }
            }
        }
    }

    private var handledHandoff = 0
    private var handoffWait: Task<Void, Never>?

    private func takeHandoff() {
        guard let place = CarHandoff.shared.current, place.sequence > handledHandoff else { return }
        handledHandoff = place.sequence
        // A drive under way is not replaced by a place browsed on the phone. One the phone
        // starts arrives through the shared trip instead (`syncWithTrip`).
        guard navigationSession == nil, RemoteFlags.allows(.carPlay) else { return }
        // The driver is busy on the car (search, a list, an alert): leave the screen alone.
        guard interfaceController.templates.count <= 1, interfaceController.presentedTemplate == nil else { return }
        dashboardWait?.cancel()
        previewTrip(to: place.coordinate, named: place.name)
    }

    private func syncWithTrip() {
        guard !isTornDown else { return }
        // An arrival still on show belongs to the trip that arrived; a new one takes over.
        if arrivalTask != nil, navigation.tripGeneration != arrivalGeneration {
            arrivalTask?.cancel()
            arrivalTask = nil
            shownThen = false
        }
        let action = CarPlayTripSync.action(
            tripActive: navigation.isActive, isDrivingTrip: navigation.isDrivingTrip,
            hasSession: navigationSession != nil, shownRouteID: shownRouteID, routeID: navigation.route?.id,
            sessionTrip: sessionTrip, trip: navigation.tripGeneration)
        switch action {
        case .none:
            break
        case .adopt:
            adoptTrip()
        case .redraw:
            shownRouteID = navigation.route?.id
            shownStepIndex = nil; shownTripEstimate = nil; shownStepEstimate = nil
            maneuvers = [:]
            mapViewController.draw(route: navigation.remainingCoordinates)
            // The driving line too, now: it used to wait for the next fix, so for a second (or
            // for as long as a tunnel lasted) the car was guided along one road and shown another.
            mapViewController.reroute(liveRoute)
            refreshGuidance()
        case .restart:
            // Another trip took over (started on the phone, perhaps while this one's arrival
            // was still showing): close this session and open one for it.
            navigationSession?.finishTrip()
            clearTrip()
            adoptTrip()
        case .finish:
            // Ended on the phone (or it arrived there): close the car's session to match. The
            // phone already recorded where the car was parked.
            previewAsk += 1
            navigationSession?.finishTrip()
            clearTrip()
        }
    }

    /// Shows a trip the phone started: the same route, on the car's guidance card.
    private func adoptTrip() {
        guard RemoteFlags.allows(.carPlay), let route = navigation.route else { return }
        let origin = locationManager.currentLocation?.coordinate ?? route.coordinates.first ?? navigation.destinationCoordinate
        let destination = MKMapItem(placemark: MKPlacemark(coordinate: navigation.destinationCoordinate))
        destination.name = navigation.destinationName
        let trip = makeTrip(for: route, from: origin, to: destination)
        mapTemplate.hideTripPreviews()
        mapViewController.previewCardWidth = 0
        // Only when something is stacked on the map. Asked to pop with nothing to pop, CarPlay
        // reports a failure, and with no one listening for it the failure was raised as an
        // exception: the app closed the moment a trip was started with the car connected.
        if interfaceController.templates.count > 1 {
            interfaceController.popToRootTemplate(animated: false, completion: CarPlayTemplateResult.logged("pop to map"))
        }
        pendingRoute = nil
        pendingRoutes = []
        previewAsk += 1
        pendingDestination = nil
        activeTrip = trip
        // The last trip's cards went with its session: its lane guidance can go now.
        linkedGuidances = []
        navigationSession = mapTemplate.startNavigationSession(for: trip)
        sessionTrip = navigation.tripGeneration
        mapViewController.beginTrip()
        setTripTracking(true)
        isShowingOverview = false
        configureButtons()
        maneuvers = [:]
        shownStepIndex = nil; shownTripEstimate = nil; shownStepEstimate = nil
        shownRouteID = route.id
        mapViewController.draw(route: navigation.remainingCoordinates)
        if let location = locationManager.currentLocation { follow(location) }
        refreshGuidance()
        // A camera already being warned about on the phone: its banner, not its voice again.
        refreshCameraBanner()
        if let alert = CameraAlertCenter.shared.current { showCameraBanner(alert) }
    }

    private func makeTrip(for route: RouteOption, from origin: CLLocationCoordinate2D, to destination: MKMapItem,
                          alternatives: [RouteOption] = []) -> CPTrip {
        // Up to three ways there, as Apple's and Google's previews offer. Each choice carries
        // the place of its route in `pendingRoutes`.
        let routes = alternatives.isEmpty ? [route] : alternatives
        let choices = routes.enumerated().map { index, option -> CPRouteChoice in
            let choice = CPRouteChoice(
                // "via I-4" under the name, when the route has a road to name. The time and the
                // distance are on the card already, from the estimates; given here too they showed
                // twice, and a summary that was the place's own name showed that twice.
                summaryVariants: [Self.previewSummary(option.summary, destination: destination.name)],
                additionalInformationVariants: routes.count > 1 ? ["\(option.formattedDuration) · \(option.formattedDistance)"] : [],
                selectionSummaryVariants: [option.formattedDuration]
            )
            choice.userInfo = NSNumber(value: index)
            return choice
        }
        return CPTrip(origin: MKMapItem(placemark: MKPlacemark(coordinate: origin)), destination: destination,
                      routeChoices: choices)
    }

    /// "via I-4" for the trip preview. Some summaries arrive saying "via" already.
    nonisolated static func previewSummary(_ summary: String, destination: String?) -> String {
        var road = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if road.lowercased().hasPrefix("via ") { road = String(road.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
        guard !road.isEmpty, road != destination else { return "Fastest route" }
        return "via \(road)"
    }

    /// Whole route on screen, until the driver taps back to the car.
    private func toggleOverview() {
        isShowingOverview.toggle()
        configureButtons()
        if isShowingOverview {
            mapViewController.showWholeRoute()
        } else if let location = locationManager.currentLocation {
            follow(location)
        }
    }

    private func refreshSpeedLimit(at location: CLLocation) {
        guard Preferences.showsSpeedLimit() else {
            CarScreen.shared.speedLimit = nil
            return
        }
        if let coordinates = navigation.route?.coordinates {
            // The slice of the route ahead is only built when a prefetch is due.
            speedLimits.prefetch(along: { let ahead = navigation.remainingCoordinates
                                          return ahead.isEmpty ? coordinates : ahead }(),
                                 metresRemaining: navigation.remainingDistance,
                                 geometryRevision: navigation.geometryRevision)
        }
        // Where the car is on the route, not the raw fix: limits are stored along the road's
        // centreline. Only where a trusted fix measured it, though: an untrusted match (the
        // first fix down a missed exit) would renew the old road's limit; the raw fix then.
        // The fix's accuracy, speed and time kept: the speed-limit expiry needs them.
        // Only when this fix itself matched the route (not a held puck or a grace for one
        // outlier): otherwise the fix as it is, and the table is not asked.
        let onRoad = navigation.speedLimitPosition(for: location)
        // Every fix, even while a lookup hangs: an unconfirmed limit comes down on time.
        let trusted = navigation.isFixMeasuredOnRoute
        let mayLookUp = navigation.speedLimitMayLookUp
        speedLimits.confirmFromTable(at: onRoad, onTrustedRoad: trusted)
        // Number and unit together, from one reading, so a km/h value never shows as mph.
        let shown = speedLimits.display
        SpeedLimitService.diag("car fix raw=\(location.coordinate.latitude),\(location.coordinate.longitude) onRoad=\(onRoad.coordinate.latitude),\(onRoad.coordinate.longitude) acc=\(location.horizontalAccuracy) shown=\(shown?.value ?? -1)")
        if let unit = shown?.unit, CarScreen.shared.speedLimitUnit != unit { CarScreen.shared.speedLimitUnit = unit }
        if CarScreen.shared.speedLimit != shown?.value { CarScreen.shared.speedLimit = shown?.value }
        // Every fix: cheap when nothing changed, and the sign never depends on an observation firing.
        mapViewController.refreshSpeedBadge()
        // One live lookup at a time is the service's own rule now (the phone keeps to it too):
        // a call while one runs returns at once.
        limitGeneration += 1
        let generation = limitGeneration
        limitRequest = Task { [weak self] in
            guard let self else { return }
            await self.speedLimits.refreshIfNeeded(at: onRoad, onTrustedRoad: trusted, mayLookUp: mayLookUp)
            guard !Task.isCancelled, self.limitGeneration == generation, self.navigationSession != nil else { return }
            self.applySpeedLimit()
        }
    }

    /// Copies the service's limit to the car's sign.
    private func applySpeedLimit() {
        let limit = speedLimits.display
        if let unit = limit?.unit, CarScreen.shared.speedLimitUnit != unit { CarScreen.shared.speedLimitUnit = unit }
        if CarScreen.shared.speedLimit != limit?.value { CarScreen.shared.speedLimit = limit?.value; mapViewController.refreshSpeedBadge() }
    }

    /// The trip's line as the car's map draws it.
    private var liveRoute: MapboxLiveRoute? {
        let revision = navigation.geometryRevision
        return navigation.route.map {
            MapboxLiveRoute(routeID: $0.id, coordinates: $0.coordinates,
                            // Traffic off in Settings → Map, or switched off from Kova Tower: plain.
                            spans: Preferences.showsTraffic() && RemoteFlags.allows(.trafficColoring)
                                ? $0.congestionSpans.map { .init(start: $0.range.lowerBound, end: $0.range.upperBound - 1, level: $0.level) }
                                : [],
                            geometryRevision: revision)
        }
    }

    private func follow(_ location: CLLocation) {
        mapViewController.follow(location, matchedCourse: navigation.matchedCourse,
                                 heading: locationManager.currentHeading,
                                 route: liveRoute, matched: navigation.matchedCoordinate,
                                 path: Self.pathAhead(navigation),
                                 followsCamera: !isShowingOverview,
                                 distanceToTurn: navigation.distanceToNextManeuver,
                                 vehicle: navigation.isActive ? navigation.vehicle : nil)
    }

    /// The next 64 points of the route, without copying the rest of it first.
    static func pathAhead(_ navigation: NavigationViewModel) -> [CLLocationCoordinate2D] {
        // From two points behind the car, so the corner it is in is rounded exactly as the drawn
        // line rounds it (rounding leaves the first and last corners of what it is given
        // square), and the dot and the line follow one shape through a bend or a roundabout.
        let path = navigation.pathAhead(limit: 66, behind: 2)
        return path.isEmpty ? [] : RoundedPathCache.rounded(path)
    }

    /// Called when the car disconnects.
    func tearDown() {
        limitRequest?.cancel()
        limitRequest = nil
        // The location stream never ends on its own, and it held this controller: left running,
        // the controller outlived the car and restarted the map's glide on the next fix.
        trackingTask?.cancel()
        trackingTask = nil
        locationManager.stop()
        isTornDown = true
        handoffWait?.cancel()
        dashboardWait?.cancel()
        if let dashboardObserver { NotificationCenter.default.removeObserver(dashboardObserver) }
        if let flagObserver { NotificationCenter.default.removeObserver(flagObserver) }
        flagObserver = nil
        if let scopeObserver { NotificationCenter.default.removeObserver(scopeObserver) }
        scopeObserver = nil
        if let gateObserver { NotificationCenter.default.removeObserver(gateObserver) }
        gateObserver = nil
        presentedCameraBanner = nil
        previewAsk += 1
        CarScreen.shared.speedLimit = nil
        // Not mid-trip: the mute state is the trip's, and the phone carries on speaking it.
        if !navigation.isActive {
            CarScreen.shared.isVoiceMuted = UserDefaults.standard.bool(forKey: Preferences.voiceMutedKey)
        }
        // Hand the shared trip's callbacks back, so the next car to connect installs its own.
        // Left in place, a reconnected car's mute button muted a voice nothing was using.
        // Only if they are still the car's. Opened after the car connected, the phone's screen
        // replaces them with its own, and clearing those left the phone with no voice and no
        // rerouting for the rest of the trip.
        if ownsVoice, navigation.voiceOwner == ownerToken {
            navigation.onAnnouncement = nil; navigation.onAlert = nil
            navigation.voiceOwner = nil
        }
        navigation.rerouter.failureHandlers[ownerToken] = nil
        navigation.estimateHandlers[ownerToken] = nil
        speedLimits.onExpire = nil
        CameraAlertCenter.shared.onNewAlert[ownerToken] = nil
        CameraAlertCenter.shared.onWarningChange[ownerToken] = nil
        arrivalTask?.cancel()
        search.cancel()
    }

    /// Directions the way the phone asks for them: the same service, the driver's toll and
    /// highway settings. The car asked Apple directly with no settings, so a reroute or an
    /// added stop made from the car could take a toll road the driver had switched off.
    private func carRoutes(from origin: CLLocationCoordinate2D, to destination: MKMapItem,
                           stops: [MKMapItem] = []) async throws -> [RouteOption] {
        let defaults = UserDefaults.standard
        return try await DrivingRoutesService().routes(
            from: origin, to: destination, stops: stops,
            avoidTolls: defaults.bool(forKey: Preferences.avoidTollsKey),
            avoidHighways: defaults.bool(forKey: Preferences.avoidHighwaysKey),
            avoidFerries: false, departureDate: nil, arrivalDate: nil, avoiding: [])
    }

    func updateSafeArea(_ insets: UIEdgeInsets) {
        mapViewController.applySafeArea(insets)
    }

    private func recenter() {
        guard let location = locationManager.currentLocation else { return }
        if navigationSession != nil {
            follow(location)
        } else {
            mapViewController.center(on: location)
        }
    }

    // MARK: - Location

    private func startTrackingLocation() async {
        await locationManager.startUpdating { [weak self] location in
            Task { @MainActor in self?.handle(location) }
        }
    }

    private var routeDrawnAt = Date.distantPast
    nonisolated static let routeRedrawSeconds: TimeInterval = 3
    nonisolated static func shouldRedrawRoute(sinceLast seconds: TimeInterval) -> Bool { seconds >= routeRedrawSeconds }

    private func handle(_ location: CLLocation) {
        // A fix already on its way when the car disconnected.
        guard !isTornDown else { return }
        guard navigationSession != nil, navigation.isActive else {
            // Before a trip starts, the first fix is what puts the car on the map at all.
            if navigationSession == nil, activeTrip == nil { mapViewController.center(on: location) }
            return
        }
        // The phone's screen may feed the same fix; the shared trip takes each fix once.
        // A fix the trip refused (a jump, a stale one) goes no further: the map, the speed limit
        // and the camera warnings would otherwise follow the glitch.
        guard navigation.update(with: location) != .refused else { return }
        follow(location)
        refreshSpeedLimit(at: location)
        // The phone's screen may feed the same fix; the centre judges each fix once.
        CameraAlertCenter.shared.update(with: location)
        refreshLanes(course: location.course >= 0 ? location.course : nil)
        // The line was sent to the map again on every fix: on a 40 mile trip, thousands of
        // points a second for a cut that moves a few metres. Every few seconds is enough; the
        // stretch just driven sits under the car at the bottom of the screen.
        if Self.shouldRedrawRoute(sinceLast: Date().timeIntervalSince(routeDrawnAt)) {
            routeDrawnAt = Date()
            mapViewController.draw(route: navigation.remainingCoordinates)
        }
        refreshGuidance()
    }

    /// Looks up the lanes for the junction ahead and puts them under the turn card once it is
    /// close (400 m), as Google's and Apple's car maps do. Off again past the junction.
    private func refreshLanes(course: CLLocationDirection?) {
        // The shared service reads the trip itself, in one go, so a reroute in between cannot
        // pair this junction with another route's index; off the route it shows nothing.
        // The latch may have changed with this fix, before any answer.
        laneGuidance.updateVisibility(for: navigation)
        applyLanes()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.laneGuidance.refresh(for: self.navigation, course: course)
            self.applyLanes()
        }
    }

    /// The lane row, as Apple documents it: a second card under the turn, symbol only, its
    /// symbol the lane arrows. It takes the place of "Then" while it shows; the turn card itself
    /// is left alone, so its distance keeps counting down.
    private func applyLanes() {
        // Not over the "Arrived" card, which is up for its own ten seconds.
        guard !isTornDown, arrivalTask == nil, let session = navigationSession, navigation.isActive,
              let base = maneuvers[navigation.currentStepIndex] else { return }
        let step = navigation.currentStepIndex
        // On within 400 m (800 m at highway speed), off only past 850 m, latched in the shared
        // service so the phone's row and this one come and go together.
        let metres = navigation.distanceToNextManeuver ?? .infinity
        let lanes = laneGuidance.visibleLanes(forTrip: navigation.route?.id, step: step + 1)
        let signature = lanes == nil ? "" : laneGuidance.signature
        guard shownLanes?.step != step || shownLanes?.signature != signature else { return }
        // Drawn only when the lanes change, not on every fix.
        let image = lanes.flatMap { CarLaneStrip.image(for: $0) }
        shownLanes = (step, signature)
        // The same lanes as data, for the instrument cluster and head-up display. The car
        // screen itself still shows the image row: CarPlay draws lane guidance only as metadata.
        // Linked to its turn card as the SDK requires. The link is unowned and can't be cleared,
        // so every guidance linked this trip is held in `linkedGuidances` until the cards go.
        let guidance = image == nil ? nil : lanes.flatMap { CarLaneStrip.guidance(for: $0) }
        if let guidance {
            session.add([guidance])
            linkedGuidances.append(guidance)
            base.linkedLaneGuidance = guidance
        }
        session.currentLaneGuidance = guidance
        let wanted: [CPManeuver]
        if let image {
            let row = CPManeuver()
            row.symbolImage = image
            row.instructionVariants = []
            laneRow = row
            session.add([row])
            wanted = [base, row]
        } else {
            laneRow = nil
            wanted = [base, shownThen ? maneuvers[step + 1] : nil].compactMap { $0 }
        }
        // Only if it changes: the same cards sent again can re-animate them.
        if session.upcomingManeuvers.map(ObjectIdentifier.init) != wanted.map(ObjectIdentifier.init) {
            session.upcomingManeuvers = wanted
            // The turn card's live distance at once, not its full step length until the next fix.
            let seconds = stepSeconds(metres: metres.isFinite ? metres : navigation.remainingDistance)
            let live = metres.isFinite ? metres : navigation.remainingDistance
            session.updateEstimates(CPTravelEstimates(distanceRemaining: CarPlayDistance.measurement(metres: live),
                                                      timeRemaining: seconds), for: base)
            shownStepEstimate = Self.shownEstimate(metres: live, seconds: seconds)
        }
    }

    // MARK: - Destination lists

    /// The account on the phone changed. An open Favorites or Recents list (and a preview
    /// started from one) belongs to the outgoing account: close it, so no row of theirs can be
    /// tapped, and rebuild the map's buttons (Home is the new account's, or none). A trip
    /// being driven is the phone's to end.
    private func accountChanged() {
        guard !isTornDown else { return }
        // Queued for the outgoing account: a Dashboard tap still waiting, and a place browsed
        // on the phone that the car hasn't shown yet.
        CarDashboardShortcut.cancel()
        handoffWait?.cancel()
        handoffWait = nil
        if let latest = CarHandoff.shared.latest { handledHandoff = max(handledHandoff, latest.sequence) }
        dashboardWait?.cancel()
        // Lists close even mid-drive: the map (and the trip on it) is the root, and stays.
        if interfaceController.templates.count > 1 {
            interfaceController.popToRootTemplate(animated: false, completion: CarPlayTemplateResult.logged("pop on account change"))
        }
        guard navigationSession == nil else { return }
        cancelPreview()
    }

    private func presentFavorites() {
        dashboardWait?.cancel()   // the driver chose something else
        // Rows answer only while the same account's places are on show (see `accountChanged`).
        let owner = CarListOwner(scope: favorites.scope)
        let items = favorites.orderedFavorites.map { favorite -> CPListItem in
            let item = CPListItem(text: favorite.displayTitle, detailText: favorite.subtitle)
            if let role = favorite.role {
                item.setImage(UIImage(systemName: role.symbol))
                item.setText("\(role.title) · \(favorite.displayTitle)")
            }
            item.handler = { [weak self] _, completion in
                if let self, owner.isCurrent(scope: self.favorites.scope) { self.previewTrip(to: favorite.coordinate, named: favorite.displayTitle) }
                completion()
            }
            return item
        }
        push(list: items, title: "Favorites", emptyMessage: "No favorites yet")
    }

    private func presentRecents() {
        dashboardWait?.cancel()   // the driver chose something else
        let owner = CarListOwner(scope: recents.scope)
        let items = recents.recents.map { recent -> CPListItem in
            let item = CPListItem(text: recent.title, detailText: recent.subtitle)
            item.handler = { [weak self] _, completion in
                if let self, owner.isCurrent(scope: self.recents.scope) { self.previewTrip(to: recent.coordinate, named: recent.title) }
                completion()
            }
            return item
        }
        push(list: items, title: "Recents", emptyMessage: "No recent searches yet")
    }

    // MARK: - Add Stop

    /// Gas, food and the rest on the road ahead, picked from the car. The same search the
    /// phone's Add Stop runs, as two lists: the kind of place, then the places.
    private func presentStopCategories() {
        let items = SearchAlongRouteViewModel.Category.allCases.map { category -> CPListItem in
            let item = CPListItem(text: category.label, detailText: nil, image: UIImage(systemName: category.symbol))
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    await self?.presentStops(of: category)
                    completion()
                }
            }
            return item
        }
        push(list: items, title: "Add Stop", emptyMessage: "Nothing to add")
    }

    /// Which Add Stop search is the latest: a second category tapped while the first was still
    /// loading had that one's empty answer open in front of its own.
    private var stopSearch = 0

    private func presentStops(of category: SearchAlongRouteViewModel.Category) async {
        // The search takes seconds. By then the trip may have ended, another begun, or the driver
        // gone back to the map: its results are for the trip and the list it was asked from.
        let trip = navigation.tripGeneration
        let askedFrom = interfaceController.topTemplate
        stopSearch += 1
        let search = stopSearch
        let found = await alongRoute.search(category, along: navigation.remainingCoordinates)
        guard search == stopSearch, isStillOn(trip: trip), interfaceController.topTemplate === askedFrom else { return }
        let items = found.prefix(12).map { result -> CPListItem in
            var detail = AlongRoute.text(for: result.position)
            if let rating = result.place.rating { detail += String(format: " · %.1f★", rating) }
            let item = CPListItem(text: result.place.displayName?.text ?? category.label, detailText: detail,
                                  image: UIImage(systemName: category.symbol))
            item.handler = { [weak self] _, completion in
                if let self, self.isStillOn(trip: trip), let coordinate = result.place.coordinate { self.addStop(at: coordinate) }
                completion()
            }
            return item
        }
        push(list: Array(items), title: category.label, emptyMessage: "No \(category.label.lowercased()) found ahead")
    }

    private func isStillOn(trip generation: Int) -> Bool {
        !isTornDown && navigation.isActive && navigation.tripGeneration == generation
    }

    /// Adds the stop to the shared trip, which routes through it (or takes it off again and
    /// says so if it cannot).
    private func addStop(at coordinate: CLLocationCoordinate2D) {
        navigation.addStop(coordinate)
        interfaceController.popToRootTemplate(animated: true, completion: CarPlayTemplateResult.logged("pop after stop"))
    }

    private func push(list items: [CPListItem], title: String, emptyMessage: String) {
        let template = CPListTemplate(title: title, sections: [CPListSection(items: items)])
        // Says the list is empty rather than pushing a blank screen the driver has to interpret.
        template.emptyViewTitleVariants = [emptyMessage]
        template.emptyViewSubtitleVariants = ["Add one on your iPhone."]
        interfaceController.pushTemplate(template, animated: true, completion: CarPlayTemplateResult.logged("push list"))
    }

    private func presentSearch() {
        dashboardWait?.cancel()   // the driver chose something else
        let template = CPSearchTemplate()
        template.delegate = self
        interfaceController.pushTemplate(template, animated: true, completion: CarPlayTemplateResult.logged("push search"))
    }

    // MARK: - Trip preview

    private func previewTrip(to coordinate: CLLocationCoordinate2D, named name: String) {
        let destination = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        destination.name = name
        previewTrip(to: destination)
    }

    private func previewTrip(to destination: MKMapItem) {
        guard let origin = locationManager.currentLocation?.coordinate else {
            presentAlert("Waiting for your location.")
            return
        }
        // The newest ask is the only one answered. A slow answer to an earlier tap, or to one
        // since cancelled, used to put its preview (or its alert) up anyway.
        previewAsk += 1
        let ask = previewAsk
        Task {
            do {
                let routes = try await carRoutes(from: origin, to: destination)
                guard ask == previewAsk else { return }
                guard let route = routes.first else {
                    presentAlert("No route to \(destination.name ?? "there").")
                    return
                }
                showPreview(of: route, to: destination, from: origin, alternatives: Array(routes.prefix(3)))
            } catch {
                guard ask == previewAsk else { return }
                presentAlert("Couldn't get directions right now.")
            }
        }
    }

    /// Takes a trip preview off the car's screen: the card, the blue line and the grey ones.
    private func cancelPreview() {
        guard !isTornDown, navigationSession == nil else { return }
        previewAsk += 1
        mapTemplate.hideTripPreviews()
        mapViewController.previewCardWidth = 0
        pendingRoute = nil
        pendingRoutes = []
        pendingDestination = nil
        activeTrip = nil
        mapViewController.draw(route: [])
        if let location = locationManager.currentLocation { mapViewController.center(on: location) }
        configureButtons()
    }

    private func showPreview(of route: RouteOption, to destination: MKMapItem, from origin: CLLocationCoordinate2D,
                             alternatives: [RouteOption] = []) {
        // Directions asked for before a trip began can come back after it has (started from the
        // phone meanwhile): a preview then would replace the trip being driven.
        guard !isTornDown else { return }
        if navigationSession != nil {
            // An arrival card still on show is not a trip being driven: a place picked in its ten
            // seconds closes it and gets its preview. Any other session is a live trip.
            // Asked of the card, not of where the car is: a driver who rolls on into the car park
            // is no longer "at" the destination, and the pick was dropped without a word.
            guard arrivalTask != nil || !navigation.isActive else { return }
            arrivalTask?.cancel()
            arrivalTask = nil
            navigationSession?.finishTrip()
            // The preview sets the buttons and the camera itself; done twice, both jumped.
            endNavigation(forPreview: true)
        }
        pendingRoute = route
        pendingRoutes = alternatives.isEmpty ? [route] : alternatives
        pendingDestination = destination

        let trip = makeTrip(for: route, from: origin, to: destination, alternatives: pendingRoutes)
        activeTrip = trip

        // The preview is drawn on the map, so the list or search it was chosen from has to come
        // off first. Left stacked on top, the row stayed highlighted and nothing else happened:
        // the preview and its Go button were underneath, where only Back would find them.
        if interfaceController.templates.count > 1 {
            interfaceController.popToRootTemplate(animated: true, completion: CarPlayTemplateResult.logged("pop to preview"))
        }

        // The card covers the left of the map; frame the route in what is left beside it.
        mapViewController.previewCardWidth = mapViewController.view.bounds.width * 0.45
        mapViewController.draw(route: route.coordinates, others: otherPendingRoutes)
        mapViewController.showWholeRoute()

        let text = CPTripPreviewTextConfiguration(
            startButtonTitle: "Go",
            additionalRoutesButtonTitle: pendingRoutes.count > 1 ? "More Routes" : nil,
            overviewButtonTitle: "Overview"
        )
        mapTemplate.showTripPreviews([trip], textConfiguration: text)
        configureButtons()
        // Without these the card is a name over an empty box: the time and distance the car
        // shows on it come from here, not from the route choice's text.
        mapTemplate.updateEstimates(
            CPTravelEstimates(distanceRemaining: CarPlayDistance.measurement(metres: route.distanceMeters),
                              timeRemaining: route.travelTime),
            for: trip)
    }

    /// Toll alerts stay up for six seconds or until the warning ends.
    private func showCameraBanner(_ alert: SpeedCameraAlert) {
        Self.showCameraBanner(alert, center: .shared, mapTemplate: mapTemplate, isNavigating: { [weak self] in
            guard let self else { return false }
            return !self.isTornDown && self.navigationSession != nil
        }, didPresent: { [weak self] banner in
            self?.presentedCameraBanner = (banner, alert.camera.type)
        })
    }

    static func showCameraBanner(_ alert: SpeedCameraAlert, center: CameraAlertCenter, mapTemplate: CPMapTemplate,
                                 isNavigating: @escaping @MainActor () -> Bool,
                                 didPresent: @escaping @MainActor (CPNavigationAlert) -> Void) {
        let type = alert.camera.type
        guard type.isToll, isNavigating(), NavigationAlert.camera(type).isAllowed else { return }
        guard let text = center.bannerText else { return }
        let banner = CPNavigationAlert(
            titleVariants: [text.title],
            subtitleVariants: [text.subtitle],
            image: UIImage(systemName: alert.camera.type.symbol),
            primaryAction: CPAlertAction(title: "OK", style: .cancel) { _ in },
            secondaryAction: nil,
            duration: 6
        )
        // A banner already up goes first; the new one is presented only once it has gone, or
        // CarPlay may refuse to show two at once.
        let present: @MainActor @Sendable () -> Void = {
            // The country or Tower switch may have changed during the dismissal.
            guard isNavigating(),
                  NavigationAlert.camera(type).isAllowed,
                  let text = center.bannerText else { return }
            // The car drove on during the dismissal.
            banner.updateTitleVariants([text.title], subtitleVariants: [text.subtitle])
            mapTemplate.present(navigationAlert: banner, animated: true)
            didPresent(banner)
        }
        if mapTemplate.currentNavigationAlert != nil {
            mapTemplate.dismissNavigationAlert(animated: false, completion: CarPlayTemplateResult.afterDismiss(present))
        } else {
            present()
        }
    }

    private func refreshCameraBanner() {
        guard !isTornDown else { return }
        let center = CameraAlertCenter.shared
        mapViewController.showCameraPin(navigationSession == nil ? nil : center.enforcementPin)
        guard let shown = presentedCameraBanner else { return }
        if let text = CameraAlertCenter.shared.bannerText {
            guard mapTemplate.currentNavigationAlert === shown.banner else { return }
            shown.banner.updateTitleVariants([text.title], subtitleVariants: [text.subtitle])
        } else {
            dismissCameraBanner(shown.banner)
        }
    }

    private func dismissCameraBannerIfDisallowed() {
        guard !isTornDown, let shown = presentedCameraBanner,
              !NavigationAlert.camera(shown.type).isAllowed else { return }
        dismissCameraBanner(shown.banner)
    }

    private func dismissCameraBanner(_ banner: CPNavigationAlert) {
        presentedCameraBanner = nil
        guard mapTemplate.currentNavigationAlert === banner else { return }
        mapTemplate.dismissNavigationAlert(animated: false, completion: CarPlayTemplateResult.afterDismiss())
    }

    private func presentAlert(_ message: String) {
        guard !isTornDown else { return }
        let alert = CPAlertTemplate(
            titleVariants: [message],
            actions: [CPAlertAction(title: "OK", style: .default) { [weak self] _ in
                self?.interfaceController.dismissTemplate(animated: true, completion: CarPlayTemplateResult.logged("dismiss alert"))
            }]
        )
        interfaceController.presentTemplate(alert, animated: true, completion: CarPlayTemplateResult.logged("present alert"))
    }

    // MARK: - Guidance

    /// Keeps fixes coming with the phone locked, for a trip the car started. The phone's screen
    /// asks for this when it starts a trip; opened from the car with the phone in a pocket,
    /// nothing did.
    private func setTripTracking(_ on: Bool) {
        if on { locationManager.requestAlwaysPermission() }
        locationManager.setBackgroundUpdatesEnabled(on)
        locationManager.setProfile(on ? .driving : .navigating)
    }

    private func beginNavigation(with trip: CPTrip) {
        guard let route = pendingRoute, let destination = pendingDestination else { return }
        // Tower can switch the car screen off while it is connected; checked again per trip.
        guard RemoteFlags.allows(.carPlay) else {
            cancelPreview()
            presentAlert(CarPlayUnavailableViewController.message)
            return
        }
        mapTemplate.hideTripPreviews()
        mapViewController.previewCardWidth = 0

        // A trip still on show (its arrival card, say) is closed first: started over it, the new
        // trip had no turn card until the old arrival timed out.
        arrivalTask?.cancel()
        arrivalTask = nil
        shownThen = false
        navigationSession?.finishTrip()
        // The session is set before the shared trip starts, so the trip watcher sees a car that
        // already has it and doesn't adopt it a second time.
        // The last trip's cards went with its session: its lane guidance can go now.
        linkedGuidances = []
        navigationSession = mapTemplate.startNavigationSession(for: trip)
        // The other previewed routes are done with; only the chosen one is driven.
        pendingRoutes = []
        previewAsk += 1
        setTripTracking(true)
        isShowingOverview = false
        maneuvers = [:]
        shownRouteID = route.id
        navigation.isWalking = false
        navigation.start(
            route: route,
            destinationName: destination.name ?? "Destination",
            destinationCoordinate: destination.placemark.coordinate,
            origin: .carPlay
        )
        // A new generation, perhaps over a trip still gliding: its dot, zoom and turn hold are
        // not carried into this one.
        mapViewController.beginTrip()
        // The shared start set the trip's one mute from Settings' Voice Guidance; the car's
        // voice takes it from there.
        voice.adoptTripMute()
        // Drawn after the start, so the speaker button shows this trip's mute from the outset.
        configureButtons()
        sessionTrip = navigation.tripGeneration
        shownStepIndex = nil; shownTripEstimate = nil; shownStepEstimate = nil
        mapViewController.draw(route: route.coordinates)
        if let location = locationManager.currentLocation { follow(location) }
        refreshGuidance()
    }

    private var shownTripEstimate: String?
    private var shownStepEstimate: String?

    /// What a pair of estimates comes out as on the car screen, near enough: distance to 10 m
    /// under a kilometre and a tenth of a mile or so beyond, time to the minute.
    nonisolated static func shownEstimate(metres: Double, seconds: TimeInterval) -> String {
        let step = metres < 1_000 ? 10.0 : 100.0
        return "\(Int((max(metres, 0) / step).rounded()) * Int(step))|\(Int((max(seconds, 0) / 60).rounded()))"
    }

    private func refreshGuidance() {
        guard let session = navigationSession, let trip = activeTrip else { return }

        // Each update is a message to the car. Sent on every fix they were two a second for
        // numbers that change on screen every few seconds; send one only when a shown number moves.
        let tripShown = Self.shownEstimate(metres: navigation.remainingDistance, seconds: navigation.remainingTime)
        if tripShown != shownTripEstimate {
            shownTripEstimate = tripShown
            let estimates = CPTravelEstimates(
                distanceRemaining: CarPlayDistance.measurement(metres: navigation.remainingDistance),
                timeRemaining: navigation.remainingTime
            )
            mapTemplate.update(estimates, for: trip, with: .default)
        }

        guard arrivalTask == nil else { return }

        // Only rebuild the maneuver card when the step actually changes — otherwise every GPS fix
        // replaces the card and CarPlay re-animates it.
        let metres = navigation.distanceToNextManeuver ?? navigation.remainingDistance
        // With the turn after this one close behind it, both go up and CarPlay draws its "Then".
        // Close behind means the road between the two turns is short (a step's length is the
        // road up to its turn), not that this turn is near: that advertised a turn ten
        // kilometres on. On below 300 m of approach and off above 400, so it does not flicker.
        registerManeuvers(with: session)
        let nextIndex = navigation.currentStepIndex + 1
        let spacing = navigation.route.flatMap { $0.steps.indices.contains(nextIndex) ? $0.steps[nextIndex].distanceMeters : nil }
        let showsThen = maneuvers[nextIndex] != nil
            && CarPlayTripSync.showsThen(metresToTurn: metres, metresBetweenTurns: spacing, isShowing: shownThen)
        if shownStepIndex != navigation.currentStepIndex || showsThen != shownThen {
            let stepChanged = shownStepIndex != navigation.currentStepIndex
            shownStepIndex = navigation.currentStepIndex
            shownThen = showsThen
            // The cards are set again either way, and start from their first estimate.
            shownStepEstimate = nil
            registerManeuvers(with: session)
            if stepChanged {
                // A new turn: its own cards, then its lanes if it has any.
                laneRow = nil
                shownLanes = nil
                if let card = maneuvers[navigation.currentStepIndex] {
                    session.upcomingManeuvers = showsThen ? [card, maneuvers[navigation.currentStepIndex + 1]].compactMap { $0 } : [card]
                }
                applyLanes()
            } else if laneRow == nil, let card = maneuvers[navigation.currentStepIndex] {
                // Only "Then" changed. Under a lane row nothing changes on screen; otherwise
                // the second card comes or goes.
                session.upcomingManeuvers = showsThen ? [card, maneuvers[navigation.currentStepIndex + 1]].compactMap { $0 } : [card]
            }
            // The road being driven, as Apple's car map names it under the car: the one the
            // last turn was onto.
            if stepChanged {
                let previous = navigation.currentStepIndex - 1
                if let route = navigation.route, route.steps.indices.contains(previous) {
                    // The road the last turn was onto, or none if that turn named no road
                    // ("Take exit 12"): not the name of the road before it.
                    let road = RoadName.turnedOnto(route.steps[previous].instruction)
                    session.currentRoadNameVariants = road.map { [$0, Self.shortened($0)] } ?? []
                } else if roadNameTrip != navigation.tripGeneration || navigation.rerouter.lastApplied == .offRoute {
                    // A new trip, or a new route after leaving the old one: the car is on a
                    // different road. Its name if the first step gives one ("Head north on
                    // Main St"), else none. A route changed for an added stop starts at its
                    // first step too, but on the same road: the name stays.
                    let road = navigation.route?.steps.first.flatMap { RoadName.headedOn($0.instruction) }
                    session.currentRoadNameVariants = road.map { [$0, Self.shortened($0)] } ?? []
                }
                roadNameTrip = navigation.tripGeneration
            }
        }

        // On the last step there's no "next maneuver" to measure to, so the card counts down the
        // distance to the destination itself rather than showing nothing.
        if let maneuver = session.upcomingManeuvers.first {
            let seconds = stepSeconds(metres: metres)
            let stepShown = Self.shownEstimate(metres: metres, seconds: seconds)
            if stepShown != shownStepEstimate {
                shownStepEstimate = stepShown
                session.updateEstimates(
                    CPTravelEstimates(distanceRemaining: CarPlayDistance.measurement(metres: metres), timeRemaining: seconds),
                    for: maneuver
                )
            }
        }

        if navigation.hasArrived { showArrival(in: session) }
    }

    /// Arrived: say so on the card and leave it up for ten seconds, as Apple's and Google's do.
    /// The trip used to end the instant the car was within 30 m, and the screen went back to
    /// a bare map before the driver had seen where the place was.
    private func showArrival(in session: CPNavigationSession) {
        session.currentLaneGuidance = nil
        let name = navigation.destinationName.isEmpty ? "your destination" : navigation.destinationName
        let card = CPManeuver()
        card.instructionVariants = ["Arrived at \(name)", "Arrived"]
        card.dashboardInstructionVariants = card.instructionVariants
        card.notificationInstructionVariants = card.instructionVariants
        card.symbolImage = UIImage(systemName: "flag.checkered", withConfiguration: UIImage.SymbolConfiguration(weight: .bold))?
            .withTintColor(.white, renderingMode: .alwaysOriginal)
        session.add([card])
        session.upcomingManeuvers = [card]
        // For this trip only. A new trip started inside the ten seconds was left with no turn
        // card and then ended when the timer ran out.
        let tripArrived = navigation.tripGeneration
        arrivalGeneration = tripArrived
        arrivalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, !self.isTornDown else { return }
            self.arrivalTask = nil
            guard self.navigationSession != nil, self.navigation.tripGeneration == tripArrived else { return }
            self.navigationSession?.finishTrip()
            self.endNavigation()
        }
    }

    /// Builds and registers every step's card for the route on screen, once per route.
    private func registerManeuvers(with session: CPNavigationSession) {
        guard maneuvers.isEmpty, let route = navigation.route, !route.steps.isEmpty else { return }
        var built: [CPManeuver] = []
        for (index, step) in route.steps.enumerated() {
            let next = route.steps.indices.contains(index + 1) ? route.steps[index + 1] : nil
            let card = maneuver(for: step, following: next)
            maneuvers[index] = card
            built.append(card)
        }
        session.add(built)
    }

    private func maneuver(for step: RouteStep, following next: RouteStep?) -> CPManeuver {
        let maneuver = CPManeuver()
        maneuver.instructionVariants = Self.instructionVariants(step: step.instruction, next: next?.instruction)
        // Heavy and white, to read at a glance on the dark card.
        let weight = UIImage.SymbolConfiguration(weight: .bold)
        if let symbol = UIImage(systemName: step.maneuverIcon, withConfiguration: weight) {
            maneuver.symbolImage = symbol.withTintColor(.white, renderingMode: .alwaysOriginal)
        }
        // The instrument cluster and the banner shown over other apps take their own text.
        maneuver.dashboardInstructionVariants = maneuver.instructionVariants
        maneuver.notificationInstructionVariants = maneuver.instructionVariants
        maneuver.initialTravelEstimates = CPTravelEstimates(
            distanceRemaining: CarPlayDistance.measurement(metres: step.distanceMeters),
            timeRemaining: stepSeconds(metres: step.distanceMeters)
        )
        return maneuver
    }

    /// The time to the next turn, at the trip's own pace. The card showed the whole trip's time
    /// beside the distance to the turn.
    private func stepSeconds(metres: Double) -> TimeInterval {
        guard navigation.remainingDistance > 1 else { return 0 }
        return max(0, metres / navigation.remainingDistance * navigation.remainingTime)
    }

    /// Ends the trip from the car: the shared trip stops, so the phone's screen ends with it.
    private func endNavigation(forPreview: Bool = false) {
        Self.endNavigation(navigation, at: locationManager.currentLocation, forPreview: forPreview) {
            clearTrip(forPreview: forPreview, endingTrip: true)
        }
        // Shared with the phone: reset only when the trip itself ends.
        laneGuidance.reset()
        CameraAlertCenter.shared.clear()
        NavigationNotificationService.shared.clear()
    }

    /// Capture while the shared trip still owns its destination. CarPlay's templates
    /// also need the active trip during teardown, before the phone sees the end.
    static func endNavigation(_ navigation: NavigationViewModel, at location: CLLocation?,
                              forPreview: Bool, clearTrip: () -> Void) {
        navigation.finishParking(at: location, replacingTrip: forPreview)
        clearTrip()
        navigation.end()
    }

    /// Puts the car screen back to the plain map. Leaves the shared trip alone.
    /// `forPreview`: a trip preview is about to take the screen, with its own buttons and
    /// framing, so neither is set here first.
    /// `endingTrip`: the car is ending the shared trip itself, so it is still active here but
    /// its mute is done with.
    private func clearTrip(forPreview: Bool = false, endingTrip: Bool = false) {
        maneuvers = [:]
        // The lane service and the camera warnings are shared with the phone: only the car's
        // own row and banner go here; they are reset when the trip ends.
        shownLanes = nil
        laneRow = nil
        navigationSession?.currentLaneGuidance = nil
        if !navigation.isActive {
            laneGuidance.reset()
            CameraAlertCenter.shared.clear()
            NavigationNotificationService.shared.clear()
        }
        if mapTemplate.currentNavigationAlert != nil { mapTemplate.dismissNavigationAlert(animated: false, completion: CarPlayTemplateResult.afterDismiss()) }
        navigationSession = nil
        setTripTracking(false)
        activeTrip = nil
        pendingRoute = nil
        pendingRoutes = []
        pendingDestination = nil
        shownStepIndex = nil; shownTripEstimate = nil; shownStepEstimate = nil
        shownRouteID = nil
        speedLimits.reset()
        CarScreen.shared.speedLimit = nil
        arrivalTask?.cancel()
        arrivalTask = nil
        shownThen = false
        limitRequest?.cancel()
        limitRequest = nil
        isShowingOverview = false
        // The speaker button mutes one trip; the next starts from the setting again. A trip the
        // phone has already started in its place keeps its own mute (set at its start, perhaps
        // tapped since): only with no trip running does the setting come back here.
        if navigation.isActive, !endingTrip {
            voice.adoptTripMute()
        } else {
            CarScreen.shared.isVoiceMuted = UserDefaults.standard.bool(forKey: Preferences.voiceMutedKey)
            voice.resetToPreference()
        }
        mapViewController.clearRoute()
        guard !forPreview else { return }
        configureButtons()
        if let location = locationManager.currentLocation { mapViewController.center(on: location) }
    }
}

// MARK: - CPMapTemplateDelegate

extension CarPlayController: CPMapTemplateDelegate {
    /// Opts in to sharing the trip's maneuvers and lane guidance with the car's instrument
    /// cluster and head-up display, where the car supports it.
    nonisolated func mapTemplateShouldProvideNavigationMetadata(_ mapTemplate: CPMapTemplate) -> Bool { true }

    /// Lane rows show as their arrows alone, full width, under the turn card.
    nonisolated func mapTemplate(_ mapTemplate: CPMapTemplate, displayStyleFor maneuver: CPManeuver) -> CPManeuverDisplayStyle {
        let id = ObjectIdentifier(maneuver)
        return laneRowID.withLock { $0 == id ? .symbolOnly : [] }
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, startedTrip trip: CPTrip, using routeChoice: CPRouteChoice) {
        choose(routeChoice)
        beginNavigation(with: trip)
    }

    func mapTemplate(_ mapTemplate: CPMapTemplate, selectedPreviewFor trip: CPTrip, using routeChoice: CPRouteChoice) {
        // The route picked in the list is the one drawn, and its time and distance the ones shown.
        choose(routeChoice)
        if let route = pendingRoute {
            mapViewController.draw(route: route.coordinates, others: otherPendingRoutes)
            mapTemplate.updateEstimates(
                CPTravelEstimates(distanceRemaining: CarPlayDistance.measurement(metres: route.distanceMeters),
                                  timeRemaining: route.travelTime),
                for: trip)
        }
        mapViewController.showWholeRoute()
    }

    /// The previewed routes that are not the chosen one.
    private var otherPendingRoutes: [[CLLocationCoordinate2D]] {
        pendingRoutes.filter { $0.id != pendingRoute?.id }.map(\.coordinates)
    }

    /// Makes the route behind a preview choice the one that will be driven.
    private func choose(_ routeChoice: CPRouteChoice) {
        guard let index = (routeChoice.userInfo as? NSNumber)?.intValue, pendingRoutes.indices.contains(index) else { return }
        pendingRoute = pendingRoutes[index]
    }

    func mapTemplateDidCancelNavigation(_ mapTemplate: CPMapTemplate) {
        previewAsk += 1
        navigationSession?.cancelTrip()
        endNavigation()
    }
}

// MARK: - CPSearchTemplateDelegate

extension CarPlayController: CPSearchTemplateDelegate {
    func searchTemplate(
        _ searchTemplate: CPSearchTemplate,
        updatedSearchText searchText: String,
        completionHandler: @escaping ([CPListItem]) -> Void
    ) {
        guard !isTornDown else { return completionHandler([]) }
        search.update(text: searchText, completion: completionHandler)
    }

    func searchTemplate(
        _ searchTemplate: CPSearchTemplate,
        selectedResult item: CPListItem,
        completionHandler: @escaping () -> Void
    ) {
        // Answered first and once, whatever happens next.
        completionHandler()
        let match = search.place(for: item)
        // Any search still out is answered and dropped: the search screen is going.
        search.cancel()
        guard let match, !isTornDown else { return }
        recents.add(SearchResult(mapItem: match))
        // The preview pops the search off itself once its route is in. Build 82 popped here
        // too, from a main-actor closure CarPlay may call off the main thread.
        previewTrip(to: match)
    }

    /// The keyboard's Search key: the first result, if there is one, as Apple's car map does.
    func searchTemplateSearchButtonPressed(_ searchTemplate: CPSearchTemplate) {
        guard !isTornDown, let first = search.results.first else { return }
        search.cancel()
        recents.add(SearchResult(mapItem: first))
        previewTrip(to: first)
    }
}

extension CarPlayController {
    /// What the guidance card says. The arrow already says which way, so the card names the
    /// road and nothing else ("CR-474"), as Apple's does; a step that names no road keeps its
    /// whole sentence. Apple requires at least one non-empty line, and MapKit leaves the first
    /// step's instruction empty, so a blank step says "Continue".
    nonisolated static func instructionVariants(step: String, next: String?) -> [String] {
        let trimmed = step.trimmingCharacters(in: .whitespacesAndNewlines)
        let main = trimmed.isEmpty ? "Continue" : trimmed
        // One line where it can be: the card is as tall as its text, and a name that wraps
        // takes a third more of the map. Long names are shortened the way road signs do it.
        if let road = RoadName.turnedOnto(main) {
            // An exit keeps its number: "Exit 259 · I-4 E". The number is what the sign says.
            if let exit = exitNumber(in: main) { return ["Exit \(exit) · \(shortened(road))", "Exit \(exit)"] }
            return [shortened(road)]
        }
        if let exit = exitNumber(in: main) {
            // "Take exit 12 toward Tampa" as "Exit 12 · Tampa", with the full sentence for
            // screens with the room.
            if let range = main.range(of: " toward ", options: .caseInsensitive) {
                let place = main[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " ."))
                if !place.isEmpty { return ["Exit \(exit) · \(place)", "Exit \(exit)"] }
            }
            return ["Exit \(exit)", main]
        }
        return [main]
    }

    /// The exit number in an instruction such as "Take exit 259A onto I-4 E", if it has one.
    nonisolated static func exitNumber(in instruction: String) -> String? {
        guard let range = instruction.range(of: #"(?<!onto )(?<!on )\bexit\s+(\d+[A-Za-z]?(?:-[A-Za-z0-9]+)?)\b(?!\s+(?:rd|road|st|street|ave|avenue|dr|drive|blvd|ln|lane|way|hwy|highway|pkwy|parkway|ct|court|cir|circle|pl|place|trl|trail)\b)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let match = instruction[range]
        return match.split(separator: " ").last.map(String.init)
    }

    /// "Florida's Turnpike South" to "Florida's Tpke S". Names that already fit are left alone.
    nonisolated static func shortened(_ road: String, fitting limit: Int = 17) -> String {
        guard road.count > limit else { return road }
        let short = ["Turnpike": "Tpke", "Expressway": "Expy", "Parkway": "Pkwy", "Highway": "Hwy", "Boulevard": "Blvd",
                     "Avenue": "Ave", "Street": "St", "Road": "Rd", "Drive": "Dr", "Lane": "Ln", "Court": "Ct",
                     "Place": "Pl", "Terrace": "Ter", "Circle": "Cir", "Trail": "Trl",
                     "North": "N", "South": "S", "East": "E", "West": "W",
                     "Northbound": "N", "Southbound": "S", "Eastbound": "E", "Westbound": "W"]
        let directions: Set = ["North", "South", "East", "West", "Northbound", "Southbound", "Eastbound", "Westbound"]
        let words = road.split(separator: " ").map(String.init)
        // The first word is the name itself ("North Avenue" keeps its North), and a direction
        // is only one when it comes last ("East West Expressway" keeps its West).
        return words.enumerated().map { index, word in
            if index == 0 { return word }
            if directions.contains(word), index != words.count - 1 { return word }
            return short[word] ?? word
        }.joined(separator: " ")
    }
}

/// Distances for the car screen, in the unit the person uses. CarPlay prints whatever unit it
/// is handed, so metres came out as "12,083 m" and "45,575 meter" for a driver who reads miles.
enum CarPlayDistance {
    nonisolated static func measurement(metres: Double, usesMiles: Bool = Preferences.usesMiles()) -> Measurement<UnitLength> {
        let metres = metres.isFinite ? max(metres, 0) : 0
        guard usesMiles else {
            if metres < 1_000 { return Measurement(value: (metres / 10).rounded() * 10, unit: .meters) }
            let km = metres / 1_000
            return Measurement(value: km < 10 ? (km * 10).rounded() / 10 : km.rounded(), unit: .kilometers)
        }
        let feet = metres * 3.28084
        if feet < 1_000 { return Measurement(value: max((feet / 50).rounded() * 50, feet < 25 ? 0 : 50), unit: .feet) }
        let miles = metres / 1_609.344
        return Measurement(value: miles < 10 ? (miles * 10).rounded() / 10 : miles.rounded(), unit: .miles)
    }
}

/// Whose places a CarPlay Favorites or Recents list was built from: the stores' scope and the
/// account session (`AccountSession`). A row answers a tap only while both are still the ones
/// open, so a list left on the car's screen across a sign-out, a switch, or the same account
/// signing out and back in can't start a preview to the previous session's place.
struct CarListOwner: Equatable {
    let scope: UserDataScope
    let session: Int

    init(scope: UserDataScope, session: Int = AccountSession.generation) {
        self.scope = scope
        self.session = session
    }

    func isCurrent(scope current: UserDataScope, session now: Int = AccountSession.generation) -> Bool {
        current == scope && now == session
    }
}
