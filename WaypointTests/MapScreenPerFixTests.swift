import CoreLocation
import Observation
import SwiftUI
import XCTest
@testable import Waypoint

/// Work the map screen used to repeat on every location fix or compass update.
@MainActor
final class MapScreenPerFixTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: Location reads

    /// A body's dependencies can't be read back from SwiftUI, so this holds the source to it: the
    /// two reads that re-ran the whole screen on every fix stay gone.
    func testTheScreenDoesNotWatchTheLocation() throws {
        let screen = try source("Waypoint/Views/Map/MapScreen.swift")
        XCTAssertFalse(screen.contains(".onChange(of: viewModel.currentLocation)"))
        XCTAssertFalse(screen.contains("navigationViewModel.isActive && viewModel.currentLocation != nil"))
    }

    /// Reading the last known fix again doesn't build another location manager.
    func testTheLastKnownLocationUsesOneManager() throws {
        for _ in 0..<5 { _ = LastKnownLocation.current }
        XCTAssertEqual(LastKnownLocation.managersBuilt, 1)
        XCTAssertFalse(try source("Waypoint/Views/Home/HomeChrome.swift").contains("CLLocationManager()"))
    }

    // MARK: Roadwork

    private let here = CLLocationCoordinate2D(latitude: 40.70, longitude: -73.95)

    private func event(_ id: String, latitude: Double) -> RoadworkEvent {
        RoadworkEvent(id: id, kind: .closure, title: "", description: "", roadName: "",
                      coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: -73.95),
                      startDate: nil, endDate: nil, source: "test")
    }

    func testRefilteringReportsOnlyRealChanges() throws {
        let near = event("near", latitude: 40.71)
        let far = event("far", latitude: 42.0)
        let now = Date()
        XCTAssertNil(RoadworkService.refiltered([], near: here, now: now))
        let settled = [RoadworkSnapshot(url: "a", fetchedAt: now, events: [near])]
        XCTAssertNil(RoadworkService.refiltered(settled, near: here, now: now))

        let mixed = settled + [RoadworkSnapshot(url: "b", fetchedAt: now, events: [near, far]),
                               RoadworkSnapshot(url: "c", fetchedAt: now, events: [far])]
        let kept = try XCTUnwrap(RoadworkService.refiltered(mixed, near: here, now: now))
        XCTAssertEqual(kept.map(\.url), ["a", "b"])
        XCTAssertEqual(kept.map(\.events.count), [1, 1])

        // Past retention, everything goes.
        let later = now.addingTimeInterval(RoadworkSnapshot.retention + 1)
        XCTAssertEqual(RoadworkService.refiltered(settled, near: here, now: later)?.count, 0)
    }

    /// With the feeds switched off, a fix announces the clearing once and then nothing.
    func testSwitchedOffFeedsAnnounceOnlyTheFirstClear() async throws {
        let saved = RemoteFlags.config
        defer { RemoteFlags.set(saved) }
        RemoteFlags.set(try XCTUnwrap(RemoteConfig.parse(
            Data(#"[{"key":"features","value":{"incident_feeds":false}}]"#.utf8))))
        let service = RoadworkService()
        service.replaceSnapshots([RoadworkSnapshot(url: "a", fetchedAt: Date(), events: [event("near", latitude: 40.71)])])

        let first = ChangeFlag()
        withObservationTracking { _ = service.events } onChange: { first.set() }
        await service.refreshIfNeeded(near: here)
        XCTAssertTrue(first.isSet)
        XCTAssertTrue(service.events.isEmpty)

        let second = ChangeFlag()
        withObservationTracking { _ = service.events } onChange: { second.set() }
        await service.refreshIfNeeded(near: here)
        XCTAssertFalse(second.isSet)
    }

    // MARK: Puck cone

    func testTheConeMovesInStepsOfFive() {
        XCTAssertEqual(MapboxPuckState.spreadStep(5), 20)
        XCTAssertEqual(MapboxPuckState.spreadStep(31), 30)
        XCTAssertEqual(MapboxPuckState.spreadStep(200), 70)
        XCTAssertEqual(Set((0...200).map { MapboxPuckState.spreadStep(Double($0)) }).count, 11)
    }

    /// An accuracy wandering across a step's edge leaves the cone alone; a real change moves it.
    func testTheConeHoldsThroughCompassJitter() {
        var spread = MapboxPuckState.heldSpread(22, holding: nil)
        XCTAssertEqual(spread, 20)
        for accuracy in [23.0, 22, 23.9, 21, 22.6] {
            spread = MapboxPuckState.heldSpread(accuracy, holding: spread)
            XCTAssertEqual(spread, 20)
        }
        spread = MapboxPuckState.heldSpread(24.5, holding: spread)
        XCTAssertEqual(spread, 25)
        XCTAssertEqual(MapboxPuckState.heldSpread(21.5, holding: spread), 25)
        XCTAssertEqual(MapboxPuckState.heldSpread(60, holding: spread), 60)
    }

    func testEachConeImageIsDrawnOnce() {
        _ = MapboxPuckBearingImages.image(kind: .navigation, spread: 35)
        let drawn = MapboxPuckBearingImages.rendered
        XCTAssertNotNil(MapboxPuckBearingImages.image(kind: .navigation, spread: 35))
        XCTAssertEqual(MapboxPuckBearingImages.rendered, drawn)
    }

    // MARK: Compass

    func testTheNeedleTakesTheShortWayThroughSouth() {
        XCTAssertEqual(CompassAngle.continuing(from: nil, to: -90), -90)
        XCTAssertEqual(CompassAngle.continuing(from: 179, to: -179), 181, accuracy: 1e-9)
        XCTAssertEqual(CompassAngle.continuing(from: -179, to: 179), -181, accuracy: 1e-9)
        var angle = 0.0
        for turned in stride(from: 0.0, through: 1080, by: 7) {
            let next = CompassAngle.continuing(from: angle, to: MapScreen.signedHeading(turned))
            XCTAssertLessThanOrEqual(abs(next - angle), 7 + 1e-9)
            XCTAssertEqual(MapScreen.signedHeading(next - turned), 0, accuracy: 1e-6)
            angle = next
        }
        XCTAssertGreaterThan(angle, 1000)
    }

    // MARK: Subway colours

    /// The written-out colours are the bundled file's, line for line.
    func testTheLineColoursMatchTheBundledFile() {
        XCTAssertEqual(MTASubwayLines.all.count, 29)
        for line in MTASubwayLines.all {
            XCTAssertEqual(MTASubwayLines.officialColor(forLine: line.id)?.hexString, line.color.hexString, line.id)
        }
        XCTAssertNil(MTASubwayLines.officialColor(forLine: "B46"))
    }

    /// Asking for a colour doesn't decode the lines' geometry. (Only provable before something
    /// else in this process has.)
    func testAColourDoesNotLoadTheGeometry() throws {
        try XCTSkipIf(MTASubwayLines.geometryIsLoaded, "already decoded by an earlier test or the host app")
        XCTAssertNotNil(MTASubwayLines.officialColor(forLine: "a"))
        XCTAssertFalse(MTASubwayLines.geometryIsLoaded)
    }
}

private final class ChangeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
