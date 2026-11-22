import CoreLocation
import Foundation

/// Presentation-only prediction. Location timestamps, rather than heading callback times,
/// define velocity. Guidance and route progress continue to use real fixes.
struct NavigationMotionPredictor {
    private(set) var fix: MapboxPuckState?
    private var velocity = (lat: 0.0, lon: 0.0)
    private(set) var speed = 0.0
    /// The gap between the last two fixes. On the route, the dot is carried along it for up
    /// to a little more than that (2.5 seconds at most), so slow fix rates still glide; off the
    /// route, never past 1.6 s, where a straight-line guess turns into a wrong one.
    private var interval = 1.0

    /// Returns true when a discontinuity needs an immediate visual reset.
    mutating func ingest(_ state: MapboxPuckState) -> Bool {
        guard let previous = fix else {
            fix = state
            speed = validSpeed(state.speed) ?? 0
            return true
        }
        let interval = state.timestamp.timeIntervalSince(previous.timestamp)
        guard interval >= 0 else { return false }
        if interval > 0 { self.interval = interval }
        // Compass and accuracy updates may change artwork, but aren't new position samples.
        guard interval > 0 else {
            fix = state
            return false
        }
        let from = CLLocation(latitude: previous.coordinate.latitude, longitude: previous.coordinate.longitude)
        let to = CLLocation(latitude: state.coordinate.latitude, longitude: state.coordinate.longitude)
        let metres = from.distance(from: to)
        let discontinuity = metres > max(120, interval * 60)
        speed = validSpeed(state.speed) ?? (interval <= 3 && !discontinuity ? min(60, metres / interval) : 0)
        // Off a path, the dot runs on along the direction of travel, never along the step from
        // the last fix to this one: two fixes a few metres apart sideways (GPS wander) made
        // that step point across the road, and the dot slid sideways between fixes. A bearing
        // that disagrees with the movement by more than 60 degrees (a compass in a cup holder)
        // is no direction of travel, and the dot holds still instead.
        velocity = (0, 0)
        if interval <= 3 && metres > 0.1 && !discontinuity, let bearing = state.bearing, bearing.isFinite {
            let lat1 = previous.coordinate.latitude * .pi / 180, lat2 = state.coordinate.latitude * .pi / 180
            let dLon = (state.coordinate.longitude - previous.coordinate.longitude) * .pi / 180
            let moved = atan2(sin(dLon) * cos(lat2), cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)) * 180 / .pi
            var difference = abs(moved - bearing).truncatingRemainder(dividingBy: 360)
            if difference > 180 { difference = 360 - difference }
            if difference <= 60 {
                let radians = bearing * .pi / 180
                let metresPerDegree = 111_320.0
                let cosLat = max(cos(state.coordinate.latitude * .pi / 180), 0.01)
                velocity = (speed * cos(radians) / metresPerDegree, speed * sin(radians) / (metresPerDegree * cosLat))
            }
        }
        fix = state
        return discontinuity
    }

    func coordinate(at time: Date) -> CLLocationCoordinate2D? {
        guard let fix else { return nil }
        // A delayed/out-of-order fix never starts a fresh prediction window.
        let age = min(horizon(for: fix), max(0, time.timeIntervalSince(fix.timestamp)))
        if fix.predictionPath.count > 1 {
            var remaining = speed * age
            var start = fix.coordinate
            for end in fix.predictionPath.dropFirst() {
                let length = CLLocation(latitude: start.latitude, longitude: start.longitude)
                    .distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))
                if length > 0, remaining <= length {
                    let fraction = remaining / length
                    return CLLocationCoordinate2D(latitude: start.latitude + (end.latitude - start.latitude) * fraction,
                                                  longitude: start.longitude + (end.longitude - start.longitude) * fraction)
                }
                remaining -= length
                start = end
            }
            return start
        }
        return CLLocationCoordinate2D(latitude: fix.coordinate.latitude + velocity.lat * age,
                                      longitude: fix.coordinate.longitude + velocity.lon * age)
    }

    private func horizon(for fix: MapboxPuckState) -> Double {
        // 2.5 s at most: further, a car that stopped at a light between slow fixes is drawn
        // well past the stop line and snaps back. Through a tunnel the trip itself moves the
        // dot on (dead reckoning), so this need not.
        fix.predictionPath.count > 1 ? min(2.5, max(1.6, interval * 1.2)) : 1.6
    }

    func bearing(at time: Date) -> Double? {
        guard let fix else { return nil }
        guard speed > 1.5, fix.predictionPath.count > 1 else { return fix.bearing }
        var remaining = speed * min(horizon(for: fix), max(0, time.timeIntervalSince(fix.timestamp)))
        var start = fix.coordinate
        for end in fix.predictionPath.dropFirst() {
            let length = CLLocation(latitude: start.latitude, longitude: start.longitude)
                .distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))
            if length > 0, remaining < length {
                let lat1 = start.latitude * .pi / 180, lat2 = end.latitude * .pi / 180
                let longitude = (end.longitude - start.longitude) * .pi / 180
                let degrees = atan2(sin(longitude) * cos(lat2), cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(longitude)) * 180 / .pi
                return (degrees + 360).truncatingRemainder(dividingBy: 360)
            }
            remaining -= length
            start = end
        }
        return fix.bearing
    }

    /// How far up the road the map's heading is taken from, in metres.
    static func cameraLookAhead(speed: Double) -> Double { min(max(speed * 0.8, 8), 25) }

    /// The heading to turn the map to: toward a point a little way up the road, not along the
    /// short piece of line under the car.
    ///
    /// A route is straight pieces joined at points, so the heading of the piece under the car
    /// jumps at every joint. On a bend drawn as a dozen short pieces the map turned in a dozen
    /// small jerks, and at a corner it swung all at once after the car was through. Aiming at a
    /// point ahead turns those jumps into one steady sweep that begins just before the bend.
    func cameraBearing(at time: Date) -> Double? {
        guard let fix else { return nil }
        guard speed > 1.5, fix.predictionPath.count > 1 else { return fix.bearing }
        let travelled = speed * min(horizon(for: fix), max(0, time.timeIntervalSince(fix.timestamp)))
        guard let from = point(along: fix, metres: travelled),
              let to = point(along: fix, metres: travelled + Self.cameraLookAhead(speed: speed))
        else { return bearing(at: time) }
        let lat1 = from.latitude * .pi / 180, lat2 = to.latitude * .pi / 180
        let longitude = (to.longitude - from.longitude) * .pi / 180
        // The path ran out under the car: nothing ahead to aim at.
        guard abs(to.latitude - from.latitude) + abs(to.longitude - from.longitude) > 1e-7 else { return bearing(at: time) }
        let degrees = atan2(sin(longitude) * cos(lat2), cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(longitude)) * 180 / .pi
        return (degrees + 360).truncatingRemainder(dividingBy: 360)
    }

    private func point(along fix: MapboxPuckState, metres: Double) -> CLLocationCoordinate2D? {
        var remaining = metres
        var start = fix.coordinate
        for end in fix.predictionPath.dropFirst() {
            let length = CLLocation(latitude: start.latitude, longitude: start.longitude)
                .distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))
            if length > 0, remaining <= length {
                let fraction = remaining / length
                return CLLocationCoordinate2D(latitude: start.latitude + (end.latitude - start.latitude) * fraction,
                                              longitude: start.longitude + (end.longitude - start.longitude) * fraction)
            }
            remaining -= length
            start = end
        }
        return start
    }

    private func validSpeed(_ value: Double) -> Double? {
        value.isFinite && value >= 0 ? min(value, 60) : nil
    }
}
