import CoreLocation
import Foundation
import MapboxMaps
import Observation

/// One zoom-14 map tile of trees as it comes from the database.
///
/// `mask` is where tree cover is: a 256×256 bitmap, row 0 at the north edge, one bit per cell
/// (about 8.5 m in Florida), raw-deflated and base64-encoded. An empty `mask` is no cover.
///
/// `trees` and `heights`, where the tile has them, are the single trees themselves, found in a
/// 1 m canopy height map (see supabase/imports/tree_peaks.py): `trees` is a 512×512 bitmap with
/// a bit set where the top of a crown is, and `heights` is 64×64 bytes, the tallest tree in each
/// 8×8 cells, in metres. They are used in place of `mask` when present.
struct TreeCoverTile: Codable, Equatable {
    let x: Int
    let y: Int
    let mask: String
    var trees: String?
    var heights: String?

    static let cells = 256
    static let treeCells = 512
    static let heightCells = 64

    private static func unpack(_ text: String?, count: Int) -> Data? {
        guard let text, !text.isEmpty, let packed = Data(base64Encoded: text),
              let raw = try? (packed as NSData).decompressed(using: .zlib) as Data, raw.count == count else { return nil }
        return raw
    }

    /// The single trees as 32,768 bytes of bits and 4,096 heights; nil when the tile has none.
    var single: (bits: Data, heights: Data)? {
        guard let bits = Self.unpack(trees, count: Self.treeCells * Self.treeCells / 8),
              let tall = Self.unpack(heights, count: Self.heightCells * Self.heightCells) else { return nil }
        return (bits, tall)
    }

    /// What the tile gives the map: its single trees if it has them, else its cover.
    var ground: TreeGround {
        if let single { return .single(bits: single.bits, heights: single.heights) }
        if let bits { return .cover(bits) }
        return .bare
    }

    /// The bitmap as 8,192 bytes, most significant bit first; nil when the mask doesn't unpack.
    var bits: Data? {
        guard !mask.isEmpty, let packed = Data(base64Encoded: mask),
              let raw = try? (packed as NSData).decompressed(using: .zlib) as Data,
              raw.count == Self.cells * Self.cells / 8 else { return nil }
        return raw
    }
}

/// What is known about the trees of one tile.
enum TreeGround: Sendable {
    case bare
    /// Where tree cover is, 256×256 bits: trees are scattered over it.
    case cover(Data)
    /// Where each tree stands, 512×512 bits, and how tall, 64×64 bytes of metres.
    case single(bits: Data, heights: Data)
}

/// One tree to stand on the map.
struct MapTree: Equatable {
    let coordinate: CLLocationCoordinate2D
    /// 0..<1, steady for a spot on the ground: size and shade are read off it.
    let variety: Double
    /// Measured height in metres; nil where only cover is known and a height is made up.
    var height: Double?

    static func == (a: MapTree, b: MapTree) -> Bool {
        a.coordinate.latitude == b.coordinate.latitude && a.coordinate.longitude == b.coordinate.longitude
            && a.variety == b.variety && a.height == b.height
    }
}

/// What the map draws. `revision` changes when the shapes do, so the map can tell a new set
/// from the one it holds without comparing thousands of polygons.
struct TreeCover: Equatable {
    let revision: Int
    let shapes: FeatureCollection
    static func == (a: TreeCover, b: TreeCover) -> Bool { a.revision == b.revision }
}

/// 3D trees wherever there really are trees, around the middle of the map.
///
/// Mapbox stands a tree up only where OpenStreetMap has a single mapped tree, which outside a
/// few city parks is nowhere: a Florida hammock, a pine flatwood or a leafy subdivision draws
/// as a flat green field, where Apple and Google show woods. `tree_cover_tiles` holds where
/// tree cover is, read from satellite images (ESA WorldCover, 10 m) with every road and
/// building cut out of it; see supabase/imports/tree_cover.py. Over cover the trees are
/// planted here: one in about every third covered cell, nudged off the grid, always the same
/// ones for the same ground. Where a tile also has its single trees (found in a 1 m canopy
/// height map; supabase/imports/tree_peaks.py), each stands where it really is, at its real
/// height. Only the ground near the centre is planted, and it is replanted as the map moves on.
@Observable
@MainActor
final class TreeCoverService {
    private(set) var cover: TreeCover?

    private let session: URLSession
    /// What each tile holds, unpacked; `.bare` is a tile known to have no trees.
    private var tiles: [String: TreeGround] = [:]
    private var wanted: CLLocationCoordinate2D?
    private var plantedAt: CLLocationCoordinate2D?
    private var plantedKeys: Set<String> = []
    private var inFlight = false
    private var failedAt = Date.distantPast
    private var revision = 0
    private let limit: Int

    nonisolated static let zoom = 14
    /// Trees are planted this far out from the centre of the map.
    nonisolated static let radiusMetres = 650.0
    /// The map moves this far before the ground is planted again.
    nonisolated static let replantMetres = 170.0
    /// One covered cell in this many gets a tree: real crowns are wider than a cell.
    nonisolated static let sparsity: UInt64 = 3
    nonisolated static let retryAfter: TimeInterval = 60
    private static let maxRememberedTiles = 16
    static let cache = DiskCache<TreeCoverTile>(name: "tree-cover-2", ttl: 60 * 24 * 3600)

    /// `limit` caps the trees drawn at once; the car screen asks for fewer than the phone.
    init(session: URLSession = .shared, limit: Int = TreeCoverService.treeLimit()) {
        self.session = session
        self.limit = limit
    }

    /// Most trees drawn at once. Each is three small blocks; a 4 GB phone gets fewer.
    nonisolated static func treeLimit(_ tier: DeviceCapacity.MemoryTier = DeviceCapacity.memoryTier()) -> Int {
        switch tier {
        case .small: 1800
        case .medium: 3200
        case .large: 4500
        }
    }

    /// Where 3D trees are stood up at all: the cities Apple gives its detailed 3D map. Looked
    /// at in Apple Maps on 2026-11-15: trees in Central Park and in Miami's Bayfront and Lummus
    /// parks; none in downtown Orlando, Tampa, Clermont or Mascotte. Everywhere else the trees are green ground
    /// (`GreenCoverService`), which is all Apple draws in a town like Mascotte, Florida, flat
    /// or in 3D, browsing or driving; Google draws no trees anywhere.
    nonisolated static let treeCities: [(south: Double, west: Double, north: Double, east: Double)] = [
        (40.48, -74.27, 40.93, -73.68),   // New York City
        (25.70, -80.32, 25.90, -80.11),   // Miami and Miami Beach
    ]

    nonisolated static func standsTrees(at coordinate: CLLocationCoordinate2D) -> Bool {
        treeCities.contains { ($0.south...$0.north).contains(coordinate.latitude) && ($0.west...$0.east).contains(coordinate.longitude) }
    }

    /// About zoom 17 on a phone. Apple's trees are absent at zoom 17.5, a few show at 18 and
    /// all of them by 19.5; ours come in a little earlier so they are there on arrival.
    nonisolated static let maxCameraDistance = 500.0
    /// Tilted at least this far, the map is being looked at in 3D.
    nonisolated static let minimumPitch = 20.0

    /// Whether a map being browsed should have trees at all. Apple draws its 3D trees only on
    /// a tilted map looked at closely, and Google draws none; on a flat map a tree is a green
    /// dot from above that says nothing the park's green doesn't, and costs tiles and drawing.
    nonisolated static func isWorthDrawing(cameraDistance: Double, pitch: Double) -> Bool {
        pitch >= minimumPitch && cameraDistance <= maxCameraDistance
    }

    /// Cheap to call on every camera move or GPS fix: within `replantMetres` of the last
    /// planting it is one distance check.
    func refresh(around coordinate: CLLocationCoordinate2D) {
        guard Self.standsTrees(at: coordinate) else { return clear() }
        wanted = coordinate
        if let plantedAt, Self.metres(plantedAt, coordinate) < Self.replantMetres {
            // Planted here already. Only a tile that failed to arrive is worth another go.
            let complete = Self.tileKeys(around: coordinate).isSubset(of: plantedKeys)
            if complete || Date().timeIntervalSince(failedAt) < Self.retryAfter { return }
        }
        guard !inFlight else { return }
        inFlight = true
        Task { [weak self] in await self?.load() }
    }

    /// Takes the trees down, for when the map is zoomed too far out to show one.
    func clear() {
        wanted = nil
        plantedAt = nil
        plantedKeys = []
        if cover != nil { cover = nil }
    }

    private func load() async {
        defer { inFlight = false }
        // Loops because the map may have moved on while tiles were fetched or trees planted.
        while let centre = wanted {
            let block = Self.tileBlock(around: centre)
            var missing: [(x: Int, y: Int)] = []
            // Unpacked together off the main thread below: each tile is up to three base64,
            // deflated bitmaps, and a block of them unpacked here held up the map.
            var unpack: [TreeCoverTile] = []
            for tile in block where tiles[Self.key(tile.x, tile.y)] == nil {
                if let cached = await Self.cache.cached(forKey: Self.key(tile.x, tile.y)), cached.isFresh {
                    unpack.append(cached.value)
                } else {
                    missing.append(tile)
                }
            }
            if !missing.isEmpty, Date().timeIntervalSince(failedAt) >= Self.retryAfter {
                if let fetched = await fetch(missing) {
                    for tile in fetched {
                        unpack.append(tile)
                        // "No trees" is only remembered for this run: the area may be loaded
                        // into the database next week, and two months of nothing would hide it.
                        if !tile.mask.isEmpty || tile.trees != nil { await Self.cache.store(tile, forKey: Self.key(tile.x, tile.y)) }
                    }
                } else {
                    failedAt = Date()
                }
            }
            if !unpack.isEmpty {
                for (key, ground) in await Self.grounds(of: unpack) { tiles[key] = ground }
            }
            let have = block.compactMap { tile in tiles[Self.key(tile.x, tile.y)].map { (x: tile.x, y: tile.y, ground: $0) } }
            let limit = limit
            let shapes = await Task.detached(priority: .utility) {
                Self.shapes(for: Self.plant(have, around: centre, radius: Self.radiusMetres, limit: limit))
            }.value
            guard wanted != nil else { return }
            plantedAt = centre
            plantedKeys = Set(have.map { Self.key($0.x, $0.y) })
            revision += 1
            cover = TreeCover(revision: revision, shapes: shapes)
            if let now = wanted, Self.metres(now, centre) < Self.replantMetres { break }
        }
        trim()
    }

    nonisolated private static func grounds(of rows: [TreeCoverTile]) async -> [(String, TreeGround)] {
        await Task.detached(priority: .utility) { rows.map { (key($0.x, $0.y), $0.ground) } }.value
    }

    /// JSON off the main thread: a tile file or a row of the table carries its bitmaps as text.
    nonisolated private static func decode<T: Decodable & Sendable>(_ type: T.Type, from data: Data) async -> T? {
        await Task.detached(priority: .utility) { try? JSONDecoder().decode(T.self, from: data) }.value
    }

    private func trim() {
        guard tiles.count > Self.maxRememberedTiles, let centre = plantedAt else { return }
        let here = Self.tile(for: centre)
        let keep = tiles.keys.sorted { Self.tileDistance($0, here) < Self.tileDistance($1, here) }.prefix(Self.maxRememberedTiles)
        tiles = tiles.filter { keep.contains($0.key) }
    }

    private nonisolated static func tileDistance(_ key: String, _ tile: (x: Int, y: Int)) -> Int {
        let parts = key.split(separator: ",").compactMap { Int($0) }
        guard parts.count == 2 else { return .max }
        return abs(parts[0] - tile.x) + abs(parts[1] - tile.y)
    }

    // MARK: Tiles

    nonisolated static func key(_ x: Int, _ y: Int) -> String { "\(x),\(y)" }

    /// Where a coordinate falls on the zoom-14 grid, as a fraction of tiles from the top left.
    nonisolated static func tilePosition(for coordinate: CLLocationCoordinate2D) -> (x: Double, y: Double) {
        let n = Double(1 << zoom)
        let lat = min(max(coordinate.latitude, -85), 85) * .pi / 180
        return ((coordinate.longitude + 180) / 360 * n, (1 - asinh(tan(lat)) / .pi) / 2 * n)
    }

    nonisolated static func coordinate(tileX x: Double, tileY y: Double) -> CLLocationCoordinate2D {
        let n = Double(1 << zoom)
        return CLLocationCoordinate2D(latitude: atan(sinh(.pi * (1 - 2 * y / n))) * 180 / .pi,
                                      longitude: x / n * 360 - 180)
    }

    nonisolated static func tile(for coordinate: CLLocationCoordinate2D) -> (x: Int, y: Int) {
        let position = tilePosition(for: coordinate)
        return (Int(position.x.rounded(.down)), Int(position.y.rounded(.down)))
    }

    /// Metres across one cell at a latitude.
    nonisolated static func cellMetres(latitude: Double) -> Double {
        40_075_016.686 * cos(latitude * .pi / 180) / Double((1 << zoom) * TreeCoverTile.cells)
    }

    /// The tiles the planted circle touches: one in the middle of a tile, up to four at a corner.
    nonisolated static func tileBlock(around centre: CLLocationCoordinate2D) -> [(x: Int, y: Int)] {
        let position = tilePosition(for: centre)
        let reach = radiusMetres / (cellMetres(latitude: centre.latitude) * Double(TreeCoverTile.cells))
        let xs = Int((position.x - reach).rounded(.down))...Int((position.x + reach).rounded(.down))
        let ys = Int((position.y - reach).rounded(.down))...Int((position.y + reach).rounded(.down))
        return ys.flatMap { y in xs.map { x in (x, y) } }
    }

    nonisolated static func tileKeys(around centre: CLLocationCoordinate2D) -> Set<String> {
        Set(tileBlock(around: centre).map { key($0.x, $0.y) })
    }

    nonisolated static func metres(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dLat = (a.latitude - b.latitude) * 111_320
        let dLon = (a.longitude - b.longitude) * 111_320 * cos(a.latitude * .pi / 180)
        return (dLat * dLat + dLon * dLon).squareRoot()
    }

    // MARK: Network

    /// Asks for every x crossed with every y, which for a block's missing tiles is exactly
    /// them (or the block's other tiles too, never more than four).
    nonisolated static func request(for tiles: [(x: Int, y: Int)]) -> URLRequest? {
        guard !tiles.isEmpty,
              let rawURL = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String,
              let anonKey = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_ANON_KEY") as? String,
              !anonKey.isEmpty, anonKey != "YOUR_SUPABASE_ANON_KEY",
              let base = SupabaseBackend.projectURL(from: rawURL) else { return nil }
        return request(for: tiles, base: base, anonKey: anonKey)
    }

    nonisolated static func request(for tiles: [(x: Int, y: Int)], base: URL, anonKey: String) -> URLRequest? {
        let xs = Set(tiles.map(\.x)).sorted().map(String.init).joined(separator: ",")
        let ys = Set(tiles.map(\.y)).sorted().map(String.init).joined(separator: ",")
        guard let url = URL(string: base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                            + "/rest/v1/tree_cover_tiles?select=x,y,mask,trees,heights&x=in.(\(xs))&y=in.(\(ys))") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(anonKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Where tiles are published as plain files (Cloudflare R2 behind its CDN): the same rows as
    /// the table, one JSON file each, so reading the map's trees costs no database time or
    /// storage. See supabase/imports/publish_tiles.py.
    nonisolated static let fileHost = URL(string: "https://tiles.kovamaps.com")!

    nonisolated static func fileURL(x: Int, y: Int, host: URL = fileHost) -> URL {
        host.appendingPathComponent("trees/v1/\(zoom)/\(x)/\(y).json")
    }

    private enum Answer { case tile(TreeCoverTile), missing, failed }

    private func file(_ tile: (x: Int, y: Int)) async -> Answer {
        var request = URLRequest(url: Self.fileURL(x: tile.x, y: tile.y))
        request.timeoutInterval = 8
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return .failed }
        if http.statusCode == 200, let found = await Self.decode(TreeCoverTile.self, from: data) { return .tile(found) }
        return http.statusCode == 404 ? .missing : .failed
    }

    /// The tiles asked for, an empty one standing for each that has no trees; nil when the
    /// answer couldn't be had and is worth asking for again.
    ///
    /// Files first. A tile with no file, or a file host that can't be reached, is asked of the
    /// table, which has every tile while the files are being filled in. Once the table is gone
    /// its refusal reads as "no trees", which is then what a missing file means.
    private func fetch(_ wanted: [(x: Int, y: Int)]) async -> [TreeCoverTile]? {
        var found: [TreeCoverTile] = []
        var rest: [(x: Int, y: Int)] = []
        await withTaskGroup(of: ((x: Int, y: Int), Answer).self) { group in
            for tile in wanted { group.addTask { (tile, await self.file(tile)) } }
            for await (tile, answer) in group {
                if case .tile(let got) = answer { found.append(got) } else { rest.append(tile) }
            }
        }
        guard !rest.isEmpty else { return found }
        guard let request = Self.request(for: rest),
              let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        var rows: [TreeCoverTile] = []
        if (200..<300).contains(http.statusCode) {
            guard let decoded = await Self.decode([TreeCoverTile].self, from: data) else { return nil }
            rows = decoded
        } else if !(400..<500).contains(http.statusCode) {
            return nil
        }
        // A tile with no row has no trees; say so, so it isn't asked for again this run.
        let have = Set(rows.map { Self.key($0.x, $0.y) })
        return found + rows.filter { row in rest.contains { $0.x == row.x && $0.y == row.y } }
            + rest.filter { !have.contains(Self.key($0.x, $0.y)) }.map { TreeCoverTile(x: $0.x, y: $0.y, mask: "") }
    }

    // MARK: Planting

    /// A steady scramble of a cell's position, so the same ground always grows the same trees.
    nonisolated static func scramble(_ x: Int, _ y: Int) -> UInt64 {
        var h = UInt64(truncatingIfNeeded: x) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(truncatingIfNeeded: y) &* 0xC2B2_AE3D_27D4_EB4F
        h ^= h >> 31; h = h &* 0xBF58_476D_1CE4_E5B9
        h ^= h >> 29; h = h &* 0x94D0_49BB_1331_11EB
        h ^= h >> 32
        return h
    }

    /// The trees within `radius` metres of `centre`: one in every `sparsity` covered cells,
    /// thinned evenly to `limit` when there are more.
    nonisolated static func trees(in tiles: [(x: Int, y: Int, bits: Data)], around centre: CLLocationCoordinate2D,
                                  radius: Double, limit: Int) -> [MapTree] {
        plant(tiles.map { ($0.x, $0.y, TreeGround.cover($0.bits)) }, around: centre, radius: radius, limit: limit)
    }

    /// The trees within `radius` metres of `centre`, whatever each tile knows: every single tree
    /// where they are known, one in every `sparsity` covered cells where only cover is. Thinned
    /// evenly to `limit` when there are more.
    nonisolated static func plant(_ tiles: [(x: Int, y: Int, ground: TreeGround)], around centre: CLLocationCoordinate2D,
                                  radius: Double, limit: Int) -> [MapTree] {
        let position = tilePosition(for: centre)
        // (scramble, cell x, cell y, cells across a tile, height sample or 0)
        var picked: [(hash: UInt64, x: Int, y: Int, cells: Int, height: UInt8)] = []

        /// Calls `body` with every set cell of `bits` inside the circle.
        func scan(_ bits: Data, tile: (x: Int, y: Int), cells: Int, _ body: (Int, Int) -> Void) {
            guard bits.count == cells * cells / 8 else { return }
            let cx = position.x * Double(cells), cy = position.y * Double(cells)
            let reach = radius / (cellMetres(latitude: centre.latitude) * Double(TreeCoverTile.cells) / Double(cells))
            let left = tile.x * cells, top = tile.y * cells
            let i0 = max(Int((cx - reach).rounded(.down)), left), i1 = min(Int((cx + reach).rounded(.up)), left + cells - 1)
            let j0 = max(Int((cy - reach).rounded(.down)), top), j1 = min(Int((cy + reach).rounded(.up)), top + cells - 1)
            guard i0 <= i1, j0 <= j1 else { return }
            bits.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for j in j0...j1 {
                    let dy = Double(j) + 0.5 - cy
                    for i in i0...i1 {
                        let index = (j - top) * cells + (i - left)
                        guard bytes[index >> 3] & (0x80 >> UInt8(index & 7)) != 0 else { continue }
                        let dx = Double(i) + 0.5 - cx
                        guard dx * dx + dy * dy <= reach * reach else { continue }
                        body(i, j)
                    }
                }
            }
        }

        for tile in tiles {
            switch tile.ground {
            case .bare:
                continue
            case .cover(let bits):
                scan(bits, tile: (tile.x, tile.y), cells: TreeCoverTile.cells) { i, j in
                    let hash = scramble(i, j)
                    if hash % sparsity == 0 { picked.append((hash, i, j, TreeCoverTile.cells, 0)) }
                }
            case .single(let bits, let heights):
                let cells = TreeCoverTile.treeCells, samples = TreeCoverTile.heightCells
                guard heights.count == samples * samples else { continue }
                let per = cells / samples
                scan(bits, tile: (tile.x, tile.y), cells: cells) { i, j in
                    let sample = heights[heights.startIndex + ((j - tile.y * cells) / per) * samples + (i - tile.x * cells) / per]
                    // Scrambled apart from the cover grid's cells, so the two never thin in step.
                    picked.append((scramble(i &+ 0x5151, j), i, j, cells, max(sample, 3)))
                }
            }
        }
        if picked.count > limit {
            picked.sort { $0.hash < $1.hash }
            picked.removeLast(picked.count - limit)
        }
        return picked.map { cell in
            let variety = Double((cell.hash >> 24) & 0xFFFF) / 65536
            // Cover cells are nudged up to 0.4 of a cell each way, so rows of trees don't show.
            // A single tree is where it was found, give or take the cell it was found in.
            let nudge = cell.height == 0 ? 0.8 : 0.5
            let jx = (Double((cell.hash >> 8) & 0xFF) / 255 - 0.5) * nudge
            let jy = (Double((cell.hash >> 16) & 0xFF) / 255 - 0.5) * nudge
            let coordinate = coordinate(tileX: (Double(cell.x) + 0.5 + jx) / Double(cell.cells),
                                        tileY: (Double(cell.y) + 0.5 + jy) / Double(cell.cells))
            guard cell.height > 0 else { return MapTree(coordinate: coordinate, variety: variety) }
            // The sample is the tallest tree of its patch; the others stand a little under it.
            let share = 0.72 + (variety * 13).truncatingRemainder(dividingBy: 1) * 0.28
            return MapTree(coordinate: coordinate, variety: variety, height: max(3, Double(cell.height) * share))
        }
    }

    // MARK: Shapes

    /// Kinds of block, as the `k` property the layer colours by.
    nonisolated enum Kind { static let trunk = 0, crown = 1, crownDark = 2, crownLight = 3 }

    nonisolated static func shapes(for trees: [MapTree]) -> FeatureCollection {
        var features: [Feature] = []
        features.reserveCapacity(trees.count * 3)
        for tree in trees { features += blocks(for: tree) }
        return FeatureCollection(features: features)
    }

    /// A tree as three blocks: a thin trunk, a six-sided crown and a narrower cap on it, which
    /// from the driving camera reads as a rounded crown, not a box. Height, girth, shade and
    /// which way the six sides face all come from `variety`.
    nonisolated static func blocks(for tree: MapTree) -> [Feature] {
        let v = tree.variety
        let height: Double, trunk: Double, radius: Double
        if let measured = tree.height {
            // A real height: the crown grows with it, up to a big oak's.
            height = min(measured, 40); trunk = height * 0.27; radius = min(max(height * 0.36, 1.5), 5.2)
        } else {
            let size = 0.75 + (v * 7).truncatingRemainder(dividingBy: 1) * 0.6      // 0.75 ... 1.35
            height = 9.0 * size; trunk = 2.4 * size; radius = 3.6 * size
        }
        let turn = v * 2 * .pi
        let kind = v < 0.4 ? Kind.crown : v < 0.75 ? Kind.crownDark : Kind.crownLight
        return [
            block(ring(around: tree.coordinate, radius: 0.35, sides: 4, turn: 0), base: 0, height: trunk, kind: Kind.trunk),
            block(ring(around: tree.coordinate, radius: radius, sides: 6, turn: turn), base: trunk, height: height * 0.72, kind: kind),
            block(ring(around: tree.coordinate, radius: radius * 0.62, sides: 6, turn: turn + .pi / 6), base: height * 0.72, height: height, kind: kind),
        ]
    }

    nonisolated static func ring(around centre: CLLocationCoordinate2D, radius: Double, sides: Int, turn: Double) -> [CLLocationCoordinate2D] {
        let metresPerDegree = 111_320.0
        let lonScale = max(cos(centre.latitude * .pi / 180), 0.01)
        var ring = (0..<sides).map { side -> CLLocationCoordinate2D in
            let angle = turn + Double(side) / Double(sides) * 2 * .pi
            return CLLocationCoordinate2D(latitude: centre.latitude + radius * sin(angle) / metresPerDegree,
                                          longitude: centre.longitude + radius * cos(angle) / (metresPerDegree * lonScale))
        }
        ring.append(ring[0])
        return ring
    }

    private nonisolated static func block(_ ring: [CLLocationCoordinate2D], base: Double, height: Double, kind: Int) -> Feature {
        var feature = Feature(geometry: .polygon(Polygon([ring])))
        feature.properties = ["b": .number(base), "h": .number(height), "k": .number(Double(kind))]
        return feature
    }
}
