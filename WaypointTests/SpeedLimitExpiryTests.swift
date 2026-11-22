import CoreLocation
import XCTest
@testable import Waypoint

/// The speed-limit sign's expiry, with a stepped clock.
@MainActor
final class SpeedLimitExpiryTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var service: SpeedLimitService!
    private var t0 = Date(timeIntervalSince1970: 1_000_000)

    override func setUp() async throws {
        service = SpeedLimitService(matchingToken: "")
        service.now = { [unowned self] in self.clock }
    }

    private func fix(_ metresNorth: Double, at seconds: Double, speed: Double) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: 28.4 + metresNorth / 111_320, longitude: -81.3),
                   altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: speed,
                   timestamp: t0.addingTimeInterval(seconds))
    }

    /// Drives north at `speed` m/s for `seconds`, one fix a second, from `start` metres.
    private func drive(from start: Double, seconds: Int, speed: Double, startTime: Double) {
        for i in 0...seconds {
            clock = t0.addingTimeInterval(startTime + Double(i))
            service.expireIfUnconfirmed(at: fix(start + Double(i) * speed, at: startTime + Double(i), speed: speed))
        }
    }

    func testStoppedNeverExpires() {
        service.setLimitForTesting(40)
        for i in 0...120 {
            clock = t0.addingTimeInterval(Double(i))
            // Jitter of 3 m back and forth, speed reported 0.
            service.expireIfUnconfirmed(at: fix(i % 2 == 0 ? 0 : 3, at: Double(i), speed: 0))
        }
        XCTAssertEqual(service.speedLimitKph, 40)
    }

    func testHighwayNotClearedBefore25Seconds() {
        service.setLimitForTesting(100)
        drive(from: 0, seconds: 20, speed: 36, startTime: 0)   // 720 m in 20 s
        XCTAssertEqual(service.speedLimitKph, 100)
    }

    func testClearedAfter400mAnd25s() {
        service.setLimitForTesting(100)
        drive(from: 0, seconds: 30, speed: 36, startTime: 0)
        XCTAssertNil(service.speedLimitKph)
    }

    func testOutOfOrderFixChangesNothing() {
        service.setLimitForTesting(60)
        clock = t0.addingTimeInterval(10)
        service.expireIfUnconfirmed(at: fix(0, at: 10, speed: 20))
        // An older fix 500 m away arrives late.
        service.expireIfUnconfirmed(at: fix(500, at: 9, speed: 20))
        XCTAssertEqual(service.speedLimitKph, 60)
    }

    func testOlderFixIsRejected() {
        clock = t0.addingTimeInterval(10)
        XCTAssertTrue(service.expireIfUnconfirmed(at: fix(0, at: 10, speed: 20)))
        XCTAssertTrue(service.expireIfUnconfirmed(at: fix(0, at: 10, speed: 20)), "the same fix again is still taken")
        XCTAssertFalse(service.expireIfUnconfirmed(at: fix(300, at: 9, speed: 20)))
    }

    func testFixMinutesOldIsRejected() {
        clock = t0.addingTimeInterval(300)
        XCTAssertFalse(service.expireIfUnconfirmed(at: fix(0, at: 0, speed: 20)))
    }

    func testJumpDoesNotClearTheSign() {
        service.setLimitForTesting(60)
        clock = t0
        service.expireIfUnconfirmed(at: fix(0, at: 0, speed: 20))
        clock = t0.addingTimeInterval(1)
        service.expireIfUnconfirmed(at: fix(2_000, at: 1, speed: 20))
        XCTAssertEqual(service.speedLimitKph, 60)
    }

    func testFutureStampedFixIsRejected() {
        clock = t0
        XCTAssertFalse(service.expireIfUnconfirmed(at: fix(0, at: 60, speed: 20)))
    }

    func testSecondJumpInCooldownStillOwesALookup() {
        service.setLimitForTesting(60)
        clock = t0
        service.expireIfUnconfirmed(at: fix(0, at: 0, speed: 0))
        clock = t0.addingTimeInterval(1)
        service.expireIfUnconfirmed(at: fix(120, at: 1, speed: 0))    // jump, re-ask now
        clock = t0.addingTimeInterval(2)
        service.expireIfUnconfirmed(at: fix(0, at: 2, speed: 0))      // jump back, in cooldown
        XCTAssertTrue(service.jumpReaskPendingForTesting)
        clock = t0.addingTimeInterval(13)
        service.expireIfUnconfirmed(at: fix(0, at: 13, speed: 0))     // cooldown over: paid
        XCTAssertFalse(service.jumpReaskPendingForTesting)
        // The sign stayed up throughout: a jump is not a reason to clear it.
        XCTAssertEqual(service.speedLimitKph, 60)
    }

    func testClockFaultRecoveryLetsTheSignExpireOnTime() {
        // A fix stamped 10 minutes ahead is taken while the clock says so, then the clock
        // steps back. The next good fix recovers, and the sign still expires on time.
        clock = t0.addingTimeInterval(600)
        service.expireIfUnconfirmed(at: fix(0, at: 600, speed: 30))
        service.setLimitForTesting(50)
        clock = t0
        XCTAssertTrue(service.expireIfUnconfirmed(at: fix(0, at: 0, speed: 30)))
        drive(from: 0, seconds: 30, speed: 30, startTime: 1)
        XCTAssertNil(service.speedLimitKph)
    }

    func testResetClearsJumpDebt() {
        clock = t0
        service.expireIfUnconfirmed(at: fix(0, at: 0, speed: 0))
        clock = t0.addingTimeInterval(1)
        service.expireIfUnconfirmed(at: fix(150, at: 1, speed: 0))
        clock = t0.addingTimeInterval(2)
        service.expireIfUnconfirmed(at: fix(0, at: 2, speed: 0))
        service.reset()
        XCTAssertFalse(service.jumpReaskPendingForTesting)
    }

    // MARK: Parallel roads

    private func northSouthLine(metresEast: Double) -> [CLLocationCoordinate2D] {
        let lon = -81.3 + metresEast / (111_320 * cos(28.4 * .pi / 180))
        return [CLLocationCoordinate2D(latitude: 28.399, longitude: lon), CLLocationCoordinate2D(latitude: 28.401, longitude: lon)]
    }

    func testAuthoritativeHighwayBesideDoesNotOverrideFrontageRoad() {
        let car = CLLocationCoordinate2D(latitude: 28.4, longitude: -81.3)
        let table = [
            SpeedLimitService.RoadSegment(coordinates: northSouthLine(metresEast: 0), kph: 40, isAuthoritative: false),
            SpeedLimitService.RoadSegment(coordinates: northSouthLine(metresEast: 20), kph: 100, isAuthoritative: true),
        ]
        XCTAssertEqual(service.localLimitForTesting(table: table, at: car), 40)
    }

    func testAuthoritativeWinsForTheSameRoad() {
        let car = CLLocationCoordinate2D(latitude: 28.4, longitude: -81.3)
        let table = [
            SpeedLimitService.RoadSegment(coordinates: northSouthLine(metresEast: 1), kph: 40, isAuthoritative: false),
            SpeedLimitService.RoadSegment(coordinates: northSouthLine(metresEast: 4), kph: 45, isAuthoritative: true),
        ]
        XCTAssertEqual(service.localLimitForTesting(table: table, at: car), 45)
    }

    func testLiveLookupTakesTheRoadUnderTheCar() {
        // Residential road under the car, motorway 20 m away.
        XCTAssertEqual(SpeedLimitService.pickLiveRoad([(1, 1, 40), (20, 6, 105)])?.kph, 40)
        // At a junction both are under the car: the bigger road.
        XCTAssertEqual(SpeedLimitService.pickLiveRoad([(1, 1, 40), (3, 6, 105)])?.kph, 105)
    }

    func testUnfitFixesStillLetTheSignExpire() {
        // Build 74's Florida drive: every fix after the first was rejected, and the airport's
        // 15 mph stayed up on the interstate for the whole trip.
        service.setLimitForTesting(24)
        for i in 1...60 {
            clock = t0.addingTimeInterval(Double(i))
            let poor = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 28.4 + Double(i) * 27 / 111_320, longitude: -81.3),
                                  altitude: 0, horizontalAccuracy: 150, verticalAccuracy: 5, course: 0, speed: 27,
                                  timestamp: t0.addingTimeInterval(Double(i)))
            XCTAssertFalse(service.expireIfUnconfirmed(at: poor))
        }
        XCTAssertNil(service.speedLimitKph)
    }

    func testMatchedFixWithModestAccuracyIsTaken() {
        clock = t0
        let fix = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 28.4, longitude: -81.3), altitude: 0,
                             horizontalAccuracy: 65, verticalAccuracy: 5, course: 0, speed: 27, timestamp: t0)
        XCTAssertTrue(service.expireIfUnconfirmed(at: fix))
    }
}
