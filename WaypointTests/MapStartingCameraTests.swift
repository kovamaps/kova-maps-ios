import CoreLocation
import XCTest
@testable import Waypoint

/// Where a newly built phone map opens (`MapStartingCamera`, `MapCameraMemory`). Lower Manhattan
/// is for the very first launch with no location only.
@MainActor
final class MapStartingCameraTests: XCTestCase {
    private let brooklyn = CLLocationCoordinate2D(latitude: 40.6782, longitude: -73.9442)
    private let miami = CLLocationCoordinate2D(latitude: 25.7617, longitude: -80.1918)
    private let chicago = CLLocationCoordinate2D(latitude: 41.8781, longitude: -87.6298)

    /// A store of its own, and this run's memory cleared before and after.
    private func freshMemory() -> UserDefaults {
        let suiteName = "MapStartingCameraTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        MapCameraMemory.resetSessionForTesting()
        addTeardownBlock { @MainActor in
            defaults.removePersistentDomain(forName: suiteName)
            MapCameraMemory.resetSessionForTesting()
        }
        return defaults
    }

    func testFallbackOnlyWhenNothingIsKnown() {
        let start = MapStartingCamera.resolve(puck: nil, session: nil, lastKnownLocation: nil, persisted: nil)
        XCTAssertEqual(start, MapStartingCamera.fallback)
        XCTAssertEqual(start.latitude, 40.7128, accuracy: 1e-6)
        XCTAssertEqual(start.zoom, 13)
    }

    func testCommandedCameraWinsSoTheFirstFrameIsTheOneLoadingApplies() {
        let commanded = RememberedMapCamera(center: chicago, zoom: 14, bearing: 20, pitch: 30)
        let start = MapStartingCamera.resolve(commanded: commanded, puck: miami,
                                              session: RememberedMapCamera(center: brooklyn, zoom: 16),
                                              lastKnownLocation: nil, persisted: nil)
        XCTAssertEqual(start, commanded)
    }

    func testLiveDotBeforeThisRunsCameraAfterACarHandback() {
        // The car had the map for a trip from Brooklyn to Miami; the phone's last idle camera
        // is from before it. The rebuilt map opens on the dot, not at the trip's start.
        let session = RememberedMapCamera(center: brooklyn, zoom: 16.2, bearing: 30, pitch: 45)
        let start = MapStartingCamera.resolve(puck: miami, session: session, lastKnownLocation: chicago,
                                              persisted: RememberedMapCamera(center: chicago, zoom: 9))
        XCTAssertEqual(start.latitude, miami.latitude, accuracy: 1e-9)
        XCTAssertEqual(start.longitude, miami.longitude, accuracy: 1e-9)
        XCTAssertEqual(start.zoom, MapStartingCamera.locationZoom)
    }

    func testThisRunsCameraWithoutADotKeepsItsTilt() {
        let session = RememberedMapCamera(center: brooklyn, zoom: 16.2, bearing: 30, pitch: 45)
        let start = MapStartingCamera.resolve(puck: nil, session: session, lastKnownLocation: chicago,
                                              persisted: RememberedMapCamera(center: chicago, zoom: 9))
        XCTAssertEqual(start, session)
    }

    func testLiveDotBeforeLastKnownAndPersisted() {
        let start = MapStartingCamera.resolve(puck: miami, session: nil, lastKnownLocation: chicago,
                                              persisted: RememberedMapCamera(center: brooklyn, zoom: 11))
        XCTAssertEqual(start.latitude, miami.latitude, accuracy: 1e-9)
        XCTAssertEqual(start.longitude, miami.longitude, accuracy: 1e-9)
        XCTAssertEqual(start.zoom, MapStartingCamera.locationZoom)
    }

    func testLastKnownLocationBeforeTheLastRunsCamera() {
        let start = MapStartingCamera.resolve(puck: nil, session: nil, lastKnownLocation: chicago,
                                              persisted: RememberedMapCamera(center: brooklyn, zoom: 11))
        XCTAssertEqual(start.latitude, chicago.latitude, accuracy: 1e-9)
        XCTAssertEqual(start.zoom, MapStartingCamera.locationZoom)
    }

    func testTheLastRunsCameraOpensFlat() {
        let persisted = RememberedMapCamera(center: brooklyn, zoom: 14.5, bearing: 90, pitch: 60)
        let start = MapStartingCamera.resolve(puck: nil, session: nil, lastKnownLocation: nil, persisted: persisted)
        XCTAssertEqual(start.latitude, brooklyn.latitude, accuracy: 1e-9)
        XCTAssertEqual(start.zoom, 14.5)
        XCTAssertEqual(start.bearing, 0)
        XCTAssertEqual(start.pitch, 0)
    }

    func testLaterSourcesAreNotAskedWhenAnEarlierOneAnswers() {
        var asked = false
        func lastKnown() -> CLLocationCoordinate2D? { asked = true; return chicago }
        _ = MapStartingCamera.resolve(puck: brooklyn, session: nil, lastKnownLocation: lastKnown(), persisted: nil)
        XCTAssertFalse(asked, "the system's location manager is only made when a map is built before the first fix")
    }

    func testUnusableValuesAreSkipped() {
        let nullIsland = RememberedMapCamera(center: CLLocationCoordinate2D(latitude: 0, longitude: 0), zoom: 12)
        let badZoom = RememberedMapCamera(center: brooklyn, zoom: .nan)
        let invalid = CLLocationCoordinate2D(latitude: 200, longitude: 0)
        let start = MapStartingCamera.resolve(commanded: badZoom, puck: invalid, session: nullIsland, lastKnownLocation: nil, persisted: badZoom)
        XCTAssertEqual(start, MapStartingCamera.fallback)
    }

    func testRememberedCameraIsKeptForTheRunAndTheNextLaunch() {
        let defaults = freshMemory()
        XCTAssertNil(MapCameraMemory.persisted(defaults: defaults))
        let camera = RememberedMapCamera(center: brooklyn, zoom: 15.4, bearing: 12, pitch: 0)
        MapCameraMemory.remember(camera, defaults: defaults)
        XCTAssertEqual(MapCameraMemory.session, camera)
        XCTAssertEqual(MapCameraMemory.persisted(defaults: defaults), camera)
        // A map rebuilt with no dot and nothing asked for opens on it.
        XCTAssertEqual(MapCameraMemory.startingCamera(commanded: nil, puck: nil), camera)
    }

    func testUnusableCameraIsNotRemembered() {
        let defaults = freshMemory()
        MapCameraMemory.remember(RememberedMapCamera(center: CLLocationCoordinate2D(latitude: 0, longitude: 0), zoom: 3),
                                 defaults: defaults)
        XCTAssertNil(MapCameraMemory.session)
        XCTAssertNil(MapCameraMemory.persisted(defaults: defaults))
    }

    func testDamagedStoreIsIgnored() {
        let defaults = freshMemory()
        defaults.set(Data("not json".utf8), forKey: MapCameraMemory.storageKey)
        XCTAssertNil(MapCameraMemory.persisted(defaults: defaults))
    }

    func testUntouchedFallbackIsNotRemembered() {
        let defaults = freshMemory()
        MapCameraMemory.remember(MapStartingCamera.fallback, defaults: defaults)
        XCTAssertNil(MapCameraMemory.session)
        XCTAssertNil(MapCameraMemory.persisted(defaults: defaults))
    }

    func testFallbackReportedBackSlightlyOffIsNotRememberedEither() {
        let defaults = freshMemory()
        let reported = RememberedMapCamera(center: CLLocationCoordinate2D(latitude: 40.71280000001, longitude: -74.00599999999),
                                           zoom: 13.0000001, bearing: 0, pitch: 0)
        MapCameraMemory.remember(reported, defaults: defaults)
        XCTAssertNil(MapCameraMemory.session)
        // A real camera nearby still counts.
        MapCameraMemory.remember(RememberedMapCamera(center: brooklyn, zoom: 13), defaults: defaults)
        XCTAssertNotNil(MapCameraMemory.session)
    }

    func testStoredCameraWithoutHeadingOrTiltStillOpens() {
        let defaults = freshMemory()
        defaults.set(Data(#"{"latitude":40.6782,"longitude":-73.9442,"zoom":14}"#.utf8), forKey: MapCameraMemory.storageKey)
        let camera = MapCameraMemory.persisted(defaults: defaults)
        XCTAssertEqual(camera?.zoom, 14)
        XCTAssertEqual(camera?.bearing, 0)
        XCTAssertEqual(camera?.pitch, 0)
    }
}
