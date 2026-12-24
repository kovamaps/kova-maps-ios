import Combine
import CoreLocation
import Foundation
import MapboxMaps
import UIKit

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
    /// Rails and stations by kind, for places we hold no lines for.
    var showsKinds = true
    /// Bus stops without their routes, likewise.
    var showsPlainBuses = true

    static func == (a: Self, b: Self) -> Bool {
        a.isOn == b.isOn && a.isDark == b.isDark && a.railRevision == b.railRevision && a.busRevision == b.busRevision
            && a.showsKinds == b.showsKinds && a.showsPlainBuses == b.showsPlainBuses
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

    @ObservationIgnored private let atlas: TransitAtlas
    @ObservationIgnored private var loaded: [String: Loaded] = [:]
    /// Cities asked for lately, newest last.
    @ObservationIgnored private var recent: [String] = []
    @ObservationIgnored private var loading: Set<String> = []
    @ObservationIgnored private var wanted: [String] = []
    @ObservationIgnored private var shown: Rail = .none
    @ObservationIgnored private var shownBuses: Buses = .none
    @ObservationIgnored private var cityBuses: TransitMapContent.Features?
    @ObservationIgnored private var wantsCityBuses = false

    private struct Loaded: Sendable {
        let features: TransitMapContent.Features
        let stations: [TransitCity.Station]
    }
    private enum Rail: Equatable { case none, cities([String]), table([String]) }
    private enum Buses: Equatable { case none, newYork, table([String]) }

    /// A view this wide takes in a region; more cities than this at once and none can be read.
    static let maxCities = 4
    static let keptCities = 6

    @ObservationIgnored private var memoryWarning: AnyCancellable?

    init(atlas: TransitAtlas = .shared) {
        self.atlas = atlas
        memoryWarning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.trim() } }
    }

    func setOn(_ isOn: Bool, isDark: Bool) {
        guard content.isOn != isOn || content.isDark != isDark else { return }
        content.isOn = isOn
        content.isDark = isDark
    }

    /// Call when the camera settles, or when the tables bring something new.
    func update(center: CLLocationCoordinate2D, distance: Double, directory: TransitDirectory) {
        guard content.isOn else { return }
        updateRail(center: center, distance: distance, directory: directory)
        updateBuses(center: center, distance: distance, directory: directory)
    }

    /// Memory pressure: only what is on the map stays.
    func trim() {
        loaded = loaded.filter { wanted.contains($0.key) }
        recent = recent.filter { loaded[$0] != nil }
        if shownBuses != .newYork { cityBuses = nil }
    }

    private func updateRail(center: CLLocationCoordinate2D, distance: Double, directory: TransitDirectory) {
        guard distance <= TransitNetwork.lineMaxCameraDistance else {
            wanted = []
            return show(.none, TransitMapContent.Features(), [])
        }
        let entries = atlas.entries(in: CameraBox(around: center, metres: max(1_000, distance * 0.6)), around: center).prefix(Self.maxCities)
        wanted = entries.map(\.id)
        for entry in entries where loaded[entry.id] == nil && !loading.contains(entry.id) {
            loading.insert(entry.id)
            let atlas = atlas
            Task {
                let city = await Task.detached(priority: .userInitiated) { () -> Loaded? in
                    atlas.city(entry).map { Loaded(features: Self.features($0), stations: $0.stations) }
                }.value
                loading.remove(entry.id)
                guard let city else { return }
                loaded[entry.id] = city
                recent.append(entry.id)       // even if the map has moved on, so it is let go in its turn
                if content.isOn { showWanted(directory: directory, center: center) }
            }
        }
        showWanted(directory: directory, center: center)
    }

    private func showWanted(directory: TransitDirectory, center: CLLocationCoordinate2D) {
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
            guard !loading.contains("buses") else { return }
            loading.insert("buses")
            Task {
                let stops = await Task.detached(priority: .userInitiated) {
                    TransitMapContent.Features(stations: MTASubwayData.busStops.map { Self.busFeature(name: $0.name, at: $0.coordinate, routes: $0.routes) })
                }.value
                loading.remove("buses")
                cityBuses = stops
                // The map may have moved on, or been switched, while they were read.
                if content.isOn, wantsCityBuses { show(.newYork, stops.stations) }
            }
        } else if directory.busStops.isEmpty {
            show(.none, [])
        } else {
            show(.table(directory.busStops.map(\.id)), directory.busStops.map { Self.busFeature(name: $0.name, at: $0.coordinate, routes: $0.routes) })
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
