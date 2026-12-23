import CoreLocation
import MapKit
import Testing
@testable import Waypoint

/// Stands in for `NSUbiquitousKeyValueStore` in tests — same `KeyValueStore` contract, no iCloud
/// account or entitlement needed to exercise the persistence/reload logic.
private final class InMemoryKeyValueStore: KeyValueStore {
    private var storage: [String: Data] = [:]

    func data(forKey defaultName: String) -> Data? {
        storage[defaultName]
    }

    func set(_ value: Any?, forKey defaultName: String) {
        storage[defaultName] = value as? Data
    }
}

private func makeResult(title: String, latitude: Double = 37.0, longitude: Double = -122.0) -> SearchResult {
    let mapItem = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude)))
    mapItem.name = title
    return SearchResult(mapItem: mapItem)
}

/// Each distinct place gets its own spot, so the fixtures don't lean on how the star tells
/// places apart (`PlaceIdentity.starMatch`, tested in `UserDataScopeTests`).
struct FavoritesStoreTests {
    @Test func savedBikeStationReopensLocallyAfterReload() throws {
        let backing = InMemoryKeyValueStore()
        let place = makeResult(title: "Bike share · Broadway & W 25 St", latitude: 40.742, longitude: -73.989)
        var dock = place
        dock.isBikeStation = true
        FavoritesStore(store: backing).toggle(dock)
        let reloaded = FavoritesStore(store: backing)
        let favorite = try #require(reloaded.favorites.first)
        #expect(SearchViewModel.reopened(favorite).isBikeStation)
        #expect(favorite.withNewID().isBikeStation == true)
        #expect(reloaded.isFavorite(dock))
        #expect(!reloaded.isFavorite(place))
    }

    /// Looked up by name, a saved restroom came back as some other business.
    @Test func savedFacilityReopensAsOneAfterReload() throws {
        let backing = InMemoryKeyValueStore()
        var gate = makeResult(title: "C102", latitude: 40.696, longitude: -74.177)
        gate.isFacility = true
        FavoritesStore(store: backing).toggle(gate)
        let favorite = try #require(FavoritesStore(store: backing).favorites.first)
        #expect(SearchViewModel.reopened(favorite).isFacility)
        #expect(favorite.withNewID().isFacility == true)
        #expect(SearchViewModel.reopened(FavoritePlace(collectionPlace: gate)).isFacility)
    }

    @Test func homeAndWorkAreExclusiveAndLeadTheList() {
        let backing = InMemoryKeyValueStore()
        let store = FavoritesStore(store: backing)
        store.toggle(makeResult(title: "Gym", latitude: 37.00))
        store.toggle(makeResult(title: "Apartment", latitude: 37.01))
        store.toggle(makeResult(title: "Office", latitude: 37.02))
        let apartment = store.favorites[1]
        let office = store.favorites[2]

        store.setRole(.home, for: apartment)
        store.setRole(.work, for: office)
        #expect(store.favorite(with: .home)?.title == "Apartment")
        #expect(store.favorite(with: .work)?.title == "Office")
        #expect(store.orderedFavorites.map(\.title) == ["Apartment", "Office", "Gym"])

        // Moving Home onto another place takes it off the old one; nothing ends up with two.
        store.setRole(.home, for: store.favorites[0])
        #expect(store.favorite(with: .home)?.title == "Gym")
        #expect(store.favorites.filter { $0.role == .home }.count == 1)

        store.setRole(.work, for: nil)
        #expect(store.favorite(with: .work) == nil)

        // Survives a reload, and old favorites without the field decode as plain favorites.
        let reloaded = FavoritesStore(store: backing)
        #expect(reloaded.favorite(with: .home)?.title == "Gym")
        #expect(reloaded.favorites.first { $0.title == "Office" }?.role == nil)
    }

    @Test func editSheetSaveCanAssignRole() {
        let store = FavoritesStore(store: InMemoryKeyValueStore())
        store.toggle(makeResult(title: "Apartment", latitude: 37.01))
        store.toggle(makeResult(title: "Parents", latitude: 37.03))
        store.setRole(.home, for: store.favorites[0])
        store.update(store.favorites[1], title: "Mom & Dad", emoji: nil, colorHex: nil, role: .home)
        #expect(store.favorite(with: .home)?.displayTitle == "Mom & Dad")
        #expect(store.favorites[0].role == nil)
    }

    @Test func toggleAddsAndPersistsAcrossInstances() {
        let backing = InMemoryKeyValueStore()
        let store = FavoritesStore(store: backing)
        store.toggle(makeResult(title: "Blue Bottle Coffee"))
        #expect(store.favorites.count == 1)

        // A second store instance sharing the same backing store (as two devices would via
        // iCloud) should pick up what the first one wrote.
        let reloaded = FavoritesStore(store: backing)
        #expect(reloaded.favorites.map(\.title) == ["Blue Bottle Coffee"])
    }

    @Test func toggleTwiceRemoves() {
        let store = FavoritesStore(store: InMemoryKeyValueStore())
        let result = makeResult(title: "Tartine Bakery")
        store.toggle(result)
        store.toggle(result)
        #expect(store.favorites.isEmpty)
    }

    @Test func remove() throws {
        let store = FavoritesStore(store: InMemoryKeyValueStore())
        store.toggle(makeResult(title: "Tartine Bakery"))
        let favorite = try #require(store.favorites.first)
        store.remove(favorite)
        #expect(store.favorites.isEmpty)
    }

    @Test func updateSetsCustomTitleEmojiAndColorAndPersists() throws {
        let backing = InMemoryKeyValueStore()
        let store = FavoritesStore(store: backing)
        store.toggle(makeResult(title: "Whole Foods Market"))
        let favorite = try #require(store.favorites.first)

        store.update(favorite, title: "Groceries", emoji: "🛒", colorHex: "#FF8800")

        let updated = try #require(store.favorites.first)
        #expect(updated.displayTitle == "Groceries")
        #expect(updated.title == "Whole Foods Market", "the real place name must survive a rename — it's what place lookups search by")
        #expect(updated.emoji == "🛒")
        #expect(updated.colorHex == "#FF8800")

        // Should sync like any other write.
        let reloaded = FavoritesStore(store: backing)
        #expect(reloaded.favorites.first?.displayTitle == "Groceries")
    }

    @Test func updateWithBlankOrUnchangedTitleClearsOverride() throws {
        let store = FavoritesStore(store: InMemoryKeyValueStore())
        store.toggle(makeResult(title: "Whole Foods Market"))
        let favorite = try #require(store.favorites.first)

        store.update(favorite, title: "Groceries", emoji: nil, colorHex: nil)
        let renamed = try #require(store.favorites.first)
        #expect(renamed.customTitle == "Groceries")

        store.update(renamed, title: "  ", emoji: nil, colorHex: nil)
        let cleared = try #require(store.favorites.first)
        #expect(cleared.customTitle == nil)
        #expect(cleared.displayTitle == "Whole Foods Market")
    }
}

extension FavoritesStoreTests {
    /// A lit star unsaves a plain favorite at once, but one holding Home or Work or a custom name
    /// waits on a confirmation: nothing changes until the favorite asked about is removed.
    @Test func unsavingHomeOrACustomNameNeedsAConfirmation() throws {
        let store = FavoritesStore(store: InMemoryKeyValueStore())
        let gym = makeResult(title: "Gym", latitude: 37.00)
        let apartment = makeResult(title: "Apartment", latitude: 37.01)
        let cafe = makeResult(title: "Cafe", latitude: 37.02)
        for result in [gym, apartment, cafe] { #expect(store.toggleUnlessConfirming(result) == nil, "saving never asks") }
        store.setRole(.home, for: store.favorites[1])
        store.update(store.favorites[2], title: "Gate 40", emoji: nil, colorHex: nil)

        #expect(store.toggleUnlessConfirming(gym) == nil)
        #expect(!store.isFavorite(gym), "a plain favorite unsaves at once")

        let home = try #require(store.toggleUnlessConfirming(apartment))
        #expect(home.role == .home)
        #expect(store.isFavorite(apartment), "not unsaved before the confirmation")
        let named = try #require(store.toggleUnlessConfirming(cafe))
        #expect(named.customTitle == "Gate 40")
        #expect(store.favorites.count == 2)

        // Confirmed: exactly that one goes.
        store.remove(home)
        #expect(!store.isFavorite(apartment))
        #expect(store.favorite(with: .home) == nil)
        #expect(store.isFavorite(cafe))

        var plain = try #require(store.favorites.first)
        #expect(FavoritesStore.unsavingNeedsConfirmation(plain))
        plain.customTitle = "  "
        #expect(!FavoritesStore.unsavingNeedsConfirmation(plain), "a blank name is no name")
        plain.role = .work
        #expect(FavoritesStore.unsavingNeedsConfirmation(plain))
    }
}

struct RecentSearchesStoreTests {
    @Test func addPersistsAcrossInstances() {
        let backing = InMemoryKeyValueStore()
        let store = RecentSearchesStore(store: backing)
        store.add(makeResult(title: "Golden Gate Park"))

        let reloaded = RecentSearchesStore(store: backing)
        #expect(reloaded.recents.map(\.title) == ["Golden Gate Park"])
    }

    /// The phone's search and the car's Recents each hold a store: a place searched on the
    /// phone shows in the car's list without reconnecting.
    @Test func liveInstanceSeesAnotherInstancesAdd() {
        let backing = InMemoryKeyValueStore()
        let car = RecentSearchesStore(store: backing)
        let phone = RecentSearchesStore(store: backing)
        phone.add(makeResult(title: "Work"))
        #expect(car.recents.map(\.title) == ["Work"])
        // A store on other storage is left alone.
        let other = RecentSearchesStore(store: InMemoryKeyValueStore())
        #expect(other.recents.isEmpty)
    }

    @Test func capsAtTenMostRecentFirst() {
        let store = RecentSearchesStore(store: InMemoryKeyValueStore())
        for i in 0..<12 {
            store.add(makeResult(title: "Place \(i)"))
        }
        #expect(store.recents.count == 10)
        #expect(store.recents.first?.title == "Place 11")
    }

    @Test func reAddingMovesToFrontWithoutDuplicating() {
        let store = RecentSearchesStore(store: InMemoryKeyValueStore())
        store.add(makeResult(title: "A"))
        store.add(makeResult(title: "B"))
        store.add(makeResult(title: "A"))
        #expect(store.recents.map(\.title) == ["A", "B"])
    }
}
