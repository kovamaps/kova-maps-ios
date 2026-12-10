import CoreLocation
import Foundation

/// How far along a drawn line a point is, as the fraction the map's own line trimming uses.
///
/// Mapbox measures a line's progress in its projected (Web Mercator) space, not in metres on
/// the ground, so the fractions here are measured the same way. Measured in metres, a long
/// north-south route drifts: the cut lands tens of metres off the dot by the far end.
struct RouteLineMeasure {
    private let xs: [Double]
    private let ys: [Double]
    private let cumulative: [Double]
    let total: Double

    var isEmpty: Bool { xs.count < 2 || total <= 0 }
    var segmentCount: Int { max(0, xs.count - 1) }

    init(_ coordinates: [CLLocationCoordinate2D]) {
        var xs: [Double] = [], ys: [Double] = [], cumulative: [Double] = [0]
        xs.reserveCapacity(coordinates.count)
        ys.reserveCapacity(coordinates.count)
        for c in coordinates {
            let (x, y) = Self.project(c)
            if let lastX = xs.last, let lastY = ys.last {
                cumulative.append(cumulative[cumulative.count - 1] + ((x - lastX) * (x - lastX) + (y - lastY) * (y - lastY)).squareRoot())
            }
            xs.append(x)
            ys.append(y)
        }
        self.xs = xs
        self.ys = ys
        self.cumulative = cumulative
        self.total = cumulative.last ?? 0
    }

    private static func project(_ c: CLLocationCoordinate2D) -> (Double, Double) {
        let latitude = min(max(c.latitude, -85), 85) * .pi / 180
        return (c.longitude * .pi / 180, log(tan(.pi / 4 + latitude / 2)))
    }

    struct Match {
        /// Index of the segment the point was matched to.
        var segment: Int
        /// 0 at the line's start, 1 at its end.
        var fraction: Double
        /// How far the point is from the line, in metres on the ground (approximate).
        var metresOff: Double
    }

    /// The closest place on the line to `coordinate`, looking only at `segments`.
    func match(_ coordinate: CLLocationCoordinate2D, in segments: Range<Int>? = nil) -> Match? {
        guard !isEmpty else { return nil }
        let (px, py) = Self.project(coordinate)
        let range = (segments ?? 0..<segmentCount).clamped(to: 0..<segmentCount)
        guard !range.isEmpty else { return nil }
        var best = (segment: range.lowerBound, t: 0.0, d2: Double.infinity)
        for i in range {
            let dx = xs[i + 1] - xs[i], dy = ys[i + 1] - ys[i]
            let length2 = dx * dx + dy * dy
            let t = length2 > 0 ? min(1, max(0, ((px - xs[i]) * dx + (py - ys[i]) * dy) / length2)) : 0
            let ex = px - (xs[i] + dx * t), ey = py - (ys[i] + dy * t)
            let d2 = ex * ex + ey * ey
            if d2 < best.d2 { best = (i, t, d2) }
        }
        let along = cumulative[best.segment] + (cumulative[best.segment + 1] - cumulative[best.segment]) * best.t
        // One radian of Mercator is an Earth radius at the equator, shrunk by the latitude's cosine.
        let metres = best.d2.squareRoot() * 6_378_137 * cos(coordinate.latitude * .pi / 180)
        return Match(segment: best.segment, fraction: min(1, max(0, along / total)), metresOff: metres)
    }
}

/// Follows a point down a line frame by frame without searching the whole line each time.
struct RouteLineFollower {
    let measure: RouteLineMeasure
    private var segment = 0
    private var lastWideSearch = Date.distantPast

    init(_ measure: RouteLineMeasure) { self.measure = measure }

    /// Fraction of the line behind `coordinate`. Looks a little behind and well ahead of the
    /// last answer; if the point is nowhere near that stretch (a jump, a restart), it looks at
    /// the whole line, at most once a second.
    mutating func fraction(at coordinate: CLLocationCoordinate2D, now: Date = Date()) -> Double? {
        let window = max(0, segment - 4)..<min(measure.segmentCount, segment + 60)
        var found = measure.match(coordinate, in: window)
        if (found?.metresOff ?? .infinity) > 60, now.timeIntervalSince(lastWideSearch) >= 1 {
            lastWideSearch = now
            if let wide = measure.match(coordinate), wide.metresOff < (found?.metresOff ?? .infinity) { found = wide }
        }
        guard let found else { return nil }
        segment = found.segment
        return found.fraction
    }
}
