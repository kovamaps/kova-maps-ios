import CoreLocation
import XCTest
@testable import Waypoint

/// Speed limits and lane markings are static infrastructure, so they're cached to disk by place
/// rather than by trip. These prove the second drive down a road costs no network — and, just as
/// importantly, that a failed lookup is never written down as "nothing here".
@MainActor
final class StaticDataCacheTests: XCTestCase {

    override func setUp() {
        super.setUp()
        CountingURLProtocol.reset()
    }

    override func tearDown() {
        CountingURLProtocol.reset()
        super.tearDown()
    }

    /// Somewhere far from NYC, so only the Overpass query runs, and different every run so a
    /// previous run's cache file can't make this pass for the wrong reason.
    private func freshRoad() -> [CLLocationCoordinate2D] {
        let latitude = Double.random(in: 44...48)
        let longitude = Double.random(in: -110...(-100))
        return (0..<12).map {
            CLLocationCoordinate2D(latitude: latitude + Double($0) * 0.0005, longitude: longitude)
        }
    }

    private func service() -> SpeedLimitService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CountingURLProtocol.self]
        return SpeedLimitService(session: URLSession(configuration: configuration))
    }

    func testASecondDriveDownTheSameRoadCostsNoNetwork() async throws {
        CountingURLProtocol.handler = { _ in (200, Self.overpassResponse) }
        let road = freshRoad()

        // Held, not temporary: prefetch's task captures the service weakly, so a discarded one
        // would simply never run.
        let firstDrive = service()
        firstDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()
        let first = CountingURLProtocol.count
        XCTAssertGreaterThan(first, 0, "The first drive has to actually ask Overpass")

        // A brand new service, exactly like a relaunch or tomorrow's commute.
        let secondDrive = service()
        secondDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()

        XCTAssertEqual(CountingURLProtocol.count, first, "A cached tile must not hit the network again")
    }

    /// The dangerous failure mode: caching a timeout as "this road has no posted limit" would
    /// blank the sign there for a month.
    func testAFailedLookupIsNotCachedAsAnAnswer() async throws {
        CountingURLProtocol.handler = { _ in (500, Data()) }
        let road = freshRoad()

        let failedDrive = service()
        failedDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()
        let afterFailure = CountingURLProtocol.count
        XCTAssertGreaterThan(afterFailure, 0)

        // Now the endpoint recovers. The tile must be re-asked, not served as an empty answer.
        CountingURLProtocol.handler = { _ in (200, Self.overpassResponse) }
        let recoveredDrive = service()
        recoveredDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()

        XCTAssertGreaterThan(
            CountingURLProtocol.count, afterFailure,
            "A failed query must not be remembered as 'no speed limits here'"
        )
    }

    /// `prefetch` is fire-and-forget, so give its task room to finish before counting.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(700))
    }

    private static let overpassResponse = Data("""
    {"elements":[
      {"type":"way","tags":{"maxspeed":"45 mph"},
       "geometry":[{"lat":45.0,"lon":-105.0},{"lat":45.001,"lon":-105.0}]}
    ]}
    """.utf8)
}

/// Counts requests so the cache's effect can be measured rather than asserted.
final class CountingURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) private(set) static var count = 0
    private static let lock = NSLock()

    static func reset() {
        lock.lock(); count = 0; handler = nil; lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { handler != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock(); Self.count += 1; let handler = Self.handler; Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
