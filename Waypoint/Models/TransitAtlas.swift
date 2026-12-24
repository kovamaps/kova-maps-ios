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
struct BusCity: Sendable {
    /// A street, or a stretch of one, with the same routes all along it.
    struct Street: Sendable {
        /// Its place in `sets`.
        let set: Int
        let path: [CLLocationCoordinate2D]
    }

    /// What the bus says on its front. Two operators' "1" are two routes.
    let routes: [String]
    /// Places in `routes`: the routes a street can have. Far fewer than there are streets.
    let sets: [[Int]]
    /// Busiest last, so it is drawn on top.
    let lines: [Street]

    /// Nil when the bytes aren't whole.
    init?(_ data: Data) {
        guard data.count > 32 else { return nil }
        var parts: [Reader] = []
        var at = 32
        for part in 0..<8 {
            let size = Int(data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: part * 4, as: UInt32.self)) })
            guard size <= data.count - at else { return nil }
            parts.append(Reader(bytes: [UInt8](data[data.startIndex + at..<data.startIndex + at + size])))
            at += size
        }
        guard at == data.count, let routes = try? JSONDecoder().decode([String].self, from: Data(parts[0].bytes)) else { return nil }
        var counts = parts[1], starts = parts[2], norths = parts[3], easts = parts[4], far = parts[5], known = parts[6], changes = parts[7]
        var sets: [[Int]] = [], recent: [Int] = [], lines: [Street] = []
        var latitude = 0, longitude = 0
        while !counts.isAtEnd {
            guard let count = counts.number(), count > 1 else { return nil }
            if count & 1 == 1 {
                guard let north = starts.signed(), let east = starts.signed() else { return nil }
                latitude += north
                longitude += east
            }
            func here() -> CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: Double(latitude) / 5e4, longitude: Double(longitude) / 5e4) }
            guard count >> 1 <= norths.left else { return nil }
            var path = [here()]
            path.reserveCapacity(count >> 1 + 1)
            for _ in 0..<count >> 1 {
                guard let north = Self.step(&norths, &far), let east = Self.step(&easts, &far) else { return nil }
                latitude += north
                longitude += east
                path.append(here())
            }
            guard let place = known.byte() else { return nil }
            let set: Int
            if place < 200 {
                guard place < recent.count else { return nil }
                set = recent.remove(at: Int(place))
            } else {
                guard let changed = changes.number(), place == 216 || place - 200 < recent.count else { return nil }
                var on = place == 216 ? Set<Int>() : Set(sets[recent[Int(place) - 200]])
                var route = 0
                for _ in 0..<changed {
                    guard let next = changes.number(), next < routes.count - route else { return nil }
                    route += next
                    if on.remove(route) == nil { on.insert(route) }
                }
                set = sets.count
                sets.append(on.sorted())
            }
            recent.insert(set, at: 0)
            if recent.count > 200 { recent.removeLast() }
            lines.append(Street(set: set, path: path))
        }
        // The streams end together: anything left over belongs to streets that were not counted.
        guard [starts, norths, easts, far, known, changes].allSatisfy(\.isAtEnd) else { return nil }
        self.routes = routes
        self.sets = sets
        self.lines = lines.sorted { sets[$0.set].count < sets[$1.set].count }
    }

    /// One byte, or the next long step when the byte says so.
    private static func step(_ steps: inout Reader, _ far: inout Reader) -> Int? {
        guard let step = steps.byte() else { return nil }
        return step == 255 ? far.signed() : Reader.signed(Int(step))
    }

    private struct Reader {
        let bytes: [UInt8]
        private var at = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        var isAtEnd: Bool { at == bytes.count }
        var left: Int { bytes.count - at }

        mutating func byte() -> UInt8? {
            guard at < bytes.count else { return nil }
            defer { at += 1 }
            return bytes[at]
        }

        /// Seven bits to a byte, lowest first; nothing here needs more than 32.
        mutating func number() -> Int? {
            var value = 0
            for shift in stride(from: 0, through: 28, by: 7) {
                guard let next = byte() else { return nil }
                value |= Int(next & 127) << shift
                if next < 128 { return value }
            }
            return nil
        }

        mutating func signed() -> Int? { number().map(Self.signed) }

        static func signed(_ value: Int) -> Int { value & 1 == 0 ? value >> 1 : -(value + 1) >> 1 }
    }

    /// The routes on a street.
    func on(_ street: Street) -> [Int] { sets[street.set] }

    /// What a street's plate says: "M1 · M2 · M3", and past four "M1 · M2 · M3 +5".
    func label(_ street: Street) -> String { label(set: street.set) }

    func label(set: Int) -> String { Self.label(sets[set].map { routes[$0] }) }

    static func label(_ refs: [String]) -> String {
        let all = Set(refs).sorted { $0.compare($1, options: [.numeric, .caseInsensitive]) == .orderedAscending }
        return all.count > 4 ? all.prefix(3).joined(separator: " · ") + " +\(all.count - 3)" : all.joined(separator: " · ")
    }
}

/// The cities that ship with the app (TransitAtlas.bin, and BusAtlas.bin): an index, then each city compressed
/// on its own, so only the ones being looked at are ever unpacked. Works with no signal.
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
        guard let data, data.count > 8, [Data("KTA1".utf8), Data("KTB2".utf8)].contains(data.prefix(4)) else { return nil }
        let size = indexSize(of: data)
        guard data.count >= 8 + size,
              let entries = try? JSONDecoder().decode([Entry].self, from: data.dropFirst(8).prefix(size)),
              entries.allSatisfy({ $0.box.count == 4 && $0.at >= 0 && $0.size > 0 && 8 + size + $0.at + $0.size <= data.count })
        else { return nil }
        return entries
    }

    func city(_ entry: Entry) -> TransitCity? {
        unpack(entry, .zlib).flatMap { try? JSONDecoder().decode(TransitCity.self, from: $0) }
    }

    func busCity(_ entry: Entry) -> BusCity? { unpack(entry, .lzma).flatMap(BusCity.init) }

    private func unpack(_ entry: Entry, _ algorithm: NSData.CompressionAlgorithm) -> Data? {
        let start = cities.startIndex + entry.at
        return try? (Data(cities[start..<start + entry.size]) as NSData).decompressed(using: algorithm) as Data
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
