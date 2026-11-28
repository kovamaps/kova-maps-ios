import CoreLocation
import XCTest
@testable import Waypoint

final class AppleTrafficEstimatorTests: XCTestCase {
    /// A straight line north, one point every ~111m.
    private func line(_ count: Int) -> [CLLocationCoordinate2D] {
        (0..<count).map { CLLocationCoordinate2D(latitude: 34.0 + Double($0) * 0.001, longitude: -118.3) }
    }

    func testChunksCoverTheRouteContiguouslyAndAreCapped() {
        let route = line(200) // ~22km
        let chunks = AppleTrafficEstimator.chunks(of: route, from: 0, maxChunks: 8, minMeters: 1_200)

        XCTAssertEqual(chunks.count, 8)
        XCTAssertEqual(chunks.first?.start, 0)
        XCTAssertEqual(chunks.last?.end, 199)
        for (a, b) in zip(chunks, chunks.dropFirst()) { XCTAssertEqual(a.end, b.start) }
    }

    func testShortRoutesGetFewerChunksAndStartFromProgress() {
        let chunks = AppleTrafficEstimator.chunks(of: line(40), from: 10, maxChunks: 8, minMeters: 1_200)

        XCTAssertEqual(chunks.count, 2) // ~3.2km left
        XCTAssertEqual(chunks.first?.start, 10)
        XCTAssertEqual(chunks.last?.end, 39)
    }

    func testNothingLeftToColourNearTheEnd() {
        XCTAssertTrue(AppleTrafficEstimator.chunks(of: line(40), from: 38, maxChunks: 8, minMeters: 1_200).isEmpty)
    }

    /// Thresholds from the LA probe: 1.1–1.4x stays blue, 2x+ is red.
    func testLevelsFromRatioToEmptyRoads() {
        XCTAssertEqual(AppleTrafficEstimator.level(nowSeconds: 130, freeFlowSeconds: 100), .normal)
        XCTAssertEqual(AppleTrafficEstimator.level(nowSeconds: 150, freeFlowSeconds: 100), .moderate)
        XCTAssertEqual(AppleTrafficEstimator.level(nowSeconds: 190, freeFlowSeconds: 100), .slow)
        XCTAssertEqual(AppleTrafficEstimator.level(nowSeconds: 250, freeFlowSeconds: 100), .jam)
        XCTAssertEqual(AppleTrafficEstimator.level(nowSeconds: 517, freeFlowSeconds: 100), .severe)
    }

    /// Saved chunk timings (now vs 3am seconds) from a weekday-evening drive: the scale must
    /// produce every level, not only jams, and each level needs its own colour.
    func testSavedFixtureProducesEveryLevelWithDistinctColours() {
        let fixture: [(now: Double, night: Double, expected: CongestionLevel)] = [
            (212, 180, .normal),   // 1.18x, signals only
            (301, 205, .moderate), // 1.47x
            (412, 228, .slow),     // 1.81x
            (590, 241, .jam),      // 2.45x
            (812, 236, .severe),   // 3.44x
        ]
        for row in fixture {
            XCTAssertEqual(AppleTrafficEstimator.level(nowSeconds: row.now, freeFlowSeconds: row.night), row.expected)
        }
        XCTAssertNil(CongestionLevel.normal.overlayColor)
    }

    /// The route line uses the Mapbox road traffic layer's colours: yellow, red, dark red.
    func testRouteColoursMatchMapboxTrafficLayer() {
        let mapbox = Dictionary(uniqueKeysWithValues: MapboxTrafficLayers.levels.map { ($0.name, $0.color) })
        XCTAssertEqual(CongestionLevel.moderate.overlayUIColor, mapbox["moderate"])
        XCTAssertEqual(CongestionLevel.slow.overlayUIColor, mapbox["heavy"])
        XCTAssertEqual(CongestionLevel.jam.overlayUIColor, mapbox["severe"])
        XCTAssertEqual(CongestionLevel.severe.overlayUIColor, mapbox["severe"])
        XCTAssertNil(CongestionLevel.normal.overlayUIColor)
    }

    /// A level from a newer build reads as clear road instead of failing the saved route.
    func testUnknownLevelDecodesAsNormal() throws {
        let data = Data(#"["moderate","gridlock","severe"]"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode([CongestionLevel].self, from: data), [.moderate, .normal, .severe])
    }

    /// CarPlay's route line carries spans only while traffic is on, so a toggle mid-trip
    /// changes the line (and `MapboxLiveRoute` equality, which triggers the redraw).
    @MainActor
    func testCarPlayRouteLineFollowsTrafficSetting() {
        let coords = (0..<5).map { CLLocationCoordinate2D(latitude: 37 + Double($0) * 0.001, longitude: -122) }
        var route = RouteOption(coordinates: coords, travelTime: 600, distanceMeters: 500, summary: "Test", transitSteps: [])
        route.congestionSpans = CongestionSpan.spans(from: [(start: 1, end: 3, level: .jam)], on: coords)
        let on = CarPlayController.liveRoute(for: route, showsTraffic: true)
        let off = CarPlayController.liveRoute(for: route, showsTraffic: false)
        XCTAssertEqual(on.spans.count, 1)
        XCTAssertTrue(off.spans.isEmpty)
        XCTAssertNotEqual(on, off)

        let defaults = UserDefaults(suiteName: "traffic-\(UUID())")!
        defaults.set(false, forKey: Preferences.showsTrafficKey)
        XCTAssertFalse(CarPlayController.trafficColoringOn(defaults))
    }

    /// Routes saved by older builds stored only normal/slow/jam.
    func testOldSavedLevelsStillDecode() throws {
        let data = Data(#"["normal","slow","jam"]"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode([CongestionLevel].self, from: data), [.normal, .slow, .jam])
    }

    /// A chunk faster now than at 3am means the two answers took different roads (a night closure).
    func testDisagreeingAnswersColourNothing() {
        XCTAssertNil(AppleTrafficEstimator.level(nowSeconds: 173, freeFlowSeconds: 452))
        XCTAssertFalse(AppleTrafficEstimator.followsRoute(4_000, 2_500))
        XCTAssertTrue(AppleTrafficEstimator.followsRoute(2_700, 2_500))
    }

    func testEmptyRoadBaselineIsThreeAMTheNextDay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let night = AppleTrafficEstimator.nextEmptyRoadTime(after: now)
        XCTAssertEqual(Calendar.current.component(.hour, from: night), 3)
        XCTAssertGreaterThan(night, now)
    }

    func testTrafficAlreadyDrivenThroughStopsBeingDrawn() throws {
        let route = line(8)
        let span = try XCTUnwrap(CongestionSpan.spans(from: [(start: 2, end: 5, level: .jam)], on: route).first)

        XCTAssertEqual(span.coordinates(after: nil).count, 4)
        XCTAssertEqual(span.coordinates(after: 3).count, 3)
        XCTAssertTrue(span.coordinates(after: 6).isEmpty)
    }

    /// On a long straight road the colour starts at the car, not at the last route point behind it.
    func testTrafficStartsAtTheCarNotTheLastPointBehindIt() throws {
        let route = line(8)
        let span = try XCTUnwrap(CongestionSpan.spans(from: [(start: 2, end: 5, level: .slow)], on: route).first)
        let car = CLLocationCoordinate2D(latitude: (route[3].latitude + route[4].latitude) / 2, longitude: -118.3)

        let ahead = span.coordinates(after: 3, startingAt: car)
        XCTAssertEqual(ahead.count, 3)
        XCTAssertEqual(try XCTUnwrap(ahead.first).latitude, car.latitude, accuracy: 0.000_001)
        // Still drawn when the car is exactly on the span's first segment.
        XCTAssertEqual(span.coordinates(after: 2, startingAt: car).first?.latitude ?? 0, car.latitude, accuracy: 0.000_001)
    }
}

final class FreshLocationTests: XCTestCase {
    func testOnlyRecentTightFixesCount() {
        let now = Date()
        func fix(age: TimeInterval, accuracy: Double) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 37, longitude: -122), altitude: 0, horizontalAccuracy: accuracy,
                       verticalAccuracy: 5, timestamp: now.addingTimeInterval(-age))
        }
        XCTAssertTrue(FreshLocation.isAcceptable(fix(age: 5, accuracy: 20), now: now))
        XCTAssertFalse(FreshLocation.isAcceptable(fix(age: 3_600, accuracy: 20), now: now))
        XCTAssertFalse(FreshLocation.isAcceptable(fix(age: 5, accuracy: 900), now: now))
        XCTAssertFalse(FreshLocation.isAcceptable(fix(age: 5, accuracy: -1), now: now))
    }
}
