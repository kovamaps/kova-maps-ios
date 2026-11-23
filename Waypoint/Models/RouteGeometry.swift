import CoreLocation
import MapKit

/// A route's line as navigation measures it: projected once, with the distance from the start
/// to every point, so "where on the route is this fix" is a scan over a bounded stretch and
/// "where is the point 300 m on" is a binary search.
///
/// Matching scores each candidate on the line by more than its distance from the fix. A fix
/// between the two carriageways of an out-and-back route, or beside a cloverleaf, is about as
/// close to the wrong leg as the right one; what tells them apart is which way the car is
/// moving and how far along the trip it can have got since the last trusted position.
struct RouteGeometry {
    let points: [MKMapPoint]
    /// Metres from the start of the route to each point.
    let along: [Double]

    static let empty = RouteGeometry([])

    init(_ coordinates: [CLLocationCoordinate2D]) {
        let points = coordinates.map(MKMapPoint.init)
        var along = [Double](repeating: 0, count: points.count)
        if points.count > 1 {
            for i in 1..<points.count { along[i] = along[i - 1] + points[i - 1].distance(to: points[i]) }
        }
        self.points = points
        self.along = along
    }

    var isEmpty: Bool { points.count < 2 }
    var total: Double { along.last ?? 0 }

    /// One place on the route a fix could be.
    struct Candidate {
        /// Index of the segment (its first point).
        let segment: Int
        /// Where on the segment, 0...1.
        let t: Double
        let point: MKMapPoint
        /// Metres from the route's start.
        let along: Double
        /// Perpendicular metres from the fix.
        let offset: Double
        /// Compass bearing of the segment.
        let course: CLLocationDirection
        /// What the candidate was scored at; lower is better.
        let cost: Double
    }

    /// What the scoring knows about the car beyond the fix itself.
    struct Context {
        /// Direction of travel, only when it means something (moving, and a credible course).
        var course: CLLocationDirection?
        /// The last trusted position, metres along. Candidates behind it pay for it.
        var reference: Double?
        /// Where the car should be by now, metres along. Candidates far past it pay for it.
        var expected: Double?
        /// Metres of doubt around `reference` and `expected` before a candidate is penalised.
        var slack: Double = 30
    }

    /// The best candidate within `window` (metres along; nil searches the whole route).
    func bestCandidate(for coordinate: CLLocationCoordinate2D, within window: ClosedRange<Double>? = nil,
                       context: Context = Context()) -> Candidate? {
        guard !isEmpty else { return nil }
        let target = MKMapPoint(coordinate)
        var best: Candidate?
        for i in segmentRange(for: window) {
            let a = points[i], b = points[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let lengthSquared = dx * dx + dy * dy
            var t = 0.0
            if lengthSquared > 0 {
                t = min(max(((target.x - a.x) * dx + (target.y - a.y) * dy) / lengthSquared, 0), 1)
            }
            var metres = along[i] + (along[i + 1] - along[i]) * t
            // A window that starts or ends inside this segment clamps the candidate to it.
            if let window, metres < window.lowerBound || metres > window.upperBound {
                let clamped = min(max(metres, window.lowerBound), window.upperBound)
                let span = along[i + 1] - along[i]
                guard span > 0 else { continue }
                t = min(max((clamped - along[i]) / span, 0), 1)
                metres = along[i] + span * t
            }
            let projected = MKMapPoint(x: a.x + dx * t, y: a.y + dy * t)
            let offset = target.distance(to: projected)
            // Nothing added below makes a candidate cheaper than its distance.
            if let best, offset >= best.cost { continue }
            let course = Self.bearing(a.coordinate, b.coordinate)
            var cost = offset
            if let heading = context.course, lengthSquared > 0 {
                let difference = Self.angle(heading, course)
                // Thirty degrees off costs about a lane change; the opposite carriageway costs
                // more than any plausible GPS error.
                cost += difference > 90 ? 150 + difference : difference * 0.6
            }
            if let reference = context.reference, reference - metres > context.slack {
                cost += (reference - metres - context.slack) * 1.5
            }
            if let expected = context.expected, metres - expected > context.slack {
                cost += (metres - expected - context.slack) * 0.5
            }
            if let current = best, cost >= current.cost { continue }
            best = Candidate(segment: i, t: t, point: projected, along: metres, offset: offset, course: course, cost: cost)
        }
        return best
    }

    /// The point `metres` from the start (clamped to the route), the segment it is on, and the
    /// route's bearing there.
    func position(atAlong metres: Double) -> (point: MKMapPoint, segment: Int, t: Double, course: CLLocationDirection)? {
        guard !isEmpty else { return nil }
        let target = min(max(metres, 0), total)
        let segment = min(lastPoint(atOrBefore: target), points.count - 2)
        let a = points[segment], b = points[segment + 1]
        let span = along[segment + 1] - along[segment]
        let t = span > 0 ? min(max((target - along[segment]) / span, 0), 1) : 0
        return (MKMapPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), segment, t,
                Self.bearing(a.coordinate, b.coordinate))
    }

    /// Progress index for a distance along: the point at or before it, or the segment's far end
    /// once that is reached.
    func index(atAlong metres: Double) -> Int {
        guard let position = position(atAlong: metres) else { return 0 }
        return position.t >= 1 ? min(position.segment + 1, points.count - 1) : position.segment
    }

    /// The route from `metres` along onwards, starting at that exact point, at most `limit` points.
    func coordinates(from metres: Double, limit: Int) -> [CLLocationCoordinate2D] {
        guard let start = position(atAlong: metres), limit > 1 else { return [] }
        var result = [start.point.coordinate]
        var i = start.segment + 1
        while i < points.count, result.count < limit {
            result.append(points[i].coordinate)
            i += 1
        }
        return result
    }

    /// The segments that can hold a point within `window` metres along.
    func segmentRange(for window: ClosedRange<Double>?) -> Range<Int> {
        let segments = max(0, points.count - 1)
        guard let window, segments > 0 else { return 0..<segments }
        let first = min(lastPoint(atOrBefore: window.lowerBound), segments - 1)
        let last = min(lastPoint(atOrBefore: window.upperBound), segments - 1)
        return first..<(max(first, last) + 1)
    }

    private func lastPoint(atOrBefore metres: Double) -> Int {
        var low = 0, high = points.count - 1
        if high <= 0 || metres <= along[0] { return 0 }
        if metres >= along[high] { return high }
        while high - low > 1 {
            let mid = (low + high) / 2
            if along[mid] <= metres { low = mid } else { high = mid }
        }
        return low
    }

    /// Compass bearing from one coordinate to another.
    static func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDirection {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let deltaLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(deltaLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(deltaLon)
        let degrees = atan2(y, x) * 180 / .pi
        return degrees < 0 ? degrees + 360 : degrees
    }

    /// Smallest angle between two bearings, 0...180.
    static func angle(_ a: CLLocationDirection, _ b: CLLocationDirection) -> Double {
        let raw = abs(a - b).truncatingRemainder(dividingBy: 360)
        return raw > 180 ? 360 - raw : raw
    }
}
