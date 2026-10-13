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
    }

    let id: Int64
    let kind: Kind
    let name: String?
    /// Every floor this feature appears on; a staircase or an atrium often spans several.
    let levels: [Double]
    let coordinates: [CLLocationCoordinate2D]
    /// Closed rings are filled; open ones (walls, steps) are only stroked.
    let isArea: Bool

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
        if value < 0 { return "B\(Int(abs(value).rounded()))" }
        if value == value.rounded() { return "\(Int(value))" }
        return String(format: "%.1f", value)
    }
}

enum IndoorMapParsing {
    /// OSM's `level` tag is a free-form string: "1", "-1", "0;1", "1-3", "0.5".
    static func levels(from raw: String?) -> [Double] {
        guard let raw else { return [] }
        var result = Set<Double>()
        for part in raw.split(separator: ";") {
            let text = part.trimmingCharacters(in: .whitespaces)
            if let value = Double(text) {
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
        guard let lower, let upper, lower <= upper, upper - lower <= 60 else { return nil }
        return lower...upper
    }

    static func kind(for tags: [String: String], isClosed: Bool) -> IndoorFeature.Kind? {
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
    struct Element: Decodable {
        let type: String
        let id: Int64
        let tags: [String: String]?
        let geometry: [Point]?
    }
    let elements: [Element]

    var features: [IndoorFeature] {
        elements.compactMap { element in
            guard element.type == "way", let tags = element.tags, let points = element.geometry, points.count >= 2 else { return nil }
            let first = points.first!, last = points.last!
            let closed = points.count >= 4 && first.lat == last.lat && first.lon == last.lon
            guard let kind = IndoorMapParsing.kind(for: tags, isClosed: closed) else { return nil }
            var levels = IndoorMapParsing.levels(from: tags["level"])
            if levels.isEmpty { levels = IndoorMapParsing.levels(from: tags["repeat_on"]) }
            // Untagged indoor features are conventionally on the ground floor.
            if levels.isEmpty { levels = [0] }
            return IndoorFeature(
                id: element.id,
                kind: kind,
                name: tags["name"],
                levels: levels,
                coordinates: points.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) },
                isArea: closed && kind != .wall && kind != .stairs
            )
        }
    }
}
