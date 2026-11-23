import CoreLocation
import MapKit
import XCTest
@testable import Waypoint

/// Compares the bundled indoor venues with Apple Maps, as a check: Apple's places are searched
/// (`MKLocalPointsOfInterestRequest`, the same search the app makes at run time) and diffed
/// against our OpenStreetMap cells. Nothing Apple returns is stored in the app or the bundle;
/// the report lists names and distances for a person to act on in OpenStreetMap.
///
/// Off by default: it needs the network and about 15 minutes of MapKit's search allowance.
///
///     python3 Scripts/indoor_inventory.py --json > docs/indoor-audit/inventory.json
///     TEST_RUNNER_INDOOR_AUDIT=1 [TEST_RUNNER_INDOOR_AUDIT_VENUES="JFK,ORD"] xcodebuild test \
///       -scheme Waypoint -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
///       -only-testing:WaypointTests/IndoorAppleAuditTests
///
/// Writes `docs/indoor-audit/apple-diff.json`, which is git-ignored: it holds Apple's place names
/// and positions and stays on the machine that ran it. `Scripts/indoor_inventory.py --apple-diff`
/// summarises it into counts and a few names for docs/indoor-audit.md.
@MainActor
final class IndoorAppleAuditTests: XCTestCase {
    /// A position further off than this from Apple's is worth a look.
    static let positionTolerance = 25.0
    /// The same name further apart than this is a different branch, not a twin.
    static let twinReach = 150.0
    /// How many times a full answer is split (`INDOOR_AUDIT_DEPTH`, default 2),
    /// which keeps a full run inside a couple of hours of MapKit's allowance.
    static var maxDepth: Int { Int(ProcessInfo.processInfo.environment["INDOOR_AUDIT_DEPTH"] ?? "") ?? 2 }

    struct Area: Decodable {
        let name: String
        let kind: String
        let box: [Double]?
        let center: [Double]?
        let radius: Double?
    }

    struct Inventory: Decodable { let venues: [Area] }

    struct Finding: Encodable {
        var name: String
        var category: String
        var latitude: Double
        var longitude: Double
        var note: String
    }

    struct VenueResult: Encodable {
        var venue: String
        var kind: String
        var searches = 0
        var failedSearches = 0
        var applePlaces = 0
        var ourPlaces = 0
        var ourGates = 0
        var appleGates = 0
        var matched = 0
        var matchedLoosely = 0
        var positionOff: [Finding] = []
        var floorDisagrees: [Finding] = []
        /// The venue's stated-floor offset as the app calibrates it (nil: the old venue-wide rule).
        var statedOffset: Double?
        /// Stated floors the old rule (subtract one where a floor 0 exists) would have put on a
        /// floor their mapped twin isn't on.
        var floorDisagreesByOldRule = 0
        var appleOnly: [Finding] = []
        var ourOnly: [Finding] = []
        var duplicates: [Finding] = []
        /// How the app would floor each of Apple's places (`IndoorViewModel.FloorSource`).
        var floorSources: [String: Int] = [:]
        var floors: [Double] = []
    }

    private static var repo: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    func testAuditAgainstAppleMaps() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["INDOOR_AUDIT"] == "1" else { throw XCTSkip("Set TEST_RUNNER_INDOOR_AUDIT=1 to run the Apple Maps audit") }
        let only = env["INDOOR_AUDIT_VENUES"].map { Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }) }
        let data = try Data(contentsOf: Self.repo.appendingPathComponent("docs/indoor-audit/inventory.json"))
        let areas = try JSONDecoder().decode(Inventory.self, from: data).venues.filter { only?.contains($0.name) ?? true }
        let out = Self.repo.appendingPathComponent("docs/indoor-audit")
        var results: [VenueResult] = []
        for area in areas {
            let result = await audit(area)
            results.append(result)
            print("[audit] \(area.name): apple \(result.applePlaces), ours \(result.ourPlaces), matched \(result.matched)+\(result.matchedLoosely), "
                  + "appleOnly \(result.appleOnly.count), ourOnly \(result.ourOnly.count), off \(result.positionOff.count), floorDiff \(result.floorDisagrees.count)")
            try write(results, merging: only != nil, to: out)
        }
    }

    /// Writes the results so far. A partial run (`INDOOR_AUDIT_VENUES`) replaces only its own
    /// venues' rows in the last report and keeps the rest.
    private func write(_ results: [VenueResult], merging: Bool, to dir: URL) throws {
        let url = dir.appendingPathComponent("apple-diff.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var rows = try JSONSerialization.jsonObject(with: encoder.encode(results)) as? [[String: Any]] ?? []
        if merging, let old = try? Data(contentsOf: url),
           let previous = try? JSONSerialization.jsonObject(with: old) as? [[String: Any]] {
            let mine = Set(results.map(\.venue))
            rows = previous.filter { !mine.contains($0["venue"] as? String ?? "") } + rows
        }
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: url)
    }

    // MARK: - One venue

    private func audit(_ area: Area) async -> VenueResult {
        var result = VenueResult(venue: area.name, kind: area.kind)
        let features = Self.bundledFeatures(for: area)
        let isAirport = area.kind == "airport"
        let terminals = features.filter { $0.kind == .footprint && $0.coordinates.count >= 4 && (!isAirport || $0.subtype == "terminal") }
        // Where the venue is: an airport's terminal outlines (and 40 m around them, for piers and
        // gates drawn on the wall); otherwise the listed circle or box.
        let inside: (CLLocationCoordinate2D) -> Bool = { point in
            if isAirport {
                return terminals.contains { IndoorViewModel.contains($0.coordinates, point) || Self.distance(point, toRing: $0.coordinates) < 40 }
            }
            return Self.inArea(area, point)
        }
        let mapped = features.filter { $0.kind != .footprint && $0.kind != .landside && inside($0.centroid) }
        let gates = IndoorViewModel.airportGateRows(in: features).map(\.gate).filter { inside($0.coordinate) }
        let isMall = area.kind == "mall" || features.contains { $0.kind == .footprint && $0.subtype == "mall" && inside($0.centroid) }
        let places = IndoorViewModel.mappedPlaces(in: mapped, isAirport: isAirport, isMall: isMall)
        let ours = gates + places
        result.ourPlaces = places.count
        result.ourGates = gates.count
        let venueLevels = IndoorViewModel.floorValues(in: mapped)
        result.floors = venueLevels
        let mainLevel = IndoorViewModel.defaultLevel(in: mapped)

        // Our own duplicates: one name on one floor twice within 25 m.
        for (index, a) in places.enumerated() {
            for b in places[(index + 1)...] where IndoorViewModel.sameName(a.name, b.name) && a.floors == b.floors
                && Self.metres(a.coordinate, b.coordinate) < Self.positionTolerance {
                result.duplicates.append(Finding(name: a.name, category: a.category.rawValue, latitude: a.coordinate.latitude,
                                                 longitude: a.coordinate.longitude,
                                                 note: "\(a.id) and \(b.id), \(Int(Self.metres(a.coordinate, b.coordinate))) m apart"))
            }
        }

        // Apple's places over the venue.
        let centres = Self.searchCentres(for: area, terminals: isAirport ? terminals : [])
        var apple: [IndoorPOI] = []
        var seen = Set<String>()
        // A full answer is split into quarters exactly as the app splits it
        // (`AppleIndoorPlacesService.refinedCentres`), but `maxDepth` times over and with no cap
        // on extra searches: the audit wants every place, the app has a budget.
        var queue = centres.map { ($0.coordinate, $0.radius, 0) }
        while !queue.isEmpty {
            let (coordinate, radius, depth) = queue.removeFirst()
            result.searches += 1
            guard let found = await Self.search(coordinate, radius: radius) else {
                result.failedSearches += 1
                continue
            }
            if depth < Self.maxDepth {
                for quarter in AppleIndoorPlacesService.refinedCentres(for: (coordinate, radius), answered: found.count) {
                    queue.append((quarter.coordinate, quarter.radius, depth + 1))
                }
            }
            for place in found where inside(place.coordinate) && seen.insert(place.id).inserted { apple.append(place) }
        }
        result.applePlaces = apple.count
        result.appleGates = apple.filter { $0.name.lowercased().hasPrefix("gate ") }.count

        var matchedOurs = Set<String>()
        // The app's twin (same name within 60 m) and, from those, its floor calibration.
        func appTwin(of place: IndoorPOI) -> IndoorPOI? {
            ours.first { IndoorViewModel.sameName($0.name.components(separatedBy: " · ").first ?? $0.name, place.name)
                && Self.metres($0.coordinate, place.coordinate) < 60 }
        }
        var voted = Set<String>()
        let offset = StatedFloor.calibratedOffset(apple.compactMap { place in
            guard let stated = place.statedFloor, let twin = appTwin(of: place), !twin.floors.isEmpty,
                  voted.insert(twin.id).inserted else { return nil }
            return (stated, twin.floors)
        })
        result.statedOffset = offset
        // Restrooms, lifts and "Information" are many of a kind: no use matching one to another.
        for place in apple where !IndoorAppleAudit.isGeneric(place.name) {
            let candidates = ours.filter { Self.metres($0.coordinate, place.coordinate) < Self.twinReach }
            let exact = candidates.filter { IndoorViewModel.sameName($0.name.components(separatedBy: " · ").first ?? $0.name, place.name) }
            let loose = exact.isEmpty ? candidates.filter { Self.looselySame($0.name, place.name) } : []
            let twin = (exact.isEmpty ? loose : exact).min { Self.metres($0.coordinate, place.coordinate) < Self.metres($1.coordinate, place.coordinate) }
            // As the app floors it: a twin within 60 m, then the stated floor, room, neighbour, guess.
            let resolved = IndoorViewModel.resolvedFloors(for: place, twin: appTwin(of: place), mapped: mapped, osm: ours,
                                                         venueLevels: venueLevels, mainLevel: mainLevel, statedOffset: offset)
            result.floorSources[resolved.source.rawValue, default: 0] += 1
            let finding = { (note: String) in
                Finding(name: place.name, category: place.category.rawValue, latitude: place.coordinate.latitude,
                        longitude: place.coordinate.longitude, note: note)
            }
            guard let twin else {
                result.appleOnly.append(finding("floor by \(resolved.source.rawValue)"
                    + (resolved.floors.isEmpty ? "" : " → \(resolved.floors.map { IndoorLevel(value: $0).label }.joined(separator: ","))")))
                continue
            }
            matchedOurs.insert(twin.id)
            if exact.isEmpty { result.matchedLoosely += 1 } else { result.matched += 1 }
            let off = Self.metres(twin.coordinate, place.coordinate)
            if off > Self.positionTolerance {
                result.positionOff.append(finding("\(Int(off)) m from our \(twin.id) “\(twin.name)”"))
            }
            if let stated = place.statedFloor, !twin.floors.isEmpty {
                if !twin.floors.contains(StatedFloor.level(forStatedFloor: stated, venueLevels: venueLevels)) {
                    result.floorDisagreesByOldRule += 1
                }
                let level = StatedFloor.level(forStatedFloor: stated, venueLevels: venueLevels, offset: offset)
                if !twin.floors.contains(level) {
                    result.floorDisagrees.append(finding("Apple's address says floor \(stated) (our level \(level)); "
                        + "we have \(twin.floors.map { IndoorLevel(value: $0).label }.joined(separator: ",")) on \(twin.id)"))
                }
            }
        }
        for place in places where !matchedOurs.contains(place.id) && [.food, .shop, .lounge].contains(place.category)
            && !IndoorAppleAudit.isGeneric(place.name) {
            result.ourOnly.append(Finding(name: place.name, category: place.category.rawValue, latitude: place.coordinate.latitude,
                                          longitude: place.coordinate.longitude,
                                          note: "\(place.id) on \(place.floors.map { IndoorLevel(value: $0).label }.joined(separator: ","))"))
        }
        return result
    }

    // MARK: - Data

    static func bundledFeatures(for area: Area) -> [IndoorFeature] {
        let (s, w, n, e) = bounds(of: area)
        let rows = Int(floor(s / 0.006))...Int(floor(n / 0.006))
        let columns = Int(floor(w / 0.006))...Int(floor(e / 0.006))
        var all: [IndoorFeature] = []
        var seen = Set<Int64>()
        for row in rows {
            for column in columns {
                guard let url = Bundle.main.url(forResource: "indoor_\(row)_\(column)", withExtension: "json"),
                      let data = try? Data(contentsOf: url),
                      let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data) else { continue }
                for feature in response.features where seen.insert(feature.id).inserted { all.append(feature) }
            }
        }
        return all
    }

    static func bounds(of area: Area) -> (Double, Double, Double, Double) {
        if let box = area.box, box.count == 4 { return (box[0], box[1], box[2], box[3]) }
        let c = area.center ?? [0, 0], r = area.radius ?? 200
        let dLat = r / 111_320, dLon = r / (111_320 * cos(c[0] * .pi / 180))
        return (c[0] - dLat, c[1] - dLon, c[0] + dLat, c[1] + dLon)
    }

    static func inArea(_ area: Area, _ point: CLLocationCoordinate2D) -> Bool {
        if let box = area.box, box.count == 4 {
            return (box[0]...box[2]).contains(point.latitude) && (box[1]...box[3]).contains(point.longitude)
        }
        guard let c = area.center else { return false }
        return metres(CLLocationCoordinate2D(latitude: c[0], longitude: c[1]), point) <= (area.radius ?? 200)
    }

    /// A grid of searches over the area: 200 m apart with a 140 m reach, so neighbours overlap.
    /// At an airport only where a terminal is within reach (the apron and car parks are skipped).
    static func searchCentres(for area: Area, terminals: [IndoorFeature]) -> [(coordinate: CLLocationCoordinate2D, radius: Double)] {
        let (s, w, n, e) = bounds(of: area)
        let spacing = 200.0, radius = 140.0
        let dLat = spacing / 111_320, dLon = spacing / (111_320 * cos(s * .pi / 180))
        var points: [(CLLocationCoordinate2D, Double)] = []
        var lat = s + dLat / 2
        while lat < n + dLat / 2 {
            var lon = w + dLon / 2
            while lon < e + dLon / 2 {
                let point = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                let wanted = terminals.isEmpty
                    ? inArea(area, point) || metres(point, CLLocationCoordinate2D(latitude: (s + n) / 2, longitude: (w + e) / 2)) < radius
                    : terminals.contains { IndoorViewModel.contains($0.coordinates, point) || distance(point, toRing: $0.coordinates) < radius }
                if wanted { points.append((point, radius)) }
                lon += dLon
            }
            lat += dLat
        }
        if points.isEmpty {
            points = [(CLLocationCoordinate2D(latitude: (s + n) / 2, longitude: (w + e) / 2), max(150, area.radius ?? 150))]
        }
        return points.map { (coordinate: $0.0, radius: $0.1) }
    }

    /// One search, paced under MapKit's allowance (about 50 a minute) and retried when throttled.
    static func search(_ point: CLLocationCoordinate2D, radius: Double) async -> [IndoorPOI]? {
        for attempt in 0..<4 {
            try? await Task.sleep(for: .milliseconds(1_300))
            let request = MKLocalPointsOfInterestRequest(center: point, radius: radius)
            do {
                let items = try await MKLocalSearch(request: request).start().mapItems
                if ProcessInfo.processInfo.environment["INDOOR_AUDIT_VERBOSE"] == "1" { print("[audit] search r=\(Int(radius)) → \(items.count)") }
                return items.compactMap { item in
                    guard let name = item.name, !name.isEmpty else { return nil }
                    let coordinate = item.location.coordinate
                    return IndoorPOI(id: "apple:\(name)|\((coordinate.latitude * 20_000).rounded())|\((coordinate.longitude * 20_000).rounded())",
                                     name: name,
                                     category: IndoorPOI.category(appleRawCategory: item.pointOfInterestCategory?.rawValue, name: name, isAirport: true),
                                     level: nil, coordinate: coordinate, hint: item.pointOfInterestCategory?.rawValue,
                                     statedFloor: StatedFloor.floor(in: item.address?.fullAddress) ?? StatedFloor.floor(in: name))
                }
            } catch let error as MKError where error.code == .placemarkNotFound {
                return []
            } catch let error as MKError where error.code == .loadingThrottled {
                try? await Task.sleep(for: .seconds(20 * (attempt + 1)))
            } catch {
                try? await Task.sleep(for: .seconds(3))
            }
        }
        return nil
    }

    // MARK: - Geometry and names

    static func metres(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    static func distance(_ point: CLLocationCoordinate2D, toRing ring: [CLLocationCoordinate2D]) -> Double {
        guard ring.count > 1 else { return .greatestFiniteMagnitude }
        let origin = MKMapPoint(point)
        return zip(ring, ring.dropFirst()).map { a, b in
            let start = MKMapPoint(a), end = MKMapPoint(b)
            let dx = end.x - start.x, dy = end.y - start.y
            let t = min(1, max(0, ((origin.x - start.x) * dx + (origin.y - start.y) * dy) / max(dx * dx + dy * dy, 0.000001)))
            return origin.distance(to: MKMapPoint(x: start.x + t * dx, y: start.y + t * dy))
        }.min() ?? .greatestFiniteMagnitude
    }

    /// "Starbucks" and "Starbucks Coffee", "Hudson" and "Hudson News": one contains the other.
    static func looselySame(_ a: String, _ b: String) -> Bool {
        IndoorAppleAudit.looselySame(a, b)
    }
}

/// The audit's name rules, kept apart so they can be tested without the network.
enum IndoorAppleAudit {
    static func key(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func looselySame(_ a: String, _ b: String) -> Bool {
        let x = key(a), y = key(b)
        guard x.count >= 4, y.count >= 4 else { return false }
        return x.hasPrefix(y) || y.hasPrefix(x)
    }

    /// Names that say what a thing is, not which one: there are dozens of each in a terminal.
    static func isGeneric(_ name: String) -> Bool {
        let generic: Set<String> = ["restroom", "restrooms", "elevator", "escalator", "stairs", "atm", "information",
                                    "checkindesk", "familyrestroom", "toilets", "toilet", "lockers", "waterfountain",
                                    "baggageclaim", "security", "exit", "entrance", "taxi", "lounge", "bar", "cafe", "shop"]
        return generic.contains(key(name))
    }
}

final class IndoorAppleAuditRuleTests: XCTestCase {
    func testLooseNamesMatchBrandsNotWords() {
        XCTAssertTrue(IndoorAppleAudit.looselySame("Starbucks", "Starbucks Coffee"))
        XCTAssertTrue(IndoorAppleAudit.looselySame("Hudson News", "Hudson"))
        XCTAssertFalse(IndoorAppleAudit.looselySame("Bar", "Bar Symon"))
        XCTAssertFalse(IndoorAppleAudit.looselySame("Shake Shack", "Starbucks"))
        XCTAssertTrue(IndoorAppleAudit.isGeneric("Restroom"))
        XCTAssertFalse(IndoorAppleAudit.isGeneric("Hudson News"))
    }

    @MainActor
    func testFloorSourcesGoTwinStatedRoomNeighbourGuess() {
        let at = CLLocationCoordinate2D(latitude: 40.6413, longitude: -73.7781)
        let place = IndoorPOI(id: "apple:x", name: "Shop", category: .shop, level: nil, coordinate: at)
        let twin = IndoorPOI(id: "osm:1", name: "Shop", category: .shop, level: 2, coordinate: at)
        XCTAssertEqual(IndoorViewModel.resolvedFloors(for: place, twin: twin, mapped: [], osm: [], venueLevels: [0, 1, 2], mainLevel: 1).source, .twin)
        var stated = place
        stated.statedFloor = 2
        let fromAddress = IndoorViewModel.resolvedFloors(for: stated, twin: nil, mapped: [], osm: [], venueLevels: [0, 1, 2], mainLevel: 1)
        XCTAssertEqual(fromAddress.source, .stated)
        XCTAssertEqual(fromAddress.floors, [1], "a venue counting from 0 calls the sign's Level 2 floor 1")
        let ring = IndoorViewModel.square(around: at, halfSide: 5)
        let room = IndoorFeature(id: 9, kind: .shop, name: "Room", levels: [3], coordinates: ring, isArea: true)
        XCTAssertEqual(IndoorViewModel.resolvedFloors(for: place, twin: nil, mapped: [room], osm: [], venueLevels: [3], mainLevel: 1).floors, [3])
        let neighbour = IndoorPOI(id: "osm:2", name: "Next door", category: .shop, level: 4,
                                  coordinate: CLLocationCoordinate2D(latitude: at.latitude + 0.0001, longitude: at.longitude))
        XCTAssertEqual(IndoorViewModel.resolvedFloors(for: place, twin: nil, mapped: [], osm: [neighbour], venueLevels: [4], mainLevel: 1).source, .neighbour)
        XCTAssertEqual(IndoorViewModel.resolvedFloors(for: place, twin: nil, mapped: [], osm: [], venueLevels: [], mainLevel: 1).source, .mainFloor)
        XCTAssertEqual(IndoorViewModel.resolvedFloors(for: place, twin: nil, mapped: [], osm: [], venueLevels: [], mainLevel: nil).source, .none)
    }
}
