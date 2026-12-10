import CoreLocation

extension CLLocation {
    /// A fix taken `secondsAgo` before now, 5 m accurate. Navigation takes fixes as one stream
    /// in time order and refuses an impossible jump between two, so tests that move the car a
    /// long way between fixes space them out in time as a real drive would.
    static func fix(_ coordinate: CLLocationCoordinate2D, secondsAgo: Double) -> CLLocation {
        CLLocation(coordinate: coordinate, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                   timestamp: Date().addingTimeInterval(-secondsAgo))
    }
}
