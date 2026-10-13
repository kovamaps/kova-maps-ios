import CoreLocation
import Foundation
import Observation

/// Decides when the map is looking into a building that has floor plans, and which floor to show.
@MainActor
@Observable
final class IndoorViewModel {
    /// Floor plans only mean something once the building fills a decent part of the screen.
    static let maxCameraDistance = 1_400.0
    /// A venue must have this much mapped nearby to be worth switching the map into indoor mode.
    static let minimumFeatures = 8

    private(set) var features: [IndoorFeature] = []
    private(set) var levels: [IndoorLevel] = []
    var selectedLevel: Double?
    /// Every place in the venue: Apple's (no floor) merged with OpenStreetMap's (with floors).
    private(set) var pois: [IndoorPOI] = []
    /// What the "Browse" button calls the venue — "Grand Central Terminal", "Terminal 4".
    private(set) var venueName: String?
    private(set) var venueCenter: CLLocationCoordinate2D?
    private var applePlaces: [IndoorPOI] = []
    private var cameraDistance = Double.greatestFiniteMagnitude
    private var applePlacesCenter: CLLocation?
    private var placesTask: Task<Void, Never>?

    private let service = IndoorMapService()
    private var loadTask: Task<Void, Never>?
    private var lastCell: IndoorMapService.Cell?

    /// True while there's a venue under the camera worth drawing.
    var isShowing: Bool { !levels.isEmpty && selectedLevel != nil }

    var visibleFeatures: [IndoorFeature] {
        guard let selectedLevel else { return [] }
        return features.filter {
            ($0.kind == .footprint || $0.levels.contains(selectedLevel)) && $0.coordinates.count > 1
        }
    }

    /// Places on the selected floor, plus the ones whose floor isn't known.
    var visiblePOIs: [IndoorPOI] {
        guard let selectedLevel else { return [] }
        // Escalators, check-in desks and the like only appear once you're close, as in Apple
        // Maps; from further out they're a grey speckle over the shops people are looking for.
        let showsServices = cameraDistance < 320
        return pois.filter {
            ($0.level == nil || $0.level == selectedLevel)
                && (showsServices || ![.service, .other, .restroom, .info].contains($0.category))
        }
    }

    var currentLevel: IndoorLevel? { selectedLevel.map(IndoorLevel.init(value:)) }

    func cameraChanged(center: CLLocationCoordinate2D, distance: Double) {
        cameraDistance = distance
        guard distance <= Self.maxCameraDistance else {
            if isShowing { reset() }
            return
        }
        let cell = IndoorMapService.Cell(center)
        // A new area, or the same one whose earlier load gave up: (re)start loading. Overpass
        // answers 504 under load, and without this a failed first try stuck until you panned away.
        if cell != lastCell || loadTask == nil {
            lastCell = cell
            loadTask?.cancel()
            loadTask = Task { [service] in
                var loaded = await service.hasLoaded(cell)
                var attempt = 0
                while !loaded, attempt < 3, !Task.isCancelled {
                    if attempt > 0 { try? await Task.sleep(for: .seconds(Double(attempt) * 3)) }
                    loaded = await service.load(cell)
                    attempt += 1
                }
                let all = await service.cachedFeatures(in: [cell])
                await MainActor.run {
                    // Leaving it set on failure would block the next camera move from retrying.
                    if !loaded { self.loadTask = nil }
                    self.apply(all, around: center, distance: distance)
                }
            }
        } else {
            Task { [service] in
                let all = await service.cachedFeatures(in: [cell])
                await MainActor.run { self.apply(all, around: center, distance: distance) }
            }
        }
    }

    /// How far from the camera centre a venue still counts as on screen. The search sheet covers
    /// the bottom of the map, so the centre often sits above the building you're looking at.
    private static func venueRadius(forCameraDistance distance: Double) -> Double {
        min(600, max(220, distance * 0.45))
    }

    private func apply(_ all: [IndoorFeature], around center: CLLocationCoordinate2D, distance: Double) {
        var seen = Set<Int64>()
        let unique = all.filter { seen.insert($0.id).inserted }
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        let near = unique.filter { $0.kind != .footprint }.filter {
            CLLocation(latitude: $0.centroid.latitude, longitude: $0.centroid.longitude).distance(from: here) < Self.venueRadius(forCameraDistance: distance)
        }
        guard near.count >= Self.minimumFeatures else {
            if isShowing { reset() }
            return
        }
        let values = Set(near.flatMap(\.levels) + unique.filter { $0.isArea && $0.kind != .footprint }.flatMap(\.levels)).sorted()
        let newLevels = values.map(IndoorLevel.init(value:))
        let previous = selectedLevel
        features = unique
        venueCenter = Self.centroid(of: near)
        loadApplePlacesIfNeeded(around: venueCenter ?? center)
        rebuildPOIs()
        if newLevels != levels { levels = newLevels }
        if let previous, values.contains(previous) {
            selectedLevel = previous
        } else {
            // The floor with the most mapped on it — at JFK that's departures, which is where
            // Apple opens too — and the one nearest the ground when two tie.
            // Counted over everything loaded, not just what's near the centre: a terminal's floor
            // outlines are half a kilometre long and their centres can sit off screen.
            let counts = Dictionary(unique.filter { $0.isArea && $0.kind != .footprint }.flatMap(\.levels).map { ($0, 1) }, uniquingKeysWith: +)
            selectedLevel = values.max { a, b in
                let ca = counts[a] ?? 0, cb = counts[b] ?? 0
                return ca == cb ? abs(a) > abs(b) : ca < cb
            }
        }
    }

    private func reset() {
        features = []
        levels = []
        selectedLevel = nil
        pois = []
        venueName = nil
        venueCenter = nil
    }

    private static func centroid(of features: [IndoorFeature]) -> CLLocationCoordinate2D? {
        guard !features.isEmpty else { return nil }
        let lat = features.reduce(0) { $0 + $1.centroid.latitude } / Double(features.count)
        let lon = features.reduce(0) { $0 + $1.centroid.longitude } / Double(features.count)
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    private func loadApplePlacesIfNeeded(around center: CLLocationCoordinate2D) {
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        if let previous = applePlacesCenter, previous.distance(from: here) < 150 { return }
        applePlacesCenter = here
        placesTask?.cancel()
        placesTask = Task {
            let places = await AppleIndoorPlacesService.places(around: center)
            guard !Task.isCancelled else { return }
            self.applePlaces = places
            self.rebuildPOIs()
        }
    }

    /// OSM points carry floors; Apple's carry better names and coverage. An Apple place takes the
    /// floor of an OSM point with the same name nearby, and duplicates of it are dropped.
    private func rebuildPOIs() {
        let osm: [IndoorPOI] = features.compactMap { feature in
            guard feature.coordinates.count == 1 || feature.kind == .gate || feature.kind == .shop || feature.kind == .amenity,
                  let name = feature.name, !name.isEmpty else { return nil }
            guard feature.coordinates.count == 1 || feature.isArea else { return nil }
            return IndoorPOI(
                id: "osm:\(feature.id)",
                name: name,
                category: IndoorPOI.category(osmKind: feature.kind, subtype: feature.subtype),
                level: feature.levels.count == 1 ? feature.levels[0] : feature.levels.first,
                coordinate: feature.centroid)
        }
        var matchedOSM = Set<String>()
        var merged: [IndoorPOI] = []
        for place in applePlaces {
            let location = CLLocation(latitude: place.coordinate.latitude, longitude: place.coordinate.longitude)
            let twin = osm.first { candidate in
                Self.sameName(candidate.name, place.name)
                    && CLLocation(latitude: candidate.coordinate.latitude, longitude: candidate.coordinate.longitude)
                        .distance(from: location) < 60
            }
            if let twin { matchedOSM.insert(twin.id) }
            merged.append(IndoorPOI(id: place.id, name: place.name, category: place.category,
                                    level: twin?.level, coordinate: place.coordinate))
        }
        merged += osm.filter { !matchedOSM.contains($0.id) }
        pois = merged
        venueName = Self.venueName(from: applePlaces, osm: features, near: venueCenter)
    }

    /// Even-odd ray cast; fine at building scale where the earth is flat.
    static func contains(_ ring: [CLLocationCoordinate2D], _ point: CLLocationCoordinate2D) -> Bool {
        var inside = false
        var j = ring.count - 1
        for i in 0..<ring.count {
            let a = ring[i], b = ring[j]
            if (a.latitude > point.latitude) != (b.latitude > point.latitude),
               point.longitude < (b.longitude - a.longitude) * (point.latitude - a.latitude) / (b.latitude - a.latitude) + a.longitude {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// Square metres, near enough for comparing buildings with each other.
    static func area(of ring: [CLLocationCoordinate2D]) -> Double {
        guard ring.count > 2 else { return 0 }
        let metresPerDegreeLat = 111_320.0
        let metresPerDegreeLon = 111_320.0 * cos(ring[0].latitude * .pi / 180)
        var sum = 0.0
        for (a, b) in zip(ring, ring.dropFirst() + [ring[0]]) {
            sum += (a.longitude * metresPerDegreeLon) * (b.latitude * metresPerDegreeLat)
                - (b.longitude * metresPerDegreeLon) * (a.latitude * metresPerDegreeLat)
        }
        return abs(sum) / 2
    }

    private static func sameName(_ a: String, _ b: String) -> Bool {
        let x = a.lowercased().filter(\.isLetter), y = b.lowercased().filter(\.isLetter)
        guard !x.isEmpty, !y.isEmpty else { return false }
        return x == y || x.hasPrefix(y) || y.hasPrefix(x)
    }

    /// The venue's own name, in order of how reliably it names the building rather than
    /// something inside or beside it: the terminal/station outline's name, then Apple's station
    /// or terminal place, then the largest named indoor area.
    private static func venueName(from apple: [IndoorPOI], osm: [IndoorFeature], near center: CLLocationCoordinate2D?) -> String? {
        let here = center.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        func distance(_ coordinate: CLLocationCoordinate2D) -> Double {
            guard let here else { return 0 }
            return CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude).distance(from: here)
        }
        // The building that holds most of the floor plan. Around the World Trade Center a dozen
        // station outlines overlap: the nearest is a doorway (Dey Street), the biggest is the
        // next station over (Chambers Street), and the one holding the shops is the Oculus.
        let footprints = osm.filter { $0.kind == .footprint && $0.name != nil && distance($0.centroid) < 350 }
        let inside = osm.filter { $0.kind != .footprint && distance($0.centroid) < 350 }
        let scored = footprints.map { footprint in
            (footprint, inside.filter { Self.contains(footprint.coordinates, $0.centroid) }.count)
        }
        if let best = scored.filter({ $0.1 > 0 }).max(by: { a, b in
            a.1 == b.1 ? Self.area(of: a.0.coordinates) > Self.area(of: b.0.coordinates) : a.1 < b.1
        }) {
            return best.0.name
        }
        let stations = apple.filter { place in
            let name = place.name.lowercased()
            return place.category == .transit && !name.contains("stop") && distance(place.coordinate) < 400
        }
        if let station = stations.min(by: { distance($0.coordinate) < distance($1.coordinate) }) {
            return station.name
        }
        return osm.filter { $0.isArea && $0.name != nil }
            .max { $0.coordinates.count < $1.coordinates.count }?.name
    }
}

