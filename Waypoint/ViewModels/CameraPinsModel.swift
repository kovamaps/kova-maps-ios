import CoreLocation
import Foundation
import Observation

/// One camera pin on the map. Cameras on one corner that a driver would call one thing (the
/// red-light and the speed camera of a junction, a pole's two directions) share a pin.
struct CameraPinSpot: Equatable, Sendable {
    var ids: Set<UUID>
    let latitude: Double
    let longitude: Double
    var type: SpeedCamera.CameraType
    var maxSpeedKph: Int?

    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}

/// Which enforcement cameras the map marks: those along the route being previewed or driven, or
/// those around the map while it is being looked at.
///
/// Read from the cameras on the phone only (the bundle, and the areas a drive has fetched), so
/// looking at a map sends nothing anywhere.
@Observable
@MainActor
final class CameraPinsModel {
    enum Scope: Equatable, Sendable {
        case off
        case around(CameraBox)
        /// A route's id and geometry revision stand for its line.
        case route(id: UUID, revision: Int?)
    }

    private(set) var pins: [CameraPinSpot] = [] {
        didSet { if pins != oldValue { revision &+= 1 } }
    }
    /// Changes exactly when `pins` does.
    private(set) var revision = 0

    @ObservationIgnored private let bundle: @Sendable () -> SpeedCameraBundle
    /// What was last asked for.
    var scope: Scope { asked?.scope ?? .off }
    @ObservationIgnored private var asked: (scope: Scope, held: Int)?
    @ObservationIgnored private(set) var work: Task<Void, Never>?

    init(bundle: @escaping @Sendable () -> SpeedCameraBundle = { .shared }) { self.bundle = bundle }

    /// Farthest out the browsing map still marks cameras. Driving is the map for roads, so it
    /// marks them from a neighbourhood away; the others only at street level, and Transit never.
    nonisolated static func maxDistance(_ mode: MapMode) -> CLLocationDistance {
        switch mode {
        case .driving: 7_000
        case .explore, .satellite: 3_000
        case .transit: 0
        }
    }

    /// What to mark round a browsing camera: a box wider than the screen, moved only once the map
    /// nears its edge, so a pan isn't a new search every settle.
    nonisolated static func browseScope(center: CLLocationCoordinate2D?, distance: CLLocationDistance?, mode: MapMode,
                                        current: Scope) -> Scope {
        guard let center, let distance, CLLocationCoordinate2DIsValid(center), distance <= maxDistance(mode) else { return .off }
        let visible = max(distance, 1_000)
        if case let .around(box) = current {
            let near = CameraBox(around: center, metres: visible)
            if box.south <= near.south, box.north >= near.north, box.west <= near.west, box.east >= near.east { return current }
        }
        return .around(CameraBox(around: center, metres: visible * 1.8))
    }

    /// How far from the route's line a camera may stand and be marked on it.
    nonisolated static let routeReach = CameraAlertCenter.cameraOnRouteMetres

    /// `line` is read only when the scope is a new route. `held` is what the drive has fetched:
    /// a live answer, so in its areas it stands in for the bundle.
    func show(_ scope: Scope, line: @autoclosure () -> [CLLocationCoordinate2D] = [], held service: SpeedCameraService) {
        guard asked?.scope != scope || asked?.held != service.revision else { return }
        asked = (scope, service.revision)
        work?.cancel()
        if scope == .off { pins = []; work = nil; return }
        let line = line(), held = service.cameras.filter { CameraAlertGroup($0.type) == .enforcement }, keys = service.heldAreaKeys
        let bundle = bundle
        work = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let search = Task.detached(priority: .userInitiated) {
                // Panned on before it got its turn: nobody is waiting for these.
                Task.isCancelled ? [] : Self.pins(scope, line: line, held: held, heldAreas: keys, bundle: bundle())
            }
            let found = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
            guard !Task.isCancelled else { return }
            self?.pins = found
        }
    }

    nonisolated static func pins(_ scope: Scope, line: [CLLocationCoordinate2D], held: [SpeedCamera], heldAreas: [String],
                                 bundle: SpeedCameraBundle) -> [CameraPinSpot] {
        let box: CameraBox
        switch scope {
        case .off: return []
        case .around(let around): box = around
        case .route:
            guard line.count > 1, let along = CameraBox(line: line, margin: 200) else { return [] }
            box = along
        }
        func unheld(_ camera: SpeedCamera) -> Bool {
            !heldAreas.contains { SpeedCameraService.areaContains($0, camera.coordinate) }
        }
        var cameras = held.filter { box.contains($0.coordinate) }
        let world = bundle.cameras(in: box).filter(unheld), city = bundle.citySites(in: box).filter(unheld)
        // Nobody is waiting any more: placing a whole route's cameras is the slow part.
        guard !Task.isCancelled else { return [] }
        // Off the route first: on a long one the box holds a whole region's cameras.
        if case .route = scope {
            let index = RouteSegmentIndex(line, reach: routeReach)
            func onRoute(_ camera: SpeedCamera) -> Bool {
                index.metresOff(camera.coordinate) <= routeReach && passes(line, camera)
            }
            cameras = cameras.filter(onRoute)
                + SpeedCameraService.addingOfficial(city.filter(onRoute), to: world.filter(onRoute), within: SpeedCameraService.cityReach)
        } else {
            cameras += SpeedCameraService.addingOfficial(city, to: world, within: SpeedCameraService.cityReach)
        }
        if case .around = scope { return merged(cameras, junction: CameraAlertCenter.sameJunctionMetres) }
        return merged(cameras)
    }

    /// Whether the line goes by a camera the way it watches. Only for one whose source names its
    /// traffic; the rest are marked either way.
    nonisolated static func passes(_ line: [CLLocationCoordinate2D], _ camera: SpeedCamera) -> Bool {
        guard camera.watchesNamedTraffic, !camera.isOmnidirectional else { return true }
        let measure = RouteLineMeasure(line)
        return (0..<(line.count - 1)).contains { i in
            measure.metresOff(camera.coordinate, nearestOf: CollectionOfOne(i)) <= routeReach
                && SpeedCameraAlertEvaluator.watches(camera, course: RadarGeometry.bearing(from: line[i], to: line[i + 1]), within: 60)
        }
    }

    /// Cameras this close are one pin.
    nonisolated static let oneSpotMetres = 25.0

    /// `junction`: how close cameras of one kind are one pin. Wider round a browsing map, where a
    /// light watched from every approach is one place; a driven route keeps each where it stands.
    nonisolated static func merged(_ cameras: [SpeedCamera], junction: Double = oneSpotMetres) -> [CameraPinSpot] {
        var spots: [CameraPinSpot] = []
        // By cell, so a city's worth is compared only with its neighbours.
        struct Cell: Hashable { let x: Int, y: Int }
        let size = 0.0012
        func cell(_ c: CLLocationCoordinate2D) -> Cell { Cell(x: Int((c.longitude / size).rounded(.down)), y: Int((c.latitude / size).rounded(.down))) }
        var filed: [Cell: [Int]] = [:]
        // In id order, so the same cameras make the same pins whichever source came first.
        for camera in cameras.sorted(by: { $0.id.uuidString < $1.id.uuidString }) where CLLocationCoordinate2DIsValid(camera.coordinate) {
            let at = cell(camera.coordinate)
            let match = (-1...1).lazy.flatMap { dx in (-1...1).lazy.flatMap { dy in filed[Cell(x: at.x + dx, y: at.y + dy)] ?? [] } }
                .first { joins(spots[$0], camera, junction: junction) }
            if let match {
                spots[match].ids.insert(camera.id)
                if spots[match].type != camera.type { spots[match].type = .redLightSpeed }
                if spots[match].maxSpeedKph == nil { spots[match].maxSpeedKph = camera.maxSpeedKph }
            } else {
                filed[at, default: []].append(spots.count)
                spots.append(CameraPinSpot(ids: [camera.id], latitude: camera.coordinate.latitude, longitude: camera.coordinate.longitude,
                                           type: camera.type, maxSpeedKph: camera.maxSpeedKph))
            }
        }
        return spots
    }

    private nonisolated static func joins(_ spot: CameraPinSpot, _ camera: SpeedCamera, junction: Double) -> Bool {
        let fixed: Set<SpeedCamera.CameraType> = [.fixedRadar, .redLight, .redLightSpeed]
        guard spot.type == camera.type || (fixed.contains(spot.type) && fixed.contains(camera.type)) else { return false }
        return RadarGeometry.distance(from: spot.coordinate, to: camera.coordinate) <= (spot.type == camera.type ? max(junction, oneSpotMetres) : oneSpotMetres)
    }
}
