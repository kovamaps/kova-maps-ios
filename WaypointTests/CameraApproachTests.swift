import CoreLocation
import SwiftUI
import XCTest
@testable import Waypoint

/// The camera alert card from the first warning to the camera falling behind.
@MainActor
final class CameraApproachTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let pole = CLLocationCoordinate2D(latitude: 40.588927, longitude: -73.965361)

    private final class MemoryStore: KeyValueStore {
        var storage: [String: Any] = [:]
        func data(forKey defaultName: String) -> Data? { storage[defaultName] as? Data }
        func set(_ value: Any?, forKey defaultName: String) { storage[defaultName] = value }
    }

    private func camera(_ type: SpeedCamera.CameraType = .fixedRadar, northMetres: Double = 0) -> SpeedCamera {
        SpeedCamera(id: UUID(), coordinate: RadarGeometry.destination(from: pole, bearingDegrees: 0, distanceMeters: northMetres),
                    headingDegrees: 180, beamAngle: 60, rangeMeters: 120, type: type, maxSpeedKph: 40)
    }

    private func alert(_ camera: SpeedCamera, _ metres: Double, over: Bool = false) -> SpeedCameraAlert {
        SpeedCameraAlert(camera: camera, level: metres > 120 ? .approaching : .inZone, distanceMeters: max(0, metres - 120),
                         isOverLimit: over, metresToCamera: metres)
    }

    func testCountsDownToTheCameraItselfThenSaysNowAndGoesOncePassed() {
        let camera = camera()
        var approach = CameraApproach()
        var said: [String?] = []
        for (second, metres) in [240.0, 150, 60, 12, 3].enumerated() {
            approach.update(alert(camera, metres), at: start.addingTimeInterval(Double(second)), usesMiles: true)
            XCTAssertNotNil(approach.card)
            said.append(approach.card?.distance)
        }
        // Still counting inside the coverage (120 m), where the warning itself has no distance.
        XCTAssertEqual(said, ["800 ft", "500 ft", "200 ft", nil, nil])
        approach.update(nil, at: start.addingTimeInterval(5), usesMiles: true)
        XCTAssertNil(approach.card, "gone at once when the camera is behind")
        XCTAssertNil(approach.distance)
    }

    func testDistanceNeverClimbsBackWithGPSNoise() {
        let camera = camera()
        var approach = CameraApproach()
        approach.update(alert(camera, 100), at: start, usesMiles: false)
        approach.update(alert(camera, 118), at: start.addingTimeInterval(1), usesMiles: false)
        XCTAssertEqual(approach.card?.distance, "100 m")
        // Well back: the car turned round or the route changed.
        approach.update(alert(camera, 190), at: start.addingTimeInterval(2), usesMiles: false)
        XCTAssertEqual(approach.card?.distance, "190 m")
    }

    func testDrivingAwayFromAPassedCameraDropsTheCardWhileItStillWarns() {
        let camera = camera()
        var approach = CameraApproach()
        approach.update(alert(camera, 20), at: start, usesMiles: true)
        approach.update(alert(camera, 70), at: start.addingTimeInterval(1), usesMiles: true)
        XCTAssertNil(approach.card)
        XCTAssertNil(approach.distance)
    }

    func testOneLostFixDoesNotBlinkTheCard() {
        let camera = camera()
        var approach = CameraApproach()
        approach.update(alert(camera, 200), at: start, usesMiles: true)
        approach.update(nil, at: start.addingTimeInterval(1), usesMiles: true)
        XCTAssertNotNil(approach.card, "still 200 m short of it")
        approach.update(nil, at: start.addingTimeInterval(4), usesMiles: true)
        XCTAssertNil(approach.card)
    }

    func testDismissedStaysClosedForThatPlaceOnly() {
        let speed = camera(), light = camera(.redLight, northMetres: 20), next = camera(northMetres: 300)
        var approach = CameraApproach()
        approach.update(alert(speed, 200), at: start, usesMiles: true)
        approach.dismiss()
        XCTAssertNil(approach.card)
        approach.update(alert(speed, 150), at: start.addingTimeInterval(1), usesMiles: true)
        XCTAssertNil(approach.card)
        XCTAssertEqual(approach.distance, "500 ft", "the pin keeps counting")
        approach.update(alert(light, 100), at: start.addingTimeInterval(2), usesMiles: true)
        XCTAssertNil(approach.card, "the red-light camera on the same corner")
        // The warning dropping out does not bring it back.
        approach.clear()
        approach.update(alert(speed, 60), at: start.addingTimeInterval(9), usesMiles: true)
        XCTAssertNil(approach.card)
        approach.update(alert(next, 240), at: start.addingTimeInterval(10), usesMiles: true)
        XCTAssertEqual(approach.card?.cameraID, next.id)
    }

    func testTheNextCameraStartsItsOwnCount() {
        let first = camera(), second = camera(northMetres: 300)
        var approach = CameraApproach()
        approach.update(alert(first, 5), at: start, usesMiles: true)
        approach.update(alert(second, 240), at: start.addingTimeInterval(1), usesMiles: true)
        XCTAssertEqual(approach.card?.cameraID, second.id)
        XCTAssertEqual(approach.card?.distance, "800 ft")
    }

    func testLimitAndOverTheLimit() {
        var approach = CameraApproach()
        approach.update(alert(camera(), 100, over: true), at: start, usesMiles: true)
        XCTAssertEqual(approach.card?.limit, 25)
        XCTAssertEqual(approach.card?.isOverLimit, true)
        approach.update(alert(camera(.redLight), 100), at: start, usesMiles: true)
        XCTAssertNil(approach.card?.limit, "a red-light camera fines the light")
    }

    func testTollsAndTrafficCamerasGetNoCard() {
        var approach = CameraApproach()
        approach.update(alert(camera(), 100), at: start, usesMiles: true)
        approach.update(alert(camera(.tollGantry), 100), at: start.addingTimeInterval(1), usesMiles: true)
        XCTAssertNil(approach.card)
    }

    func testSpokenCard() {
        let card = { (over: Bool, distance: String?) in
            CameraAlertCard(card: .init(cameraID: UUID(), type: .fixedRadar, limit: 25, isOverLimit: over, distance: distance), usesMiles: true, onDismiss: {}).spokenText
        }
        XCTAssertTrue(card(false, "0.2 mi").hasSuffix("in 0.2 miles, limit 25 mph"))
        XCTAssertTrue(card(true, nil).hasSuffix(", now, limit 25 mph, you're over the limit"))
    }

    func testCardFitsANarrowPhoneAtTheLargestTextItAllows() throws {
        let card = CameraApproach.Card(cameraID: UUID(), type: .redLightSpeed, limit: 25, isOverLimit: true, distance: "1,000 ft")
        let host = UIHostingController(rootView: CameraAlertCard(card: card, onDismiss: {}).dynamicTypeSize(.accessibility1))
        let size = host.sizeThatFits(in: CGSize(width: 355, height: 1_000))
        XCTAssertLessThanOrEqual(size.width, 355)
        // Two lines of name, the distance and the limit, none cut: `MapScreen` keeps what it measures.
        XCTAssertLessThan(size.height, 190)
        let regular = UIHostingController(rootView: CameraAlertCard(card: card, onDismiss: {}).dynamicTypeSize(.large))
        XCTAssertLessThan(regular.sizeThatFits(in: CGSize(width: 355, height: 1_000)).height, 80)
    }

    /// The whole way through the alert center: warned, closed, and a new trip starting afresh.
    func testCenterPublishesTheCardAndDismissal() {
        let service = SpeedCameraService(session: OfflineURLProtocol.session, reportStore: MemoryStore())
        let radar = camera()
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let center = CameraAlertCenter(cameras: service, navigation: navigation)
        var time = Date()
        func fix(short metres: Double) {
            time = time.addingTimeInterval(1)
            let here = RadarGeometry.destination(from: pole, bearingDegrees: 180, distanceMeters: metres)
            service.holdAreaForTesting([radar], key: SpeedCameraService.tileKey(for: here))
            center.update(with: CLLocation(coordinate: here, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 0, speed: 10, timestamp: time))
        }
        fix(short: 200)
        XCTAssertEqual(center.card?.cameraID, radar.id)
        XCTAssertTrue(center.showsCard)
        XCTAssertNotNil(center.shownDistance)
        XCTAssertEqual(center.shownDistance, center.card.flatMap(\.distance))
        center.dismissCard()
        XCTAssertFalse(center.showsCard)
        fix(short: 150)
        XCTAssertNil(center.card)
        XCTAssertNotNil(center.shownDistance)
        center.clear()
        fix(short: 100)
        XCTAssertNotNil(center.card, "a new trip shows it again")
        center.hideCurrent()
        XCTAssertNil(center.card)
        XCTAssertNil(center.shownDistance)
    }
}
