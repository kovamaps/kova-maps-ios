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
        XCTAssertEqual(AppleTrafficEstimator.level(nowSeconds: 160, freeFlowSeconds: 100), .slow)
        XCTAssertEqual(AppleTrafficEstimator.level(nowSeconds: 517, freeFlowSeconds: 100), .jam)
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
