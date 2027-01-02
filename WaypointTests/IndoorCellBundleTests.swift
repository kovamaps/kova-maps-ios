import CoreLocation
import XCTest
@testable import Waypoint

/// The app ships only the core indoor cells; the rest are on R2, and empty cells are an index.
final class IndoorCellBundleTests: XCTestCase {
    private var cacheFolder: URL!
    private var savedDeadline = IndoorMapService.publishedDeadline
    private var savedHedge = IndoorMapService.pagesHedgeDelay

    override func setUp() {
        cacheFolder = FileManager.default.temporaryDirectory.appendingPathComponent("IndoorCellBundleTests-\(UUID().uuidString)")
        IndoorMapService.cacheDirectoryOverride = cacheFolder
        IndoorMapService.usesManifest = false
        CDNStub.reset()
    }

    /// Every service a test makes: torn down (cell jobs and the manifest fetch cancelled and
    /// awaited) before the next test, so nothing left running reaches its stub.
    private var services: [IndoorMapService] = []

    private func makeService() -> IndoorMapService {
        let service = IndoorMapService(session: CDNStub.session())
        services.append(service)
        return service
    }

    override func tearDown() async throws {
        for service in services { await service.shutdown() }
        services = []
        CDNStub.openAll()
        IndoorMapService.cacheDirectoryOverride = nil
        IndoorMapService.bundledFromAppOnly = false
        IndoorMapService.publishedDeadline = savedDeadline
        IndoorMapService.pagesHedgeDelay = savedHedge
        IndoorMapService.usesManifest = false
        IndoorMapService.emptyIndexOverride = nil
        IndoorMapService.now = Date.init
        IndoorMapService.abandonGrace = 1
        try? FileManager.default.removeItem(at: cacheFolder)
    }

    func testCoreCellsShipInTheApp() {
        // JFK Terminal 4 is in the New York core.
        XCTAssertNotNil(Bundle.main.url(forResource: "indoor_6774_-12297", withExtension: "json"))
        // Seattle isn't: the app doesn't carry it, the test bundle does.
        XCTAssertNil(Bundle.main.url(forResource: "indoor_7907_-20384", withExtension: "json"))
        XCTAssertNotNil(IndoorMapService.bundledURL(for: .init(row: 7907, column: -20384)))
        // As on a phone: only the app's own bundle.
        IndoorMapService.bundledFromAppOnly = true
        XCTAssertNil(IndoorMapService.bundledURL(for: .init(row: 7907, column: -20384)))
        XCTAssertNotNil(IndoorMapService.bundledURL(for: .init(row: 6774, column: -12297)))
    }

    private func indexedEmptyCell() throws -> IndoorMapService.Cell {
        // As on a phone: the test bundle carries every cell, empty ones too.
        IndoorMapService.bundledFromAppOnly = true
        XCTAssertGreaterThan(IndoorMapService.emptyCells.count, 100)
        let key = try XCTUnwrap(IndoorMapService.emptyCells.sorted().first)
        XCTAssertNil(Bundle.main.url(forResource: "indoor_\(key)", withExtension: "json"), "empty cells aren't shipped as files")
        // Due now: the bundled index's build date is today's.
        IndoorMapService.emptyIndexOverride = .init(Array(IndoorMapService.emptyCells), built: nil)
        let parts = key.split(separator: "_").compactMap { Int($0) }
        return IndoorMapService.Cell(row: parts[0], column: parts[1])
    }

    func testIndexedEmptyCellIsAnsweredWithoutAsking() throws {
        let stored = try XCTUnwrap(IndoorMapService.stored(try indexedEmptyCell()))
        XCTAssertTrue(stored.features.isEmpty)
        XCTAssertTrue(stored.answersLandside, "complete: not upgraded from Overpass")
        XCTAssertTrue(stored.fromIndex)
    }

    /// The index answers at once; R2 is then asked, and a venue mapped since the build shows.
    func testIndexedEmptyCellPicksUpNewDataFromR2() async throws {
        let cell = try indexedEmptyCell()
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com"
                ? .init(body: #"{"landside":true,"elements":[{"type":"node","id":9,"lat":0,"lon":0,"tags":{"shop":"gift","name":"New","level":"1"}}]}"#)
                : .init(status: 500)
        }
        let service = makeService()
        await service.loadStoredOnly(cell)
        let drawnEmpty = await service.cachedFeatures(in: [cell])
        XCTAssertTrue(drawnEmpty.isEmpty, "the index is drawn straight away")
        let due = await service.hasLoaded(cell)
        XCTAssertFalse(due, "but its R2 check is due")
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        let features = await service.cachedFeatures(in: [cell])
        XCTAssertEqual(features.map(\.id), [9])
        XCTAssertFalse(CDNStub.hosts.contains { $0.contains("overpass") })
        XCTAssertEqual(IndoorMapService.stored(cell)?.features.count, 1, "saved for next launch")
    }

    /// A 404 on both CDNs confirms the index (R2 lacks it, so the nightly Pages build is asked
    /// too); it isn't asked again until the recheck interval has passed, and Overpass never is.
    func testConfirmedEmptyCellIsNotAskedAgain() async throws {
        let cell = try indexedEmptyCell()
        CDNStub.respond = { _ in .init(status: 404) }
        let service = makeService()
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        XCTAssertEqual(CDNStub.hosts, ["tiles.kovamaps.com", "kovamaps.com"], "R2's 404, then Pages', and no Overpass")
        XCTAssertFalse(IndoorMapService.emptyCellCheckIsDue(cell))
        let relaunched = makeService()
        await relaunched.loadStoredOnly(cell)
        let ready = await relaunched.hasLoaded(cell, includesLandside: true)
        XCTAssertTrue(ready)
        XCTAssertEqual(CDNStub.hosts.count, 2)
    }

    /// R2 hangs: Pages is asked after the hedge delay and drawn at once, but only provisionally —
    /// saved stale, so it's fetched again rather than kept as the final copy.
    func testSlowR2DrawsPagesProvisionally() async {
        IndoorMapService.pagesHedgeDelay = 0.1
        IndoorMapService.publishedDeadline = 2
        CDNStub.respond = { request in
            switch request.url?.host {
            case "tiles.kovamaps.com": .init(status: 200, body: #"{"elements":[]}"#, delay: 30)
            case "kovamaps.com": .init(body: Self.body(id: 3, landside: true))
            default: .init(status: 500)
            }
        }
        let service = makeService()
        let cell = IndoorMapService.Cell(row: 3, column: 3)
        let load = Task { await service.load(cell, includesLandside: true) }
        let drawn = await Self.poll { await service.cachedFeatures(in: [cell]).map(\.id) == [3] }
        XCTAssertTrue(drawn, "the Pages copy is drawn while R2 is still asked")
        let loaded = await load.value
        XCTAssertTrue(loaded)
        XCTAssertFalse(CDNStub.hosts.contains { $0.contains("overpass") })
        let saved = IndoorMapService.stored(cell)
        XCTAssertEqual(saved?.features.map(\.id), [3], "kept for offline")
        XCTAssertLessThan(saved?.expires ?? .distantFuture, Date(), "but saved stale: the next launch asks again")
        let cancelled = await Self.poll { CDNStub.cancelledHosts.contains("tiles.kovamaps.com") }
        XCTAssertTrue(cancelled, "R2 cancelled at the deadline")
    }

    /// Both CDNs answer; R2's answer replaces the Pages copy in memory and on disk, and a relaunch
    /// draws exactly what was on screen.
    func testR2ReplacesThePagesCopyEverywhere() async {
        IndoorMapService.pagesHedgeDelay = 0
        IndoorMapService.publishedDeadline = 5
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 7, landside: true), delay: 0.3)
                : .init(body: Self.body(id: 3, landside: false))
        }
        let service = makeService()
        let cell = IndoorMapService.Cell(row: 6, column: 6)
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        let features = await service.cachedFeatures(in: [cell])
        XCTAssertEqual(features.map(\.id), [7])
        XCTAssertEqual(CDNStub.hosts.filter { $0 == "kovamaps.com" }.count, 1)
        let relaunched = makeService()
        await relaunched.loadStoredOnly(cell)
        let again = await relaunched.cachedFeatures(in: [cell])
        XCTAssertEqual(again.map(\.id), [7])
        let ready = await relaunched.hasLoaded(cell, includesLandside: true)
        XCTAssertTrue(ready, "R2's copy is final")
    }

    /// Both answer at the same moment: one winner, committed once, the same in memory and on disk.
    func testTwoCDNSuccessesAtOnceCommitOneWinner() async {
        IndoorMapService.pagesHedgeDelay = 0
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 7, landside: true), delay: 0.2)
                : .init(body: Self.body(id: 3, landside: false), delay: 0.2)
        }
        let service = makeService()
        let cell = IndoorMapService.Cell(row: 8, column: 8)
        // The camera's load first: begun by the neighbours', it would take Pages' copy and not wait.
        async let first = service.load(cell)
        let asked = await Self.poll { !CDNStub.hosts.isEmpty }
        XCTAssertTrue(asked)
        async let second: Void = service.loadNeighboursFromCDN([cell])
        _ = await (first, second)
        let drawn = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(drawn, [7], "R2 wins over Pages")
        XCTAssertEqual(CDNStub.hosts.filter { $0 == "tiles.kovamaps.com" }.count, 1, "one operation for the cell")
        XCTAssertEqual(IndoorMapService.stored(cell)?.features.map(\.id), drawn, "disk matches memory")
    }

    /// A response that keeps trickling bytes is cut off at the deadline, not left to run.
    func testTricklingResponseIsCutOffAtTheDeadline() async {
        IndoorMapService.publishedDeadline = 0.8
        CDNStub.respond = { _ in .init(trickle: true) }
        let service = makeService()
        let start = ContinuousClock.now
        let result = await service.fetchPublished(.init(row: 9, column: 9), r2Only: true)
        guard case .failed = result else { return XCTFail("\(result)") }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2.5))
        let cancelled = await Self.poll { CDNStub.cancelledHosts.contains("tiles.kovamaps.com") }
        XCTAssertTrue(cancelled)
    }

    /// R2's 404 after Pages was asked: R2 doesn't carry the cell, so Pages' answer, still on its
    /// way, is final (the nightly job builds venues R2 lacks).
    func testR2NotFoundAfterTheHedgeMakesThePagesCopyFinal() async {
        IndoorMapService.pagesHedgeDelay = 0.05
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(status: 404, delay: 0.2)
                : .init(body: Self.body(id: 3, landside: true), delay: 0.6)
        }
        let service = makeService()
        let result = await service.fetchPublished(.init(row: 10, column: 10))
        guard case .hit(let copy) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(copy.features.map(\.id), [3])
        XCTAssertFalse(copy.provisional, "not a stand-in: R2 has nothing better")
        XCTAssertTrue(CDNStub.cancelledHosts.isEmpty)
    }

    /// Both CDNs fail fast: the answer comes back at once, without waiting out the hedge timer.
    func testBothCDNsFailingFastReturnsAtOnce() async {
        IndoorMapService.pagesHedgeDelay = 3
        CDNStub.respond = { _ in .init(status: 503) }
        let service = makeService()
        let start = ContinuousClock.now
        let result = await service.fetchPublished(.init(row: 11, column: 11))
        guard case .failed = result else { return XCTFail("\(result)") }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertEqual(Set(CDNStub.hosts), ["tiles.kovamaps.com", "kovamaps.com"])
    }

    /// R2 times out and Pages fails: Overpass answers, within one shared deadline.
    func testBothCDNsFailingFallsBackToOverpass() async {
        IndoorMapService.pagesHedgeDelay = 0.2
        IndoorMapService.publishedDeadline = 1
        CDNStub.respond = { request in
            switch request.url?.host {
            case "tiles.kovamaps.com": .init(body: #"{"elements":[]}"#, delay: 10)
            case "kovamaps.com": .init(status: 503)
            default: .init(body: #"{"elements":[{"type":"node","id":4,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
            }
        }
        let service = makeService()
        let cell = IndoorMapService.Cell(row: 4, column: 4)
        let start = Date()
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        let features = await service.cachedFeatures(in: [cell])
        XCTAssertEqual(features.map(\.id), [4])
        XCTAssertEqual(CDNStub.hosts.first, "tiles.kovamaps.com")
        XCTAssertTrue(CDNStub.hosts.contains("kovamaps.com"))
        XCTAssertTrue(CDNStub.hosts.contains { $0.contains("overpass") })
    }

    /// An R2 404 asks Pages; a 404 there too means no copy anywhere, and Overpass is asked.
    func testR2AndPagesNotFoundFallsBackToOverpass() async {
        CDNStub.respond = { request in
            request.url?.host?.hasSuffix("kovamaps.com") == true ? .init(status: 404)
                : .init(body: #"{"elements":[{"type":"node","id":5,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
        }
        let service = makeService()
        let cell = IndoorMapService.Cell(row: 5, column: 5)
        let loaded = await service.load(cell)
        XCTAssertTrue(loaded)
        XCTAssertEqual(Array(CDNStub.hosts.prefix(2)), ["tiles.kovamaps.com", "kovamaps.com"])
        XCTAssertTrue(CDNStub.hosts.contains { $0.contains("overpass") })
        let fresh = await service.hasLoaded(cell)
        XCTAssertTrue(fresh)
    }

    /// Cold cache, production layout (only the core bundled): Seattle's venue spans its nine cells.
    /// The centre is stalled; the neighbours come in from R2 without waiting for it, at most three
    /// requests at a time, and Overpass is never asked for them.
    func testColdCacheNeighboursLoadWhileTheCentreIsStalled() async throws {
        IndoorMapService.bundledFromAppOnly = true
        IndoorMapService.publishedDeadline = 30
        let centre = IndoorMapService.Cell(row: 7907, column: -20384)
        let neighbours = IndoorMapService.neighbours(of: centre)
        let centreName = "indoor_\(centre.row)_\(centre.column)"
        let testBundle = Bundle(for: Self.self)
        CDNStub.respond = { request in
            guard let name = request.url?.deletingPathExtension().lastPathComponent else { return .init(status: 404) }
            if name == centreName { return .init(trickle: true, counted: false) }
            guard request.url?.host == "tiles.kovamaps.com",
                  let url = testBundle.url(forResource: name, withExtension: "json"),
                  let body = try? String(contentsOf: url, encoding: .utf8) else { return .init(status: 404) }
            return .init(body: body, delay: 0.05)
        }
        var expected = 0
        for cell in neighbours {
            XCTAssertNil(IndoorMapService.stored(cell), "nothing on hand")
            let url = try XCTUnwrap(testBundle.url(forResource: "indoor_\(cell.row)_\(cell.column)", withExtension: "json"))
            expected += try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).features.count
        }
        let service = makeService()
        let centreLoad = Task { await service.load(centre) }
        await service.loadNeighboursFromCDN(neighbours)
        let features = await service.cachedFeatures(in: neighbours)
        XCTAssertGreaterThan(expected, 0)
        XCTAssertEqual(features.count, expected, "every neighbour is drawn")
        let centreDone = await service.hasLoaded(centre)
        XCTAssertFalse(centreDone, "while the centre is still stalled")
        XCTAssertFalse(CDNStub.hosts.contains { $0.contains("overpass") })
        XCTAssertLessThanOrEqual(CDNStub.maxConcurrent, 3, "three neighbour requests at a time")
        centreLoad.cancel()
        _ = await centreLoad.value
    }

    /// The same through the view model: a ready neighbour is on screen while the centre stalls.
    @MainActor
    func testReadyNeighbourIsDrawnWhileTheCentreStalls() async throws {
        IndoorMapService.bundledFromAppOnly = true
        IndoorMapService.publishedDeadline = 30
        let centre = IndoorMapService.Cell(row: 7907, column: -20384)
        let centreName = "indoor_\(centre.row)_\(centre.column)"
        let testBundle = Bundle(for: Self.self)
        CDNStub.respond = { request in
            guard let name = request.url?.deletingPathExtension().lastPathComponent else { return .init(status: 404) }
            if name == centreName || request.url?.host?.contains("overpass") == true { return .init(trickle: true) }
            guard request.url?.host == "tiles.kovamaps.com",
                  let url = testBundle.url(forResource: name, withExtension: "json"),
                  let body = try? String(contentsOf: url, encoding: .utf8) else { return .init(status: 404) }
            return .init(body: body)
        }
        let service = makeService()
        let model = IndoorViewModel(service: service)
        // Seattle–Tacoma's terminal, in the centre cell's neighbourhood.
        let center = CLLocationCoordinate2D(latitude: (Double(centre.row) + 0.5) * IndoorMapService.cellSize,
                                            longitude: (Double(centre.column) + 0.5) * IndoorMapService.cellSize)
        model.cameraChanged(center: center, distance: 600)
        let drawn = await Self.poll(timeout: 8) { await MainActor.run { !model.features.isEmpty } }
        XCTAssertTrue(drawn, "a neighbour's plan shows while the centre is stalled")
        model.cameraChanged(center: center, distance: 50_000)
    }

    // MARK: Empty-cell index

    private func injectIndex(_ names: [String], built: Date? = nil) {
        IndoorMapService.bundledFromAppOnly = true
        IndoorMapService.emptyIndexOverride = .init(names, built: built)
    }

    private func setCheck(_ cell: IndoorMapService.Cell, daysAgo: Double) throws {
        IndoorMapService.markEmptyCellChecked(cell)
        let url = try XCTUnwrap(IndoorMapService.emptyCellCheckURL(for: cell))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)], ofItemAtPath: url.path)
    }

    /// A check older than 30 days is due again; a fresh one isn't, until the session outlives it.
    func testExpiredCheckMarkerAsksR2AgainAndIsReevaluatedOnRevisit() async throws {
        let stale = IndoorMapService.Cell(row: 20, column: 20), fresh = IndoorMapService.Cell(row: 21, column: 21)
        injectIndex(["20_20", "21_21"])
        try setCheck(stale, daysAgo: 31)
        try setCheck(fresh, daysAgo: 1)
        CDNStub.respond = { _ in .init(status: 404) }
        let service = makeService()
        _ = await service.load(stale)
        _ = await service.load(fresh)
        XCTAssertEqual(CDNStub.hosts, ["tiles.kovamaps.com", "kovamaps.com"], "only the expired one is asked (R2, then Pages)")
        let start = Date()
        IndoorMapService.now = { start.addingTimeInterval(31 * 86_400) }
        let due = await service.hasLoaded(fresh)
        XCTAssertFalse(due, "a month later in the same session, the revisit finds it due")
        _ = await service.load(fresh)
        XCTAssertEqual(CDNStub.hosts.count, 4)
    }

    /// A fresh install doesn't ask about every indexed cell: the 30 days run from the index's build.
    func testFirstCheckWaitsForTheIndexBuildDate() async {
        injectIndex(["22_22"], built: Date().addingTimeInterval(-86_400))
        let service = makeService()
        let loaded = await service.load(.init(row: 22, column: 22), includesLandside: true)
        XCTAssertTrue(loaded)
        XCTAssertTrue(CDNStub.hosts.isEmpty)
    }

    /// The check goes to R2 only: an old empty Pages copy says nothing, and R2 failing keeps it due.
    func testRecheckAsksR2OnlyAndStaysDueAfterAFailure() async {
        IndoorMapService.pagesHedgeDelay = 0
        injectIndex(["23_23"])
        let cell = IndoorMapService.Cell(row: 23, column: 23)
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(status: 503) : .init(body: #"{"landside":true,"elements":[]}"#)
        }
        let service = makeService()
        _ = await service.load(cell)
        XCTAssertEqual(CDNStub.hosts, ["tiles.kovamaps.com"])
        XCTAssertTrue(IndoorMapService.emptyCellCheckIsDue(cell), "a failure isn't a check")
        let start = Date()
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.retryDelay + 1) }
        let due = await service.hasLoaded(cell)
        XCTAssertFalse(due, "asked again after the retry delay")
    }

    /// A recheck cancelled part-way (the camera moved on) doesn't use up the check.
    func testCancelledRecheckStaysDue() async throws {
        injectIndex(["24_24"])
        let cell = IndoorMapService.Cell(row: 24, column: 24)
        CDNStub.respond = { _ in .init(status: 404, delay: 5) }
        let service = makeService()
        let neighbours = Task { await service.loadNeighboursFromCDN([cell]) }
        _ = await Self.poll { !CDNStub.hosts.isEmpty }
        neighbours.cancel()
        await neighbours.value
        XCTAssertTrue(IndoorMapService.emptyCellCheckIsDue(cell))
        let due = await service.hasLoaded(cell)
        XCTAssertFalse(due, "still due this session")
        let cancelled = await Self.poll { CDNStub.cancelledHosts.contains("tiles.kovamaps.com") }
        XCTAssertTrue(cancelled, "nothing waits: the request is cancelled")
    }

    /// An indoor-only ("/i") empty cell at an airport still asks Overpass for its surroundings, and
    /// an indoor-only R2 copy replacing it doesn't count as complete either.
    func testIndoorOnlyIndexedCellStillGetsItsLandsideUpgrade() async throws {
        injectIndex(["25_25/i"])
        let cell = IndoorMapService.Cell(row: 25, column: 25)
        CDNStub.respond = { request in
            switch request.url?.host {
            case "tiles.kovamaps.com": .init(body: Self.body(id: 1, landside: false))
            case "kovamaps.com": .init(status: 503)
            default: .init(body: #"{"elements":[{"type":"node","id":2,"lat":0,"lon":0,"tags":{"amenity":"parking","name":"Garage"}}]}"#)
            }
        }
        let service = makeService()
        await service.loadStoredOnly(cell)
        let complete = await service.hasLoaded(cell, includesLandside: true)
        XCTAssertFalse(complete)
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        XCTAssertTrue(CDNStub.hosts.contains { $0.contains("overpass") }, "the upgrade asked Overpass")
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(Set(ids), [1, 2], "R2's plan and Overpass's surroundings, merged")
        // Not due: indoor-only, with the check fresh.
        try setCheck(IndoorMapService.Cell(row: 26, column: 26), daysAgo: 1)
        injectIndex(["26_26/i"])
        CDNStub.reset()
        CDNStub.respond = { _ in .init(body: #"{"elements":[]}"#) }
        let other = IndoorMapService.Cell(row: 26, column: 26)
        let ready = await service.load(other, includesLandside: true)
        XCTAssertTrue(ready)
        XCTAssertTrue(CDNStub.hosts.allSatisfy { $0.contains("overpass") } && !CDNStub.hosts.isEmpty,
                      "straight to Overpass for the surroundings")
    }

    // MARK: Neighbours

    /// A neighbour neither CDN has isn't asked again for a while; one that got 5xx is, once its
    /// back-off has passed (not on the very next pan). The two load together, and R2's 404 for one
    /// lands before or after the other's 503: either way R2 counts as slow afterwards (the 404 was
    /// under way when the 503 came), so the retry asks Pages alone.
    func testNeighbourMissesAreRememberedAndFailuresRetried() async {
        for notFoundLandsLast in [true, false] {
            CDNStub.reset()
            IndoorMapService.now = Date.init
            let row = notFoundLandsLast ? 30 : 32
            let missing = IndoorMapService.Cell(row: row, column: 30), broken = IndoorMapService.Cell(row: row + 1, column: 31)
            CDNStub.respond = { request in
                request.url?.lastPathComponent == "indoor_\(row)_30.json"
                    ? .init(status: 404, delay: notFoundLandsLast ? 0.3 : 0)
                    : .init(status: 503, delay: notFoundLandsLast ? 0 : 0.3)
            }
            let service = makeService()
            await service.loadNeighboursFromCDN([missing, broken])
            let first = CDNStub.hosts.count
            XCTAssertEqual(first, 4, "R2 and Pages for each")
            await service.loadNeighboursFromCDN([missing, broken])
            XCTAssertEqual(CDNStub.hosts.count, first, "the failed one backs off")
            let start = Date()
            IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.backoff(1) + 1) }
            await service.loadNeighboursFromCDN([missing, broken])
            XCTAssertEqual(CDNStub.hosts.count, first + 1,
                           "404 last: \(notFoundLandsLast). Then only the failed one, from Pages alone while R2 is slow")
            let missingDrawn = await service.cachedFeatures(in: [missing, broken])
            XCTAssertTrue(missingDrawn.isEmpty)
        }
    }

    /// A 404 asked after R2 was marked slow is news: R2 answers again, so the next neighbour asks it.
    /// (A neighbour asks Pages alone while R2 is slow, so the 404 comes from the camera's own cell.)
    func testLaterNotFoundClearsTheSlowMark() async {
        let broken = IndoorMapService.Cell(row: 34, column: 34), missing = IndoorMapService.Cell(row: 35, column: 35)
        let fresh = IndoorMapService.Cell(row: 36, column: 36)
        CDNStub.respond = { request in
            request.url?.lastPathComponent == "indoor_34_34.json" ? .init(status: 503) : .init(status: 404)
        }
        let service = makeService()
        await service.loadNeighboursFromCDN([broken])
        _ = await service.fetchPublished(missing)
        CDNStub.reset()
        CDNStub.respond = { _ in .init(body: Self.body(id: 1, landside: true)) }
        await service.loadNeighboursFromCDN([fresh])
        XCTAssertEqual(CDNStub.hosts, ["tiles.kovamaps.com"], "R2 is asked first again, not Pages alone")
    }

    /// With R2's list on hand, R2 is never asked about a cell missing from it (Pages is: the nightly
    /// job builds venues R2 lacks), and an empty one isn't fetched as a neighbour.
    func testManifestSkipsCellsR2DoesNotCarry() async {
        IndoorMapService.usesManifest = true
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"cells":{"40_40":true,"41_41":false}}"#) }
            return .init(body: Self.body(id: 4, landside: true))
        }
        let service = makeService()
        await service.manifestSettled()
        CDNStub.reset()
        CDNStub.respond = { _ in .init(body: Self.body(id: 4, landside: true)) }
        await service.loadNeighboursFromCDN([.init(row: 40, column: 40), .init(row: 41, column: 41), .init(row: 42, column: 42)])
        XCTAssertEqual(CDNStub.hosts.sorted(), ["kovamaps.com", "tiles.kovamaps.com"],
                       "R2 for the listed, non-empty cell; Pages only for the unlisted one")
        let fromPages = await service.cachedFeatures(in: [.init(row: 42, column: 42)]).map(\.id)
        XCTAssertEqual(fromPages, [4])
        let relaunched = makeService()
        await relaunched.manifestSettled()
        XCTAssertEqual(CDNStub.hosts.count, 2, "the saved list is used for a day")
    }

    // MARK: Round 3

    /// R2's 404 comes while the Pages copy is on screen: R2 doesn't carry the cell, so the copy is
    /// final (saved fresh), and Overpass is never asked. Until then nobody is told the cell is
    /// loaded. Ordered by gates, not timers.
    func testPagesCopyOnScreenBecomesFinalWhenR2Says404() async {
        IndoorMapService.pagesHedgeDelay = 0
        IndoorMapService.publishedDeadline = 30
        CDNStub.respond = { request in
            switch request.url?.host {
            case "tiles.kovamaps.com": .init(status: 404, gate: "r2")
            case "kovamaps.com": .init(body: Self.body(id: 3, landside: false))
            default: .init(body: Self.body(id: 9, landside: false), gate: "overpass")
            }
        }
        let service = makeService()
        let cell = IndoorMapService.Cell(row: 50, column: 50)
        let load = Task { await service.load(cell) }
        let shown = await Self.poll { await service.cachedFeatures(in: [cell]).map(\.id) == [3] }
        XCTAssertTrue(shown, "Pages on screen")
        let loaded = await service.hasLoaded(cell)
        XCTAssertFalse(loaded, "provisional: a caller joins the operation instead")
        CDNStub.open("r2")
        let done = await load.value
        XCTAssertTrue(done)
        let final = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(final, [3])
        XCTAssertFalse(CDNStub.hosts.contains { $0.contains("overpass") })
        let saved = IndoorMapService.stored(cell)
        XCTAssertGreaterThan(saved?.expires ?? .distantPast, Date(), "saved fresh")
        XCTAssertEqual(saved?.provisional, false)
    }

    /// A fast neighbour queued behind three stalled ones still gets its whole budget once it has a slot.
    func testFastNeighbourQueuedBehindThreeStalledRequests() async {
        IndoorMapService.publishedDeadline = 1
        IndoorMapService.pagesHedgeDelay = 30
        let fast = IndoorMapService.Cell(row: 60, column: 63)
        CDNStub.respond = { request in
            request.url?.lastPathComponent == "indoor_60_63.json"
                ? .init(body: Self.body(id: 5, landside: true), delay: 0.5) : .init(trickle: true)
        }
        let service = makeService()
        let stalled = (60...62).map { IndoorMapService.Cell(row: 60, column: $0) }
        await service.loadNeighboursFromCDN(stalled + [fast])
        let ids = await service.cachedFeatures(in: [fast]).map(\.id)
        XCTAssertEqual(ids, [5], "its 1 s budget started when it got a slot, not while queued")
    }

    /// The manifest has expired and its refresh fails: its "not on R2" is no longer believed, and it
    /// never confirms an indexed cell empty for another 30 days.
    func testExpiredManifestWhoseRefreshFailsIsNotTrusted() async throws {
        IndoorMapService.usesManifest = true
        injectIndex(["71_71"])
        let url = try XCTUnwrap(IndoorMapService.manifestFileURL())
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"cells":{"71_71":false}}"#.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: url.path)
        CDNStub.respond = { request in
            switch request.url?.lastPathComponent {
            case "index.json": .init(status: 503)
            case "indoor_70_70.json": .init(body: Self.body(id: 4, landside: true))
            default: .init(status: 404)
            }
        }
        let service = makeService()
        await service.manifestSettled()
        await service.loadNeighboursFromCDN([.init(row: 70, column: 70)])
        let ids = await service.cachedFeatures(in: [.init(row: 70, column: 70)]).map(\.id)
        XCTAssertEqual(ids, [4], "absent from the old list, asked all the same")
        _ = await service.load(.init(row: 71, column: 71))
        XCTAssertTrue(CDNStub.hosts.filter { $0 == "tiles.kovamaps.com" }.count >= 3, "the index cell was asked on R2 too")
        XCTAssertFalse(IndoorMapService.emptyCellCheckIsDue(.init(row: 71, column: 71)), "R2's own 404 confirmed it")
    }

    /// A manifest of another version is ignored rather than read as "nothing is on R2".
    func testManifestOfAnotherVersionIsIgnored() async {
        IndoorMapService.usesManifest = true
        CDNStub.respond = { request in
            request.url?.lastPathComponent == "index.json" ? .init(body: #"{"version":2,"cells":{}}"#)
                : .init(body: Self.body(id: 4, landside: true))
        }
        let service = makeService()
        await service.manifestSettled()
        await service.loadNeighboursFromCDN([.init(row: 72, column: 72)])
        let ids = await service.cachedFeatures(in: [.init(row: 72, column: 72)]).map(\.id)
        XCTAssertEqual(ids, [4])
    }

    /// A refreshed manifest that now lists a cell it had said wasn't there: the map is told to retry.
    func testManifestChangeRetriesTheCellsItSkipped() async throws {
        IndoorMapService.usesManifest = true
        let url = try XCTUnwrap(IndoorMapService.manifestFileURL())
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"cells":{}}"#.utf8).write(to: url)
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"cells":{"73_73":true}}"#) }
            return request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 4, landside: true)) : .init(status: 404)
        }
        let service = makeService()
        let cell = IndoorMapService.Cell(row: 73, column: 73)
        await service.loadNeighboursFromCDN([cell])
        XCTAssertFalse(CDNStub.hosts.contains("tiles.kovamaps.com"), "the saved list says R2 hasn't got it")
        let retried = Retried()
        await service.onRetry { cells in retried.add(cells) }
        IndoorMapService.now = { Date().addingTimeInterval(2 * 86_400) }
        await service.manifestSettled()
        XCTAssertEqual(retried.cells, [cell])
        await service.loadNeighboursFromCDN([cell])
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [4])
    }

    /// One snapshot per cell: a newer indoor-only copy is what a relaunch reads, even with an older
    /// `_L` file from an earlier build lying next to it.
    func testRelaunchWithBothFilesPresentReadsTheNewerSnapshot() async throws {
        let cell = IndoorMapService.Cell(row: 80, column: 80)
        let legacy = try XCTUnwrap(IndoorMapService.cacheURL(for: cell, answersLandside: true))
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(Self.body(id: 1, landside: true).utf8).write(to: legacy)
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 2, landside: true)) : .init(status: 503)
        }
        let service = makeService()
        _ = await service.load(cell, includesLandside: true)
        // A fortnight on, R2's newer copy is indoor-only.
        let later = Date().addingTimeInterval(15 * 86_400)
        IndoorMapService.now = { later }
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 3, landside: false)) : .init(status: 503)
        }
        _ = await service.load(cell)
        let drawn = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(drawn, [3])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "the old _L file goes once a snapshot is saved")
        let relaunched = makeService()
        await relaunched.loadStoredOnly(cell)
        let again = await relaunched.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(again, [3], "the newer copy, not the older landside one")
        let complete = await relaunched.hasLoaded(cell, includesLandside: true)
        XCTAssertFalse(complete, "and it is known to be indoor-only")
    }

    /// A stale copy whose R2 cell is gone stays drawn, and isn't asked about again during the cooldown.
    func testStaleNeighbourAfterA404StaysDrawnAndCoolsDown() async {
        let cell = IndoorMapService.Cell(row: 81, column: 81)
        CDNStub.respond = { _ in .init(body: Self.body(id: 6, landside: true)) }
        let service = makeService()
        await service.loadNeighboursFromCDN([cell])
        IndoorMapService.now = { Date().addingTimeInterval(15 * 86_400) }
        CDNStub.reset()
        CDNStub.respond = { _ in .init(status: 404) }
        await service.loadNeighboursFromCDN([cell])
        await service.loadNeighboursFromCDN([cell])
        XCTAssertEqual(CDNStub.hosts, ["tiles.kovamaps.com", "kovamaps.com"], "each CDN asked once")
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [6], "the stale plan stays")
    }

    /// Offline with a stale copy: each refresh is one bounded round of requests, the copy stays on
    /// screen, and a second failure more than 60 s later is the same again, not a loop.
    func testStaleCopyOfflineFailsBoundedlyTwice() async {
        let cell = IndoorMapService.Cell(row: 90, column: 90)
        CDNStub.respond = { _ in .init(body: Self.body(id: 6, landside: true)) }
        let service = makeService()
        _ = await service.load(cell)
        let start = Date()
        IndoorMapService.now = { start.addingTimeInterval(15 * 86_400) }
        CDNStub.reset()   // everything fails now
        let first = await service.load(cell)
        XCTAssertTrue(first, "the stale copy answers meanwhile")
        let oneRound = CDNStub.hosts.count
        XCTAssertLessThanOrEqual(oneRound, 6, "R2, Pages and the Overpass servers once each")
        let again = await service.load(cell)
        XCTAssertTrue(again)
        XCTAssertEqual(CDNStub.hosts.count, oneRound, "within the retry delay nothing is asked")
        IndoorMapService.now = { start.addingTimeInterval(15 * 86_400 + IndoorMapService.retryDelay + 1) }
        let second = await service.load(cell)
        XCTAssertTrue(second)
        XCTAssertEqual(CDNStub.hosts.count, oneRound * 2, "the second failure is one more round")
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [6], "still drawn")
    }

    /// A snapshot saved by another build is drawn but stale (its query may predate this build's).
    func testSnapshotFromAnotherBuildIsStale() throws {
        let cell = IndoorMapService.Cell(row: 91, column: 91)
        let url = try XCTUnwrap(IndoorMapService.snapshotURL(for: cell))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let future = Date().addingTimeInterval(86_400).timeIntervalSince1970
        try Data((#"{"v":1,"landside":true,"expires":\#(future),"build":"another"}"# + "\n" + Self.body(id: 2, landside: true)).utf8)
            .write(to: url)
        let stored = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertEqual(stored.features.map(\.id), [2], "kept for offline")
        XCTAssertLessThan(stored.expires ?? .distantFuture, Date(), "but stale")
    }

    /// Two neighbour loads at once (a pan mid-load) still share the service's three slots.
    func testOverlappingNeighbourLoadsShareThreeSlots() async {
        CDNStub.respond = { _ in .init(body: Self.body(id: 1, landside: true), delay: 0.2) }
        let service = makeService()
        let a = (0..<4).map { IndoorMapService.Cell(row: 100, column: $0) }
        let b = (0..<4).map { IndoorMapService.Cell(row: 101, column: $0) }
        async let first: Void = service.loadNeighboursFromCDN(a)
        async let second: Void = service.loadNeighboursFromCDN(b)
        _ = await (first, second)
        XCTAssertLessThanOrEqual(CDNStub.maxConcurrent, 3)
        let drawn = await service.cachedFeatures(in: a + b).count
        XCTAssertEqual(drawn, 8)
    }

    /// Panning away mid-load cancels the neighbours nobody waits for, and the next load starts afresh.
    func testPanDuringANeighbourLoadCancelsIt() async {
        CDNStub.respond = { _ in .init(body: Self.body(id: 1, landside: true), delay: 5) }
        let service = makeService()
        let old = (0..<3).map { IndoorMapService.Cell(row: 110, column: $0) }
        let load = Task { await service.loadNeighboursFromCDN(old) }
        _ = await Self.poll { CDNStub.hosts.count == 3 }
        load.cancel()
        await load.value
        let cancelled = await Self.poll { CDNStub.cancelledHosts.count == 3 }
        XCTAssertTrue(cancelled, "the old neighbours' requests are cancelled")
        let oldDrawn = await service.cachedFeatures(in: old)
        XCTAssertTrue(oldDrawn.isEmpty)
        CDNStub.respond = { _ in .init(body: Self.body(id: 2, landside: true)) }
        await service.loadNeighboursFromCDN(old)
        let redrawn = await service.cachedFeatures(in: old).count
        XCTAssertEqual(redrawn, 3, "coming back loads them again")
    }

    // MARK: Round 4

    private typealias Cell = IndoorMapService.Cell

    private func writeManifest(_ json: String) throws {
        let url = try XCTUnwrap(IndoorMapService.manifestFileURL())
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }

    private func tilesCount() -> Int { CDNStub.hosts.filter { $0 == "tiles.kovamaps.com" }.count }

    /// Panned away while the camera's cell waited on R2 with a Pages stand-in drawn: the abandoned
    /// operation's late fallback doesn't land, so coming back asks R2 and draws its copy, rather
    /// than finding the stand-in saved over it and "loaded".
    func testAbandonedOperationNeverLandsOverItsReplacement() async {
        IndoorMapService.pagesHedgeDelay = 0
        IndoorMapService.publishedDeadline = 30
        IndoorMapService.abandonGrace = 0.1
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(trickle: true) : .init(body: Self.body(id: 1, landside: true))
        }
        let service = makeService()
        let cell = Cell(row: 140, column: 140)
        let first = Task { await service.load(cell) }
        let drawn = await Self.poll { await service.cachedFeatures(in: [cell]).map(\.id) == [1] }
        XCTAssertTrue(drawn, "the Pages stand-in is on screen")
        first.cancel()
        _ = await first.value
        let abandoned = await Self.poll { CDNStub.cancelledHosts.contains("tiles.kovamaps.com") }
        XCTAssertTrue(abandoned, "nobody waits: R2's request is cancelled after the grace")
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 2, landside: true)) : .init(status: 503)
        }
        let loaded = await service.load(cell)
        XCTAssertTrue(loaded)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [2], "R2's copy, not the abandoned stand-in")
        let saved = IndoorMapService.stored(cell)
        XCTAssertEqual(saved?.features.map(\.id), [2])
        XCTAssertEqual(saved?.provisional, false)
    }

    /// `shutdown` also stops work nobody waits for any more (still in its grace), and nothing
    /// starts afterwards.
    func testShutdownStopsWorkInItsGraceAndStartsNothingAfter() async {
        IndoorMapService.abandonGrace = 30
        CDNStub.respond = { _ in .init(trickle: true) }
        let service = makeService()
        let neighbours = Task { await service.loadNeighboursFromCDN([Cell(row: 150, column: 150)]) }
        _ = await Self.poll { !CDNStub.hosts.isEmpty }
        neighbours.cancel()
        await neighbours.value
        await service.shutdown()
        let cancelled = await Self.poll(timeout: 1) { CDNStub.cancelledHosts.contains("tiles.kovamaps.com") }
        XCTAssertTrue(cancelled)
        let count = CDNStub.hosts.count
        _ = await service.load(Cell(row: 151, column: 151))
        await service.loadNeighboursFromCDN([Cell(row: 152, column: 152)])
        XCTAssertEqual(CDNStub.hosts.count, count, "nothing starts after shutdown")
    }

    /// R2 hangs: a neighbour's Pages hedge runs in its own slot, the first neighbours find R2 slow
    /// and the rest ask Pages at once, so all eight are drawn in about one hedge delay, not six of
    /// eight left empty behind slots held for the full deadline.
    func testR2DownNeighboursComeFromPagesWithoutHoldingSlots() async {
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(trickle: true, counted: false)
                : .init(body: Self.body(id: 7, landside: true), delay: 0.05)
        }
        let service = makeService()
        let cells = IndoorMapService.neighbours(of: Cell(row: 160, column: 160))
        let start = ContinuousClock.now
        await service.loadNeighboursFromCDN(cells)
        let drawn = await service.cachedFeatures(in: cells).count
        XCTAssertEqual(drawn, 8, "every neighbour, from Pages")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(4))
        // R2 failing fast instead: the same, without waiting for the hedge.
        CDNStub.reset()
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(status: 503) : .init(body: Self.body(id: 7, landside: true), delay: 0.05)
        }
        let other = makeService()
        let more = IndoorMapService.neighbours(of: Cell(row: 165, column: 165))
        let again = ContinuousClock.now
        await other.loadNeighboursFromCDN(more)
        let drawnAgain = await other.cachedFeatures(in: more).count
        XCTAssertEqual(drawnAgain, 8)
        XCTAssertLessThan(ContinuousClock.now - again, .seconds(2))
        XCTAssertLessThanOrEqual(CDNStub.maxConcurrent, 3, "one slot per cell covers R2 and Pages")
    }

    /// A saved Pages stand-in keeps its origin across a relaunch: the airport upgrade of it is
    /// saved stale and provisional (R2 still owed), not fresh for 14 days.
    func testPagesStandInKeepsItsOriginAcrossARelaunch() async {
        IndoorMapService.pagesHedgeDelay = 0
        let cell = Cell(row: 175, column: 175)
        CDNStub.respond = { request in
            switch request.url?.host {
            case "tiles.kovamaps.com": .init(status: 503)
            case "kovamaps.com": .init(body: Self.body(id: 3, landside: false))
            default: .init(body: #"{"elements":[{"type":"node","id":2,"lat":0,"lon":0,"tags":{"amenity":"parking","name":"Garage"}}]}"#)
            }
        }
        _ = await makeService().load(cell)
        XCTAssertEqual(IndoorMapService.stored(cell)?.provisional, true, "saved as a stand-in")
        let relaunched = makeService()
        let loaded = await relaunched.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        let ids = await relaunched.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(Set(ids), [2, 3], "the surroundings added to the stand-in")
        let saved = IndoorMapService.stored(cell)
        XCTAssertLessThan(saved?.expires ?? .distantFuture, Date(), "still stale")
        XCTAssertEqual(saved?.provisional, true, "still owed R2's copy")
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.retryDelay + 1) }
        let third = makeService()
        await third.loadStoredOnly(cell)
        let done = await third.hasLoaded(cell)
        XCTAssertFalse(done, "the next launch asks R2 again")
    }

    /// Settling again in the same cell refreshes a neighbour gone stale even though the centre is current.
    @MainActor
    func testStaleNeighbourIsRefreshedWhileTheCentreIsCurrent() async {
        let centre = Cell(row: 170, column: 170), neighbour = Cell(row: 171, column: 170)
        func reply(neighbourID: Int) -> (URLRequest) -> CDNStub.Reply {
            { request in
                guard request.url?.host == "tiles.kovamaps.com" else { return .init(status: 404) }
                switch request.url?.lastPathComponent {
                case "indoor_170_170.json": return .init(body: Self.body(id: 1, landside: true))
                case "indoor_171_170.json": return .init(body: Self.body(id: neighbourID, landside: true))
                default: return .init(status: 404)
                }
            }
        }
        CDNStub.respond = reply(neighbourID: 5)
        let service = makeService()
        let t0 = Date()
        IndoorMapService.now = { t0 }
        _ = await service.load(neighbour)
        IndoorMapService.now = { t0.addingTimeInterval(10 * 86_400) }
        _ = await service.load(centre)
        let model = IndoorViewModel(service: service)
        let center = CLLocationCoordinate2D(latitude: 170.5 * IndoorMapService.cellSize, longitude: 170.5 * IndoorMapService.cellSize)
        model.cameraChanged(center: center, distance: 600)
        // The other seven neighbours: R2's 404 and then Pages'.
        let settled = await Self.poll { CDNStub.hosts.count >= 2 + 14 }
        XCTAssertTrue(settled)
        XCTAssertEqual(tilesCount(), 2 + 7, "the neighbour is current: not asked")
        CDNStub.respond = reply(neighbourID: 99)
        IndoorMapService.now = { t0.addingTimeInterval(15 * 86_400) }   // the neighbour is stale; the centre isn't
        model.cameraChanged(center: center, distance: 600)
        let refreshed = await Self.poll { await service.cachedFeatures(in: [neighbour]).map(\.id) == [99] }
        XCTAssertTrue(refreshed)
        model.cameraChanged(center: center, distance: 50_000)
    }

    /// Panning away while an airport's surroundings load isn't a failure: after two pans the cell
    /// still owes them, rather than being given up on for the session.
    func testCancelledAirportUpgradeIsNotAFailure() async {
        IndoorMapService.abandonGrace = 0.05
        let cell = Cell(row: 180, column: 180)
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 1, landside: false)) : .init(trickle: true)
        }
        let service = makeService()
        _ = await service.load(cell)
        for pan in 1...2 {
            let load = Task { await service.load(cell, includesLandside: true) }
            let asked = await Self.poll { CDNStub.hosts.filter { $0.contains("overpass") }.count == pan }
            XCTAssertTrue(asked)
            load.cancel()
            _ = await load.value
            let stopped = await Self.poll { CDNStub.cancelledHosts.filter { $0.contains("overpass") }.count == pan }
            XCTAssertTrue(stopped)
        }
        let complete = await service.hasLoaded(cell, includesLandside: true)
        XCTAssertFalse(complete, "two pans away are not two failures")
    }

    /// A cell that failed with nothing drawn isn't asked again until its back-off ends, however
    /// often the camera moves (a drag sends one every 0.3 s), and the back-off grows.
    func testFailedCellIsNotAskedAgainDuringItsBackoff() async {
        CDNStub.respond = { _ in .init(status: 503) }
        let service = makeService()
        let cell = Cell(row: 190, column: 190)
        let first = await service.load(cell)
        XCTAssertFalse(first)
        let oneRound = CDNStub.hosts.count
        for _ in 0..<10 {
            _ = await service.load(cell)
            await service.loadNeighboursFromCDN([cell])
        }
        XCTAssertEqual(CDNStub.hosts.count, oneRound, "nothing re-asked during the back-off")
        let start = Date()
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.backoff(1) + 0.5) }
        _ = await service.load(cell)
        XCTAssertGreaterThan(CDNStub.hosts.count, oneRound)
        let second = CDNStub.hosts.count
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.backoff(1) + 1 + IndoorMapService.backoff(1)) }
        _ = await service.load(cell)
        XCTAssertEqual(CDNStub.hosts.count, second, "the second back-off is longer")
    }

    /// A drag that keeps cancelling and restarting the camera's load rejoins the one download
    /// within the grace instead of starting another each time.
    func testDragRejoinsOneDownload() async {
        CDNStub.respond = { _ in .init(body: Self.body(id: 1, landside: true), gate: "cdn") }
        let service = makeService()
        let cell = Cell(row: 200, column: 200)
        for _ in 0..<5 {
            let pan = Task { await service.load(cell) }
            try? await Task.sleep(for: .milliseconds(50))
            pan.cancel()
            _ = await pan.value
        }
        CDNStub.open("cdn")
        let loaded = await service.load(cell)
        XCTAssertTrue(loaded)
        XCTAssertEqual(tilesCount(), 1, "one R2 request across the drag")
    }

    /// Panning onto a neighbour whose CDN download is under way joins it: no second download.
    func testPanningOntoALoadingNeighbourJoinsItsDownload() async {
        CDNStub.respond = { _ in .init(body: Self.body(id: 1, landside: true), gate: "cdn") }
        let service = makeService()
        let cell = Cell(row: 210, column: 210)
        let pan = Task { await service.loadNeighboursFromCDN([cell]) }
        _ = await Self.poll { !CDNStub.hosts.isEmpty }
        pan.cancel()
        await pan.value
        let camera = Task { await service.load(cell) }
        try? await Task.sleep(for: .milliseconds(100))
        CDNStub.open("cdn")
        let loaded = await camera.value
        XCTAssertTrue(loaded)
        XCTAssertEqual(tilesCount(), 1)
        XCTAssertFalse(CDNStub.hosts.contains { $0.contains("overpass") })
    }

    /// R2's current list says an indexed empty cell now has something: asked at once, not after
    /// the rest of its 30 days.
    func testManifestListingAnIndexedEmptyCellAsksAtOnce() async throws {
        IndoorMapService.usesManifest = true
        injectIndex(["220_220"])
        let cell = Cell(row: 220, column: 220)
        try setCheck(cell, daysAgo: 1)
        try writeManifest(#"{"version":1,"cells":{"220_220":true}}"#)
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 4, landside: true)) : .init(status: 404)
        }
        let service = makeService()
        await service.loadStoredOnly(cell)
        let done = await service.hasLoaded(cell)
        XCTAssertFalse(done, "due now")
        let loaded = await service.load(cell)
        XCTAssertTrue(loaded)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [4])
    }

    /// The edge still serves the old empty copy: asked once for this manifest, not on every visit.
    func testEmptyAnswerAgainstAListingManifestIsAskedOncePerManifest() async throws {
        IndoorMapService.usesManifest = true
        injectIndex(["221_221"])
        let cell = Cell(row: 221, column: 221)
        try setCheck(cell, daysAgo: 1)
        try writeManifest(#"{"version":1,"cells":{"221_221":true}}"#)
        CDNStub.respond = { _ in .init(body: #"{"landside":true,"elements":[]}"#) }
        let service = makeService()
        _ = await service.load(cell)
        XCTAssertEqual(tilesCount(), 1)
        let done = await service.hasLoaded(cell)
        XCTAssertTrue(done)
        _ = await service.load(cell)
        await service.loadNeighboursFromCDN([cell])
        XCTAssertEqual(CDNStub.hosts.count, 1)
    }

    /// Files from before snapshots: a tie goes to the `_L` copy (it holds the plan and the
    /// surroundings); a newer plain copy is read with the `_L` copy's surroundings added.
    func testLegacyFilesPickTheRightCopy() throws {
        let cell = Cell(row: 230, column: 230)
        let full = try XCTUnwrap(IndoorMapService.cacheURL(for: cell, answersLandside: true))
        let plain = try XCTUnwrap(IndoorMapService.cacheURL(for: cell, answersLandside: false))
        try FileManager.default.createDirectory(at: full.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"elements":[{"type":"node","id":1,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1","name":"Old"}},{"type":"node","id":2,"lat":0,"lon":0,"tags":{"amenity":"parking","name":"Garage"}}]}"#.utf8).write(to: full)
        try Data(#"{"elements":[{"type":"node","id":1,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1","name":"New"}}]}"#.utf8).write(to: plain)
        let when = Date().addingTimeInterval(-3600)
        for url in [full, plain] { try FileManager.default.setAttributes([.modificationDate: when], ofItemAtPath: url.path) }
        let tie = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertTrue(tie.answersLandside)
        XCTAssertEqual(Set(tie.features.map(\.id)), [1, 2])
        XCTAssertEqual(tie.features.first { $0.id == 1 }?.name, "Old")
        try FileManager.default.setAttributes([.modificationDate: when.addingTimeInterval(60)], ofItemAtPath: plain.path)
        let newer = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertTrue(newer.answersLandside, "the surroundings are kept")
        XCTAssertEqual(Set(newer.features.map(\.id)), [1, 2])
        XCTAssertEqual(newer.features.first { $0.id == 1 }?.name, "New", "the newer plan wins")
        XCTAssertLessThan(newer.expires ?? .distantFuture, Date(), "stale: fetched again")
    }

    /// The airport upgrade of a built cell keeps what the build made of it (section 11's pruned
    /// floors and stairs, section 12's Overture names and store points) and adds only the
    /// surroundings; a raw base is merged as before.
    func testSurroundingsUpgradeKeepsTheBuiltCellsElements() throws {
        let base = Data(#"{"generator":"Scripts/fetch_indoor_venues.py","landside":false,"elements":[{"type":"way","id":10,"tags":{"indoor":"room","level":"1","name":"Zumiez","name:source":"overture"}},{"type":"node","id":-5,"lat":0,"lon":0,"tags":{"shop":"clothes","name":"Madewell","level":"2","level:source":"address"}}]}"#.utf8)
        let overpass = Data(#"{"elements":[{"type":"way","id":10,"tags":{"indoor":"room","level":"0;1"}},{"type":"node","id":11,"lat":0,"lon":0,"tags":{"highway":"elevator","level":"3"}},{"type":"node","id":12,"lat":0,"lon":0,"tags":{"amenity":"parking"}}]}"#.utf8)
        let merged = try XCTUnwrap(IndoorMapService.mergeSurroundings(overpass, into: base))
        let top = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let elements = try XCTUnwrap(top["elements"] as? [[String: Any]])
        XCTAssertEqual(elements.map { "\($0["type"]!)/\($0["id"]!)" }, ["way/10", "node/-5", "node/12"],
                       "the pruned lift isn't put back; the parking is added")
        let room = try XCTUnwrap(elements.first?["tags"] as? [String: Any])
        XCTAssertEqual(room["level"] as? String, "1", "the pruned floor stays off")
        XCTAssertEqual(room["name"] as? String, "Zumiez", "the enriched name stays")
        XCTAssertEqual(top["generator"] as? String, "Scripts/fetch_indoor_venues.py")
        XCTAssertEqual(top["landside"] as? Bool, true)
        // A saved Overpass answer names Overpass as its generator: still an unbuilt base.
        let raw = Data(#"{"generator":"Overpass API 0.7.62.1 084b4234","elements":[{"type":"way","id":10,"tags":{"indoor":"room","level":"1"}}]}"#.utf8)
        let rawMerged = try XCTUnwrap(IndoorMapService.mergeSurroundings(overpass, into: raw))
        let rawElements = try XCTUnwrap((JSONSerialization.jsonObject(with: rawMerged) as? [String: Any])?["elements"] as? [[String: Any]])
        XCTAssertEqual(rawElements.count, 3, "an unbuilt base takes Overpass's answer whole")
    }

    /// A new element that lost its geometry, or part of its outline, doesn't replace the good saved
    /// one, and a `null` in either answer doesn't undo the merge.
    func testMergeKeepsTheGoodCopyOfAMalformedElement() throws {
        let path = #"[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1},{"lat":0,"lon":0}]"#
        func room(_ id: Int, _ name: String, _ geometry: String) -> String {
            #"{"type":"way","id":\#(id),"tags":{"indoor":"room","level":"1","name":"\#(name)"},"geometry":\#(geometry)}"#
        }
        func mall(_ name: String, _ second: String) -> String {
            #"{"type":"relation","id":4,"tags":{"shop":"mall","name":"\#(name)"},"members":[{"type":"way","role":"outer","geometry":\#(path)},{"type":"way","role":"outer","geometry":\#(second)}]}"#
        }
        let base = Data("{\"elements\":[null,\(room(1, "Old", path)),\(room(2, "Old", path)),\(room(3, "Old", path)),\(mall("Old", path))]}".utf8)
        let new = Data("""
        {"elements":[\(room(1, "New", path)),\(room(2, "New", #"[{"lat":0,"lon":0},null]"#)),\(room(3, "New", #"[{"lat":0,"lon":0}]"#)),
        \(mall("New", #"[null]"#)),null,\(room(5, "New", path))]}
        """.utf8)
        let merged = try XCTUnwrap(IndoorMapService.mergeElements(new: new, base: base))
        let elements = try XCTUnwrap((JSONSerialization.jsonObject(with: merged) as? [String: Any])?["elements"] as? [[String: Any]])
        let names = Dictionary(uniqueKeysWithValues: elements.map { ($0["id"] as! Int, ($0["tags"] as! [String: Any])["name"] as! String) })
        XCTAssertEqual(names, [1: "New", 2: "Old", 3: "Old", 4: "Old", 5: "New"])
        XCTAssertEqual(OverpassIndoorResponse.conditions(in: merged), Array(repeating: .intact, count: 5))

        // A built base keeps its elements and still gains the readable surroundings.
        let built = Data("{\"generator\":\"Scripts/fetch_indoor_venues.py\",\"elements\":[\(room(1, "Old", path))]}".utf8)
        let landside = Data(#"{"elements":[null,{"type":"node","id":9,"lat":0,"lon":0,"tags":{"amenity":"parking","name":"Garage"}}]}"#.utf8)
        let upgraded = try XCTUnwrap(IndoorMapService.mergeSurroundings(landside, into: built))
        XCTAssertEqual(try JSONDecoder().decode(OverpassIndoorResponse.self, from: upgraded).features.map(\.id), [1, 9])
    }

    /// An answer that is mostly broken isn't drawn or saved for 14 days: the next server is asked.
    func testMostlyBrokenOverpassAnswerFallsToTheNextServer() async throws {
        let cell = Cell(row: 245, column: 245)
        let good = #"{"type":"node","id":1,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}"#
        CDNStub.respond = { request in
            guard request.url?.host?.contains("overpass") == true else { return .init(status: 404) }
            return request.url?.host == "overpass-api.de"
                ? .init(body: #"{"elements":[\#(good),null,null,null]}"#)
                : .init(body: #"{"elements":[\#(good),{"type":"node","id":2,"lat":0,"lon":0,"tags":{"shop":"books","level":"2"}}]}"#)
        }
        let service = makeService()
        let loaded = await service.load(cell)
        XCTAssertTrue(loaded)
        XCTAssertEqual(IndoorMapService.stored(cell)?.features.map(\.id), [1, 2], "the second server's answer is the one saved")

        // Broken everywhere: nothing is saved, so it is asked again.
        let other = Cell(row: 246, column: 246)
        CDNStub.respond = { request in
            request.url?.host?.contains("overpass") == true ? .init(body: #"{"elements":[\#(good),null,null,null]}"#) : .init(status: 404)
        }
        let failed = await service.load(other)
        XCTAssertFalse(failed)
        XCTAssertNil(IndoorMapService.stored(other))
    }

    /// A venue the nightly job builds and R2 doesn't carry (not in R2's list) comes from Pages, as
    /// the final copy: saved fresh, R2 not asked, Overpass not asked; its neighbours too.
    func testCellR2DoesNotCarryLoadsFromPagesAsFinal() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{}}"#)
        CDNStub.respond = { request in
            request.url?.host == "kovamaps.com"
                ? .init(body: #"{"landside":true,"generator":"waypoint-site scripts/build_indoor_plans.py","elements":[{"type":"node","id":8,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
                : .init(status: 503)
        }
        let service = makeService()
        let cell = Cell(row: 240, column: 240)
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        XCTAssertEqual(CDNStub.hosts, ["kovamaps.com"])
        let saved = IndoorMapService.stored(cell)
        XCTAssertEqual(saved?.features.map(\.id), [8])
        XCTAssertEqual(saved?.provisional, false)
        XCTAssertGreaterThan(saved?.expires ?? .distantPast, Date())
        let neighbour = Cell(row: 240, column: 241)
        await service.loadNeighboursFromCDN([neighbour])
        let ids = await service.cachedFeatures(in: [neighbour]).map(\.id)
        XCTAssertEqual(ids, [8])
        XCTAssertEqual(CDNStub.hosts, ["kovamaps.com", "kovamaps.com"])
    }

    // MARK: Round 5

    /// A Pages stand-in left drawn by an abandoned load (its operation gone, nothing saved) is
    /// asked again by the next neighbour load and replaced by R2's copy, not kept forever.
    func testOrphanedStandInIsReplacedByANeighbourLoad() async {
        IndoorMapService.pagesHedgeDelay = 0
        IndoorMapService.publishedDeadline = 30
        IndoorMapService.abandonGrace = 0.05
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(trickle: true) : .init(body: Self.body(id: 1, landside: true))
        }
        let service = makeService()
        let cell = Cell(row: 250, column: 250)
        let first = Task { await service.load(cell) }
        let drawn = await Self.poll { await service.cachedFeatures(in: [cell]).map(\.id) == [1] }
        XCTAssertTrue(drawn, "the stand-in is on screen")
        first.cancel()
        _ = await first.value
        let abandoned = await Self.poll { CDNStub.cancelledHosts.contains("tiles.kovamaps.com") }
        XCTAssertTrue(abandoned)
        XCTAssertNil(IndoorMapService.stored(cell), "nothing was saved")
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 2, landside: true)) : .init(status: 503)
        }
        // The hedge beat R2, so R2 counts as slow for a minute (a neighbour would ask Pages alone).
        let later = Date().addingTimeInterval(IndoorMapService.r2SlowLifetime + 1)
        IndoorMapService.now = { later }
        await service.loadNeighboursFromCDN([cell])
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [2], "R2's copy replaces the orphaned stand-in")
        XCTAssertEqual(IndoorMapService.stored(cell)?.provisional, false)
    }

    /// Pages' copy of a cell R2 didn't carry is final, but once R2's list names the cell (it was
    /// published since), R2's copy is fetched, across a relaunch, rather than the Pages copy kept
    /// for its 14 days. While R2 still says 404 it is asked once per list, not on every visit.
    func testPagesCopyGivesWayOnceR2ListsTheCell() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{}}"#)
        let cell = Cell(row: 260, column: 260)
        CDNStub.respond = { request in
            request.url?.host == "kovamaps.com" ? .init(body: Self.body(id: 8, landside: true)) : .init(status: 503)
        }
        let loaded = await makeService().load(cell)
        XCTAssertTrue(loaded)
        XCTAssertEqual(IndoorMapService.stored(cell)?.fromPages, true, "saved as Pages' final copy")

        // Published to R2 since; R2's edge still says 404 at first.
        try writeManifest(#"{"version":1,"cells":{"260_260":true}}"#)
        CDNStub.reset()
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(status: 404) : .init(body: Self.body(id: 8, landside: true))
        }
        let relaunched = makeService()
        await relaunched.manifestSettled()
        _ = await relaunched.load(cell)
        XCTAssertEqual(tilesCount(), 1, "R2 is asked now the list names the cell")
        _ = await relaunched.load(cell)
        await relaunched.loadNeighboursFromCDN([cell])
        XCTAssertEqual(tilesCount(), 1, "once per list while R2 still says 404")

        // R2's copy arrives: the next launch fetches it in place of the Pages one.
        CDNStub.reset()
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 9, landside: true)) : .init(status: 503)
        }
        let third = makeService()
        await third.manifestSettled()
        _ = await third.load(cell)
        let ids = await third.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [9], "R2's copy")
        XCTAssertEqual(IndoorMapService.stored(cell)?.fromPages, false)
        _ = await makeService().load(cell)
        XCTAssertEqual(tilesCount(), 1, "R2's copy is current: not asked again")
    }

    /// A failed airport upgrade waits out the retry delay: the next pan doesn't ask Overpass at
    /// once (and use up the second of its two attempts), and asks again after the delay.
    func testFailedAirportUpgradeWaitsOutItsCooldown() async {
        let cell = Cell(row: 270, column: 270)
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 1, landside: false)) : .init(status: 503)
        }
        let service = makeService()
        _ = await service.load(cell)
        func overpass() -> Int { CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count }
        let upgraded = await service.load(cell, includesLandside: true)
        XCTAssertFalse(upgraded)
        let oneRound = overpass()
        XCTAssertGreaterThan(oneRound, 0)
        for _ in 0..<3 { _ = await service.load(cell, includesLandside: true) }
        XCTAssertEqual(overpass(), oneRound, "not asked again during the cooldown")
        let drawn = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(drawn, [1], "the indoor plan stays")
        let start = Date()
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell, includesLandside: true)
        XCTAssertEqual(overpass(), oneRound * 2, "asked again after it")
        let accepted = await service.hasLoaded(cell, includesLandside: true)
        XCTAssertTrue(accepted, "two real failures: the indoor plan alone is accepted for the session")
    }

    // MARK: Round 5 (Fable)

    private static func overpassBody(id: Int) -> String {
        #"{"elements":[{"type":"node","id":\#(id),"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#
    }

    /// Both CDNs down with a built (stale) copy drawn: Overpass's raw answer doesn't overwrite it
    /// as a fresh final copy. The copy stays, and it's a failed refresh (retried after the delay).
    /// (A raw Overpass copy is refreshed from Overpass: `testLandsideDownloadLeavesAnExpiredCopyExpired`.)
    func testCDNFailureKeepsADrawnCopyOverOverpass() async {
        let cell = Cell(row: 280, column: 280)
        let built = #"{"generator":"Scripts/fetch_indoor_venues.py","landside":true,"elements":[{"type":"node","id":1,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: built) : .init(status: 503)
        }
        let t0 = Date()
        IndoorMapService.now = { t0 }
        _ = await makeService().load(cell)
        IndoorMapService.now = { t0.addingTimeInterval(15 * 86_400) }
        CDNStub.reset()
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [1], "the built copy stays drawn")
        XCTAssertEqual(IndoorMapService.stored(cell)?.features.map(\.id), [1], "and saved")
        XCTAssertFalse(CDNStub.hosts.contains { !$0.contains("kovamaps.com") }, "Overpass isn't asked to replace it")
        let asked = CDNStub.hosts.count
        _ = await service.load(cell)
        XCTAssertEqual(CDNStub.hosts.count, asked, "a failed refresh waits out its delay")
    }

    /// Nothing drawn, R2 lists the cell but neither CDN answers: Overpass's answer is drawn, but
    /// saved as a stand-in (stale, R2 still owed), not as a final 14-day copy.
    func testOverpassAnswerForACellR2CarriesIsAStandIn() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{"281_281":true}}"#)
        let cell = Cell(row: 281, column: 281)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        await service.manifestSettled()
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [5], "drawn")
        let saved = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertEqual(saved.provisional, true)
        XCTAssertLessThan(saved.expires ?? .distantFuture, Date(), "saved stale")
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.retryDelay + 1) }
        CDNStub.reset()
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 9, landside: true)) : .init(status: 503)
        }
        _ = await service.load(cell)
        let replaced = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(replaced, [9], "R2's copy after the delay")
    }

    /// The camera settles on a neighbour still queued behind three slow neighbours: it goes ahead
    /// at once instead of waiting for a slot.
    func testCameraCellQueuedAsANeighbourGoesAhead() async {
        let target = Cell(row: 290, column: 293)
        CDNStub.respond = { request in
            request.url?.lastPathComponent == "indoor_290_293.json"
                ? .init(body: Self.body(id: 4, landside: true)) : .init(body: Self.body(id: 1, landside: true), gate: "slow")
        }
        let service = makeService()
        let cells = (0..<3).map { Cell(row: 290, column: $0 + 290) } + [target]
        let neighbours = Task { await service.loadNeighboursFromCDN(cells) }
        let busy = await Self.poll { CDNStub.hosts.count == 3 }
        XCTAssertTrue(busy, "three slots taken, the fourth queued")
        let loaded = await service.load(target)
        XCTAssertTrue(loaded, "loaded while the three slow ones still hold their slots")
        let ids = await service.cachedFeatures(in: [target]).map(\.id)
        XCTAssertEqual(ids, [4])
        CDNStub.open("slow")
        await neighbours.value
    }

    /// A neighbour's CDN back-off doesn't keep the camera's own cell off the CDN: a full load asks
    /// R2 itself rather than going straight to Overpass.
    func testFullLoadAsksR2DuringANeighbourBackoff() async {
        let cell = Cell(row: 295, column: 295)
        CDNStub.respond = { _ in .init(status: 503) }
        let service = makeService()
        await service.loadNeighboursFromCDN([cell])
        CDNStub.reset()
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 6, landside: true)) : .init(status: 503)
        }
        let loaded = await service.load(cell)
        XCTAssertTrue(loaded)
        XCTAssertTrue(CDNStub.hosts.contains("tiles.kovamaps.com"), "R2 asked")
        XCTAssertFalse(CDNStub.hosts.contains { !$0.contains("kovamaps.com") }, "Overpass not")
    }

    /// An empty cell in R2's list is recorded as such: the next settle doesn't start it again.
    func testEmptyNeighbourFromTheManifestIsRecorded() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{"296_296":false}}"#)
        let cell = Cell(row: 296, column: 296)
        let service = makeService()
        await service.manifestSettled()
        await service.loadNeighboursFromCDN([cell])
        let done = await service.hasLoaded(cell)
        XCTAssertTrue(done)
        XCTAssertTrue(CDNStub.hosts.isEmpty)
    }

    // MARK: Round 6

    /// A Pages copy fetched against one list is recorded as checked against that list, not one
    /// that arrived while Pages was still answering: the newer list naming the cell asks R2.
    func testPagesAnswerIsStampedWithTheListItWasAskedUnder() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{}}"#)
        let cell = Cell(row: 300, column: 300)
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" {
                return .init(body: #"{"version":1,"cells":{"300_300":true}}"#)
            }
            return request.url?.host == "kovamaps.com" ? .init(body: Self.body(id: 8, landside: true), gate: "pages")
                : .init(status: 404)
        }
        let start = Date()
        IndoorMapService.now = { start }
        let service = makeService()
        let first = Task { await service.load(cell) }
        let asked = await Self.poll { CDNStub.hosts.contains("kovamaps.com") }
        XCTAssertTrue(asked, "Pages asked; R2 skipped (not in the list)")
        // The list goes out of date while Pages answers, and a new one naming the cell arrives.
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.manifestLifetime + 1) }
        await service.manifestSettled()
        CDNStub.open("pages")
        _ = await first.value
        let before = tilesCount()
        _ = await service.load(cell)
        XCTAssertEqual(tilesCount(), before + 1, "R2 is asked under the new list")
    }

    /// No list yet and both CDNs down: Overpass's answer is drawn but saved as a stand-in, so the
    /// CDN is asked again (a list arriving later may name the cell) rather than in 14 days.
    func testOverpassAnswerWithoutAListIsAStandIn() async throws {
        IndoorMapService.usesManifest = true
        let cell = Cell(row: 301, column: 301)
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(status: 503, delay: 0.5) }
            return request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        _ = await service.load(cell)
        let saved = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertEqual(saved.features.map(\.id), [5])
        XCTAssertEqual(saved.provisional, true)
        XCTAssertLessThan(saved.expires ?? .distantFuture, Date(), "saved stale")
        // Within the delay, the stand-in stays and Overpass isn't asked again.
        let overpassAsked = CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell)
        XCTAssertEqual(CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count, overpassAsked,
                       "a failed refresh of a stand-in keeps it, without asking Overpass again")
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [5])
    }

    /// An empty cell R2's list marks as built without the airport query is drawn empty, but an
    /// airport load there still asks for the surroundings; one built with it doesn't.
    func testIndoorOnlyEmptyCellFromTheListStillGetsItsSurroundings() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"rev":"a","cells":{"302_302":false,"303_303":false},"indoorOnly":["302_302"]}"#)
        let indoorOnly = Cell(row: 302, column: 302), complete = Cell(row: 303, column: 303)
        let service = makeService()
        await service.manifestSettled()
        await service.loadNeighboursFromCDN([indoorOnly, complete])
        XCTAssertTrue(CDNStub.hosts.isEmpty)
        let indoorDone = await service.hasLoaded(indoorOnly)
        let indoorLandside = await service.hasLoaded(indoorOnly, includesLandside: true)
        let completeLandside = await service.hasLoaded(complete, includesLandside: true)
        XCTAssertTrue(indoorDone, "drawn empty")
        XCTAssertFalse(indoorLandside, "an airport load asks for its surroundings")
        XCTAssertTrue(completeLandside)
    }

    /// A load waiting on a neighbour's operation when the service shuts down starts nothing new.
    func testShutdownStopsALoadWaitingOnANeighbour() async {
        let cell = Cell(row: 304, column: 304)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(body: Self.body(id: 1, landside: true), gate: "held")
                : .init(body: Self.overpassBody(id: 2))
        }
        IndoorMapService.pagesHedgeDelay = 0
        let service = makeService()
        let neighbours = Task { await service.loadNeighboursFromCDN([cell]) }
        let busy = await Self.poll { CDNStub.hosts.count == 2 }
        XCTAssertTrue(busy)
        let load = Task { await service.load(cell) }
        try? await Task.sleep(for: .milliseconds(100))   // the load joins the neighbour's operation
        let asked = CDNStub.hosts.count
        await service.shutdown()
        _ = await load.value
        await neighbours.value
        XCTAssertEqual(CDNStub.hosts.count, asked, "nothing asked after shutdown")
        CDNStub.open("held")
    }

    /// With R2 already slow the hedge starts at once, so Pages winning by a hair isn't news: R2's
    /// answer moments later clears the mark, and the next neighbour asks R2 again.
    func testPagesWinningAnImmediateHedgeDoesNotRenewTheSlowMark() async {
        let broken = Cell(row: 310, column: 310), raced = Cell(row: 311, column: 311), next = Cell(row: 312, column: 312)
        CDNStub.respond = { request in
            request.url?.lastPathComponent == "indoor_310_310.json" ? .init(status: 503) : .init(status: 404)
        }
        let service = makeService()
        await service.loadNeighboursFromCDN([broken])   // R2 marked slow
        CDNStub.reset()
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 2, landside: true), delay: 0.1)
                : .init(body: Self.body(id: 1, landside: true))
        }
        let result = await service.fetchPublished(raced)
        guard case .hit(let stored) = result else { return XCTFail("R2's copy") }
        XCTAssertEqual(stored.features.map(\.id), [2])
        CDNStub.reset()
        CDNStub.respond = { _ in .init(body: Self.body(id: 3, landside: true)) }
        await service.loadNeighboursFromCDN([next])
        XCTAssertEqual(CDNStub.hosts, ["tiles.kovamaps.com"], "R2 is no longer slow")
    }

    /// R2's list names the cell but its edge (and Pages) still say 404: Overpass's answer is a
    /// stand-in, asked about again after the miss expires, not a final 14-day copy.
    func testListedCellBothCDNsMissIsAStandIn() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{"313_313":true}}"#)
        let cell = Cell(row: 313, column: 313)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        await service.manifestSettled()
        _ = await service.load(cell)
        let saved = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertEqual(saved.features.map(\.id), [5])
        XCTAssertEqual(saved.provisional, true)
        XCTAssertLessThan(saved.expires ?? .distantFuture, Date())
        // Once the 404 is old, R2 is asked again; Overpass isn't, while the stand-in is drawn.
        let start = Date()
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.missLifetime + 1) }
        CDNStub.reset()
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 9, landside: true)) : .init(status: 404)
        }
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [9], "R2's copy replaces it")
        XCTAssertFalse(CDNStub.hosts.contains { !$0.contains("kovamaps.com") }, "Overpass isn't asked again")
    }

    /// R2's list says the cell is empty and R2 doesn't answer: drawn empty, not raw OpenStreetMap.
    func testEmptyListedCellWithTheCDNDownIsDrawnEmpty() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{"314_314":false}}"#)
        let cell = Cell(row: 314, column: 314)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        await service.manifestSettled()
        let loaded = await service.load(cell)
        XCTAssertTrue(loaded)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertTrue(ids.isEmpty)
        XCTAssertFalse(CDNStub.hosts.contains { !$0.contains("kovamaps.com") }, "Overpass isn't asked")
        XCTAssertFalse(CDNStub.hosts.contains("tiles.kovamaps.com"), "nor R2: the list answers")
    }

    // MARK: Round 7

    /// Overpass's stand-in (the CDN was down) for a cell neither CDN turns out to have becomes the
    /// final copy as it is: Overpass is asked once in all.
    func testOverpassStandInBecomesFinalWhenNeitherCDNHasTheCell() async throws {
        let cell = Cell(row: 320, column: 320)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        _ = await service.load(cell)
        XCTAssertEqual(IndoorMapService.stored(cell)?.provisional, true)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404) : .init(body: Self.overpassBody(id: 6))
        }
        let later = Date().addingTimeInterval(IndoorMapService.retryDelay + 1)
        IndoorMapService.now = { later }
        let loaded = await service.load(cell)
        XCTAssertTrue(loaded)
        XCTAssertEqual(CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count, 1, "Overpass asked once in all")
        let saved = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertEqual(saved.features.map(\.id), [5])
        XCTAssertEqual(saved.provisional, false)
        XCTAssertGreaterThan(saved.expires ?? .distantPast, later, "final: a fresh 14 days")
    }

    /// While R2 stays down, Pages' built copy replaces Overpass's raw stand-in (as a stand-in).
    func testPagesStandInReplacesAnOverpassStandIn() async throws {
        let cell = Cell(row: 321, column: 321)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        _ = await service.load(cell)
        CDNStub.respond = { request in
            request.url?.host == "kovamaps.com"
                ? .init(body: #"{"generator":"waypoint-site scripts/build_indoor_plans.py","landside":true,"elements":[{"type":"node","id":7,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
                : .init(status: 503)
        }
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [7], "Pages' copy is drawn")
        XCTAssertEqual(IndoorMapService.stored(cell)?.provisional, true, "still a stand-in: R2 owed")
    }

    /// A saved Overpass stand-in read by the next launch, with the CDN still down: kept, and
    /// Overpass isn't asked again.
    func testSavedOverpassStandInIsKeptAcrossALaunchWhileTheCDNIsDown() async {
        let cell = Cell(row: 322, column: 322)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        _ = await makeService().load(cell)
        let overpassAsked = CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count
        let relaunched = makeService()
        _ = await relaunched.load(cell)
        XCTAssertEqual(CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count, overpassAsked)
        let ids = await relaunched.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [5])
        // Older than a download lasts, with the CDN still unreachable: refreshed from Overpass.
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.downloadLifetime + 1) }
        _ = await makeService().load(cell)
        XCTAssertEqual(CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count, overpassAsked + 1)
    }

    // MARK: Round 8

    private func overpassCount() -> Int { CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count }

    /// A list arriving while the CDN is asked that says the cell is empty wins over the double 404:
    /// drawn empty, Overpass not asked.
    func testListSayingEmptyMidFetchWinsOverTheMisses() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{}}"#)
        let cell = Cell(row: 330, column: 330)
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"cells":{"330_330":false}}"#) }
            return request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404, gate: "pages")
                : .init(body: Self.overpassBody(id: 5))
        }
        let start = Date()
        IndoorMapService.now = { start }
        let service = makeService()
        let load = Task { await service.load(cell) }
        let asked = await Self.poll { CDNStub.hosts.contains("kovamaps.com") }
        XCTAssertTrue(asked)
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.manifestLifetime + 1) }
        await service.manifestSettled()
        CDNStub.open("pages")
        _ = await load.value
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertTrue(ids.isEmpty)
        XCTAssertEqual(overpassCount(), 0, "Overpass isn't asked")
    }

    /// The empty copy a list or the index stands for counts as built: an airport upgrade adds only
    /// the surroundings, not the floors the build left out.
    func testUpgradeOfAnEmptyCellAddsOnlySurroundings() throws {
        let overpass = Data(#"{"generator":"Overpass API 0.7.62","elements":[{"type":"way","id":10,"tags":{"indoor":"room","level":"1"}},{"type":"node","id":12,"lat":0,"lon":0,"tags":{"amenity":"parking"}}]}"#.utf8)
        for base in [IndoorMapService.emptyIndoorOnlyCellData, IndoorMapService.emptyCellData] {
            XCTAssertTrue(IndoorMapService.isBuilt(base))
            let merged = try XCTUnwrap(IndoorMapService.mergeSurroundings(overpass, into: base))
            let elements = try XCTUnwrap((JSONSerialization.jsonObject(with: merged) as? [String: Any])?["elements"] as? [[String: Any]])
            XCTAssertEqual(elements.map { $0["id"] as? Int }, [12], "only the parking")
        }
    }

    /// A raw stand-in whose plan is over 14 days old isn't made final as it is when both CDNs say
    /// 404: Overpass is asked for a fresh plan.
    func testOldOverpassStandInIsRefreshedNotPromoted() async throws {
        let cell = Cell(row: 331, column: 331)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        _ = await makeService().load(cell)
        XCTAssertEqual(IndoorMapService.stored(cell)?.provisional, true)
        CDNStub.reset()
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404) : .init(body: Self.overpassBody(id: 6))
        }
        let later = Date().addingTimeInterval(IndoorMapService.downloadLifetime + 60)
        IndoorMapService.now = { later }
        _ = await makeService().load(cell)   // a relaunch: the age comes from the snapshot
        XCTAssertEqual(overpassCount(), 1, "Overpass asked for a fresh plan")
        let saved = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertEqual(saved.features.map(\.id), [6])
        XCTAssertEqual(saved.provisional, false)
    }

    /// A promoted stand-in's 14 days count from when it was fetched, not from the promotion.
    func testPromotedStandInExpiresFourteenDaysAfterItWasFetched() async throws {
        let cell = Cell(row: 332, column: 332)
        let t0 = Date()
        IndoorMapService.now = { t0 }
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        _ = await makeService().load(cell)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404) : .init(body: Self.overpassBody(id: 6))
        }
        IndoorMapService.now = { t0.addingTimeInterval(10 * 86_400) }
        _ = await makeService().load(cell)
        let saved = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertEqual(saved.features.map(\.id), [5], "promoted as it is")
        XCTAssertEqual(saved.provisional, false)
        let expires = try XCTUnwrap(saved.expires)
        XCTAssertEqual(expires.timeIntervalSince(t0), IndoorMapService.downloadLifetime, accuracy: 5)
    }

    /// An old stand-in whose Overpass refresh fails too stays drawn, and Overpass isn't asked again
    /// for `oldStandInRetryDelay` (not every minute).
    func testOldStandInWithOverpassDownWaitsLonger() async {
        let cell = Cell(row: 333, column: 333)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        _ = await makeService().load(cell)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(status: 500)
        }
        let old = Date().addingTimeInterval(IndoorMapService.downloadLifetime + 60)
        IndoorMapService.now = { old }
        let service = makeService()
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [5], "kept")
        let asked = overpassCount()
        IndoorMapService.now = { old.addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell)
        XCTAssertEqual(overpassCount(), asked, "not asked again after a minute")
        IndoorMapService.now = { old.addingTimeInterval(IndoorMapService.oldStandInRetryDelay + 1) }
        _ = await service.load(cell)
        XCTAssertGreaterThan(overpassCount(), asked, "asked again after the longer delay")
    }

    /// A neighbour meeting two 404s for a cell drawn from Overpass's stand-in makes it final too.
    func testNeighbourPromotesARawStandIn() async throws {
        let cell = Cell(row: 334, column: 334)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        _ = await service.load(cell)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404) : .init(body: Self.overpassBody(id: 6))
        }
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.retryDelay + 1) }
        await service.loadNeighboursFromCDN([cell])
        let saved = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertEqual(saved.features.map(\.id), [5])
        XCTAssertEqual(saved.provisional, false, "final")
    }

    // MARK: Round 9

    /// A neighbour whose list turns "empty" while it asks the CDN is recorded empty, not left to
    /// a 404 back-off.
    func testNeighbourListSayingEmptyMidFetchIsRecordedEmpty() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{}}"#)
        let cell = Cell(row: 340, column: 340)
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"cells":{"340_340":false}}"#) }
            return .init(status: 404, gate: "pages")
        }
        let start = Date()
        IndoorMapService.now = { start }
        let service = makeService()
        let neighbours = Task { await service.loadNeighboursFromCDN([cell]) }
        let asked = await Self.poll { CDNStub.hosts.contains("kovamaps.com") }
        XCTAssertTrue(asked)
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.manifestLifetime + 1) }
        await service.manifestSettled()
        CDNStub.open("pages")
        await neighbours.value
        let done = await service.hasLoaded(cell)
        XCTAssertTrue(done, "recorded")
        XCTAssertEqual(IndoorMapService.stored(cell)?.features.isEmpty, true)
    }

    /// A landside upgrade of a raw stand-in takes Overpass's plan, so its fetch time is the
    /// upgrade's, not the stand-in's.
    func testUpgradeOfARawBaseStartsAFreshFetchTime() async throws {
        let cell = Cell(row: 341, column: 341)
        let t0 = Date()
        IndoorMapService.now = { t0 }
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        _ = await service.load(cell)
        XCTAssertEqual(IndoorMapService.stored(cell)?.fetched?.timeIntervalSince(t0) ?? -1, 0, accuracy: 1)
        IndoorMapService.now = { t0.addingTimeInterval(30) }   // inside the stand-in's retry: an upgrade
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        let saved = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertEqual(saved.answersLandside, true)
        XCTAssertEqual(saved.fetched?.timeIntervalSince(t0) ?? -1, 30, accuracy: 1, "the upgrade's fetch time")
    }

    /// A list naming the cell arrives while a refresh that skipped R2 (the old list didn't name it)
    /// waits on Pages' 404: the built copy stays, and R2 is asked a minute later, not hours later.
    func testListNamingTheCellMidRefreshAsksR2Soon() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{}}"#)
        let cell = Cell(row: 342, column: 342)
        let built = #"{"generator":"waypoint-site scripts/build_indoor_plans.py","landside":true,"elements":[{"type":"node","id":7,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#
        let t0 = Date()
        IndoorMapService.now = { t0 }
        CDNStub.respond = { request in request.url?.host == "kovamaps.com" ? .init(body: built) : .init(status: 404) }
        let service = makeService()
        _ = await service.load(cell)
        XCTAssertEqual(IndoorMapService.stored(cell)?.fromPages, true)
        // Stale now, with a current list that still doesn't name it (R2 skipped).
        let later = t0.addingTimeInterval(IndoorMapService.downloadLifetime + 60)
        IndoorMapService.now = { later }
        CDNStub.respond = { _ in .init(body: #"{"version":1,"cells":{}}"#) }
        await service.manifestSettled()
        // Pages no longer has it; its 404 is held until a list naming the cell has arrived.
        CDNStub.reset()
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"cells":{"342_342":true}}"#) }
            if request.url?.host == "kovamaps.com" { return .init(status: 404, gate: "pages") }
            return request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 9, landside: true)) : .init(status: 500)
        }
        let refresh = Task { await service.load(cell) }
        let asked = await Self.poll { CDNStub.hosts.contains("kovamaps.com") }
        XCTAssertTrue(asked)
        XCTAssertEqual(tilesCount(), 0, "R2 skipped: the list doesn't name the cell")
        let listed = later.addingTimeInterval(IndoorMapService.manifestLifetime + 1)
        IndoorMapService.now = { listed }
        await service.manifestSettled()
        CDNStub.open("pages")
        _ = await refresh.value
        let kept = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(kept, [7], "the built copy stays")
        XCTAssertFalse(CDNStub.hosts.contains { !$0.contains("kovamaps.com") }, "Overpass isn't asked")
        IndoorMapService.now = { listed.addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [9], "R2's copy a minute later")
    }

    // MARK: Round 10

    /// A Pages stand-in an abandoned load drew over a saved Overpass stand-in, then dropped on a
    /// double 404: the saved copy is drawn again (and made final), not a blank cell.
    func testDroppedStandInRestoresTheSavedOverpassCopy() async {
        IndoorMapService.abandonGrace = 0.05
        let cell = Cell(row: 350, column: 350)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        _ = await service.load(cell)
        XCTAssertEqual(IndoorMapService.stored(cell)?.provisional, true, "an Overpass stand-in")
        let t1 = Date().addingTimeInterval(IndoorMapService.retryDelay + 1)
        IndoorMapService.now = { t1 }
        IndoorMapService.pagesHedgeDelay = 0
        IndoorMapService.publishedDeadline = 30
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(trickle: true) : .init(body: Self.body(id: 7, landside: true))
        }
        let abandoned = Task { await service.load(cell) }
        // Generous waits: a slow CI machine shouldn't turn timing into a failure.
        let drawn = await Self.poll(timeout: 20) { await service.cachedFeatures(in: [cell]).map(\.id) == [7] }
        XCTAssertTrue(drawn, "Pages' stand-in drawn over it")
        abandoned.cancel()
        _ = await abandoned.value
        let cancelled = await Self.poll(timeout: 20) { CDNStub.cancelledHosts.contains("tiles.kovamaps.com") }
        XCTAssertTrue(cancelled, "the abandoned R2 request stopped")
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404) : .init(body: Self.overpassBody(id: 6))
        }
        let overpassBefore = CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count
        IndoorMapService.now = { t1.addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [5], "the saved Overpass copy, not a blank cell")
        XCTAssertEqual(CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count, overpassBefore, "Overpass not asked again")
    }

    /// At an airport, Pages' stand-in (built without the surroundings) replacing an Overpass
    /// stand-in that has them keeps the parking: no gap until the next upgrade.
    func testPagesStandInKeepsTheOverpassStandInsSurroundings() async {
        let cell = Cell(row: 351, column: 351)
        let withParking = #"{"elements":[{"type":"node","id":5,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}},{"type":"node","id":2,"lat":0,"lon":0,"tags":{"amenity":"parking","name":"Garage"}}]}"#
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: withParking)
        }
        let service = makeService()
        _ = await service.load(cell, includesLandside: true)
        let first = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(Set(first), [5, 2])
        CDNStub.respond = { request in
            request.url?.host == "kovamaps.com"
                ? .init(body: #"{"generator":"waypoint-site scripts/build_indoor_plans.py","landside":false,"elements":[{"type":"node","id":7,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
                : request.url?.host == "tiles.kovamaps.com" ? .init(status: 503) : .init(status: 500)
        }
        let overpassBefore = CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell, includesLandside: true)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(Set(ids), [7, 2], "Pages' plan, with the garage kept")
        let complete = await service.hasLoaded(cell, includesLandside: true)
        XCTAssertTrue(complete, "still has its surroundings")
        XCTAssertEqual(CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count, overpassBefore, "no upgrade needed")
        XCTAssertEqual(IndoorMapService.stored(cell)?.provisional, true, "still a stand-in: R2 owed")

        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com"
                ? .init(body: #"{"generator":"waypoint-site scripts/build_indoor_plans.py","landside":false,"elements":[{"type":"node","id":9,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
                : .init(status: 500)
        }
        IndoorMapService.now = { Date().addingTimeInterval(2 * (IndoorMapService.retryDelay + 1)) }
        _ = await service.load(cell, includesLandside: true)
        let final = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(Set(final), [9, 2], "R2's plan also keeps the garage")
        XCTAssertEqual(IndoorMapService.stored(cell)?.provisional, false)
    }

    /// R2's final copy replacing a stand-in with surroundings: the parking stays drawn, but the
    /// saved copy is R2's own and the cell still owes a fresh upgrade (old surroundings aren't
    /// saved again as part of a fresh 14-day copy).
    func testR2FinalOverAStandInKeepsParkingOnScreenButOwesAnUpgrade() async {
        let cell = Cell(row: 352, column: 352)
        let withParking = #"{"elements":[{"type":"node","id":5,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}},{"type":"node","id":2,"lat":0,"lon":0,"tags":{"amenity":"parking","name":"Garage"}}]}"#
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: withParking)
        }
        let service = makeService()
        _ = await service.load(cell, includesLandside: true)
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com"
                ? .init(body: #"{"generator":"Scripts/fetch_indoor_venues.py","landside":false,"elements":[{"type":"node","id":9,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
                : .init(status: 503)
        }
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(Set(ids), [9, 2], "R2's plan, the garage still drawn")
        let saved = IndoorMapService.stored(cell)
        XCTAssertEqual(saved?.features.map(\.id), [9], "saved as R2 sent it")
        XCTAssertEqual(saved?.answersLandside, false)
        let complete = await service.hasLoaded(cell, includesLandside: true)
        XCTAssertFalse(complete, "the airport's surroundings are owed afresh")
    }

    /// Everything but the contents carries over when surroundings are kept.
    func testKeptSurroundingsCarryTheCopysMetadata() async {
        let cell = Cell(row: 353, column: 353)
        let withParking = #"{"elements":[{"type":"node","id":5,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}},{"type":"node","id":2,"lat":0,"lon":0,"tags":{"amenity":"parking","name":"Garage"}}]}"#
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: withParking)
        }
        let service = makeService()
        _ = await service.load(cell, includesLandside: true)
        CDNStub.respond = { request in
            request.url?.host == "kovamaps.com"
                ? .init(body: #"{"generator":"waypoint-site scripts/build_indoor_plans.py","landside":false,"elements":[{"type":"node","id":7,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
                : .init(status: 503)
        }
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell, includesLandside: true)
        let saved = IndoorMapService.stored(cell)
        XCTAssertEqual(saved?.provisional, true)
        XCTAssertEqual(saved?.fromPages, false, "a stand-in, not Pages' final copy")
        XCTAssertLessThan(saved?.expires ?? .distantFuture, Date(), "saved stale")
        XCTAssertEqual(Set(saved?.features.map(\.id) ?? []), [7, 2])
    }

    // MARK: Round 11 (Sol)

    private static let withParking = #"{"elements":[{"type":"node","id":5,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}},{"type":"node","id":2,"lat":0,"lon":0,"tags":{"amenity":"parking","name":"Garage"}}]}"#

    /// A saved Pages stand-in keeps the Overpass copy it displaced: when neither CDN turns out
    /// to have the cell, that copy is drawn again and made final, without asking Overpass.
    func testSavedPagesStandInKeepsTheDisplacedOverpassCopy() async {
        let cell = Cell(row: 360, column: 360)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.overpassBody(id: 5))
        }
        let service = makeService()
        _ = await service.load(cell)
        let t1 = Date().addingTimeInterval(IndoorMapService.retryDelay + 1)
        IndoorMapService.now = { t1 }
        CDNStub.respond = { request in
            request.url?.host == "kovamaps.com"
                ? .init(body: #"{"generator":"waypoint-site scripts/build_indoor_plans.py","landside":true,"elements":[{"type":"node","id":7,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
                : request.url?.host == "tiles.kovamaps.com" ? .init(status: 503) : .init(status: 500)
        }
        _ = await service.load(cell)
        let standIn = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(standIn, [7], "Pages' stand-in saved over the Overpass copy")
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404) : .init(body: Self.overpassBody(id: 6))
        }
        let overpassBefore = CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count
        IndoorMapService.now = { t1.addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [5], "the displaced Overpass copy, made final")
        XCTAssertEqual(IndoorMapService.stored(cell)?.provisional, false)
        XCTAssertEqual(CDNStub.hosts.filter { !$0.contains("kovamaps.com") }.count, overpassBefore, "Overpass not asked")
    }

    /// A Pages copy built with the airport query but without OSM's garage keeps the garage.
    func testLandsidePagesCopyStillKeepsAGarageItLacks() async {
        let cell = Cell(row: 361, column: 361)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 503) : .init(body: Self.withParking)
        }
        let service = makeService()
        _ = await service.load(cell, includesLandside: true)
        CDNStub.respond = { request in
            request.url?.host == "kovamaps.com"
                ? .init(body: #"{"generator":"waypoint-site scripts/build_indoor_plans.py","landside":true,"elements":[{"type":"node","id":7,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
                : .init(status: 503)
        }
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell, includesLandside: true)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(Set(ids), [7, 2], "the garage stays")
        let complete = await service.hasLoaded(cell, includesLandside: true)
        XCTAssertTrue(complete)
    }

    /// R2's own copy beats a list saying "empty" that arrives while it is fetched: the edge's
    /// list can lag a fresh publish by an hour.
    func testR2HitBeatsAListSayingEmptyMidFetch() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{"362_362":true}}"#)
        let cell = Cell(row: 362, column: 362)
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"cells":{"362_362":false}}"#) }
            return request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.body(id: 1, landside: true), gate: "r2") : .init(status: 404)
        }
        let start = Date()
        IndoorMapService.now = { start }
        let service = makeService()
        await service.manifestSettled()
        let load = Task { await service.load(cell) }
        let asked = await Self.poll(timeout: 20) { CDNStub.hosts.contains("tiles.kovamaps.com") }
        XCTAssertTrue(asked)
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.manifestLifetime + 1) }
        await service.manifestSettled()
        CDNStub.open("r2")
        _ = await load.value
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [1], "R2's own copy: the edge's list can lag a fresh publish by an hour")
    }

    /// A Pages copy, though, gives way to a list saying "empty" that arrives while it is fetched.
    func testListSayingEmptyMidFetchWinsOverAPagesHit() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"cells":{}}"#)
        let cell = Cell(row: 363, column: 363)
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"cells":{"363_363":false}}"#) }
            return request.url?.host == "kovamaps.com" ? .init(body: Self.body(id: 1, landside: true), gate: "pages") : .init(status: 404)
        }
        let start = Date()
        IndoorMapService.now = { start }
        let service = makeService()
        let load = Task { await service.load(cell) }
        let asked = await Self.poll(timeout: 20) { CDNStub.hosts.contains("kovamaps.com") }
        XCTAssertTrue(asked)
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.manifestLifetime + 1) }
        await service.manifestSettled()
        CDNStub.open("pages")
        _ = await load.value
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertTrue(ids.isEmpty, "the newer list's empty answer")
    }

    // MARK: Helpers

    // MARK: Publishes since the copy was saved (#199)

    private static func planBody(id: Int) -> String {
        #"{"generator":"Scripts/fetch_indoor_venues.py","landside":true,"elements":[{"type":"node","id":\#(id),"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#
    }

    /// Someone looked at a place before its plan was published: OpenStreetMap's raw answer was saved for 14 days.
    /// The first list that names the cell brings the plan, and it is then kept.
    func testARawCopyGivesWayOnceTheVenueIsPublished() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"rev":"a","cells":{}}"#)
        let cell = Cell(row: 400, column: 400)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404) : .init(body: Self.overpassBody(id: 5))
        }
        let before = makeService()
        _ = await before.load(cell)
        XCTAssertEqual(IndoorMapService.stored(cell)?.features.map(\.id), [5])
        XCTAssertEqual(IndoorMapService.stored(cell)?.provisional, false, "saved as final")
        await before.shutdown()

        try writeManifest(#"{"version":1,"rev":"b","cells":{"400_400":true}}"#)
        CDNStub.reset()
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.planBody(id: 9)) : .init(status: 500)
        }
        for _ in 0..<2 {   // and the launch after that
            let service = makeService()
            _ = await service.load(cell)
            let ids = await service.cachedFeatures(in: [cell]).map(\.id)
            XCTAssertEqual(ids, [9], "the published plan")
            await service.shutdown()
        }
        XCTAssertEqual(tilesCount(), 1, "asked once")
        XCTAssertEqual(overpassCount(), 0)
    }

    /// The same for a neighbor of the cell in view, which only the CDN is asked about.
    func testANeighborsRawCopyGivesWayToo() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"rev":"a","cells":{}}"#)
        let cell = Cell(row: 401, column: 401)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404) : .init(body: Self.overpassBody(id: 5))
        }
        _ = await makeService().load(cell)
        try writeManifest(#"{"version":1,"rev":"b","cells":{"401_401":true}}"#)
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.planBody(id: 9)) : .init(status: 500)
        }
        let service = makeService()
        await service.loadNeighboursFromCDN([cell])
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [9])
    }

    /// Named by the list, but R2 can't be reached: the raw copy stays drawn and final, and Overpass isn't asked for it again.
    func testARawCopyStaysWhileThePublishedPlanCantBeReached() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"rev":"a","cells":{}}"#)
        let cell = Cell(row: 402, column: 402)
        CDNStub.respond = { request in
            request.url?.host?.contains("kovamaps.com") == true ? .init(status: 404) : .init(body: Self.overpassBody(id: 5))
        }
        _ = await makeService().load(cell)
        try writeManifest(#"{"version":1,"rev":"b","cells":{"402_402":true}}"#)
        CDNStub.reset()
        let service = makeService()
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [5])
        XCTAssertEqual(overpassCount(), 0)
        CDNStub.respond = { request in request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.planBody(id: 9)) : .init(status: 500) }
        IndoorMapService.now = { Date().addingTimeInterval(IndoorMapService.retryDelay + 1) }
        _ = await service.load(cell)
        let later = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(later, [9], "asked again after the retry delay")
    }

    /// A published cell that changes (a venue added to it) is fetched again at the next publish, once, and one on screen
    /// without waiting for the camera to move.
    func testAPublishedCellIsRefreshedAtTheNextPublish() async throws {
        IndoorMapService.usesManifest = true
        try writeManifest(#"{"version":1,"rev":"a","cells":{"403_403":true}}"#)
        let cell = Cell(row: 403, column: 403), start = Date()
        IndoorMapService.now = { start }
        CDNStub.respond = { request in request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.planBody(id: 1)) : .init(status: 500) }
        let service = makeService(), retried = Retried()
        await service.onRetry { retried.add($0) }
        await service.keepOnScreen([cell], order: 1)
        _ = await service.load(cell)
        _ = await service.load(cell)
        XCTAssertEqual(tilesCount(), 1)

        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"rev":"b","cells":{"403_403":true}}"#) }
            return request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.planBody(id: 2)) : .init(status: 500)
        }
        IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.manifestLifetime + 1) }
        await service.manifestSettled()
        XCTAssertEqual(retried.cells, [cell])
        _ = await service.load(cell)
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [2])
        XCTAssertEqual(tilesCount(), 3, "the first copy, the list and the new copy")
    }

    /// R2 lists the cell but its edge answers 404 when the next publish has it asked for again: the plan on hand stays, in
    /// view or as a neighbor, and isn't swapped for Pages' older copy. R2's new one is taken once it is there (#251).
    func testARefreshR2MissesKeepsThePlanOverAnOlderPagesCopy() async throws {
        for asNeighbor in [false, true] {
            IndoorMapService.usesManifest = true
            IndoorMapService.pagesHedgeDelay = asNeighbor ? savedHedge : 0   // Pages answers first, or is asked after the 404
            let cell = Cell(row: asNeighbor ? 406 : 405, column: 405), start = Date()
            let key = "\(cell.row)_\(cell.column)"
            func load(_ service: IndoorMapService) async -> [Int64] {
                if asNeighbor { await service.loadNeighboursFromCDN([cell]) } else { _ = await service.load(cell) }
                return await service.cachedFeatures(in: [cell]).map(\.id)
            }
            IndoorMapService.now = { start }
            try writeManifest(#"{"version":1,"rev":"a","cells":{"\#(key)":true}}"#)
            CDNStub.respond = { request in request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.planBody(id: 2)) : .init(status: 500) }
            let first = await load(makeService())
            XCTAssertEqual(first, [2])

            try writeManifest(#"{"version":1,"rev":"b","cells":{"\#(key)":true}}"#)
            CDNStub.reset()
            CDNStub.respond = { request in
                request.url?.host == "tiles.kovamaps.com" ? .init(status: 404, delay: asNeighbor ? 0 : 0.2) : .init(body: Self.planBody(id: 1))
            }
            let service = makeService()
            for _ in 0..<2 {
                let ids = await load(service)
                XCTAssertEqual(ids, [2], "not Pages' older copy")
            }
            XCTAssertEqual(tilesCount(), 1, "asked once for now")
            XCTAssertEqual(overpassCount(), 0)
            XCTAssertEqual(IndoorMapService.stored(cell)?.features.map(\.id), [2])
            XCTAssertEqual(IndoorMapService.stored(cell)?.fromPages, false)

            CDNStub.respond = { request in request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.planBody(id: 3)) : .init(body: Self.planBody(id: 1)) }
            IndoorMapService.now = { start.addingTimeInterval(IndoorMapService.missLifetime + 1) }
            let later = await load(service)
            XCTAssertEqual(later, [3], "R2's new copy")
        }
    }

    /// R2 goes on listing the cell and answering 404: once the plan on hand is past its 14 days, a copy Pages published since
    /// is taken, in view or as a neighbor, and one from before isn't. R2's own replaces it when it is back (#255).
    func testAnOldPlanR2KeepsMissingGivesWayToANewerPagesCopy() async throws {
        for asNeighbor in [false, true] {
            IndoorMapService.usesManifest = true
            let cell = Cell(row: asNeighbor ? 409 : 408, column: 408), start = Date()
            func load(_ service: IndoorMapService) async -> [Int64] {
                if asNeighbor { await service.loadNeighboursFromCDN([cell]) } else { _ = await service.load(cell) }
                return await service.cachedFeatures(in: [cell]).map(\.id)
            }
            func answer(rev: String, r2: Int?, pagesPublished: String?) {
                CDNStub.respond = { request in
                    if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"rev":"\#(rev)","cells":{"\#(cell.row)_408":true}}"#) }
                    if request.url?.host == "tiles.kovamaps.com" { return r2.map { .init(body: Self.planBody(id: $0)) } ?? .init(status: 404) }
                    return .init(body: Self.planBody(id: 1), headers: pagesPublished.map { ["Last-Modified": $0] })
                }
            }
            func later(_ days: Double) -> Date { start.addingTimeInterval(days * 24 * 3600) }
            func stamp(_ date: Date) -> String {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(identifier: "GMT")
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
                return formatter.string(from: date)
            }
            IndoorMapService.now = { start }
            try writeManifest(#"{"version":1,"rev":"a","cells":{"\#(cell.row)_408":true}}"#)
            answer(rev: "a", r2: 2, pagesPublished: nil)
            let first = await load(makeService())
            XCTAssertEqual(first, [2])

            for (day, published, expected) in [(13.0, 12.0, Int64(2)), (15, -1, 2), (16, 15, 1)] {
                IndoorMapService.now = { later(day) }
                answer(rev: "day \(day)", r2: nil, pagesPublished: stamp(later(published)))
                let service = makeService()
                _ = await load(service)
                await service.manifestSettled()
                let ids = await load(service)
                XCTAssertEqual(ids, [expected], "day \(day), neighbor \(asNeighbor)")
            }
            XCTAssertEqual(IndoorMapService.stored(cell)?.fromPages, true)
            XCTAssertEqual(overpassCount(), 0)

            IndoorMapService.now = { later(18) }
            answer(rev: "back", r2: 3, pagesPublished: nil)
            let service = makeService()
            _ = await load(service)
            await service.manifestSettled()
            let back = await load(service)
            XCTAssertEqual(back, [3], "R2's copy")
        }
    }

    /// A cell R2's list has dropped is Pages' to answer, as before.
    func testACellR2DroppedComesFromPages() async throws {
        IndoorMapService.usesManifest = true
        let cell = Cell(row: 407, column: 407), start = Date()
        IndoorMapService.now = { start }
        try writeManifest(#"{"version":1,"rev":"a","cells":{"407_407":true}}"#)
        CDNStub.respond = { request in request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.planBody(id: 2)) : .init(status: 500) }
        _ = await makeService().load(cell)
        let expired = start.addingTimeInterval(IndoorMapService.downloadLifetime + 1)
        IndoorMapService.now = { expired }
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"rev":"b","cells":{}}"#) }
            return request.url?.host == "tiles.kovamaps.com" ? .init(status: 404) : .init(body: Self.planBody(id: 1))
        }
        let service = makeService()
        await service.manifestSettled()
        _ = await service.load(cell)
        let ids = await service.cachedFeatures(in: [cell]).map(\.id)
        XCTAssertEqual(ids, [1])
    }

    /// A new install's first cells land moments before the first list does: they aren't fetched twice.
    func testAFirstLaunchsCopiesArentFetchedTwice() async throws {
        IndoorMapService.usesManifest = true
        let cell = Cell(row: 404, column: 404)
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"rev":"a","cells":{"404_404":true}}"#, gate: "list") }
            return request.url?.host == "tiles.kovamaps.com" ? .init(body: Self.planBody(id: 1)) : .init(status: 500)
        }
        let service = makeService()
        _ = await service.load(cell)
        CDNStub.open("list")
        await service.manifestSettled()
        _ = await service.load(cell)
        XCTAssertEqual(tilesCount(), 2, "the cell and the list")
    }

    final class Retried: @unchecked Sendable {
        private let lock = NSLock()
        private var _cells: Set<IndoorMapService.Cell> = []
        var cells: Set<IndoorMapService.Cell> { lock.withLock { _cells } }
        func add(_ new: Set<IndoorMapService.Cell>) { lock.withLock { _cells.formUnion(new) } }
    }

    static func body(id: Int, landside: Bool) -> String {
        #"{"landside":\#(landside),"elements":[{"type":"node","id":\#(id),"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#
    }

    static func poll(timeout: TimeInterval = 4, _ condition: @Sendable () async -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(timeout)
        while ContinuousClock.now < end {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    func testR2ComesBeforeThePagesCopy() {
        XCTAssertEqual(IndoorMapService.r2PlansBaseURL.absoluteString, "https://tiles.kovamaps.com/indoor/v1/")
        XCTAssertEqual(IndoorMapService.publishedPlansBaseURL.absoluteString, "https://kovamaps.com/indoor/",
                       "builds 3 and 4 read the Pages copy: keep it")
    }
}

/// Answers with a status, a body and a delay; nil body fails the connection.
final class CDNStub: URLProtocol {
    /// `trickle`: headers, then a byte every 0.1 s until cancelled. `counted`: in `maxConcurrent`.
    struct Reply {
        var status = 200; var body: String? = nil; var delay: TimeInterval = 0
        var trickle = false; var counted = true
        /// Held until `open(gate)`.
        var gate: String? = nil
        var headers: [String: String]? = nil
    }
    nonisolated(unsafe) private static var openGates: Set<String> = []
    nonisolated(unsafe) private static var allOpen = false
    static func open(_ gate: String) { lock.withLock { _ = openGates.insert(gate) } }
    static func openAll() { lock.withLock { allOpen = true } }
    nonisolated(unsafe) static var respond: (URLRequest) -> Reply = { _ in Reply(status: 500) }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _hosts: [String] = []
    nonisolated(unsafe) private static var running = 0
    nonisolated(unsafe) static var maxConcurrent = 0
    nonisolated(unsafe) private static var _cancelled: [String] = []
    static var hosts: [String] { lock.withLock { _hosts } }
    static var cancelledHosts: [String] { lock.withLock { _cancelled } }

    static func reset() {
        lock.withLock { _hosts = []; _cancelled = []; running = 0; maxConcurrent = 0; openGates = []; allOpen = false }
        respond = { _ in Reply(status: 500) }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CDNStub.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return URLSession(configuration: configuration)
    }

    private var cancelled = false
    private var counted = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.respond(request)
        Self.lock.withLock {
            Self._hosts.append(request.url?.host ?? "")
            if reply.counted {
                Self.running += 1
                Self.maxConcurrent = max(Self.maxConcurrent, Self.running)
                counted = true
            }
        }
        if reply.trickle, let url = request.url {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            func drip() {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [self] in
                    guard !Self.lock.withLock({ cancelled }) else { return }
                    client?.urlProtocol(self, didLoad: Data(" ".utf8))
                    drip()
                }
            }
            drip()
            return
        }
        if let gate = reply.gate {
            DispatchQueue.global().async { [self] in
                while !Self.lock.withLock({ cancelled || Self.allOpen || Self.openGates.contains(gate) }) { usleep(10_000) }
                deliver(reply)
            }
            return
        }
        deliver(reply)
    }

    private func deliver(_ reply: Reply) {
        DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { [self] in
            guard !Self.lock.withLock({ cancelled }) else { return }
            finish()
            guard let url = request.url, reply.status < 500 || reply.body != nil else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((reply.body ?? "").utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private var finishedLoading = false

    private func finish() {
        Self.lock.withLock {
            finishedLoading = true
            if counted { counted = false; Self.running -= 1 }
        }
    }

    override func stopLoading() {
        Self.lock.withLock {
            if !cancelled, counted || !finishedLoading { Self._cancelled.append(request.url?.host ?? "") }
            cancelled = true
        }
        finish()
    }
}
