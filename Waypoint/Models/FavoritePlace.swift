import CoreLocation
import Foundation

struct FavoritePlace: Identifiable, Codable, Hashable {
    let id: UUID
    let title: String
    let subtitle: String
    let latitude: Double
    let longitude: Double
    /// User-chosen overrides, all nil until someone edits the favorite. Optional (rather than
    /// re-deriving a default at save time) so old-format decoded favorites — saved before this
    /// existed — just fall back to the same auto-derived look they always had.
    var customTitle: String? = nil
    var emoji: String? = nil
    var colorHex: String? = nil
    /// Home or Work, the two places Siri, CarPlay and the home sheet can reach without a search.
    /// At most one favorite holds each; `FavoritesStore.setRole` keeps that true.
    var role: Role? = nil
    /// Saved from a tapped building's address card: reopens as one, with no Google lookup.
    /// Optional, so favorites saved before it (and other devices' older builds) still decode.
    var isAddress: Bool? = nil
    /// A saved address's full address (street, city and the rest): its card's street line when
    /// it reopens, and what tells "100 Main St" in one city from the same in another.
    var address: String? = nil
    /// Reopen a saved dock locally, even after a sync or relaunch.
    var isBikeStation: Bool? = nil
    /// A saved gate or restroom reopens as part of its building (`SearchResult.isFacility`).
    var isFacility: Bool? = nil

    enum Role: String, Codable, CaseIterable, Identifiable {
        case home, work

        var id: String { rawValue }

        var title: String {
            switch self {
            case .home: "Home"
            case .work: "Work"
            }
        }

        var symbol: String {
            switch self {
            case .home: "house.fill"
            case .work: "briefcase.fill"
            }
        }
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var displayTitle: String {
        guard let customTitle, !customTitle.isEmpty else { return title }
        return customTitle
    }

    /// What makes two favorites the same place: the rule the app uses everywhere
    /// (`PlaceIdentity`), so an import never takes one saved place for another.
    var identity: PlaceIdentity {
        PlaceIdentity(title: title, subtitle: subtitle, isAddress: isAddress == true, address: address,
                      latitude: latitude, longitude: longitude, isBikeStation: isBikeStation == true)
    }

    /// The same saved place (`PlaceIdentity.isSameSavedPlace`): the strict rule, or two addresses
    /// at one spot whose full addresses don't disagree (the geocoder renaming one building).
    func isSamePlace(as other: FavoritePlace) -> Bool { identity.isSameSavedPlace(as: other.identity) }

    /// Two addresses at one spot under any name (`PlaceIdentity.isSameAddressSpot`): what a guest
    /// import's skip adds to the strict rule. Never two businesses.
    func isSameAddressSpot(as other: FavoritePlace) -> Bool { identity.isSameAddressSpot(as: other.identity) }

    /// The one entry of `favorites` this guest copy is at the same spot as (`isSameAddressSpot`),
    /// or nil when there is none or more than one could be meant. The only way the guest import's
    /// same-spot path (its skip, `SyncCoordinator.kept`, `conflicting` and "Use This Phone's
    /// Version") picks a favorite, so all of them pick the same one. Among the entries at the
    /// spot: the one whose full address equals this one's (when this one has one), then the one
    /// shown under this one's name, then the only one. Anything else is ambiguous: an unknown
    /// full address agrees with "100 Main St" and "102 Main St" seven metres apart, and renaming
    /// the wrong one would change a favorite nobody picked. An ambiguous copy falls back to the
    /// strict rule: the import adds it as its own favorite.
    func sameSpotMatchIndex(in favorites: [FavoritePlace]) -> Int? {
        var candidates = favorites.indices.filter { favorites[$0].isSameAddressSpot(as: self) }
        if let address, !address.isEmpty {
            let sameAddress = candidates.filter { favorites[$0].address == address }
            if !sameAddress.isEmpty { candidates = sameAddress }
        }
        let sameName = candidates.filter { favorites[$0].displayTitle == displayTitle }
        if !sameName.isEmpty { candidates = sameName }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// The favorite `sameSpotMatchIndex(in:)` picks.
    func sameSpotMatch(in favorites: [FavoritePlace]) -> FavoritePlace? {
        sameSpotMatchIndex(in: favorites).map { favorites[$0] }
    }

    /// Which account favorite (by id) each guest copy (by id) a guest import skipped at one spot
    /// was matched to (`FavoritesStore.merging`). The import resolves the match against the
    /// account's list before it, so a guest copy added beside it (a Home at the same door) can't
    /// make it ambiguous afterwards.
    typealias SpotMatches = [UUID: UUID]

    /// `sameSpotMatchIndex(in:)`, but for a guest copy the import recorded a match for
    /// (`recorded`), that favorite while it is still at this one's spot, else none: never another
    /// one, so nothing the import didn't pick is named or renamed. Without a recorded match, as
    /// `sameSpotMatchIndex(in:)`.
    func sameSpotMatchIndex(in favorites: [FavoritePlace], recorded: SpotMatches) -> Int? {
        guard let id = recorded[self.id] else { return sameSpotMatchIndex(in: favorites) }
        return favorites.firstIndex { $0.id == id && $0.isSameAddressSpot(as: self) }
    }

    /// The favorite `sameSpotMatchIndex(in:recorded:)` picks.
    func sameSpotMatch(in favorites: [FavoritePlace], recorded: SpotMatches) -> FavoritePlace? {
        sameSpotMatchIndex(in: favorites, recorded: recorded).map { favorites[$0] }
    }

    /// The same place by the strict rule (`PlaceIdentity.isSameNamedPlace`): what a sync merge
    /// collapses and an import skips. Two names, or an empty subtitle and a filled one, are never
    /// one place here.
    func isSameNamedPlace(as other: FavoritePlace) -> Bool { identity.isSameNamedPlace(as: other.identity) }

    /// This favorite with any custom title, emoji or colour it lacks (nil or empty) taken from
    /// `dropped`, a copy of the same place collapsed into it or skipped by an import. Its own
    /// values always win.
    func fillingDetails(from dropped: FavoritePlace) -> FavoritePlace {
        func missing(_ value: String?) -> Bool { value?.isEmpty ?? true }
        var filled = self
        if missing(filled.customTitle), !missing(dropped.customTitle) { filled.customTitle = dropped.customTitle }
        if missing(filled.emoji), !missing(dropped.emoji) { filled.emoji = dropped.emoji }
        if missing(filled.colorHex), let color = dropped.customColorHex { filled.colorHex = color }
        return filled
    }

    /// This favorite with each custom name, emoji or colour `other` has (not empty) in place of
    /// its own: what "Use This Phone's Version" does to the account's copy of a guest favorite
    /// whose details conflict (`SyncCoordinator.useGuestDetails`). Afterwards it holds them all
    /// (`holdsDetails`).
    func takingDetails(from other: FavoritePlace) -> FavoritePlace {
        var taken = self
        if let title = other.customTitle, !title.isEmpty { taken.customTitle = title }
        if let emoji = other.emoji, !emoji.isEmpty { taken.emoji = emoji }
        if let color = other.customColorHex { taken.colorHex = color }
        return taken
    }

    /// The colour the person chose: nil when there is none, or when it is only the default tint
    /// its title gets anyway (`PlaceCategoryIcon.isDefaultColor`) in light or dark mode. The edit
    /// sheet used to save that default whenever it was saved, so two copies of one untouched
    /// favorite can hold the light and the dark hex: neither is a colour anyone picked.
    var customColorHex: String? {
        guard let colorHex, !colorHex.isEmpty, !PlaceCategoryIcon.isDefaultColor(colorHex, for: title) else { return nil }
        return colorHex
    }

    /// Whether this favorite carries every custom name, emoji and colour `other` has: each of
    /// `other`'s is empty or equal to this one's. A colour that is only the title's default
    /// (`customColorHex`) counts as none. What lets a guest import clear a guest copy the strict
    /// rule skipped (`SyncCoordinator.kept`): one whose own detail conflicts stays.
    func holdsDetails(of other: FavoritePlace) -> Bool {
        func holds(_ mine: String?, _ theirs: String?) -> Bool { (theirs?.isEmpty ?? true) || mine == theirs }
        return holds(customTitle, other.customTitle) && holds(emoji, other.emoji)
            && holds(customColorHex, other.customColorHex)
    }

    /// Whether this favorite is `other`, an address at one spot the strict rule doesn't match
    /// (`isSameAddressSpot`), shown under `other`'s name with every detail it has: what lets a
    /// guest import clear such a copy (`SyncCoordinator.kept`). Callers ask it only of `other`'s
    /// `sameSpotMatch`. The full address `other` has must be this one's, so a copy whose address
    /// the account lacks isn't cleared before the account has it (`fillingAddress`). The colour is
    /// compared as stored: the two copies' titles differ, so each one's default tint does too
    /// ("10 Parkway Dr" green, "10 Pkwy Dr" pink), and judging the colour taken from `other` by
    /// this one's title (`customColorHex`) would count it as none and never hold it.
    func holdsAtSameSpot(_ other: FavoritePlace) -> Bool {
        func holds(_ mine: String?, _ theirs: String?) -> Bool { (theirs?.isEmpty ?? true) || mine == theirs }
        return isSameAddressSpot(as: other) && displayTitle == other.displayTitle && holds(address, other.address)
            && holds(customTitle, other.customTitle) && holds(emoji, other.emoji)
            && holds(colorHex, other.customColorHex)
    }

    /// This favorite with the full address `other` has when its own is unknown (nil): what a guest
    /// import gives the account's copy of a guest address it skipped at one spot under the same
    /// shown name (`FavoritesStore.merging`), so taking the guest copy off loses nothing, and what
    /// "Use This Phone's Version" gives one under another name (`takingDetailsAtSameSpot`). Only an
    /// address whose full address is unknown takes one: two that differ (an empty one included,
    /// as `isSameAddressSpot` reads it) aren't one spot.
    func fillingAddress(from other: FavoritePlace) -> FavoritePlace {
        var filled = self
        if filled.address == nil, let address = other.address, !address.isEmpty { filled.address = address }
        return filled
    }

    /// `takingDetails(from:)` for `other`, an address at this one's spot under another name
    /// (its `sameSpotMatch`): also takes the name `other` is shown under and a full address this
    /// one lacks, so afterwards it holds `other` (`holdsAtSameSpot`). Only when the person chose
    /// the guest copy's version. Its colour is judged by `other`'s own title (`customColorHex`).
    func takingDetailsAtSameSpot(from other: FavoritePlace) -> FavoritePlace {
        var taken = takingDetails(from: other).fillingAddress(from: other)
        if taken.displayTitle != other.displayTitle { taken.customTitle = other.displayTitle }
        return taken
    }

    /// This exact place: what lets an import clear a guest copy (`PlaceIdentity.isExactly`).
    func isExactly(_ other: FavoritePlace) -> Bool { identity.isExactly(other.identity) }

    /// This favorite under a new id, the rest unchanged: a copy kept beside the original when the
    /// two hold different roles (`FavoritesStore.merging`), so one id never names two entries.
    func withNewID() -> FavoritePlace {
        FavoritePlace(id: UUID(), title: title, subtitle: subtitle, latitude: latitude, longitude: longitude,
                      customTitle: customTitle, emoji: emoji, colorHex: colorHex, role: role,
                      isAddress: isAddress, address: address, isBikeStation: isBikeStation, isFacility: isFacility)
    }

    /// This exact place with the same details the person gave it (name, emoji, colour). What lets
    /// an import clear a guest copy: one renamed or recoloured on either side since stays. Home and
    /// Work aren't compared, because an import drops a role the account already has.
    func isExactlyWithSameDetails(_ other: FavoritePlace) -> Bool {
        isExactly(other) && customTitle == other.customTitle && emoji == other.emoji && colorHex == other.colorHex
    }
}

/// When two saved places are the same place. Two rules, by what a mistake would cost:
///
/// - **Strict** (`isSameNamedPlace`), for everything that drops or merges data: the sync collapse
///   (`SyncSnapshot.collapsingFavorites`), the recents merge (sync and import), and the legacy and
///   guest imports' skip (`FavoritesStore.merging`). The same kind and title, equal subtitles (an
///   empty one never equals a filled one), equal full addresses, and within `sameAddressWithin`
///   (or no position on either). The names, subtitles and full addresses must be equal, not
///   merely compatible. The distance still isn't transitive (three copies 90 m apart in a row:
///   the first and the last are 180 m apart), so a list is never collapsed pair by pair: it is
///   grouped whole (`places(in:id:isSame:)`), and only copies that all match one another are one
///   place. Either way the result doesn't depend on the order of the entries.
/// - **Loose** (`starMatch(for:)`), for a search result's star only, whose mistake is a lit star
///   rather than a lost entry: the same title, and subtitles equal or either one empty (a map
///   tap carries none), or any subtitles at one spot (`sameSpotWithin`: iOS and the web write a
///   place's subtitle differently). An empty subtitle tightens the reach to
///   `emptySubtitleWithin`, and the nearest candidate wins, so a tap on another branch down the
///   street isn't the saved one. Another name only for an address the geocoder renamed.
///
/// `isSameSavedPlace` is the strict rule plus one thing a guest import's skip alone may do: take an
/// address renamed at one spot (`isSameAddressSpot`) for the account's. Never two businesses. The
/// skipped guest copy stays on the guest list (`SyncCoordinator.kept`), so nothing is lost.
struct PlaceIdentity {
    let title: String
    let subtitle: String
    let isAddress: Bool
    let address: String?
    let latitude: Double
    let longitude: Double

    var isBikeStation = false

    static let sameAddressWithin: CLLocationDistance = 100
    /// A star's reach when either subtitle is empty (a map tap's): only the POI's own position
    /// and its jitter, short of the next branch down the street.
    static let emptySubtitleWithin: CLLocationDistance = 30
    /// Closer than this, two saved places are one spot whatever they're called: the geocoder
    /// renaming a result between two saves. Kept small, because next-door shops are other places.
    static let sameSpotWithin: CLLocationDistance = 10
    /// Two saves of exactly this place (coordinates round-tripped through JSON and the server).
    static let exactlyWithin: CLLocationDistance = 1

    /// Whether it has a real position: finite, on the globe, and not the 0,0 an empty one decodes as.
    var hasCoordinate: Bool {
        latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180
            && !(latitude == 0 && longitude == 0)
    }

    private func distance(to other: PlaceIdentity) -> CLLocationDistance {
        CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: other.latitude, longitude: other.longitude))
    }

    /// A guest import's skip: the strict rule (`isSameNamedPlace`), or two addresses at one spot
    /// (`isSameAddressSpot`). Two businesses under different names never match, however close
    /// (a bank and the dentist upstairs), and an address and a business never match.
    func isSameSavedPlace(as other: PlaceIdentity) -> Bool {
        isSameNamedPlace(as: other) || isSameAddressSpot(as: other)
    }

    /// Two addresses within `sameSpotWithin` whatever they're called, whose full addresses don't
    /// disagree: one building whose street line the geocoder wrote another way.
    func isSameAddressSpot(as other: PlaceIdentity) -> Bool {
        isAddress && other.isAddress && hasCoordinate && other.hasCoordinate && addressesAgree(with: other)
            && distance(to: other) <= Self.sameSpotWithin
    }

    /// Full addresses don't disagree: equal, or one of them unknown.
    private func addressesAgree(with other: PlaceIdentity) -> Bool {
        address == nil || other.address == nil || address == other.address
    }

    /// The strict rule (see the type's documentation): the same kind, title, subtitle and full
    /// address, within `sameAddressWithin` with a position on both, or with a position on
    /// neither. Never two titles however close, and never an empty subtitle for a filled one.
    func isSameNamedPlace(as other: PlaceIdentity) -> Bool {
        guard isAddress == other.isAddress && isBikeStation == other.isBikeStation, title == other.title, subtitle == other.subtitle,
              address == other.address, hasCoordinate == other.hasCoordinate
        else { return false }
        return !hasCoordinate || distance(to: other) <= Self.sameAddressWithin
    }

    /// How a saved place matches `other`, the place a star is shown for (the loose rule, see the
    /// type's documentation); nil when it isn't that place. Under the same title, a business's
    /// subtitles must be equal (reach `sameAddressWithin`) or one empty, a map tap's (reach
    /// `emptySubtitleWithin`); within `sameSpotWithin` any subtitles do, since the web (Mapbox's
    /// `place_formatted`) and iOS (a placemark's street line) write one place's subtitle
    /// differently. The title must still be equal, so a dentist and a bank at one spot stay two.
    /// An address's full addresses must not disagree. Without a position on either side, a
    /// business's subtitles must be equal. Another name counts only for two addresses within
    /// `sameSpotWithin` whose full addresses don't disagree (`isSameAddressSpot`: no provider place
    /// ID is stored to tell two businesses apart).
    func starMatch(for other: PlaceIdentity) -> StarMatch? {
        guard isAddress == other.isAddress && isBikeStation == other.isBikeStation else { return nil }
        let positioned = hasCoordinate && other.hasCoordinate
        // Without a position on either side the distance is unknown, not zero: such a candidate
        // ranks after every one with a position (`StarMatch`).
        let apart = positioned ? distance(to: other) : nil
        if title == other.title, addressesAgree(with: other) {
            let emptySubtitle = subtitle.isEmpty || other.subtitle.isEmpty
            if let apart {
                let reach: CLLocationDistance
                if isAddress {
                    // An address's subtitle is empty: the title and full address decide.
                    reach = Self.sameAddressWithin
                } else if emptySubtitle {
                    reach = Self.emptySubtitleWithin
                } else if subtitle == other.subtitle {
                    reach = Self.sameAddressWithin
                } else {
                    // Two subtitles written differently (the web's and iOS's) for one spot.
                    reach = Self.sameSpotWithin
                }
                if apart <= reach { return StarMatch(sameName: true, distance: apart) }
            } else if isAddress || subtitle == other.subtitle {
                return StarMatch(sameName: true, distance: nil)
            }
        }
        guard isSameAddressSpot(as: other), let apart else { return nil }
        return StarMatch(sameName: false, distance: apart)
    }

    /// A star candidate's rank: the same name before another name, then one with a known distance
    /// before one without a position, then the nearest.
    struct StarMatch: Comparable {
        let sameName: Bool
        /// Nil when either side has no position.
        let distance: CLLocationDistance?

        static func < (a: StarMatch, b: StarMatch) -> Bool {
            if a.sameName != b.sameName { return a.sameName }
            switch (a.distance, b.distance) {
            case let (l?, r?): return l < r
            case (.some, nil): return true
            case (nil, _): return false
            }
        }
    }

    /// The places among `items`, whatever their order: groups of indices, each ascending, the
    /// groups ordered by their first entry. Two entries are linked when they share an id or
    /// `isSame` holds for them. The strict rule's 100 m isn't transitive (three copies 90 m apart
    /// in a row: the first and the last are 180 m apart), so every run of linked entries is
    /// found over the whole list (union-find), and it is one place only when every entry in it is
    /// linked to every other one. A run that isn't (a chain reaching past 100 m) is never
    /// collapsed: each entry in it stays its own place, except entries sharing an id, which are
    /// one entry. So a collapse never depends on the order of `items`, and never drops one end of
    /// a chain for the other. Callers keep the earliest entry of each group, filled from the rest.
    static func places<Item, ID: Hashable>(in items: [Item], id: (Item) -> ID,
                                           isSame: (Item, Item) -> Bool) -> [[Int]] {
        let count = items.count
        var linked = Array(repeating: Array(repeating: false, count: count), count: count)
        var parent = Array(0..<count)
        func root(_ index: Int) -> Int {
            var index = index
            while parent[index] != index {
                parent[index] = parent[parent[index]]
                index = parent[index]
            }
            return index
        }
        for i in 0..<count {
            linked[i][i] = true
            for j in (i + 1)..<count where id(items[i]) == id(items[j]) || isSame(items[i], items[j]) {
                linked[i][j] = true
                linked[j][i] = true
                let (a, b) = (root(i), root(j))
                if a != b { parent[b] = a }
            }
        }
        var groups: [[Int]] = []
        for run in Dictionary(grouping: 0..<count, by: root).values {
            let members = run.sorted()
            if members.allSatisfy({ i in members.allSatisfy { linked[i][$0] } }) {
                groups.append(members)
            } else {
                groups += Dictionary(grouping: members, by: { id(items[$0]) }).values.map { $0.sorted() }
            }
        }
        return groups.sorted { $0[0] < $1[0] }
    }

    /// This exact place: the same name, subtitle, kind, full address and position. A nearby or
    /// renamed copy (`isSameSavedPlace`) isn't enough to clear a guest's own entry.
    func isExactly(_ other: PlaceIdentity) -> Bool {
        title == other.title && subtitle == other.subtitle && isAddress == other.isAddress && isBikeStation == other.isBikeStation && address == other.address
            && hasCoordinate == other.hasCoordinate
            && (!hasCoordinate || distance(to: other) <= Self.exactlyWithin)
    }
}
