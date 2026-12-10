import CoreLocation
import MapboxMaps
import XCTest
@testable import Waypoint

final class BuildingFootprintTests: XCTestCase {
    func testFileAddressFollowsTheTileGrid() {
        XCTAssertEqual(BuildingFootprintService.fileURL(x: 4465, y: 6833).absoluteString,
                       "https://tiles.kovamaps.com/buildings/v1/14/4465/6833.json")
    }

    func testBuildingsBecomeClosedOutlinesInTheirTile() throws {
        let data = Data(#"{"x":4465,"y":6833,"b":[[6,0,0,4096,0,4096,4096,0,4096],[0,100,100,200,100,200,200]]}"#.utf8)
        let shapes = BuildingFootprintService.shapes(from: data, x: 4465, y: 6833)
        XCTAssertEqual(shapes.count, 2)
        guard case .polygon(let polygon) = shapes[0].geometry else { return XCTFail("not a polygon") }
        let ring = polygon.coordinates[0]
        XCTAssertEqual(ring.count, 5)
        XCTAssertEqual(ring.first?.latitude, ring.last?.latitude)
        let northWest = TreeCoverService.coordinate(tileX: 4465, tileY: 6833)
        let southEast = TreeCoverService.coordinate(tileX: 4466, tileY: 6834)
        XCTAssertEqual(ring[0].longitude, northWest.longitude, accuracy: 1e-9)
        XCTAssertEqual(ring[0].latitude, northWest.latitude, accuracy: 1e-9)
        XCTAssertEqual(ring[2].longitude, southEast.longitude, accuracy: 1e-9)
        XCTAssertEqual(ring[2].latitude, southEast.latitude, accuracy: 1e-9)
        XCTAssertEqual(shapes[0].properties?["h"], .number(6))
        // No height in the source: a house.
        XCTAssertEqual(shapes[1].properties?["h"], .number(BuildingFootprintService.defaultHeight))
    }

    func testBrokenBuildingsAndFilesAreDropped() {
        let data = Data(#"{"x":1,"y":1,"b":[[3,0,0,10,10],[3,0,0,10,0,10,10,5],[3,0,0,10,0,10,10]]}"#.utf8)
        XCTAssertEqual(BuildingFootprintService.shapes(from: data, x: 1, y: 1).count, 1)
        XCTAssertTrue(BuildingFootprintService.shapes(from: Data("not json".utf8), x: 1, y: 1).isEmpty)
    }

    func testALowHeightIsRaisedToAHouse() {
        // The source rounds some estimates to a metre or two; drawn so, a house is a slab.
        let data = Data(#"{"x":1,"y":1,"b":[[1,0,0,100,0,100,100],[9,0,0,100,0,100,100]]}"#.utf8)
        let shapes = BuildingFootprintService.shapes(from: data, x: 1, y: 1)
        XCTAssertEqual(shapes[0].properties?["h"], .number(BuildingFootprintService.minimumHeight))
        XCTAssertEqual(shapes[1].properties?["h"], .number(9))
    }

    func testTheCarsFlatShapesHandOverWhereMapboxsDo() {
        XCTAssertNotEqual(MapboxExtraBuildingLayers.flatLayerID, MapboxExtraBuildingLayers.standingLayerID)
        XCTAssertGreaterThanOrEqual(MapboxBuildingShapes.minimumZoom, 14)
        XCTAssertLessThan(MapboxBuildingShapes.fadeOutFrom, MapboxBuildingShapes.fadeOutTo)
    }
}

final class BuildingFootprintDecodeTests: XCTestCase {
    func testUnreadableFileIsNotAnEmptyTile() {
        XCTAssertNil(BuildingFootprintService.decodedShapes(from: Data("<html>".utf8), x: 1, y: 1))
        XCTAssertEqual(BuildingFootprintService.decodedShapes(from: Data(#"{"x":1,"y":1,"b":[]}"#.utf8), x: 1, y: 1)?.count, 0)
    }
}
