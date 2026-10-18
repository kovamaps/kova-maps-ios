import CoreLocation
import MapKit
import SwiftUI
import XCTest
@testable import Waypoint

/// The camera arc is the most visible thing on the map and the easiest to get subtly wrong — too
/// slow and tapping a result feels like a hang, too flat and it may as well have cut. The shape of
/// it is pinned down here rather than judged by eye on one device.
@MainActor
final class MapCameraFlightTests: XCTestCase {
    private let brooklyn = CLLocationCoordinate2D(latitude: 40.7000, longitude: -73.9500)
    private let midtown = CLLocationCoordinate2D(latitude: 40.7580, longitude: -73.9855)

    // MARK: Duration

    func testAFlightAcrossTheRoomIsQuickButNotInstant() {
        // A tap on something already on screen still gets a beat of movement, so the map reads as
        // having travelled rather than blinked.
        let duration = MapCameraFlightPlan.duration(travelMetres: 40)
        XCTAssertEqual(duration, 0.7, accuracy: 0.01)
    }

    func testFurtherTakesLonger() {
        let blocks = MapCameraFlightPlan.duration(travelMetres: 500)
        let acrossTown = MapCameraFlightPlan.duration(travelMetres: 8_000)
        XCTAssertGreaterThan(acrossTown, blocks)
    }

    /// The cap is the whole reason this doesn't just use Apple's sample-code formula, which runs
    /// to five seconds and turns "show me that coffee shop" into a wait.
    func testNoFlightEverDrags() {
        for metres in [50_000.0, 500_000.0, 12_000_000.0] {
            XCTAssertLessThanOrEqual(MapCameraFlightPlan.duration(travelMetres: metres), 1.8)
        }
    }

    func testAGarbageDistanceStillGivesAUsableDuration() {
        // Nothing should be able to produce a zero-length or negative animation.
        XCTAssertEqual(MapCameraFlightPlan.duration(travelMetres: -1), 0.7, accuracy: 0.01)
    }

    // MARK: The arc

    /// A short hop shouldn't bounce. If the apex came out above where the camera already is, the
    /// map would lift and drop again to move two streets over, which looks like a twitch.
    func testAShortHopHoldsItsHeightInsteadOfBouncing() {
        let apex = MapCameraFlightPlan.apexDistance(travelMetres: 300, start: 1_200, end: 1_200)
        XCTAssertEqual(apex, 1_200, accuracy: 1)
    }

    func testALongHopClimbsHighEnoughToSeeTheWholeTrip() {
        // Ten kilometres of ground has to be roughly in frame at the top of the arc, otherwise
        // the flight is a blur across tiles rather than a journey you can follow.
        let apex = MapCameraFlightPlan.apexDistance(travelMetres: 10_000, start: 1_200, end: 1_200)
        XCTAssertGreaterThan(apex, 10_000)
    }

    func testTheArcNeverLeavesTheAtmosphere() {
        let apex = MapCameraFlightPlan.apexDistance(
            travelMetres: 12_000_000, start: 1_000, end: 1_000
        )
        XCTAssertLessThanOrEqual(apex, 2_000_000)
    }

    /// Whichever end is higher sets the floor, so a flight down from a continent-wide view
    /// descends the whole way rather than climbing first.
    func testTheArcNeverDipsBelowEitherEnd() {
        let apex = MapCameraFlightPlan.apexDistance(travelMetres: 500, start: 900_000, end: 800)
        XCTAssertGreaterThanOrEqual(apex, 900_000)
    }

    // MARK: Distance

    func testTravelDistanceIsGroundDistance() {
        let metres = MapCameraFlightPlan.travelMetres(from: brooklyn, to: midtown)
        // Brooklyn to midtown is a little under 7km as the crow flies.
        XCTAssertEqual(metres, 6_800, accuracy: 600)
    }

    // MARK: Landing where the trip continues

    /// The flight that drops you into navigation aims at `followCamera`, and the trip then holds
    /// `followUser`. If those two ever describe different cameras, the swoop lands somewhere the
    /// first GPS fix immediately yanks it away from — which is exactly the lurch the flight was
    /// added to remove.
    func testTheNavigationFlightLandsWhereTheTripThenHolds() throws {
        let model = MapViewModel()
        let here = CLLocation(latitude: brooklyn.latitude, longitude: brooklyn.longitude)

        let target = model.followCamera(at: here, heading: 90, speed: 10)
        model.followUser(at: here, heading: 90, speed: 10)
        let held = try XCTUnwrap(model.cameraPosition.camera)

        XCTAssertEqual(target.distance, held.distance, accuracy: 0.5)
        XCTAssertEqual(target.pitch, held.pitch, accuracy: 0.5)
        XCTAssertEqual(target.heading, held.heading, accuracy: 0.5)
        XCTAssertEqual(
            target.centerCoordinate.latitude, held.centerCoordinate.latitude, accuracy: 0.00001
        )
        XCTAssertEqual(
            target.centerCoordinate.longitude, held.centerCoordinate.longitude, accuracy: 0.00001
        )
    }

    /// Adopting a landed camera has to update the heading bookkeeping too, or the first turn
    /// after a flight takes the long way round the compass.
    func testAdoptingALandedCameraKeepsTheNextTurnShort() throws {
        let model = MapViewModel()
        let here = CLLocation(latitude: brooklyn.latitude, longitude: brooklyn.longitude)

        // The map ends a flight facing 350°, without that ever going through `commanding`.
        model.adoptCamera(
            MapCamera(centerCoordinate: brooklyn, distance: 1_200, heading: 350, pitch: 0)
        )
        // Now ask for 10°, which is ten degrees clockwise, not 340 anticlockwise.
        model.followUser(at: here, heading: 10, speed: 12)

        let camera = try XCTUnwrap(model.cameraPosition.camera)
        XCTAssertEqual(camera.heading, 370, accuracy: 0.5)
    }
}
