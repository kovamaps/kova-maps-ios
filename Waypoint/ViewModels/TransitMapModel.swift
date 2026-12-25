import CoreLocation
import Foundation
import MapboxMaps
import Observation

/// What the Transit map draws, compared by revision so an unchanged set costs nothing.
struct TransitMapContent: Equatable {
    /// Built off the main thread and never changed after.
    struct Features: @unchecked Sendable {
        var lines: [Feature] = []
        var stations: [Feature] = []
        var entrances: [Feature] = []
    }

    var isOn = false
    var isDark = false
    var rail = Features()
    var railRevision = 0
    var buses: [Feature] = []
    var busRevision = 0
    /// The streets buses run on, with the routes on each.
    var busRoutes: [Feature] = []
    var busRouteRevision = 0
    /// Rails and stations by kind, for places we hold no lines for.
    var showsKinds = true
    /// Bus stops without their routes, likewise.
    var showsPlainBuses = true

    static func == (a: Self, b: Self) -> Bool {
        a.isOn == b.isOn && a.isDark == b.isDark && a.railRevision == b.railRevision && a.busRevision == b.busRevision
            && a.busRouteRevision == b.busRouteRevision
            && a.showsKinds == b.showsKinds && a.showsPlainBuses == b.showsPlainBuses
    }
}

/// A single lane for the atlas. A pan can cancel a city while it waits its turn.
/// No suspension between the check and the end of the unpack, even across mode changes.
private actor TransitAtlasReader {
    func read<T: Sendable>(_ unpack: @Sendable () -> T?) -> T? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool(invoking: unpack)
    }
}

/// Keeps the Transit map's content for wherever it is looking: the cities that ship with the app
/// (`TransitAtlas`), New York's bus stops, and the lines and stops of our own tables
/// (`TransitDirectory`) where the app has no city.
@MainActor
@Observable
final class TransitMapModel {
    private(set) var content = TransitMapContent()
    /// The stations drawn, for VoiceOver, which cannot see a map layer.
    private(set) var stations: [TransitCity.Station] = []
    /// The bus stops nearest the middle of the map while they are drawn, for VoiceOver likewise.
    private(set) var nearbyBusStops: [BusStopPlace] = []

    struct BusStopPlace: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let latitude: Double
        let longitude: Double
        let routes: [String]

        var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
        /// "Broadway & W 42 St bus stop, M7, M20".
        var spoken: String { ([String(localized: "\(name) bus stop")] + routes).joined(separator: ", ") }
    }

    @ObservationIgnored private let reader = TransitAtlasReader()
    @ObservationIgnored private let railSource: () -> TransitAtlas
    @ObservationIgnored private let busSource: () -> TransitAtlas
    @ObservationIgnored private lazy var atlas = railSource()
    @ObservationIgnored private lazy var busAtlas = busSource()
    @ObservationIgnored private var loaded: [String: Loaded] = [:]
    /// Cities asked for lately, newest last.
    @ObservationIgnored private var recent: [String] = []
    /// `routes` unpacks a city's bus streets, `streets` makes the ones around the view into features.
    enum Load: Hashable { case rail(String), routes(String), streets, stops }
    @ObservationIgnored private(set) var loading: [Load: Task<Void, Never>] = [:]
    @ObservationIgnored private var wanted: [String] = []
    @ObservationIgnored private var shown: Rail = .none
    @ObservationIgnored private var shownBuses: Buses = .none
    @ObservationIgnored private var cityBuses: TransitMapContent.Features?
    @ObservationIgnored private var cityStops: [BusStopPlace] = []
    @ObservationIgnored private var lastCamera: (center: CLLocationCoordinate2D, distance: Double, view: CameraBox?, readsAloud: Bool)?
    @ObservationIgnored private var wantsCityBuses = false
    @ObservationIgnored private var busCities: [String: BusStreets] = [:]
    @ObservationIgnored private var wantedBusRoutes: [String] = []
    /// What must be on the map, and what to put there when it isn't.
    @ObservationIgnored private var busNeed: (need: CameraBox, window: CameraBox)?
    @ObservationIgnored private var shownStreets: BusWindow?
    @ObservationIgnored private var cuttingStreets: BusWindow?

    private struct Loaded: Sendable {
        let features: TransitMapContent.Features
        let stations: [TransitCity.Station]
    }
    private enum Rail: Equatable { case none, cities([String]), table([String]) }
    private enum Buses: Equatable { case none, newYork, table([String]) }

    /// A view this wide takes in a region; more cities than this at once and none can be read.
    static let maxCities = 4
    static let keptCities = 6

    init(atlas: @autoclosure @escaping () -> TransitAtlas = .shared,
         busAtlas: @autoclosure @escaping () -> TransitAtlas = .buses) {
        railSource = atlas
        busSource = busAtlas
    }

    func setOn(_ isOn: Bool, isDark: Bool) {
        guard content.isOn != isOn || content.isDark != isDark else { return }
        content.isOn = isOn
        content.isDark = isDark
        guard !isOn else { return }
        for task in loading.values { task.cancel() }
        loading.removeAll()
        lastCamera = nil
        wanted = []
        wantedBusRoutes = []
        busNeed = nil
        wantsCityBuses = false
        nearbyBusStops = []
        show(.none, TransitMapContent.Features(), [])
        show(.none, [])
        showBusRoutes()
        trimForBackground()
    }

    /// Call when the camera settles, or when the tables bring something new.
    /// `view` is everything on screen, where the caller knows it. `readsAloud` is whether VoiceOver is on.
    func update(center: CLLocationCoordinate2D, distance: Double, view: CameraBox? = nil, directory: TransitDirectory, readsAloud: Bool) {
        guard content.isOn else { return }
        lastCamera = (center, distance, view, readsAloud)
        updateRail(center: center, distance: distance, directory: directory)
        updateBuses(center: center, distance: distance, directory: directory)
        updateBusRoutes(center: center, distance: distance, view: view)
        for (job, task) in loading {
            let needed = switch job {
            case .rail(let id): wanted.contains(id)
            case .routes(let id): wantedBusRoutes.contains(id)
            case .streets: cuttingStreets != nil
            case .stops: wantsCityBuses
            }
            if !needed {
                task.cancel()
                loading[job] = nil
            }
        }
        // Sorting every stop in the city is only worth it when somebody will hear them.
        let near = readsAloud && distance <= TransitNetwork.busStopMaxCameraDistance
            ? Self.nearest(busStops(directory), to: center, distance: distance) : []
        if near != nearbyBusStops { nearbyBusStops = near }
    }

    /// Memory pressure: only what is on the map stays.
    func trimForBackground() {
        loaded = loaded.filter { wanted.contains($0.key) }
        recent = recent.filter { loaded[$0] != nil }
        if shownBuses != .newYork { cityBuses = nil; cityStops = [] }
        busCities = busCities.filter { wantedBusRoutes.contains($0.key) }
    }

    // MARK: Bus routes

    /// A city's bus streets as they are kept: small. As map features New York's took some 45 MB, most
    /// of it the map's own copy, so only the streets around the view are ever made into those.
    struct BusStreets: Sendable {
        /// Nil when it couldn't be read: kept as a city with no streets, not unpacked again and again.
        private let city: BusCity?
        /// Around each street, in the city's order.
        private let boxes: [CameraBox?]

        init(_ city: BusCity?) {
            self.city = city
            boxes = city?.lines.map { CameraBox(line: $0.path, margin: 0) } ?? []
        }

        /// The streets that reach into `window`, whole, busiest still last.
        func features(in window: CameraBox) -> [Feature] {
            guard let city else { return [] }
            return TransitMapModel.features(city) { boxes[$0]?.overlaps(window) ?? false }
        }
    }

    private struct BusWindow: Equatable {
        let cities: [String]
        let box: CameraBox

        /// Still right for a view of `need`: takes it in, and isn't left over from much further out.
        func serves(_ cities: [String], need: CameraBox, fresh: CameraBox) -> Bool {
            self.cities == cities && box.contains(need) && box.north - box.south <= 3 * (fresh.north - fresh.south)
        }
    }

    /// The ground whose streets must be on the map: what is in view (a tilted map sees far ahead),
    /// never less than what the camera's distance shows. Capped, since a view near the horizon has no end.
    nonisolated static func busNeed(center: CLLocationCoordinate2D, distance: Double, view: CameraBox?) -> CameraBox {
        let around = CameraBox(around: center, metres: max(1_000, distance * 0.6))
        guard let seen = view?.intersection(CameraBox(around: center, metres: max(1_000, distance * 2.5))) else { return around }
        return around.union(seen)
    }

    /// With room to pan before the next streets are needed.
    nonisolated static func busWindow(for need: CameraBox, distance: Double) -> CameraBox {
        need.grown(by: max(1_500, distance * 0.6))
    }

    /// A city's streets take a moment to unpack, so they are asked for before the zoom they show at,
    /// and let go once the map has moved to another city.
    private func updateBusRoutes(center: CLLocationCoordinate2D, distance: Double, view: CameraBox?) {
        guard distance <= TransitNetwork.busRouteMaxCameraDistance else { wantedBusRoutes = []; busNeed = nil; return showBusRoutes() }
        let need = Self.busNeed(center: center, distance: distance, view: view)
        busNeed = (need, Self.busWindow(for: need, distance: distance))
        let entries = busAtlas.entries(in: CameraBox(around: center, metres: max(1_000, distance * 0.6)), around: center).prefix(2)
        wantedBusRoutes = entries.map(\.id)
        busCities = busCities.filter { wantedBusRoutes.contains($0.key) }
        for entry in entries where busCities[entry.id] == nil && loading[.routes(entry.id)] == nil {
            let job = Load.routes(entry.id)
            loading[job] = Task(priority: .userInitiated) { [weak self, reader, busAtlas] in
                let streets = await reader.read { () -> BusStreets? in
                    let city = busAtlas.busCity(entry)
                    // Moved on during the unpack: the next city is waiting for this lane.
                    guard !Task.isCancelled else { return nil }
                    return BusStreets(city)
                }
                // A cancelled task may already have a replacement under the same key.
                guard !Task.isCancelled, let self, let streets else { return }
                loading[job] = nil
                busCities[entry.id] = streets
                showBusRoutes()
            }
        }
        showBusRoutes()
    }

    private func showBusRoutes() {
        guard !wantedBusRoutes.isEmpty, let (need, fresh) = busNeed else {
            stopCuttingStreets()
            return releaseStreets()
        }
        // Another city, or far across this one: nothing drawn is in view, so it goes before the next
        // streets are made instead of both being held at once.
        if let shownStreets, !shownStreets.box.overlaps(need) { releaseStreets() }
        let ready = wantedBusRoutes.filter { busCities[$0] != nil }.sorted()
        // What is on the map stays until something else is ready.
        guard !ready.isEmpty else { return stopCuttingStreets() }
        if let shownStreets, shownStreets.serves(ready, need: need, fresh: fresh) { return stopCuttingStreets() }
        if let cuttingStreets, cuttingStreets.serves(ready, need: need, fresh: fresh) { return }
        stopCuttingStreets()
        let window = BusWindow(cities: ready, box: fresh), cities = ready.compactMap { busCities[$0] }
        cuttingStreets = window
        loading[.streets] = Task(priority: .userInitiated) { [weak self, reader] in
            let cut = await reader.read { () -> TransitMapContent.Features? in
                var streets = TransitMapContent.Features()
                for city in cities {
                    guard !Task.isCancelled else { return nil }
                    streets.lines += city.features(in: window.box)
                }
                return streets
            }
            guard !Task.isCancelled, let self, let cut else { return }
            loading[.streets] = nil
            cuttingStreets = nil
            shownStreets = window
            drawStreets(cut.lines)
        }
    }

    private func stopCuttingStreets() {
        loading.removeValue(forKey: .streets)?.cancel()
        cuttingStreets = nil
    }

    private func releaseStreets() {
        shownStreets = nil
        drawStreets([])
    }

    private func drawStreets(_ streets: [Feature]) {
        // Nothing before and nothing now (a city whose buses are all elsewhere) is no change.
        guard !streets.isEmpty || !content.busRoutes.isEmpty else { return }
        content.busRoutes = streets
        content.busRouteRevision += 1
    }

    // MARK: VoiceOver's bus stops

    /// The stops with names and routes we hold: New York's in the app, others from our tables.
    private func busStops(_ directory: TransitDirectory) -> [BusStopPlace] {
        switch shownBuses {
        case .none: []
        case .newYork: cityStops
        case .table: directory.busStops.map { BusStopPlace(id: $0.id, name: $0.name, latitude: $0.latitude, longitude: $0.longitude, routes: $0.routes) }
        }
    }

    /// As many as a screen of streets holds without VoiceOver reading for minutes.
    nonisolated static func nearest(_ stops: [BusStopPlace], to center: CLLocationCoordinate2D, distance: Double) -> [BusStopPlace] {
        let reach = max(450, distance * 0.7), box = CameraBox(around: center, metres: reach)
        return stops.filter { box.contains($0.coordinate) }
            .map { ($0, RadarGeometry.distance(from: center, to: $0.coordinate)) }
            .filter { $0.1 <= reach }
            .sorted { ($0.1, $0.0.id) < ($1.1, $1.0.id) }
            .prefix(distance < 850 ? 20 : 14).map(\.0)
    }

    private func updateRail(center: CLLocationCoordinate2D, distance: Double, directory: TransitDirectory) {
        guard distance <= TransitNetwork.lineMaxCameraDistance else {
            wanted = []
            return show(.none, TransitMapContent.Features(), [])
        }
        let entries = atlas.entries(in: CameraBox(around: center, metres: max(1_000, distance * 0.6)), around: center).prefix(Self.maxCities)
        wanted = entries.map(\.id)
        for entry in entries where loaded[entry.id] == nil && loading[.rail(entry.id)] == nil {
            let job = Load.rail(entry.id)
            loading[job] = Task(priority: .userInitiated) { [weak self, reader, atlas] in
                let city = await reader.read { () -> Loaded? in
                    guard let city = atlas.city(entry), !Task.isCancelled else { return nil }
                    return Loaded(features: Self.features(city), stations: city.stations)
                }
                guard !Task.isCancelled, let self else { return }
                loading[job] = nil
                guard let city else { return }
                loaded[entry.id] = city
                showWanted(directory: directory)
            }
        }
        showWanted(directory: directory)
    }

    private func showWanted(directory: TransitDirectory) {
        let ready = wanted.filter { loaded[$0] != nil }
        for id in ready { recent.removeAll { $0 == id }; recent.append(id) }
        while recent.count > Self.keptCities { loaded[recent.removeFirst()] = nil }
        if !wanted.isEmpty {
            // What is on the map stays until something else is ready.
            guard !ready.isEmpty else { return }
            guard shown != .cities(ready.sorted()) else { return }
            var all = TransitMapContent.Features()
            for id in ready.sorted() {
                guard let part = loaded[id]?.features else { continue }
                all.lines += part.lines
                all.stations += part.stations
                all.entrances += part.entrances
            }
            return show(.cities(ready.sorted()), all, ready.flatMap { loaded[$0]?.stations ?? [] })
        }
        let key = directory.lines.map(\.id) + directory.stations.map(\.id)
        guard !key.isEmpty else { return show(.none, TransitMapContent.Features(), []) }
        guard shown != .table(key) else { return }
        let stations = Self.stations(directory.stations, lines: directory.lines)
        var features = TransitMapContent.Features()
        features.lines = directory.lines.map(Self.feature)
        features.stations = stations.map(Self.feature)
        show(.table(key), features, stations)
    }

    private func show(_ rail: Rail, _ features: TransitMapContent.Features, _ stations: [TransitCity.Station]) {
        guard shown != rail else { return }
        shown = rail
        self.stations = stations
        content.rail = features
        content.railRevision += 1
        if case .table = rail { content.showsKinds = false } else { content.showsKinds = true }
    }

    private func updateBuses(center: CLLocationCoordinate2D, distance: Double, directory: TransitDirectory) {
        wantsCityBuses = distance <= TransitNetwork.busStopMaxCameraDistance * 1.6 && ServiceRegion.isWithinNYC(center)
        // A little further out than they are drawn, so they are there when the zoom reaches them.
        guard distance <= TransitNetwork.busStopMaxCameraDistance * 1.6 else { return show(.none, []) }
        if wantsCityBuses {
            if let cityBuses { return show(.newYork, cityBuses.stations) }
            guard loading[.stops] == nil else { return }
            loading[.stops] = Task(priority: .userInitiated) { [weak self, reader] in
                let result = await reader.read { () -> (TransitMapContent.Features, [BusStopPlace])? in
                    let all = MTASubwayData.busStops
                    guard !Task.isCancelled else { return nil }
                    return (TransitMapContent.Features(stations: all.map { Self.busFeature(name: $0.name, at: $0.coordinate, routes: $0.routes) }),
                            all.map { BusStopPlace(id: $0.id, name: $0.name, latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude, routes: $0.routes) })
                }
                guard !Task.isCancelled, let self, let (stops, places) = result else { return }
                loading[.stops] = nil
                cityBuses = stops
                cityStops = places
                // The map may have moved on, or been switched, while they were read.
                guard content.isOn, wantsCityBuses, let lastCamera else { return }
                update(center: lastCamera.center, distance: lastCamera.distance, view: lastCamera.view, directory: directory, readsAloud: lastCamera.readsAloud)
            }
        } else if directory.busStops.isEmpty {
            show(.none, [])
        } else {
            let key = Buses.table(directory.busStops.map(\.id))
            guard shownBuses != key else { return }
            show(key, directory.busStops.map { Self.busFeature(name: $0.name, at: $0.coordinate, routes: $0.routes) })
        }
    }

    private func show(_ buses: Buses, _ features: [Feature]) {
        guard shownBuses != buses else { return }
        shownBuses = buses
        content.buses = features
        content.busRevision += 1
        if case .table = buses { content.showsPlainBuses = false } else { content.showsPlainBuses = true }
    }

    // MARK: Features

    nonisolated static func features(_ city: TransitCity) -> TransitMapContent.Features {
        TransitMapContent.Features(lines: city.lines.map(feature), stations: city.stations.map(feature), entrances: city.entrances.map { entrance in
            var feature = Feature(geometry: .point(Point(CLLocationCoordinate2D(latitude: entrance.latitude, longitude: entrance.longitude))))
            feature.properties = ["icon": .string(TransitBadge.entrance(label: entrance.label, isStepFree: entrance.isStepFree))]
            return feature
        })
    }

    /// Its streets, or those whose place in `lines` is wanted.
    nonisolated static func features(_ city: BusCity, where isWanted: (Int) -> Bool = { _ in true }) -> [Feature] {
        let labels = city.sets.indices.map { JSONValue.string(city.label(set: $0)) }
        return city.lines.indices.filter(isWanted).map { index in
            let street = city.lines[index]
            var feature = Feature(geometry: .lineString(LineString(street.path)))
            feature.properties = ["label": labels[street.set]]
            return feature
        }
    }

    nonisolated private static func feature(_ line: TransitCity.Line) -> Feature {
        lineFeature(PolylineDecoder.decode(line.path), color: line.color, mode: line.mode, side: line.side,
                    badges: TransitBadge.row(line.badges.map { [$0, line.color] }), name: line.name)
    }

    nonisolated private static func feature(_ line: TransitLine) -> Feature {
        let color = line.color ?? TransitBadge.plainColor(mode: line.mode)
        let isShort = line.name.count <= 4
        return lineFeature(line.coordinates, color: color, mode: line.mode, side: 0,
                           badges: isShort ? TransitBadge.row([[line.name, color]]) : "", name: isShort ? "" : line.name)
    }

    nonisolated private static func lineFeature(_ path: [CLLocationCoordinate2D], color: String, mode: String, side: Double,
                                                badges: String, name: String) -> Feature {
        var feature = Feature(geometry: .lineString(LineString(path)))
        feature.properties = ["color": .string("#" + color), "mode": .string(mode), "side": .number(side),
                              "badges": .string(badges), "name": .string(name), "dim": .boolean(TransitBadge.luminance(color) < 0.03)]
        return feature
    }

    nonisolated private static func feature(_ station: TransitCity.Station) -> Feature {
        var feature = Feature(geometry: .point(Point(station.coordinate)))
        // Placed first where there isn't room for all: the busiest, then trains before trams.
        let weight = station.badges.count + (["metro", "rail"].contains(station.mode) ? 3 : 0)
        feature.properties = ["name": .string(station.name), "mode": .string(station.mode), "rank": .number(-Double(weight)),
                              "badges": .string(TransitBadge.row(station.badges)),
                              "kind": .string(TransitBadge.kind(mode: station.mode))]
        return feature
    }

    nonisolated private static func busFeature(name: String, at coordinate: CLLocationCoordinate2D, routes: [String]) -> Feature {
        var feature = Feature(geometry: .point(Point(coordinate)))
        feature.properties = ["name": .string(name), "badges": .string(TransitBadge.buses(routes))]
        return feature
    }

    /// The tables have a row per platform; a rider has one station. The badges are the lines that
    /// call, in the agency's colours.
    nonisolated static func stations(_ stops: [TransitStop], lines: [TransitLine]) -> [TransitCity.Station] {
        var colors: [String: String] = [:]
        for line in lines { colors["\(line.agency):\(line.name)"] = line.color }
        var groups: [(stop: TransitStop, routes: [String])] = []
        for stop in stops {
            let here = CLLocation(latitude: stop.latitude, longitude: stop.longitude)
            if let index = groups.firstIndex(where: {
                $0.stop.agency == stop.agency && $0.stop.name == stop.name
                    && here.distance(from: CLLocation(latitude: $0.stop.latitude, longitude: $0.stop.longitude)) < 260
            }) {
                groups[index].routes += stop.routes.filter { !groups[index].routes.contains($0) }
            } else {
                groups.append((stop, stop.routes))
            }
        }
        return groups.map { stop, routes in
            var badges: [[String]] = []
            for route in routes {
                guard let color = colors["\(stop.agency):\(route)"] else { continue }
                let badge = [route.count <= 4 ? route : "", color]
                if !badges.contains(badge) { badges.append(badge) }
            }
            return TransitCity.Station(name: stop.name, latitude: stop.latitude, longitude: stop.longitude, mode: stop.mode,
                                       badges: badges, networks: [stop.agencyName])
        }
    }
}
