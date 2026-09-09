import CoreLocation
import XCTest
@testable import Waypoint

/// Traffic colours must come from Google's intervals on the exact Google route geometry. A
/// route-wide ETA ratio is deliberately not enough evidence to colour an individual street.
final class DrivingTrafficRoutingTests: XCTestCase {

    override func tearDown() {
        StubbedURLProtocol.handler = nil
        super.tearDown()
    }

    func testRequestsTrafficAwareDrivingPolyline() async throws {
        var capturedRequest: URLRequest?
        var capturedBody: Data?
        StubbedURLProtocol.handler = { request in
            capturedRequest = request
            capturedBody = Self.bodyData(from: request)
            return (200, Self.trafficResponse)
        }

        _ = try await service().routes(
            from: Self.randomCoordinate(),
            to: Self.randomCoordinate(),
            avoidTolls: false,
            avoidHighways: false,
            avoidFerries: false,
            departureDate: nil
        )

        let request = try XCTUnwrap(capturedRequest)
        let bodyData = try XCTUnwrap(capturedBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(body["travelMode"] as? String, "DRIVE")
        XCTAssertEqual(body["routingPreference"] as? String, "TRAFFIC_AWARE")
        XCTAssertEqual(body["extraComputations"] as? [String], ["TRAFFIC_ON_POLYLINE"])
        XCTAssertTrue(
            request.value(forHTTPHeaderField: "X-Goog-FieldMask")?
                .contains("routes.travelAdvisory.speedReadingIntervals") == true
        )
    }

    func testUsesProviderIntervalsForYellowAndRedSegments() async throws {
        StubbedURLProtocol.handler = { _ in (200, Self.trafficResponse) }

        let routes = try await service().routes(
            from: Self.randomCoordinate(),
            to: Self.randomCoordinate(),
            avoidTolls: false,
            avoidHighways: false,
            avoidFerries: false,
            departureDate: nil
        )

        let route = try XCTUnwrap(routes.first)
        XCTAssertTrue(route.hasTraffic)
        XCTAssertEqual(route.trafficSegments.map(\.level), [.slow, .jam])
        XCTAssertEqual(route.trafficSegments.map(\.range), [0..<2, 1..<3])
        XCTAssertEqual(route.trafficSegments.map(\.coordinates.count), [2, 2])
        XCTAssertEqual(try XCTUnwrap(route.trafficSegments[0].coordinates.first).latitude,
                       route.coordinates[0].latitude, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(route.trafficSegments[1].coordinates.last).longitude,
                       route.coordinates[2].longitude, accuracy: 0.000_001)
    }

    func testNormalIntervalsStayBlueRatherThanCreatingAnOverlay() async throws {
        StubbedURLProtocol.handler = { _ in (200, Self.normalResponse) }

        let routes = try await service().routes(
            from: Self.randomCoordinate(),
            to: Self.randomCoordinate(),
            avoidTolls: false,
            avoidHighways: false,
            avoidFerries: false,
            departureDate: nil
        )

        let route = try XCTUnwrap(routes.first)
        XCTAssertFalse(route.hasTraffic)
        XCTAssertTrue(route.trafficSegments.isEmpty)
    }

    private func service() -> GoogleDrivingService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubbedURLProtocol.self]
        return GoogleDrivingService(apiKey: "test-key", session: URLSession(configuration: configuration))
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
            guard count >= 0 else { return nil }
            if count == 0 { break }
            result.append(buffer, count: count)
        }
        return result
    }

    /// Coordinates are randomized because the production cache is intentionally shared across
    /// service instances; unique rounded points guarantee each test exercises the HTTP parser.
    private static func randomCoordinate() -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: Double.random(in: 20...60),
            longitude: Double.random(in: -120...(-70))
        )
    }

    private static let trafficResponse = Data("""
    {"routes":[{
      "duration":"600s",
      "distanceMeters":3000,
      "description":"Traffic route",
      "polyline":{"encodedPolyline":"_p~iF~ps|U_ulLnnqC_mqNvxq`@"},
      "travelAdvisory":{"speedReadingIntervals":[
        {"endPolylinePointIndex":1,"speed":"SLOW"},
        {"startPolylinePointIndex":1,"endPolylinePointIndex":2,"speed":"TRAFFIC_JAM"}
      ]}
    }]}
    """.utf8)

    private static let normalResponse = Data("""
    {"routes":[{
      "duration":"500s",
      "distanceMeters":3000,
      "polyline":{"encodedPolyline":"_p~iF~ps|U_ulLnnqC_mqNvxq`@"},
      "travelAdvisory":{"speedReadingIntervals":[
        {"endPolylinePointIndex":2,"speed":"NORMAL"}
      ]}
    }]}
    """.utf8)
}
