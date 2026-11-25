import CoreLocation
import XCTest
@testable import Waypoint

/// Proves the guard is live, and that the app's own gate keeps tests off Google.
final class GoogleNetworkGuardTests: XCTestCase {
    func testGuardInterceptsSharedAndFreshSessions() async {
        BlockGoogleURLProtocol.reset()
        let url = URL(string: "https://places.googleapis.com/v1/places/guard-probe")!
        _ = try? await URLSession.shared.data(from: url)
        _ = try? await URLSession(configuration: .ephemeral).data(from: url)
        XCTAssertEqual(BlockGoogleURLProtocol.reset().count, 2, "both requests stopped in-process")
    }

    func testAppGateRefusesInTests() async {
        XCTAssertFalse(GoogleCallGate.isOpen)
        XCTAssertThrowsError(try GoogleCallGate.spend(.details))
        // Through the real service with a key set: must fail before any request is made.
        BlockGoogleURLProtocol.reset()
        let service = GooglePlacesService(apiKey: "test-key")
        do {
            _ = try await service.details(placeID: "never-cached-\(UUID().uuidString)")
            XCTFail("expected the gate to refuse")
        } catch GooglePlacesError.disabled {
        } catch { XCTFail("unexpected \(error)") }
        XCTAssertTrue(BlockGoogleURLProtocol.reset().isEmpty, "the gate stops it before the network")
    }
}

final class GoogleCallGateTests: XCTestCase {
    private let release = GoogleCallGate.Environment(isRunningTests: false, isDebugBuild: false,
                                                     forceEnabled: false, forceDisabled: false)

    func testReleaseWithinBudgetIsAllowed() {
        XCTAssertTrue(GoogleCallGate.allows(environment: release, config: .init(), usedToday: 0))
        XCTAssertTrue(GoogleCallGate.allows(environment: release, config: .init(), usedToday: 299))
    }

    func testBudgetExhaustedRefuses() {
        XCTAssertFalse(GoogleCallGate.allows(environment: release, config: .init(), usedToday: 300))
        XCTAssertFalse(GoogleCallGate.allows(environment: release, config: .init(enabled: true, dailyBudget: 5), usedToday: 5))
    }

    func testKillSwitchRefuses() {
        XCTAssertFalse(GoogleCallGate.allows(environment: release, config: .init(enabled: false), usedToday: 0))
    }

    func testTestsNeverAllowedEvenWhenForced() {
        var env = release
        env.isRunningTests = true
        env.forceEnabled = true
        XCTAssertFalse(GoogleCallGate.allows(environment: env, config: .init(), usedToday: 0))
    }

    func testDebugNeedsOptIn() {
        var env = release
        env.isDebugBuild = true
        XCTAssertFalse(GoogleCallGate.allows(environment: env, config: .init(), usedToday: 0))
        env.forceEnabled = true
        XCTAssertTrue(GoogleCallGate.allows(environment: env, config: .init(), usedToday: 0))
        env.forceDisabled = true
        XCTAssertFalse(GoogleCallGate.allows(environment: env, config: .init(), usedToday: 0))
    }

    func testRemoteConfigParsesGoogleRow() throws {
        let rows = #"[{"key":"google","value":{"enabled":false,"daily_budget":40}}]"#
        let config = try XCTUnwrap(RemoteConfig.parse(Data(rows.utf8)))
        XCTAssertEqual(config.googleSpendOrDefault, .init(enabled: false, dailyBudget: 40))
        let bad = try XCTUnwrap(RemoteConfig.parse(Data(#"[{"key":"google","value":{"daily_budget":0}}]"#.utf8)))
        XCTAssertEqual(bad.googleSpendOrDefault, .init(), "a bad budget keeps the default and stays on")
        XCTAssertNil(try XCTUnwrap(RemoteConfig.parse(Data("[]".utf8))).googleSpend)
    }

    func testCachedConfigFromOlderBuildStillDecodes() throws {
        let old = try JSONEncoder().encode(RemoteConfig())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: old) as? [String: Any])
        json.removeValue(forKey: "googleSpend")
        let decoded = try JSONDecoder().decode(RemoteConfig.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.googleSpendOrDefault, .init())
    }

    func testNearbyMaskStaysOnTheProSKU() {
        let enterprise = ["rating", "userRatingCount", "priceLevel", "priceRange", "OpeningHours",
                          "websiteUri", "PhoneNumber", "reviews", "editorialSummary"]
        for field in enterprise {
            XCTAssertFalse(GooglePlacesService.nearbyFields.contains(field), "\(field) bills Nearby as Enterprise")
        }
        XCTAssertTrue(GooglePlacesService.nearbyFields.contains("places.photos"))
    }

    func testQuotaErrorIsRecognised() {
        XCTAssertTrue(GoogleCallGate.isQuotaError(status: 429))
        XCTAssertFalse(GoogleCallGate.isQuotaError(status: 403))
    }

    func testLargerCachedPhotoServesSmallerRequest() {
        let service = GooglePlacesService(apiKey: "k")
        let small = service.photoURL(photoName: "places/a/photos/b", maxWidthPx: 200)!
        XCTAssertEqual(GooglePhotoLoader.largerVariants(of: small).map(\.absoluteString), [
            "https://places.googleapis.com/v1/places/a/photos/b/media?maxWidthPx=800",
            "https://places.googleapis.com/v1/places/a/photos/b/media?maxWidthPx=1600",
        ])
        let big = service.photoURL(photoName: "places/a/photos/b", maxWidthPx: 1600)!
        XCTAssertTrue(GooglePhotoLoader.largerVariants(of: big).isEmpty)
    }
}
