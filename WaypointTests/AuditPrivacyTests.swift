import XCTest
import CoreLocation
@testable import Waypoint

final class AuditPrivacyTests: XCTestCase {
    @MainActor
    func testExternalLinksAndWeather() {
        XCTAssertNil(RemoteConfig.webURL("https://merchant.test"))
        XCTAssertNotNil(RemoteConfig.webURL("https://merchant.test", purpose: .place))
        XCTAssertNotNil(RemoteConfig.webURL("http://merchant.test/menu", purpose: .place))
        XCTAssertNil(RemoteConfig.webURL("http://kovamaps.com"))
        XCTAssertNil(RemoteConfig.webURL("file:///private", purpose: .place))
        for suffix in [" ext. 42", " x42", ";ext=42", " extension 42"] {
            XCTAssertEqual(RemoteConfig.webURL("555-1212" + suffix, purpose: .phone)?.absoluteString, "tel:5551212,42")
        }
        XCTAssertNil(RemoteConfig.webURL("javascript:alert(1)", purpose: .place))
        XCTAssertNil(RemoteConfig.webURL("tel:123", purpose: .place))
        XCTAssertNil(RemoteConfig.webURL("123*45#", purpose: .phone))
        XCTAssertEqual(RemoteConfig.webURL("+1 (555) 555-1212", purpose: .phone)?.absoluteString, "tel:+15555551212")
        XCTAssertEqual(WeatherService.forecastCoordinate(-73.986), "-73.99")
    }

    @MainActor
    func testAccountCleanupRemovesLocalTrapsAndSpeedCaches() {
        let suite = UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let cameras = SpeedCameraService(reportStore: store)
        cameras.reportSpeedTrap(at: CLLocation(latitude: 40, longitude: -74))
        XCTAssertNotNil(store.data(forKey: "drive.reportedSpeedTraps"))
        cameras.clearReports()
        XCTAssertNil(store.data(forKey: "drive.reportedSpeedTraps"))
        XCTAssertFalse(cameras.cameras.contains { $0.type == .speedTrap })
        XCTAssertTrue(CacheMaintenance.placeDataCaches.isSuperset(of: ["speed-limits", "mapbox-speed-limits-v1"]))
    }

    @MainActor
    func testSwitchBeforeUpgradeDiscardsUnscopedTraceAndSkipsPendingTraps() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let accounts = AccountStore(store: store)
        accounts.signIn(Account(id: "alice", provider: .apple))
        await accounts.purgePlaceCaches { true }
        let name = "test-matching-" + suite
        let old = DiskCache<Data>(name: name, ttl: 3600)
        let trace = SpeedLimitService.mapboxMatchingCacheKey(for: [
            .init(latitude: 40, longitude: -74), .init(latitude: 40.001, longitude: -74)
        ])
        await old.store(Data([1]), forKey: trace)
        await old.flush()
        SpeedCameraService(reportStore: store).reportSpeedTrap(at: CLLocation(latitude: 40, longitude: -74))
        XCTAssertEqual(SpeedCameraService(reportStore: store).cameras.count, 1)
        accounts.signOut()
        accounts.signIn(Account(id: "bob", provider: .google))
        XCTAssertTrue(SpeedCameraService(reportStore: store).cameras.isEmpty)
        // The old purge completed without removing the matching file.
        await accounts.purgePlaceCaches { true }
        let epoch = try XCTUnwrap(AccountStore.persistedCacheEpoch(in: store))
        XCTAssertFalse(AccountStore(store: store).purgePending)
        let upgraded = DiskCache<Data>(name: name, ttl: 3600, accountBound: true, cacheEpoch: { epoch })
        let leaked = await upgraded.value(forKey: trace)
        XCTAssertNil(leaked)
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(DiskCache<Data>.fileName(for: name))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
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

extension AuditPrivacyTests {
    func testCacheBudgetsAndOversizedUpgrade() async throws {
        XCTAssertGreaterThan(DiskCacheBudget.budget(for: "speed-limits").entries,
                             DiskCacheBudget.budget(for: "transit-routes").entries)
        XCTAssertGreaterThan(DiskCacheBudget.budget(for: "tree-cover-2").bytes,
                             DiskCacheBudget.budget(for: "menu-photo-verdicts").bytes)
        let name = "test-upgrade-" + UUID().uuidString
        let epoch = UUID()
        let old = DiskCache<String>(name: name, ttl: 3600, accountBound: true, cacheEpoch: { epoch })
        let key = #"new/"key"#
        let value = String(repeating: "x", count: 200)
        for k in ["first", "second", key] { await old.store(value, forKey: k) }
        await old.flush()
        let cache = DiskCache<String>(name: name, ttl: 3600, accountBound: true,
                                      byteLimit: 450, cacheEpoch: { epoch })
        let latest = await cache.value(forKey: key)
        let evicted = await cache.value(forKey: "first")
        XCTAssertEqual(latest, value)
        XCTAssertNil(evicted)
        await cache.flush()
        let reopened = DiskCache<String>(name: name, ttl: 3600, accountBound: true, cacheEpoch: { epoch })
        let persisted = await reopened.value(forKey: key)
        XCTAssertEqual(persisted, value)
        let next = DiskCache<String>(name: name, ttl: 3600, accountBound: true, cacheEpoch: { UUID() })
        let leaked = await next.value(forKey: key)
        XCTAssertNil(leaked)
        _ = await reopened.removeAll()
    }

    func testReplacementsMoveToTailAndSurviveFlush() async {
        let name = "test-order-" + UUID().uuidString
        let cache = DiskCache<String>(name: name, ttl: 3600, entryLimit: 2)
        for key in ["a", "b", "a", "c"] { await cache.store(key, forKey: key) }
        await cache.flush()
        let reader = DiskCache<String>(name: name, ttl: 3600)
        let a = await reader.value(forKey: "a")
        let b = await reader.value(forKey: "b")
        let c = await reader.value(forKey: "c")
        XCTAssertEqual(a, "a")
        XCTAssertNil(b)
        XCTAssertEqual(c, "c")
        _ = await reader.removeAll()
    }
}
