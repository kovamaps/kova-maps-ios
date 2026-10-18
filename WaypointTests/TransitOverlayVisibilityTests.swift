import Testing
@testable import Waypoint

/// The map-mode button is a browsing control. These pin down the distinction: scrolling around
/// the city in Transit mode draws the whole network, and asking for anything specific puts it
/// away so the route or place isn't competing with the system it sits on.
struct TransitOverlayVisibilityTests {
    private func visibility(
        mode: Bool = true,
        directions: Bool = false,
        navigating: Bool = false,
        place: Bool = false,
        category: Bool = false
    ) -> TransitOverlayVisibility {
        TransitOverlayVisibility(
            modeShowsTransit: mode,
            hasDirections: directions,
            isNavigating: navigating,
            hasSelectedPlace: place,
            isBrowsingCategory: category
        )
    }

    @Test func browsingInTransitModeDrawsTheWholeNetwork() {
        #expect(visibility().drawsSystemwideTransit)
    }

    @Test func anyOtherModeDrawsNothingRegardless() {
        #expect(!visibility(mode: false).drawsSystemwideTransit)
    }

    @Test func aPreviewedRouteHidesIt() {
        // The screenshot case: a transit itinerary should be the brightest thing on the map.
        #expect(!visibility(directions: true).drawsSystemwideTransit)
    }

    @Test func anActiveTripHidesIt() {
        #expect(!visibility(navigating: true).drawsSystemwideTransit)
    }

    @Test func aSelectedPlaceHidesIt() {
        #expect(!visibility(place: true).drawsSystemwideTransit)
    }

    @Test func aBrowsedCategoryHidesIt() {
        #expect(!visibility(category: true).drawsSystemwideTransit)
    }

    @Test func theModeStillWinsWhenNothingIsBeingLookedAt() {
        // Closing the route brings the network back rather than needing the button tapped again.
        #expect(visibility(directions: false, place: false).drawsSystemwideTransit)
    }
}
