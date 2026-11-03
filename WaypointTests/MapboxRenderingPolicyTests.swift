import MapboxMaps
import XCTest
@testable import Waypoint

final class MapboxRenderingPolicyTests: XCTestCase {
    func testFullRateWhenCoolAndNotInLowPowerMode() {
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .nominal), 120)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .fair), 120)
    }

    func testSixtyHertzInLowPowerModeOrWhenHot() {
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: true, thermalState: .nominal), 60)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .serious), 60)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .critical), 60)
    }

    func testSatelliteSourceOrRasterErrorsCountAsLostImagery() {
        XCTAssertTrue(MapboxImageryError.indicatesLostImagery(sourceId: "mapbox-satellite", message: "Failed to load tile"))
        XCTAssertTrue(MapboxImageryError.indicatesLostImagery(sourceId: nil, message: "Raster tile request failed"))
    }

    func testRateLimitStatusCountsAsLostImagery() {
        XCTAssertTrue(MapboxImageryError.indicatesLostImagery(sourceId: nil, message: "HTTP status 429 Too Many Requests"))
        XCTAssertTrue(MapboxImageryError.indicatesLostImagery(sourceId: nil, message: "Request failed (429)"))
    }

    func testTileCoordinatesContaining429AreNotARateLimit() {
        XCTAssertFalse(MapboxImageryError.indicatesLostImagery(sourceId: "composite", message: "Failed to load /v4/mapbox.mapbox-streets-v8/14/4290/6105.vector.pbf"))
        XCTAssertFalse(MapboxImageryError.indicatesLostImagery(sourceId: nil, message: "Tile 1429 not found"))
    }

    func testUnrelatedVectorErrorsAreIgnored() {
        XCTAssertFalse(MapboxImageryError.indicatesLostImagery(sourceId: "composite", message: "Sprite not found"))
    }
}

final class CarPlayMapStyleTests: XCTestCase {
    func testDayAndNightPickDifferentDrivingStyles() {
        XCTAssertEqual(CarPlayMapStyle.uri(for: .light).rawValue, "mapbox://styles/mapbox/navigation-day-v1")
        XCTAssertEqual(CarPlayMapStyle.uri(for: .unspecified).rawValue, "mapbox://styles/mapbox/navigation-day-v1")
        XCTAssertEqual(CarPlayMapStyle.uri(for: .dark).rawValue, "mapbox://styles/mapbox/navigation-night-v1")
    }
}
