import CoreLocation
import XCTest
@testable import Waypoint

final class ServiceRegionTests: XCTestCase {
    private let manhattan = CLLocationCoordinate2D(latitude: 40.7549, longitude: -73.9840)
    private let losAngeles = CLLocationCoordinate2D(latitude: 34.0522, longitude: -118.2437)
    private let chicago = CLLocationCoordinate2D(latitude: 41.8781, longitude: -87.6298)

    private func ride(line: String, boarding: CLLocationCoordinate2D?) -> TransitStep {
        TransitStep(
            lineName: "\(line) Line", lineShortName: line, vehicle: "SUBWAY",
            departureStop: "Union Station", arrivalStop: "7th St", numStops: 5,
            headsign: nil, color: "#0072BC", departureCoordinate: boarding
        )
    }

    func testRegionBoundaries() {
        XCTAssertTrue(ServiceRegion.isWithinNYC(manhattan))
        XCTAssertFalse(ServiceRegion.isWithinNYC(losAngeles))
        XCTAssertFalse(ServiceRegion.isWithinNYC(chicago))
    }

    func testRideWithoutBoardingPointNeverUsesMTAData() {
        XCTAssertFalse(ServiceRegion.hasMTAData(boardingAt: nil))
        XCTAssertFalse(ride(line: "A", boarding: nil).usesMTAData)
    }

    func testNewYorkRideUsesMTAData() {
        XCTAssertTrue(ride(line: "A", boarding: manhattan).usesMTAData)
    }

    func testOtherCityLineLetterIsNotMatchedToTheMTA() {
        let la = ride(line: "A", boarding: losAngeles)
        XCTAssertFalse(la.usesMTAData)
        XCTAssertEqual(la.displayLine, "A")
    }
}
