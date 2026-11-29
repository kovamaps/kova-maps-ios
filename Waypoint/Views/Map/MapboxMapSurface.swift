import Combine
import CoreLocation
import MapKit
import MapboxMaps
import OSLog
import SwiftUI

/// Keeps the app's existing camera/search models at the rendering boundary.
/// MapKit values here are geometry only; Mapbox owns every visible map and gesture.
struct MapboxCameraContext {
    let region: MKCoordinateRegion
    let camera: MapCamera
}

enum MapboxCameraBridge {
    // A 512-point Mercator world with a 45-degree framing approximation.
    // The inverse keeps existing distance-based follow/recenter commands consistent.
    static func zoom(distance: Double, latitude: Double, height: Double) -> Double {
        let groundHeight = max(distance, 1) * 2 * tan(Double.pi / 8)
        let world = 40_075_016.686 * cos(min(abs(latitude), 85) * .pi / 180)
        return min(22, max(0, log2(world * max(height, 1) / (512 * groundHeight))))
    }

    static func distance(zoom: Double, latitude: Double, height: Double) -> Double {
        let world = 40_075_016.686 * cos(min(abs(latitude), 85) * .pi / 180)
        return world * max(height, 1) / (512 * pow(2, zoom) * 2 * tan(Double.pi / 8))
    }

    static func options(_ camera: MapCamera, height: Double) -> CameraOptions {
        CameraOptions(center: camera.centerCoordinate, padding: .zero,
                      zoom: zoom(distance: camera.distance, latitude: camera.centerCoordinate.latitude, height: height),
                      bearing: camera.heading, pitch: camera.pitch)
    }
}

/// Draws the puck artwork once; Mapbox rotates and scales it.
@MainActor
private enum MapboxPuckImages {
    static func render(_ view: some View) -> UIImage? {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        return renderer.uiImage
    }

    private struct Cone: Shape {
        let spread: Double
        func path(in rect: CGRect) -> Path {
            let c = CGPoint(x: rect.midX, y: rect.midY)
            var p = Path()
            p.move(to: c)
            p.addArc(center: c, radius: min(rect.width, rect.height) / 2,
                     startAngle: .degrees(-90 - spread), endAngle: .degrees(-90 + spread), clockwise: false)
            p.closeSubpath()
            return p
        }
    }

    /// `ImageRenderer` drops SF Symbols, so the course arrow is drawn rather than looked up.
    private struct Chevron: Shape {
        func path(in rect: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: rect.midX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - rect.height * 0.25))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.closeSubpath()
            return p
        }
    }

    static let dot = render(ZStack {
        Circle().fill(.white).frame(width: 24, height: 24).shadow(color: .black.opacity(0.25), radius: 3, y: 1)
        Circle().fill(Color.blue).frame(width: 18, height: 18)
    }.frame(width: 36, height: 36))

    /// Rotating layer for browsing: the heading wedge with the blue core in its middle.
    static func browsingBearing(spread: Double) -> UIImage? {
        render(ZStack {
            Cone(spread: spread)
                .fill(RadialGradient(colors: [Color.blue.opacity(0.40), Color.blue.opacity(0)],
                                     center: .center, startRadius: 6, endRadius: 46))
                .frame(width: 92, height: 92)
            Circle().fill(.white).frame(width: 24, height: 24)
            Circle().fill(Color.blue).frame(width: 18, height: 18)
        }.frame(width: 92, height: 92))
    }

    /// Rotating layer for navigation: cone, blue disc and the chevron that shows the course.
    static func navigationBearing(spread: Double) -> UIImage? {
        render(ZStack {
            Cone(spread: spread)
                .fill(RadialGradient(colors: [Color.blue.opacity(0.45), Color.blue.opacity(0)],
                                     center: .center, startRadius: 8, endRadius: 60))
                .frame(width: 120, height: 120)
            Circle().fill(.white).frame(width: 30, height: 30).shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            Circle().fill(Color.blue).frame(width: 24, height: 24)
            Chevron().fill(.white).frame(width: 12, height: 13)
        }.frame(width: 120, height: 120))
    }
}

struct MapboxMapSurface<Content: MapboxMaps.MapContent>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var appliedInitialCamera = false
    @State private var puckFeed = MapboxPuckFeed()
    @State private var glideDriver = MapboxGlideDriver()
    @State private var cameraReports = MapboxCameraReports()
    @State private var baseMapPlaceReads = MapboxBaseMapPlaceReads()
    /// Bumped when Low Power Mode or the thermal state changes, to redraw with the new budget.
    @State private var powerStateTick = 0
    let position: MapCameraPosition
    let flight: MapCameraFlight?
    let mode: MapMode
    /// The map's light, chosen separately from the phone's appearance.
    var look: MapLook = .auto
    let bottomCoverage: CGFloat
    /// How long a camera move takes. Follow updates arrive about once a second, so the move is
    /// as long as the gap between them: chained linear segments read as one continuous glide.
    var cameraEaseDuration: Double = 0.4
    var puck: MapboxPuckState?
    /// The driving route of the trip in progress, cut at the dot every frame.
    var liveRoute: MapboxLiveRoute?
    /// Indoor floor plans replace the extruded buildings, which would otherwise cover them. The
    /// light preset still follows the system, as Apple's venues do in dark mode.
    var flattenBuildings = false
    /// A venue is drawing its own named places; the style's place labels would double them up.
    var hidesStylePlaces = false
    /// True while a trip is being followed. The camera and puck are then moved every frame along
    /// the predicted path instead of in a fresh ease per fix, which is what made the drive hitch.
    var glide = false
    var followsPuck = false
    var courseUp = false
    /// Live congestion on the roads in Driving mode (and on a drive). Off from Settings.
    var showsTraffic = true
    /// Our own 3D trees around the middle of the map; nil where there are none to show.
    var trees: TreeCover?
    /// Green ground where there are trees, as flat pictures under the roads.
    var greenery: GreenCover?
    /// The buildings Mapbox lacks, standing among its own; nil where there are none.
    var extraBuildings: ExtraBuildings?
    /// Roads drawn wider, for a drive (see `MapboxWideRoadLayers`).
    var widensRoads = false
    var topCoverage: CGFloat = 0
    /// Extra room the top-right credits and scale bar step down by, so the home screen's glass
    /// search pill, chips and layers button never cover the required Mapbox attribution.
    var ornamentTopInset: CGFloat = 0
    /// How far above the bottom edge the credits ride, so they sit clear of the tab bar or the
    /// card instead of under the search chrome at the top.
    var ornamentBottomInset: CGFloat = 0
    /// Satellite imagery failed to load (e.g. the account can't fetch raster tiles), so the
    /// "satellite" map is really a blank base with labels. Lets the screen say so.
    var onImageryUnavailable: () -> Void = {}
    let onCameraChange: (MapboxCameraContext) -> Void
    /// The map's bearing while it follows the user. `onCameraChange` only fires when the map
    /// settles, which it never does on a drive, so the compass went stale for the whole trip.
    var onBearingChange: (Double) -> Void = { _ in }
    let onGesture: () -> Void
    let onSelectPlace: (MKMapItem) -> Void
    /// The base map's place labels on screen, read each time the map settles at street zoom, so
    /// the street search only adds the shops Mapbox lacks instead of naming them twice.
    /// Bumped by the screen when new street places want the base map read again.
    var baseMapReadRequest = 0
    /// Each read also says when it began, so a place that turned up after that isn't cleared by it.
    var onBaseMapPlaces: (([(name: String, coordinate: CLLocationCoordinate2D)], Date) -> Void)? = nil
    /// Floors and buildings of the airport floor plans on screen, read each time the map settles.
    var onIndoorData: (([MapboxIndoorFloor], [MapboxIndoorStructure]) -> Void)? = nil
    @MapboxMaps.MapContentBuilder var content: () -> Content

    private func reportCamera(_ map: MapboxMap, size: CGSize) {
        let camera = map.cameraState
        let bounds = map.coordinateBounds(for: CGRect(origin: .zero, size: size))
        let longitudeDelta = (bounds.northeast.longitude - bounds.southwest.longitude + 360)
            .truncatingRemainder(dividingBy: 360)
        onCameraChange(MapboxCameraContext(
            region: MKCoordinateRegion(
                center: camera.center,
                span: MKCoordinateSpan(latitudeDelta: abs(bounds.northeast.latitude - bounds.southwest.latitude),
                                       longitudeDelta: longitudeDelta)),
            camera: MapCamera(centerCoordinate: camera.center,
                              distance: MapboxCameraBridge.distance(zoom: camera.zoom, latitude: camera.center.latitude,
                                                                  height: size.height),
                              heading: camera.bearing, pitch: camera.pitch)))
    }

    /// How many place labels the driving map shows, on Standard's 1–5 scale (3 is its default).
    static var drivingPlaceDensity: Double { 2 }
    /// Explore names every place Standard has, Apple- and Google-style: its default (3) left whole
    /// blocks of shops and restaurants blank until the street search took over at zoom 17.
    /// Standard still collides and thins them itself, so nothing overlaps.
    static var explorePlaceDensity: Double { 5 }
    private var explorePlaceDensityIfExplore: Double? { mode == .explore ? Self.explorePlaceDensity : nil }

    private func selectIndoorPlace(_ feature: FeaturesetFeature, _ context: InteractionContext) -> Bool {
        guard let item = MapboxIndoorSelection.mapItem(for: feature.originalFeature) else { return false }
        onSelectPlace(item)
        return true
    }

    private static func setTileCache(on map: MapboxMap?, megabytes: UInt64) {
        map?.setTileCacheBudget(size: .megabytes(Int(megabytes)))
    }

    private var fineDetail: Bool {
        _ = powerStateTick
        return DeviceCapacity.allowsFineDetail()
            && MapboxFrameRate.showsFineDetail(lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                               thermalState: ProcessInfo.processInfo.thermalState)
    }

    var body: some View {
        GeometryReader { geometry in
            MapReader { proxy in
                // Opens where the phone is when that is known, not on a fixed spot. The map is
                // built afresh when the car hands it back after a trip, and it reopened over
                // lower Manhattan from Florida (builds 31 to 33, seen on the CarPlay Simulator).
                MapboxMaps.Map(initialViewport: .camera(
                    center: puck?.coordinate ?? CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.006),
                    zoom: puck == nil ? 13 : 15
                )) {
                    content()
                    TapInteraction(.standardPoi) { poi, _ in
                        let item = MKMapItem(location: CLLocation(latitude: poi.coordinate.latitude,
                                                                  longitude: poi.coordinate.longitude), address: nil)
                        item.name = poi.name
                        onSelectPlace(item)
                        return true
                    }
                    // Hit-test the rendered indoor layers, so hidden floors cannot be selected.
                    TapInteraction(.layer("waypoint-indoor-names"), action: selectIndoorPlace)
                    TapInteraction(.layer("waypoint-indoor-dots"), action: selectIndoorPlace)
                    TapInteraction(.layer("waypoint-indoor-connectors"), action: selectIndoorPlace)
                    TapInteraction(.layer("waypoint-indoor-gates"), action: selectIndoorPlace)
                }
                .mapStyle(mode == .satellite
                          ? .standardSatellite(lightPreset: lightPreset)
                          : mode == .driving
                          // Driving is about the roads — transit labels off, highways picked
                          // out in gold — but not a bare one. Buildings, trees and landmarks stay
                          // up, as they do on Apple's driving map: with them flattened a suburb
                          // (no landmarks, no dense blocks) was grey footprints on a grey field.
                          // Places thin out rather than vanish, so a gas station or the shop
                          // you're turning in at is still there to steer by.
                          ? .standard(theme: .default,
                                      lightPreset: lightPreset,
                                      showPointOfInterestLabels: !flattenBuildings && !hidesStylePlaces,
                                      showTransitLabels: false,
                                      show3dObjects: !flattenBuildings,
                                      colorMotorways: StyleColor(UIColor(red: 0.96, green: 0.76, blue: 0.29, alpha: 1)),
                                      colorTrunks: StyleColor(UIColor(red: 0.98, green: 0.86, blue: 0.55, alpha: 1)),
                                      densityPointOfInterestLabels: Self.drivingPlaceDensity,
                                      // Night roads a step brighter than Standard's 0.4, so
                                      // the street grid reads at a glance after dark.
                                      roadsBrightness: 0.6,
                                      show3dBuildings: true,
                                      show3dFacades: fineDetail,
                                      show3dLandmarks: true,
                                      show3dTrees: true,
                                      showLandmarkIcons: fineDetail)
                          // Transit takes the faded theme (Apple's muted transit base) and keeps
                          // whatever light you picked — it no longer snaps to day.
                          : .standard(theme: mode == .transit ? .faded : .default,
                                      lightPreset: lightPreset,
                                      showPointOfInterestLabels: mode != .transit && !flattenBuildings && !hidesStylePlaces,
                                      showTransitLabels: mode != .transit,
                                      show3dObjects: mode != .transit && !flattenBuildings,
                                      densityPointOfInterestLabels: explorePlaceDensityIfExplore,
                                      // Windows and doors on the buildings and the drawn
                                      // landmark icons, where Mapbox has them: the difference
                                      // between blank blocks and a street you recognise.
                                      show3dFacades: fineDetail,
                                      showLandmarkIcons: fineDetail))
                // Ask for the display's full rate; the system picks what it can give. Everything
                // that moves here is driven by elapsed time, not by frame count, so a 60Hz phone
                // and a 120Hz ProMotion one cover the same ground per second. Low Power Mode and
                // a hot phone ask for 60 instead — see `MapboxFrameRate`.
                .frameRate(range: CarScreen.shared.isDrawingOnCar ? 20...30 : 30...120,
                           preferred: MapboxFrameRate.current(following: glide))
                .ornamentOptions(ornaments)
                .onMapLoadingError { error in
                    // Only imagery matters here; a stray vector tile miss elsewhere isn't news.
                    guard mode == .satellite, error.type == .tile || error.type == .source,
                          MapboxImageryError.indicatesLostImagery(sourceId: error.sourceId, message: error.message)
                    else { return }
                    DispatchQueue.main.async { onImageryUnavailable() }
                }
                .gestureHandlers(MapGestureHandlers(onBegin: { _ in onGesture() }))
                .onStyleLoaded { _ in
                    // A style reload (mode or light change) drops every layer added by hand,
                    // so traffic is re-added whenever the style comes back.
                    if let map = proxy.map {
                        MapboxTrafficLayers.sync(on: map, enabled: mode == .driving && showsTraffic)
                        MapboxTreeLayers.sync(on: map, cover: trees)
                        MapboxGreenLayers.sync(on: map, cover: greenery)
                        MapboxExtraBuildingLayers.sync(on: map, buildings: extraBuildings)
                        syncWideRoads(on: map)
                    }
                    puckFeed.routeLine.styleReloaded()
                    // Labels read from the old style say nothing about the new one.
                    baseMapPlaceReads.reset()
                }
                .onMapLoaded { _ in
                    if let map = proxy.map {
                        MapboxTrafficLayers.sync(on: map, enabled: mode == .driving && showsTraffic)
                        MapboxTreeLayers.sync(on: map, cover: trees)
                        MapboxGreenLayers.sync(on: map, cover: greenery)
                        MapboxExtraBuildingLayers.sync(on: map, buildings: extraBuildings)
                        syncWideRoads(on: map)
                    }
                    // Hold more decoded tiles in memory than the default screen-sized budget, so
                    // zooming back out or swinging the map around after a fold/unfold redraws
                    // from memory instead of re-parsing tiles and flashing blank squares.
                    // Sized to the phone's memory: a 4 GB iPhone keeps half what a 12 GB one does.
                    Self.setTileCache(on: proxy.map, megabytes: DeviceCapacity.tileCacheMegabytes())
                    puckFeed.install(on: proxy)
                    puckFeed.push(puck)
                    puckFeed.routeLine.set(liveRoute)
                    if !reduceMotion, scenePhase == .active, let map = proxy.map {
                        glideDriver.start(map: map, feed: puckFeed, fix: puck)
                        glideDriver.followsCamera = glide
                        glideDriver.courseUp = courseUp
                        if glide, let camera = position.camera { glideDriver.setTarget(cameraOptions(camera, height: geometry.size.height), fix: puck) }
                    }
                    guard !appliedInitialCamera else { return }
                    appliedInitialCamera = true
                    apply(position, proxy: proxy, height: geometry.size.height, animated: false)
                    // A position that names no place ("automatic") leaves a new map on its
                    // built-in starting point, lower Manhattan. Seen twice on 2026-11-15 when
                    // the car handed the map back after a trip in Florida. Open on the phone.
                    if position.camera == nil, position.region == nil, position.rect == nil,
                       let puck, let map = proxy.map {
                        map.setCamera(to: CameraOptions(center: puck.coordinate, zoom: 15, bearing: 0, pitch: 0))
                    }
                    #if DEBUG
                    // `-WaypointDebugCamera 40.6782,-73.9442,16.5` for screenshots at a set zoom.
                    if let camera = DebugCamera.options {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { proxy.map?.setCamera(to: camera) }
                    }
                    #endif
                }
                .onMapIdle { _ in
                    let size = geometry.size
                    let alreadySettled = baseMapPlaceReads.settledByIdle(
                        readPlaces: { if let map = proxy.map { readBaseMapPlaces(from: map, size: size) } })
                    guard let map = proxy.map else { return }
                    if alreadySettled {
                        // The camera was reported when it stopped; with every tile in now, only
                        // what is read off the map is worth reading again.
                        if let onIndoorData { Self.readIndoor(from: map, zoom: map.cameraState.zoom, report: onIndoorData) }
                        readBaseMapPlaces(from: map, size: size)
                    } else {
                        settled(map, size: size)
                    }
                }
                // The map only goes idle when nothing on it is moving, and the dot gliding along
                // a drive counts as moving. So for the whole of a drive the screen was never told
                // which way the map had turned: the compass stayed up (or hidden) for however the
                // map was facing when you set off. Only the bearing is reported live; zoom and
                // centre still wait for idle, because the follow camera reuses "the current
                // zoom" and a value caught halfway through an ease would stick.
                .onCameraChanged { event in
                    let bearing = event.cameraState.bearing
                    // The map can stay short of idle for as long as a street is open (a label
                    // fading in, the dot's pulse), so a camera that has stopped counts as settled.
                    let size = geometry.size
                    baseMapPlaceReads.cameraChanged(
                        settled: { if let map = proxy.map { settled(map, size: size) } },
                        readPlaces: { if let map = proxy.map { readBaseMapPlaces(from: map, size: size) } })
                    // Handed over on the next turn of the run loop. The map reports a camera
                    // change from inside the very update that moved it, and writing view state
                    // there is the "modifying state during view update" fault SwiftUI logs.
                    if cameraReports.shouldReport(bearing: bearing) {
                        DispatchQueue.main.async { onBearingChange(bearing) }
                    }
                }
                // iOS says memory is short: hand back what the map can spare at once, rather
                // than wait to be closed. The cache refills as the map is used.
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    Self.setTileCache(on: proxy.map, megabytes: DeviceCapacity.tileCacheMegabytesUnderPressure)
                    proxy.map?.reduceMemoryUse()
                }
                // Re-read the power and heat state when either changes, so the rate and the
                // detail level above follow it without waiting for some other redraw.
                .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
                    .merge(with: NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange))
                    .receive(on: DispatchQueue.main)) { _ in powerStateTick += 1 }
                .onChange(of: showsTraffic) { _, enabled in
                    if let map = proxy.map { MapboxTrafficLayers.sync(on: map, enabled: mode == .driving && enabled) }
                }
                .onChange(of: liveRoute) { _, value in puckFeed.routeLine.set(value) }
                .onChange(of: trees) { _, value in
                    if let map = proxy.map { MapboxTreeLayers.sync(on: map, cover: value) }
                }
                // One observer for both: the body is at the limit of what the compiler will check.
                .onChange(of: groundRevisions) { old, new in
                    guard let map = proxy.map else { return }
                    if old.first != new.first { MapboxGreenLayers.sync(on: map, cover: greenery) }
                    if old.last != new.last { MapboxExtraBuildingLayers.sync(on: map, buildings: extraBuildings) }
                }
                .onChange(of: widensRoads) { _, _ in
                    if let map = proxy.map { syncWideRoads(on: map) }
                }
                .onChange(of: puck) { _, value in
                    if !reduceMotion { glideDriver.setFix(value) } else { puckFeed.push(value) }
                }
                .onChange(of: glide) { _, value in
                    if value, scenePhase == .active, let map = proxy.map {
                        glideDriver.start(map: map, feed: puckFeed, fix: puck)
                        glideDriver.courseUp = courseUp
                        if let camera = position.camera {
                            glideDriver.setTarget(cameraOptions(camera, height: geometry.size.height), fix: puck)
                        }
                    } else {
                        glideDriver.followsCamera = false
                        if reduceMotion { glideDriver.stop() }
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active, !reduceMotion, let map = proxy.map {
                        glideDriver.start(map: map, feed: puckFeed, fix: puck)
                        glideDriver.followsCamera = glide
                        glideDriver.courseUp = courseUp
                        if glide, let camera = position.camera { glideDriver.setTarget(cameraOptions(camera, height: geometry.size.height), fix: puck) }
                    } else { glideDriver.stop() }
                }
                .onChange(of: reduceMotion) { _, value in
                    if value { glideDriver.stop(); puckFeed.push(puck) }
                    else if scenePhase == .active, let map = proxy.map {
                        glideDriver.start(map: map, feed: puckFeed, fix: puck)
                        glideDriver.followsCamera = glide
                        glideDriver.courseUp = courseUp
                        if glide, let camera = position.camera { glideDriver.setTarget(cameraOptions(camera, height: geometry.size.height), fix: puck) }
                    }
                }
                .onDisappear { glideDriver.stop() }
                .onChange(of: position) { _, value in
                    if glide, let camera = value.camera {
                        glideDriver.setTarget(cameraOptions(camera, height: geometry.size.height), fix: puck)
                    } else {
                        apply(value, proxy: proxy, height: geometry.size.height, animated: !reduceMotion)
                    }
                }
                .onChange(of: courseUp) { _, value in glideDriver.courseUp = value }
                .modifier(MapboxBaseMapReadTriggers(
                    off: onBaseMapPlaces == nil, request: baseMapReadRequest,
                    reset: { baseMapPlaceReads.reset() },
                    reread: { if let map = proxy.map { readBaseMapPlaces(from: map, size: geometry.size) } }))
                .onChange(of: bottomCoverage) { _, _ in
                    if followsPuck, let camera = position.camera {
                        if glide { glideDriver.setTarget(cameraOptions(camera, height: geometry.size.height), fix: puck) }
                        else { apply(position, proxy: proxy, height: geometry.size.height, animated: !reduceMotion) }
                    }
                }
                .onChange(of: flight) { _, value in
                    guard !followsPuck, let value, let map = proxy.map else { return }
                    let target = MapCamera(centerCoordinate: value.coordinate, distance: value.distance,
                                           heading: value.heading, pitch: value.pitch)
                    let duration = MapCameraFlightPlan.duration(travelMetres: MapCameraFlightPlan.travelMetres(
                        from: map.cameraState.center, to: value.coordinate))
                    proxy.camera?.fly(to: MapboxCameraBridge.options(target, height: geometry.size.height),
                                      duration: reduceMotion ? 0 : duration)
                }
            }
        }
    }

    /// What waits for the camera to stop: the indoor floors, the base map's place labels, and
    /// the zoom and centre handed to the screen (and from there to every search).
    private func settled(_ map: MapboxMap, size: CGSize) {
        if let onIndoorData { Self.readIndoor(from: map, zoom: map.cameraState.zoom, report: onIndoorData) }
        readBaseMapPlaces(from: map, size: size)
        reportCamera(map, size: size)
    }

    /// The base map's named place labels on screen, only where the street search runs (the
    /// same camera distance it uses). A read overtaken by a newer one is dropped, and a failed
    /// read reports nothing, so the names already seen stay seen.
    private func readBaseMapPlaces(from map: MapboxMap, size: CGSize) {
        guard let onBaseMapPlaces else { return }
        let camera = map.cameraState
        let reads = baseMapPlaceReads
        let startedAt = Date()
        let token = reads.begin(now: startedAt)
        // Out of street range the screen clears the list itself as the search turns off.
        guard MapboxBaseMapPlaceReads.covers(zoom: camera.zoom, latitude: camera.center.latitude, height: size.height) else {
            return
        }
        map.queryRenderedFeatures(featureset: .standardPoi) { result in
            guard case let .success(features) = result else { return }
            let places = features.compactMap { poi -> (name: String, coordinate: CLLocationCoordinate2D)? in
                guard let name = poi.name, !name.isEmpty else { return nil }
                return (name, poi.coordinate)
            }
            DispatchQueue.main.async {
                guard reads.isCurrent(token) else { return }
                onBaseMapPlaces(places, startedAt)
            }
        }
    }


    /// Indoor tiles only exist from zoom 14; below that there's nothing to read.
    private static func readIndoor(from map: MapboxMap, zoom: Double,
                                   report: @escaping ([MapboxIndoorFloor], [MapboxIndoorStructure]) -> Void) {
        guard zoom >= 14 else { report([], []); return }
        func query(_ layer: String, _ done: @escaping ([[String: Any]]) -> Void) {
            map.querySourceFeatures(for: MapboxIndoor.sourceID,
                                    options: SourceQueryOptions(sourceLayerIds: [layer], filter: ["has", "id"])) { result in
                let rows = (try? result.get())?.compactMap { feature -> [String: Any]? in
                    feature.queriedFeature.feature.properties?.compactMapValues { $0?.rawValue }
                } ?? []
                done(rows)
            }
        }
        query("indoor_floor_metadata") { floorRows in
            query("indoor_structure_metadata") { structureRows in
                var seenFloors = Set<String>(), seenStructures = Set<String>()
                let floors = floorRows.compactMap(MapboxIndoor.floor(from:)).filter { seenFloors.insert($0.id).inserted }
                let structures = structureRows.compactMap(MapboxIndoor.structure(from:)).filter { seenStructures.insert($0.id).inserted }
                DispatchQueue.main.async { report(floors, structures) }
            }
        }
    }

    private func cameraOptions(_ camera: MapCamera, height: Double) -> CameraOptions {
        var options = MapboxCameraBridge.options(camera, height: height)
        if followsPuck, let puck {
            options.center = puck.coordinate
            options.padding = NavigationCameraLayout.padding(height: height, topCoverage: topCoverage, bottomCoverage: bottomCoverage)
        }
        return options
    }

    private func syncWideRoads(on map: MapboxMap) {
        MapboxWideRoadLayers.sync(on: map, enabled: widensRoads && mode == .driving, color: MapboxWideRoadLook.color(for: lightPreset))
    }

    /// The green ground's revision, then the extra buildings'; -1 for none.
    private var groundRevisions: [Int] { [greenery?.revision ?? -1, extraBuildings?.revision ?? -1] }

    private var lightPreset: StandardLightPreset {
        switch look {
        case .auto: colorScheme == .dark ? .night : .day
        case .day: .day
        case .dawn: .dawn
        case .dusk: .dusk
        case .night: .night
        }
    }

    /// The window's trailing safe inset (the Duo's status column; zero on other iPhones).
    private static var trailingSafeInset: CGFloat {
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first
        return window?.safeAreaInsets.right ?? 0
    }

    private var ornaments: OrnamentOptions {
        var options = OrnamentOptions()
        options.compass.visibility = .hidden
        // Hidden everywhere: on a narrow window it ran under the directions button and tab bar,
        // and Mapbox's terms only ask for the wordmark and attribution.
        options.scaleBar.visibility = .hidden
        if puck?.isNavigating == true {
            // Bottom right, just above the trip bar, where nothing else sits during a trip. Bottom
            // left it crowded the recenter button and sat over the road ahead of the car.
            // Measured from the screen's edge, not the safe area: on the iPhone Duo the trailing
            // safe area is the status column down the right side, which only occupies the top,
            // and it left the wordmark ~110pt in from an empty corner.
            let trailing = Self.trailingSafeInset
            options.logo.position = .bottomRight
            options.logo.margins = CGPoint(x: 44 - trailing, y: bottomCoverage - 22)
            options.attributionButton.position = .bottomRight
            options.attributionButton.margins = CGPoint(x: 14 - trailing, y: bottomCoverage - 20)
        } else {
            // Bottom left, just above the tab bar or card. The wordmark and (i) are required by
            // Mapbox's terms, so they stay visible.
            options.logo.position = .bottomLeft
            options.logo.margins = CGPoint(x: 12, y: ornamentBottomInset)
            options.attributionButton.position = .bottomLeft
            options.attributionButton.margins = CGPoint(x: 96, y: ornamentBottomInset + 2)
        }
        return options
    }

    private func apply(_ position: MapCameraPosition, proxy: MapboxMaps.MapProxy, height: Double, animated: Bool) {
        guard let map = proxy.map else { return }
        let options: CameraOptions
        if let camera = position.camera {
            options = cameraOptions(camera, height: height)
        } else if let region = position.region {
            let bounds = CoordinateBounds(
                southwest: CLLocationCoordinate2D(latitude: max(-85, region.center.latitude - region.span.latitudeDelta / 2),
                                                   longitude: region.center.longitude - region.span.longitudeDelta / 2),
                northeast: CLLocationCoordinate2D(latitude: min(85, region.center.latitude + region.span.latitudeDelta / 2),
                                                   longitude: region.center.longitude + region.span.longitudeDelta / 2))
            options = map.camera(for: bounds, padding: .zero, bearing: 0, pitch: 0, maxZoom: 20, offset: nil)
        } else if let rect = position.rect {
            let bounds = CoordinateBounds(
                southwest: MKMapPoint(x: rect.minX, y: rect.maxY).coordinate,
                northeast: MKMapPoint(x: rect.maxX, y: rect.minY).coordinate)
            options = map.camera(for: bounds, padding: UIEdgeInsets(top: 80, left: 40, bottom: bottomCoverage + 30, right: 40),
                                 bearing: 0, pitch: 0, maxZoom: 19, offset: nil)
        } else { return }
        if animated { proxy.camera?.ease(to: options, duration: cameraEaseDuration, curve: .linear) }
        else { map.setCamera(to: options) }
    }
}

/// A grouped line retains round caps and walking dashes in Mapbox's annotation renderer.
struct MapboxRouteLine: MapboxMaps.MapContent {
    let coordinates: [CLLocationCoordinate2D]
    var color: Color = .blue
    var style = StrokeStyle(lineWidth: 5)

    init(coordinates: [CLLocationCoordinate2D]) { self.coordinates = coordinates }
    init(_ polyline: MKPolyline) {
        var coordinates = [CLLocationCoordinate2D](repeating: .init(), count: polyline.pointCount)
        polyline.getCoordinates(&coordinates, range: NSRange(location: 0, length: coordinates.count))
        self.coordinates = coordinates
    }

    func stroke(_ color: Color, style: StrokeStyle) -> Self {
        var copy = self
        copy.color = color
        copy.style = style
        return copy
    }

    var body: some MapboxMaps.MapContent {
        if coordinates.count > 1 {
            PolylineAnnotationGroup {
                PolylineAnnotation(lineCoordinates: coordinates)
                    .lineColor(UIColor(color))
                    .lineWidth(style.lineWidth)
                    // Unlit: Standard's lighting otherwise dims the route to a dark navy.
                    .lineEmissiveStrength(1)
            }
            .lineCap(.round)
            .lineJoin(.round)
            .lineDashArray(style.dash.isEmpty ? [1, 0] : style.dash.map { Double($0 / max(style.lineWidth, 1)) })
            .slot(.top)
        }
    }
}


/// A viewport-facing symbol keeps the marker circular at every pitch. A separate
/// location-indicator layer supplies the measured accuracy halo without draping the artwork.
@MainActor
final class MapboxPuckFeed {
    private static let layerID = "waypoint-puck"
    private static let symbolID = "waypoint-puck-symbol"
    private static let uprightID = "waypoint-puck-upright"
    private static let sourceID = "waypoint-puck-source"
    private var map: MapboxMap?
    private var lastKind: MapboxPuckState.Kind?
    private var lastSpread: Double?
    private var lastUpright: Bool?
    private var lastPushed: MapboxPuckState?

    /// Runs a style edit, logging a failure rather than dropping it silently.
    private static func attempt(_ edit: () throws -> Void, line: Int = #line) {
        do { try edit() } catch { Logger.mapStyle.error("Puck style edit failed (line \(line)): \(error.localizedDescription)") }
    }

    /// The trip's route line, trimmed to wherever the dot is drawn.
    let routeLine = MapboxLiveRouteLine()

    func install(on proxy: MapboxMaps.MapProxy) {
        map = proxy.map
        routeLine.install(on: proxy.map)
    }

    /// For a map held directly, as the car's is.
    func install(on map: MapboxMap) {
        self.map = map
        routeLine.install(on: map)
    }

    func push(_ state: MapboxPuckState?) {
        guard let map else { return }
        guard let state else {
            if map.layerExists(withId: Self.layerID) { Self.attempt { try map.removeLayer(withId: Self.layerID) } }
            if map.layerExists(withId: Self.symbolID) { Self.attempt { try map.removeLayer(withId: Self.symbolID) } }
            if map.layerExists(withId: Self.uprightID) { Self.attempt { try map.removeLayer(withId: Self.uprightID) } }
            if map.sourceExists(withId: Self.sourceID) { Self.attempt { try map.removeSource(withId: Self.sourceID) } }
            lastKind = nil
            lastSpread = nil
            lastUpright = nil
            lastPushed = nil
            return
        }
        let layersPresent = map.layerExists(withId: Self.layerID) && map.layerExists(withId: Self.symbolID)
            && map.layerExists(withId: Self.uprightID)
        if layersPresent, let lastPushed, state.rendersSame(as: lastPushed) { return }
        lastPushed = state
        routeLine.trim(to: state.coordinate)
        let kind = state.kind
        // The cone's width is baked into its image, so a change in heading accuracy needs a redraw too.
        if !layersPresent || kind != lastKind || (kind != .dot && state.coneSpread != lastSpread) {
            rebuild(map, state: state, kind: kind)
            // The layers are new and start with the screen-aligned arrow hidden; forget which
            // one was showing so it is set again. (After a day or night switch while heading
            // up, the wrong arrow stayed on.)
            lastUpright = nil
        }
        map.updateGeoJSONSource(withId: Self.sourceID, geoJSON: .feature(Feature(geometry: .point(Point(state.coordinate)))))
        // Runs every display frame while gliding. `updateLayer` reads the layer's whole property
        // dictionary back out of the style and decodes it before writing, so the changed
        // properties are written directly instead, with no read.
        // Heading-up: the camera is turning to this same bearing, so the arrow belongs straight
        // up the screen. Rotating it on the map to match the camera left it visibly crooked on
        // a real drive whenever the two were a few degrees apart; aligned to the screen it is
        // exactly upright. Only while the camera really is near that bearing, though: before it
        // has swung round (or while it is held still) the arrow keeps pointing the true way.
        var upright = false
        if state.isLockedUpright, let bearing = state.bearing {
            var off = (map.cameraState.bearing - bearing).truncatingRemainder(dividingBy: 360)
            if off > 180 { off -= 360 }
            if off < -180 { off += 360 }
            // Wider to leave than to enter, so it can't flicker at the edge.
            upright = abs(off) <= (lastUpright == true ? 30 : 20)
        }
        // Two arrows share the spot, one turned on the map and one fixed to the screen, and
        // only their opacity changes. Flipping one layer's alignment at runtime is a layout
        // change, and now and then it left the arrow not drawn at all.
        if upright != lastUpright {
            lastUpright = upright
            Self.attempt { try map.setLayerProperties(for: Self.symbolID, properties: ["icon-opacity": upright ? 0 : 1]) }
            Self.attempt { try map.setLayerProperties(for: Self.uprightID, properties: ["icon-opacity": upright ? 1 : 0]) }
        }
        if !upright {
            Self.attempt { try map.setLayerProperties(for: Self.symbolID, properties: ["icon-rotate": state.bearing ?? 0]) }
        }
        Self.attempt { try map.setLayerProperties(for: Self.layerID, properties: [
            "location": [state.coordinate.latitude, state.coordinate.longitude, 0],
            "bearing": state.bearing ?? 0,
            "accuracy-radius": MapboxPuckState.shownAccuracy(state.accuracyMetres),
        ]) }
    }

    private func rebuild(_ map: MapboxMap, state: MapboxPuckState, kind: MapboxPuckState.Kind) {
        lastKind = kind
        let spread = state.coneSpread
        lastSpread = spread
        lastUpright = nil
        if map.layerExists(withId: Self.layerID) { Self.attempt { try map.removeLayer(withId: Self.layerID) } }
        let images: [(String, UIImage?)] = [
            ("waypoint-puck-dot", MapboxPuckImages.dot),
            ("waypoint-puck-bearing", kind == .navigation ? MapboxPuckImages.navigationBearing(spread: spread)
                                                     : MapboxPuckImages.browsingBearing(spread: spread)),
        ]
        for (id, image) in images {
            guard let image else { continue }
            Self.attempt { try map.addImage(image, id: id) }
        }
        var layer = LocationIndicatorLayer(id: Self.layerID)
        layer.perspectiveCompensation = .constant(1)
        layer.imagePitchDisplacement = .constant(0)
        layer.accuracyRadiusColor = .constant(StyleColor(UIColor.systemBlue.withAlphaComponent(0.14)))
        layer.accuracyRadiusBorderColor = .constant(StyleColor(UIColor.systemBlue.withAlphaComponent(0.22)))
        layer.slot = .top
        Self.attempt { try map.addLayer(layer) }
        if map.layerExists(withId: Self.symbolID) { Self.attempt { try map.removeLayer(withId: Self.symbolID) } }
        if map.layerExists(withId: Self.uprightID) { Self.attempt { try map.removeLayer(withId: Self.uprightID) } }
        if !map.sourceExists(withId: Self.sourceID) {
            var source = GeoJSONSource(id: Self.sourceID)
            source.data = .feature(Feature(geometry: .point(Point(state.coordinate))))
            Self.attempt { try map.addSource(source) }
        }
        var symbol = SymbolLayer(id: Self.symbolID, source: Self.sourceID)
        symbol.iconImage = .constant(.name(kind == .dot ? "waypoint-puck-dot" : "waypoint-puck-bearing"))
        symbol.iconPitchAlignment = .constant(.viewport)
        symbol.iconRotationAlignment = .constant(.map)
        symbol.iconOcclusionOpacity = .constant(1)
        symbol.iconAllowOverlap = .constant(true)
        symbol.iconIgnorePlacement = .constant(true)
        symbol.slot = .top
        Self.attempt { try map.addLayer(symbol) }
        var upright = SymbolLayer(id: Self.uprightID, source: Self.sourceID)
        upright.iconImage = symbol.iconImage
        upright.iconPitchAlignment = .constant(.viewport)
        upright.iconRotationAlignment = .constant(.viewport)
        upright.iconOcclusionOpacity = .constant(1)
        upright.iconAllowOverlap = .constant(true)
        upright.iconIgnorePlacement = .constant(true)
        upright.iconOpacity = .constant(0)
        upright.slot = .top
        Self.attempt { try map.addLayer(upright) }
    }
}

/// Decides whether a Mapbox loading error means the satellite imagery is gone.
///
/// The SDK only gives the error as free text plus a source id, so this is a string match, kept in
/// one place so it can be tested. Rate-limit responses ("429") count, but only as a standalone
/// status: a tile path like `/14/4290/6105` must not trip it, or one stray vector-tile miss would
/// flip the whole map out of satellite.
enum MapboxImageryError {
    static func indicatesLostImagery(sourceId: String?, message: String) -> Bool {
        let text = (sourceId ?? "") + " " + message
        if text.localizedCaseInsensitiveContains("satellite") || text.localizedCaseInsensitiveContains("raster") { return true }
        return text.range(of: #"(?<![\d/.])429(?![\d/])"#, options: .regularExpression) != nil
    }
}

/// How fast the map and the glide driver ask the display to run, and how much 3D detail the
/// map carries.
///
/// Profiled on a drive, the app's own code is a percent or two of the main thread; the rest is
/// the map engine drawing frames. So what the phone spends, and how warm it gets, comes down to
/// how many frames are asked for and how much is in each one.
///
/// 120 Hz is for a finger on the glass, where it can be felt. Following a drive the map moves
/// a few points a frame for an hour at a stretch, and 60 looks the same for half the work. A
/// phone that is warming up gets 60 everywhere, and a hot one 30 while following. Everything
/// animated is driven by elapsed time, so a slower rate covers the same ground per second.
enum MapboxFrameRate {
    /// With a car screen connected the app draws two maps, and Mapbox draws both on the main
    /// thread. Measured on an iPhone Duo with Apple's CarPlay Simulator on 2026-11-15: 17% of
    /// a core with the car map alone, 50 to 70% with the phone's map up as well, climbing as
    /// the map got busier, and four fifths of the main thread's time inside `MTKView draw`.
    /// At a full core the main thread has no time left for anything else, which is the "slow,
    /// then frozen" car screen and the watchdog kills. 30 a second each halves the drawing; a
    /// map that follows a car reads the same at 30 as at 60.
    static let withCarScreen: Float = 30

    static func preferred(lowPowerMode: Bool, thermalState: ProcessInfo.ThermalState, following: Bool = false,
                          carScreen: Bool = false) -> Float {
        let alone: Float
        switch thermalState {
        case .serious, .critical: alone = following ? 30 : 60
        case .fair: alone = 60
        case .nominal: alone = lowPowerMode || following ? 60 : 120
        @unknown default: alone = 60
        }
        guard carScreen else { return alone }
        // A hot phone with a car connected gives up more still.
        return thermalState == .serious || thermalState == .critical ? 20 : min(alone, withCarScreen)
    }

    @MainActor
    static func current(following: Bool) -> Float {
        preferred(lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                  thermalState: ProcessInfo.processInfo.thermalState, following: following,
                  carScreen: CarScreen.shared.isDrawingOnCar)
    }

    /// Window and door textures on buildings and the drawn landmark icons are the dearest
    /// things on the map and the first to go when the phone needs the room.
    static func showsFineDetail(lowPowerMode: Bool, thermalState: ProcessInfo.ThermalState) -> Bool {
        !lowPowerMode && thermalState == .nominal
    }
}

/// Moves the camera and the puck every display frame along the predicted path.
///
/// Fixes arrive about once a second, and an ease per fix always ends before the next one starts,
/// so the map stalled for a beat each second. Here the position is extrapolated at the velocity
/// the last two fixes imply, and each fix only nudges the shown position toward the prediction —
/// the way Apple Maps' dot rides along with the car rather than hopping between fixes.
@MainActor
final class MapboxGlideDriver: NSObject {
    var followsCamera = true { didSet { applied = nil; link?.preferredFrameRateRange = frameRateRange; wake() } }
    var courseUp = false { didSet { wake() } }
    /// Seconds for a zoom change to settle. Longer on the car's map, where the zoom follows
    /// speed and a quick change reads as the map lurching.
    var zoomSettleSeconds = 0.4
    /// Holds the dot on the road it is following. The dot eases toward its predicted place
    /// in a straight line, which lags a few metres and cuts across the inside of a bend or a
    /// roundabout; with this on, it is put back on the path after each step.
    var keepsToPath = false
    /// Degrees a second the map may turn. Unlimited on the phone; on the car's map a cap
    /// makes a roundabout one even sweep, where an uncapped ease swung fast and then crept.
    var maximumTurnRate = Double.infinity
    private var link: CADisplayLink?
    /// How long nothing visible has moved. Past `idleSecondsBeforePause` the link pauses, so a
    /// parked phone isn't redrawing the map; any new input wakes it. Counted in time, not
    /// frames: thirty frames is a quarter second on a 120 Hz screen and half a second on a
    /// 60 Hz one, and the two kinds of phone should rest after the same wait.
    private var stillSeconds = 0.0
    nonisolated static let idleSecondsBeforePause = 0.25
    private var observers: [NSObjectProtocol] = []
    private var map: MapboxMap?
    private var feed: MapboxPuckFeed?

    private var fix: MapboxPuckState?
    private var predictor = NavigationMotionPredictor()

    private var target: CameraOptions?
    private var offset = (lat: 0.0, lon: 0.0)     // camera centre relative to the puck

    private var shownLat = 0.0, shownLon = 0.0
    private var zoom = 0.0, bearing = 0.0, pitch = 0.0
    private var padding = UIEdgeInsets.zero
    private var recenterOrigin: CLLocationCoordinate2D?
    private var recenterTime = 0.0
    private var puckBearing = 0.0
    private struct AppliedCamera: Equatable {
        var lat, lon, zoom, bearing, pitch: Double
        var padding: UIEdgeInsets
    }
    /// The camera last handed to the map, so an unchanged one isn't sent again.
    private var applied: AppliedCamera?
    private var lastTick = 0.0
    private var primed = false
    private var measuredPath: MeasuredPath?
    private var fixS = 0.0, shownS = 0.0
    /// Set while the zoom has a long way to go; held until it lands.
    private var settlesZoomFast = false
    private var turnsFast = false
    private var motion = RouteDotMotion()
    private var blendFrom: CLLocationCoordinate2D?
    private var blendStart = 0.0

    func start(map: MapboxMap, feed: MapboxPuckFeed, fix: MapboxPuckState?, screen: UIScreen? = nil) {
        stop()
        self.map = map
        self.feed = feed
        followsCamera = true
        let camera = map.cameraState
        zoom = camera.zoom; bearing = camera.bearing; pitch = camera.pitch
        padding = camera.padding
        recenterOrigin = camera.center
        recenterTime = CACurrentMediaTime()
        primed = false
        if let fix { setFix(fix) }
        lastTick = CACurrentMediaTime()
        // On the screen the map is on. A plain display link follows the phone's screen: for the
        // car's map that is a different clock from the one drawing the map, and one that may
        // slow or stop with the phone locked in a pocket.
        let link = screen?.displayLink(withTarget: self, selector: #selector(tick(_:)))
            ?? CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = frameRateRange
        // Started while off the screen (a trip begun on the phone with the car's Dashboard
        // showing): it waits paused until the map shows.
        link.isPaused = isSuspended
        link.add(to: .main, forMode: .common)
        self.link = link
        observeThrottling()
    }

    private var frameRateRange: CAFrameRateRange {
        let preferred = MapboxFrameRate.current(following: followsCamera)
        // The ceiling comes down with the preferred rate when a car screen is connected; left
        // at 120 the system is free to run the link faster than was asked.
        return CAFrameRateRange(minimum: min(30, preferred), maximum: CarScreen.shared.isDrawingOnCar ? preferred : 120,
                                preferred: preferred)
    }

    /// Drops the glide to 60 Hz when Low Power Mode comes on or the phone heats up mid-drive,
    /// and goes back to 120 when it clears, without restarting the driver.
    private func observeThrottling() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification,
                                          CarScreen.didChange]
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { self.link?.preferredFrameRateRange = self.frameRateRange } }
            }
        }
    }

    /// Resumes a paused link; called whenever a fix, camera target or mode arrives.
    /// Held paused while the map is off the screen (the car showing its Dashboard): fixes still
    /// arrive and are kept, but nothing is drawn until it shows again.
    var isSuspended = false {
        didSet {
            guard isSuspended != oldValue else { return }
            if isSuspended { link?.isPaused = true } else { wake() }
        }
    }

    private func wake() {
        stillSeconds = 0
        guard !isSuspended, let link, link.isPaused else { return }
        lastTick = CACurrentMediaTime()
        link.isPaused = false
    }

    /// True when the dot should stay put: not moving, and the new fix is within GPS wander.
    nonisolated static func holdsStill(speed: Double, metresOff: Double) -> Bool {
        speed >= 0 && speed < 0.5 && metresOff < 3
    }

    nonisolated static func metres(fromLat a: Double, lon b: Double, toLat c: Double, lon d: Double) -> Double {
        let dLat = (c - a) * 111_320
        let dLon = (d - b) * 111_320 * cos(a * .pi / 180)
        return (dLat * dLat + dLon * dLon).squareRoot()
    }

    /// True when a frame's change is too small to see: well under a millimetre and a tenth of a degree.
    nonisolated static func isStill(moved degrees: Double, turned: Double) -> Bool {
        degrees < 1e-8 && turned < 0.1
    }

    func stop() {
        stillSeconds = 0
        link?.invalidate()
        link = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        map = nil
        feed = nil
        target = nil
        fix = nil
        predictor = NavigationMotionPredictor()
        offset = (0, 0)
        recenterOrigin = nil
        primed = false
    }

    func setFix(_ state: MapboxPuckState?) {
        wake()
        guard let state else {
            fix = nil
            predictor = NavigationMotionPredictor()
            primed = false
            feed?.push(nil)
            return
        }
        // Where the dot is drawn now, before anything below moves it: a jump or a new road is
        // glided to from here.
        let hadDot = primed
        let previous = CLLocationCoordinate2D(latitude: shownLat, longitude: shownLon)
        if predictor.ingest(state) { primed = false }
        guard let accepted = predictor.fix else { return }
        fix = accepted
        let wasPrimed = primed
        if !primed {
            shownLat = state.coordinate.latitude
            shownLon = state.coordinate.longitude
            puckBearing = state.bearing ?? puckBearing
            primed = true
        }
        guard keepsToPath else { return }
        // Measure the road ahead once per fix, and find the fix and the dot on it. The dot is
        // looked for near the fix, so it cannot be matched to the far side of a roundabout.
        guard let path = MeasuredPath(accepted.predictionPath), let onPath = path.project(accepted.coordinate), onPath.off < 40 else {
            measuredPath = nil
            blendFrom = nil
            return
        }
        measuredPath = path
        fixS = onPath.distance
        let stopped = accepted.speed < 0.5
        if wasPrimed, let dot = path.project(previous, near: fixS, window: 120), dot.off < 8,
           // Well ahead of a car that turns out to be stopped (it coasted on through a tunnel):
           // start again from the car and glide back, which takes half a second.
           !(stopped && dot.distance - fixS > max(15, 1.5 * accepted.accuracyMetres)) {
            // Already on this road: carry on from where the dot is, at the speed it had.
            shownS = dot.distance
        } else {
            // Not on it (first fix, back on the route, a new route, a jump): start at the fix
            // and glide across from where the dot was drawn. Too far to glide, appear there.
            shownS = fixS
            motion.rate = max(accepted.speed, 0)
            if hadDot, MeasuredPath.metres(previous, accepted.coordinate) < 400 {
                blendFrom = previous
                blendStart = CACurrentMediaTime()
            } else {
                blendFrom = nil
            }
        }
        motion.shownS = shownS
    }

    /// Takes the camera back after something else moved it (the whole-route view), easing
    /// from where it is now instead of jumping to where it last was.
    func resumeFollowing() {
        guard let map else { return }
        let camera = map.cameraState
        zoom = camera.zoom; bearing = camera.bearing; pitch = camera.pitch
        padding = camera.padding
        recenterOrigin = camera.center
        recenterTime = CACurrentMediaTime()
        settlesZoomFast = true
        turnsFast = true
        followsCamera = true
    }

    func setTarget(_ options: CameraOptions, fix state: MapboxPuckState?) {
        wake()
        applied = nil
        target = options
        guard let center = options.center, let anchor = state?.coordinate ?? fix?.coordinate else { return }
        offset = (center.latitude - anchor.latitude, center.longitude - anchor.longitude)
    }

    @objc private func tick(_ link: CADisplayLink) {
        // Nothing to draw yet: idle until a fix wakes the link.
        guard let map, let fix, primed else { idle(link); return }
        // Everything is worked out for the moment this frame reaches the screen, not the moment
        // this callback happened to run. Callbacks land a few milliseconds early or late, more
        // so at 60 Hz on a 120 Hz screen, and sampling the position at that uneven time showed
        // as a faint shimmer in an otherwise steady glide.
        let now = link.targetTimestamp
        let dt = min(max(now - lastTick, 0.001), 0.1)
        lastTick = now

        let presentationTime = Date().addingTimeInterval(min(max(now - CACurrentMediaTime(), 0), 0.05))
        guard let predicted = predictor.coordinate(at: presentationTime) else { idle(link); return }
        let predictedBearing = predictor.bearing(at: presentationTime)
        var predictedLat = predicted.latitude
        var predictedLon = predicted.longitude
        // Stopped (a red light, a car park): GPS still wanders a metre or two a second, and
        // chasing it kept the whole 3D map redrawing for a dot that isn't going anywhere.
        // Hold still until the fix has really moved.
        if Self.holdsStill(speed: fix.speed,
                           metresOff: Self.metres(fromLat: shownLat, lon: shownLon, toLat: predictedLat, lon: predictedLon)) {
            predictedLat = shownLat
            predictedLon = shownLon
        }
        let follow = 1 - exp(-dt / 0.18)
        let before = (lat: shownLat, lon: shownLon, zoom: zoom, pitch: pitch, bearing: bearing,
                      puck: puckBearing, padding: padding)
        var pathBearing: Double?
        if keepsToPath, let path = measuredPath {
            // Along the road, by distance. Never backward: when a fix lands behind where the
            // dot has got to, the dot slows to let the car catch up; it does not reverse.
            let speed = max(fix.speed, 0)
            let age = max(presentationTime.timeIntervalSince(fix.timestamp), 0)
            motion.step(fixS: fixS, speed: speed, age: age, accuracy: fix.accuracyMetres, dt: dt, length: path.length)
            shownS = motion.shownS
            var point = path.point(at: shownS)
            // Joining the path from somewhere else (back on the route, a new route, a jump):
            // glide over, do not appear there.
            if let from = blendFrom {
                let t = min(1, max(0, (now - blendStart) / 0.5))
                let eased = t * t * (3 - 2 * t)
                point = CLLocationCoordinate2D(latitude: from.latitude + (point.latitude - from.latitude) * eased,
                                               longitude: from.longitude + (point.longitude - from.longitude) * eased)
                if t >= 1 { blendFrom = nil }
            }
            shownLat = point.latitude
            shownLon = point.longitude
            // Crawling or stopped: straight ahead along the road, so a trip started at a
            // standstill faces the way it is about to go.
            let ahead = speed >= 1.5 ? min(max(speed * 1.2, 12), 35) : 12
            pathBearing = path.bearing(from: shownS - (speed >= 1.5 ? 0.3 * ahead : 0), to: shownS + ahead) ?? bearing
        } else {
            shownLat += (predictedLat - shownLat) * follow
            shownLon += (predictedLon - shownLon) * follow
        }

        if let target {
            let settle = 1 - exp(-dt / 0.4)
            if let p = target.padding {
                padding.top += (p.top - padding.top) * settle
                padding.bottom += (p.bottom - padding.bottom) * settle
                padding.left += (p.left - padding.left) * settle
                padding.right += (p.right - padding.right) * settle
            }
            // A big change (back from the whole-route view) settles quickly whatever the
            // setting; the slow settle is for the small changes that come with speed.
            if let z = target.zoom {
                if abs(z - zoom) > 1.2 { settlesZoomFast = true }
                if abs(z - zoom) < 0.05 { settlesZoomFast = false }
                let seconds = settlesZoomFast ? min(zoomSettleSeconds, 0.5) : zoomSettleSeconds
                zoom += (z - zoom) * (1 - exp(-dt / seconds))
            }
            if let p = target.pitch { pitch += (p - pitch) * settle }
            // Hold the route camera's commanded bearing until motion prediction has enough
            // signal to provide a stable course. Without this fallback, a fresh/slow GPS fix
            // could leave the map facing north while navigation was meant to be heading-up.
            if let b = courseUp ? (pathBearing ?? predictor.cameraBearing(at: presentationTime) ?? predictedBearing ?? target.bearing) : target.bearing {
                if maximumTurnRate.isFinite {
                    let delta = (b - bearing).remainder(dividingBy: 360)
                    // Coming back from the whole-route view the map may be facing anywhere:
                    // turn quickly until it is nearly round, then go back to the even sweep.
                    if abs(delta) < 5 { turnsFast = false }
                    let cap = turnsFast ? 180 : maximumTurnRate
                    let step = min(max(delta * settle, -cap * dt), cap * dt)
                    bearing = (bearing + step + 360).truncatingRemainder(dividingBy: 360)
                } else {
                    bearing = Self.turn(from: bearing, to: b, fraction: settle)
                }
            }
        }
        if courseUp, followsCamera, target != nil, fix.isNavigating {
            // Heading-up: the map turns, the arrow doesn't. Drawn at exactly the camera's
            // bearing it points straight up the screen; on its own, faster ease it led the map
            // through every bend and sat crooked whenever the two disagreed.
            puckBearing = bearing
        } else if let b = predictedBearing {
            puckBearing = Self.turn(from: puckBearing, to: b, fraction: 1 - exp(-dt / 0.25))
        }

        var center = CLLocationCoordinate2D(latitude: shownLat + offset.lat, longitude: shownLon + offset.lon)
        if let origin = recenterOrigin {
            let t = min(1, max(0, (now - recenterTime) / 0.7))
            let eased = t * t * (3 - 2 * t)
            center = CLLocationCoordinate2D(latitude: origin.latitude + (center.latitude - origin.latitude) * eased,
                                            longitude: origin.longitude + (center.longitude - origin.longitude) * eased)
            if t >= 1 { recenterOrigin = nil }
        }
        if followsCamera {
            // Only when it differs from the last one sent. A fix wakes this loop for half a
            // second even when nothing moved, and re-sending the same camera made the map
            // redraw an unchanged scene on every one of those frames.
            let camera = AppliedCamera(lat: center.latitude, lon: center.longitude, zoom: zoom, bearing: bearing,
                                       pitch: pitch, padding: padding)
            if camera != applied {
                applied = camera
                map.setCamera(to: CameraOptions(center: center, padding: padding, zoom: zoom, bearing: bearing, pitch: pitch))
            }
        } else {
            applied = nil
        }

        var shown = fix
        shown.coordinate = CLLocationCoordinate2D(latitude: shownLat, longitude: shownLon)
        shown.bearing = fix.bearing == nil ? nil : puckBearing
        feed?.push(shown)

        let paddingMoved = abs(padding.top - before.padding.top) + abs(padding.bottom - before.padding.bottom)
            + abs(padding.left - before.padding.left) + abs(padding.right - before.padding.right)
        let moved = abs(shownLat - before.lat) + abs(shownLon - before.lon)
        let turned = abs(bearing - before.bearing) + abs(puckBearing - before.puck)
            + abs(zoom - before.zoom) + abs(pitch - before.pitch) + paddingMoved
        if recenterOrigin == nil, Self.isStill(moved: moved, turned: turned) {
            idle(link)
        } else {
            stillSeconds = 0
        }
    }

    private func idle(_ link: CADisplayLink) {
        stillSeconds += min(max(link.targetTimestamp - link.timestamp, 1.0 / 120), 0.1)
        if stillSeconds >= Self.idleSecondsBeforePause { link.isPaused = true }
    }

    private static func turn(from: Double, to: Double, fraction: Double) -> Double {
        var delta = (to - from).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta -= 360 } else if delta < -180 { delta += 360 }
        let result = (from + delta * fraction).truncatingRemainder(dividingBy: 360)
        return result < 0 ? result + 360 : result
    }
}



// MARK: - Traffic

/// Live congestion drawn over the roads, the way Apple Maps does it: orange for slow, red for
/// stop-and-go, dark red for jammed, over a dark casing so it reads on any road colour.
/// Free-flowing roads are left alone, which is what makes the bad ones stand out.
///
/// Added to the style by hand rather than as declarative map content: declared as content the
/// source was torn down and re-requested on every view update (the tile requests kept coming
/// back cancelled) and nothing ever drew.
enum MapboxTrafficLayers {
    static let sourceID = "waypoint-traffic"
    static let casingID = "waypoint-traffic-casing"
    static let lineID = "waypoint-traffic-lines"

    /// One layer per level with a plain colour. A single layer colouring by a `match`
    /// expression drew every congested stretch in the fallback colour on the simulator, so the
    /// levels are kept apart where nothing can go wrong.
    static let levels: [(name: String, color: UIColor)] = [
        ("moderate", UIColor(red: 1.0, green: 0.84, blue: 0.0, alpha: 1)),   // yellow: slow
        ("heavy", UIColor(red: 0.95, green: 0.15, blue: 0.15, alpha: 1)),   // red: heavy
        ("severe", UIColor(red: 0.50, green: 0.02, blue: 0.06, alpha: 1)),  // dark red: jammed
    ]

    static func sync(on map: MapboxMap, enabled: Bool) {
        do {
            let layerIDs = levels.map { "\(lineID)-\($0.name)" } + [casingID, lineID]
            guard enabled else {
                for id in layerIDs where map.layerExists(withId: id) { try map.removeLayer(withId: id) }
                if map.sourceExists(withId: sourceID) { try map.removeSource(withId: sourceID) }
                return
            }
            if !map.sourceExists(withId: sourceID) {
                var source = VectorSource(id: sourceID)
                source.url = "mapbox://mapbox.mapbox-traffic-v1"
                try map.addSource(source)
            }
            for level in levels {
                let id = "\(lineID)-\(level.name)"
                guard !map.layerExists(withId: id) else { continue }
                var line = LineLayer(id: id, source: sourceID)
                line.sourceLayer = "traffic"
                line.slot = .middle
                line.filter = Exp(.eq) { Exp(.get) { "congestion" }; level.name }
                line.lineCap = .constant(.round)
                line.lineJoin = .constant(.round)
                line.lineOpacity = .constant(0.95)
                line.lineWidth = .expression(Exp(.interpolate) {
                    Exp(.linear); Exp(.zoom)
                    9; 1.5
                    13; 3
                    16; 6
                    19; 11
                })
                // The dark edge Apple draws around its traffic so it reads on any road colour.
                line.lineBorderWidth = .constant(1.5)
                line.lineBorderColor = .constant(StyleColor(UIColor(white: 0.05, alpha: 0.8)))
                line.lineColor = .constant(StyleColor(level.color))
                // Standard's 3D lighting shades every layer; at dusk and night that turned
                // the orange and red to near-black. Full emissive strength keeps the colours
                // as drawn, which is how Standard's own road labels stay readable at night.
                line.lineEmissiveStrength = .constant(1)
                try map.addLayer(line)
            }
        } catch {
            Logger.mapStyle.error("Traffic layers failed: \(error.localizedDescription)")
        }
    }
}

/// The street search turning off (nothing read may report any more) and the screen asking for
/// a fresh read of the base map's labels. Its own modifier: the map's body is at the limit of
/// what the compiler will type-check.
private struct MapboxBaseMapReadTriggers: ViewModifier {
    let off: Bool
    let request: Int
    let reset: () -> Void
    let reread: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: off) { _, off in if off { reset() } }
            .onChange(of: request) { reread() }
    }
}

/// When the camera counts as settled. The map only goes idle when nothing on it moves, and at
/// street zoom a fading label or the dot's pulse can keep it from ever going idle, which left
/// the street search on the last block and drawing shops Mapbox already named. So a camera
/// that hasn't moved for `settleDelay` is settled too. The base map's labels are read again as
/// late tiles draw (`lateTileDelays` after that), and every `maxGap` while the camera keeps
/// moving (a follow camera never stops). One timer, pushed back, whatever the camera does.
@MainActor
final class MapboxBaseMapPlaceReads {
    static let settleDelay: TimeInterval = 0.35
    static let lateTileDelays: [TimeInterval] = [1.5, 5, 12]
    static let maxGap: TimeInterval = 2

    /// The street search's own cut-off (`StreetPlacesViewModel.maxCameraDistance`), worked out the
    /// same way the screen works out the camera distance, so the two can't disagree.
    nonisolated static func covers(zoom: Double, latitude: Double, height: Double) -> Bool {
        MapboxCameraBridge.distance(zoom: zoom, latitude: latitude, height: height) <= StreetPlacesViewModel.maxCameraDistance
    }

    private let clock: MapboxSettleClock
    private var lateTilesLeft: [TimeInterval] = []
    private var lastRead = Date.distantPast
    private var settledSinceMove = true
    /// The timer settled the camera and the map hasn't gone idle since.
    private var settledByTimer = false
    private var settled: (@MainActor () -> Void)?
    private var readPlaces: (@MainActor () -> Void)?
    private var generation = 0

    init(clock: MapboxSettleClock = MapboxRunLoopSettleClock()) {
        self.clock = clock
    }

    /// A new read; any still in flight are stale from now on.
    func begin(now: Date = Date()) -> Int {
        generation += 1
        lastRead = now
        return generation
    }

    func isCurrent(_ token: Int) -> Bool { token == generation }

    /// The style was replaced or the street search turned off: nothing pending or in flight
    /// may report.
    func reset() {
        generation += 1
        clock.cancel()
        lateTilesLeft = []
        settled = nil
        readPlaces = nil
    }

    /// The map went idle. True when the timer had already settled this camera, so the caller
    /// need only re-read the map, not report the camera again. The late-tile reads follow.
    @discardableResult
    func settledByIdle(readPlaces: @escaping @MainActor () -> Void) -> Bool {
        let already = settledByTimer
        settledByTimer = false
        settledSinceMove = true
        self.readPlaces = readPlaces
        lateTilesLeft = Self.lateTileDelays
        scheduleLateTiles()
        return already
    }

    func cameraChanged(now: Date = Date(), settled: @escaping @MainActor () -> Void,
                       readPlaces: @escaping @MainActor () -> Void) {
        self.settled = settled
        self.readPlaces = readPlaces
        settledSinceMove = false
        settledByTimer = false
        lateTilesLeft = []
        if now.timeIntervalSince(lastRead) >= Self.maxGap {
            lastRead = now
            readPlaces()
        }
        clock.set(after: Self.settleDelay) { [weak self] in self?.settle() }
    }

    private func settle() {
        if !settledSinceMove {
            settledSinceMove = true
            settledByTimer = true
            settled?()
        }
        lateTilesLeft = Self.lateTileDelays
        scheduleLateTiles()
    }

    private func scheduleLateTiles() {
        guard !lateTilesLeft.isEmpty else { clock.cancel(); return }
        let delay = lateTilesLeft.removeFirst()
        clock.set(after: delay) { [weak self] in
            self?.readPlaces?()
            self?.scheduleLateTiles()
        }
    }
}

/// One pending deadline, moved rather than replaced: a pinch reports the camera every frame.
@MainActor
protocol MapboxSettleClock: AnyObject {
    func set(after delay: TimeInterval, _ fire: @escaping @MainActor () -> Void)
    func cancel()
}

@MainActor
final class MapboxRunLoopSettleClock: MapboxSettleClock {
    private var timer: Timer?
    private var action: (@MainActor () -> Void)?

    func set(after delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) {
        action = fire
        if let timer, timer.isValid {
            timer.fireDate = Date(timeIntervalSinceNow: delay)
            return
        }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                let action = self.action
                self.action = nil
                action?()
            }
        }
        // `.common`, so it still fires while a sheet's list is being scrolled.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        action = nil
    }
}

/// Decides when a turning camera is worth telling the screen about: every couple of degrees,
/// and once more when it comes to rest on north.
@MainActor
final class MapboxCameraReports {
    private var reportedBearing = Double.nan

    func shouldReport(bearing: Double) -> Bool {
        let north = abs(bearing.remainder(dividingBy: 360)) < 0.5
        let wasNorth = abs(reportedBearing.remainder(dividingBy: 360)) < 0.5
        guard !(abs(bearing - reportedBearing) < 2) || (north && !wasNorth) else { return false }
        reportedBearing = bearing
        return true
    }
}
