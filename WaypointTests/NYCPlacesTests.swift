import Testing
@testable import Waypoint

@MainActor
struct NYCPlacesTests {
    @Test func inspectionAddressToCard() async throws {
        let matches = await NYCPlaces.shared.search("The Best Pizzeria & Wings")
        let local = try #require(matches.first { $0.id.hasPrefix("dohmh/") })
        let model = PlaceDetailViewModel()
        await model.load(for: local.result())
        #expect(model.place?.formattedAddress == "90-85 SUTPHIN BOULEVARD")
    }

    @Test func offlineSearchToCard() async throws {
        let matches = await NYCPlaces.shared.search("House of Wax")
        let local = try #require(matches.first)
        #expect(local.id == "node/6680633193")
        #expect(local.wheelchair == nil)
        #expect(local.hours?.contains("16:00") == true)
        let result = local.result()
        let model = PlaceDetailViewModel()
        await model.load(for: result)
        let card = try #require(model.place)
        #expect(card.id == local.id)
        #expect(card.primaryTypeDisplayName?.text == "Bar")
        #expect(card.internationalPhoneNumber == "+17185132547")
        #expect(card.websiteUri == "https://thehouseofwax.com")
        #expect(!card.isFromGoogle)
        #expect(card.currentOpeningHours == nil)
        #expect(result.nycPlace?.hours == local.hours)
    }

    @Test func foursquareViaOvertureToCard() async throws {
        let matches = await NYCPlaces.shared.search("Greenwich Hotel")
        let local = try #require(matches.first)
        #expect(local.id == "overture/9ad9d710-91a6-4e8c-b168-2626848e1fe5")
        let model = PlaceDetailViewModel()
        await model.load(for: local.result())
        let card = try #require(model.place)
        #expect(card.id == local.id)
        #expect(card.internationalPhoneNumber == "+12129418900")
        #expect(card.websiteUri == "http://www.thegreenwichhotel.com")
        #expect(card.currentOpeningHours == nil)
    }

    @Test func clearingQueryDiscardsPendingWork() async throws {
        let model = SearchViewModel()
        model.queryText = "House of Wax"
        model.queryText = ""
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.offlinePlaces.isEmpty)
    }

    @Test func airportAndBoundedCategory() async throws {
        let airport = await NYCPlaces.shared.search("JFK")
        #expect(airport.first?.wheelchair == "yes")
        #expect(airport.first?.id == "way/158042008")
        let cafes = await NYCPlaces.shared.search("cafe brooklyn")
        #expect(cafes.count == 6)
        #expect(Set(cafes.map(\.id)).count == 6)
        #expect(cafes.allSatisfy { $0.borough == "Brooklyn" })
        let invalid = await NYCPlaces.shared.search("\"* ()")
        #expect(invalid.isEmpty)
    }
}
