import Combine
import MapKit
import MapboxMaps
import OSLog
import SwiftUI

/// The three states Apple Maps' own location button cycles through: not tracking, centered on
/// the user without rotating the map, and centered while rotating to match device heading.
enum UserTrackingMode {
    case off, follow, followHeading

    /// The three glyphs iOS itself cycles through: a hollow arrow when the map isn't following
    /// you, filled once it is, and the compass needle when the map is turning to face the way
    /// you are. Same symbols `MKUserTrackingButton` uses, so the button reads the way a
    /// tracking button is supposed to read.
    var locationAccessibilityLabel: String {
        switch self {
        case .off: "Recenter on my location"
        case .follow: "Following my location"
        case .followHeading: "Following my location and heading"
        }
    }

    var locationSymbol: String {
        switch self {
        case .off: "location"
        case .follow: "location.fill"
        case .followHeading: "location.north.line.fill"
        }
    }
}

struct MapScreen: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var viewModel = MapViewModel()
    /// Owned by `HomeTabView` so the "You" tab can select a saved place onto this map.
    let searchViewModel: SearchViewModel
    /// The search session the home pill and chips open. Lives here, not in SearchSheet, because
    /// it's half of what decides whether the sheet is presented at all — see
    /// `isSearchSheetPresented`.
    @State private var isSearching = false
    @State private var focusSearchOnAppear = false
    /// Waypoint's full-screen search page (WaypointSearchScreen). The bottom sheet is only for
    /// place details and directions now.
    @State private var isShowingSearchScreen = false
    /// The home directions button with nothing selected: search first, then route straight to
    /// whatever gets picked.
    @State private var routesToNextSelection = false
    @State private var homeSheet: HomeSheet?
    @State private var homeChromeHeight: CGFloat = 120
    /// The measured height of `topNotice`.
    @State private var topNoticeHeight: CGFloat = 40

    /// Sheets the bare home screen presents. Only ever shown while the search sheet isn't, which
    /// is what keeps this sibling `.sheet` from fighting it.
    enum HomeSheet: String, Identifiable {
        case profile, mapModes
        var id: String { rawValue }
    }

    init(searchViewModel: SearchViewModel) {
        self.searchViewModel = searchViewModel
    }
    @State private var directionsViewModel = DirectionsViewModel()
    @State private var navigationViewModel = NavigationViewModel.shared
    @State private var weatherService = WeatherService()
    @State private var searchDetent: PresentationDetent = .home
    @State private var collapsedHeight: CGFloat = 90
    /// Measured live from DirectionsCard's actual content so the sheet hugs it exactly instead
    /// of leaving dead space the way a fixed `.medium` fraction did. 420 is just a first-frame
    /// placeholder before any measurement has come back.
    @State private var directionsCardHeight: CGFloat = 180
    /// The search sheet's own content report (via `GeometryReader` inside `SearchSheet`) ran
    /// well taller than where its card actually starts once `.fixedSize` settles it — chasing
    /// that number left the floating map buttons hovering a card's-height above the card instead
    /// of just clear of it. The sheet only ever rests at one of a few fixed fractions of the
    /// screen anyway, so this multiplies that fraction directly instead of trusting the
    /// measured value.
    @State private var screenHeight: CGFloat = 956
    /// Measured height of the presented search/place/directions sheet; 0 when none is up. It
    /// moves every 4pt of a drag, so `body` never reads it: see `LiveLength`.
    @State private var liveSheet = LiveLength()
    /// Whether the sheet leaves at least 300pt of map above it; nil with no sheet measured.
    /// Flips only at the threshold, so a drag doesn't re-run `body` at every step.
    @State private var sheetLeavesMapRoom: Bool?
    /// How far from the leading edge the card docked on a wide window ends (see `isSheetDockedLeading`).
    @State private var searchSheetFrame: CGRect = .zero
    /// The sheet's height once it has held still for a moment: what the map's coverage (route
    /// fit, credits, centring) follows, so a drag doesn't re-fit the map every 4pt.
    @State private var settledSheetHeight: CGFloat = 0
    /// The one route fit owed once the sheet settles (see `PendingRouteFit`), and the deadline
    /// that makes it if the settled height never changes.
    @State private var pendingRouteFit = PendingRouteFit()
    @State private var routeFitDeadline: Task<Void, Never>?
    @State private var layoutRefitRevision = 0
    /// Bumped on a rotation or fold, so the sheet's height settles again for the new layout
    /// even if it measures the same as before.
    @State private var layoutEpoch = 0
    /// Frames the transit leg again after a rotation or fold.
    @State private var transitReframe: Task<Void, Never>?
    /// The window's larger horizontal safe-area inset (a Pro iPhone on its side: 62pt).
    @State private var horizontalSafeInset: CGFloat = 0
    /// The window width `searchSheetFrame` was measured at; a frame from another width is
    /// the old layout's and doesn't count.
    @State private var searchSheetFrameWindowWidth: CGFloat = 0
    /// iPhone Duo's closed screen reserves a status rail down the right edge; its width, and
    /// whether this window has ever shown it (see `usesInlineCard`).
    @State private var railWidth: CGFloat = 0
    /// The leading safe-area inset, to tell the Duo's one-sided status column from a notch.
    @State private var leadingSafeInset: CGFloat = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var hasStatusRail = false
    /// How far the inline card is being pulled; read only by `InlineCardFrame`, so a drag
    /// doesn't re-run this screen's `body` every frame.
    @State private var inlineDrag = LiveLength()
    /// A finger is on the inline card. Goes false however the pull ends, cancelled included.
    @GestureState private var isPullingInlineCard = false
    @State private var routeListAtTop = true
    /// Where the directions hero sits in the inline card, so a sideways pull from it switches
    /// routes (see `RouteSwipeRegion`). Unobserved: nothing here redraws when it changes.
    @State private var routeSwipeRegion = RouteSwipeRegion()
    /// Lets a pull that starts on a stop's grip move the stop, not the card (`StopGripRegion`).
    @State private var stopGripRegion = StopGripRegion()
    @State private var screenWidth: CGFloat = 440
    /// The window's whole width, safe areas included (`isWideLayout`); `screenWidth` leaves them out.
    @State private var windowWidth: CGFloat = 440
    /// Explore on launch, the way Apple opens. Traffic colouring now belongs to Driving alone —
    /// see `MapMode`.
    /// Remembered across launches, like Apple Maps' own mode.
    @State private var mapLook: MapLook = MapLook.stored
    @State private var mapMode: MapMode = Preferences.mapMode()
    @State private var isImageryUnavailable = false
    /// Shown for a few seconds when a stop could not be added: it is also spoken, but with the
    /// voice muted that was no word at all.
    @State private var stopNotice: StopNotice?
    @State private var stopNoticeTimer: Task<Void, Never>?
    /// Asked for on the phone while a car has the map (`CarConnectedPhoneView`); until the car goes.
    @State private var phoneMapWhileCar = false
    /// Each failure is its own notice, even with the same words: timed by the text, a second
    /// one four seconds after the first was gone a second later.
    private struct StopNotice: Equatable { let id = UUID(); let text: String }
    @State private var isShowingMapModes = false
    @State private var mapCenter: CLLocationCoordinate2D?
    /// One-shot: the discover shelves are warmed on the first camera settle, not on every pan.
    @State private var hasPrefetchedDiscover = false
    @State private var networkMonitor = NetworkMonitor.shared
    @State private var currentCamera: MapCamera?
    /// Where the camera is this frame. A plain holder: nothing redraws as it changes, and only
    /// commands read it (`liveCamera`).
    @State private var movingCamera = MovingMapCamera()
    @State private var mapPans = MapPans()
    /// The camera a button has just asked for, while the map eases to it, so a second button
    /// starts from there and not from somewhere along the way.
    @State private var askedCamera: MapCamera?
    @State private var askedCameraUntil = Date.distantPast
    /// Which Siri or Shortcut request is the latest (`handlePendingIntent`).
    @State private var intentGeneration = 0
    /// A Look Around scene to show full screen.
    @State private var lookAround: LookAroundSelection?
    @State private var trackingMode: UserTrackingMode = .off
    /// Shared between the GPS-fix and compass-heading update paths so they never both animate
    /// the camera within the same window — that fight was the source of the stutter/snapping.
    @State private var lastCameraAnimation: Date = .distantPast
    /// Compass rotation gets its own clock — see `animateHeading`.
    @State private var lastHeadingAnimation: Date = .distantPast
    /// Ground metres covered by one screen point at the current zoom, refreshed whenever the
    /// camera settles. Only used to size the blue dot's accuracy halo.
    @State private var navBarHeight: CGFloat = 120
    /// How far the trip card is being pulled. Read by the card and by what fades under it
    /// (`FadesUnderTripList`), never by this screen's body.
    @State private var tripListPull = LiveLength()
    /// Where iPhone Duo's status column stands in the window, as it grows and shrinks (`StatusColumnReader`).
    @State private var statusColumn: StatusColumnReader.Reading?
    @State private var navBannerHeight: CGFloat = 140
    @State private var topSafeArea: CGFloat = 62
    @State private var bottomSafeArea: CGFloat = 34
    /// The bottom safe area with the keyboard ignored (`bottomSafeArea` grows by the keyboard).
    @State private var keyboardFreeBottomSafeArea: CGFloat = 34
    /// The bottom safe area with the keyboard, held up until a hiding keyboard has slid away.
    @State private var keyboardBottomSafeArea: CGFloat = 34
    /// Measured from the transit card, which replaces the driving bottom bar during a transit
    /// trip — without this the map controls were spaced off a bar that wasn't on screen and ended
    /// up sitting directly on the card.
    @State private var transitCardHeight: CGFloat = 150
    @State private var voiceGuidance = VoiceGuidanceService()
    @State private var speedLimitService = SpeedLimitService()
    /// Shared with the car's screen: one lookup and one row latch for both.
    @State private var laneGuidance = LaneGuidanceService.shared
    @State private var trafficReports = TrafficReportsService()
    @State private var roadwork = RoadworkService()
    /// Speed and red-light cameras from OpenStreetMap around the drive, plus the driver's own
    /// speed-trap reports; the alert is what's worth saying right now.
    @State private var markerCache = CameraMarkerCache()
    @State private var transitRouteCache = TransitRouteContentCache()
    /// Bus Time for the bus being waited for or ridden. The transit card keeps it current and
    /// shows its times; the map shows its buses.
    @State private var busRealtime = MTABusRealtimeService()
    @State private var speedCameras = SpeedCameraService.shared
    /// The enforcement cameras marked on the map: along the route, or around it while browsing.
    @State private var cameraPins = CameraPinsModel()
    @State private var cameraAlerts = CameraAlertCenter.shared
    /// The speed-limit sign with its margins, as last measured at the text size in use.
    @State private var speedSignHeight: CGFloat = 96
    /// Whether speed-camera and speed-trap warnings are legal where the phone is.
    @State private var cameraWarningRegion = CameraWarningRegion.shared
    /// The Live Cameras layer: public traffic cameras, their pictures docked under the map.
    @State private var liveCameras = LiveCamerasModel()
    @AppStorage(Preferences.liveCamerasKey) private var showsLiveCameras = false
    @AppStorage(Preferences.liveCamerasFoldedKey) private var liveCamerasFolded = true
    /// Picked on the trip card, for that trip only (`LiveCamerasModel.isOn`).
    @State private var tripShowsLiveCameras: Bool?
    /// The dock as last measured, with its gap; the map's controls stand above it.
    @State private var liveCameraDockHeight: CGFloat = 0
    @State private var trafficSignals = TrafficSignalService()
    @State private var treeCover = TreeCoverService()
    @State private var greenCover = GreenCoverService()
    @State private var buildingFootprints = BuildingFootprintService()
    @State private var currentRoad = CurrentRoadService()
    /// A trip that was running when the app last went away, offered back on launch.
    /// The Resume Trip offer, bound to the account session it was read in.
    @State private var resumableTrip: ActiveTripStore.ResumeOffer?
    /// Set when a reroute couldn't be computed, so the retry can fire the moment the connection
    /// comes back rather than waiting for the driver to drift off the route again.
    @State private var needsRerouteRetry = false
    @State private var lastRoadMatchTry = Date()
    @State private var roadMatchRetries = 0
    private let navigationNotifications = NavigationNotificationService.shared
    private var isRerouting: Bool { navigationViewModel.rerouter.isRunning }
    @State private var phoneRerouteHandler = UUID()
    /// A quicker way to the destination found mid-drive, offered the way Apple does.
    @State private var fasterRoute: FasterRouteOffer?
    @State private var lastFasterRouteCheck = Date()
    @State private var lastTrafficRefresh: Date = .distantPast
    @State private var isSearchingAlongRoute = false
    @State private var isAddingNavStop = false
    /// Owned here rather than inside SearchSheet: the sheet's content gets rebuilt when the
    /// detent changes, which reset SearchSheet's local @State and immediately flipped the stop
    /// picker back off. `detent` already lives here for the same reason.
    @State private var isAddingDirectionsStop = false
    @State private var stepsRoute: RouteOption?
    @State private var showsConnectionLab = false
    @State private var isReportingIncident = false
    @State private var showingTransitDetails = false
    @State private var lastActivityRide: TransitRideStatus?
    @State private var liveActivity = LiveActivityService()
    /// Live Activity updates are rate-limited by the system and cost real battery, so this
    /// throttles how often a GPS-fix-driven update actually pushes new content — a step-advance
    /// mid-window still feels responsive since the banner/voice already reacted to it.
    @State private var lastLiveActivityUpdate: Date = .distantPast
    /// Set when the user pans/zooms/rotates. While true, nothing programmatically moves the
    /// camera — they stay wherever they dragged to until they tap re-center.
    @State private var isCameraUserControlled = false
    @State private var indoor = IndoorViewModel()
    /// The venues' own tap targets, from zoom 14 (`VenueTapTargets`).
    @State private var venueTargets = VenueTapTargets()
    @State private var transit = TransitDirectory()
    @State private var transitMap = TransitMapModel()
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @State private var streetPlaces = StreetPlacesViewModel()
    @State private var airportIndoor = MapboxIndoorViewModel()
    /// The buildings in Mapbox's last indoor report (see `reportMapboxCoverage`).
    @State private var mapboxStructures: [MapboxIndoorStructure] = []
    /// The zoomed-out "Look Inside" labels (`IndoorLookInsideLayer`), rebuilt only when the
    /// venues or Mapbox's terminals change, so the map's source isn't re-sent every pass.
    @State private var lookInsideLabels: [Feature] = []
    /// The floor list is open: Apple's floor banner shows along the bottom.
    @State private var isFloorListOpen = false
    /// A "Look Inside" tap asks for the floor list; the floor button opens it once it shows.
    @State private var floorListOpenRequested = false
    @State private var floorListRequestTimeout: Task<Void, Never>?
    @State private var venueArrival = VenueArrival()
    @State private var airportFloorFollower = DeviceFloorFollower()
    @State private var venueFloorFollower = DeviceFloorFollower()
    @State private var isShowingVenueDirectory = false
    /// The row last picked in a venue directory, marked on the map until the camera moves away
    /// from it (`updateMapCamera`).
    @State private var directoryPick: IndoorPOI?
    @State private var tappedUnit: (item: MKMapItem, id: String)?

    private var markedUnitID: String? {
        if let tappedUnit, searchViewModel.selectedResult?.mapItem === tappedUnit.item { return tappedUnit.id }
        return directoryPick?.id
    }
    @Environment(\.colorScheme) private var colorScheme
    /// Set when the driver taps the compass mid-trip to stop the map spinning. Apple navigates
    /// course-up by default and keeps north-up only until you ask to be recentred, so this resets
    /// on the next tap of the location button rather than persisting across the trip.
    @State private var isNavigationNorthUp = false
    @AppStorage(Preferences.prefers3DMapKey) private var prefers3DMap = false
    // Observed so a change in Settings redraws the map underneath the sheet straight away.
    @AppStorage(Preferences.showsTrafficKey) private var showsTrafficSetting = true
    @AppStorage(Preferences.showsTreesKey) private var showsTreesSetting = true
    @AppStorage(Preferences.shows3DBuildingsKey) private var shows3DBuildings = true
    @AppStorage(Preferences.mapModeKey) private var storedMapMode = MapMode.explore.rawValue
    /// The mode a `-WaypointDebugMapMode` launch argument opened in, which is not saved.
    @State private var debugMapModeOverride: MapMode?

    /// Whether a map mode change is the user's to remember: anything but the debug override
    /// itself. A change away from it is the user's again.
    nonisolated static func persistsMapMode(_ mode: MapMode, debugOverride: MapMode?) -> Bool {
        mode != debugOverride
    }
    // Observed only so the camera markers redraw the moment a switch changes; the filter itself
    // reads them through `Preferences.alerts(for:)`.
    @AppStorage(Preferences.speedCameraAlertsKey) private var observedSpeedCameraAlerts = true
    @AppStorage(Preferences.tollAlertsKey) private var observedTollAlerts = true
    @State private var commandedPitch: CGFloat?
    @State private var commandedPitchUntil = Date.distantPast
    /// Bumped by every map gesture, so only the last one's timer brings the route camera back.
    @State private var routeTrackingResumeToken = 0
    /// The turn banner is unrolled into the list of every turn left.
    @State private var isStepListExpanded = false
    /// The trip bar pulled up into its list; the turn banner steps aside while it is.
    @State private var isTripListExpanded = false
    /// So the first fix of a session can put the button into its following state, the way Apple
    /// Maps opens already tracking you.
    @State private var hasAppliedInitialTracking = false
    /// Whether a fix has arrived. The body asks only this, so it needn't read
    /// `viewModel.currentLocation`, which changes with every fix, to find out. Set from the
    /// location callback; see `MapScreenPerFixTests`.
    @State private var hasFix = false
    /// Set for exactly one fix, so follow-tracking doesn't immediately undo the opening camera.
    ///
    /// Both run off the same location callback, centring first and following second, and the
    /// follow step reads the *live* camera to preserve the zoom you're at — which on that first
    /// pass is still the whole-continent view MapKit starts on, because the region set a line
    /// earlier hasn't been applied yet. The result was launching zoomed out to North America with
    /// the tracking arrow lit.
    @State private var pendingInitialCentering = false
    /// The map's bearing as it turns, outside `@State` so only the compass follows it (see
    /// `LiveMapBearing`).
    @State private var liveBearing = LiveMapBearing()
    /// Whether the map faces anywhere but north; flips only when it crosses the threshold.
    @State private var mapIsRotated = false
    /// Heading-up was the last browsing mode chosen, and this launch hasn't turned to it yet.
    @State private var restoresHeadingUp = false
    /// The flight currently in the air, and the counter that fires it. See `MapCameraFlight`.
    @State private var cameraFlight: MapCameraFlight?
    @State private var cameraFlightToken = 0
    /// While a flight is in the air, nothing else is allowed to command the camera — a GPS fix
    /// landing mid-arc would otherwise yank the map back to the user and abort the animation.
    @State private var cameraFlightEndsAt: Date = .distantPast

    /// Runs whatever Siri or a Shortcut asked for, once the map is actually on screen.
    /// Resolved through MapKit rather than trusting the spoken string as a coordinate.
    private func handlePendingIntent() async {
        guard let request = PendingIntent.shared.request else { return }
        PendingIntent.shared.request = nil
        intentGeneration &+= 1
        let generation = intentGeneration
        // Asked for after them.
        searchViewModel.dropPendingPicks()

        let query: String
        let startsDirections: Bool
        switch request {
        case .search(let text):
            query = text
            startsDirections = false
        case .directions(let text):
            query = text
            startsDirections = true
        case .shortcut(let role):
            // Home and Work are saved places, so there's nothing to look up — the coordinate is
            // already on the favorite. Missing ones are refused by the intent before it gets here.
            guard let favorite = searchViewModel.favoritesStore.favorite(with: role) else {
                Logger.navigation.error("\(role.rawValue) shortcut used with no favorite assigned")
                return
            }
            let item = MKMapItem(placemark: MKPlacemark(coordinate: favorite.coordinate))
            item.name = favorite.displayTitle
            searchViewModel.selectFavorite(favorite)
            directionsViewModel.start(destination: item, from: viewModel.currentLocation)
            return
        case .parkedCar:
            guard let car = ParkedCarStore.shared.parkedCar else { return }
            searchViewModel.selectParkedCar(car)
            return
        }

        let searchRequest = MKLocalSearch.Request()
        searchRequest.naturalLanguageQuery = query
        if let coordinate = viewModel.currentLocation?.coordinate {
            searchRequest.region = MKCoordinateRegion(
                center: coordinate, latitudinalMeters: 20000, longitudinalMeters: 20000
            )
        }
        // The lookup can take seconds. A newer request, or a place, route or trip chosen by hand
        // meanwhile, is what the person wants now; the late answer used to replace it.
        let before = intentContext
        let found = try? await MKLocalSearch(request: searchRequest).start().mapItems.first
        guard generation == intentGeneration, intentContext == before else { return }
        guard let item = found else {
            Logger.navigation.error("Intent query had no match: \(query)")
            return
        }

        searchViewModel.selectResult(SearchResult(mapItem: item))
        if startsDirections {
            directionsViewModel.start(destination: item, from: viewModel.currentLocation)
        }
    }

    /// What the person has chosen by hand: a place, a route being looked at, a trip under way.
    private struct IntentContext: Equatable {
        let place: SearchResult.ID?
        /// Also a place picked and still being looked up,
        let picks: Int
        /// or opened and closed again since.
        let selections: Int
        let preview: DirectionsViewModel.Choices
        let trip: Int
        let isNavigating: Bool
    }

    private var intentContext: IntentContext {
        IntentContext(place: searchViewModel.selectedResult?.id, picks: searchViewModel.picks, selections: searchViewModel.selections,
                      preview: directionsViewModel.choices, trip: navigationViewModel.tripGeneration,
                      isNavigating: navigationViewModel.isActive)
    }

    private var mapContent: some View {
        ZStack {
            if carHasTheMap {
                Color.black.ignoresSafeArea()
            } else if carIsShowingTheMap {
                CarConnectedPhoneView { phoneMapWhileCar = true }
            } else {
                mapSurface
            }

            if viewModel.authorizationStatus == .denied || viewModel.authorizationStatus == .restricted {
                LocationPermissionDeniedView()
            }

            #if DEBUG
            if CarScreenPreview.isRequested {
                CarScreenPreview(location: viewModel.currentLocation, matchedCourse: navigationViewModel.matchedCourse,
                                 route: navigationViewModel.remainingCoordinates, isDriving: navigationViewModel.isActive)
                    .frame(width: CarScreenPreview.size.width, height: CarScreenPreview.size.height)
                    .frame(maxHeight: .infinity, alignment: .center)
                    .allowsHitTesting(false)
            }
            #endif

            // While navigating, the nav overlay carries its own offline line: a second strip over
            // the top of it would cover the turn.
            if showsTopNotice {
                topNotice
                    // Under the search page on a phone, over the map's controls otherwise.
                    .zIndex(isShowingSearchScreen ? 0 : 3)
            }

            if let guide = searchViewModel.activeGuide, !navigationViewModel.isActive,
               !isSearchSheetPresented, !isShowingSearchScreen {
                VStack {
                    Spacer()
                    GuideMapStrip(
                        guide: guide,
                        focus: Bindable(searchViewModel).guideFocusID,
                        currentLocation: viewModel.currentLocation,
                        onOpen: { searchViewModel.selectDiscover($0) },
                        onClose: { searchViewModel.closeGuide() }
                    )
                    .padding(.bottom, 4)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { guideStripHeight = $0 + 2 }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(2)
            }

            if !navigationViewModel.isActive {
                if isShowingSearchScreen {
                    WaypointSearchScreen(
                        viewModel: searchViewModel,
                        currentLocation: viewModel.currentLocation,
                        onClose: {
                            isShowingSearchScreen = false
                            if searchViewModel.selectedResult == nil { routesToNextSelection = false }
                        },
                        onRoute: { result in
                            routesToNextSelection = false
                            directionsViewModel.start(destination: result, from: viewModel.currentLocation)
                        },
                        onRepeatTrip: { trip in
                            routesToNextSelection = false
                            searchViewModel.clearSelection()
                            directionsViewModel.repeatTrip(trip, from: viewModel.currentLocation)
                        },
                        isWideLayout: isWideLayout,
                        duoSearchTopInset: hasStatusRail ? topSafeArea : 0
                    )
                    .benchAppears("search")
                    // On a wide window (iPhone Duo on its side, a big iPhone in landscape) the
                    // page becomes a panel down the leading edge and the map stays live beside it.
                    .frame(maxWidth: isWideLayout ? wideSearchPanelWidth : .infinity)
                    // Only the wide panel is clipped: any clip — even a zero radius — cut the
                    // page's material off at the safe area, and the map showed through under
                    // iPhone Duo's status-bar column.
                    .clipShape(isWideLayout ? AnyShape(.rect(cornerRadius: 28)) : AnyShape(Rectangle().inset(by: -400)))
                    .padding(isWideLayout ? 8 : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: isWideLayout ? .leading : .top)))
                    .zIndex(2)
                } else if isSearchSheetPresented {
                    mapControlsOverlay
                        // Never taller than the window: they stand off its foot by its height
                        // less 140 under a full sheet, so a taller stack grew the screen, which
                        // raised them again, without end, and the app froze.
                        .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
                        .transition(.opacity)
                } else if searchViewModel.activeGuide == nil {
                    // A guide on the map brings its own title bar and close button, so the
                    // search pill and chips step aside rather than stacking under it.
                    homeControlsOverlay
                        .transition(.opacity)
                }
                weatherWidgetOverlay
                    .transition(.opacity)
            }
            if navigationViewModel.isActive, !carHasTheMap {
                navigationOverlay
                    .environment(\.navigationMapIsDark, mapLook.drawsDark(in: colorScheme))
                    #if DEBUG
                    // `-WaypointDebugRailInset 190` reserves that much more of the trailing
                    // edge, as a real closed Duo does and the simulator does not.
                    .safeAreaPadding(.trailing, CGFloat(UserDefaults.standard.double(forKey: "WaypointDebugRailInset")))
                    #endif
                    .transition(.opacity)
            }
        }
        // The phone's map is absent while the car owns it. The choice must
        // outlive either surface, including a switch back to the phone to browse.
        .sheet(item: Binding(get: { navigationViewModel.airportArrival }, set: { value in
            if value == nil { navigationViewModel.parking.dismissArrival() }
        })) { arrival in
            AirportArrivalView(arrival: arrival, indoor: indoor, parking: navigationViewModel.parking, mapPlan: airportIndoor) {
                trackingMode = .off
                if carIsShowingTheMap { phoneMapWhileCar = true }
                indoor.cameraChanged(center: arrival.destination, distance: VenueArrival.cameraDistance)
                flyCamera(to: arrival.destination, distance: VenueArrival.cameraDistance)
            } onSelect: { poi in
                focusDirectoryPlace(poi)
            }
        }
        // The sheet's coverage decides where "centred" is, so the camera has to learn about a
        // detent change before the next recentre, not after it.
        .onChange(of: sheetCoveredFraction, initial: true) { _, fraction in
            viewModel.bottomInsetFraction = fraction
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: navigationViewModel.isActive)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isSearchSheetPresented)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isShowingSearchScreen)
        // The search sheet covers the tab bar anyway; hiding it while the sheet is up also keeps
        // the bottom safe area — which every sheet-relative offset below is measured from — the
        // same as it was before the tab bar existed. Navigation gets the whole screen.
        .toolbarVisibility(isSearchSheetPresented || isShowingSearchScreen || navigationViewModel.isActive ? .hidden : .visible, for: .tabBar)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: networkMonitor.isConnected)
        // `.task` covers a cold launch from Siri; the `onChange` covers an intent firing while
        // the app is already open, which `.task` alone would miss.
        .task {
            await handlePendingIntent()
            // Only offered when nothing is running — an intent that started a trip, or asked for
            // directions, on launch is the newer intention.
            if !navigationViewModel.isActive, !directionsViewModel.isActive {
                resumableTrip = ActiveTripStore.shared.resumableTrip().map { ActiveTripStore.ResumeOffer(trip: $0) }
            }
        }
        .onChange(of: networkMonitor.isConnected) { _, isConnected in
            weatherService.connectionChanged(isConnected)
            guard isConnected, needsRerouteRetry, navigationViewModel.isActive else { return }
            needsRerouteRetry = false
            recomputeActiveRoute()
        }
        // Off (a route, a venue, another mode): the street's fill-ins and what was read for them
        // go at once, not at the next idle. Back on with the camera still (leaving a venue,
        // dismissing directions), the map surface restarts the search from the live camera
        // (`onStreetCamera`; `mapCenter` is only kept at idle, which following never reaches)
        // and reads the labels once Standard has drawn them.
        .onChange(of: allowsStreetPlaces) { _, allowed in
            if !allowed { streetPlaces.stop() }
        }
        .onChange(of: PendingIntent.shared.request) { _, newValue in
            guard newValue != nil else { return }
            Task { await handlePendingIntent() }
        }
        // The floor list closes with its button when zooming out hides the plan.
        .onChange(of: indoor.isPlanShown) { _, shown in
            if !shown { isFloorListOpen = false }
        }
        #if DEBUG
        // `-WaypointPerfSweep`: the sweep steps a floor the way the floor button does.
        .onReceive(NotificationCenter.default.publisher(for: DebugPerfSweep.stepFloor)) { note in
            let step = note.object as? Int ?? 1
            if indoor.drawsOwnFloorPlan, let next = IndoorFloorButton.neighbour(of: indoor.selectedLevel, in: indoor.levels, step: step) {
                indoor.selectedLevel = next
            } else if let next = IndoorFloorButton.neighbour(of: airportIndoor.pickedLevel, in: airportIndoor.levels, step: step) {
                airportIndoor.pickedLevel = next
            }
        }
        .task {
            DebugBench.mark("mapScreen")
            guard DebugBench.scenario != nil else { return }
            DebugBench.shared.actions = .init(
                search: { isShowingSearchScreen = $0 }, layers: { homeSheet = $0 ? .mapModes : nil },
                directory: { isShowingVenueDirectory = $0 },
                place: { if let item = $0 { searchViewModel.selectMapItem(item, keepsCamera: true) } else { searchViewModel.clearSelection() } },
                floor: { NotificationCenter.default.post(name: DebugPerfSweep.stepFloor, object: $0) },
                state: { "search \(isShowingSearchScreen), sheet \(homeSheet != nil), directory \(isShowingVenueDirectory), card \(searchViewModel.selectedResult?.title ?? "none"), floors \(indoor.levels.count)" })
        }
        #endif
        // Signing out (or into another account) ends the trip in progress: its destination is
        // the outgoing account's, and the next location update would otherwise put it back in
        // the widget the sign-out just cleared.
        // No parked car either: the drive was the outgoing account's, and the store has already
        // switched to the incoming one.
        // A Resume Trip offer still up is the outgoing person's trip: it goes, with the saved copy.
        .onReceive(NotificationCenter.default.publisher(for: UserDataScope.didChange)) { _ in
            resumableTrip = nil
            ActiveTripStore.shared.clear()
            if navigationViewModel.isActive { endTrip(parksCar: false) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: DispatchQueue.main)) { _ in
            // Profile → Map Light writes the same key the map-modes card does; follow it without
            // a relaunch. Only assigned when it differs so the style isn't reloaded on every save.
            let stored = MapLook.stored
            if stored != mapLook { mapLook = stored }
        }
        .task {
            // Apple Maps opens centred on you with the arrow already filled — it's following
            // before you touch anything. Ours centred on you but reported "not tracking", so the
            // button looked wrong from launch and the first tap appeared to do nothing.
            #if DEBUG
            // `-WaypointDebugCamera "lat,lon,distance[,pitch]"` or `"lat,lon,z16.5"`: see `DebugCamera`.
            if let debug = DebugCamera.launch {
                hasAppliedInitialTracking = true
                viewModel.skipInitialCentering()
                isCameraUserControlled = true
                trackingMode = .off
                // A zoom is set by the map itself as it loads; a distance goes through the camera.
                if let distance = debug.distance {
                    viewModel.cameraPosition = .camera(MapCamera(
                        centerCoordinate: debug.coordinate, distance: distance, heading: 0, pitch: debug.pitch))
                }
            }
            // `-WaypointDebugMapMode transit` opens in that map mode, for screenshots.
            if let raw = UserDefaults.standard.string(forKey: "WaypointDebugMapMode"),
               let mode = MapMode(rawValue: raw) {
                debugMapModeOverride = mode
                mapMode = mode
            }
            // `-WaypointDebugMapLook night` pins the map light, for screenshots.
            if let raw = UserDefaults.standard.string(forKey: "WaypointDebugMapLook"),
               let look = MapLook(rawValue: raw) {
                mapLook = look
            }
            // `-WaypointDebugMapModeThen explore` switches to that mode 8s after launch.
            if let raw = UserDefaults.standard.string(forKey: "WaypointDebugMapModeThen"),
               let mode = MapMode(rawValue: raw) {
                Task {
                    try? await Task.sleep(for: .seconds(8))
                    debugMapModeOverride = mode
                    mapMode = mode
                }
            }
            // `-WaypointDebugOpenSearch YES` opens the search page, for screenshots.
            if UserDefaults.standard.bool(forKey: "WaypointDebugOpenSearch") {
                Task {
                    try? await Task.sleep(for: .seconds(4))
                    openSearch(focus: false)
                    // `-WaypointDebugSearchQuery pizza` types into it.
                    if let query = UserDefaults.standard.string(forKey: "WaypointDebugSearchQuery") {
                        try? await Task.sleep(for: .seconds(1))
                        searchViewModel.queryText = query
                    }
                }
            }
            // `-WaypointDebugHomeCategory Coffee` opens on a browsed category chip, for screenshots.
            if let title = UserDefaults.standard.string(forKey: "WaypointDebugHomeCategory"),
               let category = SearchCategory.all.first(where: { $0.title == title }) {
                Task {
                    try? await Task.sleep(for: .seconds(4))
                    searchViewModel.browseCategory(
                        title: category.title, symbol: category.symbol,
                        includedTypes: category.types, near: viewModel.currentLocation?.coordinate)
                    isShowingSearchScreen = true
                }
            }
            // `-WaypointDebugRideDestination "Empire State Building|40.7484|-73.9857|US"` opens
            // directions to that fixed place with its country already known, so the Ride UI
            // tests depend on neither a live search nor the geocoder.
            if let destination = DebugRideDestination.launch {
                Task {
                    // Up to 10 s for a first fix, so the drive starts from it (and the route text is
                    // the same on a slow simulator as on a fast one), then on regardless.
                    for _ in 0..<100 where viewModel.currentLocation == nil {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    let item = MKMapItem(location: CLLocation(latitude: destination.coordinate.latitude,
                                                              longitude: destination.coordinate.longitude),
                                         address: nil)
                    item.name = destination.name
                    searchViewModel.selectResult(SearchResult(mapItem: item))
                    directionsViewModel.start(destination: item, from: viewModel.currentLocation)
                    directionsViewModel.debugSetRideCountry(destination.countryCode)
                    // `-WaypointDebugStops "Bakery,Pharmacy,Post Office"`: stops on the way, for
                    // screenshots of the stop list.
                    let names = UserDefaults.standard.string(forKey: "WaypointDebugStops")?.split(separator: ",") ?? []
                    for (index, name) in names.enumerated() {
                        let stop = MKMapItem(location: CLLocation(latitude: destination.coordinate.latitude - 0.004 * Double(index + 1),
                                                                  longitude: destination.coordinate.longitude),
                                             address: nil)
                        stop.name = String(name)
                        directionsViewModel.addStop(stop)
                    }
                }
            }
            if UserDefaults.standard.bool(forKey: "WaypointDebugAirportArrival") {
                let terminal = CLLocation(latitude: 40.6445, longitude: -73.7823)
                if let arrival = AirportArrival(
                    destination: terminal.coordinate, fix: terminal, session: AccountSession.generation,
                    venues: KnownVenue.bundled) { navigationViewModel.parking.capture(arrival) }
            }
            if UserDefaults.standard.bool(forKey: "WaypointDebugSearchSheet") { isSearching = true }
            if DebugTrips.CameraDrive.preview {
                debugPreview(DebugTrips.CameraDrive.route, name: "Avenue X", mode: .automobile)
            } else if let stage = DebugTrips.Transit.launch { debugTransitTrip(stage) }
            if let drive = UserDefaults.standard.string(forKey: "WaypointDebugLaneDrive") { debugLaneDrive(highway: drive == "belt") }
            if let stopShort = DebugTrips.CameraDrive.stopShort { debugCameraDrive(stopShort: stopShort) }
            if UserDefaults.standard.bool(forKey: "WaypointDebugNavigation") {
                let coordinates = DebugNavigationFixture.coordinates
                let route = DebugNavigationFixture.route
                hasAppliedInitialTracking = true
                viewModel.skipInitialCentering()
                directionsViewModel.mode = .automobile
                navigationViewModel.start(route: route, destinationName: "Navigation replay", destinationCoordinate: coordinates.last!)
                trackingMode = .follow
                isCameraUserControlled = false
                viewModel.cameraPosition = .camera(MapCamera(centerCoordinate: coordinates[0], distance: 450, heading: 90, pitch: 55))
            }
            #endif
            viewModel.onFirstFix = {
                guard !hasAppliedInitialTracking else { return }
                hasAppliedInitialTracking = true
                // A route asked for before the first fix is framed, not the dot.
                guard trackingMode == .off, !isCameraUserControlled, !directionsViewModel.isActive else { return }
                trackingMode = .follow
                pendingInitialCentering = true
                restoresHeadingUp = Preferences.browsingHeadingUp()
            }
            hasFix = viewModel.currentLocation != nil
            viewModel.onLocationUpdate = { location in
                if !hasFix { hasFix = true }
                // These used to watch the location from the screen's body, which made
                // every fix re-run the whole screen. Deferred to keep their old place: after this
                // callback's camera work (so a venue's fly-in still wins over the follow recentre)
                // and for every fix, including ones the trip refuses below.
                defer {
                    directionsViewModel.updateOrigin(location)
                    openVenueIfArrived(location)
                }
                // Kept current while browsing too, so Settings and the report card match the
                // country before a drive starts. During a trip, only fixes the trip accepted:
                // a refused jump across a border must not open or close the gate.
                if !navigationViewModel.isActive { cameraWarningRegion.update(with: location) }
                if navigationViewModel.isActive {
                    // A fix the trip refused (a jump, a stale one) goes no further: the camera,
                    // the speed limit and the faster-route check would otherwise follow it.
                    guard navigationViewModel.update(with: location) != .refused else { return }
                    cameraWarningRegion.update(with: location)
                    if navigationViewModel.travelMode == .automobile {
                        // Looked up where the car is on the route, not at the raw fix: the limits
                        // are stored along the road's centreline, and a fix two lanes over on a
                        // wide road fell outside the match distance and blanked the sign.
                        // Only when this fix itself matched the route: a puck held on the highway
                        // while the car is on the frontage road looks up (and confirms) nothing
                        // for the highway.
                        let onRoad = navigationViewModel.speedLimitPosition(for: location)
                        let trusted = navigationViewModel.isFixMeasuredOnRoute
                        let mayLookUp = navigationViewModel.speedLimitMayLookUp
                        Task { await speedLimitService.refreshIfNeeded(at: onRoad, onTrustedRoad: trusted, mayLookUp: mayLookUp) }
                    }
                    if navigationViewModel.travelMode == .automobile {
                        liveCameras.drove(to: navigationViewModel.matchedCoordinate ?? location.coordinate)
                        currentRoad.refresh(at: navigationViewModel.matchedCoordinate ?? location.coordinate)
                    }
                    if !isCameraUserControlled {
                        let here = navigationViewModel.matchedCoordinate ?? location.coordinate
                        if drawsTrees {
                            treeCover.refresh(around: here)
                            greenCover.refresh(around: here)
                        }
                        if drawsExtraBuildings { buildingFootprints.refresh(around: here) }
                    }
                    if navigationViewModel.travelMode == .automobile {
                        trafficSignals.setRoute(id: navigationViewModel.route?.id,
                                                revision: navigationViewModel.geometryRevision,
                                                coordinates: navigationViewModel.route?.coordinates ?? [])
                        trafficSignals.refresh(around: location.coordinate)
                    }
                    if navigationViewModel.travelMode == .automobile, Preferences.anyCameraAlerts() {
                        cameraAlerts.update(with: location)
                    } else if cameraAlerts.isWarning {
                        cameraAlerts.hideCurrent()
                    }
                    // Loaded with the alerts off too: the switches only decide what is shown.
                    if navigationViewModel.travelMode == .automobile {
                        // The raw fix, as the alert centre uses: two positions either side of a tile edge
                        // reordered the held areas twice a fix.
                        speedCameras.refresh(around: location.coordinate)
                    }
                    checkForFasterRouteIfDue(from: location)
                    finishRoadMatchingIfDue()
                    refreshTrafficIfDue()
                    if let route = navigationViewModel.route {
                        ActiveTripStore.shared.save(
                            route: route,
                            destinationName: navigationViewModel.destinationName,
                            destinationCoordinate: navigationViewModel.destinationCoordinate,
                            stops: navigationViewModel.remainingStops,
                            travelMode: navigationViewModel.travelMode.rawValue
                        )
                    }
                    // Top the prefetched limits up as the driver eats through the stretch already
                    // pulled; it no-ops until there's actually more road to cover.
                    // The slice of the route ahead is only built when a prefetch is due.
                    if navigationViewModel.travelMode == .automobile, let coordinates = navigationViewModel.route?.coordinates {
                        speedLimitService.prefetch(
                            along: { let ahead = navigationViewModel.remainingCoordinates
                                     return ahead.isEmpty ? coordinates : ahead }(),
                            metresRemaining: navigationViewModel.remainingDistance,
                            geometryRevision: navigationViewModel.geometryRevision
                        )
                    }
                    // Lane arrows only mean anything behind a wheel, so a transit trip skips the
                    // lookup entirely rather than querying Overpass from a subway car. The service
                    // reads the trip itself and shows nothing off the route.
                    if navigationViewModel.travelMode == .automobile {
                        laneGuidance.updateVisibility(for: navigationViewModel)
                        let course = location.course >= 0 ? location.course : nil
                        Task { await laneGuidance.refresh(for: navigationViewModel, course: course) }
                    }
                    let ride = navigationViewModel.activityRide
                    if ride != lastActivityRide || Date().timeIntervalSince(lastLiveActivityUpdate) > 20 {
                        lastLiveActivityUpdate = Date()
                        let arrival = Date().addingTimeInterval(navigationViewModel.remainingTime)
                        let minutes = navigationViewModel.remainingMinutes
                        lastActivityRide = ride
                        liveActivity.update(
                            instruction: navigationViewModel.activityInstruction,
                            remainingMinutes: minutes,
                            remainingDistanceText: navigationViewModel.formattedRemainingDistance,
                            arrivalDate: arrival,
                            ride: ride, rideKey: navigationViewModel.currentRideKey
                        )
                        NavigationWidgetDataStore.publish(
                            .init(arrivalDate: arrival, remainingMinutes: minutes)
                        )
                    }
                    followTrip(location)
                } else if trackingMode == .follow, !isCameraUserControlled {
                    if pendingInitialCentering {
                        // The opening camera was just set from this same fix; leave it alone.
                        pendingInitialCentering = false
                    } else {
                        // Recenter without rotating — the map stays north-up, only the dot moves.
                        animateCamera(duration: 0.6, linear: true) {
                            viewModel.recenterKeepingZoom(on: location, camera: liveCamera)
                        }
                    }
                    // Heading-up was chosen on a past launch: turn to it once there's a fix.
                    if restoresHeadingUp {
                        restoresHeadingUp = false
                        trackingMode = .followHeading
                        animateCamera(duration: 0.5) {
                            viewModel.orientToHeading(at: location, heading: browsingHeading(for: location), camera: liveCamera)
                        }
                    }
                } else if trackingMode == .followHeading, !isCameraUserControlled {
                    // Heading-up follows the dot too. This used to move only when the compass
                    // changed, so on a straight road with the phone in a mount the compass went
                    // quiet and the dot drove off the middle of the screen.
                    animateCamera(duration: 0.6, linear: true) {
                        viewModel.orientToHeading(at: location, heading: browsingHeading(for: location), camera: liveCamera)
                    }
                }
                // Other drivers' reports, kept current whether or not a trip is running — the pins
                // are worth seeing while you're still deciding where to go. The spoken heads-up
                // only fires for the ones actually on the road ahead.
                Task {
                    await trafficReports.refreshIfNeeded(near: location.coordinate)
                    navigationViewModel.warnAbout(shownTrafficReports)
                    await roadwork.refreshIfNeeded(near: location.coordinate)
                    navigationViewModel.warnAbout(roadwork.events)
                }
                weatherService.locationChanged(location)
            }
            // What it is told of changes to, as it stands now.
            weatherService.foregroundChanged(PhoneScreen.showsApp)
            weatherService.connectionChanged(networkMonitor.isConnected)
            if let location = viewModel.currentLocation { weatherService.locationChanged(location) }
            directionsViewModel.onRoutesChanged = { _, selected in
                if let selected, !navigationViewModel.isActive {
                    releaseCamera()
                    // Repeated from history while following: the next fix went back to the dot.
                    trackingMode = .off
                    viewModel.fitCamera(toRoute: selected.boundingMapRect)
                }
            }
            navigationViewModel.voiceOwner = UUID()
            navigationViewModel.onAnnouncement = { text in
                voiceGuidance.speak(text)
                // A tap alongside the voice cue so a turn still registers over road noise or
                // when muted — Apple Maps does the same on the Watch and CarPlay.
                Haptics.commit()
                // No-op unless the app is actually backgrounded — see
                // NavigationNotificationService for why this isn't real push.
                navigationNotifications.postNextTurn(text)
            }
            navigationViewModel.onAlert = { text, alert in
                voiceGuidance.speak(text, isAlert: true, isEnforcement: alert.isEnforcement)
                navigationNotifications.postNextTurn(text, alert: alert)
            }
            // The view model can tell us we've drifted off the path, or that a stop was added
            // mid-trip via search-along-route — either way it doesn't fetch routes itself,
            // that's recomputeActiveRoute()'s job.
            directionsViewModel.reportedIncidentCoordinates = { trafficReports.blockedCoordinates + roadwork.blockedCoordinates }
            // The trip's rerouter does the asking. This screen gives it what only it knows (the
            // roads reported blocked, the ferry setting) and does the extra work a new route
            // needs here.
            navigationViewModel.rerouter.blocked = { trafficReports.blockedCoordinates + roadwork.blockedCoordinates }
            navigationViewModel.rerouter.avoidsFerries = { directionsViewModel.avoidFerries }
            navigationViewModel.rerouter.adopt = { adoptActiveRoute($0) }
            // One slot each, set again whenever this runs, so nothing piles up. They are left in
            // place while the screen is out of view (a full-screen cover, another tab): this is
            // the app's root screen and lives as long as the app, and a reroute in that time
            // still has to save the trip and update the Live Activity.
            // Dead reckoning (a tunnel): the camera keeps following without fixes.
            navigationViewModel.estimateHandlers[phoneRerouteHandler] = {
                guard navigationViewModel.isActive, let location = viewModel.currentLocation else { return }
                followTrip(location)
                // The junction ahead keeps its lane row through a tunnel, as the banner does.
                if navigationViewModel.travelMode == .automobile {
                    laneGuidance.updateVisibility(for: navigationViewModel)
                    Task { await laneGuidance.refresh(for: navigationViewModel, course: nil) }
                }
            }
            navigationViewModel.rerouter.failureHandlers[phoneRerouteHandler] = { failure in
                // A stop that could not be added is said as that, whenever it happens: arrived
                // or not, and whether or not a route failure has been said already.
                if failure.stopsRemoved > 0 {
                    let message = failure.stopsRemoved == 1 ? "Couldn't add that stop." : "Couldn't add those stops."
                    voiceGuidance.speak(message, isAlert: true)
                    // Only over a trip (or its arrival): with none on screen it is spoken and
                    // no more, not a stray label on the browsing map.
                    if navigationViewModel.isActive {
                        showStopNotice(String(message.dropLast()) + (networkMonitor.isConnected ? "" : ": you're offline"))
                    }
                }
                // A stop that came off with a failed off-route reroute is still a failed
                // reroute: say it is offline or has no new route, and try again when it can.
                if failure.reason != .stopAdded || failure.wasOffRoute { handleRerouteFailure() }
            }
            // Owned by the view model, not this task: it keeps running while another tab shows,
            // and coming back to Explore doesn't start a second stream.
            viewModel.startLocationUpdates()
        }
        // Values that change many times a second (compass, sheet drag, map bearing) are
        // watched in views of their own; see `liveReadWatchers`.
        .background { liveReadWatchers }
        .background { StatusColumnReader(column: $statusColumn) }
    }

    var body: some View {
        // Rotation can swap the inline card and sheet without dismissing search.
        mapContent
            .onChange(of: isSearchSheetPresented) { _, presented in
                if !presented && !isShowingSearchScreen { searchViewModel.speechService.stop() }
            }
            .onDisappear { searchViewModel.speechService.stop() }
        // On iPhone Duo's closed screen the card is drawn here, in the window, instead of as a
        // system sheet: iOS keeps the vertical status rail over any partial sheet whatever the
        // app asks for, but honours the horizontal bar for in-window content (the search page
        // already gets it). Same content, same detents, same bindings.
        .overlay(alignment: .bottom) {
            if isSearchSheetPresented, usesInlineCard {
                // Measured here, on the window itself, rather than from `screenHeight`: that
                // value shrinks as the tab bar hides, which is the moment the card appears.
                GeometryReader { window in
                    // Safe-area aware on purpose: the insets are the status bar and the home
                    // indicator. The tab bar's inset can linger for a frame as it hides, so
                    // the bottom is capped at the indicator's size.
                    let top = window.safeAreaInsets.top
                    let bottom = min(window.safeAreaInsets.bottom, 40)
                    inlineCard(window: window.size.height + top + bottom, topInset: top, bottomInset: bottom)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .ignoresSafeArea(.container, edges: [.bottom, .horizontal])
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // No render-time mute sync either way: the voice follows the car's taps itself
        // (`VoiceGuidanceService.observeTripMute`) and writes its own at once (`isMuted`).
        // Replayed at the next render, one undid a CarPlay tap and the other missed a mute and
        // unmute made between two renders.
        // Underground no fix comes to drive the trip: every 5 s the timetable may move the rider
        // onto the next ride (`NavigationViewModel.timetableSegmentPosition`), the exit reminder
        // follows the ride, and the Live Activity shows what changed.
        .task(id: TransitWatch(generation: navigationViewModel.tripGeneration,
                               isTransit: navigationViewModel.isActive && !(navigationViewModel.route?.transitSteps.isEmpty ?? true))) {
            guard navigationViewModel.isActive, !(navigationViewModel.route?.transitSteps.isEmpty ?? true) else { return }
            while !Task.isCancelled {
                navigationViewModel.refreshTimetablePlacement()
                // The map moves on to the new leg with it.
                if !isCameraUserControlled { frameTransitLeg() }
                await liveActivity.refreshReminder(navigationViewModel.exitSchedule,
                                                   lastFix: navigationViewModel.lastUsableFix)
                guard !Task.isCancelled, navigationViewModel.isActive else { return }
                let ride = navigationViewModel.activityRide
                if ride != lastActivityRide {
                    lastActivityRide = ride
                    liveActivity.update(
                        instruction: navigationViewModel.activityInstruction,
                        remainingMinutes: navigationViewModel.remainingMinutes,
                        remainingDistanceText: navigationViewModel.formattedRemainingDistance,
                        arrivalDate: Date().addingTimeInterval(navigationViewModel.remainingTime),
                        ride: ride, rideKey: navigationViewModel.currentRideKey)
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .onChange(of: navigationViewModel.tripGeneration) { _, _ in
            fasterRoute = nil
            lastTrafficRefresh = .distantPast
            lastFasterRouteCheck = Date()
            roadMatchRetries = 0
            lastRoadMatchTry = Date()
            // A new trip starts with a clean slate; left set, it muted that trip's first failure.
            needsRerouteRetry = false
        }
        .onChange(of: navigationViewModel.itineraryRevision) { _, _ in
            // The stops changed: an offer worked out before is for another trip. A reroute that
            // keeps the stops also counts, and an offer older than the road now under the car
            // is stale too.
            if let offer = fasterRoute, offer.stopsRevision != navigationViewModel.itineraryRevision { fasterRoute = nil }
        }
        .onChange(of: carHasTheMap || carIsShowingTheMap) { _, hasIt in
            // No map on the phone to fill: its searches stop, rather than run on behind the drive.
            if hasIt {
                streetPlaces.stop()
                indoor.stop()
            }
            // The phone's map is built afresh when the car gives it back, and a fresh map opens
            // on its built-in starting point (lower Manhattan). Seen on 2026-11-15: a trip
            // ended in Florida and the phone came back looking at New York. Give it somewhere
            // to open: where the phone is.
            guard !hasIt else { return }
            // What brought the map back is what it opens on. Its own camera move was sent to a
            // map that did not exist yet, and a new map does not see a starting value change.
            // So it opens there at once, then flies to the framing once the new map is up.
            if let arrival = navigationViewModel.airportArrival {
                viewModel.adoptCamera(MapCamera(centerCoordinate: arrival.destination, distance: VenueArrival.cameraDistance))
            } else if let guide = searchViewModel.activeGuide {
                if let first = guide.stops.first { viewModel.centerCamera(on: first.coordinate) }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    if let current = searchViewModel.activeGuide, current.id == guide.id,
                       searchViewModel.selectedResult == nil { fitGuide(current) }
                }
            } else if let place = searchViewModel.selectedResult {
                viewModel.centerCamera(on: place.coordinate)
            } else if let location = viewModel.currentLocation {
                viewModel.centerCamera(on: location.coordinate)
            }
        }
        .overlay { carTripOverlay }
        // A notice belongs to the trip it happened on. Here, on the screen itself, and not on the
        // map, which is taken away while a car has it: the next trip opened with the last one's.
        .onChange(of: navigationViewModel.isActive) { _, active in if !active { closeTripSearches() } }
        .onChange(of: navigationViewModel.tripGeneration) { _, _ in closeTripSearches() }
        .onChange(of: CarScreen.shared.isConnected) { _, connected in if !connected { phoneMapWhileCar = false } }
        .sheet(isPresented: .constant(isSearchSheetPresented && !usesInlineCard)) {
            searchSheetContent
            // The sheet's real height, not the detent's nominal one: the detents floor at
            // ~430pt, and on a short window the sheet is taller than the fraction suggests.
            // Not while it is going away: a reading from the dismiss animation would outlive the
            // reset and place the next card's buttons off this one.
            .onGeometryChange(for: CGFloat.self) { ($0.size.height / 4).rounded() * 4 } action: {
                if isSearchSheetPresented { liveSheet.value = $0 }
            }
            // How far the card reaches in from its edge, not how wide it is: the docked card sits
            // in from the edge, and its content width alone left the route and credits a margin
            // short. Taken from whichever side the card is on, so it holds whether right-to-left
            // frames come back mirrored or physical; never more than most of the window.
            // The frame is kept and the reach worked out against the current window width
            // (`searchSheetReach`): the sheet's own update can land before the window's on a
            // rotation, and a reach taken then was never corrected.
            // Only its horizontal extent, rounded: the full frame changed with every point of a
            // drag and re-ran this whole screen's body each time.
            .onGeometryChange(for: CGRect.self) { proxy in
                let frame = proxy.frame(in: .global)
                return CGRect(x: frame.minX.rounded(), y: 0, width: frame.width.rounded(), height: 1)
            } action: { frame in
                if isSearchSheetPresented {
                    searchSheetFrame = frame
                    searchSheetFrameWindowWidth = screenWidth
                }
            }
            .presentationDetents(sheetDetents, selection: $searchDetent)
            .background(SheetDetentFollower(detent: searchDetent, animates: !reduceMotion))
            .presentationContentInteraction(directionsViewModel.isActive ? .resizes : .automatic)
            .presentationDragIndicator(.visible)
            .horizontalStatusBarOnDuo(true)
            // Unfolded, the card docks down the leading edge beside the map instead of
            // floating over the middle of it.
            .waypointSheetPlacement(isWide: isWideLayout)
            // Must name a detent that's actually in `sheetDetents` — otherwise the whole map
            // behind the sheet stops receiving touches.
            .presentationBackgroundInteraction(
                .enabled(upThrough: directionsViewModel.isActive ? .directionsRest : .home)
            )
            // No `.presentationSizing(.page)` here: that's an iPad/Mac page-sizing API, and on
            // iPhone it overrode the detents entirely — the home card rendered at nearly full
            // screen height regardless of `.fraction(0.45)` and ran off the bottom edge, clipping
            // the last row. Plain detents let the sheet size itself to the screen properly.
            .interactiveDismissDisabled(true)
            // Chained onto SearchSheet itself, not sibling .sheet() modifiers on MapScreen's own
            // root: the outer SearchSheet sheet is presented essentially the whole time the user
            // isn't actively navigating, so a sibling .sheet() here would be a second *independent*
            // sheet trying to present itself while another already is — the exact "sheet from a
            // sheet" pattern that silently never shows on this SwiftUI version. Presenting instead
            // from the already-open sheet's own content chains it onto the same, single active
            // presentation, which iOS handles correctly.
            // Chained here for the same reason as the steps sheet below: the search sheet is
            // already presented, so a sibling `.sheet` on MapScreen's root would never show.
        }
        .sheet(item: $homeSheet) { sheet in
            switch sheet {
            case .profile:
                ProfileSheet(coordinator: searchViewModel.syncCoordinator, favorites: searchViewModel.favoritesStore, recents: searchViewModel.recentsStore)
            case .mapModes:
                MapModesCard(mode: $mapMode, look: $mapLook, onClose: { homeSheet = nil })
                    .benchAppears("layers")
                    .presentationDragIndicator(.hidden)
                    .presentationBackground(.regularMaterial)
                    .presentationCornerRadius(28)
            }
        }
        .sheet(isPresented: $isSearchingAlongRoute) {
            // Its results are along this trip: another one begun on the car's screen gets none.
            let trip = navigationViewModel.tripGeneration
            SearchAlongRouteSheet(remainingCoordinates: navigationViewModel.remainingCoordinates,
                                  currentLocation: viewModel.currentLocation,
                                  directionsViewModel: directionsViewModel,
                                  favoritesStore: searchViewModel.favoritesStore) { coordinate in
                guard navigationViewModel.isActive, navigationViewModel.tripGeneration == trip else { return }
                navigationViewModel.addStop(coordinate)
            } onSearchAnywhere: {
                // One sheet at a time: the search opens once this one is down.
                isSearchingAlongRoute = false
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    if navigationViewModel.isActive, navigationViewModel.tripGeneration == trip { isAddingNavStop = true }
                }
            }
        }
        // A route preview or a trip beginning cancels a building's address still being looked
        // up; the check before it opens covers one that lands as the route starts.
        .onChange(of: navigationViewModel.isActive || directionsViewModel.isActive) { _, routing in
            guard routing else { return }
            searchViewModel.routeDidStart()
            // The offer was for when nothing else was going on. A drive started and ended on the
            // car's screen, with no map here to show it, left it to come up for a trip long over.
            resumableTrip = nil
        }
        .task {
            let navigation = navigationViewModel, directions = directionsViewModel
            searchViewModel.allowsBuildingSelection = { !navigation.isActive && !directions.isActive }
        }
        .onChange(of: searchViewModel.selectedResult) { _, newValue in
            // Not mid-trip: the driving camera is the one thing on screen a driver is relying on,
            // and a flight off to a place would take it away from them and then have to fight the
            // next fix to get it back.
            guard let newValue, !navigationViewModel.isActive else { return }
            if routesToNextSelection {
                routesToNextSelection = false
                directionsViewModel.start(destination: newValue, from: viewModel.currentLocation)
            }
            // Selecting a place is asking the map to stop watching you and look at something
            // else, which is what Apple does too. Without this the tracking mode is still
            // `.follow`, and the very next GPS fix drags the camera off the place we just flew
            // to and back onto the blue dot.
            trackingMode = .off
            // A building or venue tapped on the map is already in view: the camera stays.
            guard !newValue.keepsCamera else { return }
            // A route to it known from before is drawn and framed by now: flying to the place
            // would leave the map on its end.
            guard !directionsViewModel.hasRoute(to: newValue.coordinate) else { return }
            // On a floor plan the usual 1,200 m is back outside, with the plan gone.
            if newValue.isIndoors, let camera = liveCamera {
                let height = max(screenHeight, 1), docked = isSheetDockedLeading
                let left = docked ? (searchSheetReach ?? dockedCardFallbackEdge) / height : 0
                flyCamera(to: MapViewModel.centre(showing: newValue.coordinate, camera: camera,
                                                  bottom: docked ? 0 : HomeDetent.height(forWindow: screenHeight) / height,
                                                  left: layoutDirection == .rightToLeft ? -left : left),
                          distance: camera.distance, pitch: camera.pitch, heading: camera.heading)
                return
            }
            // 1200m is roughly the 0.01° span the old `centerCamera` call framed this at, so the
            // place lands at the zoom it always did — what changed is how the map gets there.
            flyCamera(to: newValue.coordinate, distance: 1200)
        }
        .onChange(of: searchViewModel.activeGuide?.id) { _, id in
            if id != nil, let guide = searchViewModel.activeGuide, searchViewModel.selectedResult == nil,
               !navigationViewModel.isActive {
                // Looking at the guide now: the next fix went back to the dot.
                trackingMode = .off
                fitGuide(guide)
            }
        }
        .onChange(of: searchViewModel.guideFocusID) { _, id in
            guard let id, searchViewModel.selectedResult == nil, !navigationViewModel.isActive,
                  let stop = searchViewModel.activeGuide?.stops.first(where: { $0.id == id }) else { return }
            trackingMode = .off
            flyCamera(to: stop.coordinate, distance: 1600)
        }
        .onChange(of: mapLook) { _, look in
            UserDefaults.standard.set(look.rawValue, forKey: MapLook.storageKey)
        }
        .onChange(of: mapMode) { _, mode in
            // A screenshot run's debug mode is for that launch only: saved, it became the mode
            // every later launch opened in (a fresh-looking install opening in Transit).
            if MapScreen.persistsMapMode(mode, debugOverride: debugMapModeOverride) {
                debugMapModeOverride = nil
                if storedMapMode != mode.rawValue { storedMapMode = mode.rawValue }
            }
            isImageryUnavailable = false
        }
        // Map Type picked in Settings.
        .onChange(of: storedMapMode) { _, raw in
            if let mode = MapMode(rawValue: raw), mode != mapMode { mapMode = mode }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isImageryUnavailable)
        // New York's bundled stations and bus stops are built in the background as soon as the
        // map could draw them, rather than on the main thread at the first zoom in.
        .onChange(of: drawsSystemwideTransit && (mapCenter.map(SpeedCameraService.isNearNewYorkCity) ?? false),
                  initial: true) { _, nearby in
            if nearby { MTASubwayData.prewarm() }
        }
        .onChange(of: isSearching) { _, searching in
            // Closing the search without picking anything drops a pending directions request.
            if !searching, searchViewModel.selectedResult == nil { routesToNextSelection = false }
        }
        .onChange(of: searchDetent) { old, detent in
            // Pulling the card down is how you ask to see the route, so give the whole thing back
            // rather than leaving the map wherever the expanded card had it. Lifting it from
            // there back to rest keeps the whole route in view above the taller card.
            // Made when the sheet's settled height lands (`SheetAndKeyboardTracking` waits for
            // it to hold still), however late, so the fit is framed against the card where it
            // came to rest; once per settle.
            guard MapOrnamentLayout.detentChangeRefitsRoute(from: old, to: detent),
                  !navigationViewModel.isActive else { return }
            // Down from full height keeps a pan; to or from collapsed asks for the route.
            owesRouteFit(old == .large ? .layout : .explicit)
        }
        .onChange(of: navigationViewModel.isActive, initial: true) { _, active in
            // Both Apple and Google keep the screen on for a trip; Settings can turn it off.
            UIApplication.shared.isIdleTimerDisabled = active && Preferences.keepsScreenAwake()
            // Tower's gates, banners and messages wait until the trip is over.
            RemoteConfigService.shared.isNavigating = active
        }
        .onChange(of: directionsViewModel.isActive) { oldValue, active in
            if active {
                searchDetent = .directionsRest
            } else if oldValue == true {
                searchDetent = .home
                isAddingDirectionsStop = false
                // A fit owed to the directions card is void once it has closed.
                pendingRouteFit.cancel()
                routeFitDeadline?.cancel()
                viewModel.releaseRouteFraming(at: liveCamera)
                // Go and CarPlay already chose the guidance camera. Only a dismissal
                // back to browsing should restore the resting tilt.
                if !directionsViewModel.consumeEndedForCarTrip(), !navigationViewModel.isActive {
                    viewModel.resetTo2D(from: liveCamera)
                }
            }
        }
        .onChange(of: navigationViewModel.tripGeneration, initial: true) { _, _ in
            if navigationViewModel.isActive, navigationViewModel.origin == .carPlay {
                // Started on the car screen: none of the GO button's setup ran here, so do the
                // parts the phone needs to guide alongside it.
                directionsViewModel.endRidePreviewForCarTrip()
                viewModel.navigationUsesRoadCamera = true
                viewModel.navigationIsWalking = false
                // The trip's mute as it stands, not the setting: the driver may already have
                // tapped the car's speaker button before this ran.
                beginTripActivity()
                viewModel.beginBackgroundTracking(driving: true)
                isCameraUserControlled = false
                lastCameraAnimation = .distantPast
                isNavigationNorthUp = Preferences.navigationNorthUp()
                trackingMode = .follow
            }
        }
        .onChange(of: navigationViewModel.isActive) { oldValue, active in
            if active {
                // Open over a card when the car started the drive: the card goes, and these would
                // come up again over the drive.
                lookAround = nil
                isShowingVenueDirectory = false
            }
            if !active && oldValue == true {
                tripShowsLiveCameras = nil
                fasterRoute = nil
                isStepListExpanded = false
                isTripListExpanded = false
                // Every way a trip ends lands here, including the End button on the car screen,
                // so the clean-up can't depend on which button was pressed.
                speedLimitService.reset()
                trafficSignals.setRoute(id: nil, coordinates: [])
                currentRoad.reset()
                cameraAlerts.clear()
                laneGuidance.reset()
                ActiveTripStore.shared.clear()
                liveActivity.end()
                NavigationWidgetDataStore.clear()
                viewModel.endBackgroundTracking()
                navigationNotifications.clear()
                voiceGuidance.stop()
                // The trip is over: Apple Maps goes back to the plain map, not the place
                // you just arrived at, and the tilted driving camera comes back flat and
                // centred on you.
                searchViewModel.clearSelection()
                viewModel.navigationUsesRoadCamera = false
                viewModel.navigationIsWalking = false
                trackingMode = .follow
                // Panned away just before: following again, not only in the button's look.
                isCameraUserControlled = false
                restAfterTrip()
            }
        }
        // Folding or unfolding iPhone Duo resizes the window mid-session, and a launch can land
        // on either screen — a width read once on appear stayed at the inner screen's 950pt on
        // the 466pt outer one and kept the wide layout. This fires on every size change.
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { screenWidth = $0 }
        .onGeometryChange(for: CGFloat.self) {
            WideLayout.windowWidth(contentWidth: $0.size.width, safeAreaInsets: $0.safeAreaInsets)
        } action: { windowWidth = $0 }
        // Folding or unfolding puts the vertical rail back whatever was asked before; ask again.
        .onChange(of: screenWidth) { _, _ in
            DuoStatusBar.reassert()
            // A rotation or fold: the old settled height may be a side card's, not this
            // layout's. Settle it again for the new layout (even at the same height), then
            // frame the route once for it (a panned map is left alone).
            layoutEpoch &+= 1
            if directionsViewModel.isActive, !navigationViewModel.isActive { owesRouteFit(.layout) }
            // A transit trip frames its leg only as the leg changes, so frame it for this shape
            // too, once the map and the card have both taken it.
            transitReframe?.cancel()
            guard isTransitTrip else { return }
            transitReframe = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled, isTransitTrip, !isCameraUserControlled else { return }
                frameTransitLeg(force: true)
            }
        }
        .onChange(of: prefers3DMap) { _, _ in applyPreferredTilt() }
        // The card's frame is kept across a rotation: its reach is worked out against the
        // current width (`searchSheetReach`), and a reset could wipe a reading that landed
        // first. Its height goes when the inline card and the sheet trade places (below).
        .modifier(SheetAndKeyboardTracking(isSheetPresented: isSearchSheetPresented, usesInlineCard: usesInlineCard,
                                           sheetHeight: liveSheet, settledSheetHeight: $settledSheetHeight,
                                           layoutEpoch: layoutEpoch,
                                           horizontalSafeInset: $horizontalSafeInset,
                                           onSettleStarted: { pendingRouteFit.heightStartedSettling() },
                                           onSettleAbandoned: { pendingRouteFit.heightSettleAbandoned() },
                                           onSettled: makeOwedRouteFit(measuredAt:),
                                           sheetFrame: $searchSheetFrame,
                                           keyboardBottomInset: $keyboardBottomSafeArea,
                                           keyboardFreeBottomInset: $keyboardFreeBottomSafeArea))
        .background {
            GeometryReader { proxy in
                Color.clear.onAppear {
                    screenHeight = proxy.size.height
                    topSafeArea = proxy.safeAreaInsets.top
                    bottomSafeArea = proxy.safeAreaInsets.bottom
                }
                // The tab bar comes and goes with the sheet and with navigation, and the bottom
                // inset moves with it; a value read once on appear would keep the tab bar's.
                .onChange(of: proxy.safeAreaInsets.bottom) { _, bottom in bottomSafeArea = bottom }
                // The top inset moves too: asking for iPhone Duo's horizontal status bar swaps a
                // side rail for a top strip after this view has appeared.
                .onChange(of: proxy.safeAreaInsets.top) { _, top in topSafeArea = top }
                .onChange(of: proxy.size.height) { _, height in screenHeight = height }
                .onChange(of: proxy.safeAreaInsets.leading, initial: true) { _, leading in leadingSafeInset = leading }
                .onChange(of: proxy.safeAreaInsets.trailing, initial: true) { _, trailing in
                    railWidth = trailing
                    if trailing > 20, !isWideLayout, !Self.debugRegularPhone { hasStatusRail = true }
                    // The rail coming back while a card is up means a fold reset it: ask
                    // again. Once granted the inset drops to nothing, so this can't loop.
                    if trailing > 20, DuoStatusBar.isHorizontal { DuoStatusBar.reassert() }
                }
                // Refolding reports the rail's inset before the width shrinks, so the inset
                // change alone missed it and the card came back as a system sheet (which
                // keeps the rail and shifts under it). Decide again once the width is known.
                .onChange(of: isWideLayout) { _, wide in
                    if wide { hasStatusRail = false } else if railWidth > 20, !Self.debugRegularPhone { hasStatusRail = true }
                }
            }
        }
    }

    /// How much room the bottom controls need to clear whatever is docked below them — the
    /// driving bar, or the transit card when a transit trip is running.
    private var bottomControlClearance: CGFloat {
        (isTransitTrip ? transitCardHeight : navBarHeight) + 14 + (showsLiveCameraDock ? liveCameraDockHeight : 0)
    }

    private var isTransitTrip: Bool { navigationViewModel.route.map { !$0.transitSteps.isEmpty } ?? false }

    /// Bottom edge of the turn banner in the trip overlay's own (safe-area) space.
    private var navigationBannerBottom: CGFloat {
        max(0, navBannerHeight + (usesCornerBanner ? Self.cornerBannerTopMargin - topSafeArea : 0) + bannerTopGap)
    }

    /// Extra room above the banner beside the rail or on a wide window, where the window can
    /// report little or no top inset (the unfolded Duo on its side reports none, and the
    /// banner touched the top edge of the glass). The rail column is never wide, and neither
    /// uses the corner banner with a short top inset, so this never adds up with the others.
    private var bannerTopGap: CGFloat {
        usesRailColumn || isWideLayout ? max(0, Self.cornerBannerTopMargin - topSafeArea) : 0
    }

    /// Whether the floating trip buttons (three stacked on the right) have room between the
    /// turn banner and the trip card. With the card pulled up on a short screen they don't.
    private var navigationControlsFit: Bool {
        // With the trip buttons in the rail's column, or beside the card, only the location
        // button is left here.
        !isTripListExpanded && fitsAboveTripCard(buttonsOnStatusColumn || buttonsBesideCard ? 56 : navSideButtonsHeight + 4)
    }

    private func fitsAboveTripCard(_ height: CGFloat) -> Bool {
        screenHeight - bottomControlClearance - height >= tripTopCoverage + 6
    }

    /// A phone on its side: the banner and the trip card keep to the leading side, one over the
    /// other with no height between them for the trip buttons, which stand clear of both.
    private var buttonsBesideCard: Bool {
        !buttonsOnStatusColumn && !fitsAboveTripCard(navSideButtonsHeight + 4) && MapOrnamentLayout.tripButtonsBesideBar(
            isWide: isWideLayout, windowWidth: screenWidth, tripBarWidth: Self.wideNavigationWidth,
            buttonColumnWidth: Self.navSideButtonSize)
    }

    private var besideCardBottom: CGFloat {
        MapOrnamentLayout.tripButtonsBesideBarBottom(creditsBeside: MapOrnamentLayout.tripCreditsBesideBar(
            isWide: isWideLayout, windowWidth: screenWidth, tripBarWidth: Self.wideNavigationWidth))
    }

    /// The safe height the pulled-up trip list has. On the closed Duo the rail turns into a bar
    /// across the top as the list comes up, which takes this much more: allowed for before it
    /// does, or the card grew one height under the finger and shrank to another when let go.
    private var tripListWindow: CGFloat {
        usesRailColumn ? screenHeight - max(0, Self.duoStatusBarHeight - topSafeArea) : screenHeight
    }
    private static let duoStatusBarHeight: CGFloat = 82

    /// What stands across the top of the trip screen: the turn banner, or on a transit trip, which
    /// has none, the offline line when it shows. Counting the driving banner there hid the trip
    /// buttons on every phone on its side.
    private var tripTopCoverage: CGFloat {
        guard isTransitTrip else { return navigationBannerBottom }
        return networkMonitor.isConnected ? 0 : bannerTopGap + Self.offlineLineHeight
    }
    private static let offlineLineHeight: CGFloat = 54

    /// Closed iPhone Duo, mid-trip, with the status rail down the right edge: the trip buttons
    /// stand in the rail's column under the clock, where Apple Maps puts them.
    private var usesRailColumn: Bool {
        navigationViewModel.isActive && railWidth > 20 && !isWideLayout && !Self.debugRegularPhone
    }

    /// A card up on a wide window: the credits go in the bottom-right corner under the location
    /// and map-mode column (`MapOrnamentLayout.browsingCreditsInCorner`). Not over the search
    /// page, which keeps them past its panel, and not on the home screen, whose tab bar holds
    /// that corner.
    /// A card not yet measured counts as docked only beside the Duo's status column: on an
    /// iPhone on its side the card may come up centred, and the credits flashed into the corner
    /// for a frame before it was measured.
    private var browsingCreditsInCorner: Bool {
        let docked = searchSheetReach.map { $0 > 0 }
            ?? (isSheetDockedLeading && MapOrnamentLayout.hasStatusColumn(safeLeading: leadingSafeInset, safeTrailing: railWidth))
        return !isShowingSearchScreen && !navigationViewModel.isActive
            && MapOrnamentLayout.browsingCreditsInCorner(
                isWide: isWideLayout, hasCard: isSearchSheetPresented, dockedLeading: docked,
                windowDocksCards: MapOrnamentLayout.windowDocksCards(width: screenWidth, height: screenHeight),
                fullHeightCard: searchDetent == .large, keyboardUp: keyboardOrnamentLift > 0)
    }

    /// With a card up, the location and map-mode column stands in the open Duo's status column
    /// under its clock, as the trip buttons do (`buttonsOnStatusColumn`); left inside the safe
    /// area it floated a column's width in from the edge.
    private var browseColumnOnStatusColumn: Bool {
        browsingCreditsInCorner && layoutDirection == .leftToRight && !Self.debugRegularPhone
            && MapOrnamentLayout.hasStatusColumn(safeLeading: leadingSafeInset, safeTrailing: railWidth)
    }

    /// The location and map-mode pair's width (and the compass's above it).
    private static let browseColumnWidth: CGFloat = 48
    /// The home screen's column: as wide as its Directions button.
    private static let homeColumnWidth: CGFloat = 58

    /// Mid-trip, the trip buttons stand in the status column under its clock: closed beside the
    /// rail (`usesRailColumn`), and open too, where the column runs down the trailing edge of
    /// the whole inner display. Left inside the safe area they floated a column's width (about
    /// 80pt) in from it, in the middle of the map. A notch or the Dynamic Island, on a phone on
    /// its side, reserves both sides and keeps them in the safe area.
    /// Left to right only: the reach across the column below is measured on the physical right,
    /// and right to left the buttons stand on the left, away from the column. An inset that
    /// isn't one-sided on the trailing edge (the column, if the phone ever puts it on the leading
    /// side) also keeps them in the safe area, where they were before.
    /// Upright phone mid-trip: the credits sit bottom left above the recenter button.
    private var navigationCreditsAboveRecenter: Bool {
        MapOrnamentLayout.tripCreditsAboveRecenter(isWide: isWideLayout, onTransitCard: isTransitTrip,
                                                   buttonsOnBar: !buttonsOnStatusColumn && navigationControlsFit)
    }

    /// Not when the column has grown so far that they no longer fit in line with it: they then
    /// stand beside it, in the safe area, if they fit there.
    private var buttonsOnStatusColumn: Bool {
        lineUpWithStatusColumn && !(railButtonsSpot.isCrowded && fitBesideStatusColumn)
    }

    private var lineUpWithStatusColumn: Bool {
        usesRailColumn || (navigationViewModel.isActive && isWideLayout && !Self.debugRegularPhone
            && layoutDirection == .leftToRight
            && MapOrnamentLayout.hasStatusColumn(safeLeading: leadingSafeInset, safeTrailing: railWidth))
    }

    private var fitBesideStatusColumn: Bool {
        fitsAboveTripCard(navSideButtonsHeight + 4) || MapOrnamentLayout.tripButtonsBesideBar(
            isWide: isWideLayout, windowWidth: screenWidth, tripBarWidth: Self.wideNavigationWidth,
            buttonColumnWidth: Self.navSideButtonSize)
    }

    /// Top of the trip buttons in the trip overlay's (safe-area) space: just under what iOS keeps
    /// for the status column (`StatusColumnReader`). The column grows with what it shows (music
    /// or a Live Activity in the Dynamic Island, a location arrow, a recording dot), and fixed
    /// heights left the buttons against its signal ring. They stay as the least, for before it
    /// has been read.
    private var railButtonsTop: CGFloat { railButtonsSpot.top }
    private var railButtonsSpot: StatusColumnReader.TripButtonsSpot {
        StatusColumnReader.tripButtons(
            column: statusColumn, least: usesRailColumn ? Self.railContentHeight : Self.openRailContentHeight,
            safeTop: topSafeArea, height: navSideButtonsHeight, foot: screenHeight - bottomControlClearance, isWide: isWideLayout)
    }
    private static let railContentHeight: CGFloat = 172
    private static let openRailContentHeight: CGFloat = 124

    /// The window's full width, safe area or not. Asked of UIKit because every SwiftUI
    /// measurement on this screen is taken inside the safe area, which is the thing in doubt.
    private static func windowWidth(fallback proxy: GeometryProxy) -> CGFloat {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
            .flatMap(\.windows)
        if let width = (windows.first(where: \.isKeyWindow) ?? windows.first)?.bounds.width, width > 0 {
            return width
        }
        return proxy.size.width + proxy.safeAreaInsets.leading + proxy.safeAreaInsets.trailing
    }
    /// Room left for the rail beside the turn banner (the banner adds 10pt of its own).
    private static let railBannerTrailing: CGFloat = 80
    /// The trip buttons' column as shown: no report button off the road.
    private var navSideButtonsHeight: CGFloat {
        let count: CGFloat = tripMode == .automobile ? 3 : 2
        return Self.navSideButtonSize * count + Self.navSideButtonGap * (count - 1)
    }

    private var railButtonsFit: Bool { !isTripListExpanded && railButtonsSpot.fits }

    /// The speed-limit sign hangs under the banner; with the card pulled up it was half
    /// hidden behind the card's top edge.
    private var speedLimitSignFits: Bool {
        navigationBannerBottom + speedSignHeight <= screenHeight - bottomControlClearance
    }

    /// Wide enough for the search page to sit beside the map rather than over it.
    private var isWideLayout: Bool { WideLayout.isWide(windowWidth: windowWidth) }

    /// Edge margin for floating controls on a wide window, clear of the display's rounded corners.
    private static let wideCornerInset: CGFloat = 28

    /// Width of the search page, and of the home pill and chips, on a wide window.
    private static let widePanelWidth: CGFloat = 400
    /// The horizontal status pill on iPhone Duo's closed screen, which the safe area doesn't report.
    private static let duoStatusClusterHeight: CGFloat = 70
    /// The search page on iPhone Duo's open display: a little over half the window, so two
    /// photo cards sit side by side at a real size and the map still shows where they are. A
    /// 400pt panel boxed the grid in and wasted the rest of the screen.
    private var wideSearchPanelWidth: CGFloat { min(600, max(Self.widePanelWidth, screenWidth * 0.6)) }

    /// Width of the turn banner and the trip bar on a wide window.
    private static let wideNavigationWidth: CGFloat = 520

    /// Title bar + cards of `GuideMapStrip`, so the Mapbox credits ride above it.
    /// Measured: larger text makes the cards taller.
    @State private var guideStripHeight: CGFloat = 154

    /// Room the bottom-left controls leave above the tab bar for Mapbox's wordmark/(i) and the
    /// scale bar, so 3D, Look Around, the floor picker and "Browse" never sit on top of them.
    private static let creditsClearance: CGFloat = 62

    /// Frames every stop of a guide, then follows the strip: swiping to a card flies to its pin.
    private func fitGuide(_ guide: ActiveGuide) {
        let points = guide.stops.map(\.coordinate)
        guard let first = points.first else { return }
        var minLat = first.latitude, maxLat = first.latitude, minLon = first.longitude, maxLon = first.longitude
        for point in points {
            minLat = min(minLat, point.latitude); maxLat = max(maxLat, point.latitude)
            minLon = min(minLon, point.longitude); maxLon = max(maxLon, point.longitude)
        }
        let diagonal = CLLocation(latitude: minLat, longitude: minLon)
            .distance(from: CLLocation(latitude: maxLat, longitude: maxLon))
        // Centre a touch south of the middle so the strip doesn't sit on the nearest pins.
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2 - (maxLat - minLat) * 0.12,
                                            longitude: (minLon + maxLon) / 2)
        flyCamera(to: center, distance: min(max(diagonal * 1.7, 1800), 60_000))
    }

    /// Trees stand wherever the map shows its other 3D objects: not on the flat transit map,
    /// not over a floor plan, and not on satellite, which has the real ones.
    private var showsTrees: Bool {
        let mode = navigationViewModel.isActive ? (tripMode == .automobile ? MapMode.driving : .explore) : mapMode
        return mode != .transit && mode != .satellite
            && !(indoor.drawsOwnFloorPlan || airportIndoor.isShowing)
            && RemoteFlags.allows(.mapTrees)
    }

    /// Our trees and the green ground under them, unless switched off in Settings → Map.
    private var drawsTrees: Bool { showsTrees && showsTreesSetting }
    /// The buildings Mapbox lacks stand with its own 3D buildings, and go when they're off.
    private var drawsExtraBuildings: Bool { showsTrees && shows3DBuildings }

    /// The mode that decides driving-only behaviour (speed sign, cameras, lanes, road widths).
    /// During a trip it's the trip's own mode, not the directions card's: a drive started on the
    /// car screen while the phone showed a Ride preview is still a drive.
    private var tripMode: DirectionsViewModel.Mode {
        navigationViewModel.isActive ? navigationViewModel.travelMode : directionsViewModel.mode
    }

    /// Ends the trip from the phone, whichever screen the button was on.
    private func endRoute() { endTrip(parksCar: true) }

    /// `parksCar` false: ended by an account change, which leaves no pin.
    private func endTrip(parksCar: Bool) {
        if parksCar {
            navigationViewModel.finishParking(at: viewModel.currentLocation)
        }
        navigationViewModel.end()
        speedLimitService.reset()
        laneGuidance.reset()
        ActiveTripStore.shared.clear()
        liveActivity.end()
        NavigationWidgetDataStore.clear()
        viewModel.endBackgroundTracking()
        navigationNotifications.clear()
    }

    /// The notice where the guidance stack cannot carry it. While a car has the map the phone
    /// shows the turn list over everything: the notice goes at its foot, in room the list keeps
    /// clear above End Route. With the trip list pulled up the guidance stack is hidden: the
    /// notice goes over the top. Otherwise it is a row of the stack (see `navigationOverlay`).
    /// The phone's turn list while a car has the map, with the failed-stop notice over it.
    @ViewBuilder
    private var carTripOverlay: some View {
        ZStack {
            if carHasTheMap {
                CarTripPhoneView(extraBottomInset: stopNotice == nil ? 0 : 72,
                                 navigation: navigationViewModel, onEndRoute: endRoute)
                    .transition(.opacity)
            }
            stopNoticeOverlay
        }
    }

    @ViewBuilder
    private var stopNoticeOverlay: some View {
        if let stopNotice, navigationViewModel.isActive {
            if carHasTheMap {
                stopNoticeLabel(stopNotice)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 84)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if isTripListExpanded {
                stopNoticeLabel(stopNotice)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    /// The failed-stop notice. One per failure (`id`); timed by `showStopNotice`.
    private func stopNoticeLabel(_ notice: StopNotice) -> some View {
        Label(notice.text, systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline.weight(.semibold))
            .lineLimit(2)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
            .accessibilityIdentifier("stopNotice")
    }

    private func clearStopNotice() {
        stopNoticeTimer?.cancel()
        stopNoticeTimer = nil
        stopNotice = nil
    }

    /// Puts a notice up for five seconds. Timed here, not on the label: the label moves between
    /// places (a car connecting, the trip list opening) and a timer on it started again each time.
    private func showStopNotice(_ text: String) {
        let notice = StopNotice(text: text)
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { stopNotice = notice }
        stopNoticeTimer?.cancel()
        stopNoticeTimer = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, stopNotice?.id == notice.id else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { stopNotice = nil }
        }
    }

    /// True while a drive is running with a car screen connected. The car draws the map then,
    /// and the phone shows the turn list (`CarTripPhoneView`) with no map under it: the map view
    /// is taken out of the screen, not hidden, so nothing is drawn for it at all.
    /// A car is connected, nothing is under way on the phone, and the phone's map was not asked
    /// for: the car draws the only map. Two Mapbox maps drawing at once on the main thread is
    /// what froze the car screen before, and launching on the car with the phone awake did that
    /// until a trip started. As Apple Maps does, the phone says the map is on the car; a search,
    /// a place card or directions bring the phone's map back, as does its button.
    private var carIsShowingTheMap: Bool {
        CarScreen.shared.isConnected && !phoneMapWhileCar && !navigationViewModel.isActive
            && !isShowingSearchScreen && !isSearching && searchViewModel.selectedResult == nil && !directionsViewModel.isActive
            && searchViewModel.activeGuide == nil
    }

    private var carHasTheMap: Bool {
        CarScreen.shared.isConnected && navigationViewModel.isActive && navigationViewModel.isDrivingTrip
    }

    /// The style under the trip or the card. A transit itinerary, previewed or under way, lies on
    /// the muted Transit base as in Apple Maps; Satellite stays Satellite until the trip starts.
    private var surfaceMode: MapMode {
        if navigationViewModel.isActive { return tripMode == .automobile ? .driving : (isTransitTrip ? .transit : .explore) }
        return mapMode == .explore && drawsTransitItinerary ? .transit : mapMode
    }

    private var drawsTransitItinerary: Bool {
        directionsViewModel.isActive && directionsViewModel.mode == .transit
            && directionsViewModel.selectedRoute?.transitSegments.isEmpty == false
    }

    /// The buses serving the ride being waited for or ridden, in the colour its line is drawn in.
    private var liveBusContent: LiveBusContent {
        guard navigationViewModel.isActive, isTransitTrip, !busRealtime.buses.isEmpty,
              let route = navigationViewModel.route, let ride = navigationViewModel.currentRide ?? navigationViewModel.upcomingRide,
              let segment = route.transitSegments.first(where: { segment in
                  segment.rideIndex.map { route.transitSteps.indices.contains($0) && route.transitSteps[$0].id == ride.id } ?? false
              }) else { return LiveBusContent() }
        let hex = UIColor(segment.color).hexString.replacingOccurrences(of: "#", with: "")
        return LiveBusContent(buses: busRealtime.buses,
                              color: TransitRouteContent.drawn(hex, isDark: mapLook.drawsDark(in: colorScheme)),
                              ridePath: segment.drawnCoordinates ?? segment.coordinates, rideID: ride.id)
    }

    private var spokenItineraryStops: [TransitStationDot] {
        let route = navigationViewModel.isActive ? navigationViewModel.route : (drawsTransitItinerary ? directionsViewModel.selectedRoute : nil)
        return route?.transitStationDots.filter(\.isMajor) ?? []
    }

    /// The trip's itinerary, dimmed behind the rider, else the one the card has selected.
    private var transitRouteContent: TransitRouteContent {
        let isDark = mapLook.drawsDark(in: colorScheme)
        if navigationViewModel.isActive {
            return transitRouteCache.content(for: navigationViewModel.route, progress: navigationViewModel.progressIndex, isDark: isDark)
        }
        return transitRouteCache.content(for: drawsTransitItinerary ? directionsViewModel.selectedRoute : nil, progress: nil, isDark: isDark)
    }

    /// Satellite can't draw. Not over the search page.
    private var showsImageryNotice: Bool {
        isImageryUnavailable && mapMode == .satellite && !navigationViewModel.isActive && !isShowingSearchScreen
    }

    private var showsTopNotice: Bool {
        showsImageryNotice || (!networkMonitor.isConnected && !navigationViewModel.isActive)
    }

    /// The one notice at the top of the browsing map. Offline with Satellite on is both notices
    /// at once, and they covered each other: the satellite one then says why as well, and keeps
    /// its way out (Use Explore).
    private var topNotice: some View {
        VStack(spacing: 0) {
            Group {
                if showsImageryNotice {
                    ImageryUnavailableBanner(isOffline: !networkMonitor.isConnected) {
                        mapMode = .explore
                    }
                } else {
                    OfflineBanner(sideInset: topNoticeLeading > 0 || topNoticeTrailing > 0 ? 12 : 40)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topNoticeHeight = $0 }
            .padding(.top, isSearchSheetPresented ? 8 : homeChromeHeight + 8)
            // Beside a card docked down the leading edge, not under it.
            .padding(.leading, topNoticeLeading)
            .padding(.trailing, topNoticeTrailing)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var topNoticeLeading: CGFloat {
        isSheetDockedLeading && isSearchSheetPresented ? searchSheetReach ?? dockedCardFallbackEdge : 0
    }

    /// Over the short map a card leaves (closed iPhone Duo) the location and map-mode pair can't
    /// step down for the notice, so the notice stops short of them.
    private var topNoticeTrailing: CGFloat {
        isSearchSheetPresented && !mapShowsAboveSheet ? Self.browseColumnWidth + 8 : 0
    }

    /// How far everything under the search pill steps down for the notice: its height and a gap.
    private var topNoticeClearance: CGFloat { showsTopNotice ? topNoticeHeight + 8 : 0 }

    private var mapSurface: some View {
        // Read the fill-ins during SwiftUI's view update: Mapbox evaluates its content later,
        // outside observation, so fill-ins that changed alone never reached the map.
        let streetLayer: StreetPlaceLayers.Content? = allowsStreetPlaces
            ? streetPlaces.layerContent(dark: mapLook.drawsDark(in: colorScheme)) : nil
        return MapboxMapSurface(
            position: viewModel.cameraPosition,
            fitRevision: viewModel.fitRevision,
            layoutRefitRevision: layoutRefitRevision,
            layoutFitOwed: pendingRouteFit.pending != nil,
            flight: cameraFlight,
            mode: surfaceMode,
            look: mapLook,
            bottomCoverage: navigationViewModel.isActive ? bottomControlClearance + bottomSafeArea : screenHeight * sheetCoveredFraction,
            navigationBottomLimit: showsLiveCameraDock && liveCameras.open != nil ? NavigationCameraLayout.pictureBottomLimit : NavigationCameraLayout.bottomLimit,
            cameraEaseDuration: navigationViewModel.isActive ? 0.9 : (trackingMode == .off ? 0.4 : 0.6),
            // A closure, read by the map in a view of its own: see `MapboxMapSurface.puckSource`.
            puckSource: { puckState },
            puckIsNavigating: navigationViewModel.isActive && hasFix,
            frameRateCap: mapFrameRateCap,
            liveRoute: liveRoute,
            cameraPins: { cameraPinsContent },
            transit: { transitMap.content },
            transitRoute: { transitRouteContent },
            liveBuses: { liveBusContent },
            liveCameras: { liveCameraMarks },
            onSelectLiveCamera: selectLiveCamera,
            onOpenLiveCameraCount: { coordinate, distance in
                Haptics.tap()
                trackingMode = .off
                flyCamera(to: coordinate, distance: distance)
            },
            hidesPlaceLabels: drawsSystemwideTransit && !transitMap.stations.isEmpty
                && (currentCamera?.distance ?? .infinity) < TransitNetwork.stationNamesMaxCameraDistance,
            flattenBuildings: indoor.drawsOwnFloorPlan || airportIndoor.isShowing,
            airportRoads: drawsAirportApron && indoor.isPlanShown ? (mapLook.drawsDark(in: colorScheme) ? .night : .day) : nil,
            // Venues replace the style's places with their own directory. On the street the
            // style keeps its places and the street search only fills in around them.
            hidesStylePlaces: drawsVenuePlaces,
            hidesStyleTransitLabels: drawsAirportGround,
            // A transit trip is framed leg by leg (`frameTransitLeg`), not followed.
            // The glide driver sleeps until a fix. Apply the route camera directly until then.
            glide: MapboxGlideLifecycle.canFollow(hasFix: hasFix, tracking: trackingMode != .off,
                                                   userControlled: isCameraUserControlled,
                                                   reduceMotion: reduceMotion, transit: isTransitTrip),
            followsPuck: navigationViewModel.isActive && !isCameraUserControlled && !isTransitTrip,
            courseUp: navigationViewModel.isActive && !isNavigationNorthUp,
            showsTraffic: showsTrafficSetting && RemoteFlags.allows(.trafficColoring),
            trees: drawsTrees ? treeCover.cover : nil,
            greenery: drawsTrees ? greenCover.cover : nil,
            extraBuildings: drawsExtraBuildings ? buildingFootprints.buildings : nil,
            shows3DBuildings: shows3DBuildings,
            showsStyleTrees: showsTreesSetting,
            widensRoads: navigationViewModel.isActive && tripMode == .automobile,
            topCoverage: navBannerHeight + (usesCornerBanner ? Self.cornerBannerTopMargin : topSafeArea) + bannerTopGap + 8,
            // Unfolded Duo: the card docked down the leading edge covered half the route it framed.
            leadingCoverage: isSheetDockedLeading && isSearchSheetPresented
                ? (searchSheetReach ?? dockedCardFallbackEdge) : 0,
            refitsFramedRoute: directionsViewModel.isActive && !navigationViewModel.isActive,
            ornamentBottomInset: max(keyboardOrnamentLift, isSearchSheetPresented
                ? screenHeight * sheetCoveredFraction + 8
                : (searchViewModel.activeGuide != nil ? 8 + guideStripHeight
                   : 8 + (showsLiveCameraDock && !isWideLayout ? liveCameraDockHeight : 0))),
            ornamentLeadingInset: ornamentLeadingInset,
            // Measured from the map's safe area (Mapbox pins ornaments to its layout guide), so
            // 8 already clears the home indicator on an iPhone on its side. Above the transit
            // card when one is up (its measured height includes its gap off the safe area).
            navigationOrnamentBottom: navigationCreditsAboveRecenter
                ? MapOrnamentLayout.recenterCreditsBottom(buttonBottom: bottomControlClearance)
                : MapOrnamentLayout.tripCreditsBottom(
                isWide: isWideLayout, windowWidth: screenWidth, tripBarWidth: Self.wideNavigationWidth,
                transitCardTop: isTransitTrip ? transitCardHeight : nil,
                // Standing on the trip bar, the buttons fill the corner above it: the credits
                // go on top of them rather than under the bottom one.
                buttonColumnTop: !buttonsOnStatusColumn && !buttonsBesideCard && navigationControlsFit
                    ? bottomControlClearance + navSideButtonsHeight : nil),
            navigationOrnamentTrailingInset: MapOrnamentLayout.tripCreditsTrailingInset(
                onTransitCard: isTransitTrip && !MapOrnamentLayout.tripCreditsBesideBar(
                    isWide: isWideLayout, windowWidth: screenWidth, tripBarWidth: Self.wideNavigationWidth),
                buttonsBeside: buttonsBesideCard || (!buttonsOnStatusColumn && navigationControlsFit),
                buttonColumnWidth: Self.navSideButtonSize),
            // The credits line up with the trip buttons mid-trip, else the location and
            // map-mode column beside a card.
            trailingColumnWidth: navigationViewModel.isActive ? Self.navSideButtonSize : Self.browseColumnWidth,
            trailingColumnMargin: navigationViewModel.isActive ? MapOrnamentLayout.buttonColumnMargin : Self.wideCornerInset,
            trailingColumnOnStatusColumn: navigationViewModel.isActive ? buttonsOnStatusColumn : browseColumnOnStatusColumn,
            trailingSafeInset: railWidth,
            // The location and map-mode column stands beside a route framed on a narrow window.
            // Its margin and half the destination's name count too.
            trailingCoverage: isRouteOverviewNarrow ? Self.browseColumnWidth + 32 : 0,
            browsingCreditsInCorner: browsingCreditsInCorner,
            navigationCreditsLeading: navigationViewModel.isActive && navigationCreditsAboveRecenter,
            onImageryUnavailable: { if mapMode == .satellite { isImageryUnavailable = true } },
            onCameraChange: updateMapCamera,
            onCameraMoved: { [movingCamera] in movingCamera.camera = $0 },
            onBearingChange: { bearing in
                guard bearing != liveBearing.degrees else { return }
                // Rotations are commanded "the short way round from where the map is", so a
                // stale heading sent the next turn the long way: commands read `liveCamera`,
                // which carries this bearing. `currentCamera` itself is left alone; the screen's
                // `body` reads it, and rewriting it every couple of degrees re-ran all of it.
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { liveBearing.degrees = bearing }
            },
            onGesture: {
                commandedPitchUntil = .distantPast
                askedCameraUntil = .distantPast
                trackingMode = .off
                isCameraUserControlled = true
                scheduleRouteTrackingResume()
                // Invalidate a flight's delayed reconciliation when a gesture interrupts it.
                cameraFlightToken += 1
                cameraFlightEndsAt = .distantPast
            },
            onSelectPlace: { searchViewModel.selectMapItem($0) },
            onSelectIndoorPlace: { item, properties in
                let floor = properties?["floor_id"]??.string
                searchViewModel.selectMapItem(
                    item, isIndoors: true, isFacility: MapboxIndoorSelection.isFacility(properties),
                    airportSpot: AirportSpot(place: MapboxIndoorLayers.place(for: properties),
                                             whereabouts: floor.flatMap {
                                                 airportIndoor.whereabouts(ofFloor: $0, structureID: properties?["structure_id"]??.string,
                                                                           at: item.location.coordinate)
                                             }))
            },
            onSelectBuilding: { searchViewModel.selectBuilding(at: $0) },
            // Moving the map outdates a building's address still being looked up. A tap doesn't:
            // Mapbox reports it after the tap's own handler has started the lookup.
            onMapMoveGesture: {
                searchViewModel.cancelBuildingLookup()
                mapPans.count += 1
            },
            onSelectVenue: { searchViewModel.selectMapItem($0, keepsCamera: true) },
            venueAt: { venueTargets.venue(at: $0, zoom: $1) },
            hasOpenCard: searchViewModel.selectedResult != nil,
            // A near-miss on a result pin would open the building under it and replace the
            // search with its address; elsewhere a loaded list doesn't block building taps.
            pinCoordinates: searchViewModel.categoryPins.map { $0.mapItem.location.coordinate },
            planHolds: { indoor.planHolds($0, zoom: $1) },
            onEmptyTap: { searchViewModel.cancelBuildingLookup() },
            allowsBuildingTaps: !navigationViewModel.isActive && !directionsViewModel.isActive,
            onTeardown: { searchViewModel.cancelBuildingLookup() },
            onBaseMapPlaces: baseMapPlacesReader,
            onStreetCamera: { center, distance in
                streetPlaces.cameraChanged(center: center, distance: distance, enabled: allowsStreetPlaces)
            },
            // A camera following the dot never settles: zooming in on a venue while following
            // must still take you inside (and out again), so indoor also hears the live camera.
            // Not on a trip or a route preview: the navigation camera sits well inside indoor
            // range, and venues along a drive are not to be loaded or drawn.
            onLiveCamera: navigationViewModel.isActive || directionsViewModel.isActive ? nil : { center, distance in
                indoor.cameraMoving(center: center, distance: distance)
            },
            // The map's own height, not the screen's: the plan's fade is worked out from it.
            onViewportHeight: { indoor.viewportHeight = $0 },
            onFillInsStale: { streetPlaces.setFillInsSuspended(true) },
            startingCamera: Self.startingCamera,
            onIndoorBackRooms: { airportIndoor.backRoomsRead($0) },
            onIndoorData: { floors, structures in
                airportIndoor.update(floors: floors, structures: structures, center: mapCenter)
                mapboxStructures = structures
                // Only while the camera is close enough for floor tiles; further out an empty list
                // would read as "Mapbox has nothing here".
                if indoor.isInIndoorRange {
                    reportMapboxCoverage()
                    if let mapCenter, indoor.mapboxReportCenter.map({ $0.latitude != mapCenter.latitude || $0.longitude != mapCenter.longitude }) ?? true {
                        indoor.mapboxReportCenter = mapCenter
                    }
                }
                // Any airport Mapbox maps inside gets a directory and a Browse button, listed
                // or not: the building names carry the airport code.
                indoor.airportHint = airportIndoor.structure.flatMap {
                    KnownVenue.airport(fromStructureName: $0.name, center: $0.center)
                }
                // The terminal may only become known once its tiles load, after the fix that
                // put us in it.
                if let location = viewModel.currentLocation { openVenueIfArrived(location) }
            },
            onIndoorReadFailed: {
                // Unknown again: at an airport our plan waits rather than risk drawing over Mapbox's.
                indoor.mapboxStructureCenters = nil
            },
            indoorProbe: indoor.mapboxProbe(floorIDs: airportIndoor.visibleFloorIDs),
            onIndoorProbe: { probe, drawn in indoor.mapboxProbeAnswered(probe, drawn: drawn) },
            indoorPlace: airportIndoor.placeQuery,
            onIndoorPlace: { query, matches in airportIndoor.placeFound(query, matches: matches) },
            readsIndoorLabels: (isShowingVenueDirectory && indoor.isAtAirport) || navigationViewModel.airportArrival != nil,
            onIndoorLabels: { airportIndoor.labelsRead($0) }
        ) {
            mapOverlays(streetLayer: streetLayer)
        }
        #if DEBUG
        // UI audits on iPhone Duo: the map's accessibility tree is big enough that XCTest's
        // snapshots time out, so a launch argument hides it from the automation.
        .accessibilityHidden(ProcessInfo.processInfo.arguments.contains("-WaypointAuditHidesMap"))
        #endif
        .ignoresSafeArea()
        // The vertical status rail goes back to a horizontal bar whenever a card or the search
        // page is up: that's when the right edge is wanted for buttons and content. The window's
        // root is where SwiftUI reads this from; the sheet carries its own copy below.
        .horizontalStatusBarOnDuo(wantsHorizontalStatusBar)
        .task { await VenueDirectory.shared.refreshIfNeeded() }
        .task(id: LookInsideInputs(venues: VenueDirectory.shared.venues, structures: mapboxStructures)) {
            lookInsideLabels = IndoorLookInsideLayer.features(
                IndoorLookInsideLayer.spots(venues: VenueDirectory.shared.venues, structures: mapboxStructures))
        }
        // The plan on screen (or none): its venue's target takes its outline and, up close,
        // hands taps to it.
        .onChange(of: PlanOutlineKey(indoor.shownPlanOutline, name: indoor.knownVenue?.name ?? indoor.venueName,
                                     venues: VenueDirectory.shared.venues.count),
                  initial: true) { _, _ in
            venueTargets.planShown(indoor.shownPlanOutline, name: indoor.knownVenue?.name ?? indoor.venueName, venues: VenueDirectory.shared.venues)
        }
        .onChange(of: airportIndoor.visibleFloorIDs, initial: true) { _, floorIDs in
            indoor.mapboxFloorsChanged(to: floorIDs)
            if indoor.mapboxStructureCenters != nil { reportMapboxCoverage() }
        }
        // Another place picked, directions or a trip: the directory's pick is done with.
        .onChange(of: searchViewModel.selectedResult?.id) { _, id in if id != nil { directoryPick = nil } }
        .onChange(of: directionsViewModel.isActive) { _, active in if active { directoryPick = nil } }
        .onChange(of: navigationViewModel.isActive) { _, active in if active { directoryPick = nil } }
        // A notice belongs to the trip it happened on. Left set, the next trip opened with
        // "Couldn't add that stop" from the last one.
        // A new step is usually a new road: look it up at the next fix, not 70 m later.
        .onChange(of: navigationViewModel.currentStepIndex) { _, index in
            let steps = navigationViewModel.route?.steps ?? []
            let instruction = steps.indices.contains(index - 1) ? steps[index - 1].instruction : nil
            currentRoad.roadChanged(instruction: instruction, at: navigationViewModel.matchedCoordinate)
        }
        .onChange(of: wantsHorizontalStatusBar, initial: true) { _, horizontal in
            DuoStatusBar.set(horizontal: horizontal)
        }
        .onChange(of: scenePhase) { _, phase in
            weatherService.foregroundChanged(phase != .background)
            if phase == .active { DuoStatusBar.reassert() }
            if phase == .background { transitMap.trimForBackground() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            transitMap.trimForBackground()
        }
        .modifier(mapModals(isHost: !isCardSheetUp))
    }

    /// The card is a system sheet, on screen now (not the closed Duo's inline card).
    private var isCardSheetUp: Bool { isSearchSheetPresented && !usesInlineCard }

    /// What the map's own buttons open, presented by whichever is on top, the map or the card's
    /// sheet. UIKit lets a screen present one thing at a time: asked from the map with a card up,
    /// Browse and Look Around did nothing, and then opened by themselves once the card had gone.
    private func mapModals(isHost: Bool) -> MapModals<some View> {
        MapModals(isHost: isHost, isShowingDirectory: $isShowingVenueDirectory, lookAround: $lookAround,
                  resumableTrip: $resumableTrip,
                  isBusy: navigationViewModel.isActive || directionsViewModel.isActive, resume: resume) {
            IndoorDirectoryView(venueName: indoor.directoryTitle, pois: indoor.directoryPOIs,
                                countsFromZeroSettled: indoor.directoryCountsFromZero,
                                currentTerminal: indoor.isAtAirport ? indoor.currentTerminal : nil,
                                mapPlan: indoor.isAtAirport && !indoor.drawsOwnFloorPlan ? airportIndoor : nil) { poi in
                focusDirectoryPlace(poi)
            }
            .benchAppears("directory")
        }
    }

    private func focusDirectoryPlace(_ poi: IndoorPOI) {
        trackingMode = .off
        searchViewModel.pickedOnMap()
        indoor.focus(on: poi)
        directoryPick = poi
        // Where Mapbox draws the terminal, its floor is Mapbox's to change.
        // A floor only guessed (`floorIsGuess`) isn't switched to.
        airportIndoor.focus(at: poi.coordinate, floors: poi.floorIsGuess ? [] : poi.floors, name: poi.name,
                            match: indoor.mapboxBuildingTest(for: poi.coordinate))
        flyCamera(to: poi.coordinate, distance: 220)
    }

    /// A place tapped on the indoor layers opens like any map place.
    private func selectIndoorPlace(_ id: String) {
        guard let poi = indoor.place(withID: id) else { return }
        let item = MKMapItem(location: CLLocation(latitude: poi.coordinate.latitude, longitude: poi.coordinate.longitude), address: nil)
        item.name = poi.name
        let spot = !indoor.isAtAirport ? nil : AirportSpot(place: poi, airport: indoor.knownVenue?.shortName, directory: indoor.directoryPOIs,
                                                           countsFromZeroSettled: indoor.directoryCountsFromZero)
        searchViewModel.selectMapItem(item, isIndoors: true, isFacility: poi.isFacility, airportSpot: spot)
        if searchViewModel.selectedResult?.mapItem === item { tappedUnit = (item, id) }
    }

    /// The airport place with a marker on it: the open card's, else the directory's pick.
    private var markedAirportPlace: (name: String, coordinate: CLLocationCoordinate2D)? {
        if let result = searchViewModel.selectedResult, result.airportSpot != nil { return (result.title, result.coordinate) }
        guard let directoryPick, indoor.isAtAirport, !navigationViewModel.isActive, !directionsViewModel.isActive else { return nil }
        return (directoryPick.name, directoryPick.coordinate)
    }

    @MapboxMaps.MapContentBuilder
    private func mapOverlays(streetLayer: StreetPlaceLayers.Content?) -> some MapboxMaps.MapContent {
        // Airport floor plans from Mapbox. Always present: the tiles only exist at airports and
        // from street-level zoom, and floors are found by reading them.
        // Coloured for the map's light (Profile → Map Light), not the phone's appearance: a dark
        // plan on a Day map (or the reverse) read as grey on grey.
        let dark = mapLook.drawsDark(in: colorScheme)
        MapboxIndoorLayers(phase: airportIndoor.phase, isDark: dark, is3D: is3D, showsApron: mapMode != .satellite,
                           softensBuildings: drawsAirportApron && indoor.isPlanShown && !is3D,
                           softensRoads: drawsAirportApron && indoor.isPlanShown && mapMode != .driving && !directionsViewModel.isActive,
                           showsFarGates: !navigationViewModel.isActive && !directionsViewModel.isActive,
                           backRoomIDs: airportIndoor.backRoomIDs, hiddenID: searchViewModel.selectedResult?.airportSpot?.place.id)
        // The venues' own tap targets, under the plan and its places (hit after them). Empty on
        // a trip or a route preview, as building taps are.
        VenueTargetLayers(content: navigationViewModel.isActive || directionsViewModel.isActive
                                       ? .empty : venueTargets.content)
        // Our floor plan, a mall's places and an airport's ground places stay mounted (empty when
        // not drawn): adding and removing layers re-lays every label, and the venue now comes and
        // goes mid-pinch. Every floor is in the plan's source; the floor shown is a filter, so a
        // floor change only cross-fades (`IndoorPlanLayers`). The directory's pick is named by its
        // marker, not a second time by its own tag.
        // Not on a trip: the drive's camera never reaches the model, so a plan left up would stay.
        IndoorPlanLayers(content: indoor.drawsOwnFloorPlan && !navigationViewModel.isActive
                                      ? indoor.planContent(isDark: dark)
                                      : .empty(prefix: IndoorViewModel.planPrefix, isDark: dark),
                         phase: indoor.planPhase, hiddenID: markedUnitID, is3D: is3D,
                         onSelect: { id in selectIndoorPlace(id) },
                         onEmptyTap: { searchViewModel.cancelBuildingLookup() })
        // Over both plans, so the names round a marked place make way for its marker's.
        AirportPlaceClearing(marked: markedAirportPlace)
        // A mall, a district, a park: no floor plan, so its places are named on the map.
        IndoorPlanLayers(content: drawsVenuePlaces ? indoor.venuePlacesContent(isDark: dark)
                                                   : .empty(prefix: IndoorViewModel.venuePrefix, isDark: dark),
                         phase: IndoorPlanLayers.Phase(current: 0),
                         onSelect: { id in selectIndoorPlace(id) },
                         onEmptyTap: { searchViewModel.cancelBuildingLookup() })
        if let pick = directoryPick, !navigationViewModel.isActive, !directionsViewModel.isActive {
            // The row picked in the directory, named where it is. A gate mapped without a floor
            // (JFK's B30) gives no floor to switch to, and the camera landing on it must still
            // say which one it is.
            MapViewAnnotation(coordinate: pick.coordinate) {
                // A tap on it puts it away.
                Button { directoryPick = nil } label: {
                    if indoor.isAtAirport {
                        AirportPlaceMarker(poi: pick, name: pick.name, isDark: mapLook.drawsDark(in: colorScheme))
                    } else {
                        DirectoryPickMarker(poi: pick)
                    }
                }.buttonStyle(.plain)
            }
            .allowOverlap(true)
            .variableAnchors([ViewAnnotationAnchorConfig(anchor: indoor.isAtAirport ? .center : .bottom)])
            .priority(100)
        }
        // Outside the terminals: garages, AirTrain stops, pick-up curbs and rental cars, named the
        // way Apple Maps names them around an airport.
        IndoorPlanLayers(content: drawsAirportGround ? indoor.groundContent(isDark: dark)
                                                     : .empty(prefix: IndoorViewModel.groundPrefix, isDark: dark),
                         phase: IndoorPlanLayers.Phase(current: 0),
                         onSelect: { id in selectIndoorPlace(id) },
                         onEmptyTap: { searchViewModel.cancelBuildingLookup() })
        if !navigationViewModel.isActive, !directionsViewModel.isActive {
            // Added after the plan layers so it draws, and is hit, above a venue's outline:
            // a tap on the badge steps inside rather than opening the venue's card.
            // A venue from afar: its name and a blue "Look Inside"; a tap steps inside.
            IndoorLookInsideLayer(features: lookInsideLabels, isDark: dark) { coordinate in
                searchViewModel.pickedOnMap()
                Haptics.tap()
                isCameraUserControlled = true
                trackingMode = .off
                // In past where the label fades (`IndoorLookInsideLayer.zoomRange`), so the plan
                // is drawn: from 650 m a tap near that zoom already showed the same view and
                // looked like it did nothing. Its floors open as soon as their button shows.
                floorListOpenRequested = true
                flyCamera(to: coordinate, distance: 350)
                // Not left standing for a venue visited later.
                floorListRequestTimeout?.cancel()
                floorListRequestTimeout = Task {
                    try? await Task.sleep(for: .seconds(10))
                    // A later tap's request has its own ten seconds.
                    if !Task.isCancelled { floorListOpenRequested = false }
                }
            }
        }
        if let streetLayer {
            // Anywhere else, at storefront zoom: the shops Mapbox's own labels leave out, from
            // Apple's place search, drawn among them in the same style. Kept on the map while
            // allowed, empty or not: adding and removing a layer re-lays every label.
            // Coloured for the map's light (Profile → Map Light), not the phone's appearance.
            StreetPlaceLayers(content: streetLayer,
                              zoomBand: streetPlaces.zoomBand) { item in
                searchViewModel.selectMapItem(item)
            }
        }
        // An itinerary's stops are layers too (`MapboxTransitRouteLayers`): where to get on and off,
        // for VoiceOver.
        if isVoiceOverOn {
            ForEvery(spokenItineraryStops) { stop in
                MapViewAnnotation(coordinate: stop.coordinate) {
                    Color.clear.frame(width: 44, height: 44)
                        .accessibilityElement()
                        .accessibilityLabel((stop.role == .board ? "Board at " : "Exit at ") + stop.name)
                }
                .allowOverlap(true)
            }
        }
        // The lines, stations and stops are the map's own layers (`MapboxTransitLayers`), which
        // VoiceOver can't see: it gets the nearest stations and bus stops as elements of their own.
        if isVoiceOverOn, drawsSystemwideTransit {
            ForEvery(spokenStations, id: \.id) { station in
                MapViewAnnotation(coordinate: station.coordinate) {
                    Color.clear.frame(width: 44, height: 44)
                        .accessibilityElement()
                        .accessibilityLabel(station.label)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction {
                            let item = MKMapItem(location: CLLocation(latitude: station.coordinate.latitude,
                                                                      longitude: station.coordinate.longitude), address: nil)
                            item.name = station.place
                            searchViewModel.selectMapItem(item)
                        }
                }
                .allowOverlap(true)
            }
            ForEvery(transitMap.nearbyBusStops) { stop in
                MapViewAnnotation(coordinate: stop.coordinate) {
                    Color.clear.frame(width: 30, height: 30)
                        .accessibilityElement()
                        .accessibilityLabel(stop.spoken)
                }
                .allowOverlap(true)
            }
        }

        if let guide = searchViewModel.activeGuide, !navigationViewModel.isActive {
            ForEvery(guide.stops) { stop in
                MapViewAnnotation(coordinate: stop.coordinate) {
                    GuidePin(number: stop.number, isFocused: stop.id == searchViewModel.guideFocusID) {
                        searchViewModel.guideFocusID = stop.id
                    }
                }
                .allowOverlap(true)
            }
        }

        if let result = searchViewModel.selectedResult {
            // `Marker(item:)` rather than `Marker(_:coordinate:)`: the item form is what
            // MapKit can tie to a `MapSelection`, so this pin is now tappable instead of
            // being a shape drawn on the map.
            if let spot = result.airportSpot {
                MapViewAnnotation(coordinate: result.coordinate) {
                    AirportPlaceMarker(poi: spot.place, name: result.title, isDark: mapLook.drawsDark(in: colorScheme))
                }
                .allowOverlap(true)
                .priority(100)
            } else {
                placePin(result.mapItem, color: .indigo, symbol: "mappin")
            }
        }
        // Browsing a category drops a pin for every hit, the way Apple fills the map
        // when you tap "Restaurants" — the list alone told you what was nearby without
        // showing you where any of it actually was.
        //
        // These stay on screen once you pick one, which they didn't before: selecting a
        // hit used to make every other pin vanish, so tapping a restaurant to check it
        // threw away the search you'd just run and left you to run it again. Apple keeps
        // the set up and just brings the one you tapped forward, so the pin you selected
        // is skipped here and redrawn above in its selected tint.
        ForEvery(searchViewModel.categoryPins) { pin in
            if pin.mapItem !== searchViewModel.selectedResult?.mapItem {
                placePin(pin.mapItem, color: .orange, symbol: searchViewModel.categorySymbol)
            }
        }
        // Numbered rather than three identical pins: the whole point of a stop list is the
        // order, and a map with matching markers on it doesn't say which one comes first.
        // Only the stops the shown route takes: a ride has none, though the card keeps them.
        ForEvery(Array(directionsViewModel.routedStops.enumerated()), id: \.element.id) { index, stop in
            MapViewAnnotation(coordinate: stop.coordinate) {
                VStack(spacing: 2) {
                    RouteStopMarker(number: index + 1)
                    Text(stop.title).font(.caption).padding(3).background(.regularMaterial, in: Capsule())
                }
            }
        }
        // Reported incidents — this driver's and, when signed in, everyone else's from
        // the last couple of hours.
        // Tolls near the drive, as small sign-like tiles (`CameraMarker`), and the camera being
        // warned about. The other enforcement cameras are the map's own symbols
        // (`MapboxCameraPins`).
        // Only while driving a route, so the map at rest stays as clean as it was.
        // Each kind only while its switch in Settings is on.
        if navigationViewModel.isActive, tripMode == .automobile {
            let key = CameraMarkerCache.Key(revision: speedCameras.revision,
                enforcement: observedSpeedCameraAlerts && cameraWarningRegion.allowsEnforcementWarnings,
                tolls: observedTollAlerts, miles: Preferences.usesMiles(), ahead: cameraAlerts.shown)
            let markers = markerCache.markers(key: key, cameras: speedCameras.cameras) { camera in
                let warning = key.ahead?.cameraID == camera.id ? key.ahead : nil
                return MapViewAnnotation(coordinate: camera.coordinate) {
                    CameraMarker(camera: camera, usesMiles: key.miles, warning: warning)
                }
                .allowOverlap(warning != nil)
                .priority(warning != nil ? 10 : 0)
                // Navigation padding hides the approaching camera until it is almost
                // under the car. Only the warning can overlap the banner and controls.
                .ignoreCameraPadding(warning != nil)
            }
            ForEvery(markers) { $0.annotation }
        }
        // The streets of the next two turns, named at their junctions.
        if navigationViewModel.isActive, tripMode == .automobile, let steps = navigationViewModel.route?.steps {
            ForEvery(RoadName.bubbles(steps: steps, currentIndex: navigationViewModel.currentStepIndex)) { bubble in
                MapViewAnnotation(coordinate: bubble.coordinate) {
                    StreetNameBubble(name: bubble.name)
                }
                // Beside the junction, whichever side is free, never on top of the turn itself.
                .variableAnchors([
                    ViewAnnotationAnchorConfig(anchor: .bottomLeft, offsetX: -10, offsetY: 10),
                    ViewAnnotationAnchorConfig(anchor: .bottomRight, offsetX: 10, offsetY: 10),
                    ViewAnnotationAnchorConfig(anchor: .topLeft, offsetX: -10, offsetY: -10),
                    ViewAnnotationAnchorConfig(anchor: .topRight, offsetX: 10, offsetY: -10),
                ])
                .allowOverlap(false)
            }
        }
        // Traffic lights and stop signs on the route ahead, as Google's driving map shows them.
        if navigationViewModel.isActive, tripMode == .automobile,
           let here = viewModel.currentLocation?.coordinate {
            let warned = cameraAlerts.shown.flatMap { shown in speedCameras.cameras.first { $0.id == shown.cameraID }?.coordinate }
            ForEvery(TrafficSignalService.nearest(trafficSignals.onRoute, to: here, clearOf: warned)) { signal in
                MapViewAnnotation(coordinate: signal.coordinate) {
                    TrafficSignalMarker(kind: signal.kind, isAllWay: signal.isAllWay == true)
                }
                .allowOverlap(true)
            }
        }
        if navigationViewModel.isActive || directionsViewModel.isActive {
            ForEvery(roadwork.events) { event in
                MapViewAnnotation(coordinate: event.coordinate) {
                    Image(systemName: event.kind.symbol)
                        .scaledFont(size: 14, weight: .bold, relativeTo: .footnote)
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(event.kind.tint, in: Circle())
                        .overlay { Circle().stroke(.white, lineWidth: 1.5) }
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                        .accessibilityLabel(event.title + ", " + event.source)
                }
                .allowOverlap(false)
            }
        }
        ForEvery(shownTrafficReports) { incident in
            MapViewAnnotation(coordinate: incident.coordinate) {
                Image(systemName: incident.kind.symbol)
                    .scaledFont(size: 14, weight: .bold, relativeTo: .footnote)
                    .foregroundStyle(incident.kind.iconColor)
                    .padding(6)
                    .background(incident.kind.tint, in: Circle())
                    // Someone else's report gets a ring, so "I flagged that" and
                    // "somebody flagged that" aren't the same pin.
                    .overlay {
                        if !incident.isMine {
                            Circle().stroke(.white, lineWidth: 2)
                        }
                    }
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
            }
        }
        // Apple draws alternates for the modes where you're picking between roads, and
        // exactly one itinerary for transit — you swipe between transit options in the
        // card and the map follows you. Drawing all five at once was the single biggest
        // reason ours didn't read like theirs: with every option on screen together, in
        // colours that all mean something, you can't tell which line is the one you
        // actually chose, and the two that share a street sit on top of each other.
        //
        // The alternates that do stay are a pale blue under the selected route, as in
        // Apple Maps: options for the same trip, clearly secondary to the bright one.
        if directionsViewModel.mode != .transit {
            ForEvery(directionsViewModel.routeOptions) { option in
                if option.id != directionsViewModel.selectedRoute?.id {
                    routeStroke(
                        coordinates: option.coordinates,
                        color: directionsViewModel.mode == .walking ? Color(.systemGray2) : RouteLineStyle.alternate,
                        width: directionsViewModel.mode == .walking ? 4.5 : 7,
                        dash: directionsViewModel.mode == .walking ? [1, 12] : [],
                        casingWidth: directionsViewModel.mode == .walking ? 1.5 : 3
                    )
                }
            }
        }
        if let selected = directionsViewModel.selectedRoute {
            // An itinerary with its legs known is drawn by `MapboxTransitRouteLayers`, line, stops,
            // names and all; this is for a drive, a walk, or a provider that sent one plain line.
            if selected.transitSegments.isEmpty {
                // Transit rides draw in the operator's own line colour (the J's gold, the
                // G's green) rather than generic blue, matching how Apple colours the route.
                routeStroke(
                    coordinates: selected.coordinates,
                    color: selected.routeTint,
                    width: directionsViewModel.mode == .walking ? 4.5 : 9,
                    dash: directionsViewModel.mode == .walking ? [1, 12] : [],
                    casingWidth: directionsViewModel.mode == .walking ? 1.5 : 3
                )
            }
            // After the route stroke, not before: `@MapboxMaps.MapContentBuilder` draws in
            // declaration order, so this has to sit on top of the casing and fill it's
            // meant to paint over, or the stroke's own casing (width + 3) simply hides a
            // colouring drawn underneath it — which is what was making the amber/red
            // vanish the moment a route redrew.
            congestionOverlay(for: selected, width: 9)
        }
        // No bubbles on a transit map. Apple puts the times in the card for transit,
        // not on the line, and with one itinerary drawn there's nothing left for a
        // bubble to disambiguate — it would just be a label sitting on the route.
        if directionsViewModel.mode != .transit {
            ForEvery(Array(directionsViewModel.routeOptions.enumerated()), id: \.element.id) { index, option in
                routeTimeBubbleAnnotation(index: index, option: option)
            }
        }
        // Active navigation route: dim the traveled portion, keep the road ahead bright.
        if navigationViewModel.isActive {
            // A drive's line is drawn by `MapboxLiveRouteLine`, which cuts it at the dot every
            // frame, and a transit trip's by `MapboxTransitRouteLayers`; these once-a-fix pieces
            // are for walks.
            ForEvery(liveRoute == nil && navigationViewModel.route?.transitSegments.isEmpty != false ? navigationViewModel.drawableSegments : []) { piece in
                if piece.isTraveled {
                    // The road behind you is a faint trace, not a second bright line
                    // competing with the one you're meant to be following.
                    MapboxRouteLine(coordinates: RoundedPathCache.rounded(piece.coordinates))
                        .stroke(
                            piece.color.opacity(0.3),
                            style: StrokeStyle(
                                lineWidth: max(3, piece.strokeStyle.lineWidth - 3),
                                lineCap: .round,
                                lineJoin: .round,
                                dash: piece.strokeStyle.dash
                            )
                        )
                } else {
                    navigationRouteStroke(
                        coordinates: piece.coordinates,
                        color: piece.color,
                        width: piece.strokeStyle.lineWidth + 2,
                        dash: piece.strokeStyle.dash
                    )
                }
            }
            // Same reordering as the preview route above: on top of the casing, not
            // under it, or the road ahead's opaque casing hides it completely.
            if liveRoute == nil, let active = navigationViewModel.route {
                congestionOverlay(
                    for: active,
                    width: 11,
                    after: navigationViewModel.progressIndex,
                    from: navigationViewModel.matchedCoordinate
                )
            }
        }
    }


    private func placePin(_ item: MKMapItem, color: Color, symbol: String) -> some MapboxMaps.MapContent {
        MapViewAnnotation(coordinate: item.location.coordinate) {
            Button { searchViewModel.selectMapItem(item) } label: {
                VStack(spacing: 3) {
                    Image(systemName: symbol)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(color, in: Circle())
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                    Text(item.name ?? "Place")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .padding(3)
                        .background(.regularMaterial, in: Capsule())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.name ?? "Place")
        }
    }

    /// Apple Maps shows the inside of a venue the moment you're in it: the map drops to you at
    /// floor-plan zoom and the floor button follows the floor you're on.
    private func openVenueIfArrived(_ location: CLLocation) {
        let venue = VenueArrival.venue(at: location.coordinate, listed: VenueDirectory.shared.venues,
                                       found: indoor.airportHint)
        let cameraIsFree = scenePhase == .active && !isCameraUserControlled && !navigationViewModel.isActive
            && !directionsViewModel.isActive && searchViewModel.selectedResult == nil
        if venueArrival.venueToPresent(at: location, venue: venue, cameraIsFree: cameraIsFree) != nil {
            trackingMode = .follow
            flyCamera(to: location.coordinate, distance: VenueArrival.cameraDistance)
        }
        // Only while the map is on you: panned over to another terminal, its floor is yours to pick.
        guard venue != nil, trackingMode != .off else { return }
        let deviceFloor = location.floor?.level
        if let value = airportFloorFollower.floorToSelect(
            deviceFloor: deviceFloor, available: airportIndoor.levels.map(\.value)) {
            airportIndoor.selectedLevel = value
        }
        // OpenStreetMap numbers the ground floor 0, as Core Location does.
        if indoor.drawsOwnFloorPlan, let value = venueFloorFollower.floorToSelect(
            deviceFloor: deviceFloor, available: indoor.levels.map(\.value), groundIsZero: true) {
            indoor.selectedLevel = value
        }
    }

    private func updateMapCamera(_ context: MapboxCameraContext) {
        searchViewModel.updateSearchRegion(
            context.region,
            movedByHand: isCameraUserControlled && Date() >= cameraFlightEndsAt)
        mapCenter = context.region.center
        // The whole visible area for Settings → Offline Maps, ahead of a tilted camera included.
        OfflineMapsService.shared.lastMapBounds = context.visibleBounds
        // The directory's pick is let go once the camera has moved on from it (after its flight):
        // panned 400 m away, or zoomed out past where floor plans show.
        if let pick = directoryPick, Date() >= cameraFlightEndsAt,
           IndoorViewModel.metres(from: pick.coordinate, to: context.region.center) > 400
            || context.camera.distance > IndoorZoomGate.exitDistance {
            directoryPick = nil
        }
        liveCameras.mapMoved(to: liveCameraWindow(context))
        indoor.cameraChanged(center: context.region.center, distance: context.camera.distance)
        let indoorModel = indoor
        venueTargets.cameraChanged(region: context.region, venues: VenueDirectory.shared.venues,
                                   enabled: !navigationViewModel.isActive && !directionsViewModel.isActive) {
            await indoorModel.storedOutline(for: $0)
        }
        updateTransit(center: context.region.center, distance: context.camera.distance)
        streetPlaces.cameraChanged(center: context.region.center, distance: context.camera.distance,
                                   enabled: allowsStreetPlaces)
        // On a drive the map never settles, so the trees follow the car instead (see the
        // location handler); here they follow the map being looked at.
        if !navigationViewModel.isActive || isCameraUserControlled {
            if drawsTrees, context.camera.distance <= GreenCoverService.maxCameraDistance {
                greenCover.refresh(around: context.region.center)
            } else {
                greenCover.clear()
            }
            // Fetched from close in, dropped only from well out: with one line for both, a
            // pinch back and forth across it tore down and rebuilt 12,000 houses each way.
            if drawsExtraBuildings, context.camera.distance <= BuildingFootprintService.maxCameraDistance {
                buildingFootprints.refresh(around: context.region.center)
            } else if !drawsExtraBuildings || context.camera.distance > BuildingFootprintService.maxCameraDistance * 1.35 {
                buildingFootprints.clear()
            }
            if drawsTrees, TreeCoverService.isWorthDrawing(cameraDistance: context.camera.distance, pitch: context.camera.pitch) {
                treeCover.refresh(around: context.region.center)
            } else {
                treeCover.clear()
            }
        }
        var camera = context.camera
        // A tilt that was just asked for (the 2D/3D button, the Settings choice) wins over
        // whatever the map reports while it is still getting there. Following the dot, a
        // location update cuts the tilt short, the half-tilted map reports itself as settled,
        // and the next update then held it there: neither 2D nor 3D.
        if let commandedPitch, Date() < commandedPitchUntil {
            camera = MapCamera(centerCoordinate: camera.centerCoordinate, distance: camera.distance,
                               heading: camera.heading, pitch: commandedPitch)
        }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
            currentCamera = camera
            liveBearing.degrees = camera.heading
        }
        // Tilted back down by hand and left a few degrees short of flat: finish the job, as
        // Apple Maps does. The map looked flat but still counted as 3D, so the button read
        // "2D" over a map that already was.
        if MapViewModel.snapsFlat(pitch: camera.pitch), isCameraUserControlled, !navigationViewModel.isActive {
            animateCamera(duration: 0.25) { viewModel.resetPitch(from: camera, to: 0) }
            currentCamera = MapCamera(centerCoordinate: camera.centerCoordinate, distance: camera.distance,
                                      heading: camera.heading, pitch: 0)
        }
        // Warm the search page's shelves once the map knows where we are, instead of
        // waiting for the user to tap the field and then watch it load. Bounded on
        // purpose: `loadIfNeeded` no-ops within 500m of the last load and every call
        // underneath is disk-cached for 2h+, so this is a couple of requests per session,
        // and they're the same ones opening search would have spent anyway.
        // Never on a test run (unit tests hosting the app, or UI tests driving it): each run
        // would buy Google Nearby searches nobody looks at.
        if !hasPrefetchedDiscover {
            hasPrefetchedDiscover = true
            if !ClientCheckIn.isAutomatedRun { searchViewModel.loadDiscover() }
        }
    }

    private func updateTransit(center: CLLocationCoordinate2D?, distance: CLLocationDistance?) {
        transitMap.setOn(drawsSystemwideTransit, isDark: mapLook.drawsDark(in: colorScheme))
        guard let center, let distance else { return }
        transit.cameraChanged(center: center, distance: distance, enabled: drawsSystemwideTransit)
        transitMap.update(center: center, distance: distance, directory: transit, readsAloud: isVoiceOverOn)
    }

    /// What the Transit map depends on besides the camera: the mode, the light, VoiceOver, and the
    /// tables' answers arriving.
    private struct TransitTrigger: Equatable {
        let isOn: Bool
        let readsAloud: Bool
        let isDark: Bool
        let railCount: Int
        let firstRail: String?
        let busCount: Int
        let firstBus: String?
    }

    private var transitTrigger: TransitTrigger {
        TransitTrigger(isOn: drawsSystemwideTransit, readsAloud: isVoiceOverOn, isDark: mapLook.drawsDark(in: colorScheme),
                       railCount: transit.lines.count + transit.stations.count, firstRail: transit.stations.first?.id,
                       busCount: transit.busStops.count, firstBus: transit.busStops.first?.id)
    }

    private struct SpokenStation: Identifiable {
        let id: String
        let coordinate: CLLocationCoordinate2D
        let label: String
        /// What its card looks up.
        let place: String
    }

    /// The stations nearest the middle of the map, once it is close enough to show their names.
    private var spokenStations: [SpokenStation] {
        guard let center = mapCenter, let distance = currentCamera?.distance, distance < 12_000 else { return [] }
        return nearest(transitMap.stations, to: center, limit: 18) { $0.coordinate }.map { station in
            let lines = station.badges.compactMap(\.first).filter { !$0.isEmpty }
            let about = [station.name] + (lines.isEmpty ? station.networks : lines)
            return SpokenStation(id: "\(station.name)|\(station.latitude)|\(station.longitude)", coordinate: station.coordinate,
                                 label: about.joined(separator: ", "),
                                 place: TransitNetwork.placeName(station: station.name, mode: station.mode))
        }
    }

    /// A listed venue's places drawn on the map: only where no floor plan (ours or Mapbox's) is
    /// already naming them, and not over a route or a trip.
    private var drawsVenuePlaces: Bool {
        indoor.drawsVenuePlaces && !indoor.drawsOwnFloorPlan && !airportIndoor.isShowing
            && !navigationViewModel.isActive && !directionsViewModel.isActive
            // The Transit map is for stops and lines; a mall's shops come back with Explore.
            && mapMode != .transit
    }

    /// Tells the indoor model which buildings Mapbox draws a floor of right now. Run on each
    /// indoor report and whenever the chosen Mapbox floor changes, since that changes which
    /// buildings' floors are on screen.
    private func reportMapboxCoverage() {
        let shownFloors = Set(airportIndoor.visibleFloorIDs)
        let drawn = Set(airportIndoor.floors.filter { shownFloors.contains($0.id) }.flatMap(\.structureIDs))
        // A Mapbox car park isn't a reason to hide our terminal's plan.
        let centers = mapboxStructures.filter { drawn.contains($0.id) && !$0.name.localizedCaseInsensitiveContains("parking") }
            .map(\.center)
        let known = indoor.mapboxStructureCenters
        if known == nil || centers.map(\.latitude) != known!.map(\.latitude)
            || centers.map(\.longitude) != known!.map(\.longitude) {
            indoor.mapboxStructureCenters = centers
        }
    }

    /// An airport's garages, stations and pick-up points: not over a route or a trip, and not on
    /// the Transit or Satellite maps, which carry no place labels.
    private var drawsAirportGround: Bool {
        indoor.isNearAirport && !indoor.groundPlaces.isEmpty && !navigationViewModel.isActive
            && !directionsViewModel.isActive && mapMode != .transit && mapMode != .satellite
    }

    /// Whether the map may name storefronts itself: on Explore only (Driving keeps its sparse
    /// labels, Transit and Satellite carry none), not in a venue (which names its own), and not
    /// over a route or a trip.
    private var allowsStreetPlaces: Bool {
        indoor.knownVenue == nil && !indoor.isShowing && !airportIndoor.isShowing
            && !navigationViewModel.isActive && !directionsViewModel.isActive
            && mapMode == .explore
    }

    /// `-WaypointDebugCamera lat,lon,z16.5` opens the map at that exact zoom (`DebugCamera`).
    private static let startingCamera: CameraOptions? = {
        #if DEBUG
        if let debug = DebugCamera.launch, let zoom = debug.zoom {
            return CameraOptions(center: debug.coordinate, zoom: zoom, bearing: 0, pitch: debug.pitch)
        }
        #endif
        return nil
    }()

    /// Where the street search may draw, the map reads its own labels as it settles; elsewhere
    /// nothing is queried.
    private var baseMapPlacesReader: MapboxBaseMapQuery.Report? {
        guard allowsStreetPlaces else { return nil }
        let model = streetPlaces
        return { labels, area in model.baseMapPlacesChanged(labels, over: area) }
    }

    /// The grid returns everything in radius unsorted; this keeps only the closest few so a
    /// dense corner of the city doesn't hand MapKit dozens of overlapping labels at once.
    private func nearest<Item>(
        _ items: [Item],
        to center: CLLocationCoordinate2D,
        limit: Int,
        coordinate: (Item) -> CLLocationCoordinate2D
    ) -> [Item] {
        let centerLocation = CLLocation(latitude: center.latitude, longitude: center.longitude)
        return items
            .map { item -> (Item, CLLocationDistance) in
                let point = coordinate(item)
                return (item, centerLocation.distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude)))
            }
            .sorted { $0.1 < $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    /// See `TransitOverlayVisibility`: the map-mode button governs *browsing*, so picking a
    /// route or a place puts the whole-network overlay away and leaves the route on its own.
    private var drawsSystemwideTransit: Bool {
        TransitOverlayVisibility(
            modeShowsTransit: mapMode.showsTransitLines,
            hasDirections: directionsViewModel.isActive,
            isNavigating: navigationViewModel.isActive,
            hasSelectedPlace: searchViewModel.selectedResult != nil,
            isBrowsingCategory: searchViewModel.activeCategory != nil
        )
        // Tower's transit switch hides the whole layer, New York's bundled one included, and
        // (through `transit.cameraChanged`) stops the stop and line requests.
        .drawsSystemwideTransit && RemoteFlags.allows(.transit)
    }

    // MARK: - Card hosting

    private var collapsedCardTap: some Gesture {
        TapGesture().onEnded {
            guard let resting = searchDetent.restingAfterTap else { return }
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) {
                searchDetent = resting
            }
        }
    }

    /// The sheet's content with the sheets it presents chained onto it. Chained here rather
    /// than on MapScreen's root because, when this is inside a system sheet, a sibling sheet
    /// would never show (see the note on `inlineCard` for the in-window case).
    private var searchSheetContent: some View {
        SearchSheet(
                viewModel: searchViewModel,
                directionsViewModel: directionsViewModel,
                currentLocation: viewModel.currentLocation,
                detent: $searchDetent,
                collapsedHeight: $collapsedHeight,
                directionsHeight: $directionsCardHeight,
                isWideLayout: isWideLayout,
                isAddingStop: $isAddingDirectionsStop,
                onStartNavigation: { route in
                    // Go stays tappable while its card slides away. A second tap started the trip
                    // again from directions the first had already cleared: no stops, and a walk
                    // back to the car became a drive.
                    guard directionsViewModel.isActive, !navigationViewModel.isActive else { return }
                    // The Ride tab has no Go button; a ride is navigated by the provider's driver.
                    guard directionsViewModel.mode.startsNavigation, directionsViewModel.containsRoute(route) else { return }
                    viewModel.navigationUsesRoadCamera = directionsViewModel.mode.usesRoadCamera
                    viewModel.navigationIsWalking = directionsViewModel.mode == .walking
                    let name = searchViewModel.selectedResult?.title ?? directionsViewModel.destinationTitle
                    // The route's own endpoint is the most reliable destination coordinate —
                    // it's guaranteed to exist for any route that was actually computed, unlike
                    // the search selection, which directionsViewModel.stop() clears right below.
                    let destinationCoordinate = route.coordinates.last
                        ?? searchViewModel.selectedResult?.coordinate
                        ?? viewModel.currentLocation?.coordinate
                        ?? CLLocationCoordinate2D()
                    navigationViewModel.isWalking = directionsViewModel.mode == .walking
                    navigationViewModel.start(
                        route: route,
                        destinationName: name,
                        destinationCoordinate: destinationCoordinate,
                        intermediateStops: directionsViewModel.routedStops.map(\.coordinate),
                        mode: directionsViewModel.mode
                    )
                    ActiveTripStore.shared.save(
                        route: route,
                        destinationName: name,
                        destinationCoordinate: destinationCoordinate,
                        stops: directionsViewModel.routedStops.map(\.coordinate),
                        force: true,
                        travelMode: directionsViewModel.mode.rawValue
                    )
                    // Pull the posted limits for the road ahead now, while the phone still has
                    // signal and the driver hasn't moved — that's what keeps the sign up through
                    // a tunnel later.
                    if directionsViewModel.mode == .automobile { speedLimitService.prefetch(
                        along: route.coordinates,
                        metresRemaining: route.distanceMeters,
                        geometryRevision: navigationViewModel.geometryRevision
                    ) }
                    // Kick off the first lookup here rather than waiting on a location update —
                    // starting from a standstill can otherwise leave the sign blank until the
                    // first 80m of movement.
                    if let location = viewModel.currentLocation {
                        if directionsViewModel.mode == .automobile { Task { await speedLimitService.refreshIfNeeded(at: location) } }
                    }
                    beginTripActivity()
                    directionsViewModel.stop()
                    // Contextual, not upfront: this is the moment background tracking actually
                    // becomes useful, which is exactly when Apple expects an Always-location ask.
                    viewModel.beginBackgroundTracking(driving: navigationViewModel.travelMode == .automobile)
                    // Not asked at all with Turns and Alerts in Background switched off in Settings.
                    if Preferences.turnNotifications() {
                        Task { await navigationNotifications.requestAuthorization() }
                    }
                    takeTripCamera()
                },
                onShowSteps: { route in stepsRoute = route },
                onShowConnectionLab: { showsConnectionLab = true },
                isSearching: $isSearching,
                focusOnAppear: focusSearchOnAppear
            )
        // Ordinary priority leaves header buttons and the Duo's pull recognizer in control.
        .contentShape(Rectangle())
        .gesture(collapsedCardTap, isEnabled: searchDetent.restingAfterTap != nil)
        .sheet(isPresented: $isShowingMapModes) {
            MapModesCard(mode: $mapMode, look: $mapLook, onClose: { isShowingMapModes = false })
            .presentationDragIndicator(.hidden)
            .presentationBackground(.regularMaterial)
            .presentationCornerRadius(28)
        }
        .sheet(isPresented: $showsConnectionLab) {
            MapboxConnectionLabView(routes: directionsViewModel.routeOptions,
                                    selectedRouteID: directionsViewModel.selectedRoute?.id)
        }
        .modifier(mapModals(isHost: isCardSheetUp))
        .sheet(item: $stepsRoute) { route in
            // Transit has no `RouteStep` list by nature, so the generic steps sheet could
            // only ever say "turn-by-turn isn't available". The itinerary is the directions
            // for this mode.
            if route.transitSteps.isEmpty {
                RouteStepsSheet(destination: directionsViewModel.destinationTitle, route: route)
            } else {
                TransitItinerarySheet(
                    route: route,
                    destinationName: directionsViewModel.destinationTitle,
                    isLeavingNow: (directionsViewModel.departureDate.map { $0 <= Date() } ?? true)
                        && directionsViewModel.arrivalDate == nil,
                    onClose: { stepsRoute = nil }
                )
            }
        }
    }

    /// Closed iPhone Duo: the status rail has been seen on this window size. Sticky, because the
    /// rail disappears the moment the horizontal bar is granted and the decision must not flip
    /// back and forth with it.
    private var usesInlineCard: Bool { hasStatusRail && !isWideLayout }

    /// `-WaypointDebugRegularPhone YES` lays the screen out as an ordinary iPhone would (system
    /// sheets, full-width turn banner) on an iPhone Duo simulator, the only kind this runtime has.
    private static let debugRegularPhone: Bool = {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "WaypointDebugRegularPhone") || DebugDeviceSize.size != nil
        #else
        false
        #endif
    }()

    /// Closed iPhone Duo, mid-trip. The horizontal status pill takes the top-right corner and
    /// the safe area keeps the whole strip beside it empty, so the turn banner started a
    /// status-bar's height down the screen with dead map to the left of the clock. Here the
    /// banner moves up into that corner as a narrower card and gives the road the height back.
    private var usesCornerBanner: Bool {
        usesInlineCard && navigationViewModel.isActive && topSafeArea > Self.cornerBannerTopMargin + 20
    }

    /// Gap between the top of the window and the corner banner.
    private static let cornerBannerTopMargin: CGFloat = 10

    /// Card height for a stop, from the window's full height and its insets. The sheet's
    /// detents were sized against the safe-area height, so that's what they get here too.
    private func inlineHeight(for detent: PresentationDetent, window: CGFloat, topInset: CGFloat, bottomInset: CGFloat) -> CGFloat {
        let safe = window - topInset - bottomInset
        // Full height stops under the status cluster, which iPhone Duo reports as no top
        // inset at all: the card's share, favourite and close buttons live in that top row,
        // and on the phone they were pushed up under the clock and out of reach.
        if detent == .large { return window - max(topInset, Self.duoStatusClusterHeight) - 6 }
        if detent == .directionsCollapsed { return 78 + bottomInset }
        if detent == .directionsRest { return DirectionsRestDetent.height(forWindow: safe) + bottomInset }
        if detent == .collapsedBar { return collapsedHeight + bottomInset }
        return HomeDetent.height(forWindow: safe) + bottomInset
    }

    private var inlineDetents: [PresentationDetent] {
        directionsViewModel.isActive
            ? [.directionsCollapsed, .directionsRest, .large]
            : [.collapsedBar, .home, .large]
    }

    /// A pull on the grabber, or anywhere on the card below full height, moves one stop.
    /// It takes priority over every button in the card, so a pull that starts on one never taps it
    /// when the finger lifts. The card follows only vertical motion; a sideways pull that starts
    /// on the directions hero switches routes instead (`RouteSwipeRegion`).
    private func inlineDrag(grabber: Bool = false, heightOf: @escaping (PresentationDetent) -> CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: grabber ? .global : .named(RouteSwipeRegion.coordinateSpace))
            .onChanged { value in
                if !grabber, stopGripRegion.pullChanged(start: value.startLocation, location: value.location) { return }
                let delta = value.translation
                // Tracked, so the spring that settles the card leaves at the speed of the finger.
                var tracking = Transaction()
                tracking.tracksVelocity = true
                withTransaction(tracking) {
                    inlineDrag.value = abs(delta.height) > abs(delta.width) ? delta.height : 0
                }
            }
            .updating($isPullingInlineCard) { _, pulling, _ in pulling = true }
            .onEnded { value in
                if !grabber, stopGripRegion.pullEnded(start: value.startLocation, location: value.location) { return }
                guard abs(value.translation.height) > abs(value.translation.width) else {
                    inlineDrag.value = 0
                    guard !grabber else { return }
                    routeSwipeRegion.handleDragEnd(start: value.startLocation, translation: value.translation)
                    return
                }
                // A decisive pull moves one stop in that direction; a flick counts as
                // decisive. Anything shorter settles back where it was.
                let travel = -value.translation.height
                let flick = abs(value.predictedEndTranslation.height - value.translation.height) > 120
                let stops = inlineDetents.sorted { heightOf($0) < heightOf($1) }
                let index = stops.firstIndex(of: searchDetent) ?? 1
                var target = searchDetent
                if travel > 50 || (flick && travel > 0) { target = stops[min(index + 1, stops.count - 1)] }
                if travel < -50 || (flick && travel < 0) { target = stops[max(index - 1, 0)] }
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) {
                    inlineDrag.value = 0
                    searchDetent = target
                }
            }
    }

    /// The pull that brings full-height Directions down from the top of its list. A UIKit pan, so
    /// it can turn a touch down before it begins: a scrolled list, or a finger going up or
    /// sideways, never starts it and scrolls as usual, and once it starts the button under the
    /// finger is cancelled. It carries on with a pull it has begun, whatever the list does then.
    private var expandedDirectionsDrag: ListTopPull {
        ListTopPull(isEnabled: searchDetent == .large && directionsViewModel.isActive
                        && !isAddingDirectionsStop && !directionsViewModel.showsStopEditor,
                    atTop: { routeListAtTop }) { pull in
            switch pull {
            case .moved(let translation):
                inlineDrag.value = DirectionsPull.distance(translation)
            case .ended(let translation, let predicted):
                let target = DirectionsPull.target(translation, predicted: predicted)
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) {
                    inlineDrag.value = 0
                    searchDetent = target
                }
            case .cancelled:
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) { inlineDrag.value = 0 }
            }
        }
    }

    private func inlineCard(window: CGFloat, topInset: CGFloat, bottomInset: CGFloat) -> some View {
        let heightOf: (PresentationDetent) -> CGFloat = { inlineHeight(for: $0, window: window, topInset: topInset, bottomInset: bottomInset) }
        let resting = heightOf(searchDetent)
        let tallest = window - max(topInset, Self.duoStatusClusterHeight) - 6
        let isFull = searchDetent == .large
        return InlineCardFrame(drag: inlineDrag, resting: resting, tallest: tallest) {
            ZStack(alignment: .top) {
                searchSheetContent
                    .padding(.bottom, bottomInset)
                    .environment(\.backgroundMaterial, nil)
                    // Apple's card: below full height a pull anywhere raises the card and the
                    // content doesn't scroll under the buttons; at full height the content
                    // scrolls. Directions also accepts a pull from the top of the list.
                    .scrollDisabled(!isFull)
                    .onPreferenceChange(RouteListAtTop.self) { routeListAtTop = $0 }
                    .gesture(expandedDirectionsDrag)
                    .environment(\.routeSwipeRegion, routeSwipeRegion)
                    .environment(\.stopGripRegion, stopGripRegion)
                    // High priority, so a pull cancels the button under the finger (a photo, a
                    // ride row, a mode) rather than firing it.
                    .highPriorityGesture(inlineDrag(heightOf: heightOf), including: isFull ? .subviews : .all)
                // The grabber floats over the content, as on a system sheet, so the photo runs
                // right up to the card's top edge instead of stopping under a strip.
                Capsule()
                    .fill(.white.opacity(0.7))
                    .frame(width: 36, height: 5)
                    .padding(.top, 8)
                    .padding(.bottom, isFull && directionsViewModel.isActive ? 31 : 12)
                    // A full-width hit area intercepts the top half of the share,
                    // favorite and close controls in the corners of the place card.
                    .frame(width: 120)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Sheet Grabber")
                    .accessibilityAddTraits(.isButton)
                    .highPriorityGesture(inlineDrag(grabber: true, heightOf: heightOf))
                    .gesture(collapsedCardTap, isEnabled: searchDetent.restingAfterTap != nil)
            }
            .frame(maxWidth: .infinity)
            .coordinateSpace(.named(RouteSwipeRegion.coordinateSpace))
        }
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28, style: .continuous))
        // Liquid Glass, like the system sheet this stands in for: a flat material read as a
        // dark slab against the map at night.
        .glassEffect(.regular, in: UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 14, y: -2)
        .onGeometryChange(for: CGFloat.self) { ($0.size.height / 4).rounded() * 4 } action: { liveSheet.value = $0 }
        // A pull the system takes away (a call, Control Center, a second finger) never reports an
        // end, and the card stayed where it was let go, between two heights.
        .onChange(of: isPullingInlineCard) { _, pulling in
            guard !pulling, inlineDrag.value != 0 else { return }
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) { inlineDrag.value = 0 }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.35), value: searchDetent)
    }

    private var sheetDetents: Set<PresentationDetent> {
        if directionsViewModel.isActive {
            // Fixed stops on purpose. This used to include `.height(directionsCardHeight)`, a
            // value that changed every time the card re-measured — so the detent *set* changed
            // identity mid-gesture and SwiftUI rebuilt the sheet's drag behaviour underneath the
            // user's finger. That's what made pulling the card down stick, jump, and land on a
            // height the content didn't fit. A stable set drags smoothly.
            return [.directionsCollapsed, .directionsRest, .large]
        }
        return [.collapsedBar, .home, .large]
    }

    /// Recomputes the active navigation route from wherever the driver currently is to the
    /// destination, through whatever stops are on file — used both for drifting off the
    /// original path and for a stop added mid-trip via search-along-route, since both are "the
    /// route changed, get a new one" the same way.
    private func recomputeActiveRoute() {
        navigationViewModel.rerouter.request(.offRoute)
    }

    private func adoptActiveRoute(_ newRoute: RouteOption) {
        fasterRoute = nil
        roadMatchRetries = 0
        lastRoadMatchTry = Date()
        // A new route has no colouring yet; let the next fix measure it instead of waiting minutes.
        lastTrafficRefresh = .distantPast
        needsRerouteRetry = false
        voiceGuidance.stop()
        navigationViewModel.reroute(to: newRoute)
        // A new path means the prefetched limits are for roads that are no longer being
        // driven, so they're rebuilt for the new one — without clearing the sign, which is
        // still right for the road under the car.
        speedLimitService.invalidatePrefetch()
        if navigationViewModel.travelMode == .automobile {
            speedLimitService.prefetch(along: newRoute.coordinates, metresRemaining: newRoute.distanceMeters,
                                       geometryRevision: navigationViewModel.geometryRevision)
        }
        ActiveTripStore.shared.save(
            route: newRoute,
            destinationName: navigationViewModel.destinationName,
            destinationCoordinate: navigationViewModel.destinationCoordinate,
            stops: navigationViewModel.remainingStops,
            force: true,
                    travelMode: navigationViewModel.travelMode.rawValue
        )
        // A reroute changes the ETA/instruction enough that it's worth refreshing right
        // away rather than waiting out the normal GPS-driven throttle window.
        let arrival = Date().addingTimeInterval(newRoute.travelTime)
        let minutes = TripDuration.minutes(seconds: newRoute.travelTime)
        lastActivityRide = navigationViewModel.activityRide
        liveActivity.update(
            instruction: navigationViewModel.activityInstruction,
            remainingMinutes: minutes,
            remainingDistanceText: navigationViewModel.formattedRemainingDistance,
            arrivalDate: arrival,
            ride: lastActivityRide, rideKey: navigationViewModel.currentRideKey
        )
        NavigationWidgetDataStore.publish(
            .init(arrivalDate: arrival, remainingMinutes: minutes)
        )
        lastLiveActivityUpdate = Date()
    }

    /// Re-measures traffic on the road still ahead every three minutes, and right away on a new
    /// route. Only from the driver's position onward: the stretch behind them is already hidden.
    private func refreshTrafficIfDue() {
        guard navigationViewModel.travelMode == .automobile, navigationViewModel.isActive,
              let route = navigationViewModel.route,
              Date().timeIntervalSince(lastTrafficRefresh) > 180 else { return }
        lastTrafficRefresh = Date()
        let start = navigationViewModel.progressIndex
        navigationViewModel.runDriveWork(.traffic) {
            guard let spans = await AppleTrafficEstimator.shared.spans(along: route.coordinates, from: start), !Task.isCancelled else { return }
            navigationViewModel.updateCongestion(spans, forRouteID: route.id, on: route.coordinates)
        }
    }

    /// Apple re-checks traffic as you drive and offers a quicker way when one opens up. Every
    /// couple of minutes the remaining trip is re-planned with live traffic; a route that saves
    /// at least two minutes (and a noticeable share of what's left) is offered, not forced.
    /// Stretches of the route that got no answer in time are tried again (15 s, then a minute
    /// apart, five times at most), each waiting run whole, and swapped in quietly.
    private func finishRoadMatchingIfDue() {
        guard navigationViewModel.travelMode == .automobile, navigationViewModel.isActive, !isRerouting,
              let route = navigationViewModel.route, route.roadMatchPending,
              roadMatchRetries < 5, Date().timeIntervalSince(lastRoadMatchTry) > (roadMatchRetries == 0 ? 15 : 60) else { return }
        lastRoadMatchTry = Date()
        roadMatchRetries += 1
        let trip = navigationViewModel.tripGeneration
        let progress = navigationViewModel.progressIndex
        navigationViewModel.runDriveWork(.matching) {
            // In the background, so with time for a long trip: only what is still waiting.
            let better = await RouteRoadMatcher.matched(route, budget: 20, skippingBefore: progress)
            guard !Task.isCancelled, navigationViewModel.isActive, !isRerouting, navigationViewModel.tripGeneration == trip,
                  navigationViewModel.route?.id == route.id else { return }
            navigationViewModel.replaceGeometry(of: better)
            // Traffic for the new line now, not in three minutes: the swap cleared it.
            if better.coordinates != route.coordinates { lastTrafficRefresh = .distantPast }
        }
    }

    private func checkForFasterRouteIfDue(from location: CLLocation) {
        guard navigationViewModel.travelMode == .automobile, navigationViewModel.isActive,
              !isRerouting, fasterRoute == nil,
              Date().timeIntervalSince(lastFasterRouteCheck) > 150,
              // Close to arriving there's nothing worth switching for.
              navigationViewModel.remainingTime > 360 else { return }
        lastFasterRouteCheck = Date()
        let remaining = navigationViewModel.remainingTime
        let tripAsked = navigationViewModel.tripGeneration
        // The stops as they are when the route is asked for. Read when the answer came back,
        // a stop added meanwhile stamped the old route as good for the new stops.
        let stopsAsked = navigationViewModel.itineraryRevision
        let destinationItem = MKMapItem(placemark: MKPlacemark(coordinate: navigationViewModel.destinationCoordinate))
        let stopItems = navigationViewModel.remainingStops.map { MKMapItem(placemark: MKPlacemark(coordinate: $0)) }
        navigationViewModel.runDriveWork(.fasterRoute) {
            let options = try? await DrivingRoutesService().routes(
                from: location.coordinate,
                to: destinationItem,
                stops: stopItems,
                avoidTolls: directionsViewModel.avoidTolls,
                avoidHighways: directionsViewModel.avoidHighways,
                avoidFerries: directionsViewModel.avoidFerries,
                departureDate: nil,
                arrivalDate: nil,
                avoiding: trafficReports.blockedCoordinates + roadwork.blockedCoordinates,
                // Only compared on time; the one offered is put on the map's roads below.
                matching: .none
            )
            // An offer is for the trip it was worked out for, and not once arrived.
            guard !Task.isCancelled, navigationViewModel.isActive, !isRerouting, navigationViewModel.tripGeneration == tripAsked,
                  navigationViewModel.itineraryRevision == stopsAsked,
                  !navigationViewModel.hasAnnouncedArrival,
                  let best = options?.min(by: { $0.travelTime < $1.travelTime }) else { return }
            let saved = remaining - best.travelTime
            guard saved >= 120, saved >= remaining * 0.08 else { return }
            let offered = await RouteRoadMatcher.matched(best, budget: RouteRoadMatcher.timeout)
            // Matching takes a moment: everything that stops an offer is checked again.
            guard !Task.isCancelled, navigationViewModel.isActive, !isRerouting, fasterRoute == nil,
                  !navigationViewModel.hasAnnouncedArrival,
                  navigationViewModel.tripGeneration == tripAsked,
                  navigationViewModel.itineraryRevision == stopsAsked else { return }
            let offer = FasterRouteOffer(route: offered, savedSeconds: saved, trip: tripAsked, stopsRevision: stopsAsked)
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { fasterRoute = offer }
            let minutes = max(2, Int((saved / 60).rounded()))
            voiceGuidance.speak("Faster route available. It saves \(minutes) minutes.", isAlert: true)
            // Left alone it goes away, as Apple's does; staying on course is the safe default.
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled, fasterRoute?.id == offer.id {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { fasterRoute = nil }
            }
        }
    }

    /// What to do when a new route can't be worked out.
    ///
    /// The old behaviour was to return quietly, which looks identical to working: the banner keeps
    /// showing a turn the driver isn't going to take and nothing says why. The route already in
    /// hand is still good — the road hasn't moved — so it stays up, the driver is told once, and
    /// the retry is armed for the moment the connection comes back.
    private func handleRerouteFailure() {
        // Not once arrived: there is no route to carry on along.
        guard navigationViewModel.isActive, !navigationViewModel.hasAnnouncedArrival else { return }
        // Said once, then again only after a minute: one failure early in a drive must not
        // silence a later one for the rest of it. The trip keeps asking by itself.
        // The trip says it itself (`NavigationViewModel.sayRerouteFailed`), through whichever
        // screen owns the voice; here the retry is armed for when the connection comes back.
        needsRerouteRetry = true
    }

    /// Shared by GO, restored navigation and CarPlay.
    private func beginTripActivity() {
        guard navigationViewModel.isActive else { return }
        voiceGuidance.adoptTripMute()
        let arrival = Date().addingTimeInterval(navigationViewModel.remainingTime)
        let minutes = navigationViewModel.remainingMinutes
        lastActivityRide = navigationViewModel.activityRide
        liveActivity.start(
            destinationName: navigationViewModel.destinationName,
            instruction: navigationViewModel.activityInstruction,
            remainingMinutes: minutes,
            remainingDistanceText: navigationViewModel.formattedRemainingDistance,
            arrivalDate: arrival,
            ride: lastActivityRide, rideKey: navigationViewModel.currentRideKey
        )
        NavigationWidgetDataStore.publish(.init(arrivalDate: arrival, remainingMinutes: minutes))
        lastLiveActivityUpdate = Date()
    }

    #if DEBUG
    /// The real location stream is stopped, so the simulator's own fix can't pull the trip away.
    private func debugFixes(_ fix: @escaping (Int) -> CLLocation) {
        let trip = navigationViewModel.tripGeneration
        Task {
            try? await Task.sleep(for: .seconds(2))
            await DebugTrips.replay(on: viewModel, navigation: navigationViewModel, trip: trip, fix: fix)
        }
    }

    private func debugPreview(_ route: RouteOption, name: String, mode: DirectionsViewModel.Mode) {
        hasAppliedInitialTracking = true
        viewModel.skipInitialCentering()
        let end = route.coordinates.last!
        let item = MKMapItem(location: CLLocation(latitude: end.latitude, longitude: end.longitude), address: nil)
        item.name = name
        searchViewModel.selectResult(SearchResult(mapItem: item))
        let start = route.coordinates[0]
        // Once the screen listens for routes, so it frames this one like any other.
        Task {
            try? await Task.sleep(for: .seconds(3))
            directionsViewModel.debugShow(route, to: item, from: CLLocation(latitude: start.latitude, longitude: start.longitude),
                                         mode: mode)
        }
    }

    private func debugTransitTrip(_ stage: String) {
        if stage == "j-preview" {
            return debugPreview(DebugTrips.Transit.flushingToBroad(), name: "New York Stock Exchange", mode: .transit)
        }
        let isBus = stage.hasPrefix("bus")
        let route = isBus ? DebugTrips.Transit.bus() : DebugTrips.Transit.route()
        if stage == "preview" { return debugPreview(route, name: DebugTrips.Transit.destinationName, mode: .transit) }
        let end = route.coordinates.last!
        hasAppliedInitialTracking = true
        viewModel.skipInitialCentering()
        viewModel.navigationUsesRoadCamera = false
        navigationViewModel.start(route: route, destinationName: isBus ? DebugTrips.Transit.busDestinationName : DebugTrips.Transit.destinationName,
                                  destinationCoordinate: end, mode: .transit)
        takeTripCamera()
        debugFixes { DebugTrips.Transit.fix(stage, second: $0, on: route) }
    }

    /// -WaypointDebugLaneDrive city|belt uses the live driving route and its matched line.
    private func debugLaneDrive(highway: Bool) {
        Task {
            let origin = highway ? CLLocationCoordinate2D(latitude: 40.582808, longitude: -73.979983)
                                 : CLLocationCoordinate2D(latitude: 40.587201, longitude: -73.966028)
            let end = highway ? CLLocation(latitude: 40.5900, longitude: -73.9654)
                              : CLLocation(latitude: 40.59174, longitude: -73.959398)
            let item = MKMapItem(location: end, address: nil)
            guard let apple = try? await AppleRoutesService().computeRoutes(
                from: origin, to: item, transportType: .automobile).first else { return }
            let route = await RouteRoadMatcher.matched(apple, budget: RouteRoadMatcher.timeout)
            let line = RouteGeometry(route.coordinates)
            guard !line.isEmpty, let pivot = route.steps.dropFirst().first?.startCoordinate,
                  let turn = line.bestCandidate(for: pivot)?.along else { return }
            hasAppliedInitialTracking = true
            viewModel.skipInitialCentering()
            viewModel.navigationUsesRoadCamera = true
            directionsViewModel.mode = .automobile
            navigationViewModel.start(route: route, destinationName: highway ? "Ocean Parkway" : "Avenue X",
                                      destinationCoordinate: end.coordinate)
            takeTripCamera()
            let speed = highway ? 22.0 : 10.0
            debugFixes { second in
                let remaining = max(highway ? 195.0 : 85.0, (highway ? 375.0 : 165.0) - Double(second) * speed)
                let fix = line.position(atAlong: max(0, turn - remaining))!
                return CLLocation(coordinate: fix.point.coordinate, altitude: 0, horizontalAccuracy: 4,
                                  verticalAccuracy: 4, course: fix.course, speed: speed, timestamp: Date())
            }
        }
    }

    private func debugCameraDrive(stopShort: Double) {
        let route = DebugTrips.CameraDrive.route
        hasAppliedInitialTracking = true
        viewModel.skipInitialCentering()
        viewModel.navigationUsesRoadCamera = true
        directionsViewModel.mode = .automobile
        navigationViewModel.start(route: route, destinationName: "Avenue X", destinationCoordinate: route.coordinates.last!)
        trackingMode = .follow
        isCameraUserControlled = false
        viewModel.cameraPosition = .camera(MapCamera(centerCoordinate: route.coordinates[0], distance: 450, heading: DebugTrips.CameraDrive.course, pitch: 55))
        debugFixes { DebugTrips.CameraDrive.fix(second: $0, stopShort: stopShort) }
    }
    #endif

    /// The camera a trip begins with, from Go or from Resume.
    private func takeTripCamera() {
        // Starting navigation always takes the camera back, even if the user had
        // panned away while choosing a route.
        isCameraUserControlled = false
        lastCameraAnimation = .distantPast
        // Zoom straight into the user's pin the moment GO is tapped, instead of
        // waiting for the next GPS fix to snap the camera into follow-mode.
        isNavigationNorthUp = Preferences.navigationNorthUp()
        trackingMode = .follow
        if isTransitTrip {
            isNavigationNorthUp = true
            return frameTransitLeg(force: true)
        }
        if let location = navigationViewModel.cameraLocation(device: viewModel.currentLocation) {
            // Same course-up camera the trip will hold from here, so tapping GO
            // settles straight into it instead of swinging round on the first fix.
            let heading = navigationViewModel.travelCourse
                ?? (location.course >= 0 ? location.course : nil)
                ?? viewModel.currentHeading
                ?? 0
            // Flown rather than cut. Apple's GO drops the camera out of the flat
            // overview and tilts it into the road in one continuous move, and that
            // descent is what tells you the map has changed job — from something you
            // were reading to something you're driving. Aimed at the exact camera the
            // trip then holds, so the first fix has nothing left to correct.
            let entry = viewModel.followCamera(
                at: location, heading: heading, speed: location.speed,
                northUp: isNavigationNorthUp,
                distanceToManeuver: navigationViewModel.distanceToNextManeuver
            )
            flyCamera(
                to: entry.centerCoordinate,
                distance: entry.distance,
                pitch: entry.pitch,
                heading: entry.heading
            )
        }
    }

    private func resume(_ trip: ActiveTripStore.SavedTrip) {
        // Directions asked for while the offer was up: their route drew beside the trip's.
        directionsViewModel.stop()
        let mode = DirectionsViewModel.Mode.restoring(trip.travelMode)
        directionsViewModel.mode = mode
        navigationViewModel.isWalking = mode == .walking
        viewModel.navigationUsesRoadCamera = mode.usesRoadCamera
        viewModel.navigationIsWalking = mode == .walking
        navigationViewModel.resume(trip, location: viewModel.currentLocation, startActivity: beginTripActivity)
        if mode == .automobile {
            speedLimitService.prefetch(along: trip.route.coordinates, metresRemaining: trip.route.distanceMeters,
                                       geometryRevision: navigationViewModel.geometryRevision)
        }
        viewModel.beginBackgroundTracking(driving: mode == .automobile)
        if mode == .automobile {
            // A saved route may predate matching onto the map's roads (build 53), and its
            // traffic is old: fetch a fresh one from here once there is a fix to route from.
            // Fresh from a cold start there may be none yet, and the rerouter gives up without
            // one, so this waits for it (a minute at most). Until then the saved route guides.
            let trip = navigationViewModel.tripGeneration
            Task { @MainActor in
                for _ in 0..<60 {
                    guard navigationViewModel.isActive, navigationViewModel.tripGeneration == trip else { return }
                    if navigationViewModel.currentLocation != nil { recomputeActiveRoute(); return }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        takeTripCamera()
        Haptics.commit()
    }

    /// Sends the camera on an Apple-style arc to somewhere new, rather than cutting to it.
    ///
    /// Mapbox animates the flight on the map; this sets the target and
    /// bumps the trigger that fires it. Two bits of bookkeeping go with that. The flight window
    /// is recorded so the fix- and compass-driven camera paths stand down until it lands, and
    /// once it has, the camera it came to rest at is handed back to the view model — the flight
    /// moved the map without going through `cameraPosition`, so without that the binding holds
    /// a stale camera and the next command that happens to match it does nothing at all.
    private func flyCamera(
        to coordinate: CLLocationCoordinate2D,
        distance: Double,
        pitch: Double = 0,
        heading: CLLocationDirection = 0
    ) {
        // The flight brings its own tilt.
        commandedPitchUntil = .distantPast
        // The shared presentation driver owns navigation transitions. A separate Mapbox
        // flight would compete with it and defer the GO target until the flight timer ended.
        if navigationViewModel.isActive, !isCameraUserControlled {
            releaseCamera()
            viewModel.adoptCamera(MapCamera(centerCoordinate: coordinate, distance: distance,
                                             heading: heading, pitch: pitch))
            return
        }
        let facing = liveCamera?.heading ?? 0
        if reduceMotion {
            releaseCamera()
            viewModel.adoptCamera(
                MapCamera(
                    centerCoordinate: coordinate,
                    distance: distance,
                    heading: MapViewModel.shortWay(to: heading, from: facing),
                    pitch: pitch
                )
            )
            return
        }
        // From where the map is, not where it last rested: panned across town and still coasting,
        // the flight took longer than the time set aside here, and was cut off short of landing.
        let start = movingCamera.camera ?? currentCamera
        let duration = MapCameraFlightPlan.duration(travelMetres: MapCameraFlightPlan.travelMetres(
            from: start?.centerCoordinate ?? coordinate, to: coordinate))
        askedCameraUntil = .distantPast
        cameraFlightToken += 1
        let token = cameraFlightToken
        cameraFlight = MapCameraFlight(
            token: token,
            coordinate: coordinate,
            distance: distance,
            pitch: pitch,
            heading: heading,
            duration: duration
        )
        cameraFlightEndsAt = Date().addingTimeInterval(duration)

        // Reconciled against the camera we *aimed* at, not the one `currentCamera` is holding.
        // That variable is only refreshed by `onMapCameraChange(frequency: .onEnd)`, and if the
        // end-of-movement callback hasn't landed by the time this fires, it still describes the
        // camera from *before* the flight — adopting that would set `cameraPosition` back to
        // where the map started and yank it home the instant it arrived. The target is known
        // exactly here, so there's no reason to go and ask.
        let landing = MapCamera(
            centerCoordinate: coordinate,
            distance: distance,
            heading: MapViewModel.shortWay(to: heading, from: facing),
            pitch: pitch
        )
        Task {
            try? await Task.sleep(for: .seconds(duration + 0.05))
            // A newer flight took off while this one was in the air; it owns the camera now and
            // will do its own reconciling.
            guard cameraFlightToken == token else { return }
            viewModel.adoptCamera(landing)
        }
    }

    /// Lets go of a flight in the air and of a button's target: something newer frames the map,
    /// and the flight's landing would put it back over the place it was going to.
    private func releaseCamera() {
        cameraFlightToken += 1
        // The map stops it too: following the dot moves the camera without ending a flight.
        cameraFlight = nil
        cameraFlightEndsAt = .distantPast
        askedCameraUntil = .distantPast
    }

    /// Eases the map to the camera a button asked for: a flight in the air is let go (its landing
    /// would otherwise undo the button), and the next command starts from this one's end.
    private func command(_ camera: MapCamera, duration: Double = 0.4) {
        releaseCamera()
        askedCamera = camera
        askedCameraUntil = Date().addingTimeInterval(duration + 0.05)
    }

    /// The trip is over: centred on the user, north up, at the tilt the map rests at, no closer
    /// than a few streets. Taken from the camera on screen: a drive never lets the map rest, so
    /// `currentCamera` can still be the look over the whole route from before Go, and is written
    /// down here for the fixes that follow.
    private func restAfterTrip() {
        let pitch = MapViewModel.restingPitch()
        lastCameraAnimation = .distantPast
        guard viewModel.currentLocation != nil else {
            // No user to come back to: a flight in the air lands where it was going, not mid-arc.
            guard Date() >= cameraFlightEndsAt else { return }
            return animateCamera(duration: 0.6) { viewModel.resetTo2D(from: movingCamera.camera ?? currentCamera) }
        }
        // One still in the air (a directory place, Look Inside) would land away from the user.
        releaseCamera()
        animateCamera(duration: 0.6) {
            viewModel.recenterOnUser(camera: (movingCamera.camera ?? currentCamera).map { camera in
                MapCamera(centerCoordinate: camera.centerCoordinate, distance: max(camera.distance, 1200),
                          heading: camera.heading, pitch: pitch)
            })
        }
        guard let target = viewModel.cameraPosition.camera else { return }
        currentCamera = target
        commandedPitch = pitch
        commandedPitchUntil = Date().addingTimeInterval(2.5)
    }

    /// The trip ended or another began: what was open over it goes. Left set, Add Stop opened by
    /// itself on the next drive.
    private func closeTripSearches() {
        clearStopNotice()
        isSearchingAlongRoute = false
        isAddingNavStop = false
    }

    /// Straightens the map to north from wherever it is.
    private func straightenMap() {
        guard let camera = liveCamera else { return }
        command(MapCamera(centerCoordinate: camera.centerCoordinate, distance: camera.distance, heading: 0, pitch: camera.pitch))
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.4)) { viewModel.resetHeading(from: camera) }
    }

    /// Throttles the GPS-fix-driven camera moves so two fixes arriving close together don't
    /// stack animations on the same camera.
    private func animateCamera(duration: Double, linear: Bool = false, _ body: () -> Void) {
        let now = Date()
        // A Mapbox flight owns the camera outright until it lands. Fixes keep arriving during
        // one, and letting a fix re-command the camera mid-arc snapped the map back to the user
        // halfway through the flight — the animation visibly gave up partway.
        guard now >= cameraFlightEndsAt else { return }
        guard now.timeIntervalSince(lastCameraAnimation) > duration * 0.6 else { return }
        lastCameraAnimation = now
        withAnimation(reduceMotion ? nil : (linear ? .linear(duration: duration) : .smooth(duration: duration))) {
            body()
        }
    }

    /// The same, on a separate clock for compass-driven rotation.
    ///
    /// These used to share `lastCameraAnimation`, and because heading updates arrive far more
    /// often than location fixes, the heading path kept claiming the window and the recenter
    /// that should have followed a fix got dropped — the map visibly trailing behind someone
    /// actually moving. Two clocks means neither can starve the other.
    private func animateHeading(duration: Double, linear: Bool = false, _ body: () -> Void) {
        let now = Date()
        // Same reason as `animateCamera`: the compass fires several times a second and would
        // otherwise fight a flight for the camera the whole way through it.
        guard now >= cameraFlightEndsAt else { return }
        guard now.timeIntervalSince(lastHeadingAnimation) > duration * 0.6 else { return }
        lastHeadingAnimation = now
        withAnimation(reduceMotion ? nil : (linear ? .linear(duration: duration) : .smooth(duration: duration))) {
            body()
        }
    }

    /// How long the map stays where a driver dragged it before going back to the car.
    static let routeTrackingResumeDelay: Duration = .seconds(10)

    /// Mid-trip, a pan is a glance, not a decision: Apple Maps drifts back to the car on its own
    /// a few seconds after the last touch. Without this one stray brush of the screen left the
    /// map parked wherever it was — sideways and north-up — for the rest of the drive.
    private func scheduleRouteTrackingResume() {
        routeTrackingResumeToken += 1
        guard navigationViewModel.isActive else { return }
        let token = routeTrackingResumeToken
        Task { @MainActor in
            try? await Task.sleep(for: Self.routeTrackingResumeDelay)
            guard token == routeTrackingResumeToken, navigationViewModel.isActive, isCameraUserControlled else { return }
            resumeRouteTracking()
        }
    }

    /// Moves the trip's camera to the vehicle: on a fix, and between fixes while dead reckoning
    /// carries the car through a tunnel.
    private func followTrip(_ location: CLLocation) {
        // Once the user has panned the map themselves, stop dragging the camera
        // back to them — they regain control until they tap re-center.
        guard !isCameraUserControlled else { return }
        if isTransitTrip { return frameTransitLeg() }
        // Course-up, the way Apple drives. The map turns as the road turns, so what's
        // in front of the car is what's at the top of the screen.
        //
        // The trip's own direction of travel (the route's while matched, a moving fix's course
        // otherwise, held at a standstill): the same bearing the car's screen uses. The compass
        // only if no course was ever known.
        let vehicle = navigationViewModel.vehicle
        let heading = navigationViewModel.travelCourse
            ?? viewModel.currentHeading
            ?? 0
        let at = vehicle?.coordinate ?? puckCoordinate(for: location)
        let followFrom = CLLocation(latitude: at.latitude, longitude: at.longitude)
        // The trip's speed, smoothed and kept through dead reckoning, not the raw fix's.
        let speed = vehicle.map { $0.speed } ?? location.speed
        // The glide driver in the map surface moves the camera every frame toward
        // this target, so there's nothing for a SwiftUI animation to interpolate —
        // wrapping it only added a transaction per fix.
        let followCall = {
            viewModel.followUser(
                at: followFrom,
                heading: heading,
                speed: speed,
                northUp: isNavigationNorthUp,
                distanceToManeuver: navigationViewModel.distanceToNextManeuver
            )
        }
        if reduceMotion {
            animateCamera(duration: 0.9, linear: true, followCall)
        } else {
            followCall()
        }
    }

    /// Holds what is left of the transit leg in view, north up, above the trip card. Moves only
    /// when that has changed enough to matter (`TransitLegFraming`) or when forced.
    private func frameTransitLeg(force: Bool = false) {
        guard isTransitTrip, Date() >= cameraFlightEndsAt || force else { return }
        let here = navigationViewModel.matchedCoordinate ?? viewModel.currentLocation?.coordinate
        // Waiting for a bus, the one on its way is in view too, as soon as it is near enough.
        let leg = navigationViewModel.transitGuidanceLeg
        let bus = leg.ride == nil || leg.isBeforeDeparture ? TransitLegFraming.approaching(busRealtime.buses, to: here) : nil
        guard let wanted = TransitLegFraming.rect(ahead: navigationViewModel.currentLegAhead + (bus.map { [$0] } ?? []), from: here) else { return }
        guard force || TransitLegFraming.needsFit(from: viewModel.cameraPosition.rect, to: wanted) else { return }
        viewModel.fitCamera(toRoute: wanted)
    }

    /// Back to the route camera, keeping whichever of heading-up and north-up was in use.
    private func resumeRouteTracking() {
        releaseCamera()
        lastCameraAnimation = .distantPast
        lastHeadingAnimation = .distantPast
        isCameraUserControlled = false
        trackingMode = .follow
        if isTransitTrip { return frameTransitLeg(force: true) }
        guard let location = navigationViewModel.cameraLocation(device: viewModel.currentLocation) else { return }
        let heading = navigationViewModel.travelCourse
            ?? (location.course >= 0 ? location.course : nil)
            ?? viewModel.currentHeading
            ?? 0
        let followFrom = CLLocation(
            latitude: puckCoordinate(for: location).latitude,
            longitude: puckCoordinate(for: location).longitude
        )
        animateCamera(duration: 0.5) {
            viewModel.followUser(
                at: followFrom, heading: heading, speed: location.speed,
                northUp: isNavigationNorthUp,
                distanceToManeuver: navigationViewModel.distanceToNextManeuver
            )
        }
    }

    /// Which way is "up" in heading-up browsing. Moving at more than a walk it is the way you
    /// are travelling, as in Apple Maps: a phone in a car mount or a cup holder isn't pointing
    /// the way the car is going, and the compass is at its worst inside a car. Standing or
    /// walking it is the compass.
    private func browsingHeading(for location: CLLocation) -> CLLocationDirection {
        if location.speed >= 3, location.course >= 0 { return location.course }
        return viewModel.currentHeading ?? liveCamera?.heading ?? 0
    }

    private func handleLocationButtonTap() {
        // Read before anything below lets go of a flight or starts following.
        let camera = liveCamera
        // During navigation this returns to the route camera, heading-up.
        releaseCamera()
        lastCameraAnimation = .distantPast
        lastHeadingAnimation = .distantPast

        if navigationViewModel.isActive {
            Haptics.select()
            // Always back to the road running up the screen. This used to flip to north-up when
            // tapped while already following, so one stray tap left the route running sideways
            // across the screen with no obvious way back. North-up is still there on the
            // compass and in Settings, for anyone who wants it on purpose.
            // A transit trip is framed north up throughout.
            isNavigationNorthUp = isTransitTrip
            routeTrackingResumeToken += 1
            resumeRouteTracking()
            return
        }

        isCameraUserControlled = false
        switch trackingMode {
        case .off:
            Haptics.select()
            trackingMode = .follow
            animateCamera(duration: 0.5) {
                viewModel.recenterOnUser(camera: camera)
            }
            // Following never lets the map rest, so what it follows at is written down here. Left
            // as it was, the next fix went back to the zoom from before the last pinch.
            if let camera, let target = viewModel.cameraPosition.camera {
                currentCamera = MapCamera(centerCoordinate: target.centerCoordinate, distance: target.distance,
                                          heading: camera.heading, pitch: target.pitch)
            }
        case .follow:
            Haptics.select()
            trackingMode = .followHeading
            Preferences.setBrowsingHeadingUp(true)
            // Apple's second tap spins the map so the way you're facing points up, and changes
            // nothing else. Going through `followUser` here used to also force a 400m tilted
            // navigation camera, so browsing the map and asking to face north-of-you threw you
            // into a 3D street view you never asked for.
            if let location = viewModel.currentLocation {
                let heading = browsingHeading(for: location)
                animateCamera(duration: 0.5) {
                    viewModel.orientToHeading(at: location, heading: heading, camera: camera)
                }
            }
        case .followHeading:
            Haptics.select()
            trackingMode = .follow
            Preferences.setBrowsingHeadingUp(false)
            if let location = viewModel.currentLocation {
                animateCamera(duration: 0.5) {
                    viewModel.straightenToNorth(at: location, camera: camera)
                }
            }
        }
    }

    /// How far up from the bottom the floating map buttons (recenter/layers, compass) sit —
    /// tied directly to the fixed height/fraction the sheet is actually resting at, rather than
    /// a measured content height, which ran the buttons a card's-height too high above the
    /// directions card.
    ///
    /// This has to check every detent in `sheetDetents`, not just the resting one — collapsing
    /// the sheet to its short peek height used to leave the buttons stranded up at the home
    /// detent's fraction because this only ever accounted for `.home`/`.directionsRest`.
    /// How much of the viewport the sheet is covering right now, as a share of it.
    ///
    /// Feeds `MapViewModel.bottomInsetFraction` so recentring lands the blue dot in the middle of
    /// the map you can see rather than the middle of the window. Mirrors the detents in
    /// `sheetDetents`, same as `mapControlsBottomPadding` below.
    private var sheetCoveredFraction: Double {
        guard !navigationViewModel.isActive, isSearchSheetPresented else { return 0 }
        // Docked beside the map on a wide window, the card covers none of its bottom.
        if isSheetDockedLeading { return 0 }
        let height: CGFloat
        if searchDetent == .large {
            height = screenHeight * 0.92
        } else if directionsViewModel.isActive {
            height = searchDetent == .directionsCollapsed ? 78 : DirectionsRestDetent.height(forWindow: screenHeight)
        } else if searchDetent == .collapsedBar {
            height = collapsedHeight
        } else {
            height = HomeDetent.height(forWindow: screenHeight)
        }
        // The sheet's measured height once it has one: the detents floor at ~430pt, so on a
        // short window the nominal height left the credits and the route fit under the card.
        // Never less than the detent's own height: the content measures short of the home
        // indicator (and the keyboard), which left ordinary iPhones a little under-covered.
        let covered = !usesInlineCard && settledSheetHeight > 0 ? max(settledSheetHeight, height) : height
        return min(max(covered / max(screenHeight, 1), 0), 0.9)
    }

    /// On a wide window the map stays live beside the search panel, and the search page opens
    /// with the keyboard up across the whole width; the credits ride above it instead of
    /// sitting underneath, where the unfolded Duo showed no wordmark at all.
    private var keyboardOrnamentLift: CGFloat {
        MapOrnamentLayout.keyboardLift(bottomInset: keyboardBottomSafeArea, keyboardFreeBottomInset: keyboardFreeBottomSafeArea,
                                       isWide: isWideLayout, isNavigating: navigationViewModel.isActive)
    }

    /// The credits start past a panel or card down the leading edge of a wide window. Bottom
    /// left, the unfolded Duo's search page and docked place card both covered the wordmark
    /// and (i), which Mapbox's terms need visible.
    private var ornamentLeadingInset: CGFloat {
        MapOrnamentLayout.leadingInset(isWide: isWideLayout, isNavigating: navigationViewModel.isActive,
                                       searchPanelWidth: isShowingSearchScreen ? wideSearchPanelWidth : nil,
                                       hasDockedCard: isSheetDockedLeading && isSearchSheetPresented,
                                       measuredCardEdge: searchSheetReach, fallbackCardEdge: dockedCardFallbackEdge)
    }

    /// How far the docked card reaches into the window, from its last measured frame.
    /// Nil before the card has been measured; 0 when it turned out not to be docked.
    private var searchSheetReach: CGFloat? {
        searchSheetFrame == .zero || abs(searchSheetFrameWindowWidth - screenWidth) > 1 ? nil
            : MapOrnamentLayout.dockedCardReach(frame: searchSheetFrame, windowWidth: screenWidth,
                                                windowHeight: screenHeight, sideInset: horizontalSafeInset)
    }

    private func owesRouteFit(_ kind: PendingRouteFit.Kind) {
        pendingRouteFit.request(kind, at: .now)
        // If the settled height never changes (the same height again), no settle arrives.
        routeFitDeadline?.cancel()
        routeFitDeadline = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            // While a height is still settling, look again shortly rather than give up: its
            // settle normally makes the fit, and this catches one that never lands.
            while !Task.isCancelled, pendingRouteFit.pending != nil {
                if let kind = pendingRouteFit.deadline(at: .now) { makeRouteFit(kind); return }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    private func makeOwedRouteFit(measuredAt: Date) {
        guard let kind = pendingRouteFit.settle(measuredAt: measuredAt) else { return }
        routeFitDeadline?.cancel()
        makeRouteFit(kind)
    }

    private func makeRouteFit(_ kind: PendingRouteFit.Kind) {
        guard directionsViewModel.isActive, !navigationViewModel.isActive,
              let selected = directionsViewModel.selectedRoute else { return }
        switch kind {
        case .explicit:
            releaseCamera()
            trackingMode = .off
            viewModel.fitCamera(toRoute: selected.boundingMapRect)
        case .layout: layoutRefitRevision &+= 1
        }
    }

    /// The docked card's trailing edge before it has been measured: its share of the open Duo on its
    /// side (about 660 of 951pt), so the first frame's credits and route fit aren't under it.
    private var dockedCardFallbackEdge: CGFloat { (screenWidth * 0.7).rounded() }

    /// iOS can resolve leading placement to a bottom sheet, as on the open Duo in portrait.
    private var isSheetDockedLeading: Bool {
        guard #available(iOS 27.0, *), isWideLayout else { return false }
        // Before the card is measured, judge by the window: iOS docks it down a side only on a
        // window wider than tall, and gives an upright one a bottom sheet.
        guard isSearchSheetPresented, let reach = searchSheetReach else {
            return MapOrnamentLayout.windowDocksCards(width: screenWidth, height: screenHeight)
        }
        return reach > 0
    }

    /// Where the browse controls sit above the sheet, for a sheet `sheetHeight` tall. Called
    /// from `SheetFollowingPadding` with the live height, so a drag doesn't re-run `body`.
    private func mapControlsBottomPadding(sheetHeight: CGFloat) -> CGFloat {
        if isSheetDockedLeading { return 12 }
        if searchDetent == .large {
            // The sheet covers nearly the whole screen at `.large`; hug the controls just under
            // the search bar's row instead of a bottom offset that'd sit under the sheet.
            return screenHeight - 140
        }
        if directionsViewModel.isActive, searchDetent == .directionsCollapsed { return 78 + 12 }
        if !directionsViewModel.isActive, searchDetent == .collapsedBar { return collapsedHeight + 12 }
        let nominal = directionsViewModel.isActive
            ? DirectionsRestDetent.height(forWindow: screenHeight) : HomeDetent.height(forWindow: screenHeight)
        // The system sheet's measured height only where it outgrows the detent: the detents
        // floor at ~430pt, so on a short window (iPhone Duo, open) the nominal fraction put the
        // buttons under the sheet's top edge. Elsewhere the nominal height moves with the detent
        // change and its animation; the measurement lands a frame later. The closed Duo's
        // inline card keeps its own heights.
        if isSearchSheetPresented, !usesInlineCard, sheetHeight > nominal + 4 {
            return min(sheetHeight, screenHeight - 140) + 12
        }
        return nominal + 12
    }

    /// The search sheet only comes up when there's something for it to show: a search session,
    /// a selected place, or directions. The bare home screen is the map plus glass chrome.
    private var isSearchSheetPresented: Bool {
        !navigationViewModel.isActive && !isShowingSearchScreen
            && (isSearching || searchViewModel.selectedResult != nil || directionsViewModel.isActive)
    }

    private func openSearch(focus: Bool) {
        isShowingSearchScreen = true
    }

    /// Google Maps' front screen: glass search pill and category chips up top, layers under them
    /// on the right, and recenter + directions stacked at the bottom right.
    private var homeControlsOverlay: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HomeSearchPill(
                    isRecording: searchViewModel.speechService.isRecording,
                    onSearch: { openSearch(focus: true) },
                    onVoice: {
                        openSearch(focus: false)
                        searchViewModel.toggleVoiceSearch()
                    },
                    onProfile: { homeSheet = .profile }
                )
                .padding(.horizontal, 12)
                // A pill stretched across a wide window reads as a toolbar; keep it phone-sized
                // and let the chips run on beside the map.
                .frame(maxWidth: isWideLayout ? Self.widePanelWidth : .infinity)
                .frame(maxWidth: .infinity, alignment: .leading)
                HomeCategoryChips(activeCategory: searchViewModel.activeCategory) { category in
                    searchViewModel.browseCategory(
                        title: category.title,
                        symbol: category.symbol,
                        includedTypes: category.types,
                        near: viewModel.currentLocation?.coordinate
                    )
                    // Tapping the open chip again closes the category; otherwise the results
                    // list opens in the sheet at its resting height, keyboard down.
                    if searchViewModel.activeCategory != nil {
                        isShowingSearchScreen = true
                    }
                }
                // Unfolded iPhone Duo: the clock and signal ring sit in the top-right corner, and
                // the chip row ran on underneath them.
                .clearsReservedRegions(isWideLayout)
            }
            // Unfolded Duo in landscape has no top inset, and the pill sat on the glass's edge.
            .padding(.top, isWideLayout ? max(8, Self.wideCornerInset / 2 - topSafeArea) : 8)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { homeChromeHeight = $0 }

            HStack(alignment: .top) {
                Spacer()
                HomeGlassCircleButton(systemName: "square.3.layers.3d", accessibilityLabel: "Map modes") {
                    Haptics.tap()
                    homeSheet = .mapModes
                }
                .accessibilityIdentifier("mapModesButton")
                // Centred over the wider Directions button at the foot of the same edge.
                .frame(width: Self.homeColumnWidth)
            }
            .padding(.horizontal, isWideLayout ? Self.wideCornerInset : 12)
            .padding(.top, isWideLayout ? Self.wideCornerInset : 12)
            .overlay(alignment: .top) {
                if searchViewModel.showSearchHereButton {
                    searchHereOverlay
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, topNoticeClearance)

            Spacer()

            HStack(alignment: .bottom) {
                if showsStreetControls {
                    GlassEffectContainer(spacing: 4) {
                        VStack(spacing: 4) {
                            ClearMapButton {
                                toggle3D()
                            } label: {
                                Text(is3D ? "2D" : "3D")
                                    .scaledFont(size: 16, weight: .semibold, relativeTo: .callout)
                            }
                            lookAroundButton
                        }
                    }
                    .padding(.bottom, Self.creditsClearance)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                Spacer()
                GlassEffectContainer(spacing: 12) {
                    VStack(spacing: 12) {
                        if showsCompass {
                            LiveCompassRoseButton(bearing: liveBearing, restingHeading: currentCamera?.heading, isDial: showsFloorButton) {
                                if trackingMode == .followHeading { trackingMode = .follow; Preferences.setBrowsingHeadingUp(false) }
                                straightenMap()
                            }
                            .transition(.scale.combined(with: .opacity))
                        }
                        floorButton
                        HomeGlassCircleButton(
                            systemName: trackingMode.locationSymbol,
                            tint: trackingMode == .off ? .primary : .accentColor,
                            accessibilityLabel: trackingMode.locationAccessibilityLabel,
                            action: handleLocationButtonTap
                        )
                        .accessibilityIdentifier("locationButton")
                        HomeDirectionsButton {
                            Haptics.tap()
                            if let selected = searchViewModel.selectedResult {
                                directionsViewModel.start(destination: selected, from: viewModel.currentLocation)
                            } else {
                                routesToNextSelection = true
                                openSearch(focus: true)
                            }
                        }
                    }
                }
            }
            .overlay(alignment: .bottom) {
                // Nothing of the row's own height to go by: the pills and a wide window's dock
                // rise from its foot, between the two columns.
                VStack(spacing: 8) {
                    browsePill(hidden: false, besideColumn: Self.homeColumnWidth, bottom: 0)
                    if showsLiveCameras, liveCameras.isAllowed, !showsLiveCameraDock {
                        LiveCameraPill(count: liveCameras.count) {
                            Haptics.tap()
                            foldLiveCameras(false)
                        }
                        .padding(.horizontal, Self.homeColumnWidth + 8)
                        .transition(.scale.combined(with: .opacity))
                    }
                    if showsLiveCameraDock, isWideLayout {
                        liveCameraDock.frame(maxWidth: 420).padding(.horizontal, Self.homeColumnWidth + 8)
                    }
                }
                .padding(.bottom, showsLiveCameraDock && isWideLayout ? 8 : Self.creditsClearance)
            }
            .padding(.horizontal, isWideLayout ? Self.wideCornerInset : 12)
            .padding(.bottom, 12)
            if showsLiveCameraDock, !isWideLayout {
                liveCameraDock.padding(.horizontal, 12)
            }
            floorBanner
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: searchViewModel.showSearchHereButton)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isMapRotated)
        .animation(reduceMotion ? nil : .snappy(duration: 0.35), value: isCloseEnoughForStreetControls)
    }

    private var mapControlsOverlay: some View {
        VStack {
            if searchViewModel.showSearchHereButton && !directionsViewModel.isActive {
                searchHereOverlay
                    .transition(.move(edge: .top).combined(with: .opacity))
                    // A short map keeps its whole height for the controls (below), so there only
                    // this button steps clear of the notice.
                    .padding(.top, mapShowsAboveSheet ? 54 : max(54, topNoticeClearance + 8))
            }
            Spacer()
            HStack(alignment: .bottom) {
                if showsStreetControls {
                    GlassEffectContainer(spacing: 4) {
                        VStack(spacing: 4) {
                            ClearMapButton {
                                toggle3D()
                            } label: {
                                Text(is3D ? "2D" : "3D")
                                    .scaledFont(size: 16, weight: .semibold, relativeTo: .callout)
                            }
                            lookAroundButton
                        }
                    }
                    // Same clearance as the home screen: the Mapbox wordmark and scale bar ride
                    // just above the sheet, and on a short window (iPhone Duo unfolded) these
                    // buttons sat right on top of them.
                    // With the credits in the bottom-right corner instead, level with the lifted
                    // location and map-mode pair.
                    .padding(.bottom, navigationViewModel.isActive ? 0
                             : browsingCreditsInCorner ? MapOrnamentLayout.cornerCreditsLift : Self.creditsClearance)
                    // Past a card docked down the leading edge, which otherwise covered them.
                    .padding(.leading, isSheetDockedLeading && isSearchSheetPresented
                             ? max(0, (searchSheetReach ?? dockedCardFallbackEdge) - 4) : 0)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: searchSheetReach)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }


                Spacer()

                // Closed iPhone Duo with a card up: stacked, the compass reached a few points
                // under the status pill, and the whole column then stepped left of the pill
                // into the middle of the map. Beside the location button it stays clear.
                let compassLayout = usesInlineCard && isSearchSheetPresented
                    ? AnyLayout(HStackLayout(alignment: .bottom, spacing: 8))
                    : AnyLayout(VStackLayout(spacing: 8))
                compassLayout {
                    if showsCompass {
                        LiveCompassRoseButton(bearing: liveBearing, restingHeading: currentCamera?.heading, isDial: showsFloorButton) {
                            // Straightening the map is also how you leave compass mode. Without
                            // this the map snapped straight back to your heading on the next
                            // magnetometer reading, so the compass button looked broken.
                            if trackingMode == .followHeading { trackingMode = .follow; Preferences.setBrowsingHeadingUp(false) }
                            // Mid-trip the same tap means "stop spinning the map" — and it has to
                            // stick, or the next fix's course-up camera would spin it straight
                            // back. Recentring is what undoes it.
                            if navigationViewModel.isActive { isNavigationNorthUp = true }
                            straightenMap()
                        }
                        .transition(.scale.combined(with: .opacity))
                    }
                    floorButton
                    FusedRightControls(
                        trackingMode: trackingMode,
                        onRecenter: handleLocationButtonTap,
                        onOpenMapModes: {
                            Haptics.tap()
                            isShowingMapModes = true
                        }
                    )
                }
                // With a card resting over the map these sit level with iPhone Duo's status
                // rail, which covered them; step left of whatever the rail reserves. Not once
                // they stand in the open Duo's column, under its clock, on purpose.
                .clearsReservedRegions(!browseColumnOnStatusColumn)
                // In the status column, centred under the clock: past the overlay's own margin
                // and the column's safe area (the overlay sits inside the safe area). An offset,
                // not negative padding: in this HStack the padding could only take the column's
                // own 48pt back, not the 88pt the reach needs. Taps follow the offset. Left to
                // right only (`browseColumnOnStatusColumn`), so +x is towards the column.
                .offset(x: browseColumnOnStatusColumn
                        ? -MapOrnamentLayout.statusColumnPadding(width: Self.browseColumnWidth, overhang: railWidth,
                                                                 margin: Self.wideCornerInset)
                        : 0)
                // Under the clock, however tall music or a Live Activity makes the column: an open
                // floor list takes the room that leaves, and scrolls.
                .padding(.top, browseColumnOnStatusColumn
                         ? StatusColumnReader.topClearance(under: statusColumn, safeTop: topSafeArea + mapControlsTopClearance) : 0)
                // Room for the credits in the corner beneath.
                .padding(.bottom, browsingCreditsInCorner ? MapOrnamentLayout.cornerCreditsLift : 0)
            }
            .overlay(alignment: .bottom) { browsePill(hidden: navigationViewModel.isActive, besideColumn: Self.browseColumnWidth) }
            // The unfolded panel's corners are deeply rounded and its edge sits right at the
            // bezel; controls at the usual 12 pt hug the corner.
            .padding(.horizontal, isWideLayout ? Self.wideCornerInset : 12)
            .modifier(SheetFollowingPadding(sheet: liveSheet, animation: reduceMotion ? nil : .smooth(duration: 0.3)) {
                mapControlsBottomPadding(sheetHeight: $0)
            })
            // Below the weather chip in the top-left corner: an open floor list on a short map
            // (a place card up) grew up under it. The list shrinks and scrolls instead.
            .padding(.top, mapControlsTopClearance)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: directionsViewModel.isActive)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: searchDetent)
            .animation(reduceMotion ? nil : .snappy(duration: 0.35), value: isCloseEnoughForStreetControls)
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: indoor.isShowing)
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: indoor.browseTitle)
            floorBanner
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: searchViewModel.showSearchHereButton)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isMapRotated)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: isFloorListOpen)
    }

    /// What the controls over a card leave free at the top, for the weather chip and the notice.
    private var mapControlsTopClearance: CGFloat {
        (showsWeatherChip ? Self.weatherChipClearance : 0) + (mapShowsAboveSheet ? topNoticeClearance : 0)
    }

    /// In an airport Mapbox has the plans of. Not on a trip: the drive's camera never reaches the model,
    /// so one started at an airport would keep its roads' colour all the way.
    private var drawsAirportApron: Bool {
        indoor.isAtAirport && airportIndoor.isShowing && mapMode != .satellite && !navigationViewModel.isActive
    }

    /// The floors of the plan that's drawn: ours when it draws (a terminal Mapbox doesn't map, even
    /// with a mapped one nearby), else Mapbox's. A plan is kept with its floor while zoomed out past
    /// the fade, but its floors show, and answer, only while it's visibly drawn.
    private var showsFloorButton: Bool {
        guard showsStreetControls, indoor.isPlanShown else { return false }
        if indoor.drawsOwnFloorPlan {
            return IndoorFloorButton.canShow(levels: indoor.levels, selected: indoor.selectedLevel)
        }
        return IndoorFloorButton.canShow(levels: airportIndoor.levels, selected: airportIndoor.selectedLevel)
    }

    /// Inside a venue the compass stays up on a map facing north too, over the floor button, as
    /// Apple's does. It makes way for an open floor list: on a short map (a card up) the two
    /// together outgrew the space.
    private var showsCompass: Bool { showsFloorButton ? !isFloorListOpen : isMapRotated }

    /// Apple's floor control, at the right edge directly under the compass.
    @ViewBuilder
    private var floorButton: some View {
        if showsFloorButton {
            IndoorFloorButton(levels: indoor.drawsOwnFloorPlan ? indoor.levels : airportIndoor.levels,
                              selected: indoor.drawsOwnFloorPlan ? $indoor.pickedLevel : $airportIndoor.pickedLevel,
                              onExpandedChange: { isFloorListOpen = $0 }, openRequested: $floorListOpenRequested)
                .transition(.scale.combined(with: .opacity))
        }
    }

    /// Apple's "Browse <Venue>", centred along the bottom of the map that shows, past a card
    /// docked beside it. The same room is kept on both sides, for the wider of the control
    /// columns, so it stays in the middle whichever of them is up.
    @ViewBuilder
    private func browsePill(hidden: Bool, besideColumn columnWidth: CGFloat, bottom: CGFloat = MapScreen.creditsClearance) -> some View {
        if let venue = indoor.browseTitle, !hidden, mapShowsAboveSheet {
            IndoorBrowseButton(venueName: venue) {
                Haptics.tap()
                isShowingVenueDirectory = true
            }
            .padding(.bottom, bottom)
            .padding(.leading, max(0, topNoticeLeading - 4) + columnWidth + 8)
            // The location and map-mode pair stands in the status column beside a card, outside
            // this row: nothing to keep clear of there.
            .padding(.trailing, topNoticeLeading > 0 && browseColumnOnStatusColumn ? 0 : columnWidth + 8)
            .transition(.scale.combined(with: .opacity))
        }
    }

    /// While the floor list is open: "Level 3" over the venue's name, as Apple's banner reads.
    @ViewBuilder
    private var floorBanner: some View {
        if isFloorListOpen, !navigationViewModel.isActive {
            let ownPlan = indoor.drawsOwnFloorPlan && indoor.levels.count > 1
            let value = ownPlan ? indoor.selectedLevel : airportIndoor.pickedLevel
            let level = (ownPlan ? indoor.levels : airportIndoor.levels).first { $0.value == value }
            let venue = indoor.knownVenue.map { $0.isAirport && $0.shortName != $0.name ? "\($0.name) (\($0.shortName))" : $0.name }
                ?? indoor.directoryTitle
            IndoorFloorBanner(level: level, venue: venue, purpose: ownPlan ? level?.purpose : airportIndoor.selectedFloorDescription)
                .padding(.horizontal, isWideLayout ? Self.wideCornerInset : 12)
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// The plan outline on screen, compared by shape (`VenueTapTargets.planShown`).
    /// With the venue's name and the directory's size, which pick the venue the plan is of and
    /// can arrive after it.
    private struct PlanOutlineKey: Equatable {
        let values: [Double]?
        let name: String?
        let venues: Int
        init(_ ring: [CLLocationCoordinate2D]?, name: String?, venues: Int) {
            values = ring.map { points in points.flatMap { [$0.latitude, $0.longitude] } }
            self.name = name
            self.venues = venues
        }
    }

    /// What the "Look Inside" labels are built from (`lookInsideLabels`).
    private struct LookInsideInputs: Equatable {
        let venues: [KnownVenue]
        let structures: [MapboxIndoorStructure]
    }

    /// The accuracy halo's radius in screen points, or 0 when there's nothing worth drawing.
    ///
    /// Hidden below 25m because a good open-sky fix doesn't need a caveat and a permanent ring
    /// around the dot would just be noise, and clamped at the top so a really bad fix — the kind
    /// you get on a platform underground — shades the neighbourhood rather than the whole screen.
    /// A route line the way iOS draws one: a dark casing with the colour laid on top of it.
    ///
    /// One flat stroke is what a route looks like in a hobby app. Apple's has an outline, and it
    /// isn't decoration — a plain blue line loses its edges against a blue-grey arterial or a
    /// body of water, and a J-brown one disappears over a park. The casing gives the line a
    /// constant edge so it reads as something laid *on* the map at any zoom, in light or dark.
    @MapboxMaps.MapContentBuilder
    private func routeStroke(
        coordinates: [CLLocationCoordinate2D],
        color: Color,
        width: CGFloat,
        dash: [CGFloat] = [],
        casingWidth: CGFloat = 3
    ) -> some MapboxMaps.MapContent {
        let path = RoundedPathCache.rounded(coordinates)
        MapboxRouteLine(coordinates: path)
            .stroke(
                RouteLineStyle.edge(for: color),
                style: StrokeStyle(lineWidth: width + casingWidth, lineCap: .round, lineJoin: .round, dash: dash)
            )
        MapboxRouteLine(coordinates: path)
            .stroke(RouteLineStyle.fill(for: color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round, dash: dash))
    }

    /// Apple's amber-and-red traffic colouring, painted over the route line.
    ///
    /// Drawn on top of the route rather than instead of it, which is both simpler and what Apple
    /// does: the blue line is the route, and the colour is a warning laid over the stretches that
    /// aren't moving. Anywhere the reading is `normal`, or missing entirely, nothing is drawn and
    /// the route's own colour shows through — so partial data degrades into "no warning here"
    /// rather than into a gap in the line.
    ///
    /// Full width with its own darker edge, as Apple draws it: the slow stretch *is* the line
    /// there, amber or red end to end, rather than a thin stripe inside a blue one.
    @MapboxMaps.MapContentBuilder
    private func congestionOverlay(
        for route: RouteOption,
        width: CGFloat,
        after progressIndex: Int? = nil,
        from carPoint: CLLocationCoordinate2D? = nil
    ) -> some MapboxMaps.MapContent {
        // Traffic off in Settings → Map, or switched off from Kova Tower: the route is drawn
        // in its plain color.
        ForEvery(showsTrafficSetting && RemoteFlags.allows(.trafficColoring) ? route.congestionSpans : []) { span in
            let ahead = RoundedPathCache.rounded(span.coordinates(after: progressIndex, startingAt: carPoint))
            if let color = span.level.overlayColor, ahead.count > 1 {
                MapboxRouteLine(coordinates: ahead)
                    .stroke(
                        RouteLineStyle.edge(for: color),
                        style: StrokeStyle(lineWidth: width + 3, lineCap: .round, lineJoin: .round)
                    )
                MapboxRouteLine(coordinates: ahead)
                    .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
        }
    }

    /// The route line while a trip is actually running.
    ///
    /// `routeStroke` with a wider edge, so the line holds its shape at speed. The white halo that
    /// used to sit under it is gone: Apple's line is a blue ribbon with a deeper-blue edge and
    /// nothing else, and the halo made ours look outlined twice.
    @MapboxMaps.MapContentBuilder
    private func navigationRouteStroke(
        coordinates: [CLLocationCoordinate2D],
        color: Color,
        width: CGFloat,
        dash: [CGFloat] = []
    ) -> some MapboxMaps.MapContent {
        let path = RoundedPathCache.rounded(coordinates)
        MapboxRouteLine(coordinates: path)
            .stroke(
                RouteLineStyle.edge(for: color),
                style: StrokeStyle(lineWidth: width + 4, lineCap: .round, lineJoin: .round, dash: dash)
            )
        MapboxRouteLine(coordinates: path)
            .stroke(RouteLineStyle.fill(for: color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round, dash: dash))
    }

    /// Where to draw the user: pulled onto the route while a trip is running, the raw fix
    /// otherwise. See `NavigationViewModel.matchedCoordinate` for when the match is trusted —
    /// a fix that disagrees with the route by more than its own error bar is drawn where the
    /// phone actually says it is.
    /// The location button's glyph during a trip.
    ///
    /// Shows whether tracking is off, north-up, or heading-up, matching the browsing control.
    private var navigationLocationSymbol: String {
        if isCameraUserControlled { return "location" }
        if isNavigationNorthUp { return "location.fill" }
        return "location.north.line.fill"
    }

    private var navigationLocationAccessibilityLabel: String {
        if isCameraUserControlled { return "Recenter on route" }
        return "Following route"
    }

    /// The dot's position and facing, in the shape Mapbox's puck wants. While navigating the
    /// course comes from the route first — a phone lying on the passenger seat isn't facing the
    /// way the car is going.
    private var puckState: MapboxPuckState? {
        guard let location = viewModel.currentLocation else { return nil }
        let navigating = navigationViewModel.isActive
        // On a trip, the vehicle exactly as the car's screen draws it: one position (on the
        // route while snapped, with hysteresis), one bearing, one speed, one time (which moves
        // on through dead reckoning).
        let vehicle = navigating ? navigationViewModel.vehicle : nil
        let bearing: Double? = navigating
            ? (navigationViewModel.travelCourse ?? viewModel.currentHeading)
            : (trackingMode == .followHeading ? browsingHeading(for: location) : viewModel.currentHeading)
        return MapboxPuckState(
            coordinate: vehicle?.coordinate ?? puckCoordinate(for: location),
            bearing: bearing,
            isNavigating: navigating,
            isLockedUpright: !isCameraUserControlled
                && (navigating ? !isNavigationNorthUp : trackingMode == .followHeading),
            headingAccuracy: viewModel.currentHeadingAccuracy ?? 30,
            accuracyMetres: viewModel.horizontalAccuracy,
            timestamp: vehicle?.timestamp ?? location.timestamp, speed: vehicle?.speed ?? location.speed,
            predictionPath: vehicle?.isSnapped == true ? navigationViewModel.pathAhead(limit: 64) : [],
            isStopped: MapboxPuckState.stopEvidence(location, shownAt: vehicle?.timestamp ?? location.timestamp)
        )
    }

    /// Which cameras get a marker during a drive.
    nonisolated static func cameraMarkers(_ cameras: [SpeedCamera], alertsOn: Bool, tollsAndTraffic: Bool) -> [SpeedCamera] {
        cameras.filter { camera in
            if camera.type.isToll { return tollsAndTraffic && alertsOn }
            return alertsOn
        }
    }

    /// The route of a drive in progress, for the line that is trimmed at the dot.
    private var liveRoute: MapboxLiveRoute? {
        // Any trip on the road, a bicycle's included: `isDrivingTrip` is for the car's screen.
        guard navigationViewModel.drawsLiveRouteLine, let route = navigationViewModel.route else { return nil }
        // Traffic off in Settings → Map drops the congestion colors here too.
        let spans = showsTrafficSetting && RemoteFlags.allows(.trafficColoring)
            ? route.congestionSpans.map { MapboxLiveRoute.Span(start: $0.range.lowerBound, end: $0.range.upperBound - 1, level: $0.level) }
            : []
        return MapboxLiveRoute(routeID: route.id, coordinates: route.coordinates, spans: spans,
                               geometryRevision: navigationViewModel.geometryRevision)
    }

    private func puckCoordinate(for location: CLLocation) -> CLLocationCoordinate2D {
        guard navigationViewModel.isActive else { return location.coordinate }
        return navigationViewModel.matchedCoordinate ?? location.coordinate
    }

    /// Which way the map is facing right now, -180...180. `currentCamera` only updates when the
    /// map comes to rest, which it never does while it follows a drive, so on its own the
    /// compass kept showing (or hiding) for whatever the map was doing before you set off.
    private var mapHeading: Double {
        Self.signedHeading(liveBearing.degrees ?? currentCamera?.heading ?? 0)
    }

    nonisolated static func signedHeading(_ degrees: Double) -> Double {
        var heading = degrees.truncatingRemainder(dividingBy: 360)
        if heading > 180 { heading -= 360 }
        if heading < -180 { heading += 360 }
        return heading
    }

    /// Watchers for values that change many times a second. Each reads its value in its own
    /// `body`, so only it is invalidated, and tells the screen only what the screen needs.
    @ViewBuilder
    private var liveReadWatchers: some View {
        // The sheet's live height decides only whether 300pt of map shows above it.
        ObservedChange<Bool?>(value: { liveSheet.value > 0 ? screenHeight - liveSheet.value >= 300 : nil },
                              initial: true) { _, leaves in
            guard sheetLeavesMapRoom != leaves else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { sheetLeavesMapRoom = leaves }
        }
        // The compass shows once the map faces more than 1.5° off north.
        ObservedChange<Bool>(value: { abs(mapHeading) > 1.5 }, initial: true) { _, rotated in
            if mapIsRotated != rotated { mapIsRotated = rotated }
        }
        // Compass-driven camera rotation ONLY applies once the user explicitly opts in via the
        // location button's heading mode (2nd tap) — never automatically, not even while
        // navigating. Otherwise the base map stays fixed and only the blue dot's heading cone
        // moves, matching how iOS itself behaves.
        ObservedChange<CLLocationDirection?>(value: { viewModel.currentHeading }) { _, newHeading in
            followCompass(newHeading)
        }
        // The Transit map turned on (or a card closed over it) with the map standing still, or its
        // tables answering.
        ObservedChange<TransitTrigger>(value: { transitTrigger }, initial: true) { _, _ in
            updateTransit(center: mapCenter, distance: currentCamera?.distance)
        }
        // Another route, a trip begun or ended, the drive's cameras arriving, or warnings being
        // turned off or not allowed here: mark the cameras again.
        ObservedChange<CameraPinsTrigger>(value: { cameraPinsTrigger }, initial: true) { _, _ in
            cameraPins.show(cameraPinsTrigger.scope,
                            line: (navigationViewModel.isActive ? navigationViewModel.route : directionsViewModel.selectedRoute)?.coordinates ?? [],
                            held: speedCameras)
        }
        // The layer switched on or off, a trip begun or ended, or its route changed.
        ObservedChange<LiveCamerasModel.Scope>(value: { liveCameraScope }, initial: true) { _, scope in
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) {
                liveCameras.show(scope, line: navigationViewModel.route?.coordinates ?? [])
            }
        }
    }

    private var liveCamerasAreOn: Bool {
        LiveCamerasModel.isOn(layer: showsLiveCameras, trip: tripShowsLiveCameras, isNavigating: navigationViewModel.isActive)
    }

    private func turnLiveCameras(on: Bool) {
        Haptics.tap()
        if navigationViewModel.isActive { tripShowsLiveCameras = on } else { showsLiveCameras = on }
    }

    private var liveCameraScope: LiveCamerasModel.Scope {
        guard liveCamerasAreOn, liveCameras.isAllowed else { return .off }
        if navigationViewModel.isActive {
            guard tripMode == .automobile, let route = navigationViewModel.route else { return .off }
            return .drive(id: route.id, revision: navigationViewModel.geometryRevision)
        }
        return directionsViewModel.isActive || searchViewModel.activeGuide != nil ? .off : .browse
    }

    private var liveCameraMarks: LiveCameraMarks {
        guard liveCameras.scope != .off else { return LiveCameraMarks() }
        let isDrive = liveCameras.scope.isDrive
        // Folded, no pictures stand for the pins: dots are enough. A drive's pins are all it has.
        let pins = isDrive || showsLiveCameraDock ? liveCameras.sites.map(\.camera) : []
        return LiveCameraMarks(all: isDrive ? [] : liveCameras.all, revision: liveCameras.revision,
                               shown: pins, open: liveCameras.open, isDrive: isDrive)
    }

    /// The strip unfolded, or a picture open: while the map is in front, and on a drive.
    private var showsLiveCameraDock: Bool {
        guard liveCameras.scope != .off, !liveCamerasFolded || liveCameras.open != nil else { return false }
        return liveCameras.scope.isDrive ? !isTripListExpanded && driveHasRoomForPictures : !isSearchSheetPresented && !isShowingSearchScreen
    }

    /// Not on a phone on its side: the turn banner and the trip card fill its height, and the
    /// pictures would cover the next turn. The cameras are still marked on the map.
    private var driveHasRoomForPictures: Bool { screenHeight >= 500 }

    private var liveCameraDock: some View {
        LiveCameraDock(model: liveCameras,
                       // Short enough to leave a map above it on the smallest phones.
                       pictureHeight: navigationViewModel.isActive ? min(150, max(80, screenHeight * 0.2))
                           : isWideLayout ? min(180, max(90, screenHeight * 0.26)) : min(200, screenHeight * 0.25),
                       onFold: { foldLiveCameras(true) },
                       onTurnOff: { turnLiveCameras(on: false) },
                       onOpen: openLiveCamera)
            .padding(.bottom, 8)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { liveCameraDockHeight = height }
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func foldLiveCameras(_ folded: Bool) {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { liveCamerasFolded = folded }
    }

    /// A camera tapped on the map.
    private func selectLiveCamera(_ id: String) {
        // The dock stands where a place's card does.
        if !navigationViewModel.isActive, searchViewModel.selectedResult != nil { searchViewModel.clearSelection() }
        guard !navigationViewModel.isActive || driveHasRoomForPictures, let camera = liveCameras.camera(id: id) else { return }
        openLiveCamera(camera)
    }

    private func openLiveCamera(_ camera: LiveCamera) {
        Haptics.tap()
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { liveCameras.open(camera) }
        // On a drive the map stays with the car.
        guard !navigationViewModel.isActive, let now = movingCamera.camera ?? currentCamera,
              let centre = LiveCamerasModel.centre(showing: camera.coordinate, from: now.centerCoordinate, distance: now.distance,
                                                   heading: now.heading, pitch: now.pitch) else { return }
        trackingMode = .off
        flyCamera(to: centre, distance: now.distance, pitch: now.pitch, heading: now.heading)
    }

    /// The part of the map to look for cameras in: between the search field and the tab bar or dock.
    private func liveCameraWindow(_ context: MapboxCameraContext) -> LiveCamerasModel.Window {
        let region = context.region
        let box = CameraBox(south: region.center.latitude - region.span.latitudeDelta / 2, west: region.center.longitude - region.span.longitudeDelta / 2,
                            north: region.center.latitude + region.span.latitudeDelta / 2, east: region.center.longitude + region.span.longitudeDelta / 2)
        // Turned or tilted, the top of the screen is no longer the box's north.
        guard abs(context.camera.heading) < 2, context.camera.pitch < 2 else {
            return LiveCamerasModel.Window(box: box, centre: region.center, zoom: context.zoom)
        }
        let whole = max(screenHeight + topSafeArea + 83, 1), height = box.north - box.south
        let seen = CameraBox(south: box.south + height * (83 + (showsLiveCameraDock && !isWideLayout ? liveCameraDockHeight : 0)) / whole, west: box.west,
                             north: box.north - height * (topSafeArea + homeChromeHeight) / whole, east: box.east)
        return LiveCamerasModel.Window(box: seen, centre: CLLocationCoordinate2D(latitude: (seen.south + seen.north) / 2, longitude: region.center.longitude),
                                       zoom: context.zoom)
    }

    private struct CameraPinsTrigger: Equatable {
        let scope: CameraPinsModel.Scope
        let held: Int
    }

    private var cameraPinsTrigger: CameraPinsTrigger {
        CameraPinsTrigger(scope: marksCameras ? cameraRouteScope : .off, held: speedCameras.revision)
    }

    /// The Speed Cameras switch, in a country where marking them is legal (`CameraWarningLaw`).
    private var marksCameras: Bool { observedSpeedCameraAlerts && cameraWarningRegion.allowsEnforcementWarnings }

    private var cameraRouteScope: CameraPinsModel.Scope {
        if navigationViewModel.isActive {
            return CameraPinsModel.routeScope(mode: tripMode, id: navigationViewModel.route?.id,
                                              revision: navigationViewModel.geometryRevision)
        }
        return CameraPinsModel.routeScope(mode: directionsViewModel.isActive ? directionsViewModel.mode : nil,
                                          id: directionsViewModel.selectedRoute?.id, revision: nil)
    }

    private var cameraPinsContent: CameraPinsContent {
        var content = CameraPinsContent(pins: cameraPins.pins, revision: cameraPins.revision, usesMiles: Preferences.usesMiles())
        if navigationViewModel.isActive { content.hidden = cameraAlerts.shown?.cameraID }
        return content
    }

    private func followCompass(_ newHeading: CLLocationDirection?) {
        guard let newHeading, let location = viewModel.currentLocation else { return }
        guard trackingMode == .followHeading else { return }
        guard !isCameraUserControlled else { return }
        // Rotation runs on its own throttle. It shares nothing with the GPS-follow path any
        // more: the compass fires far more often than fixes arrive, and on one shared clock
        // it was eating the budget and leaving the map trailing behind a moving rider.
        animateHeading(duration: 0.25, linear: true) {
            if navigationViewModel.isActive {
                // Matches the fix-driven follow camera exactly. Dropping `speed` here made
                // this command a 350m camera while the GPS path was commanding one sized to
                // how fast you're going, so the two pulsed the zoom against each other; and
                // the raw fix, rather than the route-matched point, un-snapped the puck.
                viewModel.followUser(
                    at: CLLocation(
                        latitude: puckCoordinate(for: location).latitude,
                        longitude: puckCoordinate(for: location).longitude
                    ),
                    heading: navigationViewModel.travelCourse ?? newHeading,
                    speed: location.speed,
                    northUp: isNavigationNorthUp,
                    distanceToManeuver: navigationViewModel.distanceToNextManeuver
                )
            } else {
                viewModel.orientToHeading(at: location, heading: browsingHeading(for: location), camera: liveCamera)
            }
        }
    }

    /// How fast the map need draw while it is mostly out of sight: behind the full-screen search
    /// page (only its blur shows it) or a sheet at the top detent (a strip above it). Never on a
    /// trip, nor beside the search panel on a wide window, where the map stays in view.
    private var mapFrameRateCap: Float? {
        Self.coveredMapFrameRateCap(
            navigating: navigationViewModel.isActive,
            searchScreen: isShowingSearchScreen, wideLayout: isWideLayout,
            sheetAtTop: isSearchSheetPresented && searchDetent == .large,
            sheetDockedLeading: isSheetDockedLeading)
    }

    /// The decision behind `mapFrameRateCap`, on plain values so tests can check every case. A
    /// full-height card docked along the side of a wide window leaves the map beside it in view,
    /// so it is no reason to slow the map.
    nonisolated static func coveredMapFrameRateCap(
        navigating: Bool, searchScreen: Bool, wideLayout: Bool, sheetAtTop: Bool, sheetDockedLeading: Bool
    ) -> Float? {
        guard !navigating else { return nil }
        if searchScreen, !wideLayout { return 30 }
        if sheetAtTop, !sheetDockedLeading { return 30 }
        return nil
    }

    /// Where a command that turns, tilts or moves the map starts from. `currentCamera` only
    /// updates when the map comes to rest: tapped while a pan was still coasting, the 3D button
    /// pulled the map back to where that pan had begun.
    ///
    /// In a flight, or on the way to the last command, it is where the map is going; while it
    /// follows the dot, the zoom and tilt it rests at (a value caught halfway through an ease
    /// would stick), with the place and bearing as they are now (it may not have rested for
    /// miles); otherwise, the camera on screen this frame.
    private var liveCamera: MapCamera? {
        let now = Date()
        if let flight = cameraFlight, now < cameraFlightEndsAt {
            return MapCamera(centerCoordinate: flight.coordinate, distance: flight.distance,
                             heading: flight.heading, pitch: flight.pitch)
        }
        if let askedCamera, now < askedCameraUntil { return askedCamera }
        let moving = movingCamera.camera
        if trackingMode == .off, let moving { return moving }
        guard let camera = currentCamera else { return nil }
        return MapCamera(centerCoordinate: moving?.centerCoordinate ?? camera.centerCoordinate, distance: camera.distance,
                         heading: liveBearing.degrees ?? camera.heading, pitch: camera.pitch)
    }

    private var lookAroundButton: some View {
        LookAroundButton(coordinate: mapCenter ?? viewModel.currentLocation?.coordinate,
                         liveCoordinate: { liveCamera?.centerCoordinate }, pans: mapPans) { lookAround = LookAroundSelection(scene: $0) }
    }

    private var isMapRotated: Bool { mapIsRotated }

    private var searchHereOverlay: some View {
        Button {
            if let center = mapCenter {
                searchViewModel.searchInCurrentRegion(center: center)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                Text("Search Here")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
    }

    private var is3D: Bool {
        (currentCamera?.pitch ?? 0) > 1
    }

    /// The 2D/3D button. The new tilt is written down here as well as sent to the map: the
    /// screen otherwise only learns the map's tilt when the map comes to rest, and while it is
    /// following a moving dot it never rests, so the next location update carried the old tilt
    /// and flattened the map again a second after the tap.
    private func toggle3D() {
        guard let camera = liveCamera else { return }
        Haptics.select()
        let pitch: CGFloat = camera.pitch > 1 ? 0 : MapViewModel.tiltedPitch
        command(MapCamera(centerCoordinate: camera.centerCoordinate, distance: camera.distance,
                          heading: camera.heading, pitch: pitch))
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.4)) {
            viewModel.toggle3D(from: camera)
        }
        commandedPitch = pitch
        commandedPitchUntil = Date().addingTimeInterval(2.5)
        currentCamera = MapCamera(centerCoordinate: camera.centerCoordinate, distance: camera.distance,
                                  heading: camera.heading, pitch: pitch)
    }

    /// Settings → Prefer 3D Map changed: show it now rather than at the next launch.
    private func applyPreferredTilt() {
        guard !navigationViewModel.isActive, let camera = liveCamera else { return }
        let pitch = MapViewModel.restingPitch()
        command(MapCamera(centerCoordinate: camera.centerCoordinate, distance: camera.distance,
                          heading: camera.heading, pitch: pitch))
        animateCamera(duration: 0.4) { viewModel.resetTo2D(from: camera) }
        commandedPitch = pitch
        commandedPitchUntil = Date().addingTimeInterval(2.5)
        currentCamera = MapCamera(centerCoordinate: camera.centerCoordinate, distance: camera.distance,
                                  heading: camera.heading, pitch: pitch)
    }

    /// Apple Maps only shows 3D/Look Around once you're zoomed to roughly street/neighborhood level.
    private var isCloseEnoughForStreetControls: Bool {
        guard let distance = currentCamera?.distance else { return false }
        return distance < 4000
    }

    /// The 3D / Look Around / floor column, and only while there's map enough to stand it in.
    private var showsStreetControls: Bool {
        mapShowsAboveSheet && !isRouteOverviewNarrow && (isCloseEnoughForStreetControls || indoor.isShowing || airportIndoor.isShowing)
    }

    /// Horizontal while a card rests over the map so the rail doesn't cover the map buttons;
    /// back to the rail once the card is pulled to full height, and when nothing is up.
    private var wantsHorizontalStatusBar: Bool {
        if isShowingSearchScreen { return true }
        // A trip keeps the rail, as Apple Maps does: the turn banner fills the width beside
        // it and the trip buttons stand in the rail's own column, under the clock. The
        // horizontal pill took the corner instead, and the banner then had to measure its way
        // around a pill that comes and goes; on a real phone it flipped between two widths.
        // Except while the trip list is pulled up: the tall card reaches the rail and its
        // distance sat underneath it. The banner is hidden then, so the short pill has the
        // top of the screen to itself and the card stops below it.
        if navigationViewModel.isActive { return isTripListExpanded }
        // At every card height: letting the rail return at full height shifted the whole
        // card sideways under it.
        return isSearchSheetPresented && !isWideLayout
    }

    /// Whether at least 300pt of map shows above the sheet. On iPhone Duo's closed screen a
    /// resting place card leaves about 200pt, and controls that assume a tall map (the weather
    /// widget at the top, the 3D and Look Around column rising from the sheet) ended up on top
    /// of each other. Read from `sheetLeavesMapRoom` while a sheet is measured.
    private var mapShowsAboveSheet: Bool {
        guard isSearchSheetPresented, !isSheetDockedLeading else { return screenHeight >= 300 }
        if let sheetLeavesMapRoom { return sheetLeavesMapRoom }
        return screenHeight - mapControlsBottomPadding(sheetHeight: 0) >= 300
    }

    /// Drivers' reports as drawn and spoken: speed traps only with Speed Camera Alerts on and
    /// in a country where warning of them is legal (`CameraWarningLaw`).
    private var shownTrafficReports: [ReportedIncident] {
        let showsTraps = Preferences.showsSpeedTraps(enforcementAllowed: cameraWarningRegion.allowsEnforcementWarnings)
        return showsTraps ? trafficReports.reports : trafficReports.reports.filter { $0.kind != .speedTrap }
    }

    /// A trap is both a local camera cone (so this phone warns on the way back) and a shared
    /// incident report, so everyone else driving the road gets the warning too. OpenStreetMap
    /// maps a fraction of real cameras; the shared reports are what make the layer useful.
    /// Reporting one depends only on the country, not on the user's own Speed Cameras switch.
    private func reportSpeedTrap() {
        // The card no longer offers it there; a tap already on its way is dropped too.
        guard cameraWarningRegion.allowsEnforcementWarnings else { return }
        guard let location = navigationViewModel.speedTrapLocation(browsing: viewModel.currentLocation) else { return }
        speedCameras.reportSpeedTrap(at: location)
        Task { await trafficReports.report(.speedTrap, at: location.coordinate) }
        Haptics.commit()
        voiceGuidance.speak("Speed trap reported", isAlert: true, isEnforcement: true)
    }

    @ViewBuilder
    private var navigationOverlay: some View {
        ZStack {
            // Laid out against the window itself on the closed Duo, not against the safe area:
            // how much of the right edge the rail reserves differs between phones (a real Duo
            // reserved far more than the simulator and squeezed the banner to a stub), so the
            // trip screen is placed by the window's own width and fixed margins instead.
            GeometryReader { overlayProxy in
            ZStack(alignment: .top) {
                // Floating controls sit above the card and ride up/down with it as it expands.
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    HStack(alignment: .bottom) {
                        Button(action: handleLocationButtonTap) {
                            // Same three glyphs as the browsing map's button, for the same three
                            // states — a hollow arrow when the map isn't following you, filled
                            // once it is, and the compass needle in heading mode. It used to
                            // show a filled arrow whether or not it was tracking, so during a
                            // trip there was no way to tell by looking whether panning away had
                            // dropped follow.
                            Image(systemName: navigationLocationSymbol)
                                .scaledFont(size: 18, weight: .medium, relativeTo: .body)
                                .foregroundStyle(isCameraUserControlled ? Color.primary : Color.blue)
                                .frame(width: 48, height: 48)
                                .contentShape(Circle())
                                .contentTransition(.symbolEffect(.replace))
                                // A fixed circle: larger symbols spilled out of it.
                                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: Circle())
                        .accessibilityIdentifier("navigationLocationButton")
                        .accessibilityLabel(navigationLocationAccessibilityLabel)
                        .accessibilityValue(isCameraUserControlled
                            ? "Tracking paused"
                            : (isNavigationNorthUp ? "North up" : "Heading up"))
                        .accessibilityHint(isCameraUserControlled
                            ? "Recenters on your route. Tap again to switch between north-up and heading-up."
                            : "Switches between north-up and heading-up route tracking")

                        // The strip folded away, beside it: nothing at all with no camera ahead.
                        if liveCameras.scope.isDrive, !showsLiveCameraDock, driveHasRoomForPictures, liveCameras.count > 0 {
                            LiveCameraTripButton(count: liveCameras.count) {
                                Haptics.tap()
                                foldLiveCameras(false)
                            }
                            .transition(.scale.combined(with: .opacity))
                        }

                        Spacer()

                        if !buttonsOnStatusColumn, !buttonsBesideCard {
                            navigationSideButtons
                                // Clear of a status column too tall for them to stand under.
                                .padding(.trailing, usesRailColumn ? Self.railBannerTrailing : 0)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, bottomControlClearance)
                    // Pulled up, the trip card pushed these under the turn banner and the
                    // status pill; they come back when it is lowered.
                    .opacity(navigationControlsFit ? 1 : 0)
                    .modifier(FadesUnderTripList(pull: tripListPull, isExpanded: isTripListExpanded))
                    .allowsHitTesting(navigationControlsFit)
                    .accessibilityHidden(!navigationControlsFit)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: navigationControlsFit)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: navBarHeight)
                }

                // Nothing on the leading side reaches them, so they stay while the list is up.
                if buttonsBesideCard {
                    navigationSideButtons
                        .padding(.trailing, MapOrnamentLayout.tripButtonsBesideBarTrailing(
                            windowWidth: screenWidth, tripBarWidth: Self.wideNavigationWidth, buttonColumnWidth: Self.navSideButtonSize))
                        .padding(.bottom, besideCardBottom)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }

                if buttonsOnStatusColumn {
                    navigationSideButtons
                        // Centred on the rail's own clock and signal ring, which sit 48pt in
                        // from the screen edge: not on the wider strip the safe area reserves.
                        .frame(width: MapOrnamentLayout.statusColumnCentreInset * 2)
                        // Open, the overlay stops at the safe area: reach across the column.
                        .padding(.trailing, usesRailColumn ? 0 : -MapOrnamentLayout.statusColumnOverhang(
                            windowWidth: Self.windowWidth(fallback: overlayProxy),
                            overlayMaxX: overlayProxy.frame(in: .global).maxX))
                        .padding(.top, railButtonsTop)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .opacity(railButtonsFit ? 1 : 0)
                        .modifier(FadesUnderTripList(pull: tripListPull, isExpanded: isTripListExpanded))
                        .allowsHitTesting(railButtonsFit)
                        .accessibilityHidden(!railButtonsFit)
                        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: railButtonsFit)
                }

                if isTransitTrip {
                    VStack {
                        // No turn banner on a transit trip, so the offline line stands in its place.
                        if !networkMonitor.isConnected {
                            OfflineBanner(message: "Offline · Live times may be out of date")
                                .frame(maxWidth: isWideLayout ? Self.wideNavigationWidth : .infinity)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 6 + bannerTopGap)
                                .padding(.trailing, usesRailColumn ? Self.railBannerTrailing : 0)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        Spacer()
                        TransitGuidanceCard(
                            navigation: navigationViewModel,
                            bus: busRealtime,
                            onClose: {
                                navigationViewModel.end()
                                speedLimitService.reset()
                                laneGuidance.reset()
                                ActiveTripStore.shared.clear()
                            },
                            onMore: { showingTransitDetails = true }
                        )
                        .padding(.horizontal, 12)
                        .padding(.bottom, 24)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { newValue in
                            let quantized = (newValue / 8).rounded() * 8
                            guard abs(quantized - transitCardHeight) >= 8 else { return }
                            transitCardHeight = quantized
                            // The room above the card changed: frame the leg in what is left.
                            if !isCameraUserControlled { frameTransitLeg(force: true) }
                        }
                        // The trip bar's width and side on a wide window, not the whole of it.
                        .frame(maxWidth: isWideLayout ? Self.wideNavigationWidth : .infinity)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    VStack {
                        // The distance counts down to the end of the step being driven, and a
                        // step's instruction describes the maneuver at its end — so the headline
                        // is the *current* step's. Reading one ahead (the old workaround for
                        // MapKit's empty opening step, which is now dropped at the source) put the
                        // turn after next above the distance to the turn in front of you.
                        NavigationBanner(
                            currentInstruction: navigationViewModel.currentStep?.instruction.nilIfEmpty
                                ?? navigationViewModel.nextStep?.instruction.nilIfEmpty
                                ?? "Head to \(navigationViewModel.destinationName)",
                            nextInstruction: navigationViewModel.nextStep?.instruction.nilIfEmpty,
                            distanceToNextStepText: navigationViewModel.formattedDistanceToNextStep,
                            currentManeuverIcon: navigationViewModel.currentStep?.maneuverIcon ?? "arrow.up",
                            nextManeuverIcon: navigationViewModel.nextStep?.maneuverIcon ?? "arrow.up",
                            upcomingSteps: navigationViewModel.upcomingSteps,
                            isExpanded: $isStepListExpanded,
                            isCompact: usesCornerBanner,
                            maxListHeight: max(140, screenHeight * 0.42)
                        )
                        // Closed iPhone Duo: the card steps left of the status pill instead of
                        // running under it (see `usesCornerBanner`).
                        .clearsReservedRegions(usesCornerBanner && !usesRailColumn)
                        // Across a wide window the turn sits on the leading side, phone-width,
                        // rather than a 900pt strip you'd read with your head.
                        .frame(maxWidth: isWideLayout ? Self.wideNavigationWidth : .infinity)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // The open step list is a glance, not the banner's new size: the road
                        // camera keeps the framing it had with the list shut.
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                            if !isStepListExpanded { navBannerHeight = $0 }
                        }

                        // Which lane to be in, on the run-in to the junction — directly under the
                        // banner it belongs to, the way Apple stacks them.
                        // Only the lanes loaded for this trip and step, as the car does: the old
                        // junction's arrows never show for a frame after a step change.
                        // Latched in the shared service (on within 400 m, 800 m at highway speed,
                        // off past 850 m), so slowing for the exit no longer blinks it off.
                        if tripMode == .automobile,
                           let stepLanes = laneGuidance.visibleLanes(forTrip: navigationViewModel.route?.id,
                                                                     step: navigationViewModel.currentStepIndex + 1) {
                            LaneGuidanceBar(lanes: stepLanes)
                                .padding(.top, 6)
                                .padding(.horizontal, 12)
                                // Under the banner and no wider than it on a wide window; the
                                // row was stretched across the whole unfolded Duo.
                                .frame(maxWidth: isWideLayout ? Self.wideNavigationWidth : .infinity)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        // The route already in hand keeps working with no signal — the line, the
                        // turns, the distances, the voice. What can't happen is finding a new one,
                        // and that's worth saying out loud rather than looking broken.
                        if !networkMonitor.isConnected {
                            OfflineBanner(message: "Offline · Navigating on the saved route")
                                .padding(.top, 6)
                                .frame(maxWidth: isWideLayout ? Self.wideNavigationWidth : .infinity)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        // In the stack, under whatever else is showing (a camera alert, the
                        // lanes, the offline line), so it never lies over any of them.
                        if let stopNotice, !carHasTheMap, !isTripListExpanded {
                            stopNoticeLabel(stopNotice)
                                .padding(.top, 6)
                                .padding(.horizontal, 16)
                                .frame(maxWidth: isWideLayout ? Self.wideNavigationWidth : .infinity)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        if tripMode == .automobile, Preferences.showsSpeedLimit(), speedLimitSignFits, let limit = speedLimitService.display {
                            HStack {
                                // Over a camera's limit, on the run-in or in its zone: the sign goes red,
                                // but only when it shows that limit. A 25 camera on a 35 road would
                                // otherwise turn "35" red; the camera's own marker says 25 in red.
                                SpeedLimitSign(speedLimit: limit.value, unitLabel: limit.unit,
                                               isCameraWarning: cameraAlerts.shown.map { $0.isOverLimit && $0.limit == limit.value } ?? false)
                                    // A sign, not reading text: past this it covers the road it is
                                    // about. Set out here so the km/h ring's own size follows it.
                                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                                    .padding(.leading, 16)
                                    .padding(.top, 6)
                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { speedSignHeight = max(96, $0 + 8) }
                                    .transition(.scale.combined(with: .opacity))
                                Spacer()
                            }
                        }

                        Spacer()
                    }
                    // Lifted out of the safe area into the corner beside the status pill.
                    .padding(.top, usesCornerBanner ? Self.cornerBannerTopMargin - topSafeArea : 0)
                    // Beside the rail, as far from the top and the rail as Apple's banner is.
                    .padding(.trailing, usesRailColumn ? Self.railBannerTrailing : 0)
                    .padding(.top, bannerTopGap)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: speedLimitService.display?.value)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: laneGuidance.signature)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: laneGuidance.shownKey)
                    // Out of the way while the trip list is pulled up, as Apple's banner is.
                    .opacity(isTripListExpanded ? 0 : 1)
                    .modifier(FadesUnderTripList(pull: tripListPull, isExpanded: isTripListExpanded))
                    .allowsHitTesting(!isTripListExpanded)
                    .accessibilityHidden(isTripListExpanded)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: isTripListExpanded)

                    VStack(spacing: 0) {
                        Spacer()
                        if let offer = fasterRoute {
                            FasterRouteCard(offer: offer) {
                                Haptics.select()
                                // Only for the trip and the stops it was worked out for; a stale one is
                                // dropped, not driven.
                                if offer.trip == navigationViewModel.tripGeneration,
                                   offer.stopsRevision == navigationViewModel.itineraryRevision,
                                   navigationViewModel.pendingStops.isEmpty, !isRerouting,
                                   !navigationViewModel.hasAnnouncedArrival {
                                    adoptActiveRoute(offer.route)
                                } else {
                                    fasterRoute = nil
                                }
                            } onDismiss: {
                                withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { fasterRoute = nil }
                            }
                            .padding(.horizontal, 12)
                            .padding(.bottom, 16)
                            .frame(maxWidth: isWideLayout ? Self.wideNavigationWidth : .infinity)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        // The road being driven, under the car. Gone while the map is being
                        // looked around by hand: it names where the car is, not what is on screen.
                        if tripMode == .automobile, !isCameraUserControlled, fasterRoute == nil,
                           // An open camera's picture leaves room for the car and little more.
                           !isTripListExpanded, !showsLiveCameraDock || liveCameras.open == nil, let road = currentRoad.name {
                            RoadNamePill(name: road)
                                // Center above the trip bar. Equal insets keep long names
                                // clear of the recenter button and Mapbox credits on phones.
                                .padding(.horizontal, isWideLayout ? 0 : liveCameras.scope.isDrive && !showsLiveCameraDock ? 126 : 112)
                                .padding(.bottom, 8)
                                .frame(maxWidth: isWideLayout ? Self.wideNavigationWidth : .infinity)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .modifier(FadesUnderTripList(pull: tripListPull, isExpanded: isTripListExpanded))
                                .transition(.opacity)
                                .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: road)
                        }
                        if showsLiveCameraDock {
                            liveCameraDock
                                .padding(.horizontal, 10)
                                .frame(maxWidth: isWideLayout ? Self.wideNavigationWidth : .infinity)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        NavigationBottomBar(
                            arrival: navigationViewModel.formattedArrival,
                            minutes: navigationViewModel.remainingMinutes,
                            distance: navigationViewModel.formattedRemainingDistance,
                            destinationName: navigationViewModel.destinationName,
                            isMuted: voiceGuidance.isMuted,
                            isDriving: tripMode == .automobile,
                            // Everything under the turn banner, less the card's own summary row and
                            // padding (about 100pt) and a gap below the banner.
                            // The turn banner is hidden while the list is up, so the list has
                            // the whole safe area (which starts under the status pill), less the
                            // card's own summary row and padding (about 120pt).
                            maxExpandedHeight: max(160, tripListWindow - 124),
                            alertsOnly: voiceGuidance.alertsOnly,
                            onToggleAlertsOnly: {
                                voiceGuidance.stop()
                                voiceGuidance.isMuted = false
                                voiceGuidance.alertsOnly.toggle()
                            },
                            onEndRoute: endRoute,
                            onAddStop: { isSearchingAlongRoute = true },
                            onReportIncident: { isReportingIncident = true },
                            onToggleMute: { voiceGuidance.isMuted.toggle() },
                            showsLiveCameras: tripMode == .automobile && liveCameras.isAllowed && driveHasRoomForPictures ? liveCamerasAreOn : nil,
                            onToggleLiveCameras: {
                                turnLiveCameras(on: !liveCamerasAreOn)
                                // Down again, to see what it did.
                                withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { isTripListExpanded = false }
                            },
                            onHeightChange: { navBarHeight = $0 },
                            pull: tripListPull,
                            isExpanded: $isTripListExpanded
                        )
                        .frame(maxWidth: isWideLayout ? Self.wideNavigationWidth : .infinity)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(width: usesRailColumn ? Self.windowWidth(fallback: overlayProxy) : overlayProxy.size.width,
                   height: overlayProxy.size.height, alignment: .top)
            .offset(x: usesRailColumn ? -overlayProxy.frame(in: .global).minX : 0)
            }
            .sheet(isPresented: $showingTransitDetails) {
                if let route = navigationViewModel.route {
                    TransitItinerarySheet(
                        route: route,
                        destinationName: navigationViewModel.destinationName,
                        onClose: { showingTransitDetails = false }
                    )
                }
            }
            .sheet(isPresented: $isAddingNavStop) {
                // Presented from MapScreen's root while navigating, when the search sheet is
                // down — so this one is a genuine top-level sheet and renders fine.
                // A stop still being looked up belongs to the trip it was picked for.
                let trip = navigationViewModel.tripGeneration
                AddStopSheet(
                    currentRegion: originRegionForAddStop,
                    suggestions: AddStopSheet.Suggestion.list(favorites: searchViewModel.favoritesStore.orderedFavorites,
                                                              recents: searchViewModel.recentsStore.recents),
                    onCancel: { isAddingNavStop = false }
                ) { item in
                    guard navigationViewModel.isActive, navigationViewModel.tripGeneration == trip else { return }
                    navigationViewModel.addStop(item.placemark.coordinate)
                    isAddingNavStop = false
                }
                .onChange(of: trip) { isAddingNavStop = false }
            }
            .overlay {
                if isReportingIncident {
                    IncidentReportCard(isSharing: trafficReports.isSharing,
                                       kinds: IncidentReportCard.kinds(showsSpeedTraps: cameraWarningRegion.allowsEnforcementWarnings)) { kind in
                        isReportingIncident = false
                        // A trap is also remembered on this phone, for the way back.
                        if kind == .speedTrap { return reportSpeedTrap() }
                        guard let coordinate = viewModel.currentLocation?.coordinate else { return }
                        Task {
                            await trafficReports.report(kind, at: coordinate)
                            recomputeActiveRoute()
                        }
                    } onClose: {
                        isReportingIncident = false
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isReportingIncident)
        }
        // Apple Maps forces a dark nav theme at night regardless of the device's own light/dark
        // setting — glare from a bright map at 11pm is the actual reason, not aesthetics. Only
        // overrides while actively driving; browsing the map any other time follows the system.
        .preferredColorScheme(navigationViewModel.isActive && isNightTime ? .dark : nil)
    }

    private var isNightTime: Bool {
        let hour = Calendar.current.component(.hour, from: Date())
        return hour >= 20 || hour < 6
    }

    /// Pulled out of the map's ForEach as its own function (with an explicit return type) so the
    /// Swift type-checker doesn't have to fold it into the already-huge `Map` builder expression
    /// above — inlined, this specific combination started timing out the compiler.
    @MapboxMaps.MapContentBuilder
    private func routeTimeBubbleAnnotation(index: Int, option: RouteOption) -> some MapboxMaps.MapContent {
        if let mid = option.midCoordinate {
            MapViewAnnotation(coordinate: mid) {
                RouteTimeBubble(
                    text: option.shortDuration,
                    label: index == 0 ? "Fastest" : nil,
                    isSelected: option.id == directionsViewModel.selectedRoute?.id
                ) {
                    directionsViewModel.select(option)
                }
            }
        }
    }

    private var originRegionForAddStop: MKCoordinateRegion? {
        guard let coordinate = viewModel.currentLocation?.coordinate else { return nil }
        return MKCoordinateRegion(center: coordinate, latitudinalMeters: 8000, longitudinalMeters: 8000)
    }


    /// Route overview, sound and report, as three separate glass circles down the right: the
    /// same three, in the same order, as Apple Maps' trip buttons. Searching along the route
    /// moved into the trip card beside Add Stop.
    private var navigationSideButtons: some View {
        GlassEffectContainer(spacing: 0) {
            VStack(spacing: Self.navSideButtonGap) {
                Button {
                    if let route = navigationViewModel.route {
                        isCameraUserControlled = true
                        trackingMode = .off
                        // The overview was asked for; it stays until the driver recentres.
                        routeTrackingResumeToken += 1
                        releaseCamera()
                        animateCamera(duration: 0.6) {
                            viewModel.fitCamera(toRoute: route.boundingMapRect)
                        }
                    }
                } label: {
                    navSideIcon("point.topleft.down.to.point.bottomright.curvepath")
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .accessibilityLabel("Show whole route")
                .accessibilityIdentifier("routeOverviewButton")

                Button {
                    voiceGuidance.isMuted.toggle()
                } label: {
                    navSideIcon(voiceGuidance.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .accessibilityLabel(voiceGuidance.isMuted ? "Sound off" : "Sound on")
                .accessibilityIdentifier("muteButton")

                if tripMode == .automobile {
                    Button {
                        isReportingIncident = true
                    } label: {
                        navSideIcon("exclamationmark.bubble.fill")
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .accessibilityLabel("Report an incident")
                    .accessibilityIdentifier("reportIncidentButton")
                }
            }
        }
    }

    private static let navSideButtonSize: CGFloat = 60
    private static let navSideButtonGap: CGFloat = 9

    private func navSideIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .scaledFont(size: 22, weight: .medium, relativeTo: .body)
            .foregroundStyle(.primary)
            .frame(width: Self.navSideButtonSize, height: Self.navSideButtonSize)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .contentShape(Circle())
    }

    /// Whether the weather chip is in the top-left corner (`weatherWidgetOverlay`).
    private var showsWeatherChip: Bool {
        weatherService.temperature != nil && weatherService.symbolName != nil && mapShowsAboveSheet && !isRouteOverviewNarrow
    }

    /// A route framed above its card on a phone-width window. The map left there is for the route:
    /// the weather chip and the 3D and Look Around buttons stood on its first stops.
    private var isRouteOverviewNarrow: Bool {
        directionsViewModel.isActive && !navigationViewModel.isActive && !isWideLayout && viewModel.cameraPosition.rect != nil
    }

    /// The chip's top margin with a card up (8), its height (two lines, about 52) and a gap.
    private static let weatherChipClearance: CGFloat = 72

    @ViewBuilder
    private var weatherWidgetOverlay: some View {
        if showsWeatherChip, let temperature = weatherService.temperature, let symbolName = weatherService.symbolName {
            VStack {
                HStack {
                    WeatherWidgetView(temperature: temperature, symbolName: symbolName, airQualityIndex: weatherService.airQualityIndex)
                        .padding(.leading, isWideLayout ? Self.wideCornerInset : 12)
                        .padding(.top, (isSearchSheetPresented ? (isWideLayout ? Self.wideCornerInset : 8) : homeChromeHeight + 20)
                                 + topNoticeClearance)
                    Spacer()
                }
                Spacer()
            }
        }
    }
}

/// Restarts the transit timetable watch for each trip, and when a reroute adds or drops rides.
private struct TransitWatch: Equatable {
    let generation: Int
    let isTransit: Bool
}

/// The time label drawn on each route line; tapping it selects that route.
private struct RouteTimeBubble: View {
    let text: String
    var label: String? = nil
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 0) {
                Text(text)
                    .font(.caption.weight(.semibold))
                if isSelected, let label {
                    Text(label)
                        .font(.caption2.weight(.medium))
                        .opacity(0.9)
                }
            }
            .foregroundStyle(isSelected ? .white : .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isSelected ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.ultraThickMaterial),
                in: RoundedRectangle(cornerRadius: 12)
            )
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(isSelected ? 0.6 : 0.2), lineWidth: 1))
            .shadow(radius: 2)
        }
        .buttonStyle(.plain)
    }
}

/// A Liquid Glass circular map control, matching Apple Maps' 3D/location buttons.
///
/// Regular rather than clear glass: clear glass refracts whatever is underneath, and over
/// Mapbox's Metal-drawn map that showed up as white smears across the buttons.
private struct ClearMapButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label

    var body: some View {
        Button(action: action) {
            label
                .foregroundStyle(.primary)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
    }
}

/// The recenter-location and map-style buttons fused into a single Liquid Glass pill,
/// matching Apple Maps rather than rendering as two separate circular buttons.
private struct FusedRightControls: View {
    let trackingMode: UserTrackingMode
    let onRecenter: () -> Void
    let onOpenMapModes: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 0) {
            VStack(spacing: 0) {
                Button(action: onRecenter) {
                    Image(systemName: trackingMode.locationSymbol)
                        .scaledFont(size: 17, weight: .medium, relativeTo: .body)
                        .foregroundStyle(trackingMode == .off ? Color.primary : Color.accentColor)
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("locationButton")
                // VoiceOver gets the state as words, since the only other cue is which of three
                // near-identical arrow glyphs is showing.
                .accessibilityLabel(trackingMode.locationAccessibilityLabel)

                Divider()
                    .frame(width: 30)
                    .overlay(Color.primary.opacity(0.15))

                // Apple opens a card of live previews here rather than a list of style names,
                // which is the only way to see what "Hybrid" versus "Satellite" actually meant.
                Button(action: onOpenMapModes) {
                    Image(systemName: "map")
                        .scaledFont(size: 18, weight: .medium, relativeTo: .body)
                        .foregroundStyle(.primary)
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("mapModesButton")
                .accessibilityLabel("Map modes")
            }
            .glassEffect(.regular.interactive(), in: Capsule())
        }
    }
}

/// Apple Maps–style Look Around (binoculars). Fetches a street-level scene for the
/// current map center and presents it; the button is disabled where no scene exists.
private struct LookAroundButton: View {
    /// Where the map last came to rest.
    let coordinate: CLLocationCoordinate2D?
    /// Where it is now, asked at the tap: a pan still coasting has left `coordinate` behind.
    let liveCoordinate: () -> CLLocationCoordinate2D?
    let pans: MapPans
    /// Shown by the screen, not from here: with a card up this button's own window is covered.
    let onOpen: (MKLookAroundScene) -> Void

    @State private var scene: MKLookAroundScene?
    /// Where `scene` was asked for: panned to another street, the last one doesn't open in its place.
    @State private var sceneSpot: CLLocationCoordinate2D?
    @State private var isLoading = false
    @State private var opening: Task<Void, Never>?
    @State private var tap: LookAroundTap?

    var body: some View {
        Button {
            opening?.cancel()
            // The one called off leaves the spinner to whoever called it off.
            isLoading = false
            guard let spot = liveCoordinate() ?? coordinate else { return }
            tap = LookAroundTap(at: spot, settled: coordinate)
            opening = Task { await open(at: spot) }
        } label: {
            Group {
                if isLoading {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "binoculars.fill")
                        .scaledFont(size: 17, weight: .medium, relativeTo: .body)
                }
            }
            .foregroundStyle(.primary)
            .frame(width: 48, height: 48)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityIdentifier("lookAroundButton")
        .task(id: coordinateKey) { await refreshScene() }
        // Panned on: a tap still being answered was for the last street. Unless this is only the
        // coast it was made in coming to rest.
        .onChange(of: coordinateKey) {
            if tap?.survives(settlingAt: coordinateKey) == true { return }
            opening?.cancel()
            isLoading = false
        }
        // Dragged again before the answer came: on to somewhere else.
        .onChange(of: pans.count) {
            opening?.cancel()
            isLoading = false
        }
        .disabled(scene == nil && !isLoading)
        .opacity(scene == nil && !isLoading ? 0.5 : 1)
        // Gone from the screen (a drive began): a scene still loading doesn't open over it.
        .onDisappear {
            opening?.cancel()
            isLoading = false
        }
    }

    private var coordinateKey: String {
        coordinate.map(LookAroundTap.key) ?? "none"
    }

    /// The scene where the map rests, for the button to open at once.
    private func refreshScene() async {
        guard let coordinate else { scene = nil; return }
        let found = try? await MKLookAroundSceneRequest(coordinate: coordinate).scene
        // Called off: a newer lookup owns the button now.
        guard !Task.isCancelled else { return }
        scene = found
        sceneSpot = coordinate
    }

    private func open(at spot: CLLocationCoordinate2D) async {
        guard !Task.isCancelled else { return }
        if let scene, let sceneSpot, LookAroundTap.isSameSpot(sceneSpot, spot) { return onOpen(scene) }
        isLoading = true
        let found = try? await MKLookAroundSceneRequest(coordinate: spot).scene
        guard !Task.isCancelled else { return }
        isLoading = false
        // Kept for the next tap only if the map rests here: the button is on or off by it.
        guard let found else { return }
        if LookAroundTap.key(spot) == coordinateKey { scene = found; sceneSpot = spot }
        onOpen(found)
    }
}

/// A tap on Look Around: for the street under it, even while a pan is still coasting.
struct LookAroundTap {
    private let key: String
    /// Made with the map moving: the first place it settles is the end of that same move.
    private var awaitsRest: Bool

    init(at spot: CLLocationCoordinate2D, settled: CLLocationCoordinate2D?) {
        key = Self.key(spot)
        awaitsRest = settled.map { IndoorViewModel.metres(from: $0, to: spot) > 1 } ?? true
    }

    /// Whether the tap still stands once the map settles somewhere else.
    mutating func survives(settlingAt settled: String) -> Bool {
        defer { awaitsRest = false }
        return awaitsRest || settled == key
    }

    /// Near enough for a scene found at one to open for the other: the same stretch of street.
    static func isSameSpot(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Bool {
        IndoorViewModel.metres(from: a, to: b) <= 20
    }

    /// One street corner from the next (about 100 m).
    static func key(_ coordinate: CLLocationCoordinate2D) -> String {
        "\(coordinate.latitude.rounded(toPlaces: 3)),\(coordinate.longitude.rounded(toPlaces: 3))"
    }
}

private struct LookAroundSelection: Identifiable {
    let id = UUID()
    let scene: MKLookAroundScene
}

/// What the map's buttons open, attached both to the map and to the card's sheet; only the one on
/// top presents (`MapScreen.mapModals`).
private struct MapModals<Directory: View>: ViewModifier {
    let isHost: Bool
    @Binding var isShowingDirectory: Bool
    @Binding var lookAround: LookAroundSelection?
    @Binding var resumableTrip: ActiveTripStore.ResumeOffer?
    /// On a trip, or looking at a route.
    let isBusy: Bool
    let resume: (ActiveTripStore.SavedTrip) -> Void
    @ViewBuilder let directory: () -> Directory

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { isHost && isShowingDirectory },
                                        set: { if !$0 { isShowingDirectory = false } }), content: directory)
            .fullScreenCover(item: hosted($lookAround)) { LookAroundScenePresenter(scene: $0.scene) }
            // Apple offers a trip back the same way after its app is killed mid-drive: the route
            // is still good, and re-finding it needs signal the car may not have. Never from the
            // trip's own overlay: it is offered only when there is no trip, and then that isn't up.
            .alert(
                "Resume Trip?",
                isPresented: Binding(
                    get: { isHost && resumableTrip != nil && !isBusy },
                    set: { if !$0 { resumableTrip = nil } }
                ),
                presenting: resumableTrip
            ) { offer in
                Button("Resume") {
                    // Only in the account session it was offered in.
                    if let trip = offer.tripIfCurrent() { resume(trip) }
                    resumableTrip = nil
                }
                Button("Not Now", role: .cancel) {
                    ActiveTripStore.shared.clear()
                    resumableTrip = nil
                }
            } message: { offer in
                Text("Kova Maps was navigating to \(offer.trip.destinationName) when it closed.")
            }
    }

    private func hosted<Item>(_ item: Binding<Item?>) -> Binding<Item?> {
        Binding(get: { isHost ? item.wrappedValue : nil }, set: { if $0 == nil { item.wrappedValue = nil } })
    }
}

private struct LookAroundScenePresenter: View {
    let scene: MKLookAroundScene

    var body: some View {
        // Apple's viewer brings its own close button, which dismisses this cover. A second one
        // of ours used to sit half on top of it.
        LookAroundPreview(initialScene: scene)
            .ignoresSafeArea()
    }
}

/// An Apple Maps-style compass button that appears whenever the map is rotated away from North.
/// The controls' bottom padding, which follows the sheet's live height through a drag. The
/// height is read in a view of its own (`SheetFollowingPaddingView`): a modifier's `body` counts
/// as its host's for observation, so reading it here re-ran `MapScreen.body` every 4pt.
private struct SheetFollowingPadding: ViewModifier {
    let sheet: LiveLength
    let animation: Animation?
    let padding: (CGFloat) -> CGFloat

    func body(content: Content) -> some View {
        SheetFollowingPaddingView(sheet: sheet, animation: animation, padding: padding, content: content)
    }
}

private struct SheetFollowingPaddingView<Content: View>: View {
    let sheet: LiveLength
    let animation: Animation?
    let padding: (CGFloat) -> CGFloat
    let content: Content
    @State private var last = LastHeight()

    /// The height drawn before this one. Not observed: it only picks the animation.
    private final class LastHeight { var value: CGFloat = 0 }

    var body: some View {
        let height = sheet.value
        let step = abs(height - last.value)
        let _ = last.value = height
        content
            .padding(.bottom, padding(height))
            .animation(Self.follows(step: step) ? animation.map { _ in .interactiveSpring(response: 0.12, dampingFraction: 0.9) } : animation,
                       value: height)
    }

    /// A few points at a time is a finger on the sheet: the buttons keep hold of its edge. They
    /// used to start a fresh 0.3s glide at every step, and trailed a third of a second behind.
    /// A jump is the sheet moving by itself, and gets the full animation.
    static func follows(step: CGFloat) -> Bool { step <= 40 }
}

/// The closed iPhone Duo's inline card at its resting height less however far it is being
/// pulled. The pull is read here, so a drag re-runs this and not `MapScreen.body`.
private struct InlineCardFrame<Content: View>: View {
    let drag: LiveLength
    let resting: CGFloat
    let tallest: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        content.frame(height: RubberBand.height(resting - drag.value, in: 78...max(78, tallest)), alignment: .top)
    }
}

/// The compass, reading the live bearing itself so the screen around it doesn't.
private struct LiveCompassRoseButton: View {
    let bearing: LiveMapBearing
    let restingHeading: Double?
    var isDial = false
    let onReset: () -> Void
    @State private var angle: Double?

    var body: some View {
        let heading = MapScreen.signedHeading(bearing.degrees ?? restingHeading ?? 0)
        CompassRoseButton(heading: angle ?? heading, isDial: isDial, onReset: onReset)
            .onChange(of: heading, initial: true) { _, heading in
                angle = CompassAngle.continuing(from: angle, to: heading)
            }
    }
}

private struct CompassRoseButton: View {
    let heading: Double
    /// Apple's dial over a venue's floor button: N in a ring of ticks, north's in red.
    var isDial = false
    let onReset: () -> Void

    var body: some View {
        Button(action: onReset) {
            Group {
                if isDial {
                    ZStack {
                        ForEach(0..<24) { tick in
                            Capsule()
                                .fill(tick == 0 ? Color.red : Color.primary.opacity(tick.isMultiple(of: 6) ? 0.8 : 0.35))
                                .frame(width: tick == 0 ? 3 : 1, height: tick == 0 ? 7 : 4)
                                .offset(y: tick == 0 ? -18.5 : -20)
                                .rotationEffect(.degrees(Double(tick) * 15))
                        }
                        Text("N").font(.system(size: 17, weight: .semibold))
                            .rotationEffect(.degrees(heading))
                    }
                } else {
                    Image(systemName: "location.north.circle.fill")
                        .scaledFont(size: 24, weight: .medium, relativeTo: .title2)
                        .foregroundStyle(.red, .primary)
                }
            }
                .frame(width: 48, height: 48)
                // Drawn as a picture: glass recolours a symbol, and on a dark map the red needle came
                // out nearly as white as its disc.
                .drawingGroup()
                .contentShape(Circle())
                .rotationEffect(.degrees(-heading))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel("Reset map to North")
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}

private struct LocationPermissionDeniedView: View {
    var body: some View {
        GlassEffectContainer {
            VStack(spacing: 12) {
                Image(systemName: "location.slash.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Location Access Needed")
                    .font(.headline)
                Text("Kova Maps uses your location to center the map and show places near you.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
            .padding()
        }
    }
}

#Preview {
    HomeTabView()
}

/// Shown when Satellite can't fetch imagery, so a blank base with labels doesn't pass for a
/// working satellite map.
private struct ImageryUnavailableBanner: View {
    /// No connection either, which is why: said here, as this stands in for the offline banner.
    var isOffline = false
    let onUseExplore: () -> Void

    var body: some View {
        // One row where the words get a readable width; else the button goes under them (beside
        // a docked card on the open Duo, or at large text sizes).
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                icon
                message.frame(minWidth: 150, idealWidth: 150, maxWidth: .infinity, alignment: .leading)
                button.fixedSize()
            }
            HStack(alignment: .top, spacing: 10) {
                icon
                VStack(alignment: .leading, spacing: 8) {
                    message
                    button
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 12)
    }

    private var icon: some View {
        Image(systemName: isOffline ? "wifi.slash" : "globe.badge.chevron.backward")
            .foregroundStyle(.orange)
    }

    private var message: some View {
        Text(isOffline ? "No internet connection. Satellite imagery can't load."
                       : "Satellite imagery isn't loading right now.")
            .font(.subheadline.weight(.medium))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var button: some View {
        Button("Use Explore", action: onUseExplore)
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
    }
}

private extension View {
    @ViewBuilder
    func waypointSheetPlacement(isWide: Bool) -> some View {
        if #available(iOS 27.0, *) {
            presentationPlacement(isWide ? .leading : .automatic)
                // An iPhone on its side has a compact height, where iOS turns any sheet into a
                // full-screen cover: the place card hid the whole map and its buttons. Kept a
                // card docked beside the map instead.
                .presentationCompactAdaptation(horizontal: .none, vertical: .none)
        } else {
            self
        }
    }
}

/// Two measurements for the map's credits, kept out of `MapScreen.body`'s long chain.
private struct SheetAndKeyboardTracking: ViewModifier {
    let isSheetPresented: Bool
    let usesInlineCard: Bool
    /// The sheet's live height. The holder, not a `Binding`: a binding takes a copy of the
    /// value when it is made, which made `MapScreen.body` depend on every 4pt of a drag.
    let sheetHeight: LiveLength
    @Binding var settledSheetHeight: CGFloat
    let layoutEpoch: Int
    @Binding var horizontalSafeInset: CGFloat
    let onSettleStarted: () -> Void
    /// A settle under way was dropped without landing (height 0, a keyboard came up).
    let onSettleAbandoned: () -> Void
    /// Called each time a settled height lands, with when that height was reached.
    let onSettled: (Date) -> Void
    @Binding var sheetFrame: CGRect
    @Binding var keyboardBottomInset: CGFloat
    @Binding var keyboardFreeBottomInset: CGFloat

    /// Until when a keyboard is sliding away; only then is a falling inset held back.
    @State private var keyboardHidesUntil: Date = .distantPast
    @State private var settle: Task<Void, Never>?
    @State private var pendingBottom: CGFloat?
    @State private var heightSettle: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            // A dismissed sheet's last measurement would otherwise outlive it, and the next one
            // would place the buttons and credits off the old card until it measured itself.
            // The settled height follows the live one once it has held still for 150ms.
            // Watched from a view of its own: read in this modifier's `body` it counted as
            // `MapScreen.body`'s read, and re-ran the whole screen every 4pt of a drag.
            .background { ObservedChange<CGFloat>(value: { sheetHeight.value }) { _, height in settle(height) } }
            .onChange(of: layoutEpoch) { _, _ in settle(sheetHeight.value) }
            // Settled again once a keyboard has gone, as settles are skipped while it is up.
            .onChange(of: keyboardBottomInset <= keyboardFreeBottomInset + 1) { _, clear in
                if clear { settle(sheetHeight.value) }
            }
            // The closed Duo's inline card and the sheet trading places: one's height means
            // nothing for the other.
            .onChange(of: usesInlineCard) { _, _ in sheetHeight.value = 0 }
            .onChange(of: isSheetPresented) { _, presented in
                guard !presented else { return }
                sheetHeight.value = 0
                sheetFrame = .zero
            }
            // The keyboard's reach comes from this screen's own geometry: the bottom inset with
            // it against the same inset ignoring it. That is this view's window and coordinate
            // space by construction, only a keyboard over this window counts, and a keyboard on
            // a pushed page or in another scene never moves the credits.
            .background {
                GeometryReader { proxy in
                    Color.clear.onChange(of: proxy.safeAreaInsets.bottom, initial: true) { _, bottom in
                        followKeyboard(to: bottom)
                    }
                }
            }
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onChange(of: proxy.safeAreaInsets.bottom, initial: true) { _, bottom in keyboardFreeBottomInset = bottom }
                        .onChange(of: max(proxy.safeAreaInsets.leading, proxy.safeAreaInsets.trailing), initial: true) { _, inset in
                            horizontalSafeInset = inset
                        }
                }
                .ignoresSafeArea(.keyboard)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { note in
                let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
                keyboardHidesUntil = .now + duration + 0.1
            }
            // Off screen (another tab), a held reading would land on a map nobody can see and
            // then be stale when it comes back; settle it now.
            .onDisappear { settleNow() }
    }

    /// Settles `height` once it has held still for 150ms. Not while a keyboard is up: the
    /// sheet's content measures short of it, which isn't where the card rests.
    private func settle(_ height: CGFloat) {
        heightSettle?.cancel()
        guard height > 0 else { settledSheetHeight = 0; onSettleAbandoned(); return }
        guard keyboardBottomInset <= keyboardFreeBottomInset + 1 else { onSettleAbandoned(); return }
        let reachedAt = Date.now
        onSettleStarted()
        heightSettle = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            settledSheetHeight = height
            onSettled(reachedAt)
        }
    }

    private func settleNow() {
        settle?.cancel()
        settle = nil
        if let pendingBottom { keyboardBottomInset = pendingBottom }
        pendingBottom = nil
    }

    /// The inset jumps to its new value as the keyboard starts moving. Rising, the credits go
    /// up at once, ahead of the keyboard; falling while a keyboard hides, they wait for it to
    /// finish sliding away instead of dropping underneath it (Mapbox repositions ornaments
    /// without animation). Any other change, such as a rotation, is taken at once.
    private func followKeyboard(to bottom: CGFloat) {
        settle?.cancel()
        pendingBottom = nil
        guard bottom < keyboardBottomInset, Date.now < keyboardHidesUntil else {
            keyboardBottomInset = bottom
            return
        }
        pendingBottom = bottom
        let delay = max(0, keyboardHidesUntil.timeIntervalSinceNow)
        settle = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            keyboardBottomInset = bottom
            pendingBottom = nil
        }
    }
}

/// ForEvery invokes its content closure on every map update. Keep the actual
/// annotations across fixes, invalidating only when their inputs change.
@MainActor
final class CameraMarkerCache {
    struct Key: Equatable {
        let revision: Int
        let enforcement, tolls, miles: Bool
        let ahead: ShownCameraWarning?
    }
    struct Marker: Identifiable {
        let id: UUID
        let annotation: MapViewAnnotation
    }
    private var previous: Key?
    private var cached: [Marker] = []

    func markers(key: Key, cameras: [SpeedCamera], build: (SpeedCamera) -> MapViewAnnotation) -> [Marker] {
        if previous == key { return cached }
        previous = key
        cached = cameras.compactMap { camera in
            let enabled = switch CameraAlertGroup(camera.type) {
            case .enforcement: key.enforcement && key.ahead?.cameraID == camera.id
            case .tolls: key.tolls
            }
            return enabled ? Marker(id: camera.id, annotation: build(camera)) : nil
        }
        return cached
    }
}
