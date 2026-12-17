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
}
