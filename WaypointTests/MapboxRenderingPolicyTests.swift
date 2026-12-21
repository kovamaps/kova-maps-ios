import MapboxMaps
import XCTest
@testable import Waypoint

final class MapboxRenderingPolicyTests: XCTestCase {
    func testFullRateOnlyForBrowsingOnACoolPhone() {
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .nominal), 120)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .fair), 60)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: true, thermalState: .nominal), 60)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .serious), 60)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .critical), 60)
    }

    func testFollowingADriveRunsAtSixtyAndThirtyWhenHot() {
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .nominal, following: true), 60)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .fair, following: true), 60)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .serious, following: true), 30)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: true, thermalState: .critical, following: true), 30)
    }

    /// The phone warming up and cooling down mid-drive, and Low Power Mode coming and going:
    /// the map's and the glide's ceilings step down and back up with the preferred rate.
    func testThermalAndPowerTransitionsMoveTheCeiling() {
        let steps: [(ProcessInfo.ThermalState, Bool, Float)] = [
            (.nominal, false, 60), (.fair, false, 60), (.serious, false, 30), (.critical, false, 30),
            (.serious, false, 30), (.nominal, true, 60), (.nominal, false, 60),
        ]
        for (thermal, lowPower, expected) in steps {
            let preferred = MapboxFrameRate.preferred(lowPowerMode: lowPower, thermalState: thermal, following: true)
            XCTAssertEqual(preferred, expected)
            XCTAssertEqual(MapboxFrameRate.map(preferred: preferred, cap: nil, carScreen: false).range.upperBound, expected)
            XCTAssertEqual(MapboxFrameRate.glide(preferred: preferred, cap: nil, carScreen: false).maximum, expected)
        }
        // Browsing: 120 cool, 60 warm or in Low Power Mode, and back.
        for (thermal, lowPower, expected) in [(ProcessInfo.ThermalState.nominal, false, Float(120)), (.fair, false, 60),
                                              (.nominal, true, 60), (.nominal, false, 120)] {
            let preferred = MapboxFrameRate.preferred(lowPowerMode: lowPower, thermalState: thermal)
            XCTAssertEqual(MapboxFrameRate.map(preferred: preferred, cap: nil, carScreen: false).range.upperBound, expected)
        }
    }

    func testFineDetailOnlyOnACoolPhoneOutOfLowPowerMode() {
        XCTAssertTrue(MapboxFrameRate.showsFineDetail(lowPowerMode: false, thermalState: .nominal))
        XCTAssertFalse(MapboxFrameRate.showsFineDetail(lowPowerMode: true, thermalState: .nominal))
        XCTAssertFalse(MapboxFrameRate.showsFineDetail(lowPowerMode: false, thermalState: .fair))
    }

    func testDotHoldsStillOnlyWhenStoppedAndWithinGPSWander() {
        XCTAssertTrue(MapboxGlideDriver.holdsStill(speed: 0, metresOff: 1.5))
        XCTAssertTrue(MapboxGlideDriver.holdsStill(speed: 0.3, metresOff: 2.9))
        XCTAssertFalse(MapboxGlideDriver.holdsStill(speed: 0, metresOff: 5))
        XCTAssertFalse(MapboxGlideDriver.holdsStill(speed: 4, metresOff: 1))
        // Unknown speed (-1) is not "stopped".
        XCTAssertFalse(MapboxGlideDriver.holdsStill(speed: -1, metresOff: 1))
        XCTAssertEqual(MapboxGlideDriver.metres(fromLat: 28.5, lon: -81.4, toLat: 28.5001, lon: -81.4), 11.13, accuracy: 0.05)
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
        XCTAssertEqual(CarPlayMapStyle.preset(for: .light), .day)
        XCTAssertEqual(CarPlayMapStyle.preset(for: .unspecified), .day)
        XCTAssertEqual(CarPlayMapStyle.preset(for: .dark), .night)
    }

    func testACarScreenHalvesTheDrawing() {
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .nominal, following: true, carScreen: true), 30)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .nominal, carScreen: true), 30, "browsing on the phone too")
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .serious, following: true, carScreen: true), 20)
        XCTAssertEqual(MapboxFrameRate.preferred(lowPowerMode: false, thermalState: .nominal, following: true), 60, "no car, as before")
    }
}
