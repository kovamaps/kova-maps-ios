import CoreLocation
import Foundation
import MapboxMaps
import Observation

/// What the map draws; `revision` changes when the set of buildings does.
struct ExtraBuildings: Equatable {
    let revision: Int
    let shapes: FeatureCollection
    static func == (a: ExtraBuildings, b: ExtraBuildings) -> Bool { a.revision == b.revision }
}

/// The buildings Mapbox's map does not have.
///
/// Mapbox draws the buildings OpenStreetMap has, and in a town like Mascotte, Florida that is
/// the school, the shops on the highway and little else: street after street of houses was
/// bare ground, where Apple and Google draw every one. Overture's open building set has those
/// houses (traced from aerial pictures by Microsoft and Esri): 8,147 around Mascotte and 3.2
/// million across Florida that OpenStreetMap lacks. They are cut into one small file per
/// zoom-14 tile on our own file host (`supabase/imports`, `buildings/v1`), holding only the
/// buildings Mapbox is missing, so nothing is drawn twice.
@Observable
@MainActor
final class BuildingFootprintService {
    private(set) var buildings: ExtraBuildings?

    private let session: URLSession
    private var tiles: [String: Shapes] = [:]
    /// Tiles with no file: nothing missing there, or outside what has been published.
    private var bare: Set<String> = []
    private var wanted: (x: Int, y: Int)?
    private var shown: (x: Int, y: Int)?
    private var inFlight = false
    private var failedAt = Date.distantPast
    private var revision = 0

    /// Tiles out from the one under the centre of the map: a block of nine, about 7 km across.
    nonisolated static let reach = 1
    /// Buildings are not drawn from further out than this, so nothing is fetched either.
    nonisolated static let maxCameraDistance = 4_500.0
    /// A house: used where the source gives no height, which is most of them.
    nonisolated static let defaultHeight = 3.5
    private static let maxRememberedTiles = 25

    init(session: URLSession = .shared) { self.session = session }

    /// Cheap to call on every camera move or GPS fix: within the same tile it is one comparison.
    func refresh(around coordinate: CLLocationCoordinate2D) {
        // Only Florida is published so far; elsewhere every request would come back missing.
        guard ServiceRegion.isWithinFlorida(coordinate) else { return clear() }
        let tile = TreeCoverService.tile(for: coordinate)
        wanted = tile
        if let shown, shown == tile, Date().timeIntervalSince(failedAt) < TreeCoverService.retryAfter || isComplete(around: tile) { return }
        guard !inFlight else { return }
        inFlight = true
        Task { [weak self] in await self?.load() }
    }

    func clear() {
        wanted = nil
        shown = nil
        if buildings != nil { buildings = nil }
    }

    private func isComplete(around tile: (x: Int, y: Int)) -> Bool {
        GreenCoverService.block(around: tile).allSatisfy {
            tiles[TreeCoverService.key($0.x, $0.y)] != nil || bare.contains(TreeCoverService.key($0.x, $0.y))
        }
    }

    private func load() async {
        defer { inFlight = false }
        while let centre = wanted {
            let block = GreenCoverService.block(around: centre)
            let missing = block.filter { tiles[TreeCoverService.key($0.x, $0.y)] == nil && !bare.contains(TreeCoverService.key($0.x, $0.y)) }
            if !missing.isEmpty, Date().timeIntervalSince(failedAt) >= TreeCoverService.retryAfter {
                let session = session
                var failed = false
                await withTaskGroup(of: ((x: Int, y: Int), Answer).self) { group in
                    for tile in missing { group.addTask { (tile, await Self.fetch(tile, session: session)) } }
                    for await (tile, answer) in group {
                        let key = TreeCoverService.key(tile.x, tile.y)
                        switch answer {
                        case .shapes(let shapes): tiles[key] = shapes
                        case .bare: bare.insert(key)
                        case .failed: failed = true
                        }
                    }
                }
                if failed { failedAt = Date() }
            }
            guard wanted != nil else { return }
            shown = centre
            let features = block.flatMap { tiles[TreeCoverService.key($0.x, $0.y)]?.features ?? [] }
            revision += 1
            buildings = features.isEmpty ? nil : ExtraBuildings(revision: revision, shapes: FeatureCollection(features: features))
            if let now = wanted, now == centre { break }
        }
        if tiles.count > Self.maxRememberedTiles, let centre = shown {
            let keep = Set(tiles.keys.sorted { Self.distance($0, centre) < Self.distance($1, centre) }.prefix(Self.maxRememberedTiles))
            tiles = tiles.filter { keep.contains($0.key) }
        }
    }

    private nonisolated static func distance(_ key: String, _ tile: (x: Int, y: Int)) -> Int {
        let parts = key.split(separator: ",").compactMap { Int($0) }
        guard parts.count == 2 else { return .max }
        return abs(parts[0] - tile.x) + abs(parts[1] - tile.y)
    }

    /// One tile's buildings, ready for the map. Made off the main actor and only read after.
    struct Shapes: @unchecked Sendable { let features: [Feature] }
    private enum Answer: Sendable { case shapes(Shapes), bare, failed }

    nonisolated static func fileURL(x: Int, y: Int, host: URL = TreeCoverService.fileHost) -> URL {
        host.appendingPathComponent("buildings/v1/\(TreeCoverService.zoom)/\(x)/\(y).json")
    }

    /// The file is cached by the system for the week its header allows, so a tile seen before
    /// costs no request.
    private nonisolated static func fetch(_ tile: (x: Int, y: Int), session: URLSession) async -> Answer {
        var request = URLRequest(url: fileURL(x: tile.x, y: tile.y))
        request.timeoutInterval = 8
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return .failed }
        if (400..<500).contains(http.statusCode) { return .bare }
        guard (200..<300).contains(http.statusCode) else { return .failed }
        let features = shapes(from: data, x: tile.x, y: tile.y)
        return features.isEmpty ? .bare : .shapes(Shapes(features: features))
    }

    private struct File: Decodable { let b: [[Int]] }

    /// Each building is its height in metres (0 when not known) and then its outline as x, y
    /// pairs, 4096 to a tile, from the tile's north-west corner. A building sits whole in the
    /// tile its centre is in, so an outline may run past the tile's edge.
    nonisolated static func shapes(from data: Data, x: Int, y: Int) -> [Feature] {
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        return file.b.compactMap { numbers in
            guard numbers.count >= 7, numbers.count % 2 == 1 else { return nil }
            var ring: [CLLocationCoordinate2D] = []
            ring.reserveCapacity(numbers.count / 2 + 1)
            for index in stride(from: 1, to: numbers.count, by: 2) {
                ring.append(TreeCoverService.coordinate(tileX: Double(x) + Double(numbers[index]) / 4096,
                                                        tileY: Double(y) + Double(numbers[index + 1]) / 4096))
            }
            ring.append(ring[0])
            var feature = Feature(geometry: .polygon(Polygon([ring])))
            feature.properties = ["h": .number(numbers[0] > 0 ? Double(numbers[0]) : defaultHeight)]
            return feature
        }
    }
}
