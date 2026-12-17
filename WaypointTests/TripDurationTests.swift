import CoreLocation
import XCTest
@testable import Waypoint

/// The remaining trip time, worded the same on every screen: minutes below an hour, hours and
/// minutes from one (a 1 h 20 m drive read "80 min").
final class TripDurationTests: XCTestCase {
    func testTripBarColumn() {
        XCTAssertEqual(TripDuration.stat(minutes: 59).value, "59")
        XCTAssertEqual(TripDuration.stat(minutes: 59).label, "min")
        XCTAssertEqual(TripDuration.stat(minutes: 60).value, "1:00")
        XCTAssertEqual(TripDuration.stat(minutes: 60).label, "hr")
        XCTAssertEqual(TripDuration.stat(minutes: 80).value, "1:20")
        XCTAssertEqual(TripDuration.stat(minutes: 80).label, "hr")
        XCTAssertEqual(TripDuration.stat(minutes: 125).value, "2:05")
        XCTAssertEqual(TripDuration.stat(minutes: 125).label, "hrs")
        XCTAssertEqual(TripDuration.stat(minutes: 600).value, "10:00")
        XCTAssertEqual(TripDuration.stat(minutes: 600).label, "hrs")
    }

    func testLineOfText() {
        XCTAssertEqual(TripDuration.text(minutes: 59), "59 min")
        XCTAssertEqual(TripDuration.text(minutes: 60), "1:00 hr")
        XCTAssertEqual(TripDuration.text(minutes: 80), "1:20 hr")
        XCTAssertEqual(TripDuration.text(minutes: 125), "2:05 hrs")
        XCTAssertEqual(TripDuration.text(minutes: 600), "10:00 hrs")
    }

    func testDynamicIslandCompactForm() {
        XCTAssertEqual(TripDuration.compact(minutes: 59), "59m")
        XCTAssertEqual(TripDuration.compact(minutes: 60), "1:00")
        XCTAssertEqual(TripDuration.compact(minutes: 80), "1:20")
        XCTAssertEqual(TripDuration.compact(minutes: 125), "2:05")
        XCTAssertEqual(TripDuration.compact(minutes: 600), "10:00")
    }

    func testSpoken() {
        XCTAssertEqual(TripDuration.spoken(minutes: 59), "59 minutes")
        XCTAssertEqual(TripDuration.spoken(minutes: 60), "1 hour")
        XCTAssertEqual(TripDuration.spoken(minutes: 80), "1 hour 20 minutes")
        XCTAssertEqual(TripDuration.spoken(minutes: 125), "2 hours 5 minutes")
        XCTAssertEqual(TripDuration.spoken(minutes: 600), "10 hours")
    }

    /// Seconds to whole minutes: rounded, never under one, and the 80-minute drive of the report.
    func testMinutesFromSeconds() {
        XCTAssertEqual(TripDuration.minutes(seconds: 59 * 60), 59)
        XCTAssertEqual(TripDuration.minutes(seconds: 80 * 60 + 20), 80)
        XCTAssertEqual(TripDuration.minutes(seconds: 10), 1)
        XCTAssertEqual(TripDuration.minutes(seconds: -5), 1)
    }

    @MainActor
    func testActivityUpdatesExcludeDestinationEvenInArrivalSteps() {
        let cases: [(destination: String, step: String?, hidden: Bool)] = [
            ("Private Office", nil, true),
            ("Private Office", "Turn right", false),
            ("Home", "Turn left onto Homestead Rd", false),
            ("Park", "Continue onto Parkway", false),
            ("Park", "Continue onto Westpark", false),
            (" \t\n", "Turn left onto Main St", false),
            ("  Home\n", "Arrive at hOmE", true),
            ("Private Office", "Arrive at PRIVATE OFFICE", true),
            ("Broadway", "Turn left onto Broadway", true),
            ("Café (East)", "Arrive at CAFE (East).", true),
            ("St. Mary's", "Arrive at St. Mary's Road", true),
            ("St. Mary's", "Continue onto StX Mary's Road", false),
            ("HQ", "Arrive at HQ", true)
        ]
        let origin = CLLocationCoordinate2D(latitude: 40, longitude: -74)
        let end = CLLocationCoordinate2D(latitude: 40.5, longitude: -74)
        for (destination, text, hidden) in cases {
            var route = RouteOption(coordinates: [origin, end], travelTime: 3600, distanceMeters: 55_000,
                                    summary: "Trip", transitSteps: [])
            route.steps = text.map { [RouteStep(instruction: $0, distanceMeters: 55_000)] } ?? []
            let navigation = NavigationViewModel()
            navigation.coastsAutomatically = false
            navigation.start(route: route, destinationName: destination, destinationCoordinate: end)
            let fix = CLLocation(latitude: origin.latitude, longitude: origin.longitude)
            XCTAssertEqual(navigation.update(with: fix), .taken)
            XCTAssertEqual(navigation.activityInstruction, hidden ? "Follow the route" : (text ?? ""),
                           "Destination \(destination.debugDescription), step \(String(describing: text))")
        }
    }

    /// The trip bar's own source: a trip whose route takes 80 minutes shows "1:20" over "hr".
    @MainActor
    func testNavigationShowsHoursOnALongTrip() {
        var route = RouteOption(coordinates: [CLLocationCoordinate2D(latitude: 40, longitude: -74),
                                              CLLocationCoordinate2D(latitude: 40.5, longitude: -74)],
                                travelTime: 80 * 60, distanceMeters: 55_000, summary: "Long", transitSteps: [])
        route.steps = []
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.start(route: route, destinationName: "End", destinationCoordinate: route.coordinates.last!)
        XCTAssertEqual(navigation.activityInstruction, "Follow the route")
        XCTAssertEqual(navigation.formattedRemainingDuration.value, "1:20")
        XCTAssertEqual(navigation.formattedRemainingDuration.label, "hr")
    }

    /// Planned routes read like the trip bar: the directions card, map bubbles, share text and
    /// CarPlay's route choice all use `RouteOption`'s durations, rounded the same way.
    func testRouteDurationsMatchTheTripBar() {
        func route(_ seconds: TimeInterval) -> RouteOption {
            RouteOption(coordinates: [], travelTime: seconds, distanceMeters: 0, summary: "", transitSteps: [])
        }
        XCTAssertEqual(route(0).shortDuration, "1 min")
        XCTAssertEqual(route(45 * 60).shortDuration, "45 min")
        XCTAssertEqual(route(59 * 60 + 40).shortDuration, "1:00 hr")
        XCTAssertEqual(route(59 * 60 + 40).formattedDuration, "1:00 hr")
        XCTAssertEqual(route(80 * 60).shortDuration, "1:20 hr")
        XCTAssertEqual(route(125 * 60).formattedDuration, "2:05 hrs")
        XCTAssertEqual(route(80 * 60).spokenDuration, "1 hour 20 minutes")
        for seconds in [30.0, 600, 3_570, 3_600, 4_830, 9_000] {
            let option = route(seconds)
            XCTAssertEqual(option.shortDuration, TripDuration.text(minutes: TripDuration.minutes(seconds: seconds)))
            XCTAssertEqual(option.formattedDuration, option.shortDuration)
        }
    }
}
