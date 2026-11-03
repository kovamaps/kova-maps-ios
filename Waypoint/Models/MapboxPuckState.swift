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
    var headingAccuracy: Double
    var accuracyMetres: Double
    var timestamp: Date = .distantPast
    var speed: Double = -1
    var predictionPath: [CLLocationCoordinate2D] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.coordinate.latitude == rhs.coordinate.latitude && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.bearing == rhs.bearing && lhs.isNavigating == rhs.isNavigating
            && lhs.headingAccuracy == rhs.headingAccuracy && lhs.accuracyMetres == rhs.accuracyMetres
            && lhs.timestamp == rhs.timestamp && lhs.speed == rhs.speed
            && lhs.predictionPath.elementsEqual(rhs.predictionPath, by: { $0.latitude == $1.latitude && $0.longitude == $1.longitude })
    }
}
