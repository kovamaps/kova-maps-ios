import XCTest
@testable import Waypoint

final class TransitCatchabilityTests: XCTestCase {
    func testSkipsTrainWithoutPlatformBuffer() {
        XCTAssertEqual(TransitCatchability.message(walkMinutes: 5, departures: [6, 9, 12]),
                       "Leave now · catch the train in 9 min (5 min walk + 2 min to enter)")
    }

    func testNoReachableListedTrain() {
        XCTAssertEqual(TransitCatchability.message(walkMinutes: 8, departures: [2, 6]),
                       "Next catchable train isn't listed yet")
    }

    func testNoPredictionMakesNoClaim() {
        XCTAssertNil(TransitCatchability.message(walkMinutes: 5, departures: []))
        XCTAssertNil(TransitCatchability.message(walkMinutes: -1, departures: [10]))
    }

    /// A trip that starts at the station: no walk, only the two minutes to get in.
    func testNoWalkFirstNeedsOnlyTheTimeToEnter() {
        XCTAssertEqual(TransitCatchability.message(walkMinutes: 0, departures: [1, 3, 9]),
                       "Leave now · catch the train in 3 min (2 min to enter)")
    }
}

