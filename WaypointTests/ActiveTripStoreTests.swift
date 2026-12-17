import CoreLocation
import XCTest
@testable import Waypoint

/// The trip on disk is what a driver gets back after the app dies mid-drive, so it has to survive
/// the round trip intact — and it has to refuse to hand back something too old to still be the
/// trip anyone is on.
@MainActor
final class ActiveTripStoreTests: XCTestCase {
    private let store = ActiveTripStore.shared

    override func setUp() {
        super.setUp()
        store.clear()
    }

    override func tearDown() {
        store.clear()
        super.tearDown()
    }

    func testSavesAndRestoresATrip() throws {
        let route = drivingRoute()
        store.save(
            route: route,
            destinationName: "Prospect Park",
            destinationCoordinate: CLLocationCoordinate2D(latitude: 40.6602, longitude: -73.9690),
            stops: [CLLocationCoordinate2D(latitude: 40.6800, longitude: -73.9600)],
            force: true
        )

        let restored = try XCTUnwrap(store.resumableTrip())

        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var activities: [String] = []
        navigation.resume(restored, location: nil) {
            XCTAssertTrue(navigation.isActive)
            XCTAssertEqual(navigation.remainingMinutes, TripDuration.minutes(seconds: route.travelTime))
            activities.append(navigation.destinationName)
        }
        XCTAssertEqual(activities, ["Prospect Park"])
        XCTAssertEqual(restored.destinationName, "Prospect Park")
        XCTAssertEqual(restored.stops.count, 1)
        XCTAssertEqual(restored.coordinates.count, route.coordinates.count)
        XCTAssertEqual(restored.route.steps.map(\.instruction), route.steps.map(\.instruction))
        XCTAssertEqual(restored.route.distanceMeters, route.distanceMeters)
        // The maneuver survives, which is what the banner's turn arrow is drawn from.
        XCTAssertEqual(restored.route.steps.first?.maneuver, "TURN_LEFT")
    }

    func testClearingRemovesTheTrip() {
        store.save(
            route: drivingRoute(),
            destinationName: "Prospect Park",
            destinationCoordinate: CLLocationCoordinate2D(latitude: 40.6602, longitude: -73.9690),
            stops: [],
            force: true
        )
        store.clear()

        XCTAssertNil(store.resumableTrip())
    }

    func testWalkingModeSurvivesRelaunch() throws {
        store.save(route: drivingRoute(), destinationName: "Park",
                   destinationCoordinate: CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9),
                   stops: [], force: true, travelMode: "walking")
        XCTAssertEqual(try XCTUnwrap(store.resumableTrip()).travelMode, "walking")
    }

    /// A transit itinerary's value is in departure times and live arrivals; handing one back
    /// twenty minutes later would put a rider on a train that's long gone.
    func testDoesNotSaveTransitTrips() {
        var route = drivingRoute()
        route.transitSegments = [
            TransitSegment(
                coordinates: route.coordinates,
                range: 0..<route.coordinates.count,
                isWalk: false,
                lineLabel: "J",
                providerColor: nil,
                isSubway: true
            )
        ]

        store.save(
            route: route,
            destinationName: "Broadway Junction",
            destinationCoordinate: CLLocationCoordinate2D(latitude: 40.6788, longitude: -73.9050),
            stops: [],
            force: true
        )

        XCTAssertNil(store.resumableTrip())
    }

    /// Without `force` a save is throttled, so the route isn't re-encoded on every GPS fix.
    func testThrottlesRepeatedSaves() throws {
        let first = drivingRoute()
        store.save(
            route: first, destinationName: "First",
            destinationCoordinate: CLLocationCoordinate2D(latitude: 40.66, longitude: -73.96),
            stops: [], force: true
        )
        store.save(
            route: first, destinationName: "Second",
            destinationCoordinate: CLLocationCoordinate2D(latitude: 40.66, longitude: -73.96),
            stops: []
        )

        XCTAssertEqual(try XCTUnwrap(store.resumableTrip()).destinationName, "First")
    }

    /// Where the stops fall along the route has to survive the relaunch too.
    ///
    /// Without it `NavigationViewModel.markPassedStops` has nothing to compare progress against
    /// after a resume, so a stop reached since the app came back never gets ticked off and the
    /// next reroute sends the driver back through it.
    func testStopPositionsSurviveARelaunch() throws {
        var route = drivingRoute()
        route.stopIndices = [3, 7]
        store.save(
            route: route,
            destinationName: "Home",
            destinationCoordinate: route.coordinates.last!,
            stops: [route.coordinates[3], route.coordinates[7]],
            force: true
        )

        XCTAssertEqual(try XCTUnwrap(store.resumableTrip()).route.stopIndices, [3, 7])
    }

    /// Mid-drive the store is handed what's *left* while the route still carries an index for
    /// every stop the trip began with. Saving the whole list would put an index behind the driver
    /// on resume and mark the stop still ahead as already visited — worse than saving nothing.
    func testOnlyTheRemainingStopsPositionsAreSaved() throws {
        var route = drivingRoute()
        route.stopIndices = [3, 7]
        store.save(
            route: route,
            destinationName: "Home",
            destinationCoordinate: route.coordinates.last!,
            stops: [route.coordinates[7]],   // the first stop is already behind us
            force: true
        )

        let restored = try XCTUnwrap(store.resumableTrip())
        XCTAssertEqual(restored.stops.count, 1)
        XCTAssertEqual(restored.route.stopIndices, [7], "The index kept must be the one still ahead")
    }

    /// A trip is offered only to whoever saved it: another account, or the guest, gets nothing
    /// and the copy is deleted.
    func testOnlyTheTripsOwnerIsOfferedIt() throws {
        store.save(route: drivingRoute(), destinationName: "Alice's office",
                   destinationCoordinate: CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9),
                   stops: [], force: true, owner: "account.alice")
        XCTAssertNotNil(store.resumableTrip(for: "account.alice"))
        XCTAssertNil(store.resumableTrip(for: "account.bob"))
        XCTAssertNil(store.resumableTrip(for: "account.alice"), "deleted, not just hidden")
    }

    /// The Resume button answers only in the account session the offer was made in.
    func testAResumeOfferLapsesWithTheAccountSession() throws {
        store.save(route: drivingRoute(), destinationName: "Home",
                   destinationCoordinate: CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9),
                   stops: [], force: true, owner: "guest")
        let trip = try XCTUnwrap(store.resumableTrip(for: "guest"))
        let offer = ActiveTripStore.ResumeOffer(trip: trip, session: 3)
        XCTAssertNotNil(offer.tripIfCurrent(session: 3))
        XCTAssertNil(offer.tripIfCurrent(session: 4), "signed in, out or switched since: nothing to resume")
    }

    /// Trips written before stop positions were saved still have to open.
    func testATripSavedWithoutStopPositionsStillDecodes() throws {
        store.save(
            route: drivingRoute(),
            destinationName: "Home",
            destinationCoordinate: CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9),
            stops: [],
            force: true
        )
        XCTAssertEqual(try XCTUnwrap(store.resumableTrip()).route.stopIndices, [])
    }

    private func drivingRoute() -> RouteOption {
        let coordinates = (0..<10).map {
            CLLocationCoordinate2D(latitude: 40.700 + Double($0) * 0.001, longitude: -73.950)
        }
        return RouteOption(
            coordinates: coordinates,
            travelTime: 720,
            distanceMeters: 1_100,
            summary: "via Bushwick Ave",
            transitSteps: [],
            steps: [
                RouteStep(
                    instruction: "Turn left onto Bushwick Ave",
                    distanceMeters: 400,
                    startCoordinate: coordinates[0],
                    maneuver: "TURN_LEFT"
                ),
                RouteStep(
                    instruction: "Arrive at your destination",
                    distanceMeters: 0,
                    startCoordinate: coordinates.last,
                    maneuver: nil
                ),
            ]
        )
    }
}
