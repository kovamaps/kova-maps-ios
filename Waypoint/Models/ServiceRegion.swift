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

    /// Whether MTA data (line colours, station chains, live arrivals) applies to a ride that
    /// boards here. A ride with no known boarding point is treated as outside, so nothing from
    /// New York is ever shown on a trip we can't place.
    nonisolated static func hasMTAData(boardingAt coordinate: CLLocationCoordinate2D?) -> Bool {
        coordinate.map(isWithinNYC) ?? false
    }
}
