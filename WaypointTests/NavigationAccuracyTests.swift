import CoreLocation
import MapKit
import XCTest
@testable import Waypoint

/// Opt-in integration checks: real provider geometry, with simulated GPS fixes fed through
/// the same navigation engine used on the phone. No fixtures enter the shipping app.
@MainActor
final class LiveJourneySimulationTests: XCTestCase {
    private let origin = CLLocationCoordinate2D(latitude: 40.6746, longitude: -73.9446)
    private var destination: MKMapItem {
        MKMapItem(location: CLLocation(latitude: 40.6826, longitude: -73.9754), address: nil)
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WAYPOINT_LIVE_TESTS"] == "1",
                          "Enable WAYPOINT_LIVE_TESTS to request live routes")
    }

    func testDrivingJourney() async throws {
        let routes = try await DrivingRoutesService().routes(
            from: origin, to: destination, stops: [], avoidTolls: false,
            avoidHighways: false, avoidFerries: false, departureDate: nil,
            arrivalDate: nil, avoiding: [])
        try replay(XCTUnwrap(routes.first), speed: 10)
    }

    func testWalkingJourney() async throws {
        let routes = try await AppleRoutesService().computeRoutes(
            from: origin, to: destination, transportType: .walking)
        try replay(XCTUnwrap(routes.first), speed: 1.4)
    }

    func testCyclingJourney() async throws {
        let routes = try await BicycleRoutesService().routes(from: origin, to: destination)
        try replay(XCTUnwrap(routes.first), speed: 5)
    }

    func testSubwayJourney() async throws {
        let routes = try await GoogleTransitService().routes(
            from: .init(latitude: 40.7003, longitude: -73.9411),
            to: .init(latitude: 40.7104, longitude: -74.0095), departureDate: nil)
        let route = try XCTUnwrap(routes.first { route in
            route.transitSteps.contains { $0.vehicle == "SUBWAY" }
        }, "Live provider did not return a subway itinerary")
        try replay(route, speed: 12)
    }

    func testBusJourney() async throws {
        let routes = try await GoogleTransitService().routes(
            from: .init(latitude: 40.7839, longitude: -73.9820),
            to: .init(latitude: 40.7711, longitude: -73.9488), departureDate: nil)
        let route = try XCTUnwrap(routes.first { route in
            route.transitSteps.contains { $0.vehicle == "BUS" }
        }, "Live provider did not return a bus itinerary")
        try replay(route, speed: 6)
    }

    private func replay(_ route: RouteOption, speed: Double) throws {
        XCTAssertGreaterThan(route.coordinates.count, 1)
        XCTAssertGreaterThan(route.travelTime, 0)
        let end = try XCTUnwrap(route.coordinates.last)
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        // The replay runs ahead of the wall clock; the trip's clock follows it.
        var now = Date()
        navigation.clock = { now }
        navigation.start(route: route, destinationName: "Simulation destination", destinationCoordinate: end)
        var previousDistance = Double.infinity
        let start = now
        // Include every vertex so a looping/overlapping route can't be skipped by sampling.
        for (index, coordinate) in route.coordinates.enumerated() {
            now = start.addingTimeInterval(Double(index))
            navigation.update(with: CLLocation(
                coordinate: coordinate, altitude: 0, horizontalAccuracy: 5,
                verticalAccuracy: 5, course: -1, speed: speed,
                timestamp: start.addingTimeInterval(Double(index))))
            XCTAssertTrue(navigation.remainingTime.isFinite)
            XCTAssertGreaterThanOrEqual(navigation.remainingDistance, 0)
            XCTAssertLessThanOrEqual(navigation.remainingDistance, previousDistance + 1)
            previousDistance = navigation.remainingDistance
        }
        XCTAssertTrue(navigation.hasArrived, "Replaying the entire provider route should arrive")
        XCTAssertLessThan(navigation.remainingDistance, 50)
    }
}

/// Where the rider is, how far the next turn is, and how long is left — the three numbers the
/// whole navigation UI is built on. Each of them used to be measured against the nearest
/// *vertex* of the route or a step boundary guessed by cutting the route into equal pieces,
/// which is fine on a dense city polyline and badly wrong on a highway.
@MainActor
final class NavigationAccuracyTests: XCTestCase {
    func testDirectionsShowsLoadingImmediatelyAndStoppingClearsIt() {
        let directions = DirectionsViewModel()
        let location = CLLocation(latitude: 40.6746, longitude: -73.9446)
        directions.start(destination: MKMapItem(location: location, address: nil), from: location)
        XCTAssertTrue(directions.isCalculating, "Loading starts before the request debounce")
        directions.mode = .cycling
        XCTAssertNil(directions.selectedRoute, "No previous-mode route may be started")
        XCTAssertTrue(directions.isCalculating)
        directions.stop()
        XCTAssertFalse(directions.isCalculating)
        XCTAssertFalse(directions.isActive)
    }

    func testProjectionNearEndDoesNotAnnounceArrivalFromAnotherStreet() {
        let points = ladder(10)
        let destination = points.last!
        let navigation = NavigationViewModel()
        var announcements: [String] = []
        navigation.onAnnouncement = { announcements.append($0) }
        navigation.start(route: route(points), destinationName: "End", destinationCoordinate: destination)
        let away = offset(destination, metresEast: 200)
        navigation.update(with: CLLocation(coordinate: away, altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date().addingTimeInterval(-8)))
        XCTAssertFalse(navigation.hasArrived)
        XCTAssertFalse(announcements.contains { $0.contains("You have arrived") })
        navigation.update(with: CLLocation(coordinate: destination, altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date()))
        XCTAssertTrue(navigation.hasArrived)
    }
    /// ~111m per 0.001° of latitude, so a ladder of points is a ladder of known distances.
    private func ladder(_ count: Int, spacing: Double = 0.001) -> [CLLocationCoordinate2D] {
        (0..<count).map { CLLocationCoordinate2D(latitude: 40.70 + Double($0) * spacing, longitude: -73.90) }
    }

    /// 10m east of the given point — about the sideways error of a decent city GPS fix.
    private func offset(_ coordinate: CLLocationCoordinate2D, metresEast: Double) -> CLLocationCoordinate2D {
        let degrees = metresEast / (111_320 * cos(coordinate.latitude * .pi / 180))
        return CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude + degrees)
    }

    private func route(_ coordinates: [CLLocationCoordinate2D], steps: [RouteStep] = []) -> RouteOption {
        var option = RouteOption(
            coordinates: coordinates,
            travelTime: 600,
            distanceMeters: 1113,
            summary: "Test",
            transitSteps: []
        )
        option.steps = steps
        return option
    }

    /// A mile of straight highway is two polyline points. Sitting in the middle of it, the
    /// nearest point is half a mile away — which used to be read as being half a mile off route.
    func testDrivingDownALongStraightIsNotOffRoute() throws {
        let ends = [
            CLLocationCoordinate2D(latitude: 40.700, longitude: -73.900),
            CLLocationCoordinate2D(latitude: 40.710, longitude: -73.900),
        ]
        let navigation = NavigationViewModel()
        var rerouted = false
        navigation.rerouter.fetch = { _ in rerouted = true; return nil }
        navigation.start(route: route(ends), destinationName: "End", destinationCoordinate: ends[1])

        let middle = CLLocationCoordinate2D(latitude: 40.705, longitude: -73.900)
        let fix = CLLocation(latitude: middle.latitude, longitude: offset(middle, metresEast: 10).longitude)
        navigation.update(with: fix)
        navigation.update(with: fix)

        XCTAssertFalse(rerouted, "10m to the side of a straight road is on the road")
        // Half of ~1113m.
        XCTAssertEqual(navigation.remainingDistance, 556, accuracy: 20)
        let matched = try XCTUnwrap(navigation.matchedCoordinate, "A fix this close to the line should be pulled onto it")
        XCTAssertEqual(matched.latitude, middle.latitude, accuracy: 0.0002)
        XCTAssertEqual(matched.longitude, -73.900, accuracy: 0.00002, "Matched sideways onto the road, not left out in the field")
    }

    /// The honesty half of the same rule: a fix that genuinely disagrees with the route is drawn
    /// where the phone says it is, not dragged onto the line to look tidy.
    func testAFixWellOffTheRouteIsLeftWhereItIs() {
        let coordinates = ladder(11)
        let navigation = NavigationViewModel()
        navigation.start(route: route(coordinates), destinationName: "End", destinationCoordinate: coordinates[10])

        let strayed = offset(coordinates[5], metresEast: 200)
        navigation.update(with: CLLocation(latitude: strayed.latitude, longitude: strayed.longitude))

        XCTAssertNil(navigation.matchedCoordinate)
    }

    /// Steps are never equal-length, so cutting the polyline into equal slices put the turn in
    /// the wrong place. With the step's own start coordinate the banner counts down to where the
    /// turn actually is.
    func testDistanceToTheNextTurnComesFromTheStepsOwnGeometry() throws {
        let coordinates = ladder(11)
        let steps = [
            RouteStep(instruction: "Head north", distanceMeters: 890, startCoordinate: coordinates[0]),
            RouteStep(instruction: "Turn right", distanceMeters: 223, startCoordinate: coordinates[8]),
        ]
        let navigation = NavigationViewModel()
        navigation.start(route: route(coordinates, steps: steps), destinationName: "End", destinationCoordinate: coordinates[10])
        navigation.update(with: CLLocation(latitude: coordinates[2].latitude, longitude: coordinates[2].longitude))

        // Six points of ~111m between where you are and where the turn is. The equal-slice guess
        // would have put that turn at point 5, i.e. ~334m.
        let toTurn = try XCTUnwrap(navigation.distanceToNextManeuver)
        XCTAssertEqual(toTurn, 667, accuracy: 25)
        XCTAssertEqual(navigation.currentStepIndex, 0, "Still on the first step until you reach the turn")
    }

    /// A step's polyline is the road *up to* its instruction — the turn happens where the step
    /// ends, which is the next step's start coordinate. So the step carrying "Turn right" is the
    /// one running into the junction at index 8, not the one leaving it.
    func testReachingTheTurnAdvancesTheBanner() {
        let coordinates = ladder(11)
        let steps = [
            RouteStep(instruction: "Turn right", distanceMeters: 890, startCoordinate: coordinates[0]),
            RouteStep(instruction: "Arrive at the destination", distanceMeters: 223, startCoordinate: coordinates[8]),
        ]
        let navigation = NavigationViewModel()
        var spoken: [String] = []
        navigation.onAnnouncement = { spoken.append($0) }
        navigation.start(route: route(coordinates, steps: steps), destinationName: "End", destinationCoordinate: coordinates[10])
        navigation.update(with: CLLocation(latitude: coordinates[8].latitude, longitude: coordinates[8].longitude))

        XCTAssertEqual(navigation.currentStepIndex, 1)
        XCTAssertTrue(spoken.contains("Turn right"), "Spoken at the turn: \(spoken)")
    }

    /// A transit trip's legs don't move at one speed, so scaling the whole trip's time by how
    /// much distance is left says the 700m walk to the station takes as long as 700m of express
    /// track. Each leg's own duration is what's left of it plus everything after.
    func testTransitTimeLeftIsSummedFromTheLegs() {
        let coordinates = ladder(30)
        var option = RouteOption(
            coordinates: coordinates,
            travelTime: 9_999,  // deliberately nothing like the legs, to prove it isn't used
            distanceMeters: 3_230,
            summary: "via J",
            transitSteps: []
        )
        option.transitSegments = [
            TransitSegment(
                coordinates: Array(coordinates[0..<10]), range: 0..<10,
                isWalk: true, lineLabel: nil, providerColor: nil, isSubway: false, seconds: 600
            ),
            TransitSegment(
                coordinates: Array(coordinates[9..<30]), range: 10..<30,
                isWalk: false, lineLabel: "J", providerColor: nil, isSubway: true, seconds: 900
            ),
        ]

        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = Date()
        navigation.clock = { now }
        navigation.start(route: option, destinationName: "Fulton St", destinationCoordinate: coordinates[29])

        navigation.update(with: CLLocation(coordinate: coordinates[0], altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: now))
        XCTAssertEqual(navigation.remainingTime, 1_500, accuracy: 40, "The whole walk plus the whole ride")

        // Fourteen of the ride's nineteen point-gaps still ahead, a couple of minutes on.
        now = now.addingTimeInterval(120)
        navigation.update(with: CLLocation(coordinate: coordinates[15], altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: now))
        XCTAssertEqual(navigation.remainingTime, 900 * 14.0 / 19.0, accuracy: 60, "Only what's left of the ride")
    }

    /// Without per-leg durations there's nothing to sum, so it falls back to the old
    /// distance-proportional estimate rather than inventing one.
    func testTimeLeftFallsBackToDistanceWhenLegsAreUntimed() {
        let coordinates = ladder(21)
        var option = RouteOption(
            coordinates: coordinates, travelTime: 1_000, distanceMeters: 2_226,
            summary: "via J", transitSteps: []
        )
        option.transitSegments = [
            TransitSegment(
                coordinates: coordinates, range: 0..<21,
                isWalk: false, lineLabel: "J", providerColor: nil, isSubway: true
            )
        ]
        let navigation = NavigationViewModel()
        navigation.start(route: option, destinationName: "Fulton St", destinationCoordinate: coordinates[20])
        navigation.update(with: CLLocation(latitude: coordinates[10].latitude, longitude: coordinates[10].longitude))

        XCTAssertEqual(navigation.remainingTime, 500, accuracy: 40)
    }
}

/// The card that rides with you: which leg you're on, the station you're pulling into, and how
/// many are left. Built on the real bundled MTA stop sequence rather than a fixture, because a
/// stop list that silently resolves to nothing looks the same as a quiet ride otherwise.
@MainActor
final class TransitProgressTests: XCTestCase {
    private struct Trip {
        let route: RouteOption
        let stops: [(stop: MTASubwayData.Stop, minutesFromBoarding: Int)]
        let walkPoints: Int
    }

    /// Flushing Av to Fulton St on the J — the ride from the screenshots the transit work
    /// started from — with a short walk to the platform in front of it.
    private func flushingToFultonOnTheJ() throws -> Trip {
        let stops = try XCTUnwrap(
            MTASubwayData.intermediateStops(line: "J", from: "Flushing Av", to: "Fulton St"),
            "The bundled MTA data should resolve this ride"
        )
        let rideCoordinates = stops.map(\.stop.coordinate)
        let first = try XCTUnwrap(rideCoordinates.first)
        // Three points of pavement leading into the station entrance.
        let walkCoordinates = (1...3).reversed().map {
            CLLocationCoordinate2D(latitude: first.latitude - Double($0) * 0.0005, longitude: first.longitude)
        }
        let coordinates = walkCoordinates + rideCoordinates

        let ride = TransitStep(
            lineName: "J", lineShortName: "J", vehicle: "SUBWAY",
            departureStop: "Flushing Av", arrivalStop: "Fulton St",
            numStops: stops.count, headsign: "Broad St", color: nil,
            departureCoordinate: CLLocationCoordinate2D(latitude: 40.7549, longitude: -73.9840)
        )
        var route = RouteOption(
            coordinates: coordinates, travelTime: 1_500, distanceMeters: 8_000,
            summary: "via J", transitSteps: [ride]
        )
        route.transitSegments = [
            TransitSegment(
                coordinates: walkCoordinates, range: 0..<walkCoordinates.count,
                isWalk: true, lineLabel: nil, providerColor: nil, isSubway: false
            ),
            TransitSegment(
                coordinates: Array(coordinates[(walkCoordinates.count - 1)...]),
                range: walkCoordinates.count..<coordinates.count,
                isWalk: false, lineLabel: "J", providerColor: nil, isSubway: true, rideIndex: 0
            ),
        ]
        return Trip(route: route, stops: stops, walkPoints: walkCoordinates.count)
    }

    func testWalkingToThePlatformNamesTheTrainYoureCatching() throws {
        let trip = try flushingToFultonOnTheJ()
        let navigation = NavigationViewModel()
        navigation.start(route: trip.route, destinationName: "Fulton St", destinationCoordinate: trip.route.coordinates.last!)
        let start = trip.route.coordinates[0]
        navigation.update(with: CLLocation(latitude: start.latitude, longitude: start.longitude))

        XCTAssertNil(navigation.currentRide, "Still on foot")
        XCTAssertEqual(navigation.upcomingRide?.displayLine, "J")
        XCTAssertNil(navigation.stopsUntilExit, "Stop counts belong to a ride you're on")
    }

    func testRidingTheJNamesTheNextStopAndCountsWhatsLeft() throws {
        let trip = try flushingToFultonOnTheJ()
        let navigation = NavigationViewModel()
        navigation.start(route: trip.route, destinationName: "Fulton St", destinationCoordinate: trip.route.coordinates.last!)

        // Sitting at the second station of the ride.
        let onboard = trip.route.coordinates[trip.walkPoints + 1]
        navigation.update(with: CLLocation(latitude: onboard.latitude, longitude: onboard.longitude))

        XCTAssertEqual(navigation.currentRide?.displayLine, "J", "You're on the train now")
        XCTAssertNil(navigation.upcomingRide, "Nothing to transfer to on this trip")
        XCTAssertEqual(navigation.nextStopName, trip.stops[2].stop.name)
        XCTAssertEqual(navigation.stopsUntilExit, trip.stops.count - 2)
    }

    func testTheLastStopIsTheOneYouGetOffAt() throws {
        let trip = try flushingToFultonOnTheJ()
        let navigation = NavigationViewModel()
        navigation.start(route: trip.route, destinationName: "Fulton St", destinationCoordinate: trip.route.coordinates.last!)

        let secondToLast = trip.route.coordinates[trip.route.coordinates.count - 2]
        navigation.update(with: CLLocation(latitude: secondToLast.latitude, longitude: secondToLast.longitude))

        XCTAssertEqual(navigation.nextStopName, trip.stops.last?.stop.name, "Fulton St is next")
        XCTAssertEqual(navigation.stopsUntilExit, 1)
        XCTAssertEqual(navigation.activityRide, TransitRideStatus(line: "J", exit: "Fulton St", stops: 1))
        navigation.reroute(to: trip.route)
        XCTAssertEqual(navigation.activityRide?.stops, 1, "Rerouting rematches the current fix")
        navigation.reroute(to: RouteOption(coordinates: trip.route.coordinates, travelTime: 900,
                                           distanceMeters: 8000, summary: "Walk", transitSteps: []))
        XCTAssertNil(navigation.activityRide, "The replacement route has no rides")
        navigation.end()
        XCTAssertNil(navigation.activityRide)
    }

    func testTransferDoesNotCountStationsFromTheLaterRide() throws {
        let trip = try flushingToFultonOnTheJ()
        let points = trip.route.coordinates
        let ride = try XCTUnwrap(trip.route.transitSteps.first)
        var route = RouteOption(coordinates: points + points, travelTime: 3000, distanceMeters: 16000,
                                summary: "Two rides", transitSteps: [ride, ride])
        route.transitSegments = trip.route.transitSegments + [
            TransitSegment(coordinates: points, range: points.count..<(2 * points.count),
                           isWalk: false, lineLabel: "J", providerColor: nil, isSubway: true, rideIndex: 1)
        ]
        let navigation = NavigationViewModel()
        navigation.start(route: route, destinationName: "Fulton St", destinationCoordinate: points.last!)
        let point = points[points.count - 2]
        navigation.update(with: CLLocation(latitude: point.latitude, longitude: point.longitude))
        XCTAssertEqual(navigation.currentTransitSegment?.rideIndex, 0)
        XCTAssertEqual(navigation.activityRide?.stops, 1)
    }

    func testIncompleteGeometryDoesNotAnnounceExit() throws {
        let trip = try flushingToFultonOnTheJ()
        var route = trip.route
        let points = route.coordinates
        route.transitSegments = [
            TransitSegment(coordinates: Array(points.suffix(2)), range: (points.count - 2)..<points.count,
                           isWalk: false, lineLabel: "J", providerColor: nil, isSubway: true, rideIndex: 0)
        ]
        let navigation = NavigationViewModel()
        navigation.start(route: route, destinationName: "Fulton St", destinationCoordinate: points.last!)
        let point = points[points.count - 2]
        navigation.update(with: CLLocation(latitude: point.latitude, longitude: point.longitude))
        XCTAssertEqual(navigation.activityRide, TransitRideStatus(line: "J", exit: "Fulton St", stops: nil))
    }

    func testUndergroundStartUsesTimetableWithoutInventingObservedProgress() throws {
        let trip = try flushingToFultonOnTheJ()
        let coordinates = trip.stops.map(\.stop.coordinate)
        var ride = trip.route.transitSteps[0]
        ride.departureISO = Formatters.iso8601.string(from: Date().addingTimeInterval(-300))
        ride.arrivalISO = Formatters.iso8601.string(from: Date().addingTimeInterval(60))
        var route = RouteOption(coordinates: coordinates, travelTime: 600, distanceMeters: 8000,
                                summary: "J", transitSteps: [ride])
        route.transitSegments = [TransitSegment(coordinates: coordinates, range: coordinates.indices,
                                               isWalk: false, lineLabel: "J", providerColor: nil,
                                               isSubway: true, rideIndex: 0)]
        let navigation = NavigationViewModel()
        navigation.start(route: route, destinationName: "Fulton", destinationCoordinate: try XCTUnwrap(coordinates.last))
        XCTAssertNotNil(navigation.activityRide?.estimatedExit)
        XCTAssertNil(navigation.activityRide?.stops)
        XCTAssertNil(navigation.currentLocation)
        navigation.end()
        XCTAssertNil(navigation.exitSchedule)
    }

    func testScheduledExitRequiresLostFixAndSharesObservedAlert() {
        let now = Date()
        let plan = ExitSchedule(index: 0, line: "J", exit: "Fulton", departure: now.addingTimeInterval(-300),
                                arrival: now.addingTimeInterval(90))
        XCTAssertFalse(plan.isDue(at: now.addingTimeInterval(-1), fix: nil))
        XCTAssertFalse(plan.isDue(at: now, fix: now))
        XCTAssertTrue(plan.isDue(at: now, fix: nil))
        XCTAssertFalse(plan.isDue(at: plan.arrival, fix: nil))
        XCTAssertFalse(plan.estimate.getOffNext)
        var alerts = RideAlerts()
        XCTAssertTrue(alerts.consume(plan.estimate, index: 0))
        XCTAssertFalse(alerts.consume(.init(line: "J", exit: "Fulton", stops: 1), index: 0))
    }

    func testExitAlertOncePerLegDespiteRegressionAndTransfer() {
        var alerts = RideAlerts()
        let next = TransitRideStatus(line: "J", exit: "Fulton St", stops: 1)
        let earlier = TransitRideStatus(line: "J", exit: "Fulton St", stops: 2)
        XCTAssertFalse(alerts.consume(earlier, index: 0))
        XCTAssertTrue(alerts.consume(next, index: 0))
        XCTAssertFalse(alerts.consume(next, index: 0))
        XCTAssertFalse(alerts.consume(earlier, index: 0))
        XCTAssertFalse(alerts.consume(nil, index: nil))
        XCTAssertFalse(alerts.consume(next, index: 0))
        XCTAssertTrue(alerts.consume(next, index: 1))
    }
}
