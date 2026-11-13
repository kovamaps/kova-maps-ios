import CoreLocation

/// Where a feature is backed by data that only exists for one area.
///
/// The bundled MTA subway/bus data, the MTA live feeds and NYC DOT speed limits describe the five
/// boroughs and nothing else. Anywhere else those lookups either find nothing or, worse, match a
/// station or line letter from New York — an LA "A Line" is not the A train.
enum ServiceRegion {
    /// Rough bounding box covering the five boroughs.
    nonisolated static func isWithinNYC(_ coordinate: CLLocationCoordinate2D) -> Bool {
        (40.47...40.93).contains(coordinate.latitude) && (-74.28...(-73.68)).contains(coordinate.longitude)
    }

    /// Florida, where we hold the state's own posted speed limits (see `speed_limit_segments`
    /// in the database). A box, so it takes in a sliver of Georgia and Alabama; asking there
    /// costs one small request that comes back empty.
    nonisolated static func isWithinFlorida(_ coordinate: CLLocationCoordinate2D) -> Bool {
        (24.40...31.01).contains(coordinate.latitude) && (-87.65...(-79.90)).contains(coordinate.longitude)
    }

    /// New York State, where we hold the state DOT's posted limits for its highway system. A
    /// box again, so it takes in slices of the neighbouring states, which answer empty.
    nonisolated static func isWithinNewYorkState(_ coordinate: CLLocationCoordinate2D) -> Bool {
        (40.47...45.02).contains(coordinate.latitude) && (-79.77...(-71.85)).contains(coordinate.longitude)
    }

    /// Anywhere our own database has posted limits to offer. New areas are added here as
    /// their data is loaded; a build only asks the database where it knows there is an answer.
    nonisolated static func hasKovaSpeedLimits(_ coordinate: CLLocationCoordinate2D) -> Bool {
        isWithinFlorida(coordinate) || isWithinNewYorkState(coordinate)
    }

    /// Whether MTA data (line colours, station chains, live arrivals) applies to a ride that
    /// boards here. A ride with no known boarding point is treated as outside, so nothing from
    /// New York is ever shown on a trip we can't place.
    nonisolated static func hasMTAData(boardingAt coordinate: CLLocationCoordinate2D?) -> Bool {
        coordinate.map(isWithinNYC) ?? false
    }
}
