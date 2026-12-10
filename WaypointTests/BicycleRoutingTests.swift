import CoreLocation
import XCTest
@testable import Waypoint

/// Bike used to be a car route wearing a bicycle icon. These cover the replacement: that a real
/// Google `BICYCLE` response is parsed into a route with its own geometry, duration and steps —
/// and that the failures say what actually went wrong instead of guessing.
final class BicycleRoutingTests: XCTestCase {

    override func tearDown() {
        StubbedURLProtocol.handler = nil
        super.tearDown()
    }

    func testParsesARealBicycleResponseIntoARouteWithSteps() async throws {
        StubbedURLProtocol.handler = { _ in (200, Self.sampleResponse) }

        let routes = try await service().routes(from: Self.randomCoordinate(), to: Self.randomCoordinate())

        let route = try XCTUnwrap(routes.first)
        XCTAssertEqual(route.travelTime, 1263, "Duration comes from Google's own bicycle estimate")
        XCTAssertEqual(route.distanceMeters, 4321)
        XCTAssertFalse(route.coordinates.isEmpty, "The encoded polyline should decode to real geometry")
        XCTAssertEqual(route.steps.count, 2)
        XCTAssertEqual(route.steps.first?.instruction, "Head north on Bedford Ave")
        XCTAssertEqual(route.steps.first?.maneuver, "TURN_RIGHT")
        XCTAssertNotNil(route.steps.first?.startCoordinate, "Per-step geometry drives the maneuver countdown")
    }

    /// A bike route is never a driving route, so it must never carry a traffic badge — there's no
    /// traffic model behind it to justify one.
    func testABikeRouteNeverClaimsTraffic() async throws {
        StubbedURLProtocol.handler = { _ in (200, Self.sampleResponse) }

        let routes = try await service().routes(from: Self.randomCoordinate(), to: Self.randomCoordinate())

        XCTAssertFalse(try XCTUnwrap(routes.first).hasTraffic)
        XCTAssertTrue(try XCTUnwrap(routes.first).transitSteps.isEmpty)
    }

    /// "May require walking" is only ever shown because Google labelled a step WALK.
    func testWalkingStepsAreReportedFromTheProviderNotGuessed() async throws {
        StubbedURLProtocol.handler = { _ in (200, Self.responseWithWalkStep) }
        let withWalk = try await service().routes(from: Self.randomCoordinate(), to: Self.randomCoordinate())
        XCTAssertTrue(try XCTUnwrap(withWalk.first).requiresWalking)

        StubbedURLProtocol.handler = { _ in (200, Self.sampleResponse) }
        let allRiding = try await service().routes(from: Self.randomCoordinate(), to: Self.randomCoordinate())
        XCTAssertFalse(
            try XCTUnwrap(allRiding.first).requiresWalking,
            "A route with no WALK step must not claim one"
        )
    }

    /// Apple Maps says "0.3 mi" where a plain road-usage format says "1,750 ft".
    func testDistanceSwitchesToTheLargeUnitLikeAppleMaps() {
        let short = RouteOption(coordinates: [], travelTime: 0, distanceMeters: 150,
                                summary: "", transitSteps: [])
        let third = RouteOption(coordinates: [], travelTime: 0, distanceMeters: 533,
                                summary: "", transitSteps: [])

        if Locale.current.measurementSystem == .metric {
            XCTAssertTrue(short.formattedDistance.contains("m"))
            XCTAssertTrue(third.formattedDistance.contains("m"))
        } else {
            XCTAssertTrue(short.formattedDistance.contains("ft"), "Got \(short.formattedDistance)")
            XCTAssertTrue(third.formattedDistance.contains("mi"), "Got \(third.formattedDistance)")
            XCTAssertFalse(third.formattedDistance.contains("1,750"), "That's the number Apple doesn't show")
        }
    }

    func testAMissingKeyIsReportedRatherThanSilentlyFallingBack() async {
        let noKey = GoogleBicycleService(proxy: nil, session: .shared)
        do {
            _ = try await noKey.routes(from: Self.randomCoordinate(), to: Self.randomCoordinate())
            XCTFail("Expected a missing-key error rather than a route from somewhere else")
        } catch GooglePlacesError.missingAPIKey {
            // Correct: no key means no bike route, not a car route in disguise.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testAnUnenabledRoutesAPIIsItsOwnError() async {
        StubbedURLProtocol.handler = { _ in (403, Data("{}".utf8)) }
        do {
            _ = try await service().routes(from: Self.randomCoordinate(), to: Self.randomCoordinate())
            XCTFail("Expected apiNotEnabled")
        } catch BicycleRoutingError.apiNotEnabled {
            // Correct: the fix is a console setting, so it gets its own message.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: Helpers

    private func service() -> GoogleBicycleService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubbedURLProtocol.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return GoogleBicycleService(proxy: .test, session: URLSession(configuration: configuration), gated: false)
    }

    /// The service caches by rounded coordinate, so every test uses a fresh pair to guarantee it
    /// exercises the parser rather than a leftover entry from a previous run.
    private static func randomCoordinate() -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: Double.random(in: 20...60),
            longitude: Double.random(in: -120...(-70))
        )
    }

    private static let responseWithWalkStep = Data("""
    {"routes":[{
      "duration":"900s",
      "distanceMeters":2000,
      "polyline":{"encodedPolyline":"_p~iF~ps|U_ulLnnqC_mqNvxq`@"},
      "legs":[{"steps":[
        {"distanceMeters":500,"travelMode":"WALK",
         "navigationInstruction":{"maneuver":"STRAIGHT","instructions":"Walk your bike"}},
        {"distanceMeters":1500,"travelMode":"BICYCLE",
         "navigationInstruction":{"maneuver":"TURN_LEFT","instructions":"Turn left"}}
      ]}]
    }]}
    """.utf8)

    private static let sampleResponse = Data("""
    {"routes":[{
      "duration":"1263s",
      "distanceMeters":4321,
      "description":"Bedford Ave",
      "polyline":{"encodedPolyline":"_p~iF~ps|U_ulLnnqC_mqNvxq`@"},
      "legs":[{"steps":[
        {"distanceMeters":800,
         "polyline":{"encodedPolyline":"_p~iF~ps|U_ulLnnqC"},
         "navigationInstruction":{"maneuver":"TURN_RIGHT","instructions":"Head north on Bedford Ave"}},
        {"distanceMeters":3521,
         "polyline":{"encodedPolyline":"_flcF~ps|U_ulLnnqC"},
         "navigationInstruction":{"maneuver":"TURN_LEFT","instructions":"Turn left onto Flushing Ave"}}
      ]}]
    }]}
    """.utf8)
}

/// Minimal stand-in for the network so the parser can be tested against a fixed payload.
final class StubbedURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { handler != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, data) = handler(request)
        // A negative status: no answer at all (offline).
        guard status >= 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
