import CoreLocation
import Foundation
import Observation
import UIKit

/// One zoom-14 tile of green ground, ready to lay on the map.
struct GreenPatch: Sendable {
    let x: Int
    let y: Int
    let image: CGImage
    var key: String { TreeCoverService.key(x, y) }
}

/// What the map draws; `revision` changes when the set of patches does.
struct GreenCover: Equatable {
    let revision: Int
    let patches: [GreenPatch]
    static func == (a: GreenCover, b: GreenCover) -> Bool { a.revision == b.revision }
}

/// Green on the ground wherever there are trees, as Apple's map paints it.
///
/// Looked at side by side over Mascotte, Florida (November 2026): Apple draws no trees there,
/// flat or in 3D, browsing or driving, and Google draws none anywhere. What Apple does draw is
/// a soft green shape over every wood, hedge line and leafy yard, and it is most of what makes
/// its map of a small town look finished; ours was bare ground between the roads. The same
/// tiles the 3D trees are planted from already say where tree cover is (`TreeCoverTile.mask`,
/// ESA WorldCover with roads, buildings and water cut out), so each is smoothed into an image
/// and laid flat under the roads. One small picture per tile, where the trees were thousands
/// of blocks.
@Observable
@MainActor
final class GreenCoverService {
    private(set) var cover: GreenCover?

    private let session: URLSession
    private var patches: [String: GreenPatch] = [:]
    /// Tiles known to have no cover, or not to exist; not asked for again this run.
    private var bare: Set<String> = []
    private var wanted: (x: Int, y: Int)?
    private var shown: (x: Int, y: Int)?
    private var inFlight = false
    private var failedAt = Date.distantPast
    private var revision = 0

    /// Tiles out from the one under the centre of the map: 1 is a block of nine, about 7 km across.
    nonisolated static let reach = 1
    /// Out past this the patches are too small to read and Standard's own land cover takes over.
    nonisolated static let maxCameraDistance = 9_000.0
    private static let maxRememberedTiles = 36

    init(session: URLSession = .shared) { self.session = session }

    /// Cheap to call on every camera move or GPS fix: within the same tile it is one comparison.
    func refresh(around coordinate: CLLocationCoordinate2D) {
        guard ServiceRegion.isWithinUnitedStates(coordinate) else { return clear() }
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
        if cover != nil { cover = nil }
    }

    nonisolated static func block(around tile: (x: Int, y: Int)) -> [(x: Int, y: Int)] {
        (-reach...reach).flatMap { dy in (-reach...reach).map { dx in (tile.x + dx, tile.y + dy) } }
    }

    private func isComplete(around tile: (x: Int, y: Int)) -> Bool {
        Self.block(around: tile).allSatisfy { patches[TreeCoverService.key($0.x, $0.y)] != nil || bare.contains(TreeCoverService.key($0.x, $0.y)) }
    }

    private func load() async {
        defer { inFlight = false }
        while let centre = wanted {
            let block = Self.block(around: centre)
            let missing = block.filter { patches[TreeCoverService.key($0.x, $0.y)] == nil && !bare.contains(TreeCoverService.key($0.x, $0.y)) }
            if !missing.isEmpty, Date().timeIntervalSince(failedAt) >= TreeCoverService.retryAfter {
                let session = session
                var failed = false
                await withTaskGroup(of: ((x: Int, y: Int), Answer).self) { group in
                    for tile in missing { group.addTask { (tile, await Self.patch(for: tile, session: session)) } }
                    for await (tile, answer) in group {
                        switch answer {
                        case .patch(let patch): patches[patch.key] = patch
                        case .bare: bare.insert(TreeCoverService.key(tile.x, tile.y))
                        case .failed: failed = true
                        }
                    }
                }
                if failed { failedAt = Date() }
            }
            guard wanted != nil else { return }
            shown = centre
            revision += 1
            cover = GreenCover(revision: revision, patches: block.compactMap { patches[TreeCoverService.key($0.x, $0.y)] })
            if let now = wanted, now == centre { break }
        }
        if patches.count > Self.maxRememberedTiles, let centre = shown {
            let keep = Set(patches.values.sorted { abs($0.x - centre.x) + abs($0.y - centre.y) < abs($1.x - centre.x) + abs($1.y - centre.y) }
                .prefix(Self.maxRememberedTiles).map(\.key))
            patches = patches.filter { keep.contains($0.key) }
        }
    }

    nonisolated static func isBare(status: Int) -> Bool { status == 404 }

    private enum Answer: Sendable { case patch(GreenPatch), bare, failed }

    /// The tile from the disk cache or its file, drawn. Runs off the main actor: drawing one
    /// is a quarter of a million cells.
    private nonisolated static func patch(for tile: (x: Int, y: Int), session: URLSession) async -> Answer {
        let key = TreeCoverService.key(tile.x, tile.y)
        var row: TreeCoverTile?
        if let cached = await TreeCoverService.cache.cached(forKey: key), cached.isFresh {
            row = cached.value
        } else {
            guard let (data, response) = try? await session.data(from: TreeCoverService.fileURL(x: tile.x, y: tile.y)),
                  let http = response as? HTTPURLResponse else { return .failed }
            if isBare(status: http.statusCode) { return .bare }
            guard (200..<300).contains(http.statusCode) else { return .failed }
            guard let decoded = try? JSONDecoder().decode(TreeCoverTile.self, from: data) else { return .failed }
            row = decoded
            if !decoded.mask.isEmpty || decoded.trees != nil { await TreeCoverService.cache.store(decoded, forKey: key) }
        }
        guard let bits = row?.bits, let image = image(for: bits) else { return .bare }
        return .patch(GreenPatch(x: tile.x, y: tile.y, image: image))
    }

    // MARK: Drawing

    /// Side of the picture: twice the mask's cells, so a smoothed edge has pixels to curve in.
    nonisolated static let imageSide = TreeCoverTile.cells * 2
    /// A soft leaf green; the map's own light dims it at dusk and at night.
    nonisolated static let color: (red: Double, green: Double, blue: Double) = (0.72, 0.87, 0.70)

    /// How covered each cell is after smoothing, 0...1, row 0 at the north edge. A lone covered
    /// cell (one 8 m speck of satellite noise) comes out near 0.25 and is dropped by the
    /// threshold in `image(for:)`; a hedge two cells wide survives.
    nonisolated static func smoothed(_ bits: Data) -> [Float] {
        let side = TreeCoverTile.cells
        var grid = [Float](repeating: 0, count: side * side)
        bits.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for index in 0..<min(side * side, raw.count * 8) where raw[index >> 3] & (0x80 >> UInt8(index & 7)) != 0 {
                grid[index] = 1
            }
        }
        var other = grid
        for _ in 0..<2 {
            for y in 0..<side {
                for x in 0..<side {
                    let l = grid[y * side + max(x - 1, 0)], r = grid[y * side + min(x + 1, side - 1)]
                    other[y * side + x] = (l + 2 * grid[y * side + x] + r) / 4
                }
            }
            for y in 0..<side {
                let up = max(y - 1, 0) * side, down = min(y + 1, side - 1) * side
                for x in 0..<side {
                    grid[y * side + x] = (other[up + x] + 2 * other[y * side + x] + other[down + x]) / 4
                }
            }
        }
        return grid
    }

    /// The mask as a picture: green where there is cover, clear elsewhere, with smooth edges.
    /// Nil when nothing in the tile survives smoothing.
    nonisolated static func image(for bits: Data) -> CGImage? {
        let cells = TreeCoverTile.cells, side = imageSide
        let grid = smoothed(bits)
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        var any = false
        for py in 0..<side {
            // Pixel centres sit a quarter and three quarters of the way across each cell.
            let gy = (Float(py) + 0.5) / 2 - 0.5
            let y0 = min(max(Int(gy.rounded(.down)), 0), cells - 1), y1 = min(y0 + 1, cells - 1)
            let fy = min(max(gy - Float(y0), 0), 1)
            for px in 0..<side {
                let gx = (Float(px) + 0.5) / 2 - 0.5
                let x0 = min(max(Int(gx.rounded(.down)), 0), cells - 1), x1 = min(x0 + 1, cells - 1)
                let fx = min(max(gx - Float(x0), 0), 1)
                let top = grid[y0 * cells + x0] * (1 - fx) + grid[y0 * cells + x1] * fx
                let bottom = grid[y1 * cells + x0] * (1 - fx) + grid[y1 * cells + x1] * fx
                let value = top * (1 - fy) + bottom * fy
                // A narrow ramp around one half: a firm edge, two pixels of softening.
                let alpha = min(max((value - 0.40) / 0.20, 0), 1)
                guard alpha > 0 else { continue }
                any = true
                let at = (py * side + px) * 4
                pixels[at] = UInt8(color.red * Double(alpha) * 255)
                pixels[at + 1] = UInt8(color.green * Double(alpha) * 255)
                pixels[at + 2] = UInt8(color.blue * Double(alpha) * 255)
                pixels[at + 3] = UInt8(alpha * 255)
            }
        }
        guard any, let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
