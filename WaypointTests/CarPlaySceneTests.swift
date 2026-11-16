import CarPlay
import CoreLocation
import XCTest
@testable import Waypoint

/// `Info.plist` names the CarPlay scene delegate as a *string*
/// (`$(PRODUCT_MODULE_NAME).CarPlaySceneDelegate`), so nothing checks it at compile time. Rename
/// or move the class and the car screen just silently never connects — there's no crash and no
/// warning, which is the single easiest way to break CarPlay without noticing.
final class CarPlaySceneTests: XCTestCase {
    @MainActor
    func testFollowBearingPrefersTheRouteThenAMovingCourseThenTheCompass() {
        typealias Map = CarPlayMapViewController
        // On the route: the road's direction wins over everything.
        XCTAssertEqual(Map.followBearing(matchedCourse: 200, course: 120, speed: 12, heading: 30), 200)
        // Off the route but moving: the way the car is going.
        XCTAssertEqual(Map.followBearing(matchedCourse: nil, course: 120, speed: 12, heading: 30), 120)
        XCTAssertEqual(Map.followBearing(matchedCourse: nil, course: 0, speed: 12, heading: 30), 0)
        // Stopped: a GPS course is noise, so the compass is the fallback.
        XCTAssertEqual(Map.followBearing(matchedCourse: nil, course: 120, speed: 0.3, heading: 30), 30)
        XCTAssertEqual(Map.followBearing(matchedCourse: nil, course: 120, speed: -1, heading: 30), 30)
        // Stopped on the route: the road still wins, so the map doesn't swing at a red light.
        XCTAssertEqual(Map.followBearing(matchedCourse: 200, course: 120, speed: 0, heading: 30), 200)
    }

    @MainActor
    func testFollowBearingFallsBackWithoutSnappingNorth() {
        typealias Map = CarPlayMapViewController
        XCTAssertEqual(Map.followBearing(matchedCourse: nil, course: -1, speed: 10, heading: 270), 270)
        XCTAssertNil(Map.followBearing(matchedCourse: nil, course: -1, speed: 10, heading: nil))
        XCTAssertNil(Map.followBearing(matchedCourse: .nan, course: .nan, speed: 10, heading: .infinity))
        XCTAssertNil(Map.followBearing(matchedCourse: 400, course: 360, speed: 10, heading: -1))
    }

    func testCarScreenUsesANightMapInDarkAppearance() {
        XCTAssertEqual(CarPlayMapStyle.preset(for: .dark), .night)
        XCTAssertEqual(CarPlayMapStyle.preset(for: .light), .day)
        // The car sits in the lower half of the screen, with the road ahead above it.
        let padding = CarPlayMapViewController.followPadding(safe: UIEdgeInsets(top: 10, left: 200, bottom: 0, right: 60), height: 400)
        XCTAssertEqual(padding.top, 200)
        XCTAssertEqual(padding.left, 200)
    }

    func testCarScreenFollowsTheSharedTrip() {
        typealias Sync = CarPlayTripSync
        let a = UUID(), b = UUID()
        // A drive started on the phone appears in the car.
        XCTAssertEqual(Sync.action(tripActive: true, isDrivingTrip: true, hasSession: false, shownRouteID: nil, routeID: a), .adopt)
        // Walking and transit trips stay on the phone.
        XCTAssertEqual(Sync.action(tripActive: true, isDrivingTrip: false, hasSession: false, shownRouteID: nil, routeID: a), .none)
        XCTAssertEqual(Sync.action(tripActive: false, isDrivingTrip: false, hasSession: false, shownRouteID: nil, routeID: nil), .none)
        // Already showing it: nothing to do. Rerouted: redraw. Ended on the phone: finish.
        XCTAssertEqual(Sync.action(tripActive: true, isDrivingTrip: true, hasSession: true, shownRouteID: a, routeID: a), .none)
        XCTAssertEqual(Sync.action(tripActive: true, isDrivingTrip: true, hasSession: true, shownRouteID: a, routeID: b), .redraw)
        XCTAssertEqual(Sync.action(tripActive: false, isDrivingTrip: false, hasSession: true, shownRouteID: a, routeID: nil), .finish)
        XCTAssertEqual(Sync.action(tripActive: true, isDrivingTrip: false, hasSession: true, shownRouteID: a, routeID: b), .finish)
    }

    @MainActor
    func testThePhoneAndTheCarShareOneTrip() {
        XCTAssertTrue(NavigationViewModel.shared === NavigationViewModel.shared)
        let trip = NavigationViewModel()
        let route = RouteOption(
            coordinates: [CLLocationCoordinate2D(latitude: 40.0, longitude: -74.0),
                          CLLocationCoordinate2D(latitude: 40.01, longitude: -74.0)],
            travelTime: 120, distanceMeters: 1_100, summary: "Test Rd", transitSteps: [])
        trip.start(route: route, destinationName: "There", destinationCoordinate: route.coordinates[1], origin: .carPlay)
        XCTAssertEqual(trip.origin, .carPlay)
        XCTAssertTrue(trip.isDrivingTrip)
        // The same fix from the phone's and the car's location feeds moves the trip once.
        let fix = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 40.005, longitude: -74.0), altitude: 0,
                             horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: 10, timestamp: Date())
        trip.update(with: fix)
        let remaining = trip.remainingDistance
        trip.update(with: fix)
        XCTAssertEqual(trip.remainingDistance, remaining)
        XCTAssertLessThan(remaining, 1_100)
        trip.isWalking = true
        XCTAssertFalse(trip.isDrivingTrip)
        trip.end()
        XCTAssertFalse(trip.isActive)
    }

    private func sceneManifest() throws -> [String: Any] {
        let bundle = Bundle(for: type(of: self))
        // The tests run in their own bundle; the manifest lives in the app's.
        let appBundle = Bundle(identifier: "com.danielguzman.waypoint") ?? Bundle.main
        let manifest = (appBundle.object(forInfoDictionaryKey: "UIApplicationSceneManifest")
            ?? bundle.object(forInfoDictionaryKey: "UIApplicationSceneManifest")) as? [String: Any]
        return try XCTUnwrap(manifest, "Info.plist has no UIApplicationSceneManifest")
    }

    func testCarPlaySceneDelegateClassResolves() throws {
        let manifest = try sceneManifest()
        let configurations = try XCTUnwrap(manifest["UISceneConfigurations"] as? [String: Any])
        let carPlay = try XCTUnwrap(
            configurations["CPTemplateApplicationSceneSessionRoleApplication"] as? [[String: Any]],
            "No CarPlay scene role declared"
        )
        let name = try XCTUnwrap(carPlay.first?["UISceneDelegateClassName"] as? String)

        XCTAssertNotNil(
            NSClassFromString(name),
            "Info.plist points at '\\(name)', which doesn't resolve to a class — CarPlay would never connect"
        )
        XCTAssertTrue(
            NSClassFromString(name) is CPTemplateApplicationSceneDelegate.Type,
            "'\\(name)' resolves but doesn't conform to CPTemplateApplicationSceneDelegate"
        )
    }

    /// The delegate is the one piece CarPlay instantiates itself, so it has to work with no
    /// arguments.
    func testCarPlaySceneDelegateIsConstructible() {
        XCTAssertNotNil(CarPlaySceneDelegate())
    }

    func testTheCarSitsClearOfTheGuidanceCards() {
        let safe = UIEdgeInsets(top: 0, left: 95, bottom: 0, right: 0)
        XCTAssertEqual(CarPlayMapViewController.followPadding(safe: safe, height: 440, width: 800).left, 440)
        XCTAssertEqual(CarPlayMapViewController.followPadding(safe: safe, height: 440, width: 600).left, 330, "a narrow screen keeps 45% for the map")
        XCTAssertEqual(CarPlayMapViewController.followPadding(safe: safe, height: 440).left, 95, "unchanged when the width is unknown")
    }

    func testTheCarsSpeedIsShownInWholeUnitsAndNotWhenParked() {
        XCTAssertEqual(CarPlayMapViewController.shownSpeed(metresPerSecond: 29.5, miles: true), 66)
        XCTAssertEqual(CarPlayMapViewController.shownSpeed(metresPerSecond: 27.8, miles: false), 100)
        XCTAssertNil(CarPlayMapViewController.shownSpeed(metresPerSecond: 0.6, miles: true), "GPS noise while parked")
        XCTAssertNil(CarPlayMapViewController.shownSpeed(metresPerSecond: -1, miles: true), "no speed in the fix")
    }

    func testTheCarMapLooksCloserInTownAndFurtherAtSpeed() {
        XCTAssertEqual(CarPlayMapViewController.followDistance(metresPerSecond: 0), 550)
        XCTAssertEqual(CarPlayMapViewController.followDistance(metresPerSecond: 11), 550, "25 mph")
        XCTAssertEqual(CarPlayMapViewController.followDistance(metresPerSecond: 20.1), 825, accuracy: 1, "45 mph")
        XCTAssertEqual(CarPlayMapViewController.followDistance(metresPerSecond: 31), 1_100, "70 mph")
    }

    func testARoadIsMeasuredSoTheDotCanBeMovedAlongIt() throws {
        // East 97.8 m, then north 111.3 m: a right-angle corner.
        let path = try XCTUnwrap(MeasuredPath([CLLocationCoordinate2D(latitude: 28.5, longitude: -81.801),
                                              CLLocationCoordinate2D(latitude: 28.5, longitude: -81.8),
                                              CLLocationCoordinate2D(latitude: 28.501, longitude: -81.8)]))
        XCTAssertEqual(path.length, 209.1, accuracy: 0.5)
        // 150 m along is 52 m up the second road.
        let point = path.point(at: 150)
        XCTAssertEqual(point.longitude, -81.8, accuracy: 1e-9)
        XCTAssertEqual(point.latitude, 28.5 + 52.2 / 111_320, accuracy: 1e-6)
        // A point 5 m inside the corner lands on the road, close to the corner.
        let cut = try XCTUnwrap(path.project(CLLocationCoordinate2D(latitude: 28.50005, longitude: -81.80005)))
        XCTAssertEqual(cut.distance, 97.8, accuracy: 8)
        XCTAssertLessThan(cut.off, 6)
        // Looked for near the start, the far end of the path is not matched.
        let far = path.project(CLLocationCoordinate2D(latitude: 28.501, longitude: -81.8), near: 10, window: 30)
        XCTAssertGreaterThan(try XCTUnwrap(far).off, 50)
        XCTAssertEqual(try XCTUnwrap(path.bearing(from: 0, to: 50)), 90, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(path.bearing(from: 120, to: 180)), 0, accuracy: 0.5)
        XCTAssertNil(MeasuredPath([path.points[0]]))
    }

    func testALongRoadNameIsShortenedToFitOneLine() {
        XCTAssertEqual(CarPlayController.shortened("Florida's Turnpike South"), "Florida's Tpke S")
        XCTAssertEqual(CarPlayController.shortened("N Lake Ave"), "N Lake Ave", "already fits")
        XCTAssertEqual(CarPlayController.shortened("North Orange Blossom Trail"), "North Orange Blossom Trl", "the name keeps its first word")
        XCTAssertEqual(CarPlayController.shortened("East West Expressway"), "East West Expy", "a direction is only one when it comes last")
    }
}
