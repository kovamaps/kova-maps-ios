import XCTest
@testable import Waypoint

final class RoadworkRetryTests: XCTestCase {
    func testUndatedClosureExpiresDespiteRepeatedFallback() throws {
        let start = Date()
        let closure = RoadworkEvent(id: "feed:1", kind: .closure, title: "", description: "",
                                    roadName: "", coordinate: .init(), startDate: nil, endDate: nil, source: "feed")
        let snapshot = RoadworkSnapshot(url: "feed", fetchedAt: start, events: [closure])
        let fallback = try XCTUnwrap(snapshot.near(.init(), now: start.addingTimeInterval(86_399)))
        XCTAssertEqual(fallback.events.count, 1)
        XCTAssertTrue(fallback.active(at: start.addingTimeInterval(86_400)).isEmpty)
        XCTAssertNil(fallback.near(.init(), now: start.addingTimeInterval(86_401)))
    }

    private func feed(_ url: String, at time: TimeInterval = 0, ids: [String] = ["a"]) -> RoadworkSnapshot {
        RoadworkSnapshot(url: url, fetchedAt: Date(timeIntervalSince1970: time), events: ids.map {
            RoadworkEvent(id: $0, kind: .closure, title: "", description: "", roadName: "", coordinate: .init(),
                          startDate: nil, endDate: nil, source: url)
        })
    }

    func testAParsedFeedAnswersOnlyForItsOwnDownload() {
        var parsed = RoadworkParsedFeeds()
        parsed.keep(feed("one", at: 100))
        XCTAssertNotNil(parsed.feed("one", storedAt: Date(timeIntervalSince1970: 100)))
        XCTAssertNil(parsed.feed("two", storedAt: Date(timeIntervalSince1970: 100)))
        XCTAssertNil(parsed.feed("one", storedAt: Date(timeIntervalSince1970: 700)), "A newer download is parsed")
        XCTAssertTrue(parsed.feeds.isEmpty, "and the old one isn't kept")
    }

    func testParsedFeedsAreBounded() {
        var parsed = RoadworkParsedFeeds()
        for index in 0..<RoadworkParsedFeeds.maximumFeeds { parsed.keep(feed("\(index)")) }
        XCTAssertNotNil(parsed.feed("0", storedAt: Date(timeIntervalSince1970: 0)))
        parsed.keep(feed("new"))
        XCTAssertEqual(parsed.feeds.count, RoadworkParsedFeeds.maximumFeeds)
        XCTAssertFalse(parsed.feeds.contains { $0.url == "1" }, "The least recently used goes")
        XCTAssertTrue(parsed.feeds.contains { $0.url == "0" })
        parsed.keep(feed("huge", ids: (0...RoadworkParsedFeeds.maximumEvents).map(String.init)))
        XCTAssertTrue(parsed.feeds.isEmpty, "One too big to keep isn't kept")
    }

    func testAListWithAsManyButOtherEventsIsAChange() {
        XCTAssertTrue(RoadworkService.isSameList([feed("one", ids: ["a", "b"])], [feed("one", ids: ["a", "b"])]))
        XCTAssertFalse(RoadworkService.isSameList([feed("one", ids: ["a", "b"])], [feed("one", ids: ["a", "c"])]))
        XCTAssertFalse(RoadworkService.isSameList([feed("one", at: 1)], [feed("one", at: 2)]), "A new download")
    }

    func testBackoffStopsAtFeedLifetime() {
        var retry = RoadworkRetry()
        var now = Date(timeIntervalSince1970: 0)
        for seconds in [30, 60, 120, 240, 480, 600, 600] {
            retry.failed(at: now)
            XCTAssertEqual(retry.nextAttempt.timeIntervalSince(now), Double(seconds))
            now = retry.nextAttempt
        }
    }
}
