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
            if let near, cumulative[index + 1] < near - window || cumulative[index] > near + window { continue }
            let a = points[index], b = points[index + 1]
            let bx = (b.longitude - a.longitude) * scale, by = b.latitude - a.latitude
            let px = (coordinate.longitude - a.longitude) * scale, py = coordinate.latitude - a.latitude
            let squared = bx * bx + by * by
            let t = squared > 0 ? min(1, max(0, (px * bx + py * by) / squared)) : 0
            let q = CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                           longitude: a.longitude + (b.longitude - a.longitude) * t)
            let off = Self.metres(coordinate, q)
            var along = cumulative[index] + (cumulative[index + 1] - cumulative[index]) * t
            // Held inside the stretch asked for: a long segment that reaches into it can
            // have its nearest point outside.
            if let near { along = min(max(along, near - window), near + window) }
            if best == nil || off < best!.off { best = (along, off) }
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
