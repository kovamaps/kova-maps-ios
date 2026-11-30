import XCTest
@testable import Waypoint

/// Ending the app while it still runs in the background: phone only (a drive just ended and the
/// app swiped away) and with a car connected. Both must save, then end without `exit()`'s
/// destructors, which race Mapbox's worker threads (see `ProcessExit`).
final class ProcessExitTests: XCTestCase {
    private func run(carConnected: Bool) -> (steps: [String], status: Int32?) {
        var steps: [String] = []
        var status: Int32?
        ProcessExit.finish(carConnected: carConnected,
                           markClean: { steps.append("markClean") },
                           flush: { steps.append("flush") },
                           terminate: { steps.append("terminate"); status = $0 })
        return (steps, status)
    }

    func testPhoneOnlySavesThenEndsCleanly() {
        let result = run(carConnected: false)
        XCTAssertEqual(result.steps, ["markClean", "flush", "terminate"])
        XCTAssertEqual(result.status, 0)
    }

    func testWithACarConnectedSavesThenEndsCleanly() {
        let result = run(carConnected: true)
        XCTAssertEqual(result.steps, ["markClean", "flush", "terminate"])
        XCTAssertEqual(result.status, 0)
    }

    func testTerminatesExactlyOnce() {
        var calls = 0
        ProcessExit.finish(carConnected: true, markClean: {}, flush: {}, terminate: { _ in calls += 1 })
        XCTAssertEqual(calls, 1)
    }
}
