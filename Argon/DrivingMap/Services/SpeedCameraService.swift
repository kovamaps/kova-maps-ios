import Foundation
import CoreLocation
import MapKit
import Observation

public struct OverpassResponse: Decodable, Sendable {
    public struct Element: Decodable, Sendable {
        public let id: Int64
        public let lat: Double?
        public let lon: Double?
        public let tags: [String: String]?
    }
    public let elements: [Element]
}

@MainActor
@Observable
public final class SpeedCameraService {
    public private(set) var cameras: [SpeedCamera] = []
    public private(set) var isLoading: Bool = false
    public private(set) var lastErrorMessage: String?

    private var cachedBoxes: [(region: MKCoordinateRegion, items: [SpeedCamera], timestamp: Date)] = []
    private var fetchTask: Task<Void, Never>?
    private let userReportsKey = "com.drivingmap.userReportedCameras.v1"
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
        loadPersistedUserCameras()
        seedDemoCamerasIfNeeded()
    }

    /// Debounced Overpass query for the visible map region.
    public func scheduleFetch(for region: MKCoordinateRegion) {
        fetchTask?.cancel()
        fetchTask = Task {
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            await fetchCameras(in: region)
        }
    }

    public func fetchCameras(in region: MKCoordinateRegion) async {
        // Ignore excessively zoomed-out world views to protect Overpass
        guard region.span.latitudeDelta < 0.6 && region.span.longitudeDelta < 0.6 else { return }

        // Check memory cache (valid for 5 minutes if center is within 2 km)
        let now = Date()
        if let cached = cachedBoxes.first(where: { entry in
            now.timeIntervalSince(entry.timestamp) < 300 &&
            ConeGeometry.distanceMeters(from: entry.region.center, to: region.center) < 2_000
        }) {
            mergeCameras(remote: cached.items)
            return
        }

        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        let south = region.center.latitude - region.span.latitudeDelta / 2.0
        let north = region.center.latitude + region.span.latitudeDelta / 2.0
        let west = region.center.longitude - region.span.longitudeDelta / 2.0
        let east = region.center.longitude + region.span.longitudeDelta / 2.0
        let bbox = String(format: "%.5f,%.5f,%.5f,%.5f", south, west, north, east)

        let query = """
        [out:json][timeout:12];
        (
          node["highway"="speed_camera"](\(bbox));
          node["enforcement"~"^(maxspeed|traffic_signals|average_speed)$"](\(bbox));
        );
        out body;
        """

        guard let url = URL(string: "https://overpass-api.de/api/interpreter") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 14.0
        request.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")".data(using: .utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                lastErrorMessage = "Overpass server busy. Using cached & local cameras."
                return
            }
            let parsed = try Self.parseOverpassJSON(data)
            cachedBoxes.append((region: region, items: parsed, timestamp: Date()))
            mergeCameras(remote: parsed)
        } catch is CancellationError {
            return
        } catch {
            lastErrorMessage = "Network offline or Overpass timeout. Local data active."
        }
    }

    public func reportSpeedTrap(at coordinate: CLLocationCoordinate2D, userHeadingDegrees: Double) {
        // Point the camera cone toward the oncoming driver (opposite of user travel direction)
        let oncomingCameraHeading = ConeGeometry.normalizeAngle(userHeadingDegrees + 180.0)
        let newCamera = SpeedCamera(
            coordinate: coordinate,
            headingDegrees: oncomingCameraHeading,
            beamAngle: 50.0,
            rangeMeters: 90.0,
            type: .speedTrap,
            maxspeedKph: 50,
            isUserReported: true
        )
        cameras.append(newCamera)
        persistUserCameras()
    }

    public func removeUserReportedCameras() {
        cameras.removeAll(where: \.isUserReported)
        UserDefaults.standard.removeObject(forKey: userReportsKey)
        seedDemoCamerasIfNeeded()
    }

    // MARK: - Pure Static Parsing (Unit Testable)

    nonisolated public static func parseOverpassJSON(_ data: Data) throws -> [SpeedCamera] {
        let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
        var results: [SpeedCamera] = []
        results.reserveCapacity(decoded.elements.count)

        for element in decoded.elements {
            guard let lat = element.lat, let lon = element.lon else { continue }
            let tags = element.tags ?? [:]

            let rawDirection = tags["direction"] ?? tags["camera:direction"]
            let heading = parseDirectionTag(rawDirection, fallbackSeed: element.id)
            let cameraType = parseCameraType(tags: tags)
            let maxspeed = parseMaxspeedKph(tags["maxspeed"])

            // Deterministic UUID from OSM node ID so repeated fetches deduplicate cleanly
            let uuidString = String(format: "00000000-0000-0000-0000-%012llx", UInt64(bitPattern: element.id))
            let id = UUID(uuidString: uuidString) ?? UUID()

            let cam = SpeedCamera(
                id: id,
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                headingDegrees: heading,
                beamAngle: cameraType == .redLight ? 45.0 : 52.0,
                rangeMeters: cameraType == .averageSpeed ? 100.0 : 85.0,
                type: cameraType,
                maxspeedKph: maxspeed,
                isUserReported: false
            )
            results.append(cam)
        }
        return results
    }

    nonisolated public static func parseDirectionTag(_ raw: String?, fallbackSeed: Int64 = 0) -> Double {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !raw.isEmpty else {
            // Sensible deterministic default when tag is missing (0° North)
            return 0.0
        }

        // If numeric or semicolon-separated list (take primary direction)
        let firstToken = raw.components(separatedBy: CharacterSet(charactersIn: ";,-")).first ?? raw
        if let deg = Double(firstToken.trimmingCharacters(in: .whitespaces)) {
            return ConeGeometry.normalizeAngle(deg)
        }

        let cardinals: [String: Double] = [
            "N": 0.0, "NNE": 22.5, "NE": 45.0, "ENE": 67.5,
            "E": 90.0, "ESE": 112.5, "SE": 135.0, "SSE": 157.5,
            "S": 180.0, "SSW": 202.5, "SW": 225.0, "WSW": 247.5,
            "W": 270.0, "WNW": 292.5, "NW": 315.0, "NNW": 337.5
        ]
        if let cardinalAngle = cardinals[firstToken] {
            return cardinalAngle
        }
        return 0.0
    }

    nonisolated private static func parseCameraType(tags: [String: String]) -> CameraType {
        let enforcement = tags["enforcement"]?.lowercased() ?? ""
        if enforcement == "traffic_signals" {
            return .redLight
        } else if enforcement == "average_speed" {
            return .averageSpeed
        } else if tags["highway"] == "speed_camera" {
            return .fixedRadar
        }
        return .speedTrap
    }

    nonisolated private static func parseMaxspeedKph(_ raw: String?) -> Int? {
        guard let raw = raw?.lowercased() else { return nil }
        let digits = raw.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
        guard let val = Int(digits), val > 0 else { return nil }
        if raw.contains("mph") {
            return Int((Double(val) * 1.60934).rounded())
        }
        return val
    }

    // MARK: - Persistence & Demo Seed

    private func mergeCameras(remote: [SpeedCamera]) {
        let localOnly = cameras.filter(\.isUserReported)
        var combined = localOnly
        for cam in remote where !combined.contains(where: { $0.id == cam.id }) {
            combined.append(cam)
        }
        cameras = combined
    }

    private func loadPersistedUserCameras() {
        guard let data = UserDefaults.standard.data(forKey: userReportsKey),
              let saved = try? JSONDecoder().decode([SpeedCamera].self, from: data) else {
            return
        }
        cameras = saved
    }

    private func persistUserCameras() {
        let userReported = cameras.filter(\.isUserReported)
        if let data = try? JSONEncoder().encode(userReported) {
            UserDefaults.standard.set(data, forKey: userReportsKey)
        }
    }

    private func seedDemoCamerasIfNeeded() {
        guard cameras.isEmpty else { return }
        // Placed directly ahead of the built-in simulated drive path in Manhattan
        let demo1 = SpeedCamera(
            coordinate: CLLocationCoordinate2D(latitude: 40.7602, longitude: -74.0004),
            headingDegrees: 208.0, // Pointing SSW straight into oncoming NNE traffic (28°)
            beamAngle: 50.0,
            rangeMeters: 90.0,
            type: .fixedRadar,
            maxspeedKph: 40,
            isUserReported: true
        )
        let demo2 = SpeedCamera(
            coordinate: CLLocationCoordinate2D(latitude: 40.7625, longitude: -73.9988),
            headingDegrees: 208.0,
            beamAngle: 48.0,
            rangeMeters: 80.0,
            type: .redLight,
            maxspeedKph: 40,
            isUserReported: true
        )
        cameras = [demo1, demo2]
    }
}
