import CoreLocation
import MapboxMaps
import XCTest
@testable import Waypoint

final class MapboxIndoorSelectionTests: XCTestCase {
    private func label(name: String?, coordinate: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 40.643, longitude: -73.781)) -> Feature {
        var feature = Feature(geometry: .point(Point(coordinate)))
        if let name { feature.properties = ["name": .string(name)] }
        return feature
    }

    func testNamedLabelPreservesItsLocationAndTrimsName() throws {
        let item = try XCTUnwrap(MapboxIndoorSelection.mapItem(for: label(name: "  Coffee Bar\n")))
        XCTAssertEqual(item.name, "Coffee Bar")
        XCTAssertEqual(item.location.coordinate.latitude, 40.643, accuracy: 0.000001)
        XCTAssertEqual(item.location.coordinate.longitude, -73.781, accuracy: 0.000001)
    }

    func testGateNameIsPreserved() {
        XCTAssertEqual(MapboxIndoorSelection.mapItem(for: label(name: "B42"))?.name, "B42")
    }

    func testUnnamedAndBlankLabelsDoNotConsumeATap() {
        XCTAssertNil(MapboxIndoorSelection.mapItem(for: label(name: nil)))
        XCTAssertNil(MapboxIndoorSelection.mapItem(for: label(name: " \n ")))
    }

    func testAnUnnamedRestroomOrLiftOpensByWhatItsBadgeShows() {
        for (type, name) in [("restrooms", "Restroom"), ("elevator", "Elevator"), ("stairs", "Stairs"), ("escalator", "Escalator")] {
            var feature = label(name: nil)
            feature.properties = ["type": .string(type)]
            XCTAssertEqual(MapboxIndoorSelection.mapItem(for: feature)?.name, name)
            feature.properties = ["type": .string(type), "name": .string(" ")]
            XCTAssertEqual(MapboxIndoorSelection.mapItem(for: feature)?.name, name)
        }
    }

    func testAWheelchairLiftIsTwoWords() {
        var feature = label(name: "Wheelchairlift")
        feature.properties = ["type": .string("wheelchairlift"), "name": .string("Wheelchairlift")]
        XCTAssertEqual(MapboxIndoorSelection.mapItem(for: feature)?.name, "Wheelchair Lift")
    }

    func testInvalidCoordinatesAndNonPointFeaturesAreRejected() {
        XCTAssertNil(MapboxIndoorSelection.mapItem(for: label(name: "Shop", coordinate: CLLocationCoordinate2D(latitude: 100, longitude: 0))))
        var feature = Feature(geometry: .lineString(LineString([
            CLLocationCoordinate2D(latitude: 40.643, longitude: -73.781),
            CLLocationCoordinate2D(latitude: 40.644, longitude: -73.781)
        ])))
        feature.properties = ["name": .string("Concourse")]
        XCTAssertNil(MapboxIndoorSelection.mapItem(for: feature))
        feature.geometry = nil
        XCTAssertNil(MapboxIndoorSelection.mapItem(for: feature))
    }
}
