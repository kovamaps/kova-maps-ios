import CoreLocation
import Foundation
import Observation
import OSLog

/// Speed and red-light cameras around the driver, from two real sources — never invented.
///
/// 1. **OpenStreetMap** (Overpass API), the same free, keyless endpoint the speed limit sign
///    already uses. Cameras are mapped as `highway=speed_camera` nodes and as the `device` of an
///    `type=enforcement` relation, which is also where red-light and average-speed cameras live.
///    OSM records where the pole is and often which way it faces (`direction`); it never records
///    beam width or reach, so those are the type's typical coverage — see `SpeedCamera`.
/// 2. **This driver's own reports** of mobile speed traps. Nothing public maps those because
///    they move, so they stay on this phone and expire after a couple of hours rather than
///    haunting a road the police left at lunchtime.
///
/// Where OSM has nothing, the map simply shows nothing. There's no fallback dataset of guesses.
@Observable
@MainActor
final class SpeedCameraService {
    enum Status: Equatable {
        case idle, loading, loaded, failed
    }

    /// Everything to draw: mapped cameras for the recently viewed areas, plus live reports.
    private(set) var cameras: [SpeedCamera] = []
    private(set) var status: Status = .idle

    private let session: URLSession
    private let reportStore: KeyValueStore
    private let now: () -> Date

    /// Mapped cameras for the last few areas looked at, newest first. Kept as a short list rather
    /// than only the latest so panning back and forth doesn't blink markers in and out.
    private var areas: [(key: String, cameras: [SpeedCamera])] = []
    private var reports: [SpeedCamera] = []
    private var inFlightKey: String?
    private var inFlight: Task<Void, Never>?

    /// Cameras get added and removed on the scale of months, so a week-old answer is still a
    /// good one, and a two-month-old one beats a blank map in a dead zone.
    private static let cache = DiskCache<[StoredCamera]>(
        name: "speed-cameras",
        ttl: 7 * 24 * 3600,
        retention: 60 * 24 * 3600
    )

    /// ~2.2km of latitude per tile; each fetch covers the 3×3 block around the driver's tile,
    /// so there's always at least one tile of warning in every direction.
    static let tileDegrees = 0.02
    private static let maxRememberedAreas = 4
    nonisolated static let reportLifetime: TimeInterval = 2 * 3600
    private static let reportsKey = "drive.reportedSpeedTraps"

    init(
        session: URLSession = .shared,
        reportStore: KeyValueStore = UserDefaults.standard,
        now: @escaping () -> Date = Date.init
    ) {
        self.session = session
        self.reportStore = reportStore
        self.now = now
        reports = Self.loadReports(from: reportStore, now: now())
        publish()
    }

    // MARK: Mapped cameras

    static func tileKey(for coordinate: CLLocationCoordinate2D) -> String {
        let latitude = Int((coordinate.latitude / tileDegrees).rounded(.down))
        let longitude = Int((coordinate.longitude / tileDegrees).rounded(.down))
        return "\(latitude),\(longitude)"
    }

    /// Pulls the cameras around `coordinate` unless that area is already on the map. Cheap to
    /// call on every fix and every camera settle: moving within the same tile is a dictionary
    /// lookup.
    func refresh(around coordinate: CLLocationCoordinate2D) {
        let key = Self.tileKey(for: coordinate)
        if areas.first?.key == key || inFlightKey == key { return }
        if let index = areas.firstIndex(where: { $0.key == key }) {
            areas.insert(areas.remove(at: index), at: 0)
            publish()
            return
        }

        inFlight?.cancel()
        inFlightKey = key
        status = .loading
        inFlight = Task { [weak self] in
            await self?.load(key: key)
        }
    }

    private func load(key: String) async {
        defer {
            if inFlightKey == key { inFlightKey = nil }
        }

        if let cached = await Self.cache.cached(forKey: key), cached.isFresh {
            remember(cached.value.map(\.camera), for: key)
            status = .loaded
            return
        }

        let fetched = await fetchFromOpenStreetMap(aroundTile: key)
        guard !Task.isCancelled else { return }

        if let fetched {
            await Self.cache.store(fetched.map(StoredCamera.init), forKey: key)
            remember(fetched, for: key)
            status = .loaded
        } else if let stale = await Self.cache.cached(forKey: key) {
            // Overpass is a shared, rate-limited endpoint. Last month's cameras are still where
            // they were; a blank map because a busy server said 429 is the worse answer.
            remember(stale.value.map(\.camera), for: key)
            status = .loaded
        } else {
            status = .failed
        }
    }

    private func remember(_ cameras: [SpeedCamera], for key: String) {
        areas.removeAll { $0.key == key }
        areas.insert((key, cameras), at: 0)
        if areas.count > Self.maxRememberedAreas { areas.removeLast(areas.count - Self.maxRememberedAreas) }
        publish()
    }

    private func fetchFromOpenStreetMap(aroundTile key: String) async -> [SpeedCamera]? {
        let parts = key.split(separator: ",").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        let south = Double(parts[0] - 1) * Self.tileDegrees
        let west = Double(parts[1] - 1) * Self.tileDegrees
        let north = Double(parts[0] + 2) * Self.tileDegrees
        let east = Double(parts[1] + 2) * Self.tileDegrees
        let box = "\(south),\(west),\(north),\(east)"

        // Relations first, so their device nodes can be pulled in by reference: a camera that's
        // only mapped as a relation member carries no `highway=speed_camera` tag of its own.
        let query = """
        [out:json][timeout:25];
        rel["type"="enforcement"](\(box))->.r;
        (node["highway"="speed_camera"](\(box));node(r.r:"device");.r;);
        out body;
        """

        guard let url = URL(string: "https://overpass-api.de/api/interpreter") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
            .data(using: .utf8)

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                Logger.speedCameras.error("Overpass answered \((response as? HTTPURLResponse)?.statusCode ?? -1)")
                return nil
            }
            return try Self.parseOverpass(data)
        } catch {
            if !Task.isCancelled {
                Logger.speedCameras.error("Camera fetch failed: \(error.localizedDescription)")
            }
            return nil
        }
    }

    // MARK: Parsing

    private struct OverpassResponse: Decodable {
        let elements: [Element]

        struct Element: Decodable {
            let type: String
            let id: Int64
            let lat: Double?
            let lon: Double?
            let tags: [String: String]?
            let members: [Member]?
        }

        struct Member: Decodable {
            let type: String
            let ref: Int64
            let role: String
        }
    }

    /// Turns an Overpass reply into cameras. Static and separate from the network call so the
    /// tagging rules can be tested against real-shaped JSON.
    nonisolated static func parseOverpass(_ data: Data) throws -> [SpeedCamera] {
        let elements = try JSONDecoder().decode(OverpassResponse.self, from: data).elements
        let nodes = Dictionary(
            elements.filter { $0.type == "node" }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // What each relation says about the devices it lists. A device's own tags win where
        // both say something — they're the more specific statement.
        var enforcementByDevice: [Int64: (type: SpeedCamera.CameraType, maxspeed: String?)] = [:]
        for relation in elements where relation.type == "relation" {
            guard let type = cameraType(forEnforcement: relation.tags?["enforcement"]) else { continue }
            for member in relation.members ?? [] where member.type == "node" && member.role == "device" {
                enforcementByDevice[member.ref] = (type, relation.tags?["maxspeed"])
            }
        }

        var cameras: [SpeedCamera] = []
        for node in nodes.values.sorted(by: { $0.id < $1.id }) {
            guard let lat = node.lat, let lon = node.lon else { continue }
            let tags = node.tags ?? [:]
            let relation = enforcementByDevice[node.id]

            let type: SpeedCamera.CameraType
            if let relation {
                type = relation.type
            } else if tags["highway"] == "speed_camera" {
                // A bare speed camera node. Some mappers put the enforcement kind on the node
                // itself rather than a relation; anything that isn't a speed kind is dropped.
                guard let tagged = cameraType(forEnforcement: tags["enforcement"]) else { continue }
                type = tagged
            } else {
                continue
            }

            let maxSpeed = (tags["maxspeed"] ?? relation?.maxspeed).flatMap(SpeedLimitService.parseMaxspeed)
            let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            let directions = parseDirections(tags["direction"] ?? tags["camera:direction"])

            if directions.isEmpty {
                cameras.append(SpeedCamera(
                    id: SpeedCamera.stableID(osmNodeID: node.id),
                    coordinate: coordinate,
                    headingDegrees: 0,
                    beamAngle: 360,
                    rangeMeters: type.defaultRangeMeters,
                    type: type,
                    maxSpeedKph: maxSpeed
                ))
            } else {
                for (index, heading) in directions.enumerated() {
                    cameras.append(SpeedCamera(
                        id: SpeedCamera.stableID(osmNodeID: node.id, index: index),
                        coordinate: coordinate,
                        headingDegrees: heading,
                        beamAngle: type.defaultBeamAngle,
                        rangeMeters: type.defaultRangeMeters,
                        type: type,
                        maxSpeedKph: maxSpeed
                    ))
                }
            }
        }
        return cameras
    }

    /// Only speed-related enforcement becomes a camera. `check` (police checkpoints), `toll`,
    /// `mindistance` and friends are real OSM values, but a driver-facing speed camera alert
    /// isn't the place for them.
    nonisolated static func cameraType(forEnforcement value: String?) -> SpeedCamera.CameraType? {
        switch value {
        case nil, "maxspeed": .fixedRadar
        case "traffic_signals": .redLight
        case "average_speed": .averageSpeed
        default: nil
        }
    }

    private nonisolated static let cardinalBearings: [String: Double] = [
        "N": 0, "NNE": 22.5, "NE": 45, "ENE": 67.5, "E": 90, "ESE": 112.5, "SE": 135, "SSE": 157.5,
        "S": 180, "SSW": 202.5, "SW": 225, "WSW": 247.5, "W": 270, "WNW": 292.5, "NW": 315, "NNW": 337.5,
    ]

    /// OSM's `direction` takes degrees, compass points, or several of either separated by `;`
    /// for a camera that watches both ways. `forward`/`backward` are relative to a way this node
    /// doesn't carry, so they're treated as unknown — an honest disc beats a guessed cone.
    nonisolated static func parseDirections(_ raw: String?) -> [Double] {
        guard let raw else { return [] }
        return raw.split(separator: ";").compactMap { part in
            let token = part.trimmingCharacters(in: .whitespaces)
            if let degrees = Double(token), degrees.isFinite {
                return RadarGeometry.normalizedBearing(degrees)
            }
            return cardinalBearings[token.uppercased()]
        }
    }

    // MARK: Driver reports

    /// Drops a speed trap where the car is, pointed back down the road it came along — a radar
    /// gun faces the traffic it's measuring.
    func reportSpeedTrap(at location: CLLocation) {
        let hasCourse = location.course >= 0 && location.speed >= SpeedCameraAlertEvaluator.minimumSpeedForCourse
        let type = SpeedCamera.CameraType.speedTrap
        reports.insert(SpeedCamera(
            id: UUID(),
            coordinate: location.coordinate,
            headingDegrees: hasCourse ? RadarGeometry.normalizedBearing(location.course + 180) : 0,
            beamAngle: hasCourse ? type.defaultBeamAngle : 360,
            rangeMeters: type.defaultRangeMeters,
            type: type,
            reportedAt: now()
        ), at: 0)
        saveReports()
        publish()
    }

    func removeReport(id: UUID) {
        reports.removeAll { $0.id == id }
        saveReports()
        publish()
    }

    /// Reports age out while the app is open, not just on the next launch.
    func pruneExpiredReports() {
        let before = reports.count
        reports = reports.filter { Self.isLive($0, now: now()) }
        guard reports.count != before else { return }
        saveReports()
        publish()
    }

    private nonisolated static func isLive(_ camera: SpeedCamera, now: Date) -> Bool {
        guard let reportedAt = camera.reportedAt else { return true }
        return now.timeIntervalSince(reportedAt) < reportLifetime
    }

    private static func loadReports(from store: KeyValueStore, now: Date) -> [SpeedCamera] {
        guard let data = store.data(forKey: reportsKey),
              let stored = try? JSONDecoder().decode([StoredCamera].self, from: data) else { return [] }
        return stored.map(\.camera).filter { isLive($0, now: now) }
    }

    private func saveReports() {
        let data = try? JSONEncoder().encode(reports.map(StoredCamera.init))
        reportStore.set(data, forKey: Self.reportsKey)
    }

    private func publish() {
        var seen = Set<UUID>()
        cameras = (reports + areas.flatMap(\.cameras)).filter { seen.insert($0.id).inserted }
    }
}

/// `SpeedCamera` in a form that survives disk. Kept separate so the in-app model stays free to
/// carry things (like SwiftUI colours on its type) that have no business being persisted.
private struct StoredCamera: Codable {
    let id: UUID
    let latitude: Double
    let longitude: Double
    let headingDegrees: Double
    let beamAngle: Double
    let rangeMeters: Double
    let type: SpeedCamera.CameraType
    let maxSpeedKph: Int?
    let reportedAt: Date?

    init(_ camera: SpeedCamera) {
        id = camera.id
        latitude = camera.coordinate.latitude
        longitude = camera.coordinate.longitude
        headingDegrees = camera.headingDegrees
        beamAngle = camera.beamAngle
        rangeMeters = camera.rangeMeters
        type = camera.type
        maxSpeedKph = camera.maxSpeedKph
        reportedAt = camera.reportedAt
    }

    var camera: SpeedCamera {
        SpeedCamera(
            id: id,
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            headingDegrees: headingDegrees,
            beamAngle: beamAngle,
            rangeMeters: rangeMeters,
            type: type,
            maxSpeedKph: maxSpeedKph,
            reportedAt: reportedAt
        )
    }
}
