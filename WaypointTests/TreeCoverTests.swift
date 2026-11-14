import CoreLocation
import XCTest
@testable import Waypoint

final class TreeCoverTests: XCTestCase {
    private let haines = CLLocationCoordinate2D(latitude: 28.114, longitude: -81.6265)

    /// A bitmap with the given cells set, packed the way the import script packs it.
    private func mask(_ cells: [(i: Int, j: Int)]) throws -> String {
        var bits = Data(count: TreeCoverTile.cells * TreeCoverTile.cells / 8)
        for cell in cells {
            let index = cell.j * TreeCoverTile.cells + cell.i
            bits[index >> 3] |= 0x80 >> UInt8(index & 7)
        }
        return try (bits as NSData).compressed(using: .zlib).base64EncodedString()
    }

    private func full() -> Data { Data(repeating: 0xFF, count: TreeCoverTile.cells * TreeCoverTile.cells / 8) }

    func testMaskUnpacksToTheBitmap() throws {
        let tile = TreeCoverTile(x: 1, y: 2, mask: try mask([(0, 0), (255, 255), (9, 1)]))
        let bits = try XCTUnwrap(tile.bits)
        XCTAssertEqual(bits.count, 8192)
        XCTAssertEqual(bits[0], 0x80)
        XCTAssertEqual(bits[8191], 0x01)
        XCTAssertEqual(bits[33], 0x40)          // row 1, cell 9: byte 32 + 1, second bit
    }

    func testEmptyOrBrokenMaskHasNoBitmap() {
        XCTAssertNil(TreeCoverTile(x: 0, y: 0, mask: "").bits)
        XCTAssertNil(TreeCoverTile(x: 0, y: 0, mask: "not base64 !!").bits)
        XCTAssertNil(TreeCoverTile(x: 0, y: 0, mask: Data([1, 2, 3]).base64EncodedString()).bits)
    }

    func testRowsDecodeFromTheTable() throws {
        let json = #"[{"x":4477,"y":6857,"mask":"\#(try mask([(3, 4)]))"}]"#
        let rows = try JSONDecoder().decode([TreeCoverTile].self, from: Data(json.utf8))
        XCTAssertEqual(rows.first?.x, 4477)
        XCTAssertNotNil(rows.first?.bits)
    }

    func testTilePositionRoundTrips() {
        let position = TreeCoverService.tilePosition(for: haines)
        XCTAssertEqual(Int(position.x), 4477)
        XCTAssertEqual(Int(position.y), 6857)
        let back = TreeCoverService.coordinate(tileX: position.x, tileY: position.y)
        XCTAssertEqual(back.latitude, haines.latitude, accuracy: 1e-9)
        XCTAssertEqual(back.longitude, haines.longitude, accuracy: 1e-9)
    }

    func testCellIsAboutEightMetresInFlorida() {
        XCTAssertEqual(TreeCoverService.cellMetres(latitude: 28), 8.44, accuracy: 0.05)
    }

    func testBlockIsOneToFourTiles() {
        let tile = TreeCoverService.tile(for: haines)
        let middle = TreeCoverService.coordinate(tileX: Double(tile.x) + 0.5, tileY: Double(tile.y) + 0.5)
        XCTAssertEqual(TreeCoverService.tileBlock(around: middle).count, 1)
        let corner = TreeCoverService.coordinate(tileX: Double(tile.x) + 0.01, tileY: Double(tile.y) + 0.01)
        XCTAssertEqual(TreeCoverService.tileBlock(around: corner).count, 4)
    }

    func testTreesStandOnlyOnCoveredCellsInsideTheCircle() {
        let tile = TreeCoverService.tile(for: haines)
        let centre = TreeCoverService.coordinate(tileX: Double(tile.x) + 0.5, tileY: Double(tile.y) + 0.5)
        let bare = Data(count: 8192)
        XCTAssertTrue(TreeCoverService.trees(in: [(tile.x, tile.y, bare)], around: centre, radius: 500, limit: 10_000).isEmpty)

        let trees = TreeCoverService.trees(in: [(tile.x, tile.y, full())], around: centre, radius: 300, limit: 100_000)
        // A 300 m circle is about 3,970 cells here; one in three is planted.
        XCTAssertEqual(Double(trees.count), 3970.0 / 3, accuracy: 150)
        for tree in trees {
            // Half a cell of nudge beyond the circle at most.
            XCTAssertLessThan(TreeCoverService.metres(centre, tree.coordinate), 300 + 12)
            XCTAssertTrue((0..<1).contains(tree.variety))
        }
    }

    func testSameGroundGrowsTheSameTrees() {
        let tile = TreeCoverService.tile(for: haines)
        let centre = TreeCoverService.coordinate(tileX: Double(tile.x) + 0.5, tileY: Double(tile.y) + 0.5)
        let a = TreeCoverService.trees(in: [(tile.x, tile.y, full())], around: centre, radius: 200, limit: 100_000)
        // Seen from 60 m further on, the trees both circles hold are the same trees.
        let moved = CLLocationCoordinate2D(latitude: centre.latitude + 60 / 111_320, longitude: centre.longitude)
        let b = TreeCoverService.trees(in: [(tile.x, tile.y, full())], around: moved, radius: 200, limit: 100_000)
        let shared = a.filter { tree in b.contains(tree) }
        XCTAssertGreaterThan(shared.count, a.count / 2)
        XCTAssertEqual(a, TreeCoverService.trees(in: [(tile.x, tile.y, full())], around: centre, radius: 200, limit: 100_000))
    }

    func testLimitThinsEvenly() {
        let tile = TreeCoverService.tile(for: haines)
        let centre = TreeCoverService.coordinate(tileX: Double(tile.x) + 0.5, tileY: Double(tile.y) + 0.5)
        let trees = TreeCoverService.trees(in: [(tile.x, tile.y, full())], around: centre, radius: 600, limit: 400)
        XCTAssertEqual(trees.count, 400)
        // Thinned all over, not cut off on one side: each half of the circle keeps its share.
        let north = trees.filter { $0.coordinate.latitude > centre.latitude }.count
        XCTAssertEqual(Double(north), 200, accuracy: 60)
    }

    func testTreesCrossTileEdges() {
        let tile = TreeCoverService.tile(for: haines)
        let corner = TreeCoverService.coordinate(tileX: Double(tile.x), tileY: Double(tile.y))
        let block = TreeCoverService.tileBlock(around: corner)
        XCTAssertEqual(block.count, 4)
        let all = TreeCoverService.trees(in: block.map { ($0.x, $0.y, full()) }, around: corner, radius: 200, limit: 100_000)
        let one = TreeCoverService.trees(in: [(tile.x, tile.y, full())], around: corner, radius: 200, limit: 100_000)
        XCTAssertEqual(Double(one.count), Double(all.count) / 4, accuracy: Double(all.count) / 10)
    }

    func testATreeIsATrunkAndTwoCrownBlocks() {
        let blocks = TreeCoverService.blocks(for: MapTree(coordinate: haines, variety: 0.5))
        XCTAssertEqual(blocks.count, 3)
        let heights = blocks.compactMap { feature -> (Double, Double)? in
            guard case let .number(b)? = feature.properties?["b"], case let .number(h)? = feature.properties?["h"] else { return nil }
            return (b, h)
        }
        XCTAssertEqual(heights.count, 3)
        XCTAssertEqual(heights[0].0, 0)
        XCTAssertEqual(heights[1].0, heights[0].1, accuracy: 1e-9)      // crown starts where the trunk ends
        XCTAssertEqual(heights[2].0, heights[1].1, accuracy: 1e-9)      // cap sits on the crown
        XCTAssertTrue((6...13).contains(heights[2].1))
        XCTAssertEqual(TreeCoverService.shapes(for: [MapTree(coordinate: haines, variety: 0.1),
                                                     MapTree(coordinate: haines, variety: 0.9)]).features.count, 6)
    }

    func testRequestAsksForTheBlock() throws {
        let request = try XCTUnwrap(TreeCoverService.request(for: [(4477, 6857), (4478, 6857)],
                                                             base: URL(string: "https://example.supabase.co")!, anonKey: "k"))
        XCTAssertEqual(request.url?.absoluteString,
                       "https://example.supabase.co/rest/v1/tree_cover_tiles?select=x,y,mask&x=in.(4477,4478)&y=in.(6857)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "k")
    }

    func testPhonesWithLessMemoryDrawFewerTrees() {
        XCTAssertLessThan(TreeCoverService.treeLimit(.small), TreeCoverService.treeLimit(.medium))
        XCTAssertLessThan(TreeCoverService.treeLimit(.medium), TreeCoverService.treeLimit(.large))
    }

    func testCarScreenDrawsFewerTreesThanThePhone() {
        for tier in [DeviceCapacity.MemoryTier.small, .medium, .large] {
            XCTAssertLessThan(CarPlayMapViewController.treeLimit(tier), TreeCoverService.treeLimit(tier))
            XCTAssertGreaterThan(CarPlayMapViewController.treeLimit(tier), 1000)
        }
        // The car's driving view sits near zoom 14.9 on a 400 pt screen; trees must be showing there.
        let zoom = MapboxCameraBridge.zoom(distance: CarPlayMapViewController.followDistance, latitude: 28, height: 400)
        XCTAssertGreaterThan(zoom, CarPlayMapViewController.treesMinimumZoom + 0.4)
    }
}
