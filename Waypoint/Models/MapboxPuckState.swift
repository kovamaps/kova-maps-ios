import CoreLocation

/// Where the location puck should be and which way it faces, handed to Mapbox's own puck.
///
/// The puck used to be a SwiftUI view pinned to a coordinate, which teleports on every fix while
/// the camera glides toward it — so the dot sawtoothed against the screen. Mapbox's puck
/// interpolates between fixes on the GPU, on the same clock as the camera, so it stays put.
struct MapboxPuckState: Equatable {
    var coordinate: CLLocationCoordinate2D
    /// Direction of travel while navigating, or the compass heading while browsing. Nil hides the cone.
    var bearing: Double?
    var isNavigating: Bool
    /// True while the map is being turned to this bearing (heading-up on a trip, compass mode
    /// while browsing). The artwork is then drawn pointing straight up the screen instead of
    /// being rotated to match the camera, so the two can never disagree.
    var isLockedUpright = false
    var headingAccuracy: Double
    var accuracyMetres: Double
    var timestamp: Date = .distantPast
    var speed: Double = -1
    var predictionPath: [CLLocationCoordinate2D] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.coordinate.latitude == rhs.coordinate.latitude && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.bearing == rhs.bearing && lhs.isNavigating == rhs.isNavigating
            && lhs.isLockedUpright == rhs.isLockedUpright
            && lhs.headingAccuracy == rhs.headingAccuracy && lhs.accuracyMetres == rhs.accuracyMetres
            && lhs.timestamp == rhs.timestamp && lhs.speed == rhs.speed
            && lhs.predictionPath.elementsEqual(rhs.predictionPath, by: { $0.latitude == $1.latitude && $0.longitude == $1.longitude })
    }

    /// Which artwork the puck shows.
    enum Kind: Equatable { case navigation, browsing, dot }

    var kind: Kind { isNavigating ? .navigation : (bearing != nil ? .browsing : .dot) }

    /// Width of the direction cone in degrees, from the heading accuracy (clamped, whole degrees).
    var coneSpread: Double { min(max(headingAccuracy, 18), 70).rounded() }

    /// True when the two states draw the same puck. Timestamp, speed and the prediction path only
    /// feed the glide driver, so a fix that changes just those needn't touch the map's layers.
    func rendersSame(as other: Self) -> Bool {
        coordinate.latitude == other.coordinate.latitude && coordinate.longitude == other.coordinate.longitude
            && kind == other.kind && coneSpread == other.coneSpread && isLockedUpright == other.isLockedUpright
            && (isLockedUpright || bearing == other.bearing)
            && Self.shownAccuracy(accuracyMetres) == Self.shownAccuracy(other.accuracyMetres)
    }

    /// The accuracy ring radius actually drawn: hidden under 25 m.
    static func shownAccuracy(_ metres: Double) -> Double { metres >= 25 ? metres : 0 }
}
