import CoreLocation
import XCTest
@testable import Waypoint

/// Text Search resolves a MapKit name + coordinate to a Google place ID by taking the first hit,
/// so these pin the guard that stops a common name from silently returning the wrong business.
final class PlaceMatchingTests: XCTestCase {

    private func place(named name: String, at coordinate: CLLocationCoordinate2D?) throws -> DetailedPlace {
        var fields: [String: Any] = ["id": "test", "displayName": ["text": name]]
        if let coordinate {
            fields["location"] = ["latitude": coordinate.latitude, "longitude": coordinate.longitude]
        }
        let data = try JSONSerialization.data(withJSONObject: fields)
        return try JSONDecoder().decode(DetailedPlace.self, from: data)
    }

    /// Roughly north by the given metres — enough to build a known separation.
    private func north(of origin: CLLocationCoordinate2D, metres: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: origin.latitude + metres / 111_320, longitude: origin.longitude)
    }

    private let tapped = CLLocationCoordinate2D(latitude: 40.6782, longitude: -73.9442)

    func testSameSpotAndSameNameMatches() throws {
        let found = try place(named: "Joe's Pizza", at: north(of: tapped, metres: 20))
        XCTAssertTrue(GooglePlacesService.resolved(found, matches: "Joe's Pizza", near: tapped))
    }

    func testDifferentBranchOfTheSameChainIsRejected() throws {
        // The Starbucks four blocks away is a real Starbucks — just not the one that was tapped.
        let found = try place(named: "Starbucks", at: north(of: tapped, metres: 600))
        XCTAssertFalse(GooglePlacesService.resolved(found, matches: "Starbucks", near: tapped))
    }

    func testUnrelatedBusinessNextDoorIsRejected() throws {
        let found = try place(named: "Duane Reade", at: north(of: tapped, metres: 180))
        XCTAssertFalse(GooglePlacesService.resolved(found, matches: "Chase Bank", near: tapped))
    }

    /// Google and MapKit spell the same storefront differently all the time; on top of the
    /// coordinate that shouldn't count as a mismatch.
    func testNameSpeltDifferentlyStillMatchesWhenItIsRightThere() throws {
        let found = try place(named: "Dunkin'", at: north(of: tapped, metres: 30))
        XCTAssertTrue(GooglePlacesService.resolved(found, matches: "Dunkin Donuts", near: tapped))
    }

    /// A big venue's Google centroid can sit well off the entrance MapKit points at, so a clear
    /// name agreement has to be able to carry the match on its own.
    func testNameAgreementCarriesAMatchAcrossALargeVenue() throws {
        let found = try place(named: "Brooklyn Museum", at: north(of: tapped, metres: 200))
        XCTAssertTrue(GooglePlacesService.resolved(found, matches: "Brooklyn Museum", near: tapped))
    }

    /// A campus pin and Google's centre for it can sit hundreds of metres apart.
    func testDistinctiveNameMatchesAcrossACampus() throws {
        let found = try place(named: "The City College of New York", at: north(of: tapped, metres: 420))
        XCTAssertTrue(GooglePlacesService.resolved(found, matches: "City College of New York", near: tapped))
    }

    func testDistinctiveNameStillRejectedPastAKilometre() throws {
        let found = try place(named: "The City College of New York", at: north(of: tapped, metres: 1_400))
        XCTAssertFalse(GooglePlacesService.resolved(found, matches: "City College of New York", near: tapped))
    }

    /// Right there is not enough on its own: the pharmacy next door is not the bank.
    func testAnUnrelatedNameRightThereIsRejected() throws {
        let found = try place(named: "Duane Reade", at: north(of: tapped, metres: 40))
        XCTAssertFalse(GooglePlacesService.resolved(found, matches: "Chase Bank", near: tapped))
    }

    func testASharedWordRightThereMatches() throws {
        let found = try place(named: "Barclays Center Box Office", at: north(of: tapped, metres: 40))
        XCTAssertTrue(GooglePlacesService.resolved(found, matches: "Barclays Arena", near: tapped))
    }

    func testWholeWordsOnly() {
        XCTAssertFalse(GooglePlacesService.namesAgree("Bar", "Barclays Center"))
        XCTAssertFalse(GooglePlacesService.namesAgree("Art", "Martha's Vineyard"))
        XCTAssertTrue(GooglePlacesService.namesAgree("Dunkin'", "Dunkin' Donuts"))
        XCTAssertTrue(GooglePlacesService.namesAgree("McDonald's", "McDonalds"))
        XCTAssertTrue(GooglePlacesService.namesAgree("City College of New York", "The City College of New York"))
    }

    func testANearbyBarIsNotBarclaysCenter() throws {
        let found = try place(named: "Barclays Center", at: north(of: tapped, metres: 120))
        XCTAssertFalse(GooglePlacesService.resolved(found, matches: "Bar", near: tapped))
    }

    /// No location to check: a short or partial name isn't enough.
    func testWithoutALocationOnlyAStrongNameMatches() throws {
        XCTAssertFalse(GooglePlacesService.resolved(try place(named: "Joe's Pizza Express", at: nil), matches: "Joe's Pizza", near: tapped))
        XCTAssertTrue(GooglePlacesService.resolved(try place(named: "The City College of New York", at: nil),
                                                   matches: "City College of New York", near: tapped))
    }

    /// A match cached under an older, looser rule is checked again, not served.
    func testACachedGenericNameMatchIsNotServed() async throws {
        let corner = CLLocationCoordinate2D(latitude: 40.7359, longitude: -73.9911)
        let wrong = try place(named: "Union Square Barnes & Noble", at: north(of: corner, metres: 40))
        let key = DetailsCache.lookupKey(name: "Union Square Cafe", coordinate: corner)
        await DetailsCache.store(wrong, forKey: key)
        let service = GooglePlacesService(apiKey: "test-key")
        do {
            let served = try await service.details(name: "Union Square Cafe", coordinate: corner)
            XCTAssertNotEqual(served.displayName?.text, "Union Square Barnes & Noble")
        } catch {
            // Not served from the cache: it went on to Google, which a test run never reaches.
        }
    }

    func testGenericWordsAreNotJustNewYorks() {
        XCTAssertFalse(GooglePlacesService.shareAWord("Main Street Bank", "Main Street Bakery"))
        XCTAssertFalse(GooglePlacesService.shareAWord("Chase Bank", "Citi Bank"))
        XCTAssertFalse(GooglePlacesService.shareAWord("Hotel Central", "Hotel Royal"))
    }

    func testAcronymsCount() {
        XCTAssertTrue(GooglePlacesService.shareAWord("BAM Harvey Theater", "BAM"))
        XCTAssertTrue(GooglePlacesService.shareAWord("MoMA Design Store", "The MoMA"))
    }

    func testNamesInOtherScriptsCount() throws {
        XCTAssertTrue(GooglePlacesService.shareAWord("東京タワー メインデッキ", "東京タワー"))
        XCTAssertTrue(GooglePlacesService.shareAWord("鼎泰 本店", "鼎泰"))
        let found = try place(named: "東京タワー展望台", at: north(of: tapped, metres: 30))
        XCTAssertTrue(GooglePlacesService.resolved(found, matches: "東京タワー", near: tapped))
        let other = try place(named: "増上寺", at: north(of: tapped, metres: 30))
        XCTAssertFalse(GooglePlacesService.resolved(other, matches: "東京タワー", near: tapped))
    }

    func testPlaceWithNoCoordinateNeedsItsName() throws {
        // Nothing to check the spot against: the name has to agree instead.
        XCTAssertFalse(GooglePlacesService.resolved(try place(named: "Somewhere", at: nil), matches: "Anything", near: tapped))
        XCTAssertTrue(GooglePlacesService.resolved(try place(named: "Joe's Pizza", at: nil), matches: "Joe's Pizza", near: tapped))
    }

    func testAPlaceWithNoNameIsRejected() throws {
        let found = try place(named: "", at: north(of: tapped, metres: 10))
        XCTAssertFalse(GooglePlacesService.resolved(found, matches: "Chase Bank", near: tapped))
    }

    /// Generic words are no evidence: two places on Union Square share them.
    func testGenericWordsDoNotMakeAMatch() throws {
        let found = try place(named: "Union Square Barnes & Noble", at: north(of: tapped, metres: 50))
        XCTAssertFalse(GooglePlacesService.resolved(found, matches: "Union Square Cafe", near: tapped))
        XCTAssertFalse(GooglePlacesService.shareAWord("Union Square Park", "Union Square Station"))
    }
}
