import CoreLocation
import Foundation
import XCTest
@testable import Waypoint

final class LaneTileServiceTests: XCTestCase {
    func testReadExpandsDeltaEncodedGeometry() async throws {
        let fixture = service()
        let result = await fixture.ways(near: .init(latitude: 0.01, longitude: 0.01))
        let way = try XCTUnwrap(result?.first)
        XCTAssertEqual(way.tags?["turn:lanes"], "left|through")
        let points = try XCTUnwrap(way.geometry)
        XCTAssertEqual(points.count, 2)
        XCTAssertEqual(points[1].lon, 0.01002, accuracy: 0.0000001)
        XCTAssertEqual(points[1].lat, 0.00999, accuracy: 0.0000001)
    }

    func testUncoveredCoordinateLeavesTheLiveLookupAvailable() async {
        let result = await service().ways(near: .init(latitude: 40, longitude: -73))
        XCTAssertNil(result)
    }

    private func service() -> LaneTileService {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LaneTileFixture.self] + (config.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return LaneTileService(session: URLSession(configuration: config), root: URL(string: "https://lanes.example")!)
    }
}

private final class LaneTileFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body = url.lastPathComponent == "manifest.json"
            ? #"{"format":2,"generation":"g20261123T005328Z-f973af","fresh_until":"2099-01-01T00:00:00Z","covered":{"8191":[[8192,8192]]},"populated":{"8191":[[8192,8192]]}}"#
            : #"{"x":8192,"y":8191,"w":[{"t":{"turn:lanes":"left|through"},"g":[100000,100000,200,-100]}]}"#
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
