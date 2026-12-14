import XCTest
@testable import Waypoint

final class LivePOITests: XCTestCase {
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
}
