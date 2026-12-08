import Foundation
import Testing
@testable import Waypoint

// Each title at its own spot (`spot`, SecurityHardeningTests.swift): the merge keeps one per place
// (`PlaceIdentity.isSameSavedPlace`), and two names at one spot are one place.
private func favorite(_ title: String, id: UUID = UUID(), emoji: String? = nil) -> FavoritePlace {
    let at = spot(title)
    return FavoritePlace(id: id, title: title, subtitle: "Brooklyn", latitude: at.latitude, longitude: at.longitude, emoji: emoji)
}

private func recent(_ title: String, minutesAgo: Double, id: UUID = UUID()) -> RecentSearch {
    let at = spot(title)
    return RecentSearch(
        id: id,
        title: title,
        subtitle: "Brooklyn",
        latitude: at.latitude,
        longitude: at.longitude,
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
        let shared = favorite("Prospect Park")
        let base = snapshot([shared])
        let remote = snapshot([shared, favorite("Added on phone B")])
        let local = snapshot([shared, favorite("Added on phone A")])

        let merged = SyncSnapshot.merged(local: local, remote: remote, base: base)

        #expect(merged.favorites.map(\.title) == ["Prospect Park", "Added on phone A", "Added on phone B"])
    }

    @Test func deleteOnAnotherDeviceIsNotResurrected() {
        let kept = favorite("Kept")
        let deleted = favorite("Deleted on phone B")
        let base = snapshot([kept, deleted])
        let remote = snapshot([kept])

        let merged = SyncSnapshot.merged(local: base, remote: remote, base: base)

        #expect(merged.favorites.map(\.title) == ["Kept"])
    }

    @Test func localDeleteIsNotUndoneByServerCopy() {
        let kept = favorite("Kept")
        let deleted = favorite("Deleted here")
        let base = snapshot([kept, deleted])
        let local = snapshot([kept])

        let merged = SyncSnapshot.merged(local: local, remote: base, base: base)

        #expect(merged.favorites.map(\.title) == ["Kept"])
    }

    @Test func remoteEditIsTakenWhenLocalIsUnchanged() {
        let id = UUID()
        let base = snapshot([favorite("Cafe", id: id)])
        let remote = snapshot([favorite("Cafe", id: id, emoji: "☕️")])

        let merged = SyncSnapshot.merged(local: base, remote: remote, base: base)

        #expect(merged.favorites.first?.emoji == "☕️")
    }

    @Test func editWinsOverDeleteOnTheOtherSide() {
        let id = UUID()
        let base = snapshot([favorite("Cafe", id: id)])
        let local = snapshot([favorite("Cafe", id: id, emoji: "☕️")])
        let remote = snapshot([])

        let merged = SyncSnapshot.merged(local: local, remote: remote, base: base)

        #expect(merged.favorites.map(\.emoji) == ["☕️"])
    }

    /// A device's first sync has no base; nothing should be read as a deletion, and the same place
    /// saved on both devices (different ids) shouldn't appear twice.
    @Test func firstSyncIsAUnionWithoutDuplicates() {
        let local = snapshot([favorite("Prospect Park"), favorite("Only here")])
        let remote = snapshot([favorite("Prospect Park"), favorite("Only there")])

        let merged = SyncSnapshot.merged(local: local, remote: remote, base: .empty)

        #expect(merged.favorites.map(\.title) == ["Prospect Park", "Only here", "Only there"])
    }

    @Test func recentsStayNewestFirstDeduplicatedAndCapped() {
        let local = snapshot([], (0..<8).map { recent("Local \($0)", minutesAgo: Double($0) * 2) })
        let remote = snapshot([], (0..<8).map { recent("Remote \($0)", minutesAgo: Double($0) * 2 + 1) }
            + [recent("Local 0", minutesAgo: 30)])

        let merged = SyncSnapshot.merged(local: local, remote: remote, base: .empty)

        #expect(merged.recents.count == RecentSearchesStore.maxCount)
        #expect(merged.recents.map(\.title).prefix(4) == ["Local 0", "Remote 0", "Local 1", "Remote 1"])
        #expect(merged.recents.filter { $0.title == "Local 0" }.count == 1)
        #expect(merged.recents.map(\.date) == merged.recents.map(\.date).sorted(by: >))
    }

    @Test func unchangedSidesReportSameContent() {
        let base = snapshot([favorite("A")], [recent("B", minutesAgo: 1)])

        let merged = SyncSnapshot.merged(local: base, remote: base, base: base)

        #expect(merged.hasSameContent(as: base))
    }
}
