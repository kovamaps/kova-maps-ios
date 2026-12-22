import CoreLocation
import XCTest
@testable import Waypoint

/// The `enabled` column switches a bundled feed or venue off without a release, the public
/// Supabase key is checked and sent in one place, and bad camera coordinates can't trap.
final class RemoteKillSwitchTests: XCTestCase {
    // MARK: - Kill switch

    func testDisabledRowSwitchesOffABundledFeed() throws {
        let bundled = try XCTUnwrap(RoadworkFeedDirectory.bundled.first)
        let off = RoadworkFeedDirectory.Feed(state: bundled.state, name: bundled.name, url: bundled.url,
                                             format: bundled.format, enabled: false)
        let merged = RoadworkFeedDirectory.merged([off])
        XCTAssertFalse(merged.contains { $0.url == bundled.url }, "A disabled row must remove the bundled feed")
        XCTAssertEqual(merged.count, RoadworkFeedDirectory.bundled.count - 1, "The rest of the bundle stays")
        // Switched back on, it returns.
        let on = RoadworkFeedDirectory.Feed(state: bundled.state, name: bundled.name, url: bundled.url,
                                            format: bundled.format, enabled: true)
        XCTAssertTrue(RoadworkFeedDirectory.merged([on]).contains { $0.url == bundled.url })
    }

    func testDisabledRowSwitchesOffABundledVenue() throws {
        let body = Data("""
        [{"short_name":"JFK","name":"John F. Kennedy International Airport","latitude":40.644,"longitude":-73.783,
          "radius_m":1500,"kind":"airport","sources":["mapbox","osm"],"enabled":false}]
        """.utf8)
        let merged = try VenueDirectory.merged(tableBody: body)
        XCTAssertFalse(merged.contains { $0.shortName == "JFK" }, "A disabled row must remove the bundled venue")
        XCTAssertTrue(merged.contains { $0.shortName == "LGA" }, "The rest of the bundle stays")
    }

    func testDisabledVenueRowCountsEvenWhenTheRestDoesNotParse() throws {
        let body = Data("""
        [{"short_name":"JFK","name":"x","latitude":999,"longitude":0,"radius_m":0,"kind":"airport","enabled":false}]
        """.utf8)
        XCTAssertFalse(try VenueDirectory.merged(tableBody: body).contains { $0.shortName == "JFK" })
    }

    /// Copies saved by older builds have no `enabled` field (they only held enabled rows).
    func testVenueRowWithoutEnabledIsKept() throws {
        let body = Data("""
        [{"short_name":"TEST1","name":"Test Hall","latitude":40.75,"longitude":-73.99,"radius_m":200,"kind":"mall"}]
        """.utf8)
        let merged = try VenueDirectory.merged(tableBody: body)
        XCTAssertTrue(merged.contains { $0.shortName == "TEST1" })
        XCTAssertTrue(merged.contains { $0.shortName == "JFK" })
    }

    // MARK: - Supabase key

    func testPublishableKeyIsSentAsApikeyOnly() throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://example.supabase.co/rest/v1/venues")))
        SupabaseBackend.applyPublicKey("sb_publishable_abc", to: &request)
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "sb_publishable_abc")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testLegacyAnonJWTIsAlsoSentAsBearer() throws {
        let anon = Self.jwt(role: "anon")
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://example.supabase.co/rest/v1/venues")))
        SupabaseBackend.applyPublicKey(anon, to: &request)
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), anon)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(anon)")
    }

    func testServiceRequestsUseTheSharedHeaders() throws {
        let base = try XCTUnwrap(URL(string: "https://example.supabase.co"))
        let request = try XCTUnwrap(TreeCoverService.request(for: [(x: 1, y: 2)], base: base, anonKey: "sb_publishable_abc"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "sb_publishable_abc")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testSecretKeysAndPlaceholdersAreRefused() {
        XCTAssertNil(SupabaseBackend.anonKey(from: "sb_secret_abc"))
        XCTAssertNil(SupabaseBackend.anonKey(from: Self.jwt(role: "service_role")))
        XCTAssertNil(SupabaseBackend.anonKey(from: "YOUR_ANON_KEY_HERE"))
        XCTAssertNil(SupabaseBackend.anonKey(from: "$(SUPABASE_ANON_KEY)"))
        XCTAssertNil(SupabaseBackend.anonKey(from: "  "))
        XCTAssertNil(SupabaseBackend.anonKey(from: nil))
        XCTAssertEqual(SupabaseBackend.anonKey(from: " sb_publishable_abc "), "sb_publishable_abc")
        XCTAssertEqual(SupabaseBackend.anonKey(from: Self.jwt(role: "anon")), Self.jwt(role: "anon"))
        XCTAssertTrue(SupabaseBackend.isSecretKey("sb_secret_abc"))
        XCTAssertFalse(SupabaseBackend.isSecretKey("sb_publishable_abc"))
    }

    func testTheBuildsKeyIsNeverASecret() {
        if let key = SupabaseBackend.configuredAnonKey { XCTAssertFalse(SupabaseBackend.isSecretKey(key)) }
    }

    // MARK: - Camera coordinates

    func testNYCCameraOffTheGlobeIsDropped() throws {
        let body = Data("""
        [{"id":"0b0c1a2e-0000-4000-8000-000000000001","name":"Bad","latitude":1e300,"longitude":-73.9,"isOnline":"true","imageUrl":"https://webcams.nyctmc.org/a.jpg"},
         {"id":"0b0c1a2e-0000-4000-8000-000000000002","name":"Bad lon","latitude":40.7,"longitude":-500,"isOnline":"true","imageUrl":"https://webcams.nyctmc.org/b.jpg"},
         {"id":"0b0c1a2e-0000-4000-8000-000000000003","name":"Good","latitude":40.7,"longitude":-73.9,"isOnline":"true","imageUrl":"https://webcams.nyctmc.org/c.jpg"}]
        """.utf8)
        let cameras = try SpeedCameraService.parseNYCTrafficCameras(body)
        XCTAssertEqual(cameras.map(\.name), ["Good"])
    }

    func testAreaCheckRefusesCoordinatesOffTheGlobe() {
        let key = SpeedCameraService.tileKey(for: CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9))
        XCTAssertTrue(SpeedCameraService.areaContains(key, CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9)))
        XCTAssertFalse(SpeedCameraService.areaContains(key, CLLocationCoordinate2D(latitude: 1e300, longitude: -73.9)))
        XCTAssertFalse(SpeedCameraService.areaContains(key, CLLocationCoordinate2D(latitude: 40.7, longitude: -1e300)))
        XCTAssertFalse(SpeedCameraService.areaContains(key, CLLocationCoordinate2D(latitude: .nan, longitude: -73.9)))
    }

    // MARK: - Map matching session

    func testMapMatchingSessionKeepsNothing() {
        let configuration = MapMatchingSession.shared.configuration
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testOfflineFlagReadsFromAnyThread() async {
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<50 { group.addTask { NetworkMonitor.isOffline || !NetworkMonitor.isOffline } }
            for await value in group { XCTAssertTrue(value) }
        }
    }

    // MARK: - Helpers

    private static func jwt(role: String) -> String {
        func encode(_ object: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: object)
            return data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return encode(["alg": "HS256", "typ": "JWT"]) + "." + encode(["iss": "supabase", "role": role]) + ".signature"
    }
}
