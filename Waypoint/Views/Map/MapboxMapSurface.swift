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
    /// Everything on screen, corner to corner. Not centred on the camera target: tilted, the
    /// view reaches much farther ahead than behind, which `region` (centred) can't say.
    var visibleBounds: OfflineMapBounds? = nil
    /// Mapbox's own zoom level.
    var zoom: Double = 0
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

/// The cone images, drawn once for each kind and step and kept. There are at most 22 (two kinds,
/// eleven steps of 5° from 20 to 70), and a step the compass comes back to costs nothing.
@MainActor
enum MapboxPuckBearingImages {
    private static var cache: [String: UIImage] = [:]
    /// Tests: how many images have been drawn.
    private(set) static var rendered = 0

    static func image(kind: MapboxPuckState.Kind, spread: Double) -> UIImage? {
        let key = "\(kind == .navigation ? "navigation" : "browsing")-\(Int(spread))"
        if let cached = cache[key] { return cached }
        let drawn = kind == .navigation ? MapboxPuckImages.navigationBearing(spread: spread)
                                        : MapboxPuckImages.browsingBearing(spread: spread)
        rendered += 1
        if let drawn { cache[key] = drawn }
        return drawn
    }
}

struct MapboxMapSurface<Content: MapboxMaps.MapContent>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var appliedInitialCamera = false
    /// Not view state: a change to it draws nothing.
    @State private var loadWatch = MapLoadWatch()
    /// Bumped when "loaded" is overdue, to set the map up without it.
    @State private var loadRescue = 0
    /// What the map's viewport is bound to: nil (the starting camera) until the map has taken
    /// that camera, then `.idle` for good. See `mapViewport`. This lives exactly as long as the
    /// Mapbox view does only because nothing in this view puts `Map` behind a condition or an
    /// `.id`; if something ever does, reset this to nil with it, or the new map opens with no
    /// starting camera.
    @State private var viewport: Viewport?
    @State private var puckFeed = MapboxPuckFeed()
    @State private var glideDriver = MapboxGlideDriver()
    /// The flight in the air, to stop it. A plain holder: nothing is drawn from it.
    @State private var flying = Flying()
    private final class Flying { var animation: MapboxMaps.Cancelable? }
    /// Between `onAppear` and `onDisappear`: the glide only runs while the map is on screen
    /// (another tab showing hides it without leaving the app).
    @State private var isOnScreen = false
    @State private var cameraReports = MapboxCameraReports()
    @State private var baseMapQuery = MapboxBaseMapQuery()
    /// Bumped when Low Power Mode or the thermal state changes, to redraw with the new budget.
    @State private var powerStateTick = 0
    /// Set by a pan or pinch, cleared by the next commanded position: a fitted route is only
    /// refitted to a new card width while the user hasn't moved the map off it.
    @State private var movedSinceFit = false
    let position: MapCameraPosition
    /// Bumped with every route fit (`MapViewModel.fitRevision`), so a fit to the same framing
    /// as before still applies, and counts as being back on the framing after a pan.
    var fitRevision = 0
    /// Bumped once the sheet has settled after a rotation or fold: the route is framed again
    /// for the new layout, unless the map has been moved off the framing.
    var layoutRefitRevision = 0
    /// A rotation's refit is owed and will come once the sheet settles.
    var layoutFitOwed = false
    let flight: MapCameraFlight?
    let mode: MapMode
    /// The map's light, chosen separately from the phone's appearance.
    var look: MapLook = .auto
    let bottomCoverage: CGFloat
    /// See `NavigationCameraLayout.bottomLimit`.
    var navigationBottomLimit = NavigationCameraLayout.bottomLimit
    /// How long a camera move takes. Follow updates arrive about once a second, so the move is
    /// as long as the gap between them: chained linear segments read as one continuous glide.
    var cameraEaseDuration: Double = 0.4
    /// Where the dot is and which way it faces, read when it is needed rather than handed in.
    /// The heading changes many times a second; passed as a value, the screen building this
    /// view had to read it in its own `body`, which re-ran that whole screen on every compass
    /// sample. The change itself is followed by `ObservedChange` below.
    var puckSource: () -> MapboxPuckState? = { nil }
    /// A trip is being followed with the dot on the map (the credits move for it).
    var puckIsNavigating = false
    /// The most frames a second worth drawing while the map is mostly hidden: under the
    /// full-screen search page (behind its blur) or a sheet pulled to the top. Mapbox draws on
    /// the main thread, so a map redrawing at 120Hz underneath took frame time from the list
    /// being scrolled over it. nil when the map is in view.
    var frameRateCap: Float?
    /// The driving route of the trip in progress, cut at the dot every frame.
    var liveRoute: MapboxLiveRoute?
    /// The camera pins, read in a view of their own as the dot is: they change with the route and
    /// the area, and nothing else here should be rebuilt for them.
    var cameraPins: () -> CameraPinsContent = { CameraPinsContent() }
    /// The Transit map's lines and stops, read the same way.
    var transit: () -> TransitMapContent = { TransitMapContent() }
    /// The transit trip or itinerary drawn on the map (`MapboxTransitRouteLayers`).
    var transitRoute: () -> TransitRouteContent = { TransitRouteContent() }
    /// The buses on the ride under way, where they last reported (`MapboxLiveBusLayers`).
    var liveBuses: () -> LiveBusContent = { LiveBusContent() }
    /// The live traffic cameras (`MapboxLiveCameraLayers`).
    var liveCameras: () -> LiveCameraMarks = { LiveCameraMarks() }
    var onSelectLiveCamera: (String) -> Void = { _ in }
    /// A count of them was tapped: where it is, and how far the camera comes in for it to open up.
    var onOpenLiveCameraCount: (CLLocationCoordinate2D, Double) -> Void = { _, _ in }
    /// Neighbourhood names off: the map gives them the room before a station's lines.
    var hidesPlaceLabels = false
    /// Indoor floor plans replace the extruded buildings, which would otherwise cover them. The
    /// light preset still follows the system, as Apple's venues do in dark mode.
    var flattenBuildings = false
    /// Inside an airport the roads round the terminals are Apple's plain grey, dark at night
    /// and light by day, on the airport's ground (`MapboxIndoorLayers.showsApron`).
    var airportRoads: AirportRoads? = nil
    /// A venue is drawing its own named places; the style's place labels would double them up.
    var hidesStylePlaces = false
    /// The style's own station labels off: at an airport ours name every stop (AirTrain, rail, bus)
    /// once, where the style's label sometimes printed over ours and sometimes collided away.
    var hidesStyleTransitLabels = false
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
    /// Mapbox's 3D buildings and landmarks (Settings → Map). Off leaves flat footprints.
    var shows3DBuildings = true
    /// Mapbox's own 3D trees in its parks (Settings → Map); ours come through `trees`.
    var showsStyleTrees = true
    /// Roads drawn wider, for a drive (see `MapboxWideRoadLayers`).
    var widensRoads = false
    var topCoverage: CGFloat = 0
    /// Width of a card docked down the leading edge, which a fitted route must stay clear of.
    var leadingCoverage: CGFloat = 0
    /// Whether a framed route (`position.rect`) is still on show and may be framed again when
    /// the docked card or the window changes. Off once directions close, so the map doesn't
    /// fly back to a route that is no longer drawn.
    var refitsFramedRoute = false
    /// Extra room the top-right credits and scale bar step down by, so the home screen's glass
    /// search pill, chips and layers button never cover the required Mapbox attribution.
    var ornamentTopInset: CGFloat = 0
    /// How far above the bottom edge the credits ride, so they sit clear of the tab bar or the
    /// card instead of under the search chrome at the top.
    var ornamentBottomInset: CGFloat = 0
    /// How far right of the leading edge the credits start, past a card docked down that edge,
    /// so the wordmark and (i) are never underneath it.
    var ornamentLeadingInset: CGFloat = 0
    /// During a trip, the credits' height above the bottom edge when the trip bar doesn't span
    /// the window (iPhone Duo open). Nil rides them just above a full-width trip bar.
    var navigationOrnamentBottom: CGFloat? = nil
    /// During a trip, how much further in from the trailing edge the credits start, past a
    /// column of trip buttons standing on the same card (see `tripCreditsTrailingInset`).
    var navigationOrnamentTrailingInset: CGFloat = 0
    /// The trailing column of buttons the corner credits line up with: the trip buttons, or
    /// the location and map-mode pair beside a card. Its width, its margin inside the safe area,
    /// and whether it stands on iPhone Duo's status column (`MapOrnamentLayout.hasStatusColumn`)
    /// instead.
    var trailingColumnWidth: CGFloat = 60
    var trailingColumnMargin: CGFloat = MapOrnamentLayout.buttonColumnMargin
    var trailingColumnOnStatusColumn = false
    /// The screen's trailing safe-area inset (the status column's, a notch's or none), which
    /// Mapbox measures the credits' margins from. Passed in so a rotation updates them.
    var trailingSafeInset: CGFloat = 0
    /// What a column of buttons takes off the trailing side of a framed route.
    var trailingCoverage: CGFloat = 0
    /// Browsing with a card up on a wide window: the credits sit in the bottom-right corner
    /// under the trailing column (at `ornamentBottomInset`) rather than bottom left past the card.
    var browsingCreditsInCorner = false
    /// During a trip on an upright phone: the credits sit bottom left, just above the recenter
    /// button and lined up with it (`MapOrnamentLayout.tripCreditsAboveRecenter`), at
    /// `navigationOrnamentBottom`, mirroring the trip buttons on the right.
    var navigationCreditsLeading = false
    /// Satellite imagery failed to load (e.g. the account can't fetch raster tiles), so the
    /// "satellite" map is really a blank base with labels. Lets the screen say so.
    var onImageryUnavailable: () -> Void = {}
    let onCameraChange: (MapboxCameraContext) -> Void
    /// Every frame the camera moves, from inside the map's own update: only for a holder nothing
    /// observes.
    var onCameraMoved: (MapCamera) -> Void = { _ in }
    /// The map's bearing while it follows the user. `onCameraChange` only fires when the map
    /// settles, which it never does on a drive, so the compass went stale for the whole trip.
    var onBearingChange: (Double) -> Void = { _ in }
    let onGesture: () -> Void
    let onSelectPlace: (MKMapItem) -> Void
    /// A place on Mapbox's floor plan, and whether it's part of the building (`MapboxIndoorSelection.isFacility`).
    var onSelectIndoorPlace: (MKMapItem, JSONObject?) -> Void = { _, _ in }
    /// A building was tapped, at a point inside it. Its address is looked up by whoever owns
    /// selection (`SearchViewModel.selectBuilding`), so a newer tap or a dismiss outdates it.
    var onSelectBuilding: (CLLocationCoordinate2D) -> Void = { _ in }
    /// A gesture that moves the map began (not a tap: `MapboxTapSelection.movesMap`).
    var onMapMoveGesture: () -> Void = {}
    /// The venue's outline was tapped: its card, with the camera left where it is.
    var onSelectVenue: (MKMapItem) -> Void = { _ in }
    /// The venue whose outline holds a tapped building (`VenueTapTargets.venue(at:)`).
    var venueAt: (CLLocationCoordinate2D, Double) -> MKMapItem? = { _, _ in nil }
    /// A place card is up: a building tap doesn't swap it for an address.
    var hasOpenCard = false
    /// Where the search's result pins are: a near-miss on one opens nothing under it.
    var pinCoordinates: [CLLocationCoordinate2D] = []
    /// Whether a shown floor plan of ours holds the point at that zoom: a building tap there is
    /// the plan's, and opens nothing (`IndoorViewModel.planHolds`).
    var planHolds: (CLLocationCoordinate2D, Double) -> Bool = { _, _ in false }
    /// A tap nothing on the map took: it outdates a building's address still being looked up.
    var onEmptyTap: () -> Void = {}
    /// Building taps open cards; off on a trip and a route preview.
    var allowsBuildingTaps = true
    /// The map went away (the car took it, the screen closed): lookups it started are moot.
    var onTeardown: () -> Void = {}
    /// The base map's place labels on screen and the stretch of map they were read over, each
    /// time the map settles close enough for the street search, so it only adds the shops
    /// Mapbox lacks instead of naming them twice. Nil where the street search is off.
    var onBaseMapPlaces: MapboxBaseMapQuery.Report? = nil
    /// Where the camera is while it glides after the dot (no idle then), for the street search.
    var onStreetCamera: MapboxBaseMapQuery.StreetCamera? = nil
    /// The camera on every frame it moves, centre and distance (`onCameraChange` waits for the map
    /// to settle, which a camera following the dot never does). The receiver throttles.
    var onLiveCamera: (@MainActor (CLLocationCoordinate2D, Double) -> Void)? = nil
    /// The map's own height in points, whenever it changes: what its camera distances are
    /// worked out against (`MapboxCameraBridge`), safe areas included.
    var onViewportHeight: ((Double) -> Void)? = nil
    /// The map turned or tilted past what the latest read speaks for: fill-ins wait for a new one.
    var onFillInsStale: MapboxBaseMapQuery.FillInsStale? = nil
    /// An exact camera to open on in place of `position` (a debug zoom, `DebugCamera`), applied
    /// once as the map loads, where it knows its own size.
    var startingCamera: CameraOptions? = nil
    /// The small back rooms in the tiles on screen (`MapboxIndoorBackRooms`), read each time the map settles.
    var onIndoorBackRooms: (@MainActor (Set<String>) -> Void)? = nil
    /// Floors and buildings of the airport floor plans on screen, read each time the map settles.
    var onIndoorData: (([MapboxIndoorFloor], [MapboxIndoorStructure]) -> Void)? = nil
    /// A read of the indoor metadata failed: what Mapbox draws here is unknown until the next.
    var onIndoorReadFailed: (() -> Void)? = nil
    /// Points of our selected venue to ask about (see `MapboxIndoorProbe`), and where the answer
    /// goes: true when Mapbox draws a room at any of them, false when at none, nil when none of
    /// them is on screen or the query failed.
    var indoorProbe: MapboxIndoorProbe? = nil
    var onIndoorProbe: ((MapboxIndoorProbe, Bool?) -> Void)? = nil
    /// A directory row to find among Mapbox's indoor labels, and where the ones of its name go.
    var indoorPlace: MapboxIndoorPlaceQuery? = nil
    var onIndoorPlace: ((MapboxIndoorPlaceQuery, [MapboxIndoorPlaceMatch]) -> Void)? = nil
    /// The directory is open: the plan's named places are read for the floors its rows say.
    var readsIndoorLabels = false
    var onIndoorLabels: (([MapboxIndoorLabel]) -> Void)? = nil
    @MapboxMaps.MapContentBuilder var content: () -> Content

    /// All four screen corners projected onto the map. Mapbox's `coordinateBounds(for:)` uses
    /// two, which misses ground on a rotated map; a tilted map's far edge is wider than its near
    /// one, so every corner counts.
    private static func visibleBounds(_ map: MapboxMap, size: CGSize) -> OfflineMapBounds? {
        let corners = [CGPoint.zero, CGPoint(x: size.width, y: 0),
                       CGPoint(x: 0, y: size.height), CGPoint(x: size.width, y: size.height)]
        return OfflineMapBounds.visible(corners: corners.map { map.coordinate(for: $0) }, center: map.cameraState.center)
    }

    private func reportCamera(_ map: MapboxMap, size: CGSize) {
        let camera = map.cameraState
        MapCameraMemory.remember(RememberedMapCamera(center: camera.center, zoom: camera.zoom,
                                                     bearing: camera.bearing, pitch: camera.pitch))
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
                              heading: camera.bearing, pitch: camera.pitch),
            visibleBounds: Self.visibleBounds(map, size: size), zoom: camera.zoom))
    }

    /// How many place labels the driving map shows, on Standard's 1–5 scale (3 is its default).
    static var drivingPlaceDensity: Double { 2 }
    /// Explore names every place Standard has, Apple- and Google-style: its default (3) left whole
    /// blocks of shops and restaurants blank until the street search took over at zoom 17.
    /// Standard still collides and thins them itself, so nothing overlaps.
    static var explorePlaceDensity: Double { 5 }

    /// Which place labels the style draws: base-map labels read under one key don't speak for
    /// another (Driving's density 2 leaves out places Explore's 5 names).
    private var placeLabelsKey: String { "\(mode.rawValue)|\(hidesStylePlaces)|\(flattenBuildings)|\(fineDetail)" }

    private func selectIndoorPlace(_ feature: FeaturesetFeature, _ context: InteractionContext) -> Bool {
        guard let item = MapboxIndoorSelection.mapItem(for: feature.originalFeature) else { return false }
        onSelectIndoorPlace(item, feature.originalFeature.properties)
        return true
    }

    /// About 10pt of slack around a place's icon.
    static var placeTapRadius: CGFloat { 10 }

    /// The venue's own card, from its target (`VenueTapTargets`), with no card up. Inside
    /// a plan, a tap is the floor's (`IndoorPlanLayers`' unit taps).
    private func selectVenue(_ feature: FeaturesetFeature, _ context: InteractionContext, map: MapboxMap?, size: CGSize) -> Bool {
        guard MapboxTapSelection.venueOpens(hasOpenCard: hasOpenCard),
              !isNearPin(context, map: map, size: size),
              !planHolds(context.coordinate, Double(map?.cameraState.zoom ?? 0)) else { return false }
        guard let item = MapboxTapSelection.venueItem(properties: feature.properties, geometry: feature.geometry)
        else { return false }
        onSelectVenue(item)
        return true
    }

    /// Whether the tap is a near-miss on a result pin (`MapboxTapSelection.isNearPin`).
    private func isNearPin(_ context: InteractionContext, map: MapboxMap?, size: CGSize) -> Bool {
        guard let map, !pinCoordinates.isEmpty else { return false }
        return MapboxTapSelection.isNearPin(context.point, pins: pinCoordinates.map { map.point(for: $0) },
                                            visible: CGRect(origin: .zero, size: size))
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

    /// The map's style for the mode, out of `body` so its long expression is type-checked on its own.
    private var chosenStyle: MapboxMaps.MapStyle {
        if mode == .satellite { return .standardSatellite(lightPreset: lightPreset) }
        if mode == .driving {
            // Driving is about the roads — transit labels off, highways picked
            // out in gold — but not a bare one. Buildings, trees and landmarks stay
            // up, as they do on Apple's driving map: with them flattened a suburb
            // (no landmarks, no dense blocks) was grey footprints on a grey field.
            // Places thin out rather than vanish, so a gas station or the shop
            // you're turning in at is still there to steer by.
            return .standard(theme: .default,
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
                             show3dBuildings: shows3DBuildings,
                             show3dFacades: fineDetail,
                             show3dLandmarks: shows3DBuildings,
                             show3dTrees: showsStyleTrees,
                             showLandmarkIcons: fineDetail && !flattenBuildings)
        }
        // Transit takes the faded theme (Apple's muted transit base) and keeps
        // whatever light you picked — it no longer snaps to day.
        let airportRoad = airportRoads.map { StyleColor(UIColor(rgb: $0 == .night ? 0x545556 : 0x9CA2A4)) }
        return .standard(theme: mode == .transit ? .faded : .default,
                         lightPreset: lightPreset,
                         showPointOfInterestLabels: mode != .transit && !flattenBuildings && !hidesStylePlaces,
                         showTransitLabels: mode != .transit && !hidesStyleTransitLabels,
                         showPlaceLabels: !hidesPlaceLabels,
                         // Jetways are paths to the style, and a tangle round every gate.
                         showPedestrianRoads: airportRoads == nil,
                         show3dObjects: mode != .transit && !flattenBuildings,
                         colorMotorways: airportRoad,
                         colorRoadLabels: airportRoads == .night ? StyleColor(UIColor(rgb: 0xDBE2E8)) : nil,
                         colorRoads: airportRoad,
                         colorTrunks: airportRoad,
                         densityPointOfInterestLabels: mode == .explore ? Self.explorePlaceDensity : nil,
                         roadsBrightness: airportRoads == .night ? 1 : nil,
                         // Windows and doors on the buildings and the drawn
                         // landmark icons, where Mapbox has them: the difference
                         // between blank blocks and a street you recognise.
                         show3dBuildings: shows3DBuildings,
                         show3dFacades: fineDetail,
                         show3dLandmarks: shows3DBuildings,
                         show3dTrees: showsStyleTrees,
                         // Not on the Transit map: the pictures push station names off it.
                         showLandmarkIcons: fineDetail && !flattenBuildings && mode != .transit)
    }

    /// The live cameras lie over the place labels, so a tap asks them first.
    @MapboxMaps.MapContentBuilder
    private func liveCameraTaps(proxy: MapboxMaps.MapProxy, height: CGFloat) -> some MapboxMaps.MapContent {
        ForEvery(MapboxLiveCameraLayers.cameraLayerIDs, id: \.self) { layer in
            TapInteraction(.layer(layer), radius: Self.placeTapRadius) { feature, _ in
                guard let id = (feature.properties["id"] ?? nil)?.string else { return false }
                onSelectLiveCamera(id)
                return true
            }
        }
        TapInteraction(.layer(MapboxLiveCameraLayers.countLayer), radius: 4) { feature, _ in
            guard case let .point(point) = feature.geometry, let map = proxy.map else { return false }
            map.getGeoJsonClusterExpansionZoom(forSourceId: MapboxLiveCameraLayers.clusterSource, feature: feature.originalFeature) { result in
                let asked = (try? result.get().value as? NSNumber)?.doubleValue
                let zoom = min(asked ?? .infinity, map.cameraState.zoom + 4)
                onOpenLiveCameraCount(point.coordinates, MapboxCameraBridge.distance(
                    zoom: zoom + 0.2, latitude: point.coordinates.latitude, height: height))
            }
            return true
        }
    }

    /// The map itself with its own (Mapbox) modifiers. Split from `body` so neither half is too
    /// long a single expression for the type checker.
    @ViewBuilder
    private func mapLayer(proxy: MapboxMaps.MapProxy, geometry: GeometryProxy) -> some View {
        // Opens on the camera already asked for, else where the phone is, else where it last
        // was, not on a fixed spot (`MapStartingCamera`). The map is built afresh when the car
        // hands it back after a trip, and it reopened over lower Manhattan from Florida
        // (builds 31 to 33, seen on the CarPlay Simulator).
        MapboxMaps.Map(viewport: mapViewport(height: geometry.size.height)) {
            content()
            liveCameraTaps(proxy: proxy, height: geometry.size.height)
            // A finger is wider than an icon: about 10pt of slack, as Apple's map gives.
            TapInteraction(.standardPoi, radius: Self.placeTapRadius) { poi, _ in
                let item = MKMapItem(location: CLLocation(latitude: poi.coordinate.latitude,
                                                          longitude: poi.coordinate.longitude), address: nil)
                item.name = poi.name
                onSelectPlace(item)
                return true
            }
            // Hit-test the rendered indoor layers, so hidden floors cannot be selected.
            ForEvery(MapboxIndoorLayers.tapLayerIDs, id: \.self) { layer in
                TapInteraction(.layer(layer), action: selectIndoorPlace)
            }
            // A station on the Transit map opens its card, as one on the other maps does.
            ForEvery(MapboxTransitLayers.stationLayerIDs, id: \.self) { layer in
                TapInteraction(.layer(layer), radius: Self.placeTapRadius) { feature, _ in
                    guard case let .point(point) = feature.geometry,
                          let name = (feature.properties["name_en"] ?? nil)?.string ?? (feature.properties["name"] ?? nil)?.string else { return false }
                    let item = MKMapItem(location: CLLocation(latitude: point.coordinates.latitude, longitude: point.coordinates.longitude), address: nil)
                    item.name = TransitNetwork.placeName(station: name, mode: (feature.properties["mode"] ?? nil)?.string ?? "")
                    onSelectPlace(item)
                    return true
                }
            }
            // Standard's landmark icons (a library, a tower), named as its POIs are.
            TapInteraction(.standardLandmarkIcons, radius: Self.placeTapRadius) { landmark, _ in
                guard let item = MapboxTapSelection.landmarkItem(name: landmark.name, shortName: landmark.shortName,
                                                                  geometry: landmark.geometry) else { return false }
                onSelectPlace(item)
                return true
            }
            // A venue itself, the mall or station, from zoom 14 (`VenueTapTargets`), with no card
            // up. Its targets lie under place labels, landmark icons and buildings
            // (`VenueTapTargets.slot`), and the floor plan, dots, gates and the "Look Inside"
            // badge above it all; a venue hands its taps to its plan once the plan is on screen.
            TapInteraction(.layer(VenueTapTargets.farLayerID)) { selectVenue($0, $1, map: proxy.map, size: geometry.size) }
            TapInteraction(.layer(VenueTapTargets.nearLayerID)) { selectVenue($0, $1, map: proxy.map, size: geometry.size) }
            // A building: Standard gives it no name, so its card is its address, as Apple's is.
            // Not over another card, nor on a trip or a route preview (`buildingOpens`).
            TapInteraction(.standardBuildings) { building, context in
                guard MapboxTapSelection.buildingOpens(hasOpenCard: hasOpenCard, allowsBuildingTaps: allowsBuildingTaps)
                else { return false }
                // In order (`MapboxTapSelection.buildingTap`): a near-miss on a result pin, then a
                // shown floor plan, then the venue's own outline, else the building's address.
                let zoom = Double(proxy.map?.cameraState.zoom ?? 0)
                let nearPin = isNearPin(context, map: proxy.map, size: geometry.size)
                let inPlan = !nearPin && planHolds(context.coordinate, zoom)
                let venue = nearPin || inPlan ? nil : venueAt(context.coordinate, zoom)
                switch MapboxTapSelection.buildingTap(nearPin: nearPin, inPlan: inPlan, venue: venue?.name) {
                case .nearPin, .plan:
                    onEmptyTap()
                    return true
                case .venue:
                    if let venue { onSelectVenue(venue) }
                    return true
                case .building:
                    break
                }
                let at = MapboxTapSelection.buildingAnchor(of: building.geometry, tappedAt: context.coordinate)
                guard CLLocationCoordinate2DIsValid(at) else { return false }
                onSelectBuilding(at)
                return true
            }
            // Map-wide: Mapbox calls it only for a tap no feature interaction above returned true
            // for (water, a road, a card-blocked building). It outdates a building's address still
            // being looked up, as a tap elsewhere on Apple's map does, and returns false so it
            // never stops anything else.
            TapInteraction { _ in
                onEmptyTap()
                return false
            }
        }
        .mapStyle(chosenStyle)
        // Every camera this app sets carries its own padding (`MapboxCameraBridge`, the glide,
        // the route fit). Left on, Mapbox also folded each safe-area change into the padding
        // while idle, so the tab bar or iPhone Duo's status rail coming back as a card closed
        // nudged the map sideways and up.
        .usesSafeAreaInsetsAsPadding(false)
        // Ask for the display's full rate; the system picks what it can give. Everything
        // that moves here is driven by elapsed time, not by frame count, so a 60Hz phone
        // and a 120Hz ProMotion one cover the same ground per second. Low Power Mode and
        // a hot phone ask for 60 instead — see `MapboxFrameRate`.
        .frameRate(range: mapFrameRate.range, preferred: mapFrameRate.preferred)
        // The status column is on the physical right; right to left that's the leading side,
        // where the trip credits never go.
        .ornamentOptions(ornaments())
        .onMapLoadingError { error in
            // Only imagery matters here; a stray vector tile miss elsewhere isn't news.
            guard mode == .satellite, error.type == .tile || error.type == .source,
                  MapboxImageryError.indicatesLostImagery(sourceId: error.sourceId, message: error.message)
            else { return }
            DispatchQueue.main.async { onImageryUnavailable() }
        }
        .gestureHandlers(MapGestureHandlers(onBegin: { type in
            // A tap isn't a move. It is reported after its own handler has run, and counted as one
            // it cut short the flight that handler had just started, and on a drive let go of the
            // car for ten seconds.
            guard MapboxTapSelection.movesMap(type) else { return }
            // Now, not when SwiftUI next updates: a frame of the glide in between put the camera
            // back over the finger's first movement.
            glideDriver.followsCamera = false
            movedSinceFit = true
            // Moved by hand before the map had loaded: the starting camera has had its turn.
            appliedInitialCamera = true
            onGesture()
            onMapMoveGesture()
        }))
        .onStyleImageMissing { missing in
            MapboxIndoorLayers.addMissingImage(missing.imageId, to: proxy.map)
        }
        .onStyleLoaded { _ in
            loadWatch.styleLoaded()
            watchForLoad(proxy)
            releaseStartingViewport()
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
            puckFeed.cameraPins.styleReloaded()
            baseMapQuery.reset()
        }
        .onMapLoaded { _ in mapDidLoad(proxy: proxy, geometry: geometry) }
        .onMapIdle { _ in
            if loadWatch.isWaiting, proxy.map != nil {
                #if DEBUG
                DebugBench.mark("loadMissed")
                #endif
                mapDidLoad(proxy: proxy, geometry: geometry)
            }
            guard let map = proxy.map else { return }
            if let onIndoorData {
                Self.readIndoor(from: map, zoom: map.cameraState.zoom, report: { floors, structures in
                    onIndoorData(floors, structures)
                    // After the floors: a label is only of use once its floor is known.
                    MapboxIndoorPlaceSearch.find(indoorPlace, on: map, answer: onIndoorPlace)
                    if readsIndoorLabels { MapboxIndoorPlaceSearch.readLabels(on: map, report: onIndoorLabels) }
                }, failed: onIndoorReadFailed)
                MapboxIndoorBackRooms.read(from: map, report: onIndoorBackRooms)
            }
            Self.probeAtIdle(indoorProbe, on: map, size: geometry.size, answer: onIndoorProbe)
            baseMapQuery.readAtIdle(from: map, size: geometry.size, style: placeLabelsKey, report: onBaseMapPlaces)
            reportCamera(map, size: geometry.size)
        }
        // The map only goes idle when nothing on it is moving, and the dot gliding along
        // a drive counts as moving. So for the whole of a drive the screen was never told
        // which way the map had turned: the compass stayed up (or hidden) for however the
        // map was facing when you set off. Only the bearing is reported live; zoom and
        // centre still wait for idle, because the follow camera reuses "the current
        // zoom" and a value caught halfway through an ease would stick.
        // Whether the labels a follow-mode read would see have finished drawing.
        .onRenderFrameFinished { event in
            #if DEBUG
            DebugBench.mapFrame()
            #endif
            baseMapQuery.frameFinished(full: event.renderMode == .full, placementChanged: event.placementChanged)
        }
        .onCameraChanged { event in
            // The first change is the starting camera going on: Mapbox has it, so the viewport
            // can let go now rather than wait for the style (which may never load offline).
            if viewport != .idle { releaseStartingViewport() }
            if let map = proxy.map {
                baseMapQuery.cameraMoved(on: map, size: geometry.size, style: placeLabelsKey,
                                         gliding: glide, report: onBaseMapPlaces, streetCamera: onStreetCamera,
                                         fillInsStale: onFillInsStale)
            }
            let bearing = event.cameraState.bearing
            let state = event.cameraState
            let distance = MapboxCameraBridge.distance(zoom: state.zoom, latitude: state.center.latitude,
                                                       height: geometry.size.height)
            // Straight away: it goes into a plain holder, not view state.
            onCameraMoved(MapCamera(centerCoordinate: state.center, distance: distance, heading: bearing, pitch: state.pitch))
            if puckFeed.arrowNeedsTurning(cameraBearing: bearing) {
                DispatchQueue.main.async { puckFeed.turnArrow() }
            }
            if let onLiveCamera {
                // Next turn of the run loop, as below: never written from inside the map's update.
                DispatchQueue.main.async { onLiveCamera(state.center, distance) }
            }
            // Handed over on the next turn of the run loop. The map reports a camera
            // change from inside the very update that moved it, and writing view state
            // there is the "modifying state during view update" fault SwiftUI logs.
            if cameraReports.shouldReport(bearing: bearing) {
                DispatchQueue.main.async { onBearingChange(bearing) }
            }
        }
    }

    /// Once per style, from `onMapLoaded`, or from the first idle if that never came. Mapbox drops
    /// and re-adds its listeners on every SwiftUI pass, and it says "loaded" only once: said in
    /// between, nobody hears it, and the map stayed without its dot, route line and Transit lines.
    private func mapDidLoad(proxy: MapboxMaps.MapProxy, geometry: GeometryProxy) {
        loadWatch.finish()
        releaseStartingViewport()
        if let map = proxy.map {
            MapboxTrafficLayers.sync(on: map, enabled: mode == .driving && showsTraffic)
            // Already up from `onStyleLoaded`, usually: handed over again, thousands of trees
            // and houses were parsed twice in the busiest second of a launch.
            if !map.sourceExists(withId: MapboxTreeLayers.sourceID) { MapboxTreeLayers.sync(on: map, cover: trees) }
            MapboxGreenLayers.sync(on: map, cover: greenery)
            if !map.sourceExists(withId: MapboxExtraBuildingLayers.sourceID) {
                MapboxExtraBuildingLayers.sync(on: map, buildings: extraBuildings)
            }
            syncWideRoads(on: map)
            #if DEBUG
            DebugPerfSweep.start(on: map)
            DebugBench.mapLoaded(map)
            #endif
        }
        // Hold more decoded tiles in memory than the default screen-sized budget, so
        // zooming back out or swinging the map around after a fold/unfold redraws
        // from memory instead of re-parsing tiles and flashing blank squares.
        // Sized to the phone's memory: a 4 GB iPhone keeps half what a 12 GB one does.
        Self.setTileCache(on: proxy.map, megabytes: DeviceCapacity.tileCacheMegabytes())
        puckFeed.install(on: proxy)
        puckFeed.push(puck)
        puckFeed.routeLine.set(liveRoute)
        puckFeed.cameraPins.set(cameraPins())
        puckFeed.transit.set(transit())
        puckFeed.transitRoute.set(transitRoute())
        puckFeed.liveBuses.set(liveBuses())
        puckFeed.liveCameras.set(liveCameras())
        restartGlide(proxy: proxy, geometry: geometry)
        guard !appliedInitialCamera else { return }
        appliedInitialCamera = true
        if var startingCamera, let map = proxy.map {
            // Padding of its own: the viewport no longer adds the safe area to it.
            if startingCamera.padding == nil { startingCamera.padding = .zero }
            map.setCamera(to: startingCamera)
            return
        }
        apply(position, proxy: proxy, size: geometry.size, animated: false)
        // A position that names no place ("automatic") leaves a new map on its
        // built-in starting point, lower Manhattan. Seen twice on 2026-11-15 when
        // the car handed the map back after a trip in Florida. Open on the phone.
        if position.camera == nil, position.region == nil, position.rect == nil,
           let puck, let map = proxy.map {
            map.setCamera(to: CameraOptions(center: puck.coordinate, padding: .zero, zoom: 15, bearing: 0, pitch: 0))
        }
    }

    private func watchForLoad(_ proxy: MapboxMaps.MapProxy) {
        loadWatch.watch(isReady: { proxy.map?.isStyleLoaded == true }, rescue: { loadRescue += 1 })
    }

    private func observeMap(proxy: MapboxMaps.MapProxy, geometry: GeometryProxy) -> some View {
        mapLayer(proxy: proxy, geometry: geometry)
        // Through view state, so the setup runs with what the map shows now, not what it
        // showed when the wait began.
        .onChange(of: loadRescue) {
            guard loadWatch.isWaiting, proxy.map != nil else { return }
            #if DEBUG
            DebugBench.mark("loadMissed")
            #endif
            mapDidLoad(proxy: proxy, geometry: geometry)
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
        // Street places turned off (directions, a venue, another mode) with the camera
        // still: drop what's pending now rather than at the next camera move, so an owed
        // read can't go out for a reader that's gone. Back on: read once, since no idle
        // or camera move may come to do it.
        .onChange(of: onBaseMapPlaces == nil) { _, off in
            if off {
                baseMapQuery.reset()
            } else if let map = proxy.map {
                let camera = map.cameraState
                let distance = MapboxCameraBridge.distance(zoom: camera.zoom, latitude: camera.center.latitude,
                                                           height: geometry.size.height)
                onStreetCamera?(camera.center, distance)
                // Standard's places were off until this update: only a frame drawn
                // after now shows them.
                baseMapQuery.readWhenDrawn(from: map, size: geometry.size, style: placeLabelsKey,
                                           report: onBaseMapPlaces, afterNewFrame: true)
            }
        }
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
    }

    /// Starts the glide from the surface's current state: the map, the dot's feed, whether it
    /// follows the camera, heading-up, the camera target, and the dot as it is now. The one
    /// place every start goes through (map loaded, back on screen, follow turned on, app active
    /// again, Reduce Motion off), so none of them forgets a piece. Does nothing while the map
    /// is off screen, the app inactive or Reduce Motion on; a glide already running on this map
    /// with the same follow setting is updated in place, not torn down, so a second start in a
    /// row (appearing and loading together) doesn't throw the dot's prediction away.
    private func restartGlide(proxy: MapboxMaps.MapProxy, geometry: GeometryProxy, onScreen: Bool? = nil) {
        let action = MapboxGlideLifecycle.action(onScreen: onScreen ?? isOnScreen, active: scenePhase == .active,
                                                 reduceMotion: reduceMotion, hasMap: proxy.map != nil,
                                                 running: proxy.map.map { glideDriver.isRunning(on: $0, feed: puckFeed) } ?? false,
                                                 followsCamera: glideDriver.followsCamera, glide: glide)
        guard action != .none, let map = proxy.map else { return }
        if action == .start {
            glideDriver.start(map: map, feed: puckFeed, fix: puck)
            // The new glide starts from the fix; the dot is shown there now rather than where
            // it was left when the glide stopped. Not on an update: the running glide is already
            // drawing the dot, and a raw fix pushed over it would flash for a frame.
            puckFeed.push(puck)
        }
        glideDriver.followsCamera = glide
        glideDriver.courseUp = courseUp
        if glide, let camera = position.camera { glideDriver.setTarget(cameraOptions(camera, height: geometry.size.height), fix: puck) }
    }

    private var mapFrameRate: (range: ClosedRange<Float>, preferred: Float) {
        // Read here, not only through `fineDetail`: the Satellite style returns before reading
        // that, which left the rate deaf to Low Power Mode and heat until something else redrew.
        _ = powerStateTick
        return MapboxFrameRate.map(preferred: MapboxFrameRate.current(following: glide), cap: frameRateCap,
                            carScreen: CarScreen.shared.isDrawingOnCar)
    }

    /// The dot as it is now. Only for actions and callbacks: read from `body` it would tie this
    /// view to every heading sample.
    private var puck: MapboxPuckState? { puckSource() }

    private func observeCamera(_ map: some View, proxy: MapboxMaps.MapProxy, geometry: GeometryProxy) -> some View {
        map
        .background {
            ObservedChange(value: puckSource) { _, value in
                if !reduceMotion { glideDriver.setFix(value) } else { puckFeed.push(value) }
            }
            ObservedChange(value: cameraPins) { _, value in puckFeed.cameraPins.set(value) }
            ObservedChange(value: transit) { _, value in puckFeed.transit.set(value) }
            ObservedChange(value: transitRoute) { _, value in puckFeed.transitRoute.set(value) }
            ObservedChange(value: liveBuses) { _, value in puckFeed.liveBuses.set(value) }
            ObservedChange(value: liveCameras) { _, value in puckFeed.liveCameras.set(value) }
        }
        .onChange(of: glide) { _, value in
            if value {
                // Following again: started afresh from the camera as it is now (a pan or the
                // whole-route view moved it), as before.
                restartGlide(proxy: proxy, geometry: geometry)
            } else {
                glideDriver.followsCamera = false
                if reduceMotion { glideDriver.stop() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { restartGlide(proxy: proxy, geometry: geometry) } else { glideDriver.stop() }
        }
        .onChange(of: reduceMotion) { _, value in
            if value { glideDriver.stop(); puckFeed.push(puck) }
            else { restartGlide(proxy: proxy, geometry: geometry) }
        }
        // Back from another tab: `onMapLoaded` doesn't fire again for a map that stayed loaded,
        // so without this the glide stopped by `onDisappear` stayed stopped and the dot and the
        // follow camera froze until the app was backgrounded or Reduce Motion toggled.
        .onAppear {
            isOnScreen = true
            watchForLoad(proxy)
            restartGlide(proxy: proxy, geometry: geometry, onScreen: true)
        }
        .onDisappear {
            isOnScreen = false
            loadWatch.cancel()
            glideDriver.stop()
            onTeardown()
        }
        .onChange(of: position) { _, value in
            movedSinceFit = false
            if glide, let camera = value.camera {
                glideDriver.setTarget(cameraOptions(camera, height: geometry.size.height), fix: puck)
            } else {
                apply(value, proxy: proxy, size: geometry.size, animated: !reduceMotion)
            }
        }
        .onChange(of: courseUp) { _, value in glideDriver.courseUp = value }
        .onChange(of: frameRateCap, initial: true) { _, cap in glideDriver.frameRateCap = cap }
        .onChange(of: layoutRefitRevision) { _, _ in
            guard MapOrnamentLayout.layoutRefitApplies(refits: refitsFramedRoute, framed: position.rect != nil,
                                                       followsPuck: followsPuck, movedSinceFit: movedSinceFit) else { return }
            apply(position, proxy: proxy, size: geometry.size, animated: !reduceMotion)
        }
        .onChange(of: fitRevision) { _, _ in
            movedSinceFit = false
            guard position.rect != nil, !followsPuck else { return }
            apply(position, proxy: proxy, size: geometry.size, animated: !reduceMotion)
        }
        // A framed route is framed again when the docked card's reach or the map's size
        // changes: the reach arrives a frame or more after the fit (first presentation, a
        // cached route) and changes on a fold or rotation. Framed for the old layout, the
        // route sat half under the card. Not on the bottom sheet's height: that refit is made
        // once per detent change after the sheet settles (`MapScreen`). Not once the map has been moved off the framing, nor
        // after directions close.
        .onChange(of: [leadingCoverage, geometry.size.width, geometry.size.height, trailingCoverage]) { old, new in
            // Not while a fit is owed, nor for a width change (a rotation or fold): that one is
            // made once the sheet settles (`MapScreen`), and its request lands an update after
            // this, so `layoutFitOwed` can't be relied on here alone.
            guard !layoutFitOwed, old[1] == new[1],
                  MapOrnamentLayout.layoutRefitApplies(refits: refitsFramedRoute, framed: position.rect != nil,
                                                       followsPuck: followsPuck, movedSinceFit: movedSinceFit) else { return }
            apply(position, proxy: proxy, size: geometry.size, animated: !reduceMotion)
        }
        .onChange(of: bottomCoverage) { _, _ in
            // Only a camera following the dot re-centres here. The coverage comes from the
            // sheet's settled height (150ms still), so a drag doesn't move it every frame; a
            // framed route is refit by the detent change instead (`MapScreen`).
            if followsPuck, let camera = position.camera {
                if glide { glideDriver.setTarget(cameraOptions(camera, height: geometry.size.height), fix: puck) }
                else { apply(position, proxy: proxy, size: geometry.size, animated: !reduceMotion) }
            }
        }
        // A new venue or another Mapbox floor: asked again once the map has drawn it.
        .onChange(of: indoorProbe) { _, probe in
            Self.probeOnceDrawn(probe, proxy: proxy, size: geometry.size, answer: onIndoorProbe)
        }
        // A row picked in the terminal on screen may not move the camera: asked at once too.
        .onChange(of: indoorPlace) { _, query in
            if let map = proxy.map { MapboxIndoorPlaceSearch.find(query, on: map, answer: onIndoorPlace) }
        }
        .onChange(of: readsIndoorLabels) { _, reads in
            if reads, let map = proxy.map { MapboxIndoorPlaceSearch.readLabels(on: map, report: onIndoorLabels) }
        }
        .onChange(of: flight) { _, value in
            // Let go of, or replaced. The glide sets the camera frame by frame, which leaves a
            // flight running under it to land once the dot rests, so it is stopped by name.
            // (Already ended by a pan, or by an ease that took over: this does nothing.)
            flying.animation?.cancel()
            flying.animation = nil
            guard !followsPuck, let value else { return }
            // A flight leaves the framing as surely as a pan does.
            movedSinceFit = true
            let target = MapCamera(centerCoordinate: value.coordinate, distance: value.distance,
                                   heading: value.heading, pitch: value.pitch)
            flying.animation = proxy.camera?.fly(to: MapboxCameraBridge.options(target, height: geometry.size.height),
                              duration: reduceMotion ? 0 : value.duration)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            MapReader { proxy in
                observeCamera(observeMap(proxy: proxy, geometry: geometry), proxy: proxy, geometry: geometry)
            }
            .onChange(of: geometry.size.height, initial: true) { _, height in onViewportHeight?(height) }
        }
    }

    /// The camera a newly built map opens on (`MapStartingCamera`). The screen's commanded
    /// camera first, since `onMapLoaded` applies it anyway, so the first frames are close to what
    /// the loaded map shows (a trip's follow padding still moves it a little at load).
    private func startingViewport(height: Double) -> Viewport {
        let commanded = position.camera.map { camera in
            RememberedMapCamera(center: camera.centerCoordinate,
                                zoom: MapboxCameraBridge.zoom(distance: camera.distance,
                                                              latitude: camera.centerCoordinate.latitude, height: height),
                                bearing: camera.heading, pitch: camera.pitch)
        }
        let start = MapCameraMemory.startingCamera(commanded: commanded, puck: puck?.coordinate)
        return .camera(center: start.center, zoom: start.zoom, bearing: start.bearing, pitch: start.pitch)
    }

    /// Bound rather than `Map(initialViewport:)`. Mapbox holds a starting camera as a viewport
    /// *state*, which stays in charge of the camera until a pan, and puts that camera back on
    /// every safe-area change. Nothing else here moves the map through the viewport, so after
    /// a launch with no pan, closing a place card on iPhone Duo (the tab bar and the status rail
    /// come back) threw the map to where it had opened: lower Manhattan at zoom 13, the start
    /// for a map built before the first fix. Seen on 2026-11-23. As soon as the map has taken
    /// the starting camera the viewport is released to `.idle`, and every move after that is
    /// this view's own (or the user's). Until then the start may be worked out again (a fix
    /// arriving first just moves it to the dot, with nothing else on screen yet).
    private func mapViewport(height: Double) -> Binding<Viewport> {
        Binding(get: { viewport ?? startingViewport(height: height) }, set: { viewport = $0 })
    }

    /// Lets go of the starting camera. Called at the first camera change and, as backstops, when
    /// the style and the map load. Setting a camera also keeps Mapbox from applying the style's
    /// own default camera on load (see `ViewportManagerImpl`), so nothing moves when it's let go.
    /// On the next turn of the run loop: camera changes can be reported from inside a view update.
    ///
    /// Checked against MapboxMaps 11.31.0: the coordinator wires the app's camera handlers only
    /// after its first update has run the (immediate, synchronous) transition to the start, so no
    /// release can come before the start camera is on. If an SDK update makes that transition
    /// wait for layout, a release would cancel it and the map would open on the style's camera.
    private func releaseStartingViewport() {
        DispatchQueue.main.async {
            if viewport != .idle { viewport = .idle }
        }
    }

    /// The venue or Mapbox's floors changed: the request changes now, not when the delayed query
    /// starts, so any answer still on its way about the old venue or floors is dropped from here
    /// on. Asked once the map has drawn the change. (Kept out of `body`, which the type checker
    /// already finds heavy.)
    @MainActor
    private static func probeOnceDrawn(_ probe: MapboxIndoorProbe?, proxy: MapboxMaps.MapProxy, size: CGSize,
                                       answer: ((MapboxIndoorProbe, Bool?) -> Void)?) {
        IndoorProbeGeneration.current += 1
        let generation = IndoorProbeGeneration.current
        guard let probe, let answer else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            MainActor.assumeIsolated {
                // A newer request (or an idle's probe) has taken over.
                guard let map = proxy.map, generation == IndoorProbeGeneration.current else { return }
                Self.probe(probe, on: map, size: size, generation: generation, answer: answer)
            }
        }
    }

    @MainActor
    private static func probeAtIdle(_ probe: MapboxIndoorProbe?, on map: MapboxMap, size: CGSize,
                                    answer: ((MapboxIndoorProbe, Bool?) -> Void)?) {
        guard let probe, let answer else { return }
        Self.probe(probe, on: map, size: size, answer: answer)
    }

    /// Asks the map whether Mapbox's floor plan draws a room at any of the probe's points on
    /// screen, one point at a time, stopping at the first that does.
    @MainActor
    private static func probe(_ probe: MapboxIndoorProbe, on map: MapboxMap, size: CGSize, generation requested: Int? = nil,
                              answer: @escaping (MapboxIndoorProbe, Bool?) -> Void) {
        // Only the latest request answers: one asked on floor 1 that finishes after floor 2 was
        // chosen is dropped. A delayed probe carries the generation its request took.
        let generation: Int
        if let requested {
            generation = requested
        } else {
            IndoorProbeGeneration.current += 1
            generation = IndoorProbeGeneration.current
        }
        let screen = CGRect(origin: .zero, size: size)
        let rects = probe.points.map { map.point(for: $0) }.filter { screen.contains($0) }
            .map { CGRect(x: $0.x - 3, y: $0.y - 3, width: 6, height: 6) }
        guard !rects.isEmpty else {
            if generation == IndoorProbeGeneration.current { answer(probe, nil) }
            return
        }
        // Both plan layers are asked (either may be the one showing) but only a room of the floors
        // asked about counts: the floor just left can still be in the other.
        let options = RenderedQueryOptions(layerIds: MapboxIndoor.LayerSet.allCases.map(MapboxIndoor.floorplanLayerID),
                                           filter: Exp(.inExpression) { Exp(.get) { "floor_id" }; Exp(.literal) { probe.floorIDs } })
        func finish(_ drawn: Bool?) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard generation == IndoorProbeGeneration.current else { return }
                    answer(probe, drawn)
                }
            }
        }
        func ask(_ remaining: ArraySlice<CGRect>, failed: Bool) {
            guard let rect = remaining.first else { finish(failed ? nil : false); return }
            map.queryRenderedFeatures(with: rect, options: options) { result in
                switch result {
                case .success(let features) where !features.isEmpty: finish(true)
                case .success: ask(remaining.dropFirst(), failed: failed)
                case .failure: ask(remaining.dropFirst(), failed: true)
                }
            }
        }
        ask(rects[...], failed: false)
    }

    /// Indoor tiles only exist from zoom 14; below that there's nothing to read.
    @MainActor
    private static func readIndoor(from map: MapboxMap, zoom: Double,
                                   report: @escaping ([MapboxIndoorFloor], [MapboxIndoorStructure]) -> Void,
                                   failed: (() -> Void)? = nil, retries: Int = 1) {
        let turn = indoorReads.next()
        // The camera when the read started: if it has moved by the time both answers are in, the
        // floors and buildings may come from different tile sets, and the next idle reads again.
        let started = map.cameraState
        guard zoom >= 14 else { report([], []); return }
        // A failed query is not "Mapbox has nothing here": that would switch our plan on over a
        // terminal whose tiles merely failed to read. Nor does the last report stand (it was for
        // where the camera was): coverage goes back to unknown (`failed`), and the next idle reads
        // again. (An empty answer at idle is a real one: the map only goes idle once its tiles
        // have loaded.)
        func fail() {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Like an answer: only about where the camera still is, and the latest read.
                    let now = map.cameraState
                    guard indoorReads.isLatest(turn),
                          abs(now.center.latitude - started.center.latitude) < 1e-6,
                          abs(now.center.longitude - started.center.longitude) < 1e-6,
                          abs(now.zoom - started.zoom) < 1e-3 else { return }
                    failed?()
                    // The map may stay still now, with no idle to read again on: one retry.
                    guard retries > 0 else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        MainActor.assumeIsolated {
                            guard indoorReads.isLatest(turn) else { return }
                            readIndoor(from: map, zoom: map.cameraState.zoom, report: report, failed: failed, retries: retries - 1)
                        }
                    }
                }
            }
        }
        /// The buildings' walls by id. Without them (a failed read) a shared floor's terminal goes unnamed.
        func outlines(needed: Bool, _ done: @escaping ([String: [[[CLLocationCoordinate2D]]]]) -> Void) {
            guard needed else { done([:]); return }
            map.querySourceFeatures(for: MapboxIndoor.sourceID,
                                    options: SourceQueryOptions(sourceLayerIds: ["indoor_structure"], filter: ["has", "id"])) { result in
                var walls: [String: [[[CLLocationCoordinate2D]]]] = [:]
                for found in (try? result.get()) ?? [] {
                    let feature = found.queriedFeature.feature
                    guard let id = feature.properties?["id"]??.string else { continue }
                    switch feature.geometry {
                    case .polygon(let polygon): walls[id, default: []].append(polygon.coordinates)
                    case .multiPolygon(let polygons): walls[id, default: []] += polygons.coordinates
                    default: break
                    }
                }
                done(walls)
            }
        }
        /// The rooms and labels on the floors two buildings share.
        func shared(_ floorIDs: [String], _ done: @escaping ([MapboxIndoorSharedFeature]?) -> Void) {
            guard !floorIDs.isEmpty else { done([]); return }
            map.querySourceFeatures(for: MapboxIndoor.sourceID,
                                    options: SourceQueryOptions(sourceLayerIds: ["indoor_floorplan", "indoor_label"],
                                                                filter: ["in", ["get", "floor_id"], ["literal", floorIDs]])) { result in
                done((try? result.get()).map { MapboxIndoorSharedFeature.merged($0.map(\.queriedFeature.feature)) })
            }
        }
        func query(_ layer: String, _ done: @escaping ([[String: Any]]?) -> Void) {
            map.querySourceFeatures(for: MapboxIndoor.sourceID,
                                    options: SourceQueryOptions(sourceLayerIds: [layer], filter: ["has", "id"])) { result in
                done((try? result.get())?.compactMap { feature -> [String: Any]? in
                    feature.queriedFeature.feature.properties?.compactMapValues { $0?.rawValue }
                })
            }
        }
        query("indoor_floor_metadata") { floorRows in
            guard indoorReads.isLatest(turn) else { return }
            guard let floorRows else { fail(); return }
            query("indoor_structure_metadata") { structureRows in
                guard indoorReads.isLatest(turn) else { return }
                guard let structureRows else { fail(); return }
                var seenFloors = Set<String>(), seenStructures = Set<String>()
                let floors = floorRows.compactMap(MapboxIndoor.floor(from:)).filter { seenFloors.insert($0.id).inserted }
                let structures = structureRows.compactMap(MapboxIndoor.structure(from:)).filter { seenStructures.insert($0.id).inserted }
                // Only a floor two buildings share needs their walls, to tell which one a place is in.
                let sharedIDs = floors.filter { Set($0.structureIDs).count > 1 }.map(\.id)
                outlines(needed: !sharedIDs.isEmpty) { walls in
                    guard indoorReads.isLatest(turn) else { return }
                    shared(sharedIDs) { features in
                        guard indoorReads.isLatest(turn) else { return }
                        guard let features else { fail(); return }
                        let walled = structures.map { structure in
                            var structure = structure
                            structure.outline = walls[structure.id] ?? []
                            return structure
                        }
                        let buildings = MapboxIndoor.sharing(features, among: walled, floors: floors)
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                let now = map.cameraState
                                guard indoorReads.isLatest(turn),
                                      abs(now.center.latitude - started.center.latitude) < 1e-6,
                                      abs(now.center.longitude - started.center.longitude) < 1e-6,
                                      abs(now.zoom - started.zoom) < 1e-3 else { return }
                                report(floors, buildings)
                            }
                        }
                    }
                }
            }
        }
    }

    private func cameraOptions(_ camera: MapCamera, height: Double) -> CameraOptions {
        var options = MapboxCameraBridge.options(camera, height: height)
        if followsPuck, let puck {
            options.center = puck.coordinate
            options.padding = NavigationCameraLayout.padding(height: height, topCoverage: topCoverage, bottomCoverage: bottomCoverage,
                                                              bottomLimit: navigationBottomLimit)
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

    /// Mapbox anchors to UIKit's safe area. The SwiftUI map fills it, so its
    /// GeometryReader no longer sees the Duo's status-column inset.
    /// The corner credits' trailing margins, lined up with the trailing column wherever it stands.
    private func cornerCreditsMargins(beside: CGFloat) -> (wordmark: CGFloat, attribution: CGFloat) {
        let columnTrailing = MapOrnamentLayout.buttonColumnTrailing(statusColumn: trailingColumnOnStatusColumn,
                                                                    safeTrailing: trailingSafeInset,
                                                                    buttonSize: trailingColumnWidth,
                                                                    margin: trailingColumnMargin)
        return MapOrnamentLayout.cornerCreditsMargins(columnTrailing: columnTrailing, beside: beside,
                                                      safeTrailing: trailingSafeInset)
    }

    private func ornaments() -> OrnamentOptions {
        var options = OrnamentOptions()
        options.compass.visibility = .hidden
        // Hidden everywhere: on a narrow window it ran under the directions button and tab bar,
        // and Mapbox's terms only ask for the wordmark and attribution.
        options.scaleBar.visibility = .hidden
        if puckIsNavigating {
            // Bottom right, just above the trip bar, where nothing else sits during a trip. Bottom
            // left it crowded the recenter button and sat over the road ahead of the car.
            // Measured from the screen's edge, not the safe area: on the iPhone Duo the trailing
            // safe area is the status column down the right side, which only occupies the top,
            // and it left the wordmark ~110pt in from an empty corner.
            // Leave room for the 44-point attribution button and its full tap target.
            // With the trip bar in the bottom-left corner (iPhone Duo open), the bottom-right
            // corner is empty; riding at the trip bar's height put the wordmark under the
            // report button in the middle of the right edge.
            let logoY = navigationOrnamentBottom ?? bottomCoverage - 22
            // Trailing, so right to left they mirror into the corner the trip bar leaves empty.
            // Their trailing edge lines up with the trip buttons', on the status column or not.
            if navigationCreditsLeading {
                let leading = MapOrnamentLayout.recenterCreditsMargins
                options.logo.position = .bottomLeading
                options.logo.margins = CGPoint(x: leading.wordmark, y: logoY)
                options.attributionButton.position = .bottomLeading
                options.attributionButton.margins = CGPoint(x: leading.attribution, y: logoY - 2)
                return options
            }
            let margins = cornerCreditsMargins(beside: navigationOrnamentTrailingInset)
            options.logo.position = .bottomTrailing
            options.logo.margins = CGPoint(x: margins.wordmark, y: logoY)
            options.attributionButton.position = .bottomTrailing
            options.attributionButton.margins = CGPoint(x: margins.attribution, y: logoY - 2)
        } else if browsingCreditsInCorner {
            // A wide window with a card up: the bottom-right corner, under the location and
            // map-mode column (lifted to make room) and lined up with it. Bottom left they sat
            // in the middle of the map, past a docked card, beside nothing.
            let margins = cornerCreditsMargins(beside: 0)
            options.logo.position = .bottomTrailing
            options.logo.margins = CGPoint(x: margins.wordmark, y: ornamentBottomInset)
            options.attributionButton.position = .bottomTrailing
            options.attributionButton.margins = CGPoint(x: margins.attribution, y: ornamentBottomInset - 2)
        } else {
            // Bottom left, just above the tab bar or card. The wordmark and (i) are required by
            // Mapbox's terms, so they stay visible.
            // Leading, like the panel or card the inset clears.
            options.logo.position = .bottomLeading
            options.logo.margins = CGPoint(x: 12 + ornamentLeadingInset, y: ornamentBottomInset)
            options.attributionButton.position = .bottomLeading
            options.attributionButton.margins = CGPoint(x: 96 + ornamentLeadingInset, y: ornamentBottomInset + 2)
        }
        return options
    }

    private func apply(_ position: MapCameraPosition, proxy: MapboxMaps.MapProxy, size: CGSize, animated: Bool) {
        guard let map = proxy.map else { return }
        let height = Double(size.height)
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
            // The docked card is on the leading side: the physical right, right to left.
            let rtl = layoutDirection == .rightToLeft
            // On a phone the last stop's name, under its pin, clears the sheet as well.
            // Never more padding than leaves a band to frame the route in: a sheet pulled to
            // full height covers 90% of the window, and asked to fit inside less than nothing
            // the camera zoomed away behind it.
            let padding = MapOrnamentLayout.fitPadding(top: 80, bottom: bottomCoverage + (trailingCoverage > 0 ? 48 : 30), side: 40,
                                                       leading: leadingCoverage, trailing: trailingCoverage, rightToLeft: rtl,
                                                       size: size)
            // Framed against a camera with no padding of its own: the older `camera(for:padding:)`
            // also counted the map's current padding, which on a trip is the follow camera's (the
            // dot held low on the screen), and kept it. "Show whole route" on a short trip then
            // fitted the route into a sliver and zoomed out over the whole city, low on screen.
            let corners = [bounds.southwest, bounds.northeast,
                           CLLocationCoordinate2D(latitude: bounds.southwest.latitude, longitude: bounds.northeast.longitude),
                           CLLocationCoordinate2D(latitude: bounds.northeast.latitude, longitude: bounds.southwest.longitude)]
            var fitted = (try? map.camera(for: corners, camera: CameraOptions(padding: .zero, bearing: 0, pitch: 0),
                                          coordinatesPadding: padding, maxZoom: 19, offset: nil))
                ?? map.camera(for: bounds, padding: padding, bearing: 0, pitch: 0, maxZoom: 19, offset: nil)
            fitted.padding = .zero
            options = fitted
        } else { return }
        // Off the mark at once and slowing into place, as a tap wants; a whole route eases both
        // ways, being a longer move. Linear, every one of these started and stopped dead.
        if animated, position.rect != nil { proxy.camera?.ease(to: options, duration: max(cameraEaseDuration, 0.6), curve: .easeInOut) }
        else if animated { proxy.camera?.ease(to: options, duration: cameraEaseDuration, curve: .easeOut) }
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
    let cameraPins = MapboxCameraPins()
    let transit = MapboxTransitLayers()
    let transitRoute = MapboxTransitRouteLayers()
    let liveBuses = MapboxLiveBusLayers()
    let liveCameras = MapboxLiveCameraLayers()

    func install(on proxy: MapboxMaps.MapProxy) {
        map = proxy.map
        routeLine.install(on: proxy.map)
        cameraPins.install(on: proxy.map)
        transit.install(on: proxy.map)
        transitRoute.install(on: proxy.map)
        liveBuses.install(on: proxy.map)
        liveCameras.install(on: proxy.map)
    }

    /// For a map held directly, as the car's is.
    func install(on map: MapboxMap) {
        self.map = map
        routeLine.install(on: map)
        cameraPins.install(on: map)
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
        let spread = MapboxPuckState.heldSpread(state.headingAccuracy, holding: lastSpread)
        // The held cone is checked too: it can move on while the state stays within one step.
        // Nor is the map's own bearing part of the state, and which arrow shows depends on it.
        let upright = isUpright(state, cameraBearing: map.cameraState.bearing)
        if layersPresent, let lastPushed, state.rendersSame(as: lastPushed),
           state.kind == .dot || spread == lastSpread, upright == lastUpright { return }
        lastPushed = state
        routeLine.trim(to: state.coordinate)
        let kind = state.kind
        if !layersPresent || kind != lastKind {
            rebuild(map, state: state, kind: kind, spread: spread)
            // The layers are new and start with the screen-aligned arrow hidden; forget which
            // one was showing so it is set again. (After a day or night switch while heading
            // up, the wrong arrow stayed on.)
            lastUpright = nil
        } else if kind != .dot, spread != lastSpread {
            // The cone's width is baked into its image. Replacing the image under the same id is
            // all a new width needs; the layers, and which arrow is showing, stay as they are.
            lastSpread = spread
            if let image = MapboxPuckBearingImages.image(kind: kind, spread: spread) {
                Self.attempt { try map.addImage(image, id: "waypoint-puck-bearing") }
            }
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

    /// Whether the arrow is drawn straight up the screen (see `push`).
    private func isUpright(_ state: MapboxPuckState, cameraBearing: Double) -> Bool {
        guard state.isLockedUpright, let bearing = state.bearing else { return false }
        // Wider to leave than to enter, so it can't flicker at the edge.
        return MapboxGlideDriver.angleBetween(cameraBearing, bearing) <= (lastUpright == true ? 30 : 20)
    }

    /// The map turned under a dot standing still (a finger at a red light): true when the other
    /// arrow should show. Stuck to the screen, it went on pointing up while the road under it
    /// swung away.
    func arrowNeedsTurning(cameraBearing: Double) -> Bool {
        guard let lastPushed, lastUpright != nil else { return false }
        return isUpright(lastPushed, cameraBearing: cameraBearing) != lastUpright
    }

    func turnArrow() {
        if let lastPushed { push(lastPushed) }
    }

    private func rebuild(_ map: MapboxMap, state: MapboxPuckState, kind: MapboxPuckState.Kind, spread: Double) {
        lastKind = kind
        lastSpread = spread
        lastUpright = nil
        if map.layerExists(withId: Self.layerID) { Self.attempt { try map.removeLayer(withId: Self.layerID) } }
        let images: [(String, UIImage?)] = [
            ("waypoint-puck-dot", MapboxPuckImages.dot),
            ("waypoint-puck-bearing", MapboxPuckBearingImages.image(kind: kind == .dot ? .browsing : kind, spread: spread)),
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

/// When `MapboxMapSurface.restartGlide` starts the glide driver, updates the running one, or
/// leaves it alone.
enum MapboxGlideLifecycle {
    static func canFollow(hasFix: Bool, tracking: Bool, userControlled: Bool, reduceMotion: Bool, transit: Bool) -> Bool {
        hasFix && tracking && !userControlled && !reduceMotion && !transit
    }

    enum Action: Equatable { case none, start, update }

    static func action(onScreen: Bool, active: Bool, reduceMotion: Bool, hasMap: Bool, running: Bool,
                       followsCamera: Bool, glide: Bool) -> Action {
        guard onScreen, active, !reduceMotion, hasMap else { return .none }
        // Already gliding on this map the way it's wanted: a second start would only throw the
        // dot's prediction away. Turning follow on is a real start (it re-reads the camera).
        return running && followsCamera == glide ? .update : .start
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

    /// The one rule for both the map's range and the glide driver's link: the ceiling is the
    /// preferred rate, never above it. A range reaching past what was asked lets the system run
    /// faster than asked, so the 60 a following map, Low Power Mode or a warm phone asks for
    /// could still run at 120, and a hot phone with a car connected asking for 20 at 30.
    /// The floor is 30 on the phone and 20 with a car screen (10 while mostly hidden), never
    /// above the ceiling. `cap` is the ceiling while the map is mostly hidden
    /// (`MapboxMapSurface.frameRateCap`): the rate comes down to it, never up.
    static func bounds(preferred: Float, cap: Float?, carScreen: Bool) -> (minimum: Float, maximum: Float, preferred: Float) {
        let rate = cap.map { min(preferred, $0) } ?? preferred
        let floor: Float = cap != nil ? 10 : (carScreen ? 20 : 30)
        return (min(floor, rate), rate, rate)
    }

    /// The map's range and preferred rate (see `bounds`).
    static func map(preferred: Float, cap: Float?, carScreen: Bool) -> (range: ClosedRange<Float>, preferred: Float) {
        let b = bounds(preferred: preferred, cap: cap, carScreen: carScreen)
        return (b.minimum...b.maximum, b.preferred)
    }

    /// The glide driver's display link, under exactly the map's range (see `bounds`).
    static func glide(preferred: Float, cap: Float?, carScreen: Bool) -> CAFrameRateRange {
        let b = bounds(preferred: preferred, cap: cap, carScreen: carScreen)
        return CAFrameRateRange(minimum: b.minimum, maximum: b.maximum, preferred: b.preferred)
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
    /// A ceiling while the map is mostly hidden (see `MapboxMapSurface.frameRateCap`).
    var frameRateCap: Float? {
        didSet { if frameRateCap != oldValue { link?.preferredFrameRateRange = frameRateRange } }
    }
    /// Seconds for a zoom change to settle. Longer on the car's map, where the zoom follows
    /// speed and a quick change reads as the map lurching.
    var zoomSettleSeconds = 0.4
    /// Holds the dot on the road it is following. The dot eases toward its predicted place
    /// in a straight line, which lags a few metres and cuts across the inside of a bend or a
    /// roundabout; with this on, it is put back on the path after each step.
    var keepsToPath = false {
        didSet { dot.setKeepsToPath(keepsToPath, now: CACurrentMediaTime()) }
    }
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

    /// The dot itself: the fix, the prediction, the road it is held to, and where it is drawn.
    private var dot = BlueDot()
    private var fix: MapboxPuckState? { dot.fix }
    private var primed: Bool { dot.primed }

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
    /// Set while the zoom has a long way to go; held until it lands.
    private var settlesZoomFast = false
    private var turnsFast = false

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
        dot = BlueDot(keepsToPath: keepsToPath)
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
        MapboxFrameRate.glide(preferred: MapboxFrameRate.current(following: followsCamera), cap: frameRateCap,
                              carScreen: CarScreen.shared.isDrawingOnCar)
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

    /// Below these a frame's change is too small to see, as rates: about 7 cm a second on the
    /// ground (in degrees of latitude and longitude), 6 a second of turn, pitch (degrees) and
    /// padding (points) together, and 0.03 zoom levels a second (2% of scale). Rates, because
    /// per-frame amounts halve when the frame rate doubles: measured per frame, a slow creep or
    /// the tail of an ease passed for still at 120 Hz that moved visibly at 60, and the link
    /// paused with the camera still on its way. Zoom has its own: lumped in with degrees, a
    /// zoom still changing by a level a second counted as still.
    nonisolated static let stillMovedDegreesPerSecond = 6e-7
    nonisolated static let stillTurnedPerSecond = 6.0
    nonisolated static let stillZoomPerSecond = 0.03

    /// True when nothing visible is changing: this frame's movement, turn and zoom, over `dt`,
    /// are below the still rates, and the camera has reached its bearing, pitch and padding
    /// (`settled`), so an ease that has slowed to a crawl isn't paused short of where it was
    /// going. (A zoom's ease is judged by its rate alone: below 0.03 a second the rest of the
    /// way can't be seen, and the car's slow zoom, which settles over seconds, isn't drawn for
    /// ten more seconds to close the last hundredth.)
    nonisolated static func isStill(moved degrees: Double, turned: Double, zoomed: Double = 0, dt: Double,
                                    settled: Bool = true) -> Bool {
        let seconds = max(dt, 1.0 / 240)
        return settled && degrees / seconds < stillMovedDegreesPerSecond && turned / seconds < stillTurnedPerSecond
            && zoomed / seconds < stillZoomPerSecond
    }

    /// Whether the camera is close enough to its target to count as there: half a degree of
    /// bearing and pitch and a point of padding.
    nonisolated static func isSettled(bearingError: Double, pitchError: Double, paddingError: Double) -> Bool {
        bearingError < 0.5 && pitchError < 0.5 && paddingError < 1
    }

    /// The shortest way round between two bearings, 0...180.
    nonisolated static func angleBetween(_ a: Double, _ b: Double) -> Double {
        abs((a - b).remainder(dividingBy: 360))
    }

    /// Whether the glide is running on this map and feed.
    func isRunning(on map: MapboxMap, feed: MapboxPuckFeed) -> Bool {
        link != nil && self.map === map && self.feed === feed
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
        // A new trip starts afresh: never drawn on the last one's road.
        dot = BlueDot(keepsToPath: keepsToPath)
        offset = (0, 0)
        recenterOrigin = nil
    }

    func setFix(_ state: MapboxPuckState?) {
        wake()
        guard let state else {
            dot.setFix(nil, now: CACurrentMediaTime())
            feed?.push(nil)
            return
        }
        if dot.setFix(state, now: CACurrentMediaTime()) {
            shownLat = dot.shown.latitude
            shownLon = dot.shown.longitude
            puckBearing = state.bearing ?? puckBearing
        }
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
        let before = (lat: shownLat, lon: shownLon, zoom: zoom, pitch: pitch, bearing: bearing,
                      puck: puckBearing, padding: padding)
        // Where the dot goes this frame: `BlueDot` (held to the road on the car's map, chasing
        // its prediction on the phone's; never back while the car may be moving).
        guard let frame = dot.frame(at: presentationTime, now: now, dt: dt) else { idle(link); return }
        let predictedBearing = dot.predictor.bearing(at: presentationTime)
        shownLat = frame.coordinate.latitude
        shownLon = frame.coordinate.longitude
        var pathBearing: Double?
        if let path = frame.path {
            // Crawling or stopped: straight ahead along the road, so a trip started at a
            // standstill faces the way it is about to go.
            let speed = frame.speed
            let ahead = speed >= 1.5 ? min(max(speed * 1.2, 12), 35) : 12
            pathBearing = path.bearing(from: frame.along - (speed >= 1.5 ? 0.3 * ahead : 0), to: frame.along + ahead) ?? bearing
        }

        // How far the camera still is from where it's going, for the idle check below.
        var settled = true
        if let target {
            var bearingError = 0.0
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
            if let b = courseUp ? (pathBearing ?? dot.predictor.cameraBearing(at: presentationTime) ?? predictedBearing ?? target.bearing) : target.bearing {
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
                bearingError = Self.angleBetween(b, bearing)
            }
            var paddingError = 0.0
            if let p = target.padding {
                let vertical = Double(abs(p.top - padding.top) + abs(p.bottom - padding.bottom))
                let horizontal = Double(abs(p.left - padding.left) + abs(p.right - padding.right))
                paddingError = vertical + horizontal
            }
            let pitchError: Double = target.pitch.map { abs($0 - pitch) } ?? 0
            settled = Self.isSettled(bearingError: bearingError, pitchError: pitchError, paddingError: paddingError)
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
        // Bearings the short way round: 359° to 1° is a 2° turn, not 358°.
        let turned = Self.angleBetween(bearing, before.bearing) + Self.angleBetween(puckBearing, before.puck)
            + abs(pitch - before.pitch) + paddingMoved
        // Not while the dot is still on its way somewhere with no new fix to wake the link: the
        // wait before settling back to a stopped car looks still, and a paused link would hold
        // the dot past the car until the next fix.
        if recenterOrigin == nil, !dot.isCorrecting, Self.isStill(moved: moved, turned: turned, zoomed: abs(zoom - before.zoom), dt: dt, settled: settled) {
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

/// The two reads of one base-map read (POIs, landmark icons), sent together and answered
/// once both are back. The POIs failing fails the read; the landmarks failing only says so
/// (`landmarksRead`), so earlier landmark sightings aren't retired. Main actor only, where the
/// map calls back.
@MainActor
final class MapboxQueryPair {
    var first: Cancelable?
    var second: Cancelable?
    var pois: Result<[StreetPlaceStyle.BaseLabel], any Error>?
    var landmarks: Result<[StreetPlaceStyle.BaseLabel], any Error>?
    private(set) var cancelled = false
    private var answered = false

    func cancel() {
        cancelled = true
        first?.cancel()
        second?.cancel()
    }

    /// Answers once both reads are in (and not after a cancel).
    func finish(_ done: MapboxBaseMapQuery.Answer) {
        guard !cancelled, !answered, let pois, let landmarks else { return }
        answered = true
        switch pois {
        case let .failure(error): done(.failure(error))
        case let .success(places):
            switch landmarks {
            case let .success(marks): done(.success(StreetPlaceStyle.BaseRead(labels: places + marks)))
            case .failure: done(.success(StreetPlaceStyle.BaseRead(labels: places, landmarksRead: false)))
            }
        }
    }
}

/// Reads the base map's place labels when the map settles, one read at a time. A read still out
/// when the camera moves, the style reloads or a newer read starts is dropped; one that fails
/// reports no ground (so earlier reads from further out stop counting) and no labels.
@MainActor
final class MapboxBaseMapQuery {
    /// Told on the main actor, with plain values.
    typealias Report = @MainActor @Sendable ([StreetPlaceStyle.BaseLabel], StreetPlaceStyle.Coverage) -> Void
    /// The camera's centre and distance, for the street search while the camera glides.
    typealias StreetCamera = @MainActor (CLLocationCoordinate2D, Double) -> Void
    /// The map was turned or tilted past what the latest read speaks for.
    typealias FillInsStale = @MainActor () -> Void
    /// Starts a read that answers once (the map calls back on the main thread; the answer hops
    /// to the main actor regardless) and returns how to cancel it.
    typealias Answer = @Sendable (Result<StreetPlaceStyle.BaseRead, any Error>) -> Void
    typealias Query = (@escaping Answer) -> (() -> Void)

    private var cancelPending: (() -> Void)?
    private var generation = 0
    /// Where and when the last read was started, for reading now and then while the camera
    /// follows the dot (the map never goes idle then).
    private var lastReadCenter: CLLocationCoordinate2D?
    private var lastReadZoom = 0.0
    private var lastReadBearing = 0.0
    private var lastReadPitch = 0.0
    private var lastSeenZoom = 0.0
    private var lastSeenBearing = 0.0
    private var lastSeenPitch = 0.0
    private var lastShapeChange: TimeInterval = -.greatestFiniteMagnitude
    private var owesRead = false
    private var latestContext: (size: CGSize, style: String, report: Report?, streetCamera: StreetCamera?,
                                fillInsStale: FillInsStale?)?
    /// The bearing and pitch of the last read that answered (what the fill-ins on show were
    /// chosen for), not the last one sent, which may have been dropped.
    private var answered: (bearing: Double, pitch: Double)?
    private var staleReported = false

    /// Bumped each time `answered` moves (a usable read landing, or a reset), so a stale signal
    /// raised against the old baseline doesn't put away the fill-ins the new one just chose. A
    /// failed read leaves it, so a stale signal it overtakes still lands.
    private var answers = 0

    /// Tells `deliver` (on the next turn, since the map reports from inside its own update) if
    /// the map has turned or tilted past what's on show, unless a read answers in between.
    func raiseStale(bearing: Double, pitch: Double, deliver: @escaping FillInsStale) {
        guard needsStaleReport(bearing: bearing, pitch: pitch) else { return }
        let token = answers
        Task { @MainActor [weak self] in
            guard let self, self.answers == token else { return }
            deliver()
        }
    }

    /// Whether the map is now turned or tilted past what the fill-ins on show were chosen for
    /// (or tilted past any held ground), the first time it is since that read answered.
    func needsStaleReport(bearing: Double, pitch: Double) -> Bool {
        guard !staleReported, let answered else { return false }
        let turn = abs((bearing - answered.bearing + 540).truncatingRemainder(dividingBy: 360) - 180)
        guard pitch > Self.maxHeldPitch || turn > StreetPlaceStyle.Coverage.bearingReach
                || abs(pitch - answered.pitch) > StreetPlaceStyle.Coverage.pitchReach else { return false }
        staleReported = true
        return true
    }
    private var lastMovingRead: TimeInterval = -.greatestFiniteMagnitude
    /// Bumped when the map's style reloads or the reader goes away: a wake-up scheduled before
    /// then belongs to a map that's gone.
    private var lifecycle = 0

    /// The camera moved. Moved by hand, a read still out describes a map that's gone. Gliding
    /// after the dot, there's no idle to wait for, so the labels are read every 1.5 s or so once
    /// the view has moved 40 pt, and a read in flight is let finish (it carries its own ground).
    /// `isWake`: an owed read coming back for itself, not the camera moving.
    func cameraMoved(on map: MapboxMap, size: CGSize, style: String, gliding: Bool, report: Report?,
                     streetCamera: StreetCamera? = nil, fillInsStale: FillInsStale? = nil, isWake: Bool = false) {
        let state = map.cameraState
        if !isWake { noteCameraMoved() }
        pitchChanged(to: state.pitch)
        // Turned or tilted past what the latest read speaks for, the fill-ins it chose are put
        // away at once (mid-gesture), not at the next read: Standard has laid its labels out
        // afresh, and one it now draws could otherwise be named twice. The next read brings them
        // back. (Zoom is handled by the layer's own zoom range.)
        if report != nil, let fillInsStale { raiseStale(bearing: state.bearing, pitch: state.pitch, deliver: fillInsStale) }
        guard report != nil else { reset(); return }
        guard gliding else { invalidate(); cancelOwedWake(); return }
        // What an owed wake-up uses when it comes: the latest, not what was current when it was set.
        latestContext = (size, style, report, streetCamera, fillInsStale)
        // System uptime: a clock change can't put off an owed read.
        let now = clock()
        // A zoom, turn or tilt on the way (a recentre, a follow-mode change) makes the read in
        // flight describe another map: it's dropped, and a new one is owed once the camera has
        // held still in those for a moment, wherever its centre is.
        if Self.drawnDifferently(state, zoom: lastReadZoom, bearing: lastReadBearing, pitch: lastReadPitch) {
            // Only the query out: a read still queued for the map to draw reads the live camera
            // when it goes, so it is the very read this turn needs, not one to drop with it.
            dropInFlight()
            owesRead = true
        }
        // Frame to frame: a heading-up map turns a little all the time, so only real turning counts.
        if Self.drawnDifferently(state, zoom: lastSeenZoom, bearing: lastSeenBearing, pitch: lastSeenPitch,
                                 slack: 0.02, bearingSlack: 0.5, pitchSlack: 0.5) {
            lastShapeChange = now
        }
        lastSeenZoom = state.zoom
        lastSeenBearing = state.bearing
        lastSeenPitch = state.pitch
        let moved = lastReadCenter.map { last -> Double in
            let at = map.point(for: last)
            return hypot(at.x - size.width / 2, at.y - size.height / 2)
        }
        guard Self.readsWhileGliding(sinceLast: now - lastMovingRead, movedPoints: moved,
                                     owed: owesRead, steadyFor: now - lastShapeChange) else {
            // Owed but not yet due: come back for it then, in case the camera says nothing more
            // (a short tilt, then only the dot's glide, which may not move the camera at all).
            if owesRead {
                wakeForOwedRead(at: min(max(lastMovingRead + 1.5, lastShapeChange + 0.3), max(lastMovingRead + 3, now)), map: map)
            }
            return
        }
        // Due, but the new ground's tiles are still coming in, or its labels are still being
        // placed (and fading in): a read now would find Standard's places missing and let Apple
        // name them, beside the labels that appear a moment later. Owed until the map has drawn.
        // One read queued at a time: it reads the live camera when the map has drawn, so another
        // request would only replace it with the same thing (and restart nothing).
        guard pendingFrameRead == nil else { return }
        owesRead = false
        cancelOwedWake()
        // The street search moves on with the camera too (it otherwise only hears at idle, which
        // never comes while following), so there are Apple places for the new ground to read.
        let distance = MapboxCameraBridge.distance(zoom: state.zoom, latitude: state.center.latitude, height: size.height)
        // On the next turn: the map reports from inside the update that moved it.
        if let streetCamera { Task { @MainActor in streetCamera(state.center, distance) } }
        // Tilted past what any ground vouches for, a read would only be dropped (`pitchChanged`),
        // which owes a fresh one on the way back down.
        if state.pitch > Self.maxHeldPitch { return }
        readWhenDrawn(from: map, size: size, style: style, report: report)
    }

    /// Comes back for an owed read at `due`, in case the camera says nothing more, with what's
    /// current then (`latestContext`), not what was current now.
    private func wakeForOwedRead(at due: TimeInterval, map: MapboxMap) {
        let generation = lifecycle
        scheduleOwedWake(at: due) { [weak self, weak map] in
            guard let self, let map, self.lifecycle == generation, let context = self.latestContext else { return }
            self.cameraMoved(on: map, size: context.size, style: context.style, gliding: true, report: context.report,
                             streetCamera: context.streetCamera, fillInsStale: context.fillInsStale, isWake: true)
        }
    }

    /// How long Standard's labels take to settle after their placement changes (placement, then
    /// the fade-in), before a read can trust what it sees.
    nonisolated static let placementSettle: TimeInterval = 0.35
    /// A map that keeps re-placing its labels (a heading-up map turning slowly) is read anyway
    /// after this long, as long as its tiles are all in.
    nonisolated static let placementPatience: TimeInterval = 3
    private var lastFrameFull = true
    /// When frames last became whole: the first full frame on new ground may come before its
    /// labels are placed, so it too has to be `placementSettle` old.
    private var fullSince: TimeInterval = -.greatestFiniteMagnitude
    private var lastPlacementChange: TimeInterval = -.greatestFiniteMagnitude
    private var deferredSince: TimeInterval?
    /// When the camera last moved, and when the map last finished a frame: a frame from before
    /// the move says nothing about the ground the camera now shows.
    private var lastCameraEvent: TimeInterval = -.greatestFiniteMagnitude
    private var lastFrameAt: TimeInterval = -.greatestFiniteMagnitude
    /// The read waiting for the map to draw what the camera now shows (`readWhenDrawn`).
    private var pendingFrameRead: (@MainActor () -> Void)?
    private var pendingSince: TimeInterval = 0
    private var freshFrameAfter: TimeInterval = -.greatestFiniteMagnitude
    private var settleWake: Task<Void, Never>?
    /// System uptime (a clock change can't move it); tests pass their own.
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    func noteCameraMoved(at time: TimeInterval? = nil) { lastCameraEvent = time ?? clock() }

    /// Each frame the map draws: whether it had all its data, and whether labels moved. A read
    /// waiting for the map to draw goes out from here once it has.
    func frameFinished(full: Bool, placementChanged: Bool, at time: TimeInterval? = nil) {
        let now = time ?? clock()
        // The first frame drawn after a change the read waits on (`afterNewFrame`) starts the
        // wait afresh: whole before the change says nothing about after it.
        let firstAfterChange = freshFrameAfter > -.greatestFiniteMagnitude
            && lastFrameAt <= freshFrameAfter && now > freshFrameAfter
        if full, !lastFrameFull || firstAfterChange { fullSince = now }
        lastFrameFull = full
        lastFrameAt = now
        if placementChanged { lastPlacementChange = now }
        firePendingFrameRead(at: now)
    }

    /// A read other than at idle (following, a retry, street places coming back on): sent once
    /// a frame drawn after the latest camera move had all its data and its labels have settled
    /// (`renderSettled`), so the read sees Standard's labels for the ground now on screen, not
    /// tiles still loading or labels still being placed. A later request replaces it.
    /// `afterNewFrame`: what's on screen is about to change with the camera still (Standard's
    /// places just turned back on), so only a frame drawn after this request counts, and nothing
    /// placed before it counts as settled.
    func requestFrameRead(afterNewFrame: Bool = false, _ perform: @escaping @MainActor () -> Void) {
        let now = clock()
        pendingFrameRead = perform
        pendingSince = now
        if afterNewFrame {
            freshFrameAfter = now
            lastPlacementChange = now
            deferredSince = nil
        }
        firePendingFrameRead(at: now)
    }

    /// The read at idle. Idle means drawn, except while Standard's places are just being turned
    /// back on (`afterNewFrame` still waiting): an idle reported before that change has drawn
    /// would read the old frame, so then it joins the wait instead of going ahead of it.
    func readAtIdle(from map: MapboxMap, size: CGSize, style: String, report: Report?) {
        if pendingFrameRead != nil, freshFrameAfter > -.greatestFiniteMagnitude {
            pendingFrameRead = { [weak self, weak map] in
                guard let self, let map else { return }
                self.read(from: map, size: size, style: style, report: report)
            }
            firePendingFrameRead(at: clock())
        } else {
            read(from: map, size: size, style: style, report: report)
        }
    }

    func readWhenDrawn(from map: MapboxMap, size: CGSize, style: String, report: Report?, isRetry: Bool = false,
                       afterNewFrame: Bool = false) {
        requestFrameRead(afterNewFrame: afterNewFrame) { [weak self, weak map] in
            guard let self, let map else { return }
            self.read(from: map, size: size, style: style, report: report, isRetry: isRetry)
        }
    }

    private func firePendingFrameRead(at now: TimeInterval) {
        guard let perform = pendingFrameRead else { return }
        // Only a frame drawn after the move (or the change the request waits on) says anything
        // about what's on screen now. With none, the read waits: the new ground goes without
        // fill-ins rather than being judged from an old frame.
        let drawnSince = max(lastCameraEvent, freshFrameAfter)
        if lastFrameAt > drawnSince, renderSettled(at: now) {
            cancelPendingFrameRead()
            perform()
            return
        }
        // A map that has stopped drawing (nothing moving, the labels just placed) sends no more
        // frames to come back on: look again once placement should have settled, for a while.
        // After that the read stays queued for the next frame.
        guard settleWake == nil, now < pendingSince + 2 * Self.placementPatience else { return }
        settleWake = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.placementSettle))
            guard !Task.isCancelled, let self else { return }
            self.settleWake = nil
            self.firePendingFrameRead(at: self.clock())
        }
    }

    private func cancelPendingFrameRead() {
        pendingFrameRead = nil
        freshFrameAfter = -.greatestFiniteMagnitude
        deferredSince = nil
        settleWake?.cancel()
        settleWake = nil
    }

    /// Whether a follow-mode read can go out now: the last frame was drawn with all its data and
    /// labels haven't moved for `placementSettle` (or have kept moving for `placementPatience`).
    /// A partly drawn map is never read: new ground then simply gets no fill-ins yet.
    func renderSettled(at now: TimeInterval) -> Bool {
        // Patience runs only once the tiles are in: it's for labels that keep moving, not for
        // a slow connection.
        guard lastFrameFull else { deferredSince = nil; return false }
        // Deadlines, not differences: `(t + 0.35) - t` can fall just short of 0.35.
        // And a microsecond's grace, so a wake-up due at exactly the deadline can't miss it by a hair.
        let at = now + 1e-6
        guard at >= fullSince + Self.placementSettle else { return false }
        if at >= lastPlacementChange + Self.placementSettle { deferredSince = nil; return true }
        let since = deferredSince ?? now
        deferredSince = since
        if at >= since + Self.placementPatience { deferredSince = nil; return true }
        return false
    }

    /// Whether the map is drawn differently from a given zoom, bearing and pitch (by more than
    /// a tenth of a zoom level, 5° of turn or 5° of tilt, or `slack` of each for frame to frame).
    nonisolated static func drawnDifferently(_ state: CameraState, zoom: Double, bearing: Double, pitch: Double,
                                             slack: Double? = nil, bearingSlack: Double? = nil,
                                             pitchSlack: Double? = nil) -> Bool {
        let turn = abs((state.bearing - bearing + 540).truncatingRemainder(dividingBy: 360) - 180)
        return abs(state.zoom - zoom) > (slack ?? 0.1) || turn > (bearingSlack ?? slack ?? 5)
            || abs(state.pitch - pitch) > (pitchSlack ?? slack ?? 5)
    }

    private var owedWake: Task<Void, Never>?
    private var owedWakeAt: TimeInterval?

    /// One wake-up for an owed read; a later camera event that changes when it's due replaces it.
    private func scheduleOwedWake(at due: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        if owedWake != nil, owedWakeAt == due { return }
        owedWake?.cancel()
        owedWakeAt = due
        owedWake = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(due - (self?.clock() ?? due), 0.01)))
            guard !Task.isCancelled, let self else { return }
            self.owedWake = nil
            self.owedWakeAt = nil
            work()
        }
    }

    private func cancelOwedWake() {
        owedWake?.cancel()
        owedWake = nil
        owedWakeAt = nil
    }

    /// While gliding: a read at most every 1.5 s, and only once the view has moved 40 pt from
    /// where the last one was taken (nil: no read yet), or when one is owed (a zoom, turn or
    /// tilt dropped the last) and the camera has kept its zoom, turn and tilt for 0.3 s, or,
    /// owed for 3 s, regardless (a heading-up map may never hold still that long).
    nonisolated static func readsWhileGliding(sinceLast: TimeInterval, movedPoints: Double?,
                                              owed: Bool = false, steadyFor: TimeInterval = .infinity) -> Bool {
        guard sinceLast >= 1.5 else { return false }
        if owed { return steadyFor >= 0.3 || sinceLast >= 3 || (movedPoints ?? .infinity) >= 40 }
        return (movedPoints ?? .infinity) >= 40
    }

    private var aboveHeldPitch = false

    /// Tilted past `maxHeldPitch`: a read in flight (or answered but not yet delivered) is
    /// dropped whatever the glide tolerance, since no ground it saw vouches for fill-ins now.
    /// Back at or below it, a fresh read is owed wherever the centre is.
    func pitchChanged(to pitch: Double) {
        let above = pitch > Self.maxHeldPitch
        if above { invalidate() }
        if aboveHeldPitch, !above { owesRead = true }
        aboveHeldPitch = above
    }

    /// The style reloaded or the reader went away: everything pending (a read, an owed wake-up)
    /// is dropped, and the next read starts from nothing.
    func reset() {
        lifecycle += 1
        invalidate()
        cancelOwedWake()
        latestContext = nil
        owesRead = false
        answered = nil
        answers += 1
        staleReported = false
        retries = 0
        deferredSince = nil
        pendingRetry = nil
    }

    /// Retries of a failed read at a camera that hasn't moved since, so one transient failure
    /// can't leave the fill-ins away on a still map (no idle comes, and a follow camera that
    /// holds its shape has no reason to read again). At most `maxRetries`, `retryDelay` doubling.
    nonisolated static let maxRetries = 3
    var retryDelay: TimeInterval = 1
    private var retries = 0
    private var retryTask: Task<Void, Never>?
    private var pendingRetry: (@MainActor () -> Void)?

    private func scheduleRetry(_ again: (@MainActor () -> Void)?) {
        guard let again, retries < Self.maxRetries else { return }
        let delay = retryDelay * pow(2, Double(retries))
        retries += 1
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            again()
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    /// The camera moved or the style changed: a read still out describes a map that's gone,
    /// and so does a retry of one that failed.
    func invalidate() {
        cancelRetry()
        cancelPendingFrameRead()
        dropInFlight()
    }

    /// Just the query out (its camera no longer matches), not a read still waiting to be sent.
    func dropInFlight() {
        guard let cancel = cancelPending else { return }
        cancelPending = nil
        generation += 1
        cancel()
    }

    /// `isRetry`: the same camera trying again after a failure (`scheduleRetry`); any other read
    /// is a new camera and starts the retry count afresh.
    func read(from map: MapboxMap, size: CGSize, style: String, report: Report?, isRetry: Bool = false) {
        if !isRetry { retries = 0 }
        // The follow path's cadence counts from when a read is actually sent.
        lastMovingRead = clock()
        let life = lifecycle
        let camera = map.cameraState
        lastReadCenter = camera.center
        lastReadZoom = camera.zoom
        lastReadBearing = camera.bearing
        lastReadPitch = camera.pitch
        owesRead = false
        cancelOwedWake()
        // The street search's own reach (`StreetPlacesViewModel.cameraChanged`), measured the
        // way `reportCamera` measures it.
        let distance = MapboxCameraBridge.distance(zoom: camera.zoom, latitude: camera.center.latitude, height: size.height)
        let view = CGRect(origin: .zero, size: size)
        let held = Self.heldGround(in: size, pitch: camera.pitch)
        func ground(_ rect: CGRect?) -> [CLLocationCoordinate2D] {
            guard let rect else { return [] }
            return [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                    CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)].map { map.coordinate(for: $0) }
        }
        let reach = MapboxCameraBridge.zoom(distance: StreetPlacesViewModel.maxCameraDistance, latitude: camera.center.latitude,
                                            height: size.height)
        read(distance: distance, bearing: camera.bearing, pitch: camera.pitch, zoom: camera.zoom, reachZoom: reach,
             style: style, report: report,
             // The live camera when it fires (a newer read, a gesture or a reset cancels it first).
             retry: { [weak self, weak map] in
                 guard let self, let map, self.lifecycle == life else { return }
                 self.readWhenDrawn(from: map, size: size, style: style, report: report, isRetry: true)
             },
             corners: { ground(held) },
             // Everything the labels were read over: tilted past 60° the top reaches the horizon.
             viewed: { ground(camera.pitch <= 60 ? view : held) },
             query: { done in
                 // Standard names places in two featuresets: its POIs, and the landmark buildings
                 // Explore draws as icons (a library, a tower) that Apple also lists. Both are sent
                 // in the same call, so both describe the same ground (the read's), and reported
                 // together once both are back.
                 let reads = MapboxQueryPair()
                 reads.first = map.queryRenderedFeatures(with: view, featureset: .standardPoi) { result in
                     reads.pois = result.map { pois in
                         pois.compactMap { poi -> StreetPlaceStyle.BaseLabel? in
                             guard let name = poi.name, !name.isEmpty else { return nil }
                             return StreetPlaceStyle.BaseLabel(name: name, coordinate: poi.coordinate, category: poi.maki)
                         }
                     }
                     reads.finish(done)
                 }
                 reads.second = map.queryRenderedFeatures(with: view, featureset: .standardLandmarkIcons) { result in
                     reads.landmarks = result.map { landmarks in
                         landmarks.compactMap { landmark -> StreetPlaceStyle.BaseLabel? in
                             guard let name = landmark.name, !name.isEmpty,
                                   let at = Self.anchor(of: landmark.geometry) else { return nil }
                             return StreetPlaceStyle.BaseLabel(name: name, coordinate: at, isLandmark: true)
                         }
                     }
                     reads.finish(done)
                 }
                 return { reads.cancel() }
             })
    }

    /// Where a landmark stands: its point, or the middle of its outline.
    nonisolated static func anchor(of geometry: Geometry) -> CLLocationCoordinate2D? {
        switch geometry {
        case let .point(point): return point.coordinates
        case let .polygon(polygon):
            guard var ring = polygon.coordinates.first, !ring.isEmpty else { return nil }
            // A ring ends where it starts: count that corner once.
            if ring.count > 1, let first = ring.first, let last = ring.last,
               first.latitude == last.latitude, first.longitude == last.longitude { ring.removeLast() }
            return CLLocationCoordinate2D(latitude: ring.map(\.latitude).reduce(0, +) / Double(ring.count),
                                          longitude: ring.map(\.longitude).reduce(0, +) / Double(ring.count))
        default: return nil
        }
    }

    /// Tilted further than this, no ground vouches for fill-ins (`heldGround`), so none show.
    nonisolated static let maxHeldPitch = 60.0

    /// The part of the view whose labels a read vouches for. Tilted, the top of the screen
    /// reaches far off where Standard thins its places to a few, so only the nearer part counts;
    /// tilted further still, even that can reach past the horizon, where there's no ground to
    /// project, so none does. Kept 30 pt in from the edges, so a shop whose Mapbox label sits
    /// just off screen (and so went unread) isn't named by Apple until the map settles with it
    /// in view.
    nonisolated static func heldGround(in size: CGSize, pitch: Double) -> CGRect? {
        if pitch > maxHeldPitch { return nil }
        let view = pitch > 20
            ? CGRect(x: 0, y: size.height * 0.35, width: size.width, height: size.height * 0.65)
            : CGRect(origin: .zero, size: size)
        let inset = view.insetBy(dx: min(30, view.width / 4), dy: min(30, view.height / 4))
        return inset.isEmpty ? nil : inset
    }

    /// The read itself, with the map's parts passed in so it can be tested without one.
    func read(distance: Double, bearing: Double = 0, pitch: Double = 0, zoom: Double = 17, reachZoom: Double = 0,
              style: String, report: Report?, retry: (@MainActor () -> Void)? = nil,
              corners: () -> [CLLocationCoordinate2D], viewed: (() -> [CLLocationCoordinate2D])? = nil, query: Query) {
        invalidate()
        generation += 1
        pendingRetry = nil
        guard let report, distance <= StreetPlacesViewModel.maxCameraDistance else { return }
        // Kept here, not captured by the answer (which may run off the main actor and can't hold
        // the map): only this read's answer gets past the generation check to use it.
        pendingRetry = retry
        let held = corners()
        let sent = clock()
        let seenGround = viewed?() ?? held
        let area = StreetPlaceStyle.Coverage(corners: held, viewed: seenGround, distance: distance, bearing: bearing,
                                             pitch: pitch, zoom: zoom, reachZoom: reachZoom, style: style, readAt: sent)
        let areaWithoutLandmarks = StreetPlaceStyle.Coverage(
            corners: held, viewed: seenGround, distance: distance, bearing: bearing, pitch: pitch, zoom: zoom,
            reachZoom: reachZoom, style: style, landmarksRead: false, readAt: sent)
        let failed = StreetPlaceStyle.Coverage(corners: [], distance: distance, bearing: bearing, pitch: pitch,
                                               zoom: zoom, reachZoom: reachZoom, style: style, readAt: sent)
        let mine = generation
        // Held strongly until the read ends or is dropped: the query lives as long as the map.
        cancelPending = query { @Sendable result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.generation == mine else { return }
                    self.cancelPending = nil
                    // Only a read with ground to vouch for fill-ins sets what's on show; a failed
                    // or groundless one leaves the earlier baseline (and any report owed on it).
                    if case .success = result, area.corners.count >= 3 {
                        self.answers += 1
                        self.answered = (bearing, pitch)
                        self.staleReported = false
                    }
                    switch result {
                    case let .success(read):
                        report(read.labels, read.landmarksRead ? area : areaWithoutLandmarks)
                        // Only a whole read ends the retries. One whose landmark half failed still
                        // names what it can, and tries again for the rest (landmark-like Apple
                        // places wait on it).
                        if read.landmarksRead { self.retries = 0 } else { self.scheduleRetry(self.pendingRetry) }
                    case .failure:
                        report([], failed)
                        self.scheduleRetry(self.pendingRetry)
                    }
                }
            }
        }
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

/// Bumped by every read of Mapbox's indoor metadata; a reply that comes back after a later read
/// started is dropped, so metadata for where the camera was can't be reported as where it is now.
/// One counter for the app: there is a single map surface (MapScreen's); a second one would need
/// its own.
private let indoorReads = ReadTurns()

/// The same for the probes of our venue (`MapboxIndoorProbe`).
@MainActor
private enum IndoorProbeGeneration {
    static var current = 0
}

/// Where the Mapbox wordmark and (i) sit during a trip.
enum MapOrnamentLayout {
    /// Whether a window's trailing inset is iPhone Duo's status column: a column runs down one
    /// side only, while a phone on its side reserves the same inset both sides (the notch or
    /// Dynamic Island's, mirrored). Physical sides, read from the window, so it holds closed and
    /// open, upright and on its side, and follows the column coming and going.
    static func hasStatusColumn(safeLeading: CGFloat, safeTrailing: CGFloat) -> Bool {
        safeTrailing > 20 && safeTrailing - safeLeading > 20
    }

    /// How much of the map view's trailing inset is the status column: all of it, or none.
    static func statusColumnInset(safeLeading: CGFloat, safeTrailing: CGFloat) -> CGFloat {
        hasStatusColumn(safeLeading: safeLeading, safeTrailing: safeTrailing) ? safeTrailing : 0
    }

    /// How far the status column's clock and signal ring are centred in from the window's
    /// trailing edge, closed and open. The trip buttons stand on that line, under them.
    static let statusColumnCentreInset: CGFloat = 48
    /// The trip buttons' trailing margin inside the safe area where there's no status column.
    static let buttonColumnMargin: CGFloat = 16

    /// How far in from the window's trailing edge a column of buttons' trailing edge sits:
    /// centred on the status column where there is one (however much of the edge the column's
    /// safe area reserves, which differs between phones), else `margin` inside the safe area.
    static func buttonColumnTrailing(statusColumn: Bool, safeTrailing: CGFloat, buttonSize: CGFloat,
                                     margin: CGFloat = buttonColumnMargin) -> CGFloat {
        statusColumn ? statusColumnCentreInset - buttonSize / 2 : safeTrailing + margin
    }

    /// How far a column of `width` pads past its overlay's trailing edge (negative) to stand
    /// centred on the status column, from an overlay inset `overhang` from the window's edge
    /// with `margin` of its own padding: the reach across both, less the column's own inset.
    static func statusColumnPadding(width: CGFloat, overhang: CGFloat, margin: CGFloat) -> CGFloat {
        statusColumnCentreInset - width / 2 - overhang - margin
    }

    /// Whether the browsing credits go in the bottom-right corner, under the location and
    /// map-mode column, on a wide window with a card up. Only where that corner is free: past
    /// a card docked down the leading edge (the open Duo on its side, where bottom left they
    /// floated in the middle of the map beside the card), or above a bottom sheet spanning an
    /// upright window (the open Duo upright, where they ride on it). A card centred along the
    /// bottom of a window on its side (an iPhone in landscape) covers that corner: there they
    /// stay bottom left, beside it. Not with the card at full height, where the column hugs
    /// the top of the window and the credits ride the card's edge beside it, nor with the
    /// keyboard up, where the credits rise above the keyboard and the column needn't follow.
    /// Turned the other way, a column down the leading edge isn't one (`hasStatusColumn`): the
    /// buttons then keep their margin inside the safe area, which is where they always were.
    static func browsingCreditsInCorner(isWide: Bool, hasCard: Bool, dockedLeading: Bool,
                                        windowDocksCards: Bool, fullHeightCard: Bool = false,
                                        keyboardUp: Bool = false) -> Bool {
        isWide && hasCard && !fullHeightCard && !keyboardUp && (dockedLeading || !windowDocksCards)
    }

    /// How far a trailing column rises off its usual bottom to leave the corner credits room
    /// beneath it: the wordmark's ~22pt and the (i) button's 44pt frame, less what overlaps.
    static let cornerCreditsLift: CGFloat = 44

    /// How far the trip overlay must reach past its own trailing edge to stand the buttons on the
    /// status column: the gap between it (laid out inside the safe area) and the window's edge.
    static func statusColumnOverhang(windowWidth: CGFloat, overlayMaxX: CGFloat) -> CGFloat {
        max(0, windowWidth - overlayMaxX)
    }

    /// Whether the trip credits go bottom left, above the recenter button, instead of the
    /// trailing side: an upright phone (not a wide window), not on a transit trip (whose credits
    /// stand on its card), with the trip buttons standing on the trip bar on the right (not on
    /// iPhone Duo's status column). There, above the right-hand column, they floated partway up
    /// the map; the bottom-left corner above the recenter button mirrors that column and is
    /// clear of the street-name pill (centred, level with the recenter button) and the trip bar.
    static func tripCreditsAboveRecenter(isWide: Bool, onTransitCard: Bool, buttonsOnBar: Bool) -> Bool {
        !isWide && !onTransitCard && buttonsOnBar
    }

    /// The recenter button's own height, 48pt, which the credits stand on, with a gap.
    static func recenterCreditsBottom(buttonBottom: CGFloat, buttonHeight: CGFloat = 48) -> CGFloat {
        buttonBottom + buttonHeight + 8
    }

    /// Leading margins in Mapbox's safe-area space: the wordmark's left edge on the recenter
    /// button's (16pt in, the trip overlay's margin), the (i) button past the ~84pt wordmark.
    static let recenterCreditsMargins: (wordmark: CGFloat, attribution: CGFloat) = (16, 100)

    /// The (i) button's 44pt frame centres a ~22pt glyph: its visible trailing edge is this far in.
    static let attributionGlyphInset: CGFloat = 11
    /// The wordmark's margin past the (i) button's: the button's 44pt and a 2pt gap.
    static let wordmarkBesideAttribution: CGFloat = 46

    /// The corner credits' trailing margins (wordmark, then (i) button) in Mapbox's safe-area
    /// space: the (i) glyph's trailing edge lines up with the trip buttons' trailing edge
    /// (`columnTrailing`, from the window's edge), plus `beside` when they stand next to the
    /// buttons rather than above or below them. `safeTrailing` is the map's trailing inset.
    static func cornerCreditsMargins(columnTrailing: CGFloat, beside: CGFloat,
                                   safeTrailing: CGFloat) -> (wordmark: CGFloat, attribution: CGFloat) {
        let attribution = max(4, columnTrailing - attributionGlyphInset) + beside - safeTrailing
        return (attribution + wordmarkBesideAttribution, attribution)
    }

    /// Whether a change of the directions card's detent should frame the whole route again:
    /// any change that gives the map more room (down from full height, or to collapsed), and
    /// lifting it from collapsed back to rest. Not going up to full height, where nothing fits.
    static func detentChangeRefitsRoute(from old: PresentationDetent, to new: PresentationDetent) -> Bool {
        let directions: Set<PresentationDetent> = [.large, .directionsRest, .directionsCollapsed]
        guard directions.contains(old), directions.contains(new), new != .large, old != new else { return false }
        return old == .large || new == .directionsCollapsed || old == .directionsCollapsed
    }

    /// Whether a window docks the search card down a side (iOS 27's leading placement): one
    /// wider than tall, or one wide enough whatever its shape (an iPad held upright). Only the
    /// open Duo held upright (669 wide) is wide yet gets a bottom sheet. Used before the card
    /// has been measured, and to rule out a narrow upright window's reading.
    static func windowDocksCards(width: CGFloat, height: CGFloat) -> Bool {
        width > height || width >= 700
    }

    /// How far in from a side edge a docked card may start: its own margin (about 12pt) plus
    /// a landscape safe area.
    static let dockedEdgeTolerance: CGFloat = 40

    /// Whether a framed route is framed again for a new layout: only while directions show a
    /// framed route, not following the dot, and not once the map has been moved off it.
    static func layoutRefitApplies(refits: Bool, framed: Bool, followsPuck: Bool, movedSinceFit: Bool) -> Bool {
        refits && framed && !followsPuck && !movedSinceFit
    }

    /// The padding a route is framed inside, kept to leave at least `minimumBand` points of map
    /// each way. The leading card's reach goes on the physical side it sits on.
    /// `trailing` is what stands over the map on the other side (a column of buttons).
    static func fitPadding(top: CGFloat, bottom: CGFloat, side: CGFloat, leading: CGFloat, trailing: CGFloat = 0,
                           rightToLeft: Bool, size: CGSize, minimumBand: CGFloat = 120) -> UIEdgeInsets {
        let bottom = max(0, min(bottom, size.height - top - minimumBand))
        let covered = min(side + leading, max(side, size.width - side - minimumBand))
        let far = min(side + trailing, max(side, size.width - covered - minimumBand))
        return UIEdgeInsets(top: top, left: rightToLeft ? far : covered,
                            bottom: bottom, right: rightToLeft ? covered : far)
    }

    /// How far a card docked down one side reaches into the window, from its frame in window
    /// space: its trailing edge when it sits on the left, the window's width less its leading
    /// edge when on the right. That holds whichever way right-to-left frames come back, and
    /// it is capped at three quarters of the window so a bad reading can't cover the map.
    /// A card that isn't docked down a side reaches nowhere sideways: on an upright window iOS
    /// gives a bottom sheet (the open Duo held upright measured nearly full width), and on any
    /// window a card spanning nearly the whole width is one.
    /// Docked means hugging a side edge, within `dockedEdgeTolerance` (its margin plus a safe
    /// area); a sheet inset from both edges is a bottom sheet, however off-centre it sits.
    /// `sideInset` is the window's larger horizontal safe-area inset: on a Pro iPhone on its
    /// side the Dynamic Island's 62pt puts a docked card's edge 60-75pt in, so the tolerance is
    /// that inset plus a margin, and never less than `dockedEdgeTolerance`.
    static func dockedCardReach(frame: CGRect, windowWidth: CGFloat, windowHeight: CGFloat,
                                sideInset: CGFloat = 0) -> CGFloat {
        guard windowWidth > 0, frame.width > 0, windowDocksCards(width: windowWidth, height: windowHeight),
              frame.width < windowWidth * 0.9 else { return 0 }
        let tolerance = max(dockedEdgeTolerance, sideInset + 24)
        let reach: CGFloat
        if frame.minX <= tolerance {
            reach = frame.maxX
        } else if frame.maxX >= windowWidth - tolerance {
            reach = windowWidth - frame.minX
        } else {
            return 0
        }
        return (min(max(0, reach), windowWidth * 0.75) / 4).rounded() * 4
    }

    /// Where the bottom-right trip credits sit, measured up from the map's bottom safe area,
    /// or nil to ride just above the driving bar. A wide window has an empty bottom-right corner
    /// beside the trip bar or the transit card, which share a width; elsewhere a transit card
    /// spans the bottom, so the wordmark and the 44pt (i) button clear its top (`transitCardTop`,
    /// in the same safe-area space).
    /// On a wide window the trip bar is `tripBarWidth` wide in the bottom-leading corner, so the
    /// corner credits only fit beside it with room for the wordmark and (i) (about 140pt from
    /// the trailing edge) and a gap; on a narrower wide window they ride above the bar.
    /// Riding above the bar, they would sit beside the bottom trip button, under it on a narrow
    /// iPhone (the wordmark ran under the report button), so with the buttons standing on the
    /// bar (`buttonColumnTop`, the top of the column in the same space) they sit on top of it.
    static func tripCreditsBottom(isWide: Bool, windowWidth: CGFloat, tripBarWidth: CGFloat,
                                  transitCardTop: CGFloat?, buttonColumnTop: CGFloat? = nil) -> CGFloat? {
        if tripCreditsBesideBar(isWide: isWide, windowWidth: windowWidth, tripBarWidth: tripBarWidth) { return 8 }
        if let transitCardTop { return transitCardTop + 8 }
        return buttonColumnTop.map { $0 + 8 }
    }

    /// Whether the trip buttons stand in the corner beside the trip bar or transit card, not on
    /// top of it: a phone on its side has no height for them there, but width to spare.
    static func tripButtonsBesideBar(isWide: Bool, windowWidth: CGFloat, tripBarWidth: CGFloat,
                                     buttonColumnWidth: CGFloat) -> Bool {
        isWide && windowWidth >= tripBarWidth + buttonColumnWidth + 12
    }

    /// Their trailing margin there: the usual one, or what the closed Duo's 594pt leaves.
    static func tripButtonsBesideBarTrailing(windowWidth: CGFloat, tripBarWidth: CGFloat, buttonColumnWidth: CGFloat) -> CGFloat {
        min(buttonColumnMargin, max(0, windowWidth - tripBarWidth - buttonColumnWidth))
    }

    /// Room under trip buttons standing beside the bar: over the credits where those share the
    /// corner (8pt up and 44pt tall), else a margin.
    static func tripButtonsBesideBarBottom(creditsBeside: Bool) -> CGFloat { creditsBeside ? 60 : 16 }

    /// Whether the trip credits fit in the corner beside the trip bar or transit card.
    static func tripCreditsBesideBar(isWide: Bool, windowWidth: CGFloat, tripBarWidth: CGFloat) -> Bool {
        isWide && windowWidth >= tripBarWidth + 8 + cornerCreditsFootprint
    }

    /// On a transit trip the credits stand on the card at the same height as the trip
    /// buttons, whose column runs `buttonColumnWidth` in from the trailing edge at a 16pt
    /// margin; the 44pt (i) sat under it. They start past that column, which keeps them clear
    /// of the recenter button on the leading side too. Elsewhere they sit below the buttons.
    static func tripCreditsTrailingInset(onTransitCard: Bool, buttonsBeside: Bool,
                                         buttonColumnWidth: CGFloat) -> CGFloat {
        onTransitCard && buttonsBeside ? buttonColumnWidth + 16 : 0
    }

    /// How far in from the trailing edge the trip credits reach: the wordmark's 54pt margin
    /// and its ~85pt width.
    static let cornerCreditsFootprint: CGFloat = 140

    /// How far the bottom-left credits rise above a software keyboard on a wide window, where
    /// the map stays live beside the search panel but the keyboard spans the whole width.
    /// `bottomInset` is the screen's bottom safe area, which grows by the keyboard;
    /// `keyboardFreeBottomInset` is the same inset with the keyboard ignored, which is what the
    /// map's ornaments are already placed above. Narrow windows and trips are left alone: the
    /// search page covers the whole map there, and a trip has no keyboard.
    static func keyboardLift(bottomInset: CGFloat, keyboardFreeBottomInset: CGFloat,
                             isWide: Bool, isNavigating: Bool) -> CGFloat {
        guard isWide, !isNavigating else { return 0 }
        let overlap = bottomInset - keyboardFreeBottomInset
        return overlap > 1 ? overlap + 8 : 0
    }

    /// How far right of the leading edge the bottom-left credits start on a wide window: past
    /// the search panel, or past a card docked down the leading edge (`measuredCardEdge`, where
    /// it ends). Before the card has been measured, `fallbackCardEdge` stands in, so the first frame isn't drawn underneath it.
    static func leadingInset(isWide: Bool, isNavigating: Bool, searchPanelWidth: CGFloat?,
                             hasDockedCard: Bool, measuredCardEdge: CGFloat?,
                             fallbackCardEdge: CGFloat) -> CGFloat {
        guard isWide, !isNavigating else { return 0 }
        if let searchPanelWidth { return searchPanelWidth + 16 }
        if hasDockedCard {
            let edge = measuredCardEdge ?? fallbackCardEdge
            return edge > 0 ? edge + 8 : 0
        }
        return 0
    }

}

/// The one route fit owed once the sheet settles: asked for by a detent change (an explicit
/// fit, which also brings a panned map back) or by a rotation or fold (a layout refit, which
/// leaves a panned map alone). Made when the sheet's settled height lands, or at a deadline
/// if it never changes, and only once per settle.
struct PendingRouteFit: Equatable {
    enum Kind: Int, Comparable {
        case layout, explicit
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }

    private(set) var pending: Kind?
    private(set) var requestedAt: Date?
    /// A height is settling right now; its settle, not the deadline, makes the fit.
    private(set) var heightSettling = false

    mutating func heightStartedSettling() { heightSettling = true }

    /// A settle under way was dropped without landing: the deadline makes the fit after all.
    mutating func heightSettleAbandoned() { heightSettling = false }

    /// The fallback deadline passed: the fit to make, unless a height is still settling (then
    /// the settle makes it, so a slow sheet isn't framed at its old height).
    mutating func deadline(at time: Date) -> Kind? {
        guard !heightSettling else { return nil }
        return settle(measuredAt: time)
    }

    mutating func request(_ kind: Kind, at time: Date) {
        pending = max(pending ?? kind, kind)
        requestedAt = time
    }

    /// The sheet has settled on a height it reached at `measuredAt`: the fit to make now, if
    /// one is owed. A settle on a reading taken before the request (one already under way when
    /// the detent changed) is the old layout's and is ignored. Cleared once taken.
    mutating func settle(measuredAt: Date) -> Kind? {
        heightSettling = false
        guard let pending, let requestedAt, measuredAt >= requestedAt else { return nil }
        self.pending = nil
        self.requestedAt = nil
        return pending
    }

    mutating func cancel() {
        pending = nil
        requestedAt = nil
    }
}

/// How the roads look round an airport's open floor plans (`MapboxMapSurface.airportRoads`).
enum AirportRoads { case day, night }
