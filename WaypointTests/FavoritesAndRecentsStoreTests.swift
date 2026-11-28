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

struct FavoritesStoreTests {
    @Test func homeAndWorkAreExclusiveAndLeadTheList() {
        let backing = InMemoryKeyValueStore()
        let store = FavoritesStore(store: backing)
        store.toggle(makeResult(title: "Gym"))
        store.toggle(makeResult(title: "Apartment"))
        store.toggle(makeResult(title: "Office"))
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

    /// Settings sets Home to a searched address without saving it first; changing it moves the
    /// role, an address already saved is reused, and it reaches iCloud and the next launch.
    @Test func homeCanBeSetFromAnAddressWithoutSavingItFirst() {
        let backing = InMemoryKeyValueStore()
        let store = FavoritesStore(store: backing)
        var pushes = 0
        store.onChange = { pushes += 1 }
        store.setRole(.home, title: "1 Infinite Loop", subtitle: "Cupertino, CA", latitude: 37.33, longitude: -122.03)
        #expect(store.favorite(with: .home)?.title == "1 Infinite Loop")
        #expect(store.favorites.count == 1)
        #expect(pushes >= 1)

        store.toggle(makeResult(title: "Office", latitude: 37.4, longitude: -122.1))
        let office = store.favorites[1]
        store.setRole(.home, title: office.title, subtitle: office.subtitle, latitude: office.latitude, longitude: office.longitude)
        #expect(store.favorites.count == 2)
        #expect(store.favorite(with: .home)?.id == office.id)
        #expect(store.favorites.filter { $0.role == .home }.count == 1)

        store.setRole(.home, for: nil)
        #expect(store.favorite(with: .home) == nil)
        store.setRole(.work, title: "HQ", subtitle: "", latitude: 1, longitude: 2)
        #expect(FavoritesStore(store: backing).favorite(with: .work)?.title == "HQ")
    }

    @Test func editSheetSaveCanAssignRole() {
        let store = FavoritesStore(store: InMemoryKeyValueStore())
        store.toggle(makeResult(title: "Apartment"))
        store.toggle(makeResult(title: "Parents"))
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
