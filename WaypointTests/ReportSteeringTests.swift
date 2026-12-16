import CoreLocation
import XCTest
@testable import Waypoint

final class ReportSteeringTests: XCTestCase {
    func testSteering() {
        func steers(_ kind: ReportedIncident.Kind, mine: Bool = false, count: Int? = nil) -> Bool {
            ReportedIncident(kind: kind, coordinate: .init(), isMine: mine, reporterCount: count).steersRoutes
        }
        XCTAssertTrue(steers(.hazard, mine: true))
        XCTAssertFalse(steers(.hazard))
        XCTAssertFalse(steers(.roadClosed, count: 1))
        XCTAssertTrue(steers(.accident, count: 2))
        XCTAssertFalse(steers(.speedTrap, mine: true, count: 3))
        XCTAssertFalse(steers(.slowTraffic, count: 2))
    }
}
