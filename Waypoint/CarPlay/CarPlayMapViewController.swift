import CarPlay
import MapboxMaps
import SwiftUI
import UIKit

/// The car screen draws the same map as the phone's driving view: Mapbox Standard with 3D
/// buildings, trees and green space, bright by day and dark by night so the dash isn't a glare
/// after sunset. (It used Mapbox's older navigation styles, which draw roads on a bare field.)
///
/// Our own planted trees and widened roads are drawn only with `CarScreenDetail` switched on.
/// Build 20 put both on every car screen without a car to try them in; in the first real car
/// the map was slow, then froze, and the widened roads showed as pale outlines at night.
enum CarPlayMapStyle {
    static func preset(for interface: UIUserInterfaceStyle) -> StandardLightPreset {
        interface == .dark ? .night : .day
    }

    static func style(for interface: UIUserInterfaceStyle) -> MapStyle {
        .standard(theme: .default,
                  lightPreset: preset(for: interface),
                  showPointOfInterestLabels: true,
                  showTransitLabels: false,
                  show3dObjects: true,
                  colorMotorways: StyleColor(UIColor(red: 0.96, green: 0.76, blue: 0.29, alpha: 1)),
                  colorTrunks: StyleColor(UIColor(red: 0.98, green: 0.86, blue: 0.55, alpha: 1)),
                  roadsBrightness: 0.6,
                  // Settings → Map's switches, read whenever the car's style is (re)built.
                  show3dBuildings: Preferences.shows3DBuildings(),
                  show3dLandmarks: Preferences.shows3DBuildings(),
                  show3dTrees: Preferences.showsTrees())
    }
}

/// Whether the car screen draws our planted trees and widened roads. Off unless switched on in
/// Settings, until both have been driven with in a real car.
enum CarScreenDetail {
    static let key = "waypoint.carScreenDetail"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }
}

/// Mapbox renders beneath CarPlay's system templates; routes still come from the existing services.
final class CarPlayMapViewController: UIViewController {
    private let mapView = MapView(frame: .zero)
    private var appliedInterfaceStyle = UIUserInterfaceStyle.light
    private var routeCoordinates: [CLLocationCoordinate2D] = []
    /// The route and geometry revision last shared with the Dashboard
    /// (`CarScreen.routeCoordinates`).
    struct SharedRouteKey: Equatable { var id: UUID; var revision: Int }
    private var sharedRouteKey: SharedRouteKey?

    /// Whether `route` differs from the line the Dashboard has. Same route id and revision as
    /// last shared, with the shared line still the same length (nothing cleared it since), is
    /// unchanged without a point-by-point walk; otherwise the lines are compared.
    nonisolated static func routeLineChanged(_ route: MapboxLiveRoute, sharedKey: SharedRouteKey?,
                                             shared: [CLLocationCoordinate2D]) -> Bool {
        if let revision = route.geometryRevision, sharedKey == SharedRouteKey(id: route.routeID, revision: revision),
           shared.count == route.coordinates.count {
            return false
        }
        return !MapboxLiveRoute.sameLine(route.coordinates, shared)
    }
    private var routeManager: PolylineAnnotationManager?
    private var safeInsets = UIEdgeInsets.zero
    private var cancelables = Set<AnyCancelable>()
    /// The car screen's own trees: it is centred on the car, wherever the phone's map is looking.
    /// Fewer than the phone draws, since both maps are on screen at once.
    private let trees = TreeCoverService(limit: CarPlayMapViewController.treeLimit())
    /// Read once: a switch flipped mid-drive takes hold the next time the car screen connects.
    private let showsDetail = CarScreenDetail.isOn
    /// Set by the on-phone preview to see the night map without waiting for dusk.
    var forcedInterfaceStyle: UIUserInterfaceStyle? { didSet { if isViewLoaded { applyInterfaceStyle() } } }
    /// What the car asked for, from `CPTemplateApplicationScene.contentStyle`.
    var contentStyle: UIUserInterfaceStyle = .unspecified { didSet { if isViewLoaded { applyInterfaceStyle() } } }
    /// Room kept clear on the left for the trip preview card while the whole route is shown.
    var previewCardWidth: CGFloat = 0
    private var isDriving = false
    /// The posted limit, top right of the map while driving, as Google's car map shows it.
    /// Drawn on the map's own view: CarPlay's templates have no place for one.
    private var speedLimitHost: UIHostingController<CarSpeedBadge>?
    /// What the badge on screen shows, so it is rebuilt only when that changes.
    private var drawnBadge: String?
    /// The car's speed in the shown unit, nil below walking pace or without a fix.
    private var shownSpeed: Int?
    private var lastFix: CLLocation?
    private var speedHistory: [CLLocation] = []
    private var speedExpiry: Task<Void, Never>?
    private var fixReceivedAt = Date.distantPast
    /// The same dot, route line and frame-by-frame glide the phone's map uses. The car's map
    /// had Mapbox's stock dot and an ease per fix: the dot stepped once a second and cut
    /// corners, and the route was a plain line redrawn every three seconds, so a tail of it
    /// trailed behind the car. These move the dot along the road between fixes, turn the map
    /// through a bend with it, and cut the line at wherever the dot is drawn.
    private let puckFeed = MapboxPuckFeed()
    private let glide = MapboxGlideDriver()
    private var isGliding = false
    /// The glide running for the browse map (no trip): north up, flat, at `browseZoom`.
    private var isBrowseGliding = false
    /// The browse map's zoom. Kept here so a fix does not undo the + and - buttons.
    private var browseZoom = 15.0
    /// The driver's + and - on a trip, in zoom levels on top of the automatic zoom. Kept for
    /// the trip, so the next fix does not undo it; a new trip starts from 0.
    private var tripZoomOffset = 0.0
    private var lastToTurn: CLLocationDistance?
    private var turnHoldUntil: Date?
    private var turnHoldDistance: CLLocationDistance?
    private var lastTripCamera: CameraOptions?
    private var isTornDown = false
    private var thermalObserver: NSObjectProtocol?
    private var defaultsObserver: NSObjectProtocol?
    private var lastPuck: MapboxPuckState?
    private var lastSpeed: Double = -1
    private var heldFollowDistance: CLLocationDistance = 550
    /// Green where the trees are, as on the phone and on Apple's car map. Flat pictures laid
    /// under the roads, nine at most: cheap next to anything drawn in 3D.
    private let green = GreenCoverService()
    private let footprints = BuildingFootprintService()
    /// What the whole-route view frames: the route, and in a preview the other routes too.
    private var fitCoordinates: [CLLocationCoordinate2D] = []

    /// The driving view on a car screen sits just under zoom 15, where the phone's trees would
    /// still be hidden.
    static let treesMinimumZoom = 14.2
    /// Wider than on the phone by this much; see `MapboxWideRoadLayers.sync`.
    static let wideRoadScale = 1.5

    static func treeLimit(_ tier: DeviceCapacity.MemoryTier = DeviceCapacity.memoryTier()) -> Int {
        TreeCoverService.treeLimit(tier) / 4
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        mapView.frame = view.bounds
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mapView.mapboxMap.mapStyle = CarPlayMapStyle.style(for: .light)
        // Settings → Map's Trees and 3D Buildings switches, flipped on the phone with the car
        // screen up, take hold here at once rather than at the next day/night restyle.
        // On the main queue: UserDefaults posts this on whichever thread wrote the value, and
        // the map may only be restyled from the main thread.
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.defaultsChanged() }
        }
        // The dot is ours (`puckFeed`), not Mapbox's.
        mapView.location.options.puckType = nil
        puckFeed.install(on: mapView.mapboxMap)
        // Mapbox's mark and its info button, as small as they go and still be read: at full
        // size the two were the biggest things on the map after the turn card.
        mapView.ornaments.logoView.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
        mapView.ornaments.attributionButton.transform = CGAffineTransform(scaleX: 0.55, y: 0.55)
        mapView.ornaments.logoView.alpha = 0.7
        mapView.ornaments.attributionButton.alpha = 0.7
        mapView.ornaments.options.compass.visibility = .hidden
        mapView.ornaments.options.scaleBar.visibility = .hidden
        applyFrameRate()
        thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyFrameRate() }
        }
        routeManager = mapView.annotations.makePolylineAnnotationManager()
        routeManager?.lineCap = .round
        routeManager?.lineJoin = .round
        // Its own blue whatever the light. Left to Standard's lighting, the night map shaded
        // the route to a navy that could not be told from the dark ground.
        routeManager?.lineEmissiveStrength = 1
        cameraPins.install(on: mapView.mapboxMap)
        view.addSubview(mapView)
        // A new style drops every layer added by hand; put them back. (Day to night is not a
        // new style to Mapbox, only a setting of the same one: see `applyInterfaceStyle`.)
        mapView.mapboxMap.onStyleLoaded.observe { [weak self] _ in self?.syncOverlays() }.store(in: &cancelables)
        watchTrees()
        watchSpeedLimit()
        watchGreen()
        watchFootprints()
        draw(route: routeCoordinates)
        // CarPlay flips the screen's appearance at dusk (or with the car's lights); follow it.
        applyInterfaceStyle()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyInterfaceStyle()
        }
    }

    /// Half the display's rate: this map and the phone's are both drawn on the main thread.
    private func applyFrameRate() {
        let rate = MapboxFrameRate.preferred(lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                             thermalState: ProcessInfo.processInfo.thermalState,
                                             following: true, carScreen: true)
        mapView.preferredFrameRateRange = CAFrameRateRange(minimum: min(15, rate), maximum: rate, preferred: rate)
    }

    private func applyInterfaceStyle() {
        let asked = forcedInterfaceStyle ?? (contentStyle == .unspecified ? traitCollection.userInterfaceStyle : contentStyle)
        let style: UIUserInterfaceStyle = asked == .dark ? .dark : .light
        guard style != appliedInterfaceStyle else { return }
        appliedInterfaceStyle = style
        mapView.mapboxMap.mapStyle = CarPlayMapStyle.style(for: style)
        // The same style with another light: Mapbox changes the setting and reloads nothing,
        // so no "style loaded" follows. The layers that carry their own colour are recoloured
        // here, or the day's pale buildings glowed on the night map until the next tile.
        // Colour only: the shapes themselves have not changed.
        MapboxBuildingShapes.sync(on: mapView.mapboxMap,
                                  enabled: showsDetail && RemoteFlags.allows(.mapTrees) && Preferences.shows3DBuildings(),
                                  night: style == .dark)
        MapboxExtraBuildingLayers.recolor(on: mapView.mapboxMap, night: style == .dark)
        syncWideRoads()
    }

    private func watchTrees() {
        guard !isTornDown else { return }
        withObservationTracking { _ = trees.cover } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isTornDown else { return }
                self.syncTrees()
                self.watchTrees()
            }
        }
    }

    private func watchSpeedLimit() {
        guard !isTornDown else { return }
        withObservationTracking { _ = (CarScreen.shared.speedLimit, CarScreen.shared.speedLimitUnit, CarScreen.shared.isVoiceMuted) } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isTornDown else { return }
                self.syncSpeedLimit()
                self.watchSpeedLimit()
            }
        }
        syncSpeedLimit()
    }

    /// Redraws the limit sign now. The controller calls this whenever it changes the limit: the
    /// observation alone did not redraw it (a steady 60 mph replay kept the first limit on show
    /// for a whole drive, since only a change of speed redrew the badge).
    func refreshSpeedBadge() { syncSpeedLimit() }

    private func syncSpeedLimit() {
        let limit = CarScreen.shared.speedLimit
        let muted = CarScreen.shared.isVoiceMuted
        guard isDriving, limit != nil || shownSpeed != nil || muted else {
            speedLimitHost?.view.isHidden = true
            return
        }
        let unit = limit == nil ? (Preferences.usesMiles() ? "mph" : "km/h") : CarScreen.shared.speedLimitUnit
        // The speed worked out for the unit on show now: a unit change between fixes must not
        // put 60 mph up as 60 km/h.
        let speed = shownSpeed == nil ? nil : Self.shownSpeed(metresPerSecond: lastSpeed, miles: unit == "mph")
        let badge = CarSpeedBadge(limit: limit, speed: speed, unit: unit, muted: muted)
        let drawn = "\(limit ?? -1)|\(speed ?? -1)|\(unit)|\(muted)"
        if let host = speedLimitHost, drawnBadge == drawn {
            host.view.isHidden = false
            return
        }
        // On the car's screen a hosting controller kept drawing its first badge whatever its
        // root view was set to afterwards (build 74 and 75: the first limit of a trip stayed up
        // for the whole drive though every later one was handed over). A new host per change
        // always draws what it is given.
        if let old = speedLimitHost {
            old.willMove(toParent: nil)
            old.view.removeFromSuperview()
            old.removeFromParent()
            speedLimitHost = nil
        }
        drawnBadge = drawn
        do {
            let host = UIHostingController(rootView: badge)
            // Sized by its content, and resized when the content changes. Without this the
            // view kept the size of whatever it first showed: the limit sign alone in builds
            // 32 to 34 (so the speed never appeared), the speed alone in 35 to 37 (so the
            // sign never did).
            host.sizingOptions = [.intrinsicContentSize]
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.translatesAutoresizingMaskIntoConstraints = false
            host.view.isUserInteractionEnabled = false
            addChild(host)
            view.addSubview(host.view)
            NSLayoutConstraint.activate([
                host.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
                host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            ])
            host.didMove(toParent: self)
            speedLimitHost = host
        }
    }

    /// The car's speed from two fixes, when a fix carries none (`reported` negative) or says
    /// zero. Only movement larger than the worse of the two fixes' uncertainty counts: a fix in
    /// a garage can jump thirty metres with the car parked. Nothing over 60 m/s. A reported zero
    /// is believed unless the car is plainly moving (a replay with no speed in it). With no
    /// speed and no clear movement, the last speed fades out; it is not dropped to zero.
    static func derivedSpeed(reported: Double, fix: CLLocation, history: [CLLocation], last: Double, sinceLast: Double = 1) -> Double {
        // Measured against the last few seconds of fixes, newest first, from two seconds back:
        // against the last fix alone a crawl is smaller than GPS error. The first span over
        // which the car has moved further than both fixes' uncertainty together gives the
        // speed, so a crawl shows after four seconds or so and parked wander never does.
        for base in history.reversed() {
            let seconds = fix.timestamp.timeIntervalSince(base.timestamp)
            guard seconds >= 2 else { continue }
            guard seconds <= 6 else { break }
            let moved = fix.distance(from: base)
            let doubt = max(fix.horizontalAccuracy, 0) + max(base.horizontalAccuracy, 0)
            let derived = moved / seconds
            if moved > doubt, derived <= 60, derived > (reported < 0 ? 1.0 : 5.0) { return derived }
        }
        // No clear movement. A reported zero is believed. A missing speed fades out by a fifth
        // a second, whatever the rate fixes arrive at.
        return reported < 0 ? max(last, 0) * pow(0.8, min(max(sinceLast, 0), 5)) : 0
    }

    /// Without a new fix for three seconds the speed is not known, and is taken down. Left
    /// up, a car that had stopped moving (or lost GPS) kept showing its last speed.
    private func scheduleSpeedExpiry() {
        speedExpiry?.cancel()
        speedExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.shownSpeed != nil else { return }
            self.shownSpeed = nil
            self.syncSpeedLimit()
        }
    }

    /// The speed to show for a fix: whole units, and nothing below 3 mph, where GPS speed is
    /// noise and a parked car would read 1.
    static func shownSpeed(metresPerSecond: Double, miles: Bool) -> Int? {
        guard metresPerSecond.isFinite, metresPerSecond >= 1.4 else { return nil }
        return Int((metresPerSecond * (miles ? 2.23694 : 3.6)).rounded())
    }

    private func watchGreen() {
        guard !isTornDown else { return }
        withObservationTracking { _ = green.cover } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isTornDown else { return }
                self.syncGreen()
                self.watchGreen()
            }
        }
    }

    private func watchFootprints() {
        guard !isTornDown else { return }
        withObservationTracking { _ = footprints.buildings } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isTornDown else { return }
                self.syncBuildings()
                self.watchFootprints()
            }
        }
    }

    /// The Map switches as last applied, so the many unrelated defaults writes do nothing.
    private var appliedMapSwitches = (trees: Preferences.showsTrees(), buildings: Preferences.shows3DBuildings())

    private func defaultsChanged() {
        let now = (trees: Preferences.showsTrees(), buildings: Preferences.shows3DBuildings())
        guard now != appliedMapSwitches else { return }
        appliedMapSwitches = now
        // Mapbox's own 3D buildings and trees are style settings; ours are layers.
        mapView.mapboxMap.mapStyle = CarPlayMapStyle.style(for: appliedInterfaceStyle)
        syncTrees()
        syncBuildings()
        syncGreen()
    }

    private func syncGreen() {
        MapboxGreenLayers.sync(on: mapView.mapboxMap,
                               cover: RemoteFlags.allows(.mapTrees) && Preferences.showsTrees() ? green.cover : nil)
        raiseBuildingsAboveGreen()
    }

    /// The green ground is cut around OpenStreetMap's buildings, not the ones we add, and all of
    /// these sit in one slot in the order they were added. Buildings go back on top whenever
    /// green is laid, so a house is never tinted under it.
    private func raiseBuildingsAboveGreen() {
        for id in [MapboxBuildingShapes.layerID, MapboxExtraBuildingLayers.flatLayerID] where mapView.mapboxMap.layerExists(withId: id) {
            try? mapView.mapboxMap.moveLayer(withId: id, to: .default)
        }
    }

    private func syncBuildings() {
        // Behind the car's detail setting, as the trees and wide roads are, and Tower's switch.
        // Build 48 drew them always, and froze on a real car screen within seconds (iOS 27.3
        // beta 1): they add a second full set of Mapbox street tiles and thousands of shapes to a
        // map the car's own freeze fix had kept light. Off until proven on a car.
        let allowed = showsDetail && RemoteFlags.allows(.mapTrees) && Preferences.shows3DBuildings()
        MapboxBuildingShapes.sync(on: mapView.mapboxMap, enabled: allowed, night: appliedInterfaceStyle == .dark)
        MapboxExtraBuildingLayers.sync(on: mapView.mapboxMap, buildings: allowed ? footprints.buildings : nil,
                                       car: true, night: appliedInterfaceStyle == .dark)
    }

    private let cameraPins = MapboxCameraPins()
    private var cameraContent = CameraPinsContent()

    func showCameraPin(_ pin: CameraPinSpot?) {
        let pins = pin.map { [$0] } ?? []
        let miles = Preferences.usesMiles()
        guard pins != cameraContent.pins || miles != cameraContent.usesMiles else { return }
        cameraContent = CameraPinsContent(pins: pins, revision: cameraContent.revision + 1, usesMiles: miles)
        cameraPins.set(cameraContent)
    }

    private func syncOverlays() {
        cameraPins.styleReloaded()
        syncBuildings()
        puckFeed.routeLine.styleReloaded()
        // Gliding or not: a glide at rest has paused, and would leave the map without a dot
        // until the next fix.
        // The glide redraws its own dot when woken; pushing the raw fix as well showed the dot
        // at the fix for a frame.
        if let lastPuck {
            if isGliding || isBrowseGliding { glide.setFix(lastPuck) } else { puckFeed.push(lastPuck) }
        }
        syncGreen()
        syncTrees()
        syncWideRoads()
    }

    private func syncTrees() {
        MapboxTreeLayers.sync(on: mapView.mapboxMap, cover: showsDetail && RemoteFlags.allows(.mapTrees) && Preferences.showsTrees() ? trees.cover : nil,
                              minimumZoom: Self.treesMinimumZoom)
    }

    private func syncWideRoads() {
        MapboxWideRoadLayers.sync(on: mapView.mapboxMap, enabled: showsDetail && isDriving,
                                  color: MapboxWideRoadLook.color(for: CarPlayMapStyle.preset(for: appliedInterfaceStyle)),
                                  scale: Self.wideRoadScale)
    }

    private func setDriving(_ driving: Bool) {
        guard driving != isDriving else { return }
        isDriving = driving
        syncWideRoads()
        syncSpeedLimit()
        if !driving {
            glide.stop()
            isGliding = false
            puckFeed.routeLine.set(nil)
            draw(route: routeCoordinates)
        } else {
            // The live line takes over from the plain one.
            routeManager?.annotations = []
        }
    }

    private func plantTrees(around coordinate: CLLocationCoordinate2D) {
        guard showsDetail, RemoteFlags.allows(.mapTrees), Preferences.showsTrees() else { return }
        trees.refresh(around: coordinate)
    }

    func applySafeArea(_ insets: UIEdgeInsets) {
        safeInsets = insets
        // Tucked into the corners: scaled to half size they sit inset from where they are put.
        mapView.ornaments.options.logo.margins = CGPoint(x: insets.left - 14, y: insets.bottom - 2)
        mapView.ornaments.options.attributionButton.margins = CGPoint(x: insets.right - 4, y: insets.bottom - 4)
        // Whoever owns the camera takes the new insets; a raw padding write lost the preview's
        // card clearance and was undone by a running glide's old target.
        let routeOnShow = routeCoordinates.count > 1 && (!glide.followsCamera || (!isGliding && !isBrowseGliding))
        if routeOnShow {
            showWholeRoute()
        } else if isBrowseGliding, let lastPuck {
            glide.setTarget(browseCamera(at: lastPuck.coordinate), fix: lastPuck)
        } else if !isGliding {
            mapView.mapboxMap.setCamera(to: CameraOptions(padding: insets))
        }
        // On a trip the next fix brings the follow padding, worked out from these insets.
    }

    /// Off the car's screen (its Dashboard or another app in front): the map comes out of the
    /// window, so Mapbox stops drawing it, and the glide stops ticking. Only one Kova map draws
    /// on the car at a time: build 48 froze a car with two.
    func setShowing(_ showing: Bool) {
        guard isViewLoaded, !isTornDown else { return }
        if showing {
            // Sized again: it may have been off the window while the car sized the view.
            mapView.frame = view.bounds
            if mapView.superview == nil { view.insertSubview(mapView, at: 0) }
            glide.isSuspended = false
        } else {
            glide.isSuspended = true
            mapView.removeFromSuperview()
        }
    }

    /// `others` are the routes not chosen in a trip preview, drawn grey under the chosen one,
    /// as Apple's and Google's previews do.
    func draw(route coordinates: [CLLocationCoordinate2D], others: [[CLLocationCoordinate2D]] = []) {
        routeCoordinates = coordinates
        // A preview is framed round every route on offer, so the grey ones can be compared and
        // the map does not move when another is picked.
        fitCoordinates = coordinates + others.flatMap { $0 }
        // While driving, the route is the live line trimmed at the dot.
        guard coordinates.count > 1, !isDriving else { routeManager?.annotations = []; return }
        let dimmed = others.filter { $0.count > 1 }.map {
            PolylineAnnotation(lineCoordinates: $0)
                .lineColor(StyleColor(UIColor(red: 0.56, green: 0.62, blue: 0.72, alpha: 1))).lineWidth(7)
                .lineBorderColor(StyleColor(UIColor(red: 0.40, green: 0.45, blue: 0.54, alpha: 1))).lineBorderWidth(1)
        }
        routeManager?.annotations = dimmed + [PolylineAnnotation(lineCoordinates: coordinates)
            .lineColor(StyleColor(UIColor(red: 0.04, green: 0.52, blue: 1, alpha: 1))).lineWidth(10)
            .lineBorderColor(StyleColor(UIColor(red: 0.02, green: 0.30, blue: 0.75, alpha: 1))).lineBorderWidth(1.5)]
    }

    /// The road changed under a trip being drawn: its line is swapped now, not at the next fix.
    func reroute(_ route: MapboxLiveRoute?) {
        guard isDriving, !isTornDown else { return }
        setLiveRoute(route)
    }

    /// The line driven along, trimmed at the dot.
    private func setLiveRoute(_ route: MapboxLiveRoute?) {
        puckFeed.routeLine.set(route)
        // Shared with the Dashboard only when the line changed. The route's geometry revision
        // says so in one comparison; without one the line itself is compared (a route redrawn
        // on the map's roads keeps its id and may keep its point count).
        if let route, Self.routeLineChanged(route, sharedKey: sharedRouteKey, shared: CarScreen.shared.routeCoordinates) {
            CarScreen.shared.routeCoordinates = route.coordinates
        }
        sharedRouteKey = route.flatMap { route in route.geometryRevision.map { SharedRouteKey(id: route.routeID, revision: $0) } }
    }

    func clearRoute() {
        showCameraPin(nil)
        // Even with no fix to recentre on: the live line and the glide end with the trip.
        setDriving(false)
        draw(route: [])
        CarScreen.shared.routeCoordinates = []
    }

    /// A new trip (a new generation, not a reroute of the same one) starts from nothing: the
    /// glide ends, so the next `follow` sets the dot, the automatic zoom and the turn hold
    /// afresh. One trip replacing another directly (started from the car over a running one)
    /// otherwise carried the old trip's dot, zoom offset and turn hold into the new one.
    func beginTrip() {
        glide.stop()
        isGliding = false
        tripZoomOffset = 0
        lastTripCamera = nil
        lastToTurn = nil
        turnHoldUntil = nil
        turnHoldDistance = nil
    }

    /// Called when the car disconnects.
    func tearDown() {
        isTornDown = true
        CarScreen.shared.routeCoordinates = []
        speedExpiry?.cancel()
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        glide.stop()
        isGliding = false
        isBrowseGliding = false
        puckFeed.routeLine.set(nil)
    }

    func showWholeRoute() {
        guard routeCoordinates.count > 1 else { return }
        glide.followsCamera = false
        // Clear of the bar across the top, the card on the left and the buttons down the right,
        // with a margin: a short route used to run under the bar.
        let margin = max(40, view.bounds.height * 0.15)
        let padding = UIEdgeInsets(top: safeInsets.top + margin + 20, left: safeInsets.left + 40 + previewCardWidth,
                                   bottom: safeInsets.bottom + margin, right: safeInsets.right + 70)
        guard let camera = try? mapView.mapboxMap.camera(
            for: fitCoordinates.count > 1 ? fitCoordinates : routeCoordinates, camera: CameraOptions(bearing: 0, pitch: 0),
            coordinatesPadding: padding, maxZoom: 19, offset: nil) else { return }
        mapView.camera.ease(to: camera, duration: 0.5)
    }

    /// How far ahead the driving view looks, in metres of road from the car to the top of the
    /// map. Wider than the phone's: a car screen is short and glanced at, and at 500 m a
    /// country road filled it with nothing.
    static let followDistance: CLLocationDistance = 1_100
    /// What the car's camera holds with Auto-Zoom off: between the town and highway views.
    static let fixedFollowDistance: CLLocationDistance = 800

    /// Closer in town, wider at speed, as Apple's and Google's car maps both do. In town the
    /// next turn is a block away and the buildings are worth seeing, which Mapbox only draws
    /// from about zoom 15; on a highway the next thing that matters is a mile off. Below
    /// 30 mph 550 m of road ahead, at 60 mph and over the full 1,100.
    static func followDistance(metresPerSecond speed: Double, toTurn: CLLocationDistance? = nil) -> CLLocationDistance {
        let slow = 13.4, fast = 26.8
        let t = min(1, max(0, (speed - slow) / (fast - slow)))
        let cruising = 550 + (followDistance - 550) * t
        // Closing on a turn, in as Apple's car map does, so the street to take is plain to see:
        // down to 250 m of road ahead at the turn itself, back out once it is behind.
        guard let toTurn, toTurn.isFinite, toTurn >= 0 else { return cruising }
        // Never closer than 15 seconds of road: at 70 mph a 250 m view is 8 s, and every
        // highway step boundary would pull the map in that far.
        let floor = min(cruising, max(250, speed * 15))
        return min(cruising, max(floor, toTurn + 150))
    }

    /// The guidance card and the arrival card sit down the left of the screen, this wide at most.
    static let guidanceCardsWidth: CGFloat = 345

    /// Where the car sits while driving: low on the screen so most of it shows the road ahead,
    /// and in the middle of what the guidance cards leave free, as Apple's car map does.
    /// Returned as padding, which moves the map's centre. Seen in Apple's CarPlay Simulator on
    /// 2026-11-15: centred on the whole screen, the car and the road just ahead of it ran under
    /// the arrival card.
    static func followPadding(safe: UIEdgeInsets, height: CGFloat, width: CGFloat = 0) -> UIEdgeInsets {
        var padding = safe
        padding.top = max(safe.top, height * 0.5)
        padding.bottom = max(safe.bottom, 12)
        // Never more than 55% of the screen: on a narrow one the map still needs room.
        let cards = safe.left + guidanceCardsWidth
        if width > 0, safe.left < cards { padding.left = min(cards, width * 0.55) }
        return padding
    }

    func follow(_ location: CLLocation, matchedCourse: CLLocationDirection?, heading: CLLocationDirection?,
                route: MapboxLiveRoute? = nil, matched: CLLocationCoordinate2D? = nil,
                path: [CLLocationCoordinate2D] = [], followsCamera: Bool = true,
                distanceToTurn: CLLocationDistance? = nil, vehicle: NavigationViewModel.Vehicle? = nil) {
        // Not on a map that has left the car's screen.
        guard view.window != nil, !isTornDown else { return }
        if !isGliding {
            // A new trip starts from the automatic zoom, before its first camera is worked out.
            tripZoomOffset = 0
            lastTripCamera = nil
            lastToTurn = nil
            turnHoldUntil = nil
        }
        setDriving(true)
        // This is called on compass changes as well as on fixes, several times for one fix.
        // Only a new fix says anything about speed; between fixes the last answer stands.
        // (Builds 32 to 34 took each call as a fix, got no distance or time between two
        // copies of the same one, and showed nothing.)
        var metresPerSecond = lastSpeed
        if let vehicle, vehicle.speedWithheld || vehicle.speed < 0 {
            // The trip has no speed (paused in a tunnel jam, or none measured yet): none shown,
            // none worked out here from the raw fixes (the trip does that, over several fixes,
            // for both screens), and the puck not run on.
            metresPerSecond = -1
            lastSpeed = -1
            speedHistory.removeAll()
            if lastFix.map({ location.timestamp > $0.timestamp }) ?? true {
                fixReceivedAt = Date()
                scheduleSpeedExpiry()
                lastFix = location
            }
        } else if let vehicle {
            // On a trip the speed is the trip's own (`NavigationViewModel.currentSpeed`), the
            // same number the phone draws, and it keeps through dead reckoning.
            metresPerSecond = vehicle.speed
            if lastFix.map({ location.timestamp > $0.timestamp }) ?? true {
                fixReceivedAt = Date()
                scheduleSpeedExpiry()
                lastFix = location
            }
            lastSpeed = metresPerSecond
        } else if lastFix.map({ location.timestamp > $0.timestamp }) ?? true {
            metresPerSecond = location.speed
            // Some fixes carry no speed (negative, or zero from a simulated drive): work it
            // out from the last fix then.
            // A real zero stands: stopped at a light, GPS wanders a metre or two a second and
            // that must not read as motion. A zero while covering ground faster than a walk is
            // a replay with no speed in it.
            if metresPerSecond <= 0 {
                metresPerSecond = Self.derivedSpeed(reported: metresPerSecond, fix: location, history: speedHistory, last: lastSpeed,
                                                    sinceLast: lastFix.map { location.timestamp.timeIntervalSince($0.timestamp) } ?? 1)
            }
            speedHistory.append(location)
            speedHistory.removeAll { location.timestamp.timeIntervalSince($0.timestamp) > 6 }
            fixReceivedAt = Date()
            scheduleSpeedExpiry()
            lastFix = location
            lastSpeed = metresPerSecond
        }
        // A speed is shown only while fixes are coming. This is called again for the same fix
        // (recentre, back from the whole route), and brought an expired speed back.
        if Date().timeIntervalSince(fixReceivedAt) > 3 { metresPerSecond = -1 }
        // Settings → CarPlay can take the car's own speed off; the limit stays.
        let speed = !Preferences.carShowsSpeed() ? nil : Self.shownSpeed(metresPerSecond: metresPerSecond,
                                    miles: CarScreen.shared.speedLimit == nil ? Preferences.usesMiles() : CarScreen.shared.speedLimitUnit == "mph")
        if speed != shownSpeed { shownSpeed = speed; syncSpeedLimit() }
        plantTrees(around: location.coordinate)
        green.refresh(around: location.coordinate)
        if showsDetail, RemoteFlags.allows(.mapTrees), Preferences.shows3DBuildings() { footprints.refresh(around: location.coordinate) }
        // Held until it would change by a tenth, so the map is not zooming on every fix.
        // Through the turn: the step moves on 15 m before the corner, and the distance to the
        // next turn jumps up then. The close view is held 6 s so the map does not pull
        // out mid-turn.
        var toTurn = distanceToTurn
        // No next turn (the last leg) counts as a jump too, so the final turn is held as well.
        if let previous = lastToTurn, (toTurn ?? .infinity) > previous + 150, previous < 200 {
            turnHoldUntil = Date().addingTimeInterval(6)
            turnHoldDistance = previous
        }
        if let holdUntil = turnHoldUntil, Date() < holdUntil, let held = turnHoldDistance {
            toTurn = min(toTurn ?? .infinity, held)
        } else {
            turnHoldUntil = nil
        }
        lastToTurn = distanceToTurn
        let wanted = Preferences.autoZoom()
            ? Self.followDistance(metresPerSecond: max(lastSpeed, 0), toTurn: toTurn)
            : Self.fixedFollowDistance
        if abs(wanted - heldFollowDistance) > heldFollowDistance * 0.1 { heldFollowDistance = wanted }
        let zoom = MapboxCameraBridge.zoom(distance: heldFollowDistance,
                                           latitude: location.coordinate.latitude,
                                           height: max(view.bounds.height, 1)) + tripZoomOffset
        // On a trip, the trip's own direction of travel, as the phone draws it: the compass only
        // before any course was ever known.
        let bearing = vehicle != nil
            ? Self.tripBearing(travelCourse: vehicle?.course, heading: heading)
            : Self.followBearing(matchedCourse: matchedCourse, course: location.course,
                                 speed: location.speed, heading: heading)
        setLiveRoute(route)
        let onRoad = vehicle?.coordinate ?? matched ?? location.coordinate
        let snapped = vehicle?.isSnapped ?? (matched != nil)
        let state = MapboxPuckState(coordinate: onRoad, bearing: bearing, isNavigating: true, isLockedUpright: true,
                                    headingAccuracy: 30, accuracyMetres: max(location.horizontalAccuracy, 0),
                                    timestamp: vehicle?.timestamp ?? location.timestamp, speed: lastSpeed,
                                    predictionPath: snapped ? path : [],
                                    isStopped: MapboxPuckState.stopEvidence(location, shownAt: vehicle?.timestamp ?? location.timestamp))
        let camera = CameraOptions(center: onRoad,
                                   padding: Self.followPadding(safe: safeInsets, height: view.bounds.height,
                                                               width: view.bounds.width),
                                   zoom: min(21, max(3, zoom)), bearing: bearing, pitch: 45)
        lastTripCamera = camera
        if isBrowseGliding {
            // Browse settings off; the trip's settings go on below.
            glide.stop()
            isBrowseGliding = false
        }
        if !isGliding {
            glide.start(map: mapView.mapboxMap, feed: puckFeed, fix: state, screen: view.window?.screen)
            glide.courseUp = true
            glide.keepsToPath = true
            glide.maximumTurnRate = 60
            glide.zoomSettleSeconds = 2.5
            isGliding = true
        }
        // Setting these wakes the driver and clears what it last applied, so only on a change.
        // With the whole route on show the dot, the line and the speed still follow the car;
        // only the camera is left alone.
        let resumed = followsCamera && !glide.followsCamera
        // The whole-route move may still be running; two things moving one camera fight.
        if resumed { mapView.camera.cancelAnimations() }
        if resumed { glide.resumeFollowing() } else if glide.followsCamera != followsCamera { glide.followsCamera = followsCamera }
        if state != lastPuck {
            lastPuck = state
            glide.setFix(state)
            if followsCamera { glide.setTarget(camera, fix: state) }
        } else if resumed {
            // Back from the whole-route view on the same fix: the camera still needs its target.
            glide.setTarget(camera, fix: state)
        }
    }

    /// Below this a GPS course is noise: stopped at a light it swings to any direction.
    static let minimumCourseSpeed: CLLocationSpeed = 1.5

    /// Which way is up on the car screen. The road the trip is on comes first, since it is right
    /// even when stopped or under a bridge; then the way the car is actually moving; and the
    /// phone's compass only when there's nothing better, because a phone in a cup holder points
    /// wherever it was dropped. Nil leaves the map's current orientation alone.
    static func followBearing(matchedCourse: CLLocationDirection?, course: CLLocationDirection,
                              speed: CLLocationSpeed, heading: CLLocationDirection?) -> CLLocationDirection? {
        func valid(_ value: CLLocationDirection?) -> CLLocationDirection? {
            guard let value, value.isFinite, (0..<360).contains(value) else { return nil }
            return value
        }
        if let matched = valid(matchedCourse) { return matched }
        if speed.isFinite, speed >= minimumCourseSpeed, let moving = valid(course) { return moving }
        return valid(heading)
    }

    /// The car screen's bearing on a trip: the trip's direction of travel, which already holds
    /// through stops and drops in GPS course; the compass only if no course was ever known.
    static func tripBearing(travelCourse: CLLocationDirection?, heading: CLLocationDirection?) -> CLLocationDirection? {
        func valid(_ value: CLLocationDirection?) -> CLLocationDirection? {
            guard let value, value.isFinite, (0..<360).contains(value) else { return nil }
            return value
        }
        return valid(travelCourse) ?? valid(heading)
    }

    func center(on location: CLLocation) {
        // A fix on its way when the car went: a new display link here would outlive the car.
        guard !isTornDown else { return }
        setDriving(false)
        plantTrees(around: location.coordinate)
        green.refresh(around: location.coordinate)
        if showsDetail, RemoteFlags.allows(.mapTrees), Preferences.shows3DBuildings() { footprints.refresh(around: location.coordinate) }
        let state = MapboxPuckState(coordinate: location.coordinate, bearing: location.course >= 0 ? location.course : nil,
                                    isNavigating: false, headingAccuracy: 30,
                                    accuracyMetres: max(location.horizontalAccuracy, 0), timestamp: location.timestamp,
                                    // No speed (indoors, a fix not from GPS) counts as stopped, so the
                                    // glide holds still and rests instead of chasing GPS wander.
                                    speed: location.speed >= 0 ? location.speed : 0,
                                    isStopped: MapboxPuckState.stopEvidence(location, shownAt: location.timestamp))
        lastPuck = state
        // Glided every frame, as on a trip. A placed dot and a 0.4 s ease per fix moved the
        // dot ahead of the centre once a second and then held still: a step a second.
        if !isBrowseGliding {
            glide.start(map: mapView.mapboxMap, feed: puckFeed, fix: state, screen: view.window?.screen)
            glide.courseUp = false
            glide.keepsToPath = false
            glide.maximumTurnRate = .infinity
            glide.zoomSettleSeconds = 0.4
            isBrowseGliding = true
        } else {
            // Back from the whole-route view (a recentre); a preview keeps fixes from coming here.
            if !glide.followsCamera { mapView.camera.cancelAnimations(); glide.resumeFollowing() }
            glide.setFix(state)
        }
        glide.setTarget(browseCamera(at: location.coordinate), fix: state)
    }

    private func browseCamera(at coordinate: CLLocationCoordinate2D) -> CameraOptions {
        CameraOptions(center: coordinate, padding: safeInsets, zoom: browseZoom, bearing: 0, pitch: 0)
    }

    func zoom(by factor: Double) {
        guard factor.isFinite, factor > 0 else { return }
        if isGliding, glide.followsCamera, var camera = lastTripCamera, let lastPuck {
            // On a trip the glide owns the camera; the driver's zoom rides on the automatic one.
            let step = -log2(factor)
            let offset = min(3, max(-2, tripZoomOffset + step))
            camera.zoom = min(21, max(3, (camera.zoom ?? 15) + offset - tripZoomOffset))
            tripZoomOffset = offset
            lastTripCamera = camera
            glide.setTarget(camera, fix: lastPuck)
            return
        }
        if isBrowseGliding, glide.followsCamera, let lastPuck {
            // The glide owns the camera here; an ease of its own would fight it.
            browseZoom = min(21, max(3, browseZoom - log2(factor)))
            glide.setTarget(browseCamera(at: lastPuck.coordinate), fix: lastPuck)
            return
        }
        mapView.camera.ease(to: CameraOptions(zoom: min(22, max(0, mapView.mapboxMap.cameraState.zoom - log2(factor)))),
                            duration: 0.3)
    }
}

/// The posted limit, top right of the car's map, drawn as Apple's car map draws it: a small
/// white road sign on its own, "SPEED LIMIT" over the number, with no box around it. (Seen
/// beside ours on Apple's CarPlay Simulator on 2026-11-15.) Apple shows no speed; ours sits
/// under the sign as plain small text, and turns red over the limit, which is the one thing
/// from Google's worth keeping.
struct CarSpeedBadge: View {
    let limit: Int?
    let speed: Int?
    let unit: String
    /// Mute lives in the bar, which hides while driving, so a muted voice is shown here too:
    /// a driver who forgot would otherwise miss every spoken turn with no cue why.
    var muted = false

    private var isOver: Bool { if let limit, let speed { speed > limit } else { false } }

    var body: some View {
        // Stacked under the sign, as Apple shows it. Room for it comes from three map buttons,
        // not four (2026-11-19).
        VStack(alignment: .trailing, spacing: 3) {
            if let limit { sign(limit) }
            // Muted sits beside the speed, so muting never makes the badge taller; trailing, so
            // the sign does not shift sideways when the capsule widens.
            if speed != nil || muted {
                HStack(spacing: 4) {
                    if muted {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    if let speed {
                        Text("\(speed) \(unit)")
                            .monospacedDigit()
                            .foregroundStyle(isOver ? Color(red: 1, green: 0.38, blue: 0.33) : .white)
                    }
                }
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                // Near-solid: at 0.55 map labels showed through and read as part of the number.
                .background(Color(white: 0.08).opacity(0.92), in: .capsule)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([limit.map { "Speed limit \($0)" }, speed.map { "Speed \($0) \(unit)" }, muted ? "Voice muted" : nil]
            .compactMap { $0 }.joined(separator: ", "))
    }

    /// A US speed limit sign at Apple's size; outside the US the number in a red ring.
    @ViewBuilder
    private func sign(_ limit: Int) -> some View {
        if unit == "mph" {
            VStack(spacing: 0) {
                Text("SPEED").font(.system(size: 8.5, weight: .heavy))
                Text("LIMIT").font(.system(size: 8.5, weight: .heavy))
                Text("\(limit)").font(.system(size: 23, weight: .bold)).monospacedDigit().padding(.top, -2)
            }
            .foregroundStyle(.black)
            .frame(width: 46, height: 54)
            .background(.white, in: .rect(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 5).inset(by: 2).stroke(.black, lineWidth: 1.5) }
            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
        } else {
            Text("\(limit)")
                .font(.system(size: 20, weight: .bold)).monospacedDigit()
                .foregroundStyle(.black)
                .frame(width: 46, height: 46)
                .background(.white, in: .circle)
                .overlay { Circle().inset(by: 2).stroke(.red, lineWidth: 4) }
        }
    }
}
