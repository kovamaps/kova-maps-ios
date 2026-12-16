import XCTest
@testable import Waypoint

final class RoadworkRetryTests: XCTestCase {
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
