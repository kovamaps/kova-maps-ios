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

    func testTheDotNeverReversesWhileMovingAndComesToRestInATunnel() {
        var dot = RouteDotMotion(shownS: 100, rate: 15)
        var last = dot.shownS, worstStep = 0.0, lastRate = dot.rate
        // 30 frames a second. A fix every second at 15 m/s, each landing 6 m behind where the
        // dot has got to, then no fixes at all for 20 seconds.
        var fixS = 94.0, age = 0.0
        for frame in 0..<(30 * 30) {
            if frame < 10 * 30, frame % 30 == 0, frame > 0 { fixS += 15; age = 0 }
            dot.step(fixS: fixS, speed: 15, age: age, accuracy: 5, dt: 1.0 / 30, length: 10_000)
            XCTAssertGreaterThanOrEqual(dot.shownS, last, "never backward while moving")
            worstStep = max(worstStep, abs(dot.rate - lastRate) * 30)
            last = dot.shownS; lastRate = dot.rate; age += 1.0 / 30
        }
        XCTAssertLessThan(dot.rate, 0.05, "at rest once the fixes have been gone a while")
        XCTAssertLessThan(worstStep, 30, "no jolt: the dot's speed changes gradually")
    }

    func testAStoppedDotHoldsAgainstWanderAndComesBackToTheCar() {
        // Stopped, GPS wandering 2 m either way: the dot does not move.
        var held = RouteDotMotion(shownS: 100, rate: 0)
        for frame in 0..<300 { held.step(fixS: frame % 60 < 30 ? 102 : 98, speed: 0, age: 0.5, accuracy: 5, dt: 1.0 / 30, length: 1_000) }
        XCTAssertEqual(held.shownS, 100, accuracy: 0.01)
        // Stopped with the dot 12 m past the car: it comes back.
        var past = RouteDotMotion(shownS: 112, rate: 0)
        for _ in 0..<600 { past.step(fixS: 100, speed: 0, age: 0.5, accuracy: 5, dt: 1.0 / 30, length: 1_000) }
        XCTAssertEqual(past.shownS, 100, accuracy: 5.5)
    }

    func testAPointIsMatchedOnlyInsideTheStretchAskedFor() throws {
        // One 1,000 m segment. A point 900 m along, looked for within 80 m of 100: the answer is
        // the edge of that stretch, and it says it is 720 m off, so the caller can reject it.
        let path = try XCTUnwrap(MeasuredPath([CLLocationCoordinate2D(latitude: 28.5, longitude: -81.8),
                                              CLLocationCoordinate2D(latitude: 28.5 + 1_000 / 111_320.0, longitude: -81.8)]))
        let match = try XCTUnwrap(path.project(path.point(at: 900), near: 100, window: 80))
        XCTAssertEqual(match.distance, 180, accuracy: 0.5)
        XCTAssertEqual(match.off, 720, accuracy: 2)
    }

    func testSpeedFromFixesSeesACrawlAndIgnoresAParkedJump() {
        func fix(_ metresNorth: Double, at seconds: Double, accuracy: Double) -> CLLocation {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 28.5 + metresNorth / 111_320, longitude: -81.8),
                       altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                       timestamp: Date(timeIntervalSince1970: 1_000 + seconds))
        }
        // No speed in the fixes, 3 m/s, 5 m accuracy: over two seconds that is 6 m, more than the doubt.
        XCTAssertEqual(CarPlayMapViewController.derivedSpeed(reported: -1, fix: fix(6, at: 2, accuracy: 5), base: fix(0, at: 0, accuracy: 5), last: 0),
                       3, accuracy: 0.1)
        // Parked in a garage, 30 m of accuracy, a 20 m jump: not movement. The last speed fades.
        XCTAssertEqual(CarPlayMapViewController.derivedSpeed(reported: -1, fix: fix(20, at: 2, accuracy: 30), base: fix(0, at: 0, accuracy: 30), last: 0), 0)
        XCTAssertEqual(CarPlayMapViewController.derivedSpeed(reported: -1, fix: fix(2, at: 2, accuracy: 5), base: fix(0, at: 0, accuracy: 5), last: 10), 8)
        // A reported zero is believed at walking pace.
        XCTAssertEqual(CarPlayMapViewController.derivedSpeed(reported: 0, fix: fix(6, at: 2, accuracy: 5), base: fix(0, at: 0, accuracy: 5), last: 3), 0)
    }

    func testThePreviewSaysViaOnce() {
        XCTAssertEqual(CarPlayController.previewSummary("via I-4 E", destination: "Airport"), "via I-4 E")
        XCTAssertEqual(CarPlayController.previewSummary("Florida's Tpke", destination: "Airport"), "via Florida's Tpke")
        XCTAssertEqual(CarPlayController.previewSummary("Airport", destination: "Airport"), "Fastest route")
        XCTAssertEqual(CarPlayController.previewSummary("", destination: nil), "Fastest route")
    }

    func testADotThatBackedUpToAStoppedCarGoesForwardAtOnce() {
        var dot = RouteDotMotion(shownS: 100, rate: -1)
        dot.step(fixS: 100, speed: 10, age: 0, accuracy: 5, dt: 1.0 / 30, length: 1_000)
        XCTAssertGreaterThanOrEqual(dot.rate, 0)
        XCTAssertGreaterThanOrEqual(dot.shownS, 100)
    }
}
