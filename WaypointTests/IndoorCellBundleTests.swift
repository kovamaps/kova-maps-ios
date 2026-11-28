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

    override func tearDown() {
        IndoorMapService.cacheDirectoryOverride = nil
        IndoorMapService.bundledFromAppOnly = false
        IndoorMapService.publishedDeadline = savedDeadline
        IndoorMapService.pagesHedgeDelay = savedHedge
        IndoorMapService.usesManifest = true
        IndoorMapService.emptyIndexOverride = nil
        IndoorMapService.now = Date.init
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
        let service = IndoorMapService(session: CDNStub.session())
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

    /// A 404 confirms the index; it isn't asked again until the recheck interval has passed.
    func testConfirmedEmptyCellIsNotAskedAgain() async throws {
        let cell = try indexedEmptyCell()
        CDNStub.respond = { _ in .init(status: 404) }
        let service = IndoorMapService(session: CDNStub.session())
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        XCTAssertEqual(CDNStub.hosts, ["tiles.kovamaps.com"], "a 404 skips Pages and Overpass")
        XCTAssertFalse(IndoorMapService.emptyCellCheckIsDue(cell))
        let relaunched = IndoorMapService(session: CDNStub.session())
        await relaunched.loadStoredOnly(cell)
        let ready = await relaunched.hasLoaded(cell, includesLandside: true)
        XCTAssertTrue(ready)
        XCTAssertEqual(CDNStub.hosts.count, 1)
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
        let service = IndoorMapService(session: CDNStub.session())
        let cell = IndoorMapService.Cell(row: 3, column: 3)
        let load = Task { await service.load(cell, includesLandside: true) }
        let drawn = await Self.poll { await service.cachedFeatures(in: [cell]).map(\.id) == [3] }
        XCTAssertTrue(drawn, "the Pages copy is drawn while R2 is still asked")
        let loaded = await load.value
        XCTAssertTrue(loaded)
        XCTAssertFalse(CDNStub.hosts.contains { $0.contains("overpass") })
        let saved = IndoorMapService.stored(cell)
        XCTAssertEqual(saved?.features.map(\.id), [3], "kept for offline")
        XCTAssertLessThan(saved?.savedAt ?? .distantFuture, Date().addingTimeInterval(-IndoorMapService.downloadLifetime),
                          "but saved stale: the next launch asks again")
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
        let service = IndoorMapService(session: CDNStub.session())
        let cell = IndoorMapService.Cell(row: 6, column: 6)
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        let features = await service.cachedFeatures(in: [cell])
        XCTAssertEqual(features.map(\.id), [7])
        XCTAssertEqual(CDNStub.hosts.filter { $0 == "kovamaps.com" }.count, 1)
        let relaunched = IndoorMapService(session: CDNStub.session())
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
        let service = IndoorMapService(session: CDNStub.session())
        let cell = IndoorMapService.Cell(row: 8, column: 8)
        async let first = service.load(cell)
        async let second = service.loadNeighboursFromCDN([cell])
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
        let service = IndoorMapService(session: CDNStub.session())
        let start = ContinuousClock.now
        let result = await service.fetchPublished(.init(row: 9, column: 9), r2Only: true)
        guard case .failed = result else { return XCTFail("\(result)") }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2.5))
        let cancelled = await Self.poll { CDNStub.cancelledHosts.contains("tiles.kovamaps.com") }
        XCTAssertTrue(cancelled)
    }

    /// R2's 404 after Pages was asked: Pages is cancelled and its copy never accepted.
    func testR2NotFoundAfterTheHedgeCancelsPages() async {
        IndoorMapService.pagesHedgeDelay = 0.05
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(status: 404, delay: 0.4)
                : .init(body: Self.body(id: 3, landside: false), delay: 5)
        }
        let service = IndoorMapService(session: CDNStub.session())
        let start = ContinuousClock.now
        let result = await service.fetchPublished(.init(row: 10, column: 10))
        guard case .missing = result else { return XCTFail("\(result)") }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        XCTAssertTrue(CDNStub.hosts.contains("kovamaps.com"), "Pages had been asked")
        let cancelled = await Self.poll { CDNStub.cancelledHosts.contains("kovamaps.com") }
        XCTAssertTrue(cancelled, "and was cancelled")
    }

    /// Both CDNs fail fast: the answer comes back at once, without waiting out the hedge timer.
    func testBothCDNsFailingFastReturnsAtOnce() async {
        IndoorMapService.pagesHedgeDelay = 3
        CDNStub.respond = { _ in .init(status: 503) }
        let service = IndoorMapService(session: CDNStub.session())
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
        let service = IndoorMapService(session: CDNStub.session())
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

    /// An R2 404 means there's no copy anywhere: Pages is skipped and Overpass asked at once.
    func testR2NotFoundSkipsPages() async {
        CDNStub.respond = { request in
            request.url?.host == "tiles.kovamaps.com" ? .init(status: 404)
                : .init(body: #"{"elements":[{"type":"node","id":5,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
        }
        let service = IndoorMapService(session: CDNStub.session())
        let loaded = await service.load(IndoorMapService.Cell(row: 5, column: 5))
        XCTAssertTrue(loaded)
        XCTAssertFalse(CDNStub.hosts.contains("kovamaps.com"), "Pages skipped")
        XCTAssertTrue(CDNStub.hosts.contains { $0.contains("overpass") })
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
        let service = IndoorMapService(session: CDNStub.session())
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
        await service.cancelAll()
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
        let service = IndoorMapService(session: CDNStub.session())
        let model = IndoorViewModel(service: service)
        // Seattle–Tacoma's terminal, in the centre cell's neighbourhood.
        let center = CLLocationCoordinate2D(latitude: (Double(centre.row) + 0.5) * IndoorMapService.cellSize,
                                            longitude: (Double(centre.column) + 0.5) * IndoorMapService.cellSize)
        model.cameraChanged(center: center, distance: 600)
        let drawn = await Self.poll(timeout: 8) { await MainActor.run { !model.features.isEmpty } }
        XCTAssertTrue(drawn, "a neighbour's plan shows while the centre is stalled")
        model.cameraChanged(center: center, distance: 50_000)
        await service.cancelAll()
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
        let service = IndoorMapService(session: CDNStub.session())
        _ = await service.load(stale)
        _ = await service.load(fresh)
        XCTAssertEqual(CDNStub.hosts, ["tiles.kovamaps.com"], "only the expired one is asked")
        let start = Date()
        IndoorMapService.now = { start.addingTimeInterval(31 * 86_400) }
        let due = await service.hasLoaded(fresh)
        XCTAssertFalse(due, "a month later in the same session, the revisit finds it due")
        _ = await service.load(fresh)
        XCTAssertEqual(CDNStub.hosts.count, 2)
    }

    /// A fresh install doesn't ask about every indexed cell: the 30 days run from the index's build.
    func testFirstCheckWaitsForTheIndexBuildDate() async {
        injectIndex(["22_22"], built: Date().addingTimeInterval(-86_400))
        let service = IndoorMapService(session: CDNStub.session())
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
        let service = IndoorMapService(session: CDNStub.session())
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
        let service = IndoorMapService(session: CDNStub.session())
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
            default: .init(body: #"{"elements":[{"type":"node","id":2,"lat":0,"lon":0,"tags":{"amenity":"parking"}}]}"#)
            }
        }
        let service = IndoorMapService(session: CDNStub.session())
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

    /// A neighbour R2 answers 404 for isn't asked again for a while; one that got a 5xx is.
    func testNeighbourMissesAreRememberedAndFailuresRetried() async {
        let missing = IndoorMapService.Cell(row: 30, column: 30), broken = IndoorMapService.Cell(row: 31, column: 31)
        CDNStub.respond = { request in
            request.url?.lastPathComponent == "indoor_30_30.json" ? .init(status: 404) : .init(status: 503)
        }
        let service = IndoorMapService(session: CDNStub.session())
        await service.loadNeighboursFromCDN([missing, broken])
        let first = CDNStub.hosts.count
        XCTAssertEqual(first, 3, "R2 for both, Pages for the failed one")
        await service.loadNeighboursFromCDN([missing, broken])
        XCTAssertEqual(CDNStub.hosts.count, first + 2, "only the failed one is asked again")
        let missingDrawn = await service.cachedFeatures(in: [missing, broken])
        XCTAssertTrue(missingDrawn.isEmpty)
    }

    /// With R2's list on hand, a cell missing from it is never asked about, and an empty one isn't
    /// fetched as a neighbour.
    func testManifestSkipsCellsR2DoesNotCarry() async {
        IndoorMapService.usesManifest = true
        CDNStub.respond = { request in
            if request.url?.lastPathComponent == "index.json" { return .init(body: #"{"version":1,"cells":{"40_40":true,"41_41":false}}"#) }
            return .init(body: Self.body(id: 4, landside: true))
        }
        let service = IndoorMapService(session: CDNStub.session())
        await service.manifestSettled()
        CDNStub.reset()
        CDNStub.respond = { _ in .init(body: Self.body(id: 4, landside: true)) }
        await service.loadNeighboursFromCDN([.init(row: 40, column: 40), .init(row: 41, column: 41), .init(row: 42, column: 42)])
        XCTAssertEqual(CDNStub.hosts, ["tiles.kovamaps.com"], "only the listed, non-empty cell")
        let relaunched = IndoorMapService(session: CDNStub.session())
        await relaunched.manifestSettled()
        XCTAssertEqual(CDNStub.hosts.count, 1, "the saved list is used for a day")
    }

    // MARK: Helpers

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
    }
    nonisolated(unsafe) static var respond: (URLRequest) -> Reply = { _ in Reply(status: 500) }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _hosts: [String] = []
    nonisolated(unsafe) private static var running = 0
    nonisolated(unsafe) static var maxConcurrent = 0
    nonisolated(unsafe) private static var _cancelled: [String] = []
    static var hosts: [String] { lock.withLock { _hosts } }
    static var cancelledHosts: [String] { lock.withLock { _cancelled } }

    static func reset() {
        lock.withLock { _hosts = []; _cancelled = []; running = 0; maxConcurrent = 0 }
        respond = { _ in Reply(status: 500) }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CDNStub.self]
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
        DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { [self] in
            guard !Self.lock.withLock({ cancelled }) else { return }
            finish()
            guard let url = request.url, reply.status < 500 || reply.body != nil else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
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
