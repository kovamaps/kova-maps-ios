import CoreLocation
import UIKit
import XCTest
@testable import Waypoint

/// The indoor cell cache lets old cells go (#133): from every table at once, longest unused first,
/// and never one on screen.
final class IndoorCellEvictionTests: XCTestCase {
    private typealias Cell = IndoorMapService.Cell
    private var cacheFolder: URL!
    private var service: IndoorMapService!

    override func setUp() {
        cacheFolder = FileManager.default.temporaryDirectory.appendingPathComponent("IndoorCellEvictionTests-\(UUID().uuidString)")
        IndoorMapService.cacheDirectoryOverride = cacheFolder
        IndoorMapService.usesManifest = false
        CDNStub.reset()
        // R2 has every cell, its row and column as its one shop's id.
        CDNStub.respond = { request in
            let id = request.url.flatMap { Int($0.deletingPathExtension().lastPathComponent.filter(\.isNumber)) } ?? 0
            return .init(body: IndoorCellBundleTests.body(id: id, landside: true))
        }
        service = IndoorMapService(session: CDNStub.session())
    }

    override func tearDown() async throws {
        await service.shutdown()
        CDNStub.openAll()
        IndoorMapService.cacheDirectoryOverride = nil
        IndoorMapService.publishedDeadline = 6
        IndoorMapService.pagesHedgeDelay = 1.5
        IndoorMapService.usesManifest = false
        IndoorMapService.emptyIndexOverride = nil
        IndoorMapService.now = Date.init
        IndoorMapService.abandonGrace = 1
        try? FileManager.default.removeItem(at: cacheFolder)
    }

    private func cells(_ row: Int, _ columns: Range<Int>) -> [Cell] { columns.map { Cell(row: row, column: $0) } }

    private func held(_ cells: [Cell]) async -> [Cell] {
        var found: [Cell] = []
        for cell in cells where await !service.cachedFeatures(in: [cell]).isEmpty { found.append(cell) }
        return found
    }

    func testTheOldestCellsGoFirstAndNeverOnesOnScreen() async {
        let limit = IndoorMapService.offScreenLimit
        let shown = cells(400, 100..<109), visited = cells(401, 100..<(100 + limit + 5))
        await service.keepOnScreen(Set(shown), order: 1)
        for cell in shown + visited.dropLast(5) { _ = await service.load(cell) }
        var kept = await held(shown + visited)
        XCTAssertEqual(kept.count, shown.count + limit, "all kept up to the limit")
        // The first one again: it is no longer the oldest.
        await service.loadStoredOnly(visited[0])
        for cell in visited.suffix(5) { _ = await service.load(cell) }
        kept = await held(shown + visited)
        XCTAssertEqual(kept, shown + [visited[0]] + visited[6...], "the longest unused five went")

        // A cell let go comes back from disk, not the network.
        let asked = CDNStub.hosts.count
        let back = await service.load(visited[1])
        XCTAssertTrue(back)
        let ids = await service.cachedFeatures(in: [visited[1]]).map(\.id)
        XCTAssertEqual(ids, [401_101])
        XCTAssertEqual(CDNStub.hosts.count, asked)
    }

    func testAMemoryWarningKeepsOnlyWhatIsOnScreenOrLoading() async {
        let shown = cells(410, 100..<103), left = cells(410, 103..<106), loading = Cell(row: 410, column: 200)
        for cell in shown + left { _ = await service.load(cell) }
        await service.keepOnScreen(Set(shown), order: 2)
        await service.keepOnScreen(Set(left), order: 1)   // an older camera's, arriving late
        let before = await service.neighbourhood(in: shown).revision
        CDNStub.respond = { _ in .init(body: IndoorCellBundleTests.body(id: 7, landside: true), gate: "slow") }
        let load = Task { [service] in await service!.load(loading) }
        let asked = await IndoorCellBundleTests.poll { CDNStub.hosts.count == 7 }
        XCTAssertTrue(asked)
        await service.releaseMemory()
        let kept = await held(shown + left)
        XCTAssertEqual(kept, shown)
        let after = await service.neighbourhood(in: shown).revision
        XCTAssertEqual(after, before, "what's drawn isn't worked out again")
        CDNStub.open("slow")
        let landed = await load.value
        XCTAssertTrue(landed, "the cell being fetched lands whole")
        // Zoomed out: nothing is on screen, so all of it can go, and the picture that held it.
        await service.keepOnScreen([], order: 3)
        await service.releaseMemory()
        let none = await held(shown + [loading])
        XCTAssertEqual(none, [])
        let holding = await service.holdsPictures()
        XCTAssertFalse(holding)
    }

    /// Fills every per-cell table there is, by every way a cell can load or fail to, then lets the
    /// cells go. The tables are found by looking, so one added later has to be filled here and
    /// cleared by `forget`.
    func testACellIsLetGoFromEveryTable() async throws {
        IndoorMapService.abandonGrace = 0.05
        var used: [Cell] = []
        func cell(_ column: Int) -> Cell { let cell = Cell(row: 420, column: column); used.append(cell); return cell }
        func respond(r2: CDNStub.Reply, pages: CDNStub.Reply, overpass: CDNStub.Reply = .init(status: 503)) {
            CDNStub.respond = { request in
                switch request.url?.host {
                case "tiles.kovamaps.com": r2
                case "kovamaps.com": pages
                default: overpass
                }
            }
        }
        func shop(_ id: Int, landside: Bool = true) -> CDNStub.Reply { .init(body: IndoorCellBundleTests.body(id: id, landside: landside)) }
        let service = service!

        // An indexed empty cell; a plan whose airport surroundings fail; one nobody could give.
        let indexed = cell(1)
        IndoorMapService.emptyIndexOverride = .init(["420_1"], built: Date())
        await service.loadStoredOnly(indexed)
        respond(r2: shop(2, landside: false), pages: .init(status: 404))
        let plan = cell(2)
        _ = await service.load(plan)
        _ = await service.load(plan, includesLandside: true)
        respond(r2: .init(status: 503), pages: .init(status: 503))
        _ = await service.load(cell(3))
        // On neither CDN.
        respond(r2: .init(status: 404), pages: .init(status: 404), overpass: shop(4))
        _ = await service.load(cell(4))
        // Overpass's stand-in, with Pages' drawn over it, and the load then abandoned.
        let standIn = cell(5)
        respond(r2: .init(status: 503), pages: .init(status: 503), overpass: .init(body: #"{"generator":"Overpass API","elements":[{"type":"node","id":5,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#))
        _ = await service.load(standIn)
        let later = Date().addingTimeInterval(IndoorMapService.retryDelay + 1)
        IndoorMapService.now = { later }
        IndoorMapService.pagesHedgeDelay = 0
        IndoorMapService.publishedDeadline = 30
        respond(r2: .init(trickle: true), pages: shop(6))
        let abandoned = Task { await service.load(standIn) }
        let drawn = await IndoorCellBundleTests.poll { await service.cachedFeatures(in: [standIn]).map(\.id) == [6] }
        XCTAssertTrue(drawn)
        abandoned.cancel()
        _ = await abandoned.value
        let stopped = await IndoorCellBundleTests.poll { CDNStub.cancelledHosts.contains("tiles.kovamaps.com") }
        XCTAssertTrue(stopped)
        // With R2's list: a cell only Pages has, and one R2 lists but still serves empty.
        IndoorMapService.usesManifest = true
        let url = try XCTUnwrap(IndoorMapService.manifestFileURL())
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"rev":"a","cells":{"420_8":true}}"#.utf8).write(to: url)
        respond(r2: .init(body: #"{"landside":true,"elements":[]}"#), pages: shop(7))
        _ = await service.load(cell(7))
        _ = await service.load(cell(8))

        let all = await service.cellTables()
        XCTAssertGreaterThan(all.count, 20, "found the tables: \(all)")
        // Not what a cell holds: the work under way, and what the screen asked to keep.
        let expected = all.subtracting(["operations", "onScreen"])
        let visited = used
        let filled = await service.cellTables(holding: visited)
        XCTAssertEqual(expected.subtracting(filled), [], "a table this test never fills")
        let idle = await IndoorCellBundleTests.poll { await !service.cellTables(holding: visited).contains("operations") }
        XCTAssertTrue(idle)
        await service.releaseMemory()
        let left = await service.cellTables(holding: visited)
        XCTAssertEqual(left, [], "tables that still hold a cell let go")
    }

    /// The model says what's on screen, and passes a memory warning on.
    @MainActor
    func testTheModelKeepsTheCellsAroundTheCameraThroughAMemoryWarning() async {
        let service = service!
        let model = IndoorViewModel(service: service)
        let camera = Cell(row: 430, column: 430), old = Cell(row: 431, column: 500)
        _ = await service.load(old)
        let center = CLLocationCoordinate2D(latitude: 430.5 * IndoorMapService.cellSize, longitude: 430.5 * IndoorMapService.cellSize)
        model.cameraChanged(center: center, distance: 600)
        let around = [camera] + IndoorMapService.neighbours(of: camera)
        let loaded = await IndoorCellBundleTests.poll { await service.cachedFeatures(in: around).count == 9 }
        XCTAssertTrue(loaded)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        let gone = await IndoorCellBundleTests.poll { await service.cachedFeatures(in: [old]).isEmpty }
        XCTAssertTrue(gone)
        let kept = await service.cachedFeatures(in: around).count
        XCTAssertEqual(kept, 9)
        // Zoomed out, they can go as well.
        model.cameraChanged(center: center, distance: 50_000)
        let released = await IndoorCellBundleTests.poll {
            await service.releaseMemory()
            return await service.cachedFeatures(in: around).isEmpty
        }
        XCTAssertTrue(released)
    }

    /// A camera called off before its task even began (nothing awaited in between) doesn't put its
    /// cells back after the map is gone.
    @MainActor
    func testACameraCalledOffBeforeItsTaskRunsKeepsNothing() async {
        let service = service!
        let model = IndoorViewModel(service: service)
        let size = IndoorMapService.cellSize
        let center = CLLocationCoordinate2D(latitude: 440.5 * size, longitude: 440.5 * size)
        let around = [Cell(row: 440, column: 440)] + IndoorMapService.neighbours(of: Cell(row: 440, column: 440))
        for cell in around { _ = await service.load(cell) }
        model.cameraChanged(center: center, distance: 600)   // a load
        model.cameraChanged(center: center, distance: 600)   // the same cell: a refresh
        model.stop()
        // Long enough for all three to have had their turn.
        let reached = await IndoorCellBundleTests.poll { await service.latestOrder() == 3 }
        XCTAssertTrue(reached)
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(100))
        let pinned = await service.cellTables(holding: around).contains("onScreen")
        XCTAssertFalse(pinned)
        await service.releaseMemory()
        let kept = await service.cachedFeatures(in: around).map(\.id)
        XCTAssertEqual(kept, [])
    }

    func testReadingCellsNeverLoadedHoldsNothing() async {
        let asked = cells(450, 100..<109)
        _ = await service.neighbourhood(in: asked)
        _ = await service.airportNeighbourhood(in: asked)
        let tables = await service.cellTables(holding: asked)
        XCTAssertEqual(tables, [])
    }
}

private extension IndoorMapService {
    /// The service's per-cell tables by name; with `cells`, those holding any of them.
    func cellTables(holding cells: [Cell]? = nil) -> Set<String> {
        var names = Set<String>()
        for child in Mirror(reflecting: self).children {
            // By its declared type first: an empty table casts to one of any key.
            let type = String(reflecting: type(of: child.value)), key = String(reflecting: Cell.self)
            guard type.hasPrefix("Swift.Dictionary<\(key),") || type == "Swift.Set<\(key)>" else { continue }
            let keys: Set<Cell>
            if let table = child.value as? [Cell: Any] { keys = Set(table.keys) }
            else if let set = child.value as? Set<Cell> { keys = set }
            else { continue }
            if let label = child.label, cells.map({ !keys.isDisjoint(with: $0) }) ?? true { names.insert(label) }
        }
        return names
    }

    /// The number of the last camera whose cells it was told to keep.
    func latestOrder() -> Int? {
        Mirror(reflecting: self).children.first { $0.label == "onScreenOrder" }?.value as? Int
    }

    /// Whether a neighbourhood worked out earlier is still held, features and all.
    func holdsPictures() -> Bool {
        Mirror(reflecting: self).children.contains {
            ["lastNeighbourhood", "lastAirport"].contains($0.label) && !Mirror(reflecting: $0.value).children.isEmpty
        }
    }
}
