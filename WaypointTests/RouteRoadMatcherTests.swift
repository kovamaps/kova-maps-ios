import CoreLocation
import XCTest
@testable import Waypoint

final class RouteRoadMatcherTests: XCTestCase {
    /// A straight line north, `count` points `step` metres apart, `east` metres east of 28.6, -81.8.
    private func line(_ count: Int, step: Double = 50, east: Double = 0) -> [CLLocationCoordinate2D] {
        (0..<count).map { i in
            CLLocationCoordinate2D(latitude: 28.6 + Double(i) * step / 111_320,
                                   longitude: -81.8 + east / (111_320 * cos(28.6 * .pi / 180)))
        }
    }

    func testSamplesKeepEndsAndSpacing() {
        let samples = RouteRoadMatcher.samples(of: line(100))
        XCTAssertEqual(samples.first, 0)
        XCTAssertEqual(samples.last, 99)
        // 50 m apart, a sample every 150 m: every third or fourth point (rounding).
        XCTAssertTrue((3...4).contains(samples[1]))
    }

    func testChunksOverlapAndBreakAtStops() {
        let chunks = RouteRoadMatcher.chunks(of: Array(0..<250))
        XCTAssertEqual(chunks.count, 3)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= RouteRoadMatcher.maxCoordinates })
        XCTAssertEqual(chunks[0].last, chunks[1].first)
        let withStop = RouteRoadMatcher.chunks(of: Array(0..<50), breakingAt: [20])
        XCTAssertEqual(withStop.map { $0.last }, [20, 49])
    }

    func testAcceptsTheOtherCarriagewayButNotADetour() {
        let apple = line(60)
        // The same road 20 m over, as on the Turnpike: used.
        XCTAssertTrue(RouteRoadMatcher.accepts(line(60, east: 20), against: apple))
        // A parallel street 80 m over: refused.
        XCTAssertFalse(RouteRoadMatcher.accepts(line(60, east: 80), against: apple))
        // Half the stretch missing: refused.
        XCTAssertFalse(RouteRoadMatcher.accepts(line(30), against: apple))
    }

    func testAssembleKeepsAppleWhereTheMatchFailed() {
        let apple = line(400)
        let samples = RouteRoadMatcher.samples(of: apple)
        let chunks = RouteRoadMatcher.chunks(of: samples)
        XCTAssertGreaterThan(chunks.count, 1)
        let shifted = line(400, east: 20)
        let first = chunks[0]
        let pieces: [[CLLocationCoordinate2D]?] = [Array(shifted[first.first!...first.last!])] + Array(repeating: nil, count: chunks.count - 1)
        let out = RouteRoadMatcher.assemble(original: apple, samples: samples, chunks: chunks, pieces: pieces)
        XCTAssertEqual(out.first?.latitude, apple.first?.latitude)
        XCTAssertEqual(out.last?.longitude, apple.last?.longitude)
        // The first stretch moved over, the end is Apple's own.
        XCTAssertGreaterThan(RouteRoadMatcher.distance(out[out.count / 8], apple[0]) , 0)
        XCTAssertEqual(RouteRoadMatcher.distance(from: out[out.count - 2], to: apple), 0, accuracy: 0.5)
    }

    func testReplacingCoordinatesKeepsIdAndFindsStops() {
        var route = RouteOption(coordinates: line(10), travelTime: 60, distanceMeters: 450, summary: "", transitSteps: [])
        route.stopIndices = [4]
        let moved = route.replacingCoordinates(with: line(19, step: 25))
        XCTAssertEqual(moved.id, route.id)
        XCTAssertEqual(moved.stopIndices, [8])
    }

    func testURLHasOneRadiusPerPoint() {
        let url = RouteRoadMatcher.url(for: line(3), token: "pk.test")?.absoluteString ?? ""
        XCTAssertTrue(url.contains("radiuses=35;35;35"))
        XCTAssertTrue(url.contains("tidy=false"))
        XCTAssertNil(RouteRoadMatcher.url(for: line(101), token: "pk.test"))
    }
}
