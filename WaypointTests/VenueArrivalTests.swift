import CoreLocation
import XCTest
@testable import Waypoint

final class VenueArrivalTests: XCTestCase {
    private let mco = KnownVenue(name: "Orlando International Airport", shortName: "MCO",
                                 center: CLLocationCoordinate2D(latitude: 28.4265, longitude: -81.3085),
                                 radius: 2_000, kind: .airport)

    private func fix(_ lat: Double, _ lon: Double, accuracy: Double = 20) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon), altitude: 0,
                   horizontalAccuracy: accuracy, verticalAccuracy: 10, timestamp: Date())
    }

    func testOpensTheVenueOncePerVisit() {
        var arrival = VenueArrival()
        let inside = fix(28.4300, -81.3080)
        XCTAssertEqual(arrival.venueToPresent(at: inside, venue: mco, cameraIsFree: true), mco)
        XCTAssertNil(arrival.venueToPresent(at: inside, venue: mco, cameraIsFree: true))
        // Leaving and coming back is a new visit.
        XCTAssertNil(arrival.venueToPresent(at: fix(28.5, -81.4), venue: nil, cameraIsFree: true))
        XCTAssertEqual(arrival.venueToPresent(at: inside, venue: mco, cameraIsFree: true), mco)
    }

    func testWaitsForAFreeCameraAndAGoodFix() {
        var arrival = VenueArrival()
        let inside = fix(28.4300, -81.3080)
        XCTAssertNil(arrival.venueToPresent(at: inside, venue: mco, cameraIsFree: false))
        XCTAssertNil(arrival.venueToPresent(at: fix(28.43, -81.308, accuracy: 900), venue: mco, cameraIsFree: true))
        XCTAssertNil(arrival.venueToPresent(at: fix(28.43, -81.308, accuracy: -1), venue: mco, cameraIsFree: true))
        // Still owed once the camera frees up.
        XCTAssertEqual(arrival.venueToPresent(at: inside, venue: mco, cameraIsFree: true), mco)
    }

    func testAVagueFixDoesNotEndTheVisit() {
        var arrival = VenueArrival()
        let inside = fix(28.4300, -81.3080)
        XCTAssertNotNil(arrival.venueToPresent(at: inside, venue: mco, cameraIsFree: true))
        XCTAssertNil(arrival.venueToPresent(at: fix(28.5, -81.4, accuracy: 2_000), venue: nil, cameraIsFree: true))
        XCTAssertNil(arrival.venueToPresent(at: inside, venue: mco, cameraIsFree: true))
    }

    func testFindsListedVenuesAndNearbyFoundTerminals() {
        let here = CLLocationCoordinate2D(latitude: 33.6407, longitude: -84.4277)
        let atl = KnownVenue(name: "ATL Airport", shortName: "ATL",
                             center: CLLocationCoordinate2D(latitude: 33.6410, longitude: -84.4280), radius: 2_500, kind: .airport)
        XCTAssertEqual(VenueArrival.venue(at: here, listed: [mco], found: atl), atl)
        XCTAssertNil(VenueArrival.venue(at: CLLocationCoordinate2D(latitude: 33.66, longitude: -84.43), listed: [mco], found: atl))
        XCTAssertEqual(VenueArrival.venue(at: mco.center, listed: [mco], found: atl), mco)
    }

    func testDeviceFloorMovesThePickerOnlyWhenItChanges() {
        var follower = DeviceFloorFollower()
        let floors: [Double] = [1, 2, 3]
        XCTAssertEqual(follower.floorToSelect(deviceFloor: 0, available: floors), 1)
        // Same floor again: a floor picked by hand is left alone.
        XCTAssertNil(follower.floorToSelect(deviceFloor: 0, available: floors))
        XCTAssertEqual(follower.floorToSelect(deviceFloor: 2, available: floors), 3)
        XCTAssertNil(follower.floorToSelect(deviceFloor: 7, available: floors))
        XCTAssertNil(follower.floorToSelect(deviceFloor: nil, available: floors))
        XCTAssertEqual(follower.floorToSelect(deviceFloor: 2, available: floors), 3)
        XCTAssertEqual(follower.floorToSelect(deviceFloor: -1, available: [-1, 0, 1], groundIsZero: true), -1)
    }
}
