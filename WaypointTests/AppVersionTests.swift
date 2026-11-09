import XCTest
@testable import Waypoint

final class AppVersionTests: XCTestCase {
    func testReadsVersionAndBuild() {
        let v = AppVersion(info: ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "5"])
        XCTAssertEqual(v, AppVersion(version: "1.0.0", build: "5"))
        XCTAssertEqual(v.display, "1.0.0 (5)")
        XCTAssertEqual(AppVersion(info: nil).display, "unknown (unknown)")
    }

    /// Every upload needs a semantic version and a whole-number build Apple will accept.
    func testTheAppCarriesARealVersionAndBuild() {
        let v = AppVersion.current
        XCTAssertNotNil(v.version.wholeMatch(of: /\d+\.\d+\.\d+/), v.version)
        XCTAssertNotNil(Int(v.build), v.build)
    }
}
