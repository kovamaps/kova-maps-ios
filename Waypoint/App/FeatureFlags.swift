import Foundation

/// Features that are still being built. Each flag is fixed when the app is compiled: on in Debug
/// builds for development, off in Release (TestFlight and the App Store). There is no runtime
/// switch, remote config or launch argument that can turn one on in a Release binary.
enum FeatureFlags {
    /// The Uber and Lyft Ride tab in Directions, and everything it needs: the ride rows, the
    /// ride country lookups and the check for which ride apps are installed. Off in Release
    /// until a proper version is ready. In Release the `uber` and `lyft` URL schemes are also
    /// left out of `LSApplicationQueriesSchemes` (see the Debug-only build script in project.yml).
    #if DEBUG
    static let rideHailing = true
    #else
    static let rideHailing = false
    #endif

    /// Live Share ETA during navigation: the row in the trip's bottom bar and the link refreshes
    /// behind it. Off in Release until its backend is live: the `create_eta` and `update_eta` RPCs
    /// and the `eta_shares` table come from kova-web PR #52 (a Supabase migration not yet
    /// applied), and app.kovamaps.com/eta.html is not deployed. Flip this on once both are.
    /// Share ETA Once is unaffected.
    #if DEBUG
    static let liveETA = true
    #else
    static let liveETA = false
    #endif

    /// Live NYC place search with Mapbox Search Box (#79): the "Search NYC live with Mapbox"
    /// button in Search and the requests behind it. Search Box is billed per request, so it is
    /// off in Release (TestFlight and the App Store) even though those builds carry an
    /// `MBXAccessToken`, until the Mapbox plan and product terms are confirmed for release.
    /// Offline NYC places and Google Places search are unaffected.
    #if DEBUG
    static let liveSearch = true
    #else
    static let liveSearch = false
    #endif
}
