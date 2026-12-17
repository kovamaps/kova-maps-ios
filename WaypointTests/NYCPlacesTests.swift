import Foundation
import Testing
@testable import Waypoint

@MainActor
struct NYCPlacesTests {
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
        #expect(local.phone == "+17185132547")
        #expect(card.internationalPhoneNumber == "+1 718-513-2547")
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
        #expect(local.phone == "+12129418900")
        #expect(card.internationalPhoneNumber == "+1 212-941-8900")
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

    @Test func attributionDateComesFromTheData() throws {
        let date = try #require(NYCPlaces.snapshotDate)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        #expect(parts.year == 2026 && parts.month == 12 && parts.day == 12)
        #expect(NYCPlaces.attribution.hasPrefix("© OpenStreetMap contributors · ODbL · "))
        #expect(NYCPlaces.snapshotDate(userVersion: 1) == nil)
        #expect(NYCPlaces.snapshotDate(userVersion: 20261332) == nil)
    }

    @Test func phoneIsLaidOutForReading() {
        func place(_ phone: String?) -> NYCPlace {
            NYCPlace(id: "node/1", latitude: 40.7, longitude: -74, borough: "Manhattan", name: "A",
                     category: "cafe", hours: nil, phone: phone, website: nil, wheelchair: nil)
        }
        #expect(place("+12125550123").displayPhone == "+1 212-555-0123")
        #expect(place(nil).displayPhone == nil)
        #expect(place("+4420").displayPhone == "+4420")
        // The card's Call button dials the laid-out number.
        #expect(RemoteConfig.webURL("+1 212-555-0123", purpose: .phone)?.absoluteString == "tel:+12125550123")
    }
}
