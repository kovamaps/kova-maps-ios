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
                      latitude: latitude, longitude: longitude)
    }

    /// The same saved place for a guest import's skip only (`PlaceIdentity.isSameSavedPlace`): the
    /// strict rule, or a renamed copy at one spot, whose guest copy stays on the guest list
    /// (`SyncCoordinator.kept`), so nothing is lost.
    func isSamePlace(as other: FavoritePlace) -> Bool { identity.isSameSavedPlace(as: other.identity) }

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
        if missing(filled.colorHex), !missing(dropped.colorHex) { filled.colorHex = dropped.colorHex }
        return filled
    }

    /// This exact place: what lets an import clear a guest copy (`PlaceIdentity.isExactly`).
    func isExactly(_ other: FavoritePlace) -> Bool { identity.isExactly(other.identity) }

    /// This favorite under a new id, the rest unchanged: a copy kept beside the original when the
    /// two hold different roles (`FavoritesStore.merging`), so one id never names two entries.
    func withNewID() -> FavoritePlace {
        FavoritePlace(id: UUID(), title: title, subtitle: subtitle, latitude: latitude, longitude: longitude,
                      customTitle: customTitle, emoji: emoji, colorHex: colorHex, role: role,
                      isAddress: isAddress, address: address)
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
///   merely compatible, so no order of entries can fold two branches into a copy between them.
/// - **Loose** (`starMatch(for:)`), for a search result's star only, whose mistake is a lit star
///   rather than a lost entry: the same title, and subtitles equal or either one empty (a map
///   tap carries none). An empty subtitle tightens the reach to `emptySubtitleWithin`, and the
///   nearest candidate wins, so a tap on another branch down the street isn't the saved one.
///   Another name only for an address the geocoder renamed.
///
/// `isSameSavedPlace` is the strict rule plus one thing a guest import's skip alone may do: take a
/// result renamed at one spot (`sameSpotWithin`) for the account's place. The skipped guest copy
/// stays on the guest list (`SyncCoordinator.kept`), so nothing is lost.
struct PlaceIdentity {
    let title: String
    let subtitle: String
    let isAddress: Bool
    let address: String?
    let latitude: Double
    let longitude: Double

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

    /// A guest import's skip: the strict rule (`isSameNamedPlace`), or two of the same kind at one
    /// spot (`sameSpotWithin`) whatever they're called. An address and a business never match.
    func isSameSavedPlace(as other: PlaceIdentity) -> Bool {
        if isSameNamedPlace(as: other) { return true }
        guard isAddress == other.isAddress, hasCoordinate, other.hasCoordinate else { return false }
        return distance(to: other) <= Self.sameSpotWithin
    }

    /// The strict rule (see the type's documentation): the same kind, title, subtitle and full
    /// address, within `sameAddressWithin` with a position on both, or with a position on
    /// neither. Never two titles however close, and never an empty subtitle for a filled one.
    func isSameNamedPlace(as other: PlaceIdentity) -> Bool {
        guard isAddress == other.isAddress, title == other.title, subtitle == other.subtitle,
              address == other.address, hasCoordinate == other.hasCoordinate
        else { return false }
        return !hasCoordinate || distance(to: other) <= Self.sameAddressWithin
    }

    /// How a saved place matches `other`, the place a star is shown for (the loose rule, see the
    /// type's documentation); nil when it isn't that place. Under the same title, a business's
    /// subtitles must be equal or one empty (a map tap's), the reach `emptySubtitleWithin` when
    /// one is empty and `sameAddressWithin` otherwise; an address's full addresses must not
    /// disagree. Without a position on either side, a business's subtitles must be equal. Another
    /// name counts only for two addresses (no provider place ID is stored to tell two businesses
    /// apart): at essentially one spot (`exactlyWithin`), or within `sameSpotWithin` when their
    /// full addresses don't disagree (the geocoder writing one building's street line another way).
    func starMatch(for other: PlaceIdentity) -> StarMatch? {
        guard isAddress == other.isAddress else { return nil }
        let positioned = hasCoordinate && other.hasCoordinate
        // Without a position on either side the distance is unknown, not zero: such a candidate
        // ranks after every one with a position (`StarMatch`).
        let apart = positioned ? distance(to: other) : nil
        let addressesAgree = address == nil || other.address == nil || address == other.address
        if title == other.title, addressesAgree {
            let emptySubtitle = subtitle.isEmpty || other.subtitle.isEmpty
            if let apart {
                // An address's subtitle is empty: the title and full address decide, as before.
                let reach = !isAddress && emptySubtitle ? Self.emptySubtitleWithin : Self.sameAddressWithin
                if isAddress || subtitle == other.subtitle || emptySubtitle, apart <= reach {
                    return StarMatch(sameName: true, distance: apart)
                }
            } else if isAddress || subtitle == other.subtitle {
                return StarMatch(sameName: true, distance: nil)
            }
        }
        guard isAddress, let apart else { return nil }
        if apart <= Self.exactlyWithin { return StarMatch(sameName: false, distance: apart) }
        if apart <= Self.sameSpotWithin, addressesAgree { return StarMatch(sameName: false, distance: apart) }
        return nil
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

    /// This exact place: the same name, subtitle, kind, full address and position. A nearby or
    /// renamed copy (`isSameSavedPlace`) isn't enough to clear a guest's own entry.
    func isExactly(_ other: PlaceIdentity) -> Bool {
        title == other.title && subtitle == other.subtitle && isAddress == other.isAddress && address == other.address
            && hasCoordinate == other.hasCoordinate
            && (!hasCoordinate || distance(to: other) <= Self.exactlyWithin)
    }
}
