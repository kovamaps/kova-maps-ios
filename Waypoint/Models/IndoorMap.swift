import CoreLocation
import Foundation

/// One drawable thing inside a building — a shop, a corridor, a wall, a staircase — taken from
/// OpenStreetMap's indoor tagging.
///
/// Apple's indoor maps come from venue owners through its own programme and aren't available to
/// other apps, so this is built from the open data instead. Coverage is whatever volunteers have
/// mapped: rich at Grand Central and JFK, thin at LaGuardia.
struct IndoorFeature: Identifiable {
    enum Kind: Equatable {
        case room, corridor, area, shop, amenity, gate, stairs, wall
        /// The terminal or station building itself, drawn under every floor as the venue's base.
        case footprint
    }

    let id: Int64
    let kind: Kind
    let name: String?
    /// Every floor this feature appears on; a staircase or an atrium often spans several.
    let levels: [Double]
    let coordinates: [CLLocationCoordinate2D]
    /// Closed rings are filled; open ones (walls, steps) are only stroked.
    let isArea: Bool
    /// The OSM `shop` / `amenity` value, used to pick a point's icon and colour.
    var subtype: String? = nil

    var centroid: CLLocationCoordinate2D {
        guard !coordinates.isEmpty else { return CLLocationCoordinate2D(latitude: 0, longitude: 0) }
        let lat = coordinates.reduce(0) { $0 + $1.latitude } / Double(coordinates.count)
        let lon = coordinates.reduce(0) { $0 + $1.longitude } / Double(coordinates.count)
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

/// A floor, as the level picker shows it.
struct IndoorLevel: Identifiable, Equatable {
    let value: Double
    var id: Double { value }

    /// "B1" below ground, otherwise the number — the way Apple's picker reads.
    var label: String {
        if value < 0 {
            let magnitude = abs(value)
            return magnitude == magnitude.rounded() ? "B\(Int(magnitude))" : "B" + String(format: "%g", magnitude)
        }
        if value == value.rounded() { return "\(Int(value))" }
        return String(format: "%.1f", value)
    }
}

enum IndoorMapParsing {
    /// OSM's `level` tag is a free-form string: "1", "-1", "0;1", "1-3", "0.5".
    static func levels(from raw: String?) -> [Double] {
        guard let raw else { return [] }
        var result = Set<Double>()
        // Some mappers list floors with commas ("0,1,2" for a three-storey department store).
        // A comma is a decimal point only in the one form floors really use: "0,5".
        let commaParts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let isCommaList = !raw.contains(";") && commaParts.count >= 2
            && commaParts.allSatisfy { Int($0) != nil } && !(commaParts.count == 2 && commaParts[1] == "5")
        for part in raw.split(separator: isCommaList ? "," : ";") {
            let text = part.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            if let value = Double(text), value.isFinite {
                result.insert(value)
            } else if let range = parseRange(text) {
                for step in stride(from: range.lowerBound, through: range.upperBound, by: 1) { result.insert(step) }
            }
        }
        return result.sorted()
    }

    /// "1-3" → 1...3, "-1-2" → -1...2. A leading minus is a sign, not a separator.
    private static func parseRange(_ text: String) -> ClosedRange<Double>? {
        guard text.count > 2 else { return nil }
        let body = text.dropFirst()
        guard let split = body.firstIndex(of: "-") else { return nil }
        let lower = Double(text[text.startIndex..<split])
        let upper = Double(text[text.index(after: split)...])
        guard let lower, let upper, lower.isFinite, upper.isFinite, lower <= upper, upper - lower <= 60 else { return nil }
        return lower...upper
    }

    static func kind(for tags: [String: String], isClosed: Bool) -> IndoorFeature.Kind? {
        if isClosed, tags["indoor"] == nil,
           tags["aeroway"] == "terminal" || ["train_station", "transportation"].contains(tags["building"] ?? "") {
            return .footprint
        }
        if tags["aeroway"] == "gate" { return .gate }
        if tags["highway"] == "steps" || tags["highway"] == "elevator" { return .stairs }
        if tags["shop"] != nil { return isClosed ? .shop : nil }
        if tags["amenity"] != nil, tags["level"] != nil || tags["indoor"] != nil { return isClosed ? .amenity : nil }
        switch tags["indoor"] {
        case "room": return isClosed ? .room : nil
        case "corridor": return isClosed ? .corridor : nil
        case "area": return isClosed ? .area : nil
        case "wall": return .wall
        case "yes": return isClosed ? .room : nil
        default: return nil
        }
    }
}

struct OverpassIndoorResponse: Decodable {
    struct Point: Decodable { let lat: Double; let lon: Double }
    struct Member: Decodable {
        let role: String?
        let geometry: [Point]?
    }
    struct Element: Decodable {
        let type: String
        let id: Int64
        let tags: [String: String]?
        let geometry: [Point]?
        let lat: Double?
        let lon: Double?
        let members: [Member]?
    }
    let elements: [Element]

    var features: [IndoorFeature] {
        elements.flatMap { element -> [IndoorFeature] in
            if element.type == "relation" { return Self.footprints(from: element) }
            return [Self.feature(from: element)].compactMap { $0 }
        }
    }

    /// Terminal and station outlines are often multipolygon relations: big buildings get split
    /// into several ways, which have to be joined back into closed rings.
    private static func footprints(from element: Element) -> [IndoorFeature] {
        guard let tags = element.tags,
              tags["aeroway"] == "terminal" || ["train_station", "transportation"].contains(tags["building"] ?? "")
        else { return [] }
        // A missing or blank role counts as outline too: Penn Station is a `site` relation whose
        // member ways all have role "".
        let outers = (element.members ?? []).filter { ["outer", ""].contains($0.role ?? "") }.compactMap(\.geometry)
        return stitch(outers).enumerated().map { index, ring in
            IndoorFeature(
                id: element.id * 100 + Int64(index),
                kind: .footprint,
                name: tags["name"],
                levels: [0],
                coordinates: ring.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) },
                isArea: true)
        }
    }

    /// Joins way segments end to end until each ring closes; segments that never close are dropped.
    static func stitch(_ segments: [[Point]]) -> [[Point]] {
        func same(_ a: Point, _ b: Point) -> Bool { a.lat == b.lat && a.lon == b.lon }
        var remaining = segments.filter { $0.count >= 2 }
        var rings: [[Point]] = []
        while var ring = remaining.first {
            remaining.removeFirst()
            var grew = true
            while !same(ring.first!, ring.last!) && grew {
                grew = false
                for (index, segment) in remaining.enumerated() {
                    if same(ring.last!, segment.first!) { ring += segment.dropFirst() }
                    else if same(ring.last!, segment.last!) { ring += segment.reversed().dropFirst() }
                    else { continue }
                    remaining.remove(at: index)
                    grew = true
                    break
                }
            }
            if ring.count >= 4 && same(ring.first!, ring.last!) { rings.append(ring) }
        }
        return rings
    }

    private static func feature(from element: Element) -> IndoorFeature? {
        if element.type == "node" { return Self.point(from: element) }
        guard element.type == "way", let tags = element.tags, let points = element.geometry, points.count >= 2 else { return nil }
        let first = points.first!, last = points.last!
        let closed = points.count >= 4 && first.lat == last.lat && first.lon == last.lon
        guard let kind = IndoorMapParsing.kind(for: tags, isClosed: closed) else { return nil }
        var levels = IndoorMapParsing.levels(from: tags["level"])
        levels = Array(Set(levels + IndoorMapParsing.levels(from: tags["repeat_on"]))).sorted()
        // Missing floor information stays unknown rather than inventing a ground floor.
        return IndoorFeature(
            id: element.id,
            kind: kind,
            name: tags["name"],
            levels: levels,
            coordinates: points.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) },
            isArea: closed && kind != .wall && kind != .stairs,
            subtype: tags["shop"] ?? tags["amenity"]
        )
    }

    /// Shops, cafés and gates are usually mapped as single points rather than outlines.
    private static func point(from element: Element) -> IndoorFeature? {
        guard let tags = element.tags, let lat = element.lat, let lon = element.lon else { return nil }
        let kind: IndoorFeature.Kind
        if tags["aeroway"] == "gate" { kind = .gate }
        else if tags["shop"] != nil { kind = .shop }
        else if tags["amenity"] != nil { kind = .amenity }
        else { return nil }
        let levels = IndoorMapParsing.levels(from: tags["level"])
        // Keep gates with unknown floors for the directory without inventing an assignment.
        guard !levels.isEmpty || kind == .gate else { return nil }
        return IndoorFeature(
            id: element.id,
            kind: kind,
            name: tags["name"] ?? tags["ref"],
            levels: levels,
            coordinates: [CLLocationCoordinate2D(latitude: lat, longitude: lon)],
            isArea: false,
            subtype: tags["shop"] ?? tags["amenity"]
        )
    }
}

/// A place inside a venue, as a dot or a named badge on the floor plan.
struct IndoorPOI: Identifiable, Sendable {
    enum Category: String, CaseIterable, Sendable {
        case food, shop, attraction, restroom, transit, gate, info, service, other

        var title: String {
            switch self {
            case .food: "Food & Drink"
            case .shop: "Shops"
            case .attraction: "Rides & Attractions"
            case .restroom: "Restrooms"
            case .transit: "Transit"
            case .gate: "Gates"
            case .info: "Information"
            case .service: "Services"
            case .other: "Other"
            }
        }
    }

    let id: String
    let name: String
    let category: Category
    /// Nil when the source didn't say which floor (Apple's place data has no floor field).
    let level: Double?
    let coordinate: CLLocationCoordinate2D
    var additionalLevels: [Double] = []
    /// Apple's raw category or OSM's `shop`/`amenity` value — picks the icon (shirt, cocktail…).
    var hint: String? = nil
    /// The floor the place's own address states ("Level 2"), counted from 1. See `StatedFloor`.
    var statedFloor: Int? = nil

    var floors: [Double] { Array(Set(additionalLevels + (level.map { [$0] } ?? []))).sorted() }

    /// Named food, shops and stations get an icon and a label; the rest are dots, as in Apple Maps.
    var isProminent: Bool {
        [.food, .shop, .attraction, .transit].contains(category) && !Self.genericNames.contains(name.lowercased())
    }

    private static let genericNames: Set<String> = ["escalator", "stairs", "elevator", "restroom", "check-in desk"]

    /// Apple's category for a place, falling back to its name for the many indoor places
    /// (escalators, check-in desks) that come back without one.
    static func category(appleRawCategory raw: String?, name: String) -> Category {
        let raw = raw?.replacingOccurrences(of: "MKPOICategory", with: "") ?? ""
        switch raw {
        case "Restaurant", "Cafe", "Bakery", "Brewery", "FoodMarket", "Winery", "Distillery", "Nightlife":
            return .food
        case "Store", "Beauty", "Pharmacy":
            return .shop
        // What people come to a park, a pier or a district for: rides, shows, museums.
        case "AmusementPark", "Aquarium", "Zoo", "Museum", "Theater", "MovieTheater", "MusicVenue",
             "Planetarium", "Fairground", "GoKart", "MiniGolf", "Bowling", "Skating", "RockClimbing",
             "Landmark", "Castle", "Fortress", "NationalMonument", "Stadium", "ConventionCenter":
            return .attraction
        case "Restroom":
            return .restroom
        case "PublicTransport", "AirportTerminal", "Airport", "Airport Gate":
            return .transit
        case "InformationBooth":
            return .info
        case "":
            break
        default:
            return .service
        }
        let lower = name.lowercased()
        if lower.contains("restroom") || lower.contains("bathroom") { return .restroom }
        if lower.hasPrefix("gate ") { return .gate }
        if lower.contains("information") { return .info }
        return .service
    }

    static func category(osmKind kind: IndoorFeature.Kind, subtype: String?) -> Category {
        switch kind {
        case .gate: return .gate
        case .shop: return .shop
        default: break
        }
        switch subtype {
        case "restaurant", "cafe", "fast_food", "bar", "pub", "food_court", "ice_cream": return .food
        case "toilets": return .restroom
        case "information": return .info
        default: return .service
        }
    }
}
