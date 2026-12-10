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

    /// "Bar" is a whole word in no part of "Barclays Center".
    func testAShortNameInsideAWordIsNoMatch() throws {
        XCTAssertFalse(GooglePlacesService.namesAgree("Bar", "Barclays Center"))
        let found = try place(named: "Barclays Center", at: north(of: tapped, metres: 30))
        XCTAssertFalse(GooglePlacesService.resolved(found, matches: "Bar", near: tapped))
        XCTAssertFalse(GooglePlacesService.namesAgree("Cafe Mo", "Cafe Mozart"))
    }

    func testWholeWordsInOrderAgree() {
        XCTAssertTrue(GooglePlacesService.namesAgree("Dunkin'", "Dunkin Donuts"))
        XCTAssertTrue(GooglePlacesService.namesAgree("Joe's Pizza", "Joes Pizza"))
        XCTAssertTrue(GooglePlacesService.namesAgree("McDonald's", "McDonalds"))
        XCTAssertTrue(GooglePlacesService.namesAgree("7-Eleven", "7 Eleven"))
        XCTAssertTrue(GooglePlacesService.namesAgree("Brooklyn Museum", "The Brooklyn Museum"))
        XCTAssertFalse(GooglePlacesService.namesAgree("Pizza Joe's", "Joe's Pizza"))
        XCTAssertTrue(GooglePlacesService.namesAgree("一蘭", "一蘭 新宿店"))
        XCTAssertTrue(GooglePlacesService.namesAgree("一蘭", "一蘭新宿店"))
    }

    /// With no location, one shared word is no evidence ("Joe's Pizza" is not "Joe's Shanghai").
    func testALocationlessResultNeedsTheWholeName() throws {
        XCTAssertFalse(GooglePlacesService.resolved(try place(named: "Joe's Shanghai", at: nil), matches: "Joe's Pizza", near: tapped))
        XCTAssertTrue(GooglePlacesService.resolved(try place(named: "Joe's Pizza Broadway", at: nil), matches: "Joe's Pizza", near: tapped))
    }

    func testCompoundSpellingsAgreeWithoutMatchingInsideAWord() {
        XCTAssertTrue(GooglePlacesService.namesAgree("Wal-Mart", "Walmart Supercenter"))
        XCTAssertTrue(GooglePlacesService.namesAgree("Fed Ex", "FedEx Office"))
        XCTAssertFalse(GooglePlacesService.namesAgree("Bar", "Barclays Center"))
        XCTAssertFalse(GooglePlacesService.namesAgree("Pizza Joe's", "Joe's Pizza"))
    }

    /// A lookup that found nothing isn't paid for again when the card reopens.
    func testAMissIsRememberedForADay() async {
        let key = "test-miss-\(UUID().uuidString)"
        let now = Date()
        let before = await GooglePlacesService.knownNoMatch(key, now: now)
        XCTAssertFalse(before)
        GooglePlacesService.rememberNoMatch(key, now: now)
        let within = await GooglePlacesService.knownNoMatch(key, now: now.addingTimeInterval(3600))
        XCTAssertTrue(within)
        let after = await GooglePlacesService.knownNoMatch(key, now: now.addingTimeInterval(GooglePlacesService.noMatchLifetime + 1))
        XCTAssertFalse(after)
    }

    /// On the spot, a name in another script or a short leading brand still matches.
    func testCrossScriptAndShortBrandsMatchOnTheSpot() {
        XCTAssertTrue(GooglePlacesService.differentScripts("東京タワー", "Tokyo Tower"))
        XCTAssertFalse(GooglePlacesService.differentScripts("Joe's", "Joe Allen"))
        XCTAssertTrue(GooglePlacesService.differentScripts("Musée du Louvre", "ルーヴル美術館"))
        XCTAssertTrue(GooglePlacesService.shortNameLeads("BP", "BP Gas Station"))
        XCTAssertTrue(GooglePlacesService.shortNameLeads("76 Gas Station", "76"))
        XCTAssertFalse(GooglePlacesService.shortNameLeads("TD", "Chase Bank"))
    }

    /// Details asks in the phone's language, so Google's name is in the map's language. Through
    /// the proxy, as the body's `languageCode` (on its Details allowlist).
    func testDetailsAsksInThePhonesLanguage() throws {
        XCTAssertEqual(GooglePlacesService.detailsLanguage("es-MX"), "es-MX")
        XCTAssertNil(GooglePlacesService.detailsLanguage(nil))
        XCTAssertNil(GooglePlacesService.detailsLanguage(""))
        let proxy = GoogleProxy(baseURL: URL(string: "https://proj.supabase.co/functions/v1/google")!, anonKey: "anon",
                                accessToken: { nil }, installID: { "install" })
        let request = try proxy.request(for: .placeDetails(id: "ChIJabcdefghij", fieldMask: "id", languageCode: "es-MX"), bearer: nil)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(body["languageCode"] as? String, "es-MX")
        let plain = try proxy.request(for: .placeDetails(id: "ChIJabcdefghij", fieldMask: "id"), bearer: nil)
        let plainBody = try XCTUnwrap(JSONSerialization.jsonObject(with: plain.httpBody ?? Data()) as? [String: Any])
        XCTAssertNil(plainBody["languageCode"])
        // Extensions dropped as the server does; anything else isn't sent.
        XCTAssertEqual(GoogleProxy.languageTag("en-US-u-mu-celsius"), "en-US")
        XCTAssertEqual(GoogleProxy.languageTag("zh-Hans-CN"), "zh-Hans-CN")
        XCTAssertNil(GoogleProxy.languageTag("e"))
        XCTAssertNil(GoogleProxy.languageTag("en US"))
    }

    /// A caller that stops waiting no longer counts, so the lookup can skip its paid Details call.
    func testACancelledCallerLeavesTheSharedLookup() async throws {
        let lookups = InFlight<Int>()
        let gate = AsyncGate()
        let started = AsyncGate()
        let caller = Task { try await lookups.run("k") { await started.open(); await gate.wait(); return 1 } }
        await started.wait()
        let joined = await lookups.callers("k")
        XCTAssertEqual(joined, 1)
        caller.cancel()
        while await lookups.callers("k") > 0 { await Task.yield() }
        await gate.open()
        _ = try? await caller.value
    }

    func testAnApostropheSplitsNoWord() {
        XCTAssertTrue(GooglePlacesService.shareAWord("Joe's Diner", "Joes Pizza"), "joes is joes either way")
        XCTAssertFalse(GooglePlacesService.shareAWord("Joe's Diner", "Joe Allen"))
    }

    /// Two asks for the same place while its lookup is out pay for one.
    func testConcurrentLookupsOfOnePlaceShareOneRequest() async throws {
        let lookups = InFlight<Int>()
        let calls = CallCount()
        let gate = AsyncGate()
        async let first = lookups.run("k") { await calls.bump(); await gate.wait(); return 7 }
        while await calls.value == 0 { await Task.yield() }
        async let second = lookups.run("k") { await calls.bump(); return 8 }
        // The second caller has joined before the first finishes.
        while await lookups.callers("k") < 2 { await Task.yield() }
        await gate.open()
        let (a, b) = try await (first, second)
        XCTAssertEqual(a, 7)
        XCTAssertEqual(b, 7)
        let count = await calls.value
        XCTAssertEqual(count, 1)
        // Once it's done, a new ask runs again (the cache or the remembered miss answers first).
        let again = try await lookups.run("k") { await calls.bump(); return 9 }
        XCTAssertEqual(again, 9)
    }
}

private actor CallCount {
    private(set) var value = 0
    func bump() { value += 1 }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
