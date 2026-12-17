import CoreLocation
import XCTest
@testable import Waypoint

final class ReportSteeringTests: XCTestCase {
    func testExpiredReportsCannotSteer() {
        for mine in [true, false] {
            let report = ReportedIncident(kind: .roadClosed, coordinate: .init(),
                                          reportedAt: Date().addingTimeInterval(-ReportedIncident.lifetime - 1),
                                          isMine: mine, reporterCount: 3)
            XCTAssertFalse(report.steersRoutes)
        }
    }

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
