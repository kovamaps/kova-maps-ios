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

    private let givenSession: URLSession?
    /// Made on first use: while the layer is off nothing asks, and no cache folder is made.
    @ObservationIgnored private lazy var session: URLSession = givenSession ?? Self.tileSession
    /// Shared by the phone's map and the car's: with a car connected both follow the same
    /// streets, and each used to download, decode and hold the same nine tiles.
    private static var tiles: [String: Shapes] = [:]
    /// Tiles with no file: nothing missing there, or outside what has been published.
    private static var bare: Set<String> = []
    private var tiles: [String: Shapes] {
        get { Self.tiles }
        set { Self.tiles = newValue }
    }
    private var bare: Set<String> {
        get { Self.bare }
        set { Self.bare = newValue }
    }
    /// The tiles whose buildings are on the map now. Nothing is handed to the map again
    /// unless this changes: a retry that brings nothing new must not re-send 12,000 houses.
    @ObservationIgnored private var shownKeys: [String] = []
    @ObservationIgnored private var wanted: (x: Int, y: Int)?
    @ObservationIgnored private var shown: (x: Int, y: Int)?
    private var inFlight = false
    private var failedAt = Date.distantPast
    private var revision = 0

    /// Tiles out from the one under the centre of the map: a block of nine, about 7 km across.
    nonisolated static let reach = 1
    /// Buildings are not drawn from further out than this, so nothing is fetched either.
    nonisolated static let maxCameraDistance = 4_500.0
    /// A house: used where the source gives no height, which is most of them.
    nonisolated static let defaultHeight = 3.5
    /// A house drawn lower than this is a slab on the ground; the source rounds some to 1 or 2.
    nonisolated static let minimumHeight = 3.0
    /// Enough for the phone's block and the car's when they are looking at different places.
    private static let maxRememberedTiles = 40

    /// Its own cache on disk, so a tile seen before costs no request. The shared one is 10 MB
    /// and holds everything else the app fetches.
    nonisolated static let tileSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 50 << 20, directory:
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("building-tiles"))
        configuration.requestCachePolicy = .useProtocolCachePolicy
        return URLSession(configuration: configuration)
    }()

    init(session: URLSession? = nil) { givenSession = session }

    /// Off until the files hold only what Mapbox really lacks. They were cut from "Overture
    /// buildings whose source is not OpenStreetMap", on the belief that Mapbox draws only
    /// OpenStreetMap's. Checked against Mapbox's own street tiles on 2026-11-15, it already has
    /// most of them, extruded: 95% of ours in Mascotte, 90% in North Port, 79% in Haines City
    /// sit inside a building Mapbox draws. Drawn as well, each house was two boxes flickering
    /// through one another. Nothing is fetched or drawn while this is false.
    nonisolated static let isEnabled = false

    /// Cheap to call on every camera move or GPS fix: within the same tile it is one comparison.
    func refresh(around coordinate: CLLocationCoordinate2D) {
        guard Self.isEnabled else { return clear() }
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
        guard wanted != nil || shown != nil || buildings != nil else { return }
        wanted = nil
        shown = nil
        shownKeys = []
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
            let keys = block.map { TreeCoverService.key($0.x, $0.y) }.filter { tiles[$0] != nil }
            if keys != shownKeys {
                shownKeys = keys
                let features = keys.flatMap { tiles[$0]?.features ?? [] }
                revision += 1
                buildings = features.isEmpty ? nil : ExtraBuildings(revision: revision, shapes: FeatureCollection(features: features))
            }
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
        // Only "no such file" means nothing is missing here. A 403 or 429 from the file host
        // is a failure to try again, not an empty town for the rest of the session.
        if http.statusCode == 404 { return .bare }
        guard (200..<300).contains(http.statusCode) else { return .failed }
        // A file that does not read is a failure to try again, not an empty tile for the session.
        guard let features = decodedShapes(from: data, x: tile.x, y: tile.y) else { return .failed }
        return features.isEmpty ? .bare : .shapes(Shapes(features: features))
    }

    private struct File: Decodable { let b: [[Int]] }

    /// Each building is its height in metres (0 when not known) and then its outline as x, y
    /// pairs, 4096 to a tile, from the tile's north-west corner. A building sits whole in the
    /// tile its centre is in, so an outline may run past the tile's edge.
    nonisolated static func shapes(from data: Data, x: Int, y: Int) -> [Feature] {
        decodedShapes(from: data, x: x, y: y) ?? []
    }

    /// Nil when the file is not a building tile at all.
    nonisolated static func decodedShapes(from data: Data, x: Int, y: Int) -> [Feature]? {
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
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
            feature.properties = ["h": .number(numbers[0] > 0 ? max(Double(numbers[0]), minimumHeight) : defaultHeight)]
            return feature
        }
    }
}
