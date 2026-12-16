import XCTest
@testable import Waypoint

final class AuditPrivacyTests: XCTestCase {
    @MainActor
    func testExternalLinksAndWeather() {
        XCTAssertNil(RemoteConfig.webURL("https://merchant.test"))
        XCTAssertNotNil(RemoteConfig.webURL("https://merchant.test", purpose: .place))
        XCTAssertNil(RemoteConfig.webURL("javascript:alert(1)", purpose: .place))
        XCTAssertNil(RemoteConfig.webURL("tel:123", purpose: .place))
        XCTAssertNil(RemoteConfig.webURL("123*45#", purpose: .phone))
        XCTAssertEqual(RemoteConfig.webURL("+1 (555) 555-1212", purpose: .phone)?.absoluteString, "tel:+15555551212")
        XCTAssertEqual(WeatherService.forecastCoordinate(-73.986), "-73.99")
    }

    func testCacheLimits() async {
        let cache = DiskCache<String>(name: UUID().uuidString, ttl: 60, persistent: false, entryLimit: 2, byteLimit: 512)
        for key in ["a", "b", "c"] { await cache.store(key, forKey: key) }
        let oldest = await cache.value(forKey: "a")
        XCTAssertNil(oldest)
        await cache.store(String(repeating: "x", count: 600), forKey: "big")
        let big = await cache.value(forKey: "big")
        let newest = await cache.value(forKey: "c")
        XCTAssertNil(big)
        XCTAssertEqual(newest, "c")
    }
}
