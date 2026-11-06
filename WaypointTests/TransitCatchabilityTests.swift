import XCTest
@testable import Waypoint

final class TransitCatchabilityTests: XCTestCase {
    func testSkipsTrainWithoutPlatformBuffer() {
        XCTAssertEqual(TransitCatchability.message(walkMinutes: 5, departures: [6, 9, 12]),
                       "Leave now · catch the train in 9 min (5 min walk + 2 min to enter)")
    }

    func testNoReachableListedTrain() {
        XCTAssertEqual(TransitCatchability.message(walkMinutes: 8, departures: [2, 6]),
                       "No listed train allows time to walk to the platform")
    }

    func testNoPredictionMakesNoClaim() {
        XCTAssertNil(TransitCatchability.message(walkMinutes: 5, departures: []))
        XCTAssertNil(TransitCatchability.message(walkMinutes: -1, departures: [10]))
    }
}
