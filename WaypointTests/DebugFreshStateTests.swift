#if DEBUG
import CoreLocation
import MapKit
import XCTest
@testable import Waypoint

/// UI tests launch with `-WaypointDebugFreshState YES` so one test's leftovers (a trip cut off
/// mid-navigation, a map mode, a starred place) don't greet the next; without the flag nothing
/// is touched.
@MainActor
final class DebugFreshStateTests: XCTestCase {
    private let suiteName = "DebugFreshStateTests.\(UUID().uuidString)"
    private let userDataSuite = "DebugFreshStateTests.userData.\(UUID().uuidString)"
    private let tripFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("DebugFreshStateTests-\(UUID().uuidString).json")
    private var store: ActiveTripStore!
    private var defaults: UserDefaults!
    private var userData: UserDefaults!

    override func setUp() {
        super.setUp()
        store = ActiveTripStore(fileURL: tripFile)
        defaults = UserDefaults(suiteName: suiteName)
        defaults.set(MapMode.satellite.rawValue, forKey: Preferences.mapModeKey)
        defaults.set(MapLook.night.rawValue, forKey: MapLook.storageKey)
        userData = UserDefaults(suiteName: userDataSuite)
        let place = MKMapItem(location: CLLocation(latitude: 40.75, longitude: -73.99), address: nil)
        place.name = "Test Coffee"
        FavoritesStore(store: userData).toggle(SearchResult(mapItem: place))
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
        try? FileManager.default.removeItem(at: tripFile)
        defaults.removePersistentDomain(forName: suiteName)
        defaults.removePersistentDomain(forName: userDataSuite)
        super.tearDown()
    }

    func testTheFlagDropsTheSavedTripMapModeAndPlaces() {
        XCTAssertNotNil(store.resumableTrip(), "precondition: a trip to drop")
        XCTAssertEqual(FavoritesStore(store: userData).favorites.count, 1, "precondition: a place to drop")
        defaults.set(true, forKey: DebugFreshState.argument)

        DebugFreshState.applyIfRequested(defaults: defaults, tripStore: store, userDataSuite: userDataSuite)

        XCTAssertNil(store.resumableTrip(), "The next launch mustn't offer to resume a test's trip")
        XCTAssertNil(defaults.string(forKey: Preferences.mapModeKey))
        XCTAssertNil(defaults.string(forKey: MapLook.storageKey))
        XCTAssertTrue(FavoritesStore(store: userData).favorites.isEmpty, "A test's starred place mustn't outlive its launch")
    }

    func testWithoutTheFlagNothingIsTouched() {
        DebugFreshState.applyIfRequested(defaults: defaults, tripStore: store, userDataSuite: userDataSuite)

        XCTAssertNotNil(store.resumableTrip())
        XCTAssertEqual(defaults.string(forKey: Preferences.mapModeKey), MapMode.satellite.rawValue)
        XCTAssertEqual(defaults.string(forKey: MapLook.storageKey), MapLook.night.rawValue)
        XCTAssertEqual(FavoritesStore(store: userData).favorites.count, 1)
    }

    /// Unit tests run without the flag, so the app's places stay on iCloud.
    func testWithoutTheFlagPlacesStayOnICloud() {
        XCTAssertNil(DebugFreshState.userDataStore)
        XCTAssertTrue(UserDataLocation.live.guest is NSUbiquitousKeyValueStore)
    }
}
#endif
