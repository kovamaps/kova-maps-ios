import CoreLocation
import Foundation

/// A stretch of road measured in metres from its start, so a point on it can be named by how
/// far along it is. The car's dot is moved along one of these: easing a distance can only go
/// forward or back along the road, where easing a latitude and longitude cuts across the
/// inside of a bend and can land on the far side of a roundabout.
struct MeasuredPath: Sendable {
    let points: [CLLocationCoordinate2D]
    /// Metres from the first point to each point.
    let cumulative: [Double]
    var length: Double { cumulative.last ?? 0 }

    init?(_ points: [CLLocationCoordinate2D]) {
        guard points.count > 1 else { return nil }
        var total = 0.0
        var sums = [0.0]
        sums.reserveCapacity(points.count)
        for index in 1..<points.count {
            total += Self.metres(points[index - 1], points[index])
            sums.append(total)
        }
        guard total > 0 else { return nil }
        self.points = points
        cumulative = sums
    }

    static func metres(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dLat = (b.latitude - a.latitude) * 111_320
        let dLon = (b.longitude - a.longitude) * 111_320 * cos(a.latitude * .pi / 180)
        return (dLat * dLat + dLon * dLon).squareRoot()
    }

    /// The point `distance` metres along, held to the ends.
    func point(at distance: Double) -> CLLocationCoordinate2D {
        let s = min(max(distance, 0), length)
        var low = 0, high = cumulative.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if cumulative[mid] <= s { low = mid } else { high = mid }
        }
        let span = cumulative[high] - cumulative[low]
        let t = span > 0 ? (s - cumulative[low]) / span : 0
        let a = points[low], b = points[high]
        return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                      longitude: a.longitude + (b.longitude - a.longitude) * t)
    }

    /// How far along the path the point nearest `coordinate` is, and how far off the path the
    /// coordinate sits. With `near`, only the stretch within `window` metres of it is looked
    /// at, so a road that doubles back (a roundabout, a ramp) cannot be matched on the wrong
    /// side.
    func project(_ coordinate: CLLocationCoordinate2D, near: Double? = nil, window: Double = 60) -> (distance: Double, off: Double)? {
        let scale = cos(coordinate.latitude * .pi / 180)
        var best: (distance: Double, off: Double)?
        for index in 0..<(points.count - 1) {
            let start = cumulative[index], end = cumulative[index + 1]
            // Only the part of this segment inside the stretch asked for. The nearest point is
            // looked for there, and how far off is measured to that same point: clamping the
            // distance afterwards gave a distance and an error that described two places.
            var low = 0.0, high = 1.0
            if let near {
                if end < near - window || start > near + window { continue }
                if end > start {
                    low = max(0, (near - window - start) / (end - start))
                    high = min(1, (near + window - start) / (end - start))
                }
            }
            let a = points[index], b = points[index + 1]
            let bx = (b.longitude - a.longitude) * scale, by = b.latitude - a.latitude
            let px = (coordinate.longitude - a.longitude) * scale, py = coordinate.latitude - a.latitude
            let squared = bx * bx + by * by
            let t = squared > 0 ? min(high, max(low, (px * bx + py * by) / squared)) : low
            let q = CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                           longitude: a.longitude + (b.longitude - a.longitude) * t)
            let off = Self.metres(coordinate, q)
            if best == nil || off < best!.off { best = (start + (end - start) * t, off) }
        }
        return best
    }

    /// The compass bearing of the chord between two distances along the path, or nil when
    /// they are the same point.
    func bearing(from start: Double, to end: Double) -> Double? {
        let a = point(at: start), b = point(at: end)
        guard Self.metres(a, b) > 0.5 else { return nil }
        let lat1 = a.latitude * .pi / 180, lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
}

/// How the car's dot moves along its route between fixes, as plain numbers so it can be
/// tested without a map. One rule each for a moving car, a stopped one, and one whose fixes
/// have stopped coming.
struct RouteDotMotion: Equatable, Sendable {
    /// Metres along the path, and metres a second.
    var shownS = 0.0
    var rate = 0.0

    /// Full speed for this long after a fix, then fading to nothing: through a short tunnel
    /// the dot coasts on, and in a long one it comes to rest instead of running away.
    static let coastSeconds = 1.6
    /// 2.5 s, as the phone's predictor: further ahead, a car braking between sparse fixes is
    /// drawn well past where it stops. Through a tunnel the trip's dead reckoning supplies new
    /// positions, so the dot need not run on by itself.
    static let restSeconds = 2.5

    /// Where the car should be `age` seconds after a fix at `fixS` doing `speed`: the distance
    /// covered at full speed, then at the fading speed.
    static func predicted(fixS: Double, speed: Double, age: Double) -> Double {
        let full = min(age, coastSeconds)
        let fading = min(max(age - coastSeconds, 0), restSeconds - coastSeconds)
        let span = restSeconds - coastSeconds
        // The integral of a speed falling in a straight line from `speed` to 0 over `span`.
        return fixS + speed * full + speed * (fading - fading * fading / (2 * span))
    }

    static func carry(speed: Double, age: Double) -> Double {
        speed * min(1, max(0, (restSeconds - age) / (restSeconds - coastSeconds)))
    }

    mutating func step(fixS: Double, speed: Double, age: Double, accuracy: Double, dt: Double, length: Double) {
        let v = max(speed, 0)
        let gap = min(Self.predicted(fixS: fixS, speed: v, age: max(age, 0)), length) - shownS
        let wanted: Double
        if v < 0.5 {
            // Stopped. GPS wanders a few metres at a light: hold inside that. Past it, close
            // on the fix in either direction, gently; a dot that overshot while braking
            // comes back to the car.
            wanted = abs(gap) > max(3, accuracy) ? min(max(gap / 1.2, -3), 3) : 0
        } else {
            // The car's own speed (fading once fixes stop), plus a correction spread over
            // about a second. Never backward, never more than 1.6 times the car.
            wanted = min(max(Self.carry(speed: v, age: age) + (gap - v * 0.18) / 1.2, 0), v * 1.6)
            // Moving again after backing up to a stopped car: forward from the first frame.
            rate = max(rate, 0)
        }
        // The rate itself is eased, so a fix that disagrees changes the dot's speed over a
        // quarter second and not in one frame.
        rate += (wanted - rate) * (1 - exp(-dt / 0.25))
        shownS = min(max(shownS + rate * dt, 0), length)
    }
}
