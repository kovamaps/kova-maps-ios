import XCTest
@testable import Waypoint

/// A fresh install opens in Explore, and a screenshot run's `-WaypointDebugMapMode` isn't saved
/// as the user's choice (a later launch opened in Transit with no store labels).
final class MapModeDefaultTests: XCTestCase {
    func testFreshInstallOpensInExplore() {
        let defaults = UserDefaults(suiteName: "MapModeDefaultTests-\(UUID().uuidString)")!
        XCTAssertEqual(Preferences.mapMode(defaults), .explore)
    }

    func testDebugOverrideIsNotSavedButAUserChangeIs() {
        XCTAssertFalse(MapScreen.persistsMapMode(.transit, debugOverride: .transit))
        XCTAssertTrue(MapScreen.persistsMapMode(.explore, debugOverride: .transit))
        XCTAssertTrue(MapScreen.persistsMapMode(.transit, debugOverride: nil))
    }
}
