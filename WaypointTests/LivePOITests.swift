import XCTest
@testable import Waypoint

final class LivePOITests: XCTestCase {
    /// Search Box is billed per request: on in Debug builds only, off in Release (TestFlight,
    /// App Store) even with a Mapbox token. Release can't be built into a test run, so the off
    /// path is checked through the same switch the flag drives.
    func testLiveSearchIsDebugOnly() async {
        #if DEBUG
        XCTAssertTrue(FeatureFlags.liveSearch)
        #else
        XCTAssertFalse(FeatureFlags.liveSearch)
        #endif
        XCTAssertNil(LivePOI.request("pizza", token: "pk.test", enabled: false))
        XCTAssertNotNil(LivePOI.request("pizza", token: "pk.test", enabled: true))
        let request = URLRequest(url: URL(string: "https://api.mapbox.com/search/searchbox/v1/forward")!)
        do {
            _ = try await LivePOI.fetch(request, enabled: false)
            XCTFail("a disabled fetch must not reach Mapbox")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
        }
    }

    func testExplicitRequest() throws {
        XCTAssertNil(LivePOI.request("NY", token: "pk.test"))
        XCTAssertNil(LivePOI.request("pizza", token: ""))
        XCTAssertNil(LivePOI.request("a;b", token: "pk.test"))
        let req = try XCTUnwrap(LivePOI.request("A+B & D", token: "pk.test"))
        XCTAssertEqual(req.url?.host, "api.mapbox.com")
        XCTAssertEqual(req.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertTrue(req.url!.absoluteString.contains("A%2BB%20%26%20D"))
    }
    func testPartialMetadata() throws {
        let data = Data(#"{"features":[{"properties":{"name":"Shop","metadata":{"phone":"123","open_hours":[]}}}],"attribution":"Test"}"#.utf8)
        let response = try JSONDecoder().decode(LivePOI.self, from: data)
        XCTAssertEqual(response.attribution, "Test")
        XCTAssertEqual(response.features.first?.properties.metadata?.phone, "123")
    }
    func testMalformedFeaturesAreSkipped() throws {
        let data = Data(#"""
        {"features":[
          {"properties":{"name":"Shop"}},
          {"properties":{"full_address":"1 Main St, New York"}},
          {"properties":{"name":42}},
          {"properties":"broken"},
          {"geometry":{}},
          7,
          {"properties":{"name":"  ","place_formatted":"Brooklyn, NY"}},
          {"properties":{}}
        ],"attribution":"Test"}
        """#.utf8)
        let response = try JSONDecoder().decode(LivePOI.self, from: data)
        XCTAssertEqual(response.features.count, 4)
        XCTAssertEqual(response.features.map(\.properties.title),
                       ["Shop", "1 Main St, New York", "Brooklyn, NY", nil])
        XCTAssertNil(response.features[1].properties.name)
    }
    func testSpanishStrings() throws {
        let es = try XCTUnwrap(Bundle.main.path(forResource: "es", ofType: "lproj").flatMap(Bundle.init(path:)))
        for key in ["Search NYC live with Mapbox", "Live search unavailable.", "No live matches."] {
            let spanish = es.localizedString(forKey: key, value: "missing", table: nil)
            XCTAssertNotEqual(spanish, "missing", key)
            XCTAssertNotEqual(spanish, key, key)
        }
    }
}
