import CoreLocation
import XCTest
@testable import Waypoint

/// Traffic colours come from Google's intervals on Google's own route, never matched onto a different one.
final class DrivingTrafficRoutingTests: XCTestCase {

    override func tearDown() {
        StubbedURLProtocol.handler = nil
        super.tearDown()
    }

    func testAsksForTrafficAwareRouteWithPerStretchReadingsAndManeuvers() async throws {
        var capturedRequest: URLRequest?
        var capturedBody: Data?
        StubbedURLProtocol.handler = { request in
            capturedRequest = request
            capturedBody = Self.bodyData(from: request)
            return (200, Self.trafficResponse)
        }

        _ = try await routes()

        let request = try XCTUnwrap(capturedRequest)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(capturedBody)) as? [String: Any])
        XCTAssertEqual(body["travelMode"] as? String, "DRIVE")
        XCTAssertEqual(body["routingPreference"] as? String, "TRAFFIC_AWARE_OPTIMAL")
        XCTAssertEqual(body["extraComputations"] as? [String], ["TRAFFIC_ON_POLYLINE"])
        let mask = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Goog-FieldMask"))
        XCTAssertTrue(mask.contains("routes.travelAdvisory.speedReadingIntervals"))
        XCTAssertTrue(mask.contains("routes.staticDuration"))
        XCTAssertTrue(mask.contains("routes.legs.steps.navigationInstruction"))
    }

    func testSlicesSlowAndJammedStretchesFromGooglesOwnGeometry() async throws {
        StubbedURLProtocol.handler = { _ in (200, Self.trafficResponse) }

        let fetched = try await routes()
        let route = try XCTUnwrap(fetched.first)

        XCTAssertEqual(route.congestionSpans.map(\.level), [.slow, .jam])
        XCTAssertEqual(route.congestionSpans.map(\.range), [0..<2, 1..<3])
        XCTAssertEqual(route.congestionSpans.map(\.coordinates.count), [2, 2])
        XCTAssertEqual(try XCTUnwrap(route.congestionSpans[0].coordinates.first).latitude,
                       route.coordinates[0].latitude, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(route.congestionSpans[1].coordinates.last).longitude,
                       route.coordinates[2].longitude, accuracy: 0.000_001)
    }

    func testClearRoadDrawsNothingAndIsNotFlaggedAsTraffic() async throws {
        StubbedURLProtocol.handler = { _ in (200, Self.normalResponse) }

        let fetched = try await routes()
        let route = try XCTUnwrap(fetched.first)

        XCTAssertTrue(route.congestionSpans.isEmpty)
        XCTAssertFalse(route.hasTraffic)
    }

    /// 600s against a 480s empty road is 25% slower, past the same 15% bar MapKit routes use.
    func testFlagsTrafficOnlyWhenMeaningfullySlowerThanAnEmptyRoad() async throws {
        StubbedURLProtocol.handler = { _ in (200, Self.trafficResponse) }
        let fetched = try await routes()
        XCTAssertTrue(try XCTUnwrap(fetched.first).hasTraffic)
    }

    func testKeepsGooglesExitAndForkManeuvers() async throws {
        StubbedURLProtocol.handler = { _ in (200, Self.trafficResponse) }

        let fetched = try await routes()
        let steps = try XCTUnwrap(fetched.first).steps

        XCTAssertEqual(steps.map(\.maneuver), ["RAMP_RIGHT", "FORK_LEFT"])
        XCTAssertEqual(steps.first?.maneuverIcon, "arrow.turn.up.right")
    }

    func testFailedRequestThrowsSoDrivingCanFallBackToMapKit() async {
        StubbedURLProtocol.handler = { _ in (403, Data()) }
        do {
            _ = try await routes()
            XCTFail("A rejected request must throw rather than return no routes")
        } catch GooglePlacesError.requestFailed(let status) {
            XCTAssertEqual(status, 403)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testTrafficAlreadyDrivenThroughStopsBeingDrawn() {
        let line = (0..<8).map { CLLocationCoordinate2D(latitude: 40.7 + Double($0) * 0.001, longitude: -73.9) }
        let span = try! XCTUnwrap(CongestionSpan.spans(from: [(start: 2, end: 5, level: .jam)], on: line).first)

        XCTAssertEqual(span.coordinates(after: nil).count, 4)
        XCTAssertEqual(span.coordinates(after: 1).count, 4)
        XCTAssertEqual(span.coordinates(after: 3).count, 3)
        XCTAssertEqual(try XCTUnwrap(span.coordinates(after: 3).first).latitude, line[3].latitude, accuracy: 0.000_001)
        XCTAssertEqual(span.coordinates(after: 5).count, 1, "one point left can't be drawn")
        XCTAssertTrue(span.coordinates(after: 6).isEmpty)
    }

    private func routes() async throws -> [RouteOption] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubbedURLProtocol.self]
        let service = GoogleDrivingService(apiKey: "test-key", session: URLSession(configuration: configuration))
        // Random points because the route cache is shared on disk across runs.
        return try await service.routes(
            from: Self.randomCoordinate(),
            to: Self.randomCoordinate(),
            avoidTolls: false,
            avoidHighways: false,
            avoidFerries: false,
            departureDate: nil
        )
    }

    private static func bodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            result.append(buffer, count: count)
        }
        return result
    }

    private static func randomCoordinate() -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: Double.random(in: 20...60), longitude: Double.random(in: -120...(-70)))
    }

    private static let trafficResponse = Data("""
    {"routes":[{
      "duration":"600s",
      "staticDuration":"480s",
      "distanceMeters":3000,
      "description":"Traffic route",
      "polyline":{"encodedPolyline":"_p~iF~ps|U_ulLnnqC_mqNvxq`@"},
      "travelAdvisory":{"speedReadingIntervals":[
        {"endPolylinePointIndex":1,"speed":"SLOW"},
        {"startPolylinePointIndex":1,"endPolylinePointIndex":2,"speed":"TRAFFIC_JAM"}
      ]},
      "legs":[{"steps":[
        {"distanceMeters":1200,"navigationInstruction":{"maneuver":"RAMP_RIGHT","instructions":"Take the exit"}},
        {"distanceMeters":1800,"navigationInstruction":{"maneuver":"FORK_LEFT","instructions":"Keep left at the fork"}}
      ]}]
    }]}
    """.utf8)

    private static let normalResponse = Data("""
    {"routes":[{
      "duration":"500s",
      "staticDuration":"500s",
      "distanceMeters":3000,
      "polyline":{"encodedPolyline":"_p~iF~ps|U_ulLnnqC_mqNvxq`@"},
      "travelAdvisory":{"speedReadingIntervals":[
        {"endPolylinePointIndex":2,"speed":"NORMAL"}
      ]}
    }]}
    """.utf8)
}
