import XCTest
@testable import Waypoint

final class CategoryFilterTests: XCTestCase {
    private func place(_ id: String, _ primaryType: String?) throws -> DetailedPlace {
        var json = "{\"id\":\"\(id)\""
        if let primaryType { json += ",\"primaryType\":\"\(primaryType)\"" }
        json += "}"
        return try JSONDecoder().decode(DetailedPlace.self, from: Data(json.utf8))
    }

    func testRestaurantSearchKeepsCuisineSubtypesAndDropsIncidentalMatches() throws {
        let places = [
            try place("a", "restaurant"), try place("b", "french_restaurant"),
            try place("c", "steak_house"), try place("d", "hotel"),
            try place("e", "shopping_mall"), try place("f", "movie_theater"),
        ]
        let ids = places.filtered(primarilyOf: ["restaurant"]).map(\.id)
        XCTAssertEqual(ids, ["a", "b"])
    }

    func testPlacesWithoutPrimaryTypeAreKept() throws {
        XCTAssertEqual([try place("a", nil)].filtered(primarilyOf: ["restaurant"]).count, 1)
    }

    func testFilterNeverEmptiesAResultList() throws {
        let places = [try place("a", "hotel"), try place("b", "spa")]
        XCTAssertEqual(places.filtered(primarilyOf: ["restaurant"]).count, 2)
    }

    func testExactTypeMatchForSpecificCategories() throws {
        let places = [try place("a", "coffee_shop"), try place("b", "book_store")]
        XCTAssertEqual(places.filtered(primarilyOf: ["coffee_shop"]).map(\.id), ["a"])
    }
}
