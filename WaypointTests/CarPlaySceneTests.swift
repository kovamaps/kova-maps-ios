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
        // Closing on a turn the view comes in; far from one it is the cruising distance.
        XCTAssertEqual(CarPlayMapViewController.followDistance(metresPerSecond: 31, toTurn: 2_000), 1_100)
        // At 70 mph a step boundary 100 m off does not pull the view in past 15 s of road.
        XCTAssertEqual(CarPlayMapViewController.followDistance(metresPerSecond: 31, toTurn: 100), 465)
        XCTAssertEqual(CarPlayMapViewController.followDistance(metresPerSecond: 11, toTurn: 200), 350)
        XCTAssertEqual(CarPlayMapViewController.followDistance(metresPerSecond: 11, toTurn: 0), 250)
        XCTAssertEqual(CarPlayMapViewController.followDistance(metresPerSecond: 11, toTurn: -1), 550, "no turn known")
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
        for _ in 0..<180 { past.step(fixS: 100, speed: 0, age: 0.5, accuracy: 5, dt: 1.0 / 30, length: 1_000) }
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

    func testSpeedFromFixesSeesACrawlAndIgnoresParkedWander() {
        func fix(_ metresNorth: Double, at seconds: Double, accuracy: Double) -> CLLocation {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 28.5 + metresNorth / 111_320, longitude: -81.8),
                       altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                       timestamp: Date(timeIntervalSince1970: 1_000 + seconds))
        }
        typealias Car = CarPlayMapViewController
        // A steady 3 m/s with no speed in the fixes, one a second, 5 m accuracy: every fix once
        // there is history gives 3 m/s, with no alternating and no drop to zero.
        var history: [CLLocation] = [], last = 3.0, seen: [Double] = []
        for second in 0..<12 {
            let now = fix(Double(second) * 3, at: Double(second), accuracy: 5)
            last = Car.derivedSpeed(reported: -1, fix: now, history: history, last: last, sinceLast: 1)
            history.append(now)
            if second >= 4 { seen.append(last) }
        }
        for speed in seen { XCTAssertEqual(speed, 3, accuracy: 0.05) }
        // The same at ten fixes a second.
        history = []; last = 3
        for tick in 0..<100 {
            let now = fix(Double(tick) * 0.3, at: Double(tick) / 10, accuracy: 5)
            last = Car.derivedSpeed(reported: -1, fix: now, history: history, last: last, sinceLast: 0.1)
            history.append(now)
            if tick >= 40 { XCTAssertEqual(last, 3, accuracy: 0.05) }
        }
        // Parked, wandering 6 m between 5 m fixes: never movement; the last speed fades.
        let parked = [fix(0, at: 0, accuracy: 5), fix(6, at: 2, accuracy: 5), fix(0, at: 4, accuracy: 5)]
        XCTAssertEqual(Car.derivedSpeed(reported: -1, fix: fix(6, at: 6, accuracy: 5), history: parked, last: 0), 0)
        XCTAssertEqual(Car.derivedSpeed(reported: -1, fix: fix(6, at: 6, accuracy: 5), history: parked, last: 10, sinceLast: 1), 8, accuracy: 0.01)
        // A reported zero is believed at walking pace.
        XCTAssertEqual(Car.derivedSpeed(reported: 0, fix: fix(12, at: 4, accuracy: 5), history: [fix(0, at: 0, accuracy: 5)], last: 3), 0)
    }

    func testANewTripOnTheCarIsANewSessionAndThenIsForCloseTurns() {
        typealias Sync = CarPlayTripSync
        let a = UUID(), b = UUID()
        XCTAssertEqual(Sync.action(tripActive: true, isDrivingTrip: true, hasSession: true, shownRouteID: a, routeID: b, sessionTrip: 1, trip: 2), .restart)
        XCTAssertEqual(Sync.action(tripActive: true, isDrivingTrip: true, hasSession: true, shownRouteID: a, routeID: b, sessionTrip: 2, trip: 2), .redraw, "a reroute of the same trip")
        XCTAssertTrue(Sync.showsThen(metresToTurn: 250, metresBetweenTurns: 50, isShowing: false))
        XCTAssertFalse(Sync.showsThen(metresToTurn: 250, metresBetweenTurns: 5_000, isShowing: false), "the next turn is miles on")
        XCTAssertFalse(Sync.showsThen(metresToTurn: 350, metresBetweenTurns: 50, isShowing: false))
        XCTAssertTrue(Sync.showsThen(metresToTurn: 350, metresBetweenTurns: 50, isShowing: true), "stays on until 400 m")
        XCTAssertFalse(Sync.showsThen(metresToTurn: 100, metresBetweenTurns: nil, isShowing: true))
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

final class CarPlayTurnCardTests: XCTestCase {
    func testAnExitKeepsItsNumber() {
        XCTAssertEqual(CarPlayController.exitNumber(in: "Take exit 259A onto I-4 E"), "259A")
        XCTAssertNil(CarPlayController.exitNumber(in: "Turn left onto Exit Rd"))
        // A road that is named for an exit is not an exit to take.
        XCTAssertNil(CarPlayController.exitNumber(in: "Turn left onto Exit 7 Rd"))
        XCTAssertNil(CarPlayController.exitNumber(in: "Continue on Old Exit 10 Pkwy"))
        XCTAssertEqual(CarPlayController.exitNumber(in: "Keep right to take exit 12B toward Tampa"), "12B")
        XCTAssertEqual(CarPlayController.instructionVariants(step: "Take exit 259 onto I-4 E", next: nil).first, "Exit 259 · I-4 E")
        XCTAssertEqual(CarPlayController.instructionVariants(step: "Take exit 12 toward Tampa", next: nil).first, "Exit 12 · Tampa")
        // The short form a narrow screen falls back to still has the number.
        XCTAssertEqual(CarPlayController.instructionVariants(step: "Take exit 259 onto I-4 E", next: nil).last, "Exit 259")
        XCTAssertEqual(CarPlayController.instructionVariants(step: "Turn left onto CR-474", next: nil), ["CR-474"])
    }

    func testBuildingShapesHaveAColourForEachLight() {
        XCTAssertNotEqual(MapboxBuildingShapes.color(night: true), MapboxBuildingShapes.color(night: false))
    }
}

@MainActor
final class TripRerouterTests: XCTestCase {
    private func trip() -> NavigationViewModel {
        let navigation = NavigationViewModel()
        let here = CLLocationCoordinate2D(latitude: 28.5, longitude: -81.8)
        let there = CLLocationCoordinate2D(latitude: 28.6, longitude: -81.7)
        navigation.start(route: route(), destinationName: "There", destinationCoordinate: there)
        navigation.update(with: CLLocation(coordinate: here, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date()))
        return navigation
    }

    private func route() -> RouteOption {
        RouteOption(coordinates: [CLLocationCoordinate2D(latitude: 28.5, longitude: -81.8), CLLocationCoordinate2D(latitude: 28.6, longitude: -81.7)],
                    travelTime: 600, distanceMeters: 15_000, summary: "Test", transitSteps: [])
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    func testAStopAddedWhileARerouteRunsIsRoutedAfterIt() async {
        let navigation = trip()
        var asked: [[CLLocationCoordinate2D]] = []
        var release: [CheckedContinuation<Void, Never>] = []
        let made = route()
        navigation.rerouter.fetch = { request in
            asked.append(request.stops)
            await withCheckedContinuation { release.append($0) }
            return made
        }
        navigation.rerouter.request(.offRoute)
        await settle()
        let stop = CLLocationCoordinate2D(latitude: 28.55, longitude: -81.75)
        navigation.addStop(stop)
        await settle()
        XCTAssertEqual(asked.count, 1, "one at a time")
        release.removeFirst().resume()
        await settle()
        XCTAssertNotEqual(navigation.route?.id, made.id, "a route worked out before the stops changed is not put in place")
        XCTAssertEqual(asked.count, 2, "the stop's request ran after the first")
        XCTAssertEqual(asked[1].count, 1)
        XCTAssertEqual(navigation.pendingStops.count, 1, "not confirmed by a route that did not carry it")
        release.removeFirst().resume()
        await settle()
        XCTAssertTrue(navigation.pendingStops.isEmpty)
        XCTAssertEqual(navigation.remainingStops.count, 1)
    }

    func testAFailureTakesOffOnlyTheStopItCarriedAndSaysSo() async {
        let navigation = trip()
        navigation.rerouter.fetch = { _ in nil }
        var failures = 0
        navigation.rerouter.failureHandlers[UUID()] = { _ in failures += 1 }
        navigation.addStop(CLLocationCoordinate2D(latitude: 28.55, longitude: -81.75))
        await settle()
        XCTAssertTrue(navigation.remainingStops.isEmpty, "the stop came off again")
        XCTAssertEqual(failures, 1)
    }

    func testAStopAddedWhileOffRouteStillFailsAsOffRoute() async {
        // Off the route with no signal, a stop is added while the off-route request is out.
        // The two become one request, said as the stop's; the phone still has to hear that
        // the car is off the route, to say it is offline and try again.
        let navigation = trip()
        var release: [CheckedContinuation<Void, Never>] = []
        navigation.rerouter.fetch = { _ in
            await withCheckedContinuation { release.append($0) }
            return nil
        }
        var failures: [TripRerouter.Failure] = []
        navigation.rerouter.failureHandlers[UUID()] = { failures.append($0) }
        navigation.rerouter.request(.offRoute)
        await settle()
        navigation.addStop(CLLocationCoordinate2D(latitude: 28.55, longitude: -81.75))
        await settle()
        release.removeFirst().resume()
        await settle()
        release.removeFirst().resume()
        await settle()
        XCTAssertEqual(failures.last?.stopsRemoved, 1)
        XCTAssertEqual(failures.last?.wasOffRoute, true)
    }

    func testAnAnswerForATripThatHasBeenReplacedIsDropped() async {
        let navigation = trip()
        var release: CheckedContinuation<Void, Never>?
        let late = route()
        navigation.rerouter.fetch = { _ in
            await withCheckedContinuation { release = $0 }
            return late
        }
        var failures = 0
        navigation.rerouter.failureHandlers[UUID()] = { _ in failures += 1 }
        navigation.rerouter.request(.offRoute)
        await settle()
        let second = route()
        navigation.start(route: second, destinationName: "There", destinationCoordinate: CLLocationCoordinate2D(latitude: 28.6, longitude: -81.7))
        release?.resume()
        await settle()
        XCTAssertEqual(navigation.route?.id, second.id, "the new trip keeps its own route")
        XCTAssertEqual(failures, 0)
    }

    func testABicycleTripIsNotADriveAndKeepsItsMode() {
        let navigation = NavigationViewModel()
        navigation.start(route: route(), destinationName: "There",
                         destinationCoordinate: CLLocationCoordinate2D(latitude: 28.6, longitude: -81.7), mode: .cycling)
        XCTAssertEqual(navigation.travelMode, .cycling)
        XCTAssertFalse(navigation.isDrivingTrip)
    }

    func testAStopAddedToANewTripWhileTheOldTripsRerouteRunsIsStillRouted() async {
        let navigation = trip()
        var asked: [[CLLocationCoordinate2D]] = []
        var release: [CheckedContinuation<Void, Never>] = []
        let made = route()
        navigation.rerouter.fetch = { request in
            asked.append(request.stops)
            await withCheckedContinuation { release.append($0) }
            return made
        }
        navigation.rerouter.request(.offRoute)
        await settle()
        // A second trip starts and gets a stop while the first trip's answer is still out.
        let there = CLLocationCoordinate2D(latitude: 28.6, longitude: -81.7)
        navigation.start(route: route(), destinationName: "There", destinationCoordinate: there)
        navigation.update(with: CLLocation(coordinate: CLLocationCoordinate2D(latitude: 28.5, longitude: -81.8), altitude: 0,
                                           horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date()))
        navigation.addStop(CLLocationCoordinate2D(latitude: 28.55, longitude: -81.75))
        await settle()
        release.removeFirst().resume()
        await settle()
        XCTAssertEqual(asked.count, 2, "the new trip's request ran once the stale answer was in")
        XCTAssertEqual(asked[1].count, 1)
        release.removeFirst().resume()
        await settle()
        XCTAssertTrue(navigation.pendingStops.isEmpty)
    }

    func testTheSamePlaceAddedTwiceIsTwoStops() async {
        let navigation = trip()
        navigation.rerouter.fetch = { _ in nil }
        var removed = 0
        navigation.rerouter.failureHandlers[UUID()] = { removed += $0.stopsRemoved }
        let place = CLLocationCoordinate2D(latitude: 28.55, longitude: -81.75)
        navigation.addStop(place)
        navigation.addStop(place)
        await settle()
        XCTAssertTrue(navigation.remainingStops.isEmpty, "both came off, one each")
        XCTAssertTrue(navigation.pendingStops.isEmpty)
        XCTAssertEqual(removed, 2)
    }

    func testTheRoadInAFirstStep() {
        XCTAssertEqual(RoadName.headedOn("Head north on Main St"), "Main St")
        XCTAssertEqual(RoadName.headedOn("Head east on FL-50 toward Clermont"), "FL-50")
        XCTAssertNil(RoadName.headedOn("Turn left onto Main St"))
        XCTAssertNil(RoadName.headedOn("Head north"))
    }

    func testTheStopTakenOffIsThatStopEvenWithTheSamePlaceTwice() async {
        let navigation = trip()
        navigation.rerouter.fetch = { _ in await withCheckedContinuation { (_: CheckedContinuation<RouteOption?, Never>) in } }
        let a = CLLocationCoordinate2D(latitude: 28.55, longitude: -81.75)
        let b = CLLocationCoordinate2D(latitude: 28.56, longitude: -81.74)
        navigation.addStop(a)
        navigation.addStop(b)
        navigation.addStop(a)
        // The first A is taken back: B and the second A remain, in that order.
        navigation.rollBack(stops: [navigation.pendingStops[0]])
        XCTAssertEqual(navigation.remainingStops.map(\.latitude), [b.latitude, a.latitude])
        XCTAssertEqual(navigation.pendingStops.count, 2)
    }

    func testAnAnswerForStopsThatHaveSinceChangedIsNotSettledButAskedAgain() async {
        let navigation = trip()
        var asked: [Int] = []
        var release: [CheckedContinuation<RouteOption?, Never>] = []
        navigation.rerouter.fetch = { request in
            asked.append(request.stops.count)
            return await withCheckedContinuation { release.append($0) }
        }
        var failures = 0
        navigation.rerouter.failureHandlers[UUID()] = { _ in failures += 1 }
        navigation.addStop(CLLocationCoordinate2D(latitude: 28.55, longitude: -81.75))
        await settle()
        navigation.addStop(CLLocationCoordinate2D(latitude: 28.56, longitude: -81.74))   // the stops change mid-request
        await settle()
        release.removeFirst().resume(returning: nil)   // the first answer, a failure, is for the old stops
        await settle()
        XCTAssertEqual(failures, 0, "not treated as a failure")
        XCTAssertEqual(navigation.remainingStops.count, 2, "nothing taken off")
        XCTAssertEqual(asked, [1, 2], "asked again with the stops as they are")
        release.removeFirst().resume(returning: nil)
        await settle()
        XCTAssertTrue(navigation.remainingStops.isEmpty, "the real failure takes both off")
        XCTAssertEqual(failures, 1)
    }

    func testEndingTheTripLeavesNothingPendingAndStopsCountAsAChange() async {
        let navigation = trip()
        navigation.rerouter.fetch = { _ in await withCheckedContinuation { (_: CheckedContinuation<RouteOption?, Never>) in } }
        let before = navigation.itineraryRevision
        navigation.addStop(CLLocationCoordinate2D(latitude: 28.55, longitude: -81.75))
        XCTAssertGreaterThan(navigation.itineraryRevision, before)
        navigation.end()
        XCTAssertTrue(navigation.pendingStops.isEmpty)
    }

    func testARequestLeftWaitingByAReplacedTripDoesNotRerouteTheNewOne() async {
        let navigation = trip()
        var asked = 0
        var release: [CheckedContinuation<RouteOption?, Never>] = []
        navigation.rerouter.fetch = { _ in asked += 1; return await withCheckedContinuation { release.append($0) } }
        navigation.rerouter.request(.offRoute)
        await settle()
        navigation.rerouter.request(.offRoute)   // waits behind the first, for trip 1
        let second = route()
        navigation.start(route: second, destinationName: "There", destinationCoordinate: CLLocationCoordinate2D(latitude: 28.6, longitude: -81.7))
        navigation.update(with: CLLocation(coordinate: CLLocationCoordinate2D(latitude: 28.5, longitude: -81.8), altitude: 0,
                                           horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date()))
        release.removeFirst().resume(returning: route())
        await settle()
        XCTAssertEqual(asked, 1, "trip 2 was not rerouted on trip 1's behalf")
        XCTAssertEqual(navigation.route?.id, second.id)
    }

    func testAStopIsRefusedWhenNoTripIsUnderWay() {
        let navigation = NavigationViewModel()
        var refused = 0
        navigation.rerouter.failureHandlers[UUID()] = { refused += $0.stopsRemoved }
        navigation.addStop(CLLocationCoordinate2D(latitude: 28.55, longitude: -81.75))
        XCTAssertEqual(refused, 1)
        XCTAssertTrue(navigation.pendingStops.isEmpty)
        XCTAssertTrue(navigation.remainingStops.isEmpty)
    }

    func testStopsThatCouldNotBeAddedAreReported() {
        let navigation = NavigationViewModel()
        var notAdded = 0
        navigation.rerouter.failureHandlers[UUID()] = { notAdded += $0.stopsRemoved }
        navigation.rerouter.reportStopsNotAdded(2)
        XCTAssertEqual(notAdded, 2)
    }
}
