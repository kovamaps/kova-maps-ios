import CoreLocation
import Foundation
import MapKit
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
    private var loadGeneration = 0
    private var venueID: Int64?
    private var venueBoundary: [CLLocationCoordinate2D] = []
    private var latestCenter: CLLocationCoordinate2D?

    /// True while there's a venue under the camera worth drawing.
    var isShowing: Bool { !levels.isEmpty && selectedLevel != nil }

    var visibleFeatures: [IndoorFeature] {
        guard let selectedLevel else { return [] }
        return features.filter {
            ($0.kind == .footprint || $0.levels.contains(selectedLevel)) && $0.coordinates.count > 1
        }
    }

    /// Only confirmed floor assignments are drawn. Unknown floors remain in the directory.
    var visiblePOIs: [IndoorPOI] {
        guard let selectedLevel else { return [] }
        // Escalators, check-in desks and the like only appear once you're close, as in Apple
        // Maps; from further out they're a grey speckle over the shops people are looking for.
        let showsServices = cameraDistance < 320
        return pois.filter {
            ($0.floors.contains(selectedLevel))
                && (showsServices || ![.service, .other, .restroom, .info].contains($0.category))
        }
    }

    var currentLevel: IndoorLevel? { selectedLevel.map(IndoorLevel.init(value:)) }

    func cameraChanged(center: CLLocationCoordinate2D, distance: Double) {
        cameraDistance = distance
        latestCenter = center
        guard distance <= Self.maxCameraDistance else {
            loadGeneration += 1
            loadTask?.cancel()
            loadTask = nil
            lastCell = nil
            reset()
            return
        }
        let cell = IndoorMapService.Cell(center)
        if cell != lastCell || loadTask == nil {
            lastCell = cell
            loadGeneration += 1
            let generation = loadGeneration
            loadTask?.cancel()
            loadTask = Task { [service] in
                var loaded = await service.hasLoaded(cell)
                var attempt = 0
                while !loaded, attempt < 3, !Task.isCancelled {
                    if attempt > 0 { try? await Task.sleep(for: .seconds(Double(attempt) * 3)) }
                    guard !Task.isCancelled else { return }
                    loaded = await service.load(cell)
                    attempt += 1
                }
                let all = await service.cachedFeatures(in: [cell])
                guard !Task.isCancelled, generation == self.loadGeneration,
                      let currentCenter = self.latestCenter else { return }
                if !loaded { self.loadTask = nil }
                self.apply(all, around: currentCenter, distance: self.cameraDistance)
            }
        } else {
            let generation = loadGeneration
            Task { [service] in
                let all = await service.cachedFeatures(in: [cell])
                guard generation == self.loadGeneration, let currentCenter = self.latestCenter else { return }
                self.apply(all, around: currentCenter, distance: self.cameraDistance)
            }
        }
    }

    /// Select one mapped building before deriving floors or directory entries from it.
    static func selectVenue(in all: [IndoorFeature], around center: CLLocationCoordinate2D,
                            radius: Double) -> (footprint: IndoorFeature, contents: [IndoorFeature])? {
        let candidates = all.filter { $0.kind == .footprint && $0.coordinates.count >= 4 }.compactMap { footprint -> (IndoorFeature, [IndoorFeature], Double)? in
            let contents = all.filter { $0.kind != .footprint && contains(footprint.coordinates, $0.centroid) }
            guard contents.count >= minimumFeatures else { return nil }
            let distance = contains(footprint.coordinates, center) ? 0 : boundaryDistance(footprint.coordinates, to: center)
            guard distance <= radius else { return nil }
            return (footprint, contents, distance)
        }
        guard let best = candidates.min(by: {
            $0.2 == $1.2 ? area(of: $0.0.coordinates) < area(of: $1.0.coordinates) : $0.2 < $1.2
        }) else { return nil }
        return (best.0, best.1)
    }

    private static func boundaryDistance(_ ring: [CLLocationCoordinate2D], to point: CLLocationCoordinate2D) -> Double {
        let origin = MKMapPoint(point)
        return zip(ring, ring.dropFirst() + [ring[0]]).map { a, b in
            let start = MKMapPoint(a), end = MKMapPoint(b)
            let dx = end.x - start.x, dy = end.y - start.y
            let t = min(1, max(0, ((origin.x - start.x) * dx + (origin.y - start.y) * dy) / max(dx * dx + dy * dy, 0.000001)))
            return origin.distance(to: MKMapPoint(x: start.x + t * dx, y: start.y + t * dy))
        }.min() ?? .greatestFiniteMagnitude
    }

    /// How far from the camera centre a venue still counts as on screen. The search sheet covers
    /// the bottom of the map, so the centre often sits above the building you're looking at.
    private static func venueRadius(forCameraDistance distance: Double) -> Double {
        min(600, max(220, distance * 0.45))
    }

    private func apply(_ all: [IndoorFeature], around center: CLLocationCoordinate2D, distance: Double) {
        var seen = Set<Int64>()
        let unique = all.filter { seen.insert($0.id).inserted }
        guard let venue = Self.selectVenue(in: unique, around: center, radius: Self.venueRadius(forCameraDistance: distance)) else {
            reset()
            return
        }
        if venueID != venue.footprint.id { reset() }
        venueID = venue.footprint.id
        venueBoundary = venue.footprint.coordinates
        let scoped = [venue.footprint] + venue.contents
        let values = Set(venue.contents.flatMap(\.levels)).sorted()
        let newLevels = values.map(IndoorLevel.init(value:))
        let previous = selectedLevel
        features = scoped
        venueCenter = venue.footprint.centroid
        loadApplePlacesIfNeeded(around: venueCenter ?? center)
        rebuildPOIs()
        if newLevels != levels { levels = newLevels }
        if let previous, values.contains(previous) {
            selectedLevel = previous
        } else {
            selectedLevel = Self.defaultLevel(in: venue.contents)

        }
    }

    static func defaultLevel(in features: [IndoorFeature]) -> Double? {
        // Prefer useful mapped content. Areas get extra weight, while gates, walls and
        // stairs still make a floor useful when a venue has no room polygons.
        let counts = Dictionary(features.filter { $0.kind != .footprint }.flatMap { feature in
            feature.levels.map { ($0, feature.isArea ? 2 : 1) }
        }, uniquingKeysWith: +)
        return counts.keys.max { a, b in
            let ca = counts[a] ?? 0, cb = counts[b] ?? 0
            if ca != cb { return ca < cb }
            if abs(a) != abs(b) { return abs(a) > abs(b) }
            return a > b
        }
    }

    private func reset() {
        placesTask?.cancel()
        placesTask = nil
        applePlaces = []
        applePlacesCenter = nil
        venueID = nil
        venueBoundary = []
        features = []
        levels = []
        selectedLevel = nil
        pois = []
        venueName = nil
        venueCenter = nil
    }

    private func loadApplePlacesIfNeeded(around center: CLLocationCoordinate2D) {
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        if let previous = applePlacesCenter, previous.distance(from: here) < 150 { return }
        applePlacesCenter = here
        placesTask?.cancel()
        let requestedVenue = venueID
        placesTask = Task {
            let places = await AppleIndoorPlacesService.places(around: center)
            guard !Task.isCancelled, self.venueID == requestedVenue else { return }
            self.applePlaces = places.filter { Self.contains(self.venueBoundary, $0.coordinate) }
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
                level: feature.levels.first,
                coordinate: feature.centroid, additionalLevels: feature.levels)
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
                                    level: twin?.level, coordinate: place.coordinate, additionalLevels: twin?.floors ?? []))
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
        let x = a.lowercased().filter { $0.isLetter || $0.isNumber }, y = b.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !x.isEmpty, !y.isEmpty else { return false }
        return x == y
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

