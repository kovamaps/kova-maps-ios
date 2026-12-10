import CoreLocation
import Foundation

/// Reads published OpenStreetMap lane tiles. An unavailable or empty tile leaves the live
/// Overpass lookup in place. Tile answers stay out of the long-lived junction cache.
actor LaneTileService {
    static let shared = LaneTileService()
    private static let zoom = 14
    private static let scale = Double(1 << zoom)

    private struct Manifest: Decodable {
        let format: Int
        let generation: String
        let freshUntil: Date
        let covered: [String: [[Int]]]
        let populated: [String: [[Int]]]

        func contains(_ x: Int, _ y: Int) -> Bool {
            let row = String(y)
            func includes(_ runs: [[Int]]?) -> Bool {
                runs?.contains { $0.count == 2 && $0[0] <= x && x <= $0[1] } == true
            }
            return includes(covered[row]) && includes(populated[row])
        }
    }

    private struct Tile: Decodable {
        struct Way: Decodable {
            let t: [String: String]
            let g: [Int]
        }

        let x: Int
        let y: Int
        let w: [Way]
    }

    private let session: URLSession
    private let root: URL
    private var manifest: (value: Manifest, validated: Date)?
    private var retryManifestAfter = Date.distantPast
    private var tiles: [String: [LaneGuidanceService.OverpassResponse.Element]] = [:]

    init(session: URLSession = .shared, root: URL = TreeCoverService.fileHost) {
        self.session = session
        self.root = root.appendingPathComponent("lanes/v1")
    }

    /// The zoom-14 tile holding a coordinate.
    private static func tile(for coordinate: CLLocationCoordinate2D) -> (x: Int, y: Int) {
        let latitude = min(max(coordinate.latitude, -85.05112878), 85.05112878) * .pi / 180
        let x = min(Int(scale) - 1, Int(floor((coordinate.longitude + 180) / 360 * scale)))
        let y = min(Int(scale) - 1, max(0, Int(floor((1 - asinh(tan(latitude)) / .pi) / 2 * scale))))
        return (x, y)
    }

    /// Whether the last manifest read names a tile with lane paint here, without fetching it:
    /// `ways(near:)` gives nil both where no tile covers a spot and where the CDN failed for one
    /// that does, and only the second should keep Overpass rows off the disk. False when no
    /// manifest has been read yet (nothing known to be covered).
    func covers(_ coordinate: CLLocationCoordinate2D) -> Bool {
        guard CLLocationCoordinate2DIsValid(coordinate), let manifest, manifest.value.freshUntil > Date() else { return false }
        let (x, y) = Self.tile(for: coordinate)
        return manifest.value.contains(x, y)
    }

    func ways(near coordinate: CLLocationCoordinate2D) async -> [LaneGuidanceService.OverpassResponse.Element]? {
        guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }
        let (x, y) = Self.tile(for: coordinate)
        for refresh in [false, true] {
            guard !Task.isCancelled, let manifest = await currentManifest(refresh: refresh),
                  manifest.contains(x, y) else { return nil }
            let key = "\(manifest.generation)/\(Self.zoom)/\(x)/\(y).json"
            if let cached = tiles[key] { return cached }
            guard let (data, _) = await get(root.appendingPathComponent(key)),
                  let tile = try? JSONDecoder().decode(Tile.self, from: data), tile.x == x, tile.y == y,
                  self.manifest?.value.generation == manifest.generation,
                  manifest.freshUntil > Date() else { continue }
            let decoded = tile.w.compactMap(Self.element)
            guard decoded.count == tile.w.count else { continue }
            if tiles.count >= 32 { tiles.removeAll() }
            tiles[key] = decoded
            return decoded
        }
        return nil
    }

    private func currentManifest(refresh: Bool) async -> Manifest? {
        let now = Date()
        if !refresh, let manifest, now.timeIntervalSince(manifest.validated) < 3600,
           manifest.value.freshUntil > now { return manifest.value }
        let usablePrevious = manifest.flatMap {
            now.timeIntervalSince($0.validated) < 86400 && $0.value.freshUntil > now ? $0.value : nil
        }
        if !refresh, now < retryManifestAfter { return usablePrevious }
        guard let (data, response) = await get(root.appendingPathComponent("manifest.json")) else {
            if !Task.isCancelled { retryManifestAfter = Date().addingTimeInterval(300) }
            return refresh ? nil : usablePrevious
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        let age = max(0, TimeInterval(response.value(forHTTPHeaderField: "Age") ?? "") ?? 0)
        guard let value = try? decoder.decode(Manifest.self, from: data),
              value.format == 2, value.freshUntil > Date(), age < 86400,
              value.generation.range(of: #"^g[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}$"#, options: .regularExpression) != nil else {
            retryManifestAfter = Date().addingTimeInterval(300)
            manifest = nil
            tiles.removeAll()
            return nil
        }
        retryManifestAfter = .distantPast
        if manifest?.value.generation != value.generation { tiles.removeAll() }
        manifest = (value, Date().addingTimeInterval(-age))
        return value
    }

    private func get(_ url: URL) async -> (Data, HTTPURLResponse)? {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return (data, http)
    }

    private static func element(_ way: Tile.Way) -> LaneGuidanceService.OverpassResponse.Element? {
        guard way.g.count >= 4, way.g.count.isMultiple(of: 2) else { return nil }
        var longitude = 0.0
        var latitude = 0.0
        var geometry: [LaneGuidanceService.OverpassResponse.Element.Point] = []
        for index in stride(from: 0, to: way.g.count, by: 2) {
            longitude += Double(way.g[index]) / 10_000_000
            latitude += Double(way.g[index + 1]) / 10_000_000
            guard CLLocationCoordinate2DIsValid(.init(latitude: latitude, longitude: longitude)) else { return nil }
            geometry.append(.init(lat: latitude, lon: longitude))
        }
        return .init(tags: way.t, geometry: geometry)
    }
}
