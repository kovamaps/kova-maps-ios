import SwiftUI
import XCTest
@testable import Waypoint

final class DirectionsPullTests: XCTestCase {
    func testPullAndFlickReturnToRest() {
        let drag = CGSize(width: 5, height: 80)
        let short = CGSize(width: 0, height: 16)
        XCTAssertEqual(DirectionsPull.distance(drag, atTop: true), 80)
        XCTAssertEqual(DirectionsPull.target(drag, predicted: drag, atTop: true), .directionsRest)
        XCTAssertEqual(DirectionsPull.target(short, predicted: short, atTop: true), .large)
        XCTAssertEqual(DirectionsPull.target(short, predicted: CGSize(width: 0, height: 160), atTop: true), .directionsRest)
    }

    func testScrollingAndSidewaysSwipesStayExpanded() {
        let drag = CGSize(width: 0, height: 100)
        XCTAssertEqual(DirectionsPull.target(drag, predicted: drag, atTop: false), .large)
        for delta in [CGSize(width: 130, height: 80), CGSize(width: 0, height: -90)] {
            XCTAssertEqual(DirectionsPull.distance(delta, atTop: true), 0)
            XCTAssertEqual(DirectionsPull.target(delta, predicted: delta, atTop: true), .large)
        }
    }
}
