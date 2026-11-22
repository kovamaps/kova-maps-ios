import XCTest
@testable import Waypoint

final class PhotoCategorizerTests: XCTestCase {
    func testPageOfPricedLinesIsMenu() {
        let lines = (1...12).map { "Dish \($0)  $\($0 + 8).50" }
        XCTAssertEqual(PhotoCategorizer.category(textLines: lines, labels: []), .menu)
    }

    func testStorefrontSignIsNotMenu() {
        XCTAssertNotEqual(PhotoCategorizer.category(textLines: ["JOE'S PIZZA", "OPEN"], labels: []), .menu)
    }

    func testFoodLabelWins() {
        XCTAssertEqual(PhotoCategorizer.category(textLines: [], labels: [("pizza", 0.8)]), .food)
    }

    func testLowConfidenceLabelsAreIgnored() {
        XCTAssertNil(PhotoCategorizer.category(textLines: [], labels: [("food", 0.05)]))
    }
}
