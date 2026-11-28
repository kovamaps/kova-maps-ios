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

    func testLabelsMatchWholeWordsOnly() {
        XCTAssertNil(PhotoCategorizer.category(textLines: [], labels: [("mushroom", 0.8)]))
        XCTAssertNil(PhotoCategorizer.category(textLines: [], labels: [("barbell", 0.8)]))
        XCTAssertEqual(PhotoCategorizer.category(textLines: [], labels: [("dining_room", 0.8)]), .atmosphere)
        XCTAssertEqual(PhotoCategorizer.category(textLines: [], labels: [("desserts", 0.8)]), .food)
        XCTAssertEqual(PhotoCategorizer.category(textLines: [], labels: [("dishes", 0.8)]), .food)
    }

    func testMostConfidentLabelDecides() {
        XCTAssertEqual(PhotoCategorizer.category(textLines: [], labels: [("food", 0.21), ("restaurant", 0.95)]), .atmosphere)
        XCTAssertEqual(PhotoCategorizer.category(textLines: [], labels: [("pizza", 0.9), ("restaurant", 0.4)]), .food)
    }
}
