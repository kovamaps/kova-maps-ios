import CoreLocation
import XCTest
@testable import Waypoint

final class WeatherScheduleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let here = CLLocation(latitude: 40.75, longitude: -73.98)

    func testOneRequestAtATimeAndNoneOffline() {
        var schedule = WeatherSchedule()
        XCTAssertFalse(schedule.isDue(at: start, location: here, isConnected: false))
        XCTAssertTrue(schedule.isDue(at: start, location: here, isConnected: true))
        schedule.began()
        XCTAssertFalse(schedule.isDue(at: start.addingTimeInterval(3_600), location: here, isConnected: true))
    }

    func testFailuresWaitLongerUpToTenMinutes() {
        var schedule = WeatherSchedule()
        var now = start
        for delay in [20.0, 40, 80, 160, 320, 600, 600] {
            schedule.began()
            schedule.finished(at: now, location: here, succeeded: false)
            XCTAssertFalse(schedule.isDue(at: now.addingTimeInterval(delay - 1), location: here, isConnected: true))
            now = now.addingTimeInterval(delay)
            XCTAssertTrue(schedule.isDue(at: now, location: here, isConnected: true))
        }
    }

    func testTheConnectionReturningEndsTheWait() {
        var schedule = WeatherSchedule()
        schedule.began()
        schedule.finished(at: start, location: here, succeeded: false)
        schedule.connectionReturned()
        XCTAssertTrue(schedule.isDue(at: start, location: here, isConnected: true))
    }

    func testAReadingLastsHalfAnHourOrTenKilometres() {
        var schedule = WeatherSchedule()
        schedule.began()
        schedule.finished(at: start, location: here, succeeded: true)
        XCTAssertFalse(schedule.isDue(at: start.addingTimeInterval(1_799), location: here, isConnected: true))
        XCTAssertTrue(schedule.isDue(at: start.addingTimeInterval(1_800), location: here, isConnected: true))
        let away = CLLocation(latitude: 40.85, longitude: -73.98)
        XCTAssertTrue(schedule.isDue(at: start.addingTimeInterval(1), location: away, isConnected: true))
    }

    func testAReadingOutlivesFailuresForTwoHours() {
        var schedule = WeatherSchedule()
        XCTAssertTrue(schedule.hasExpired(at: start))
        schedule.began()
        schedule.finished(at: start, location: here, succeeded: true)
        schedule.began()
        schedule.finished(at: start.addingTimeInterval(1_800), location: here, succeeded: false)
        XCTAssertFalse(schedule.hasExpired(at: start.addingTimeInterval(1_800)))
        XCTAssertTrue(schedule.hasExpired(at: start.addingTimeInterval(7_200)))
    }
}
