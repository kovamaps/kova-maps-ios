import CoreLocation
import SwiftUI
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

    /// Warned, then the next fix loses the camera short of it: only the card is up.
    private func hold() {
        fix(220)
        fix(210, seesCamera: false)
        XCTAssertNil(center.current)
        XCTAssertNotNil(center.card, "held through one lost fix")
        XCTAssertTrue(center.isWarning)
    }

    private func assertGone(_ message: String = "", line: UInt = #line) {
        XCTAssertNil(center.current, message, line: line)
        XCTAssertNil(center.card, message, line: line)
        XCTAssertFalse(center.showsCard, message, line: line)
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
        XCTAssertNotNil(center.card)
        UserDefaults.standard.set(false, forKey: Preferences.speedCameraAlertsKey)
        assertGone("live")
        UserDefaults.standard.set(true, forKey: Preferences.speedCameraAlertsKey)
        hold()
        UserDefaults.standard.set(false, forKey: Preferences.speedCameraAlertsKey)
        assertGone("held")
    }

    func testTheCountrysGateClosingTakesDownAHeldCard() {
        let region = CameraWarningRegion.shared, geocoder = region.lookUpCountry
        region.lookUpCountry = { _ in nil }
        defer {
            region.update(with: CLLocation(latitude: pole.latitude, longitude: pole.longitude))
            region.lookUpCountry = geocoder
        }
        hold()
        center.dropWarningsNoLongerAllowed()
        XCTAssertNotNil(center.card, "still allowed: nothing to end")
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

    func testTheTripEndingTakesDownAHeldCard() {
        hold()
        center.clear()
        assertGone()
    }

    // MARK: Fixes stopping

    func testAHeldCardRunsOutWithNoFurtherFix() async throws {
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
        XCTAssertNotNil(center.card)
        XCTAssertNotNil(center.bannerText)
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
        XCTAssertNotNil(center.card)
    }

    // MARK: The whole approach

    func testPassedThenApproachedAgainOnTheSameTrip() {
        var spoken = 0
        center.onNewAlert[UUID()] = { _ in spoken += 1 }
        for metres in stride(from: 240.0, through: 5, by: -15) { fix(metres) }
        XCTAssertNotNil(center.card)
        for metres in stride(from: -15.0, through: -75, by: -15) { fix(metres) }
        assertGone("behind the car")
        fix(-300, seesCamera: false)
        fix(230)
        XCTAssertEqual(center.card?.cameraID, radar.id, "round the block and at it again")
        XCTAssertEqual(center.card?.distance, center.shownDistance)
        XCTAssertEqual(spoken, 1, "said once a trip")
    }

    /// The car's banner says what the phone's card says at every fix, and hears of the end.
    func testTheCarsBannerCountsDownWithThePhonesCard() {
        var heard: [String?] = []
        center.onWarningChange[UUID()] = { [unowned self] in heard.append(center.bannerText?.subtitle) }
        var shown: [String] = []
        // 118 after 100 is GPS noise: neither screen climbs back.
        for metres in [240.0, 100, 118, 60, 5] {
            fix(metres)
            let distance = center.card?.distance ?? "Now"
            XCTAssertEqual(center.bannerText?.title, "Speed camera ahead")
            XCTAssertEqual(center.bannerText?.subtitle.hasPrefix(distance), true, "\(metres) m")
            shown.append(distance)
        }
        XCTAssertEqual(shown[1], shown[2])
        XCTAssertEqual(shown.last, "Now")
        XCTAssertEqual(heard.count, 4, "told when it changes, not at every fix")
        // The driver closing the phone's card leaves the car's banner counting.
        center.dismissCard()
        XCTAssertNotNil(center.bannerText)
        center.hideCurrent()
        XCTAssertEqual(heard.last, .some(nil))
        XCTAssertFalse(center.isWarning)
    }

    // MARK: The card's room

    /// What the map screen keeps free is the slot's own height, gap included, at every text size.
    func testTheReservedHeightIsTheCardsAtEveryTextSize() throws {
        fix(200)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var heights: [CGFloat] = []
        for size in [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility5] {
            for isShown in [true, false] {
                var reserved: CGFloat = 0
                let window = UIWindow(windowScene: scene)
                let slot = CameraAlertCardSlot(center: center, isShown: isShown, isCompact: false, onHeight: { reserved = $0 })
                window.rootViewController = UIHostingController(rootView: slot.frame(width: 382).dynamicTypeSize(size))
                window.isHidden = false
                window.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                window.isHidden = true
                let card = UIHostingController(rootView: CameraAlertCard(card: try XCTUnwrap(center.card), onDismiss: {}).dynamicTypeSize(size))
                let needed = card.sizeThatFits(in: CGSize(width: 382, height: 1_000)).height
                XCTAssertEqual(reserved, needed + CameraAlertCardSlot.gap, accuracy: 1, "\(size), shown: \(isShown)")
                if isShown { heights.append(reserved) }
            }
        }
        XCTAssertGreaterThan(heights[2], heights[0] + 8, "grows with the text: \(heights)")
        XCTAssertEqual(heights[2], heights[3], accuracy: 1, "up to the size the card stops at")
    }
}
