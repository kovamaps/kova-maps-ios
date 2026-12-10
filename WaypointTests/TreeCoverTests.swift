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
                       "https://example.supabase.co/rest/v1/tree_cover_tiles?select=x,y,mask,trees,heights&x=in.(4477,4478)&y=in.(6857)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "k")
    }

    func testPhonesWithLessMemoryDrawFewerTrees() {
        XCTAssertLessThan(TreeCoverService.treeLimit(.small), TreeCoverService.treeLimit(.medium))
        XCTAssertLessThan(TreeCoverService.treeLimit(.medium), TreeCoverService.treeLimit(.large))
    }

    // MARK: Single trees

    private func packed(_ raw: Data) throws -> String {
        try (raw as NSData).compressed(using: .zlib).base64EncodedString()
    }

    /// A tile with one tree at each given cell of the 512 grid, every height sample `height`.
    private func single(_ cells: [(i: Int, j: Int)], height: UInt8) -> TreeGround {
        var bits = Data(count: TreeCoverTile.treeCells * TreeCoverTile.treeCells / 8)
        for cell in cells {
            let index = cell.j * TreeCoverTile.treeCells + cell.i
            bits[index >> 3] |= 0x80 >> UInt8(index & 7)
        }
        return .single(bits: bits, heights: Data(repeating: height, count: TreeCoverTile.heightCells * TreeCoverTile.heightCells))
    }

    func testSingleTreesUnpackAndWinOverCover() throws {
        var tile = TreeCoverTile(x: 1, y: 2, mask: try mask([(0, 0)]))
        guard case .cover = tile.ground else { return XCTFail("cover expected") }
        tile.trees = try packed(Data(repeating: 0x80, count: 32768))
        tile.heights = try packed(Data(repeating: 12, count: 4096))
        guard case let .single(bits, heights) = tile.ground else { return XCTFail("single trees expected") }
        XCTAssertEqual(bits.count, 32768)
        XCTAssertEqual(heights.first, 12)
        // Half of the pair is not enough.
        tile.heights = nil
        guard case .cover = tile.ground else { return XCTFail("cover expected") }
        guard case .bare = TreeCoverTile(x: 0, y: 0, mask: "").ground else { return XCTFail("bare expected") }
    }

    func testOldRowsDecodeWithoutTheNewColumns() throws {
        let rows = try JSONDecoder().decode([TreeCoverTile].self, from: Data(#"[{"x":1,"y":2,"mask":""},{"x":1,"y":3,"mask":"","trees":null,"heights":null}]"#.utf8))
        XCTAssertEqual(rows.count, 2)
        XCTAssertNil(rows[0].trees)
    }

    func testEverySingleTreeStandsWhereItWasFound() {
        let tile = TreeCoverService.tile(for: haines)
        let centre = TreeCoverService.coordinate(tileX: Double(tile.x) + 0.5, tileY: Double(tile.y) + 0.5)
        let cells = [(256, 256), (260, 250), (240, 270), (10, 10)]          // the last is far outside the circle
        let trees = TreeCoverService.plant([(tile.x, tile.y, single(cells, height: 20))], around: centre, radius: 300, limit: 1000)
        XCTAssertEqual(trees.count, 3)
        let cell = TreeCoverService.cellMetres(latitude: haines.latitude) / 2
        for at in cells.prefix(3) {
            let spot = TreeCoverService.coordinate(tileX: Double(tile.x) + (Double(at.0) + 0.5) / 512,
                                                   tileY: Double(tile.y) + (Double(at.1) + 0.5) / 512)
            // Nudged by a quarter of its cell each way at most.
            XCTAssertTrue(trees.contains { TreeCoverService.metres(spot, $0.coordinate) < cell * 0.4 })
        }
        for tree in trees {
            XCTAssertTrue((14.0...20.0).contains(tree.height ?? 0))
        }
    }

    func testSingleTreesAndCoverMixAcrossTiles() {
        let tile = TreeCoverService.tile(for: haines)
        let corner = TreeCoverService.coordinate(tileX: Double(tile.x), tileY: Double(tile.y))
        let trees = TreeCoverService.plant([(tile.x, tile.y, single([(2, 2), (5, 9)], height: 8)),
                                            (tile.x - 1, tile.y, .cover(full())),
                                            (tile.x, tile.y - 1, .bare)],
                                           around: corner, radius: 200, limit: 100_000)
        XCTAssertEqual(trees.filter { $0.height != nil }.count, 2)
        XCTAssertGreaterThan(trees.filter { $0.height == nil }.count, 50)
    }

    func testAMeasuredTreeIsDrawnAtItsHeight() {
        func top(_ height: Double) -> Double {
            let blocks = TreeCoverService.blocks(for: MapTree(coordinate: haines, variety: 0.3, height: height))
            guard case let .number(h)? = blocks.last?.properties?["h"] else { return 0 }
            return h
        }
        XCTAssertEqual(top(4), 4, accuracy: 1e-9)
        XCTAssertEqual(top(22), 22, accuracy: 1e-9)
        XCTAssertEqual(top(90), 40, accuracy: 1e-9)
    }

    func testTileFilesAreNamedByZoomColumnAndRow() {
        XCTAssertEqual(TreeCoverService.fileURL(x: 4477, y: 6857).absoluteString,
                       "https://tiles.kovamaps.com/trees/v1/14/4477/6857.json")
    }
}

final class CarScreenTests: XCTestCase {
    func testCarDetailIsOffUntilSwitchedOn() {
        UserDefaults.standard.removeObject(forKey: CarScreenDetail.key)
        XCTAssertFalse(CarScreenDetail.isOn)
        for tier in [DeviceCapacity.MemoryTier.small, .medium, .large] {
            XCTAssertLessThanOrEqual(CarPlayMapViewController.treeLimit(tier), TreeCoverService.treeLimit(tier) / 4)
        }
    }

    func testCarRouteLineIsNotRedrawnOnEveryFix() {
        XCTAssertFalse(CarPlayController.shouldRedrawRoute(sinceLast: 1))
        XCTAssertTrue(CarPlayController.shouldRedrawRoute(sinceLast: 3))
    }
}

extension CarScreenTests {
    func testCarEstimatesAreSentOnlyWhenAShownNumberMoves() {
        XCTAssertEqual(CarPlayController.shownEstimate(metres: 64_010, seconds: 2_890),
                       CarPlayController.shownEstimate(metres: 64_030, seconds: 2_900))
        XCTAssertNotEqual(CarPlayController.shownEstimate(metres: 64_000, seconds: 2_890),
                          CarPlayController.shownEstimate(metres: 63_800, seconds: 2_890))
        XCTAssertNotEqual(CarPlayController.shownEstimate(metres: 400, seconds: 60),
                          CarPlayController.shownEstimate(metres: 380, seconds: 60))
    }
}

extension CarScreenTests {
    func testTreesAreDrawnOnlyOnATiltedMapSeenUpClose() {
        XCTAssertFalse(TreeCoverService.isWorthDrawing(cameraDistance: 300, pitch: 0), "flat map")
        XCTAssertTrue(TreeCoverService.isWorthDrawing(cameraDistance: 300, pitch: 45))
        XCTAssertFalse(TreeCoverService.isWorthDrawing(cameraDistance: 900, pitch: 45), "too far out")
    }
}

final class GreenCoverTests: XCTestCase {
    private func bits(_ covered: (Int, Int) -> Bool) -> Data {
        let side = TreeCoverTile.cells
        var data = Data(count: side * side / 8)
        for y in 0..<side { for x in 0..<side where covered(x, y) { data[(y * side + x) >> 3] |= 0x80 >> UInt8((y * side + x) & 7) } }
        return data
    }

    func testAWoodIsGreenAndALoneSpeckIsDropped() throws {
        let wood = GreenCoverService.smoothed(bits { x, y in (100..<140).contains(x) && (100..<140).contains(y) })
        XCTAssertGreaterThan(wood[120 * TreeCoverTile.cells + 120], 0.99, "the middle of a wood")
        XCTAssertLessThan(wood[120 * TreeCoverTile.cells + 60], 0.01, "open ground beside it")
        let speck = GreenCoverService.smoothed(bits { x, y in x == 50 && y == 50 })
        XCTAssertLessThan(speck.max() ?? 1, 0.40, "one cell of noise stays under the threshold")
        XCTAssertNil(GreenCoverService.image(for: bits { x, y in x == 50 && y == 50 }))
        XCTAssertNil(GreenCoverService.image(for: bits { _, _ in false }))
        let image = try XCTUnwrap(GreenCoverService.image(for: bits { x, _ in x < 128 }))
        XCTAssertEqual(image.width, GreenCoverService.imageSide)
    }

    func testNineTilesAroundTheMiddle() {
        let block = GreenCoverService.block(around: (4470, 6850))
        XCTAssertEqual(block.count, 9)
        XCTAssertTrue(block.contains { $0.x == 4469 && $0.y == 6851 })
    }
}

extension GreenCoverTests {
    func testTreesStandOnlyInADetailedCity() {
        XCTAssertTrue(TreeCoverService.standsTrees(at: CLLocationCoordinate2D(latitude: 40.7060, longitude: -73.9420)), "Brooklyn")
        XCTAssertTrue(TreeCoverService.standsTrees(at: CLLocationCoordinate2D(latitude: 25.7745, longitude: -80.1860)), "Bayfront Park, Miami")
        XCTAssertFalse(TreeCoverService.standsTrees(at: CLLocationCoordinate2D(latitude: 28.5421, longitude: -81.3790)), "downtown Orlando")
        XCTAssertFalse(TreeCoverService.standsTrees(at: CLLocationCoordinate2D(latitude: 28.5775, longitude: -81.8868)), "Mascotte")
    }
}

final class AlongRouteTests: XCTestCase {
    /// A road running due east along latitude 28.5, about 49 km long.
    private let road = (0...50).map { CLLocationCoordinate2D(latitude: 28.5, longitude: -81.9 + Double($0) * 0.01) }

    func testAPlaceIsMeasuredAheadAndToTheSide() throws {
        let place = CLLocationCoordinate2D(latitude: 28.5045, longitude: -81.8)
        let position = try XCTUnwrap(AlongRoute.position(of: place, on: road))
        XCTAssertEqual(position.metresAhead, 9_780, accuracy: 60)
        XCTAssertEqual(position.metresOff, 497, accuracy: 10)
        XCTAssertNil(AlongRoute.position(of: place, on: [road[0]]))
    }

    func testTheRoadIsSearchedNearMiddlingAndFar() {
        let points = AlongRoute.samplePoints(on: road)
        XCTAssertEqual(points.count, 3)
        XCTAssertEqual(points[0].longitude, -81.9 + 3_000 / 97_830, accuracy: 0.001)
        XCTAssertEqual(AlongRoute.samplePoints(on: Array(road.prefix(2))).count, 1, "a short last stretch is still searched")
        XCTAssertTrue(AlongRoute.samplePoints(on: []).isEmpty)
    }

    func testDistancesReadTheWayADriverSaysThem() {
        let us = Locale(identifier: "en_US")
        XCTAssertEqual(AlongRoute.text(for: .init(metresAhead: 3_862, metresOff: 40), locale: us), "2.4 mi ahead · on your route")
        XCTAssertEqual(AlongRoute.text(for: .init(metresAhead: 244, metresOff: 480), locale: us), "800 ft ahead · 0.3 mi off route")
        XCTAssertEqual(AlongRoute.distanceText(1_500, locale: Locale(identifier: "fr_FR")), "1.5 km")
    }

    func testFavouritesLeadTheStopSuggestionsAndARecentIsNotRepeated() {
        let home = FavoritePlace(id: UUID(), title: "12 Main St", subtitle: "Mascotte", latitude: 28.57, longitude: -81.88)
        let same = RecentSearch(id: UUID(), title: "12 Main St", subtitle: "Mascotte", latitude: 28.5701, longitude: -81.8801, date: .now)
        let other = RecentSearch(id: UUID(), title: "Publix", subtitle: "Clermont", latitude: 28.55, longitude: -81.74, date: .now)
        let list = AddStopSheet.Suggestion.list(favorites: [home], recents: [same, other])
        XCTAssertEqual(list.map(\.title), ["12 Main St", "Publix"])
    }
}
