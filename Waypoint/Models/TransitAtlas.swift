import CoreLocation
import Foundation

/// One city's lines, stations and entrances, as `Scripts/transit_atlas.py` writes them.
struct TransitCity: Decodable, Sendable {
    /// A stretch of one colour on the map, with the services that share it.
    struct Line: Decodable, Sendable {
        /// "RRGGBB".
        let color: String
        /// metro, rail, light_rail, monorail, tram or ferry.
        let mode: String
        /// How many line widths to the right of its path it is drawn, so a corridor's lines lie
        /// side by side.
        let side: Double
        /// The services with short names here: "A", "C", "E".
        let badges: [String]
        /// The branch or line, when its name isn't short: "Babylon".
        let name: String
        /// Google-encoded.
        let path: String

        enum CodingKeys: String, CodingKey { case color = "c", mode = "m", side = "s", badges = "r", name = "n", path = "p" }
    }

    struct Station: Decodable, Sendable {
        let name: String
        let latitude: Double
        let longitude: Double
        let mode: String
        /// [text, "RRGGBB"], in reading order. A line with no short name has no text.
        let badges: [[String]]
        let networks: [String]

        var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }

        enum CodingKeys: String, CodingKey { case name = "n", latitude = "a", longitude = "o", mode = "m", badges = "b", networks = "w" }
    }

    struct Entrance: Decodable, Sendable {
        let latitude: Double
        let longitude: Double
        /// An elevator, a ramp or marked for wheelchairs.
        let isStepFree: Bool
        /// Its letter or number, where it has one.
        let label: String

        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            latitude = try row.decode(Double.self)
            longitude = try row.decode(Double.self)
            isStepFree = try row.decode(Int.self) == 1
            label = try row.decode(String.self)
        }
    }

    let lines: [Line]
    let stations: [Station]
    let entrances: [Entrance]
}

/// One city's bus routes, as `Scripts/bus_atlas.py` writes them.
struct BusCity: Decodable, Sendable {
    /// A street, or a stretch of one, with the same routes all along it.
    struct Street: Decodable, Sendable {
        /// Places in `routes`.
        let on: [Int]
        /// Google-encoded.
        let path: String

        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            on = try row.decode([Int].self)
            path = try row.decode(String.self)
        }
    }

    /// What the bus says on its front. Two operators' "1" are two routes.
    let routes: [String]
    let lines: [Street]

    /// What a street's plate says: "M1 · M2 · M3", and past four "M1 · M2 · M3 +5".
    func label(_ street: Street) -> String { Self.label(street.on.compactMap { routes.indices.contains($0) ? routes[$0] : nil }) }

    static func label(_ refs: [String]) -> String {
        let all = Set(refs).sorted { $0.compare($1, options: [.numeric, .caseInsensitive]) == .orderedAscending }
        return all.count > 4 ? all.prefix(3).joined(separator: " · ") + " +\(all.count - 3)" : all.joined(separator: " · ")
    }
}

/// The cities that ship with the app (TransitAtlas.bin, and BusAtlas.bin in the same format): an index, then each city compressed on its
/// own, so only the ones being looked at are ever unpacked. Works with no signal.
struct TransitAtlas: Sendable {
    struct Entry: Decodable, Sendable, Identifiable, Equatable {
        let id: String
        let name: String
        /// South, west, north, east.
        let box: [Double]
        fileprivate let at: Int
        fileprivate let size: Int

        func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
            box[0] <= coordinate.latitude && coordinate.latitude <= box[2] && box[1] <= coordinate.longitude && coordinate.longitude <= box[3]
        }

        func overlaps(_ other: CameraBox) -> Bool {
            box[0] <= other.north && box[2] >= other.south && box[1] <= other.east && box[3] >= other.west
        }
    }

    static let shared = TransitAtlas(resource: "TransitAtlas")
    /// The same cities' bus routes, apart so that looking at the subway never unpacks them.
    static let buses = TransitAtlas(resource: "BusAtlas")

    private init(resource: String) {
        self.init(data: Bundle.main.url(forResource: resource, withExtension: "bin")
            .flatMap { try? Data(contentsOf: $0, options: .alwaysMapped) })
    }

    let entries: [Entry]
    private let cities: Data

    /// A file that isn't whole or isn't this format has no cities.
    init(data: Data?) {
        entries = Self.index(of: data) ?? []
        guard let data, !entries.isEmpty else { cities = Data(); return }
        cities = data.dropFirst(8 + Self.indexSize(of: data))
    }

    private static func indexSize(of data: Data) -> Int {
        Int(data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) })
    }

    private static func index(of data: Data?) -> [Entry]? {
        guard let data, data.count > 8, data.prefix(4) == Data("KTA1".utf8) else { return nil }
        let size = indexSize(of: data)
        guard data.count >= 8 + size,
              let entries = try? JSONDecoder().decode([Entry].self, from: data.dropFirst(8).prefix(size)),
              entries.allSatisfy({ $0.box.count == 4 && $0.at >= 0 && $0.size > 0 && 8 + size + $0.at + $0.size <= data.count })
        else { return nil }
        return entries
    }

    func city(_ entry: Entry) -> TransitCity? { unpack(entry) }

    func busCity(_ entry: Entry) -> BusCity? { unpack(entry) }

    private func unpack<City: Decodable>(_ entry: Entry) -> City? {
        let start = cities.startIndex + entry.at
        let packed = Data(cities[start..<start + entry.size])
        guard let json = try? (packed as NSData).decompressed(using: .zlib) as Data else { return nil }
        return try? JSONDecoder().decode(City.self, from: json)
    }

    /// The city the map is over: where two boxes meet, the one listed first, whose lines are drawn.
    func entry(at coordinate: CLLocationCoordinate2D) -> Entry? { entries.first { $0.contains(coordinate) } }

    /// The cities in view, nearest the middle first.
    func entries(in box: CameraBox, around center: CLLocationCoordinate2D) -> [Entry] {
        func distance(_ entry: Entry) -> Double {
            hypot((entry.box[0] + entry.box[2]) / 2 - center.latitude,
                  ((entry.box[1] + entry.box[3]) / 2 - center.longitude) * cos(center.latitude * .pi / 180))
        }
        return entries.filter { $0.overlaps(box) }.sorted { distance($0) < distance($1) }
    }
}
