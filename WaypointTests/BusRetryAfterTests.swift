import Synchronization
import XCTest
@testable import Waypoint

/// `Retry-After` on `POST /mta/bus-arrivals`: one wait, shared by every screen that asks for buses.
@MainActor
final class BusRetryAfterTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_798_696_628)

    override func setUp() async throws {
        GoogleProxy.resetBusWaits()
        BusStub.reset()
    }

    override func tearDown() async throws {
        GoogleProxy.resetBusWaits()
        BusStub.reset()
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BusStub.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return URLSession(configuration: configuration)
    }

    private func refusal(_ status: Int, _ retryAfter: String?) -> HTTPURLResponse {
        HTTPURLResponse(url: GoogleProxy.test.baseURL, statusCode: status, httpVersion: nil,
                        headerFields: retryAfter.map { ["Retry-After": $0] })!
    }

    private func isWaiting(_ stop: String = "MTA_1", after seconds: TimeInterval) -> Bool {
        GoogleProxy.isBusWaiting(line: "M15", stopID: stop, now: now.addingTimeInterval(seconds))
    }

    private func hold(_ status: Int, _ retryAfter: String?) {
        GoogleProxy.holdBuses(line: "M15", stopID: "MTA_1", after: refusal(status, retryAfter), now: now)
    }

    private func ask(_ proxy: GoogleProxy = .test, stop: String = "MTA_1", over session: URLSession) async -> GoogleProxy.BusAnswer? {
        try? await proxy.busArrivals(line: "M15", stopID: stop, session: session)
    }

    // MARK: How long

    func testTheWaitIsTheServersAndThenEnds() {
        hold(503, "60")
        XCTAssertTrue(isWaiting(after: 59))
        XCTAssertFalse(isWaiting(after: 60))
    }

    func testTheWaitIsAnHourAtMost() {
        for header in ["3600", "86400", "inf"] {
            GoogleProxy.resetBusWaits()
            hold(503, header)
            XCTAssertTrue(isWaiting(after: 3599), header)
            XCTAssertFalse(isWaiting(after: 3600), header)
        }
    }

    func testNoUsableHeaderMeansNoWait() {
        for header in [nil, "", "0", "-5", "soon", "nan"] {
            hold(503, header)
            XCTAssertFalse(isWaiting(after: 0), header ?? "none")
        }
    }

    func testAShorterRefusalLandingLateDoesNotCutTheWait() {
        hold(503, "3600")
        hold(503, "60")
        XCTAssertTrue(isWaiting(after: 61))
    }

    // MARK: Who waits

    func testABusyServerHoldsEveryStopButAFailedRequestOnlyItsOwn() {
        for status in [429, 503] {
            GoogleProxy.resetBusWaits()
            hold(status, "60")
            XCTAssertTrue(isWaiting("MTA_2", after: 1), "\(status)")
        }
        GoogleProxy.resetBusWaits()
        hold(502, "30")
        XCTAssertTrue(isWaiting("MTA_1", after: 1))
        XCTAssertFalse(isWaiting("MTA_2", after: 1))
    }

    /// The Departures board asks about "401921", the trip card and its sheet about "MTA_401921".
    func testBothSpellingsOfAStopShareItsWait() {
        for (refused, other) in [("401921", "MTA_401921"), ("MTA_401921", "401921")] {
            GoogleProxy.resetBusWaits()
            GoogleProxy.holdBuses(line: "M15", stopID: refused, after: refusal(502, "30"), now: now)
            XCTAssertTrue(isWaiting(refused, after: 1), refused)
            XCTAssertTrue(isWaiting(other, after: 1), other)
            XCTAssertFalse(isWaiting("401922", after: 1))
        }
    }

    /// The board's own path, held by the 502 the trip card got for the same stop.
    func testTheDeparturesBoardWaitsWithTheTripCard() async {
        let reads = Reads()
        let proxy = GoogleProxy(baseURL: URL(string: "https://kova.invalid/proxy")!, anonKey: "anon-key",
                                accessToken: { reads.count.withLock { $0 += 1 }; return nil }, installID: { nil })
        GoogleProxy.holdBuses(line: "M15", stopID: "MTA_401921", after: refusal(502, "30"))
        let stop = NearbyTransit.Stop(id: "401921", name: "2 Av & E 87 St", meters: 0, lines: ["M15"], bus: true)
        let board = await NearbyTransit.load(stop: stop, line: "M15", proxy: proxy)
        XCTAssertEqual(board, .unavailable)
        XCTAssertEqual(reads.count.withLock { $0 }, 0, "nothing was about to be sent")
    }

    /// Another screen is refused while this one is still reading its token.
    func testAWaitThatStartsWhileTheTokenIsReadStopsTheRequest() async {
        let session = session()
        defer { session.invalidateAndCancel() }
        let refused = refusal(503, "60")
        let proxy = GoogleProxy(baseURL: GoogleProxy.test.baseURL, anonKey: "anon-key", accessToken: {
            GoogleProxy.holdBuses(line: "B43", stopID: "MTA_9", after: refused)
            return nil
        }, installID: { nil })
        let answer = await ask(proxy, over: session)
        XCTAssertNil(answer)
        XCTAssertEqual(BusStub.asked, 0)
    }

    func testARefusalStopsTheNextRequests() async {
        let session = session()
        defer { session.invalidateAndCancel() }
        BusStub.reply(503, ["Retry-After": "60"])
        let refused = await ask(over: session)
        XCTAssertNil(refused)
        XCTAssertEqual(BusStub.asked, 1)
        BusStub.reply(200)
        let same = await ask(over: session), other = await ask(stop: "MTA_2", over: session)
        XCTAssertNil(same)
        XCTAssertNil(other)
        XCTAssertEqual(BusStub.asked, 1, "nothing is sent during the wait")
        GoogleProxy.resetBusWaits()
        let after = await ask(over: session)
        XCTAssertNotNil(after, "asked again once it is over")
        XCTAssertEqual(BusStub.asked, 2)
    }

    func testARefusalWithoutTheHeaderIsAskedAgain() async {
        let session = session()
        defer { session.invalidateAndCancel() }
        BusStub.reply(503)
        _ = await ask(over: session)
        _ = await ask(over: session)
        XCTAssertEqual(BusStub.asked, 2)
    }

    func testDirectBuildsNeitherSetNorKeepTheWait() async {
        let session = session()
        defer { session.invalidateAndCancel() }
        BusStub.reply(503, ["Retry-After": "60"])
        _ = await ask(.directTest, over: session)
        XCTAssertFalse(GoogleProxy.isBusWaiting(line: "M15", stopID: "MTA_1"))
        GoogleProxy.holdBuses(line: "M15", stopID: "MTA_1", after: refusal(503, "60"))
        BusStub.reply(200)
        let answer = await ask(.directTest, over: session)
        XCTAssertNotNil(answer)
        XCTAssertEqual(BusStub.asked, 2)
    }

    /// The card and its sheet each have a service of their own; the token is read only for a
    /// request that is about to go out, so it shows whether either would have asked. The host
    /// can't exist, so the one that does ask reaches nobody.
    func testTheCardAndItsSheetShareOneWait() async {
        let reads = Reads()
        let proxy = GoogleProxy(baseURL: URL(string: "https://kova.invalid/proxy")!, anonKey: "anon-key",
                                accessToken: { reads.count.withLock { $0 += 1 }; return nil }, installID: { nil })
        let card = MTABusRealtimeService(proxy: proxy), sheet = MTABusRealtimeService(proxy: proxy)
        GoogleProxy.holdBuses(line: "M15", stopID: "MTA_wait", after: refusal(503, "60"))
        for service in [card, sheet] {
            let freshFor = await service.load(line: "M15", boardingStopID: "MTA_wait", force: true)
            XCTAssertNil(freshFor)
        }
        XCTAssertEqual(reads.count.withLock { $0 }, 0)
        GoogleProxy.resetBusWaits()
        _ = await card.load(line: "M15", boardingStopID: "MTA_wait", force: true)
        XCTAssertEqual(reads.count.withLock { $0 }, 1, "and asks again after it")
    }
}

private final class Reads: Sendable {
    let count = Mutex(0)
}

/// Answers every request with one status and set of headers, and counts them.
private final class BusStub: URLProtocol {
    private static let state = Mutex<(status: Int, headers: [String: String], asked: Int)>((200, [:], 0))

    static var asked: Int { state.withLock { $0.asked } }
    static func reset() { state.withLock { $0 = (200, [:], 0) } }
    static func reply(_ status: Int, _ headers: [String: String] = [:]) {
        state.withLock { $0.status = status; $0.headers = headers }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, headers) = Self.state.withLock { state in
            state.asked += 1
            return (state.status, state.headers)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
