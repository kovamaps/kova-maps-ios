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
        schedule.showed(at: start)
        schedule.finished(at: start, location: here, succeeded: true)
        XCTAssertFalse(schedule.isDue(at: start.addingTimeInterval(1_799), location: here, isConnected: true))
        XCTAssertTrue(schedule.isDue(at: start.addingTimeInterval(1_800), location: here, isConnected: true))
        let away = CLLocation(latitude: 40.85, longitude: -73.98)
        XCTAssertTrue(schedule.isDue(at: start.addingTimeInterval(1), location: away, isConnected: true))
    }

    /// What the timer waits for, so none of it needs another fix.
    func testTheNextWakeIsTheRetryThenTheRefreshThenTheExpiry() {
        var schedule = WeatherSchedule()
        XCTAssertNil(schedule.nextWake(after: start, isConnected: true), "Due now; it only lacks a place")
        schedule.began()
        XCTAssertNil(schedule.nextWake(after: start, isConnected: true), "No retry while a request is out")
        schedule.finished(at: start, location: here, succeeded: false)
        XCTAssertEqual(schedule.nextWake(after: start, isConnected: true), start.addingTimeInterval(20))
        XCTAssertNil(schedule.nextWake(after: start, isConnected: false), "No retries offline")
        schedule.began()
        schedule.showed(at: start)
        schedule.finished(at: start, location: here, succeeded: true)
        XCTAssertEqual(schedule.nextWake(after: start, isConnected: true), start.addingTimeInterval(1_800))
        XCTAssertEqual(schedule.nextWake(after: start, isConnected: false), start.addingTimeInterval(7_200),
                       "A reading expires offline too")
        XCTAssertNil(schedule.nextWake(after: start.addingTimeInterval(7_200), isConnected: false))
        schedule.began()
        XCTAssertEqual(schedule.nextWake(after: start, isConnected: true), start.addingTimeInterval(7_200),
                       "and while a slow refresh is out")
    }

    func testAReadingOutlivesFailuresForTwoHours() {
        var schedule = WeatherSchedule()
        XCTAssertTrue(schedule.hasExpired(at: start))
        schedule.began()
        schedule.showed(at: start)
        schedule.finished(at: start, location: here, succeeded: true)
        schedule.began()
        schedule.finished(at: start.addingTimeInterval(1_800), location: here, succeeded: false)
        XCTAssertFalse(schedule.hasExpired(at: start.addingTimeInterval(1_800)))
        XCTAssertTrue(schedule.hasExpired(at: start.addingTimeInterval(7_200)))
    }

    /// The air quality comes after the temperature, and says nothing of how old that is.
    func testASlowAirQualityMakesTheReadingNoNewer() {
        var schedule = WeatherSchedule()
        schedule.began()
        schedule.showed(at: start)
        schedule.finished(at: start.addingTimeInterval(600), location: here, succeeded: true)
        XCTAssertFalse(schedule.isDue(at: start.addingTimeInterval(1_799), location: here, isConnected: true))
        XCTAssertTrue(schedule.isDue(at: start.addingTimeInterval(1_800), location: here, isConnected: true))
        XCTAssertFalse(schedule.hasExpired(at: start.addingTimeInterval(7_199)))
        XCTAssertTrue(schedule.hasExpired(at: start.addingTimeInterval(7_200)))
    }
}
