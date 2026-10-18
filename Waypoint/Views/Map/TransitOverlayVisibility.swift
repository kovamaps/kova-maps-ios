import Foundation

/// Whether the map-mode button's system-wide transit overlay — all 29 trunks, their roundels,
/// every station and bus stop — should be on the map right now.
///
/// The map-mode button is a *browsing* control. Apple draws the whole network while you're
/// looking around the city, and drops it the moment you're looking at something specific: pick a
/// route and the only transit drawn is that route's own, so the line you're meant to follow is
/// the brightest thing on screen. Ours kept the entire system up underneath a transit itinerary,
/// which is why a two-transfer trip disappeared into the network it runs on — every other line
/// on the map was drawn at exactly the same weight as the one you'd asked for.
///
/// Kept out of the view so the rule itself can be tested; `MapScreen` just feeds it state.
struct TransitOverlayVisibility: Equatable {
    /// The map mode the button is currently set to.
    let modeShowsTransit: Bool
    /// A route is being previewed in the directions card.
    let hasDirections: Bool
    /// Turn-by-turn is running.
    let isNavigating: Bool
    /// A place is pinned and its card is up.
    let hasSelectedPlace: Bool
    /// A category like "Restaurants" is filling the map with its own pins.
    let isBrowsingCategory: Bool

    var drawsSystemwideTransit: Bool {
        guard modeShowsTransit else { return false }
        return !hasDirections && !isNavigating && !hasSelectedPlace && !isBrowsingCategory
    }
}
