import Foundation
import Testing
@testable import Waypoint

// Every fixture at one coordinate, under its own name: a sync merge never takes two names for one
// place (`PlaceIdentity.isSameNamedPlace`), so a dentist and a bank in one building are two.
private let oneSpot = (latitude: 40.68, longitude: -73.94)

private func atSpot(_ title: String, id: UUID = UUID(), emoji: String? = nil) -> FavoritePlace {
    FavoritePlace(id: id, title: title, subtitle: "Brooklyn", latitude: oneSpot.latitude, longitude: oneSpot.longitude, emoji: emoji)
}

private func visitAtSpot(_ title: String, minutesAgo: Double, id: UUID = UUID()) -> RecentSearch {
    RecentSearch(
        id: id,
        title: title,
        subtitle: "Brooklyn",
        latitude: oneSpot.latitude,
        longitude: oneSpot.longitude,
        date: Date(timeIntervalSince1970: 1_800_000_000 - minutesAgo * 60)
    )
}

private func snapshot(_ favorites: [FavoritePlace], _ recents: [RecentSearch] = []) -> SyncSnapshot {
    SyncSnapshot(favorites: favorites, recents: recents, updatedAt: .distantPast)
}

struct SyncMergeTests {
    @Test func mergeBaseRoundTripsRevisionAndReadsOlderSnapshots() throws {
        var base = SyncSnapshot.empty
        let legacy = try JSONEncoder().encode(base)
        base.revision = "2026-12-06T04:40:14.123456Z#7"

        let stored = try JSONEncoder().encode(base)
        #expect(try JSONDecoder().decode(SyncSnapshot.self, from: stored).revision == base.revision)
        #expect(try JSONDecoder().decode(SyncSnapshot.self, from: legacy).revision == nil)
    }

    /// Two saved addresses with the same street line in different towns stay two.
    @Test func sameStreetInTwoTownsStaysTwo() {
        let a = FavoritePlace(id: UUID(), title: "100 Main St", subtitle: "", latitude: 40, longitude: -73,
                              isAddress: true, address: "100 Main St, Springfield, NJ")
        let b = FavoritePlace(id: UUID(), title: "100 Main St", subtitle: "", latitude: 41, longitude: -72,
                              isAddress: true, address: "100 Main St, Springfield, MA")
        let merged = SyncSnapshot.merged(local: snapshot([a, b]), remote: snapshot([a, b]), base: snapshot([]))
        #expect(merged.favorites.count == 2)
    }

    /// An older build's copy, without the address fields, doesn't strip them from this device's.
    @Test func anOlderBuildsCopyKeepsTheAddress() {
        let id = UUID()
        let mine = FavoritePlace(id: id, title: "625 Atlantic Ave", subtitle: "", latitude: 40.68, longitude: -73.97,
                                 isAddress: true, address: "625 Atlantic Ave, Brooklyn, NY")
        var old = mine
        old.isAddress = nil
        old.address = nil
        let merged = SyncSnapshot.merged(local: snapshot([mine]), remote: snapshot([old]), base: snapshot([mine]))
        #expect(merged.favorites.first?.isAddress == true)
        #expect(merged.favorites.first?.address == "625 Atlantic Ave, Brooklyn, NY")
    }

    /// Deleted on this device but renamed by an older build elsewhere: the item survives with the
    /// edit, and its address fields come back from the last synced copy.
    @Test func anOlderBuildsEditOfAnItemThisDeviceDroppedKeepsTheAddress() {
        let id = UUID()
        let synced = FavoritePlace(id: id, title: "625 Atlantic Ave", subtitle: "", latitude: 40.68, longitude: -73.97,
                                   isAddress: true, address: "625 Atlantic Ave, Brooklyn, NY")
        var edited = synced
        edited.customTitle = "Barclays"
        edited.isAddress = nil
        edited.address = nil
        let merged = SyncSnapshot.merged(local: snapshot([]), remote: snapshot([edited]), base: snapshot([synced]))
        #expect(merged.favorites.count == 1)
        #expect(merged.favorites.first?.customTitle == "Barclays")
        #expect(merged.favorites.first?.isAddress == true)
        #expect(merged.favorites.first?.address == "625 Atlantic Ave, Brooklyn, NY")
    }

    /// The bug this exists for: phone B adds a favorite and pushes; phone A then edits its own list
    /// and pushes. Whole-snapshot last-writer-wins dropped B's favorite.
    @Test func addOnAnotherDeviceSurvivesLocalPush() {
        let shared = atSpot("Prospect Park")
        let base = snapshot([shared])
        let remote = snapshot([shared, atSpot("Added on phone B")])
        let local = snapshot([shared, atSpot("Added on phone A")])

        let merged = SyncSnapshot.merged(local: local, remote: remote, base: base)

        #expect(merged.favorites.map(\.title) == ["Prospect Park", "Added on phone A", "Added on phone B"])
    }

    @Test func deleteOnAnotherDeviceIsNotResurrected() {
        let kept = atSpot("Kept")
        let deleted = atSpot("Deleted on phone B")
        let base = snapshot([kept, deleted])
        let remote = snapshot([kept])

        let merged = SyncSnapshot.merged(local: base, remote: remote, base: base)

        #expect(merged.favorites.map(\.title) == ["Kept"])
    }

    @Test func localDeleteIsNotUndoneByServerCopy() {
        let kept = atSpot("Kept")
        let deleted = atSpot("Deleted here")
        let base = snapshot([kept, deleted])
        let local = snapshot([kept])

        let merged = SyncSnapshot.merged(local: local, remote: base, base: base)

        #expect(merged.favorites.map(\.title) == ["Kept"])
    }

    @Test func remoteEditIsTakenWhenLocalIsUnchanged() {
        let id = UUID()
        let base = snapshot([atSpot("Cafe", id: id)])
        let remote = snapshot([atSpot("Cafe", id: id, emoji: "☕️")])

        let merged = SyncSnapshot.merged(local: base, remote: remote, base: base)

        #expect(merged.favorites.first?.emoji == "☕️")
    }

    @Test func editWinsOverDeleteOnTheOtherSide() {
        let id = UUID()
        let base = snapshot([atSpot("Cafe", id: id)])
        let local = snapshot([atSpot("Cafe", id: id, emoji: "☕️")])
        let remote = snapshot([])

        let merged = SyncSnapshot.merged(local: local, remote: remote, base: base)

        #expect(merged.favorites.map(\.emoji) == ["☕️"])
    }

    /// A device's first sync has no base; nothing should be read as a deletion, and the same place
    /// saved on both devices (different ids) shouldn't appear twice.
    @Test func firstSyncIsAUnionWithoutDuplicates() {
        let local = snapshot([atSpot("Prospect Park"), atSpot("Only here")])
        let remote = snapshot([atSpot("Prospect Park"), atSpot("Only there")])

        let merged = SyncSnapshot.merged(local: local, remote: remote, base: .empty)

        #expect(merged.favorites.map(\.title) == ["Prospect Park", "Only here", "Only there"])
    }

    @Test func recentsStayNewestFirstDeduplicatedAndCapped() {
        let local = snapshot([], (0..<8).map { visitAtSpot("Local \($0)", minutesAgo: Double($0) * 2) })
        let remote = snapshot([], (0..<8).map { visitAtSpot("Remote \($0)", minutesAgo: Double($0) * 2 + 1) }
            + [visitAtSpot("Local 0", minutesAgo: 30)])

        let merged = SyncSnapshot.merged(local: local, remote: remote, base: .empty)

        #expect(merged.recents.count == RecentSearchesStore.maxCount)
        #expect(merged.recents.map(\.title).prefix(4) == ["Local 0", "Remote 0", "Local 1", "Remote 1"])
        #expect(merged.recents.filter { $0.title == "Local 0" }.count == 1)
        #expect(merged.recents.map(\.date) == merged.recents.map(\.date).sorted(by: >))
    }

    @Test func unchangedSidesReportSameContent() {
        let base = snapshot([atSpot("A")], [visitAtSpot("B", minutesAgo: 1)])

        let merged = SyncSnapshot.merged(local: base, remote: base, base: base)

        #expect(merged.hasSameContent(as: base))
    }

    // MARK: - Several names at one spot

    /// The first sync after an upgrade (no base yet): a dentist, a bank and a café sharing one
    /// building's coordinate all survive, whichever side has them.
    @Test func severalNamesAtOneSpotAllSurviveTheFirstSync() {
        let dentist = atSpot("Dentist"), bank = atSpot("Bank"), cafe = atSpot("Café")
        let merged = SyncSnapshot.merged(local: snapshot([dentist, bank]), remote: snapshot([dentist, bank, cafe]), base: .empty)
        #expect(merged.favorites.map(\.id) == [dentist.id, bank.id, cafe.id])
        // Each side holding a different one, under its own id.
        let other = SyncSnapshot.merged(local: snapshot([dentist]), remote: snapshot([bank, cafe]), base: .empty)
        #expect(other.favorites.map(\.id) == [dentist.id, bank.id, cafe.id])
    }

    /// Deleted elsewhere: the second device, which still has all three, drops only the bank the
    /// first device deleted. Its neighbours at the same coordinate stay.
    @Test func aDeleteElsewhereTakesOnlyThatPlace() {
        let dentist = atSpot("Dentist"), bank = atSpot("Bank"), cafe = atSpot("Café")
        let synced = snapshot([dentist, bank, cafe])
        let afterDelete = snapshot([dentist, cafe])
        let merged = SyncSnapshot.merged(local: synced, remote: afterDelete, base: synced)
        #expect(merged.favorites.map(\.id) == [dentist.id, cafe.id])
        // And the device that deleted it keeps the other two when it next syncs.
        #expect(SyncSnapshot.merged(local: afterDelete, remote: merged, base: afterDelete).favorites.map(\.id)
            == [dentist.id, cafe.id])
    }

    /// The same place under the same name, saved twice (two ids), is one; a Work on the copy
    /// that's dropped moves to the one kept.
    @Test func aCollapsedCopyKeepsItsRole() {
        let mine = atSpot("Office")
        var theirs = atSpot("Office")
        theirs.role = .work
        let merged = SyncSnapshot.merged(local: snapshot([mine]), remote: snapshot([theirs]), base: .empty)
        #expect(merged.favorites.map(\.id) == [mine.id])
        #expect(merged.favorites.first?.role == .work)
        // Another favorite already holds Work: the kept copy doesn't take a second one.
        var elsewhere = FavoritePlace(id: UUID(), title: "Studio", subtitle: "Queens", latitude: 40.74, longitude: -73.92)
        elsewhere.role = .work
        theirs.role = .work
        let withWork = SyncSnapshot.merged(local: snapshot([mine, elsewhere]), remote: snapshot([theirs]), base: .empty)
        #expect(withWork.favorites.filter { $0.role == .work }.map(\.id) == [elsewhere.id])
        // Two copies holding different roles both stay: neither role is lost.
        var home = atSpot("Office")
        home.role = .home
        let both = SyncSnapshot.merged(local: snapshot([home]), remote: snapshot([theirs]), base: .empty)
        #expect(Set(both.favorites.compactMap(\.role)) == [.home, .work])
        // Two dropped copies each holding Work (the devices disagreed on it) don't block each
        // other: one kept copy takes Work, so the role isn't lost.
        let gym = FavoritePlace(id: UUID(), title: "Gym", subtitle: "Queens", latitude: 40.74, longitude: -73.92)
        var gymThere = FavoritePlace(id: UUID(), title: "Gym", subtitle: "Queens", latitude: 40.74, longitude: -73.92)
        gymThere.role = .work
        let disputed = SyncSnapshot.merged(local: snapshot([mine, gym]), remote: snapshot([theirs, gymThere]), base: .empty)
        #expect(disputed.favorites.map(\.id) == [mine.id, gym.id])
        #expect(disputed.favorites.filter { $0.role == .work }.map(\.id) == [mine.id])
    }

    /// Each device made a different place Home (one offline): the merge keeps both edits, but only
    /// the earliest in list order stays Home. Both favorites survive; Work is untouched.
    @Test func twoHomesFromTwoDevicesLeaveOne() {
        let apartment = FavoritePlace(id: UUID(), title: "Apartment", subtitle: "Brooklyn", latitude: 40.68, longitude: -73.94)
        let parents = FavoritePlace(id: UUID(), title: "Parents", subtitle: "Queens", latitude: 40.74, longitude: -73.92)
        var office = FavoritePlace(id: UUID(), title: "Office", subtitle: "Manhattan", latitude: 40.75, longitude: -73.98)
        office.role = .work
        let base = snapshot([apartment, parents, office])
        var homeHere = apartment
        homeHere.role = .home
        var homeThere = parents
        homeThere.role = .home
        let merged = SyncSnapshot.merged(local: snapshot([homeHere, parents, office]),
                                         remote: snapshot([apartment, homeThere, office]), base: base)
        #expect(merged.favorites.map(\.id) == [apartment.id, parents.id, office.id], "every favorite stays")
        #expect(merged.favorites.filter { $0.role == .home }.map(\.id) == [apartment.id], "the earliest keeps Home")
        #expect(merged.favorites.filter { $0.role == .work }.map(\.id) == [office.id])
        // The other device's merge, its list first, keeps the role on its own earliest Home: the
        // same rule either way, and the next sync settles both on one list.
        let theirs = SyncSnapshot.merged(local: snapshot([apartment, homeThere, office]),
                                         remote: snapshot([homeHere, parents, office]), base: base)
        #expect(theirs.favorites.filter { $0.role == .home }.count == 1)
        #expect(SyncSnapshot.oneFavoritePerRole([homeThere, homeHere, office]).map(\.role) == [.home, nil, .work])
    }

    /// Favorites carry no edit time: the kept copy's name, emoji and colour win, but one it lacks
    /// comes from the collapsed copy rather than being lost.
    @Test func aCollapsedCopyKeepsItsDetails() {
        let mine = atSpot("Office")
        var theirs = atSpot("Office", emoji: "🏢")
        theirs.customTitle = "HQ"
        theirs.colorHex = "#FF8800"
        let merged = SyncSnapshot.merged(local: snapshot([mine]), remote: snapshot([theirs]), base: .empty)
        #expect(merged.favorites.map(\.id) == [mine.id])
        #expect(merged.favorites.first?.customTitle == "HQ")
        #expect(merged.favorites.first?.emoji == "🏢")
        #expect(merged.favorites.first?.colorHex == "#FF8800")
        // The kept copy's own values win; only the empty ones are filled.
        var named = atSpot("Office", emoji: "💼")
        named.customTitle = "Work"
        named.colorHex = ""
        let filled = SyncSnapshot.merged(local: snapshot([named]), remote: snapshot([theirs]), base: .empty)
        #expect(filled.favorites.map(\.id) == [named.id])
        #expect(filled.favorites.first?.customTitle == "Work")
        #expect(filled.favorites.first?.emoji == "💼")
        #expect(filled.favorites.first?.colorHex == "#FF8800")
        // Two names are still two places: nothing is copied between them.
        let bank = atSpot("Bank")
        let apart = SyncSnapshot.merged(local: snapshot([bank]), remote: snapshot([theirs]), base: .empty)
        #expect(apart.favorites.map(\.id) == [bank.id, theirs.id])
        #expect(apart.favorites.first?.emoji == nil)
    }

    /// The same name 50 m apart (a geocoder's jitter) is one place; another subtitle there is two.
    @Test func theSameNameNearbyIsOneButAnotherSubtitleIsTwo() {
        let mine = atSpot("Bookshop")
        let jitter = FavoritePlace(id: UUID(), title: "Bookshop", subtitle: "Brooklyn", latitude: oneSpot.latitude + 0.00045,
                                   longitude: oneSpot.longitude)
        let rare = FavoritePlace(id: UUID(), title: "Bookshop", subtitle: "Rare books", latitude: oneSpot.latitude,
                                 longitude: oneSpot.longitude)
        let merged = SyncSnapshot.merged(local: snapshot([mine]), remote: snapshot([jitter, rare]), base: .empty)
        #expect(merged.favorites.map(\.id) == [mine.id, rare.id])
    }

    /// Recents under several names at one spot are several recents.
    @Test func recentsUnderSeveralNamesAtOneSpotAllSurvive() {
        let local = snapshot([], [visitAtSpot("Dentist", minutesAgo: 1), visitAtSpot("Bank", minutesAgo: 3)])
        let remote = snapshot([], [visitAtSpot("Café", minutesAgo: 2)])
        let merged = SyncSnapshot.merged(local: local, remote: remote, base: .empty)
        #expect(merged.recents.map(\.title) == ["Dentist", "Café", "Bank"])
    }
}
