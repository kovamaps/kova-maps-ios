#if DEBUG
import CoreLocation
import MapKit
import XCTest
@testable import Waypoint

/// UI tests launch with `-WaypointDebugFreshState YES` so one test's leftovers (a trip cut off
/// mid-navigation, a map mode) don't greet the next; without the flag nothing is touched.
@MainActor
final class DebugFreshStateTests: XCTestCase {
    private let store = ActiveTripStore(testFile: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    private var defaults: UserDefaults!
    private let suiteName = "DebugFreshStateTests." + UUID().uuidString

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(MapMode.satellite.rawValue, forKey: Preferences.mapModeKey)
        defaults.set(MapLook.night.rawValue, forKey: MapLook.storageKey)
        store.save(
            route: RouteOption(
                coordinates: [CLLocationCoordinate2D(latitude: 40.70, longitude: -73.95),
                              CLLocationCoordinate2D(latitude: 40.71, longitude: -73.94)],
                travelTime: 600,
                distanceMeters: 1_500,
                summary: "via Bushwick Ave",
                transitSteps: [],
                steps: []
            ),
            destinationName: "Prospect Park",
            destinationCoordinate: CLLocationCoordinate2D(latitude: 40.71, longitude: -73.94),
            stops: [],
            force: true
        )
    }

    override func tearDown() {
        store.clear()
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testTheFlagDropsTheSavedTripAndMapMode() {
        XCTAssertNotNil(store.resumableTrip(), "precondition: a trip to drop")
        defaults.set(true, forKey: DebugFreshState.argument)

        DebugFreshState.applyIfRequested(defaults: defaults, tripStore: store)

        XCTAssertNil(store.resumableTrip(), "The next launch mustn't offer to resume a test's trip")
        XCTAssertNil(defaults.string(forKey: Preferences.mapModeKey))
        XCTAssertNil(defaults.string(forKey: MapLook.storageKey))
    }

    func testStopEditorRequestIsConsumedOnce() {
        let directions = DirectionsViewModel(defaults: defaults)
        XCTAssertFalse(directions.consumeStopEditorRequest())
        directions.addStop(MKMapItem(location: CLLocation(latitude: 40.71, longitude: -73.94), address: nil))
        XCTAssertTrue(directions.consumeStopEditorRequest())
        XCTAssertFalse(directions.consumeStopEditorRequest())
        directions.stop()
    }

    func testWithoutTheFlagNothingIsTouched() {
        DebugFreshState.applyIfRequested(defaults: defaults, tripStore: store)

        XCTAssertNotNil(store.resumableTrip())
        XCTAssertEqual(defaults.string(forKey: Preferences.mapModeKey), MapMode.satellite.rawValue)
        XCTAssertEqual(defaults.string(forKey: MapLook.storageKey), MapLook.night.rawValue)
    }
}
#endif
