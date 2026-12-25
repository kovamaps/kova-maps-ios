import CoreLocation
import Foundation

/// A box on the map, in degrees.
struct CameraBox: Equatable, Sendable {
    var south, west, north, east: Double

    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        (south...north).contains(coordinate.latitude) && (west...east).contains(coordinate.longitude)
    }

    func contains(_ other: CameraBox) -> Bool {
        south <= other.south && north >= other.north && west <= other.west && east >= other.east
    }

    func overlaps(_ other: CameraBox) -> Bool {
        south <= other.north && north >= other.south && west <= other.east && east >= other.west
    }

    func union(_ other: CameraBox) -> CameraBox {
        CameraBox(south: min(south, other.south), west: min(west, other.west),
                  north: max(north, other.north), east: max(east, other.east))
    }

    /// The part of it inside `other`, or nil when they don't meet.
    func intersection(_ other: CameraBox) -> CameraBox? {
        guard overlaps(other) else { return nil }
        return CameraBox(south: max(south, other.south), west: max(west, other.west),
                         north: min(north, other.north), east: min(east, other.east))
    }

    /// `metres` more on every side.
    func grown(by metres: Double) -> CameraBox {
        let lat = metres / 111_195, lon = lat / max(cos(max(abs(south), abs(north)) * .pi / 180), 0.01)
        return CameraBox(south: south - lat, west: west - lon, north: north + lat, east: east + lon)
    }

    init(south: Double, west: Double, north: Double, east: Double) {
        self.south = min(south, north); self.north = max(south, north)
        self.west = min(west, east); self.east = max(west, east)
    }

    /// `metres` either side of a point.
    init(around center: CLLocationCoordinate2D, metres: Double) {
        let lat = metres / 111_195, lon = lat / max(cos(center.latitude * .pi / 180), 0.01)
        self.init(south: center.latitude - lat, west: center.longitude - lon,
                  north: center.latitude + lat, east: center.longitude + lon)
    }

    /// Around a line, with a margin. Nil for an empty one.
    init?(line: [CLLocationCoordinate2D], margin metres: Double) {
        guard let first = line.first else { return nil }
        var south = first.latitude, north = south, west = first.longitude, east = west
        for point in line {
            south = min(south, point.latitude); north = max(north, point.latitude)
            west = min(west, point.longitude); east = max(east, point.longitude)
        }
        let lat = metres / 111_195, lon = lat / max(cos(max(abs(south), abs(north)) * .pi / 180), 0.01)
        self.init(south: south - lat, west: west - lon, north: north + lat, east: east + lon)
    }
}

/// The enforcement cameras that ship inside the app, built by `Scripts/speed_cameras.py`: every
/// speed, red-light and average-speed camera OpenStreetMap has worldwide (outside the countries of
/// `CameraWarningLaw`, whose cameras aren't in the file at all), and the sites cities list themselves.
///
/// They are what a drive starts with, and all it has offline or while Overpass is busy. A live
/// answer for an area replaces the OpenStreetMap part there; ids are the same in both.
struct SpeedCameraBundle: Sendable {
    /// Loaded off the main thread on first use; the file is mapped, not read.
    static let shared = SpeedCameraBundle(
        world: Bundle.main.url(forResource: "SpeedCameras", withExtension: "bin").flatMap { try? Data(contentsOf: $0, options: .alwaysMapped) },
        cities: ["NYCEnforcementCameras", "CityEnforcementCameras"].compactMap { name in
            Bundle.main.url(forResource: name, withExtension: "json").flatMap { try? Data(contentsOf: $0) }
        },
        countries: Bundle.main.url(forResource: "CountryEnforcementCameras", withExtension: "bin").flatMap { try? Data(contentsOf: $0, options: .alwaysMapped) })

    /// The day the OpenStreetMap data is from.
    var date: Date { world.date }
    var count: Int { world.count }
    /// The cameras cities and states publish themselves: New York's from its ticket records, the
    /// rest from their lists (`city_cameras` in the script names them).
    let citySites: [SpeedCamera]
    /// The national lists, South Korea's and Taiwan's: too long to hold as cameras.
    var countryCount: Int { countries.count }
    private let world: SpeedCameraRecords
    private let countries: SpeedCameraRecords

    init(world: Data?, cities: [Data] = [], countries: Data? = nil) {
        citySites = cities.flatMap { SpeedCameraService.parseOfficial($0) ?? [] }
        self.world = SpeedCameraRecords(world)
        self.countries = SpeedCameraRecords(countries)
    }

    /// OpenStreetMap's cameras in a box.
    func cameras(in box: CameraBox) -> [SpeedCamera] { world.cameras(in: box) }

    /// What the authorities in a box list themselves. Theirs name the traffic a camera watches.
    func citySites(in box: CameraBox) -> [SpeedCamera] {
        citySites.filter { box.contains($0.coordinate) } + countries.cameras(in: box).map { camera in
            var camera = camera
            camera.watchesNamedTraffic = !camera.isOmnidirectional
            return camera
        }
    }
}

/// A file of cameras, 20 bytes each, read where it lies.
private struct SpeedCameraRecords: Sendable {
    let date: Date
    let count: Int
    private let records: Data

    private static let headerSize = 12
    private static let recordSize = 20

    /// A file that isn't whole or isn't this format counts as none.
    init(_ data: Data?) {
        guard let data, data.count >= Self.headerSize, data.prefix(4) == Data("KCM1".utf8) else {
            records = Data(); count = 0; date = .distantPast
            return
        }
        let days = Self.integer(data, at: 4, as: UInt32.self), rows = Int(Self.integer(data, at: 8, as: UInt32.self))
        let body = data.dropFirst(Self.headerSize)
        guard body.count == rows * Self.recordSize else {
            records = Data(); count = 0; date = .distantPast
            return
        }
        records = body; count = rows; date = Date(timeIntervalSince1970: Double(days) * 86_400)
    }

    private static func integer<T: FixedWidthInteger>(_ data: Data, at offset: Int, as type: T.Type) -> T {
        data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    /// The records run south to north, so only the box's band of
    /// latitude is looked at.
    func cameras(in box: CameraBox) -> [SpeedCamera] {
        guard count > 0 else { return [] }
        let south = Int32(clamping: Int((box.south * 1e7).rounded(.down))), north = Int32(clamping: Int((box.north * 1e7).rounded(.up)))
        let west = Int32(clamping: Int((box.west * 1e7).rounded(.down))), east = Int32(clamping: Int((box.east * 1e7).rounded(.up)))
        return records.withUnsafeBytes { bytes in
            func value<T: FixedWidthInteger>(_ row: Int, _ offset: Int, _: T.Type) -> T {
                T(littleEndian: bytes.loadUnaligned(fromByteOffset: row * Self.recordSize + offset, as: T.self))
            }
            var low = 0, high = count
            while low < high {
                let middle = (low + high) / 2
                if value(middle, 8, Int32.self) < south { low = middle + 1 } else { high = middle }
            }
            var found: [SpeedCamera] = []
            while low < count {
                let latitude = value(low, 8, Int32.self)
                if latitude > north { break }
                let longitude = value(low, 12, Int32.self)
                if longitude >= west, longitude <= east, let camera = Self.camera(
                    id: value(low, 0, Int64.self), latitude: latitude, longitude: longitude,
                    heading: value(low, 16, UInt16.self), kind: value(low, 18, UInt8.self), limit: value(low, 19, UInt8.self)) {
                    found.append(camera)
                }
                low += 1
            }
            return found
        }
    }

    private static func camera(id: Int64, latitude: Int32, longitude: Int32, heading: UInt16, kind: UInt8, limit: UInt8) -> SpeedCamera? {
        let type: SpeedCamera.CameraType
        switch kind & 15 {
        case 1: type = .fixedRadar
        case 2: type = .redLight
        case 3: type = .averageSpeed
        case 4: type = .redLightSpeed
        default: return nil
        }
        let known = heading != .max
        return SpeedCamera(id: SpeedCamera.stableID(osmNodeID: id, index: Int(kind >> 4)),
                           coordinate: CLLocationCoordinate2D(latitude: Double(latitude) / 1e7, longitude: Double(longitude) / 1e7),
                           headingDegrees: known ? Double(heading) / 10 : 0, beamAngle: known ? type.defaultBeamAngle : 360,
                           rangeMeters: type.defaultRangeMeters, type: type, maxSpeedKph: limit == 0 ? nil : Int(limit))
    }
}
