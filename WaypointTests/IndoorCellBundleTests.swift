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
        CDNStub.reset()
    }

    override func tearDown() {
        IndoorMapService.cacheDirectoryOverride = nil
        IndoorMapService.bundledFromAppOnly = false
        IndoorMapService.publishedDeadline = savedDeadline
        IndoorMapService.pagesHedgeDelay = savedHedge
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

    /// R2 hangs: Pages is asked after the hedge delay and its copy wins, well inside the deadline.
    func testSlowR2FallsBackToPagesQuickly() async {
        IndoorMapService.pagesHedgeDelay = 0.2
        IndoorMapService.publishedDeadline = 3
        CDNStub.respond = { request in
            switch request.url?.host {
            case "tiles.kovamaps.com": .init(status: 200, body: #"{"elements":[]}"#, delay: 10)
            case "kovamaps.com": .init(body: #"{"landside":true,"elements":[{"type":"node","id":3,"lat":0,"lon":0,"tags":{"shop":"gift","level":"1"}}]}"#)
            default: .init(status: 500)
            }
        }
        let service = IndoorMapService(session: CDNStub.session())
        let cell = IndoorMapService.Cell(row: 3, column: 3)
        let start = Date()
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        let features = await service.cachedFeatures(in: [cell])
        XCTAssertEqual(features.map(\.id), [3])
        XCTAssertFalse(CDNStub.hosts.contains { $0.contains("overpass") })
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

    /// Cold cache, production layout (only the core bundled): Seattle's venue spans its nine cells,
    /// and every one of them comes in from R2 — Overpass is never asked.
    func testColdCacheVenueOutsideCoreLoadsWholeFromR2() async throws {
        IndoorMapService.bundledFromAppOnly = true
        let centre = IndoorMapService.Cell(row: 7907, column: -20384)
        let cells = [centre] + IndoorMapService.neighbours(of: centre)
        let testBundle = Bundle(for: Self.self)
        CDNStub.respond = { request in
            guard request.url?.host == "tiles.kovamaps.com",
                  let name = request.url?.deletingPathExtension().lastPathComponent,
                  let url = testBundle.url(forResource: name, withExtension: "json"),
                  let body = try? String(contentsOf: url, encoding: .utf8) else { return .init(status: 404) }
            return .init(body: body)
        }
        var expected = 0
        for cell in cells {
            XCTAssertNil(IndoorMapService.stored(cell), "nothing on hand")
            let url = try XCTUnwrap(testBundle.url(forResource: "indoor_\(cell.row)_\(cell.column)", withExtension: "json"))
            expected += try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).features.count
        }
        let service = IndoorMapService(session: CDNStub.session())
        _ = await service.load(centre)
        await service.loadNeighboursFromCDN(Array(cells.dropFirst()))
        let features = await service.cachedFeatures(in: cells)
        XCTAssertGreaterThan(expected, 0)
        XCTAssertEqual(features.count, expected, "every cell of the venue is drawn")
        XCTAssertFalse(CDNStub.hosts.contains { $0.contains("overpass") })
        XCTAssertLessThanOrEqual(CDNStub.maxConcurrent, 4, "bounded: three neighbours at a time")
    }

    func testR2ComesBeforeThePagesCopy() {
        XCTAssertEqual(IndoorMapService.r2PlansBaseURL.absoluteString, "https://tiles.kovamaps.com/indoor/v1/")
        XCTAssertEqual(IndoorMapService.publishedPlansBaseURL.absoluteString, "https://kovamaps.com/indoor/",
                       "builds 3 and 4 read the Pages copy: keep it")
    }
}

/// Answers with a status, a body and a delay; nil body fails the connection.
final class CDNStub: URLProtocol {
    struct Reply { var status = 200; var body: String? = nil; var delay: TimeInterval = 0 }
    nonisolated(unsafe) static var respond: (URLRequest) -> Reply = { _ in Reply(status: 500) }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _hosts: [String] = []
    nonisolated(unsafe) private static var running = 0
    nonisolated(unsafe) static var maxConcurrent = 0
    static var hosts: [String] { lock.withLock { _hosts } }

    static func reset() {
        lock.withLock { _hosts = []; running = 0; maxConcurrent = 0 }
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
            Self.running += 1
            Self.maxConcurrent = max(Self.maxConcurrent, Self.running)
        }
        counted = true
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

    private func finish() {
        Self.lock.withLock { if counted { counted = false; Self.running -= 1 } }
    }

    override func stopLoading() {
        Self.lock.withLock { cancelled = true }
        finish()
    }
}
