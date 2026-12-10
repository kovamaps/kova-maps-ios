#if DEBUG
import CoreLocation

/// A scripted drive straight through a speed camera's zone, for showing drive mode off — and
/// checking it — without a car or a GPX file.
///
/// The route starts out in front of the camera, in the patch of road it watches, and drives at
/// the pole along the line it faces: the one approach that has to go approaching → in zone →
/// clear. Debug builds only; a drive screen that can fake its own GPS isn't something to ship.
enum DemoDrive {
    /// About 54 km/h (34 mph) — town speed, slow enough to read the banner change.
    static let speedMetersPerSecond = 15.0
    /// Matches the real GPS cadence, so the map follows it exactly as it would a real fix.
    static let interval: Duration = .seconds(1)
    /// Starts far enough out to get the approaching warning before the cone.
    static let leadInMeters = 400.0
    /// Keeps going past the pole long enough to see the alert clear.
    static let runOutMeters = 150.0

    /// Prefers a camera that says which way it faces, nearest first. A disc-shaped zone works
    /// too, but only a cone shows the whole approach.
    static func pickCamera(near origin: CLLocationCoordinate2D, from cameras: [SpeedCamera]) -> SpeedCamera? {
        let byDistance = cameras.sorted {
            RadarGeometry.distance(from: origin, to: $0.coordinate) < RadarGeometry.distance(from: origin, to: $1.coordinate)
        }
        return byDistance.first { !$0.isOmnidirectional } ?? byDistance.first
    }

    /// One fix per `interval` along the run through `camera`. Course and speed are set on every
    /// fix, so the alert evaluator and heading-follow treat it as a moving car.
    static func route(through camera: SpeedCamera, startingAt start: Date = Date()) -> [CLLocation] {
        // A camera faces the traffic it measures, so the car drives the opposite way.
        let course = RadarGeometry.normalizedBearing(camera.headingDegrees + 180)
        let origin = RadarGeometry.destination(
            from: camera.coordinate,
            bearingDegrees: camera.headingDegrees,
            distanceMeters: leadInMeters
        )
        let step = speedMetersPerSecond * Double(interval.components.seconds)
        let count = Int(((leadInMeters + runOutMeters) / step).rounded(.up))
        return (0...count).map { index in
            CLLocation(
                coordinate: RadarGeometry.destination(
                    from: origin,
                    bearingDegrees: course,
                    distanceMeters: Double(index) * step
                ),
                altitude: 0,
                horizontalAccuracy: 5,
                verticalAccuracy: -1,
                course: course,
                courseAccuracy: 5,
                speed: speedMetersPerSecond,
                speedAccuracy: 1,
                timestamp: start.addingTimeInterval(Double(index) * Double(interval.components.seconds))
            )
        }
    }
}
#endif
