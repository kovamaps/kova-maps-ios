import XCTest
@testable import Waypoint

final class NaturalPlaceQueryTests: XCTestCase {
    func testKeepsFiltersThePersonAskedFor() {
        let query = NaturalPlaceQuery.sanitized(raw: "tacos open now rated 4.3 stars", text: "tacos", openNow: true, minimumRating: 4.3)
        XCTAssertEqual(query, NaturalPlaceQuery(text: "tacos", openNow: true, minimumRating: 4.5))
    }

    func testDropsInventedFilters() {
        let query = NaturalPlaceQuery.sanitized(raw: "quiet coffee shop nearby", text: "quiet coffee shop", openNow: true, minimumRating: 4)
        XCTAssertFalse(query.openNow)
        XCTAssertNil(query.minimumRating)
    }

    func testFallsBackToTheRawTextWhenTheModelReturnsNothing() {
        XCTAssertEqual(NaturalPlaceQuery.sanitized(raw: "gas near me", text: "  ", openNow: false, minimumRating: nil).text, "gas near me")
    }

    func testMatchesASavedPlaceByNickname() {
        let saved = FavoritePlace(id: UUID(), title: "12 Elm St", subtitle: "", latitude: 0, longitude: 0, customTitle: "Mom's House")
        XCTAssertEqual(FavoritePlace.bestMatch(for: "my mom’s house", in: [saved])?.id, saved.id)
        XCTAssertNil(FavoritePlace.bestMatch(for: "mom's house in Boston", in: [saved]))
    }
}
