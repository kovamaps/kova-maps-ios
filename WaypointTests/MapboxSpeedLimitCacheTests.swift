import CoreLocation
import XCTest
@testable import Waypoint

@MainActor
final class MapboxSpeedLimitCacheTests: XCTestCase {
    private let road = [
        CLLocationCoordinate2D(latitude: 34, longitude: -118),
        CLLocationCoordinate2D(latitude: 34, longitude: -118.001)
    ]
    private static let response = Data(#"{"matchings":[{"geometry":{"coordinates":[[-118,34],[-118.001,34]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}"#.utf8)

    private func service(cache: DiskCache<Data>) -> SpeedLimitService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CountingURLProtocol.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return SpeedLimitService(
            session: URLSession(configuration: configuration),
            matchingCache: cache, matchingToken: "pk.test"
        )
    }

    override func tearDown() {
        CountingURLProtocol.reset()
        super.tearDown()
    }

    func testMatchSurvivesRelaunchWithPriorityAndNoSecondRequest() async {
        CountingURLProtocol.reset()
        CountingURLProtocol.handler = { _ in (200, Self.response) }
        let name = "test-mapbox-\(UUID().uuidString)"
        let writer = DiskCache<Data>(name: name, ttl: 3600)
        let first = await service(cache: writer).mapboxSegments(along: road)
        await writer.flush()
        let reader = DiskCache<Data>(name: name, ttl: 3600)
        let restored = await service(cache: reader).mapboxSegments(along: road)
        XCTAssertEqual(CountingURLProtocol.count, 1)
        XCTAssertEqual(first.map(\.kph), [56])
        XCTAssertEqual(restored.map(\.kph), [56])
        XCTAssertEqual(restored.first?.tier, 1)
        XCTAssertEqual(restored.first?.coordinates.last?.longitude, -118.001)
    }

    func testExpiredMatchFallsBackOnHTTPFailureButRefreshesWhenAvailable() async {
        CountingURLProtocol.reset()
        let cache = DiskCache<Data>(name: "test-mapbox-\(UUID().uuidString)", ttl: 0, retention: 3600)
        await cache.store(Self.response, forKey: SpeedLimitService.mapboxMatchingCacheKey(for: road))
        CountingURLProtocol.handler = { _ in (503, Data()) }
        let fallback = await service(cache: cache).mapboxSegments(along: road)
        XCTAssertEqual(fallback.map(\.kph), [56])
        CountingURLProtocol.handler = { _ in (200, Data(#"{"matchings":[]}"#.utf8)) }
        let refreshed = await service(cache: cache).mapboxSegments(along: road)
        XCTAssertTrue(refreshed.isEmpty, "A successful no-data reply must not revive old limits")
        XCTAssertEqual(CountingURLProtocol.count, 2)
    }

    func testFailedAndMalformedRepliesDoNotPoisonCache() async {
        CountingURLProtocol.reset()
        let cache = DiskCache<Data>(name: "test-mapbox-\(UUID().uuidString)", ttl: 3600)
        for status in [503, 200] {
            CountingURLProtocol.handler = { _ in (status, Data("bad response".utf8)) }
            let segments = await service(cache: cache).mapboxSegments(along: road)
            XCTAssertTrue(segments.isEmpty)
            let stored = await cache.value(forKey: SpeedLimitService.mapboxMatchingCacheKey(for: road))
            XCTAssertNil(stored)
        }
        CountingURLProtocol.handler = { _ in (200, Self.response) }
        let recovered = await service(cache: cache).mapboxSegments(along: road)
        XCTAssertEqual(recovered.map(\.kph), [56])
        XCTAssertEqual(CountingURLProtocol.count, 3)
    }

    func testTraceKeySeparatesDirectionAndNearbyRoadsAndMatchesRequestCap() {
        let key = SpeedLimitService.mapboxMatchingCacheKey(for: road)
        XCTAssertNotEqual(key, SpeedLimitService.mapboxMatchingCacheKey(for: Array(road.reversed())))
        let parallel = road.map { CLLocationCoordinate2D(latitude: $0.latitude + 0.001, longitude: $0.longitude) }
        XCTAssertNotEqual(key, SpeedLimitService.mapboxMatchingCacheKey(for: parallel))
        let hundred = (0..<100).map { CLLocationCoordinate2D(latitude: 34 + Double($0) * 0.001, longitude: -118) }
        XCTAssertEqual(
            SpeedLimitService.mapboxMatchingCacheKey(for: hundred),
            SpeedLimitService.mapboxMatchingCacheKey(for: hundred + road)
        )
        XCTAssertFalse(key.contains("pk.test"))
    }
}
