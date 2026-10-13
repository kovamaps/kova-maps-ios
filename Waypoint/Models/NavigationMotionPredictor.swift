import CoreLocation
import Foundation

/// Presentation-only prediction. Location timestamps, rather than heading callback times,
/// define velocity. Guidance and route progress continue to use real fixes.
struct NavigationMotionPredictor {
    private(set) var fix: MapboxPuckState?
    private var velocity = (lat: 0.0, lon: 0.0)
    private(set) var speed = 0.0

    /// Returns true when a discontinuity needs an immediate visual reset.
    mutating func ingest(_ state: MapboxPuckState) -> Bool {
        guard let previous = fix else {
            fix = state
            speed = validSpeed(state.speed) ?? 0
            return true
        }
        let interval = state.timestamp.timeIntervalSince(previous.timestamp)
        guard interval >= 0 else { return false }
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
        if interval <= 3 && metres > 0.1 && !discontinuity {
            let scale = speed / metres
            velocity = ((state.coordinate.latitude - previous.coordinate.latitude) * scale,
                        (state.coordinate.longitude - previous.coordinate.longitude) * scale)
        } else {
            velocity = (0, 0)
        }
        fix = state
        return discontinuity
    }

    func coordinate(at time: Date) -> CLLocationCoordinate2D? {
        guard let fix else { return nil }
        // A delayed/out-of-order fix never starts a fresh prediction window.
        let age = min(1.6, max(0, time.timeIntervalSince(fix.timestamp)))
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

    func bearing(at time: Date) -> Double? {
        guard let fix else { return nil }
        guard speed > 1.5, fix.predictionPath.count > 1 else { return fix.bearing }
        var remaining = speed * min(1.6, max(0, time.timeIntervalSince(fix.timestamp)))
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

    private func validSpeed(_ value: Double) -> Double? {
        value.isFinite && value >= 0 ? min(value, 60) : nil
    }
}
