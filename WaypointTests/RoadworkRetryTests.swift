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
