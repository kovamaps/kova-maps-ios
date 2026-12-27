import CarPlay
import CoreLocation
import XCTest
@testable import Waypoint

/// How a camera warning ends when nothing drives past the camera: switched off, not allowed here,
/// location off, or the fixes just stopping. Fixes go in through `CameraAlertCenter.update(with:)`.
@MainActor
final class CameraAlertLifecycleTests: XCTestCase {
    private let pole = CLLocationCoordinate2D(latitude: 40.588927, longitude: -73.965361)
    private var center: CameraAlertCenter!
    private var service: SpeedCameraService!
    private var time = Date()
    private var savedSwitch: Any?
    private var radar: SpeedCamera!

    private final class MemoryStore: KeyValueStore {
        var storage: [String: Any] = [:]
        func data(forKey defaultName: String) -> Data? { storage[defaultName] as? Data }
        func set(_ value: Any?, forKey defaultName: String) { storage[defaultName] = value }
    }

    override func setUp() async throws {
        savedSwitch = UserDefaults.standard.object(forKey: Preferences.speedCameraAlertsKey)
        UserDefaults.standard.set(true, forKey: Preferences.speedCameraAlertsKey)
        make()
    }

    override func tearDown() async throws {
        center.clear()
        center = nil
        UserDefaults.standard.set(savedSwitch, forKey: Preferences.speedCameraAlertsKey)
    }

    private func make(_ expiry: CameraAlertCenter.Expiry = .init(held: 30, live: 30, stopped: 30)) {
        service = SpeedCameraService(session: OfflineURLProtocol.session, reportStore: MemoryStore())
        radar = SpeedCamera(id: UUID(), coordinate: pole, headingDegrees: 180, beamAngle: 60, rangeMeters: 120, type: .fixedRadar, maxSpeedKph: 40)
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        center = CameraAlertCenter(cameras: service, navigation: navigation, expiry: expiry)
    }

    /// A fix this many metres before the camera, driving at it.
    private func fix(_ metres: Double, seesCamera: Bool = true, speed: Double = 10) {
        time += 1
        let here = RadarGeometry.destination(from: pole, bearingDegrees: 180, distanceMeters: metres)
        service.holdAreaForTesting(seesCamera ? [radar] : [], key: SpeedCameraService.tileKey(for: here))
        center.update(with: CLLocation(coordinate: here, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                       course: 0, speed: speed, timestamp: time))
    }

    /// Warned, then the next fix loses the camera short of it: retain approach state without a stale pin.
    private func hold() {
        fix(220)
        fix(210, seesCamera: false)
        XCTAssertNil(center.current)
        XCTAssertNil(center.enforcementPin)
        XCTAssertTrue(center.isWarning)
    }

    private func assertGone(_ message: String = "", line: UInt = #line) {
        XCTAssertNil(center.current, message, line: line)
        XCTAssertNil(center.shown, message, line: line)
        XCTAssertNil(center.enforcementPin, message, line: line)
        XCTAssertNil(center.shownDistance, message, line: line)
        XCTAssertNil(center.bannerText, message, line: line)
        XCTAssertFalse(center.isWarning, message, line: line)
    }

    private func wait(for seconds: Double = 3, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    // MARK: Permission

    func testSwitchedOffWithNoFixToFollow() {
        fix(200)
        XCTAssertNotNil(center.shown)
        UserDefaults.standard.set(false, forKey: Preferences.speedCameraAlertsKey)
        assertGone("live")
        UserDefaults.standard.set(true, forKey: Preferences.speedCameraAlertsKey)
        hold()
        UserDefaults.standard.set(false, forKey: Preferences.speedCameraAlertsKey)
        assertGone("held")
    }

    func testTheCountrysGateClosingTakesDownAHeldWarning() {
        let region = CameraWarningRegion.shared, geocoder = region.lookUpCountry
        region.lookUpCountry = { _ in nil }
        defer {
            region.update(with: CLLocation(latitude: pole.latitude, longitude: pole.longitude))
            region.lookUpCountry = geocoder
        }
        hold()
        center.dropWarningsNoLongerAllowed()
        XCTAssertTrue(center.isWarning, "still allowed: nothing to end")
        // Only the region hears of the crossing: no fix reaches the alerts.
        region.update(with: CLLocation(latitude: 48.8566, longitude: 2.3522))
        XCTAssertFalse(CameraWarningRegion.enforcementWarningsAllowedNow)
        assertGone()
    }

    func testLocationSwitchedOffTakesDownLiveAndHeld() {
        XCTAssertTrue(LocationManager.endsAccess(from: .authorizedWhenInUse, to: .denied))
        XCTAssertTrue(LocationManager.endsAccess(from: .authorizedAlways, to: .restricted))
        XCTAssertFalse(LocationManager.endsAccess(from: .authorizedAlways, to: .authorizedWhenInUse))
        XCTAssertFalse(LocationManager.endsAccess(from: .denied, to: .denied))
        fix(230)
        NotificationCenter.default.post(name: LocationManager.accessDidEnd, object: nil)
        assertGone("live")
        hold()
        NotificationCenter.default.post(name: LocationManager.accessDidEnd, object: nil)
        assertGone("held")
    }

    func testTheTripEndingTakesDownAHeldWarning() {
        hold()
        center.clear()
        assertGone()
    }

    // MARK: Fixes stopping

    func testAHeldWarningRunsOutWithNoFurtherFix() async throws {
        make(.init(held: 0.15, live: 30, stopped: 30))
        hold()
        try await wait { !center.isWarning }
        assertGone()
    }

    func testALiveWarningRunsOutWithNoFurtherFixAndComesBackWithTheNext() async throws {
        make(.init(held: 30, live: 0.15, stopped: 30))
        fix(200)
        try await wait { !center.isWarning }
        assertGone()
        fix(150)
        XCTAssertNotNil(center.shown)
        XCTAssertNil(center.bannerText)
    }

    func testStoppedAtALightTheWarningStaysLongerButNotForever() async throws {
        make(.init(held: 0.1, live: 0.1, stopped: 0.8))
        // Within the coverage, where a car standing still is still warned.
        fix(100, speed: 0)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(center.isWarning)
        try await wait { !center.isWarning }
        assertGone()
    }

    /// The expiry of one fix must not take down what a newer one put up.
    func testANewerFixOutlivesTheExpiryBeforeIt() async throws {
        make(.init(held: 0.3, live: 30, stopped: 30))
        hold()
        fix(190)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertNotNil(center.current)
        XCTAssertNotNil(center.shown)
    }

    // MARK: The whole approach

    func testPassedThenApproachedAgainOnTheSameTrip() {
        var spoken = 0
        center.onNewAlert[UUID()] = { _ in spoken += 1 }
        for metres in stride(from: 240.0, through: 5, by: -15) { fix(metres) }
        XCTAssertNotNil(center.shown)
        for metres in stride(from: -15.0, through: -75, by: -15) { fix(metres) }
        assertGone("behind the car")
        fix(-300, seesCamera: false)
        fix(230)
        XCTAssertEqual(center.shown?.cameraID, radar.id, "round the block and at it again")
        XCTAssertNotNil(center.shownDistance)
        XCTAssertEqual(spoken, 1, "said once a trip")
    }

    func testTollApproachShowsPhoneCountdownAndCarPlayBanner() throws {
        let flags = RemoteFlags.config
        let defaults = UserDefaults.standard
        let savedTolls = defaults.object(forKey: Preferences.tollAlertsKey)
        defer {
            defaults.set(savedTolls, forKey: Preferences.tollAlertsKey)
            RemoteFlags.set(flags)
        }
        RemoteFlags.set(.normal)
        defaults.set(true, forKey: Preferences.tollAlertsKey)
        radar = SpeedCamera(id: UUID(), coordinate: pole, headingDegrees: 0, beamAngle: 360,
                            rangeMeters: SpeedCamera.CameraType.tollGantry.defaultRangeMeters, type: .tollGantry)
        let template = MapTemplateSpy()
        var received: [SpeedCamera.CameraType] = []
        center.onNewAlert[UUID()] = { [weak center] alert in
            guard let center else { return }
            received.append(alert.camera.type)
            CarPlayController.showCameraBanner(alert, center: center, mapTemplate: template,
                                               isNavigating: { true }, didPresent: { _ in })
        }

        fix(120)
        XCTAssertEqual(center.shown?.cameraID, radar.id)
        let distance = try XCTUnwrap(center.shownDistance)
        XCTAssertFalse(distance.isEmpty)
        XCTAssertEqual(template.alerts.count, 1)
        XCTAssertEqual(template.alerts.first?.titleVariants, ["Toll ahead"])
        XCTAssertEqual(template.alerts.first?.subtitleVariants, [distance])
        fix(90)
        XCTAssertEqual(template.alerts.count, 1)

        template.alerts.removeAll()
        for type in [SpeedCamera.CameraType.fixedRadar, .redLight, .redLightSpeed] {
            center.clear()
            radar = SpeedCamera(id: UUID(), coordinate: pole, headingDegrees: 180, beamAngle: 60,
                                rangeMeters: 120, type: type, maxSpeedKph: 40)
            fix(220)
            XCTAssertTrue(template.alerts.isEmpty, "Unexpected banner for \(type)")
        }
        XCTAssertEqual(received, [.tollGantry, .fixedRadar, .redLight, .redLightSpeed])
    }

    private final class MapTemplateSpy: CPMapTemplate {
        var alerts: [CPNavigationAlert] = []

        override func present(navigationAlert: CPNavigationAlert, animated: Bool) {
            alerts.append(navigationAlert)
        }
    }

    func testEnforcementWarningsUseMapEmblemsWithoutCountdownBanners() {
        for type in [SpeedCamera.CameraType.fixedRadar, .redLight, .redLightSpeed] {
            center.clear()
            radar = SpeedCamera(id: UUID(), coordinate: pole, headingDegrees: 180, beamAngle: 60,
                                rangeMeters: 120, type: type, maxSpeedKph: 40)
            for metres in [220.0, 100, 5] {
                fix(metres)
                XCTAssertEqual(center.shown?.cameraID, radar.id)
                XCTAssertEqual(center.enforcementPin?.type, type)
                XCTAssertNil(center.bannerText)
            }
            center.hideCurrent()
            XCTAssertNil(center.enforcementPin)
        }
    }
}
