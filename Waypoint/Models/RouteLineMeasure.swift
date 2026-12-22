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
            let (t, d2) = projected(px, py, toSegment: i)
            if d2 < best.d2 { best = (i, t, d2) }
        }
        let along = cumulative[best.segment] + (cumulative[best.segment + 1] - cumulative[best.segment]) * best.t
        return Match(segment: best.segment, fraction: min(1, max(0, along / total)),
                     metresOff: Self.metres(projectedDistance2: best.d2, latitude: coordinate.latitude))
    }

    /// Metres from `coordinate` to the nearest of `segments` (any order, out-of-range ones
    /// skipped), measured exactly as `match` measures: over every segment it is `match`'s
    /// `metresOff`, to the bit. Infinity when none is in range.
    func metresOff(_ coordinate: CLLocationCoordinate2D, nearestOf segments: some Sequence<Int>) -> Double {
        guard !isEmpty else { return .infinity }
        let (px, py) = Self.project(coordinate)
        var best = Double.infinity
        for i in segments where i >= 0 && i < segmentCount {
            let d2 = projected(px, py, toSegment: i).d2
            if d2 < best { best = d2 }
        }
        return best.isFinite ? Self.metres(projectedDistance2: best, latitude: coordinate.latitude) : .infinity
    }

    /// Where on segment `i` a projected point falls (0...1) and its squared projected distance.
    @inline(__always)
    private func projected(_ px: Double, _ py: Double, toSegment i: Int) -> (t: Double, d2: Double) {
        let dx = xs[i + 1] - xs[i], dy = ys[i + 1] - ys[i]
        let length2 = dx * dx + dy * dy
        let t = length2 > 0 ? min(1, max(0, ((px - xs[i]) * dx + (py - ys[i]) * dy) / length2)) : 0
        let ex = px - (xs[i] + dx * t), ey = py - (ys[i] + dy * t)
        return (t, ex * ex + ey * ey)
    }

    /// One radian of Mercator is an Earth radius at the equator, shrunk by the latitude's cosine.
    @inline(__always)
    private static func metres(projectedDistance2 d2: Double, latitude: Double) -> Double {
        d2.squareRoot() * 6_378_137 * cos(latitude * .pi / 180)
    }
}

/// The route's segments bucketed by area, so finding what lies within a few metres of the line
/// looks at the segments nearby instead of all of them: a city's thousands of traffic lights
/// against a long drive's thousands of points was millions of distance sums per answer.
///
/// Exact, not approximate: a segment is filed under every cell its box (grown by twice the
/// `reach`, in degrees at its own latitude) touches, so every segment within `reach` of a point
/// is among that point's candidates, and the nearest candidate's distance is measured with
/// `RouteLineMeasure.metresOff`. Within `reach`, the answer is the whole-line `match`'s.
struct RouteSegmentIndex: Sendable {
    let measure: RouteLineMeasure
    let reach: Double
    private let cellDegrees: Double
    private var cells: [Cell: [Int]] = [:]
    /// Segments too long to file cell by cell (a 50 km straight): checked for every point.
    private var everywhere: [Int] = []
    private let south, west, north, east: Double

    private struct Cell: Hashable, Sendable { let x: Int, y: Int }

    /// The most cells one segment is filed under before it goes to `everywhere`.
    private static let maxCellsPerSegment = 400

    init(_ coordinates: [CLLocationCoordinate2D], reach: Double, cellDegrees: Double = 0.005) {
        measure = RouteLineMeasure(coordinates)
        self.reach = reach
        self.cellDegrees = cellDegrees
        var south = Double.infinity, west = Double.infinity, north = -Double.infinity, east = -Double.infinity
        guard coordinates.count > 1 else {
            self.south = south; self.west = west; self.north = north; self.east = east
            return
        }
        for i in 0..<(coordinates.count - 1) {
            let a = coordinates[i], b = coordinates[i + 1]
            let latMargin = 2 * reach / 111_319.5
            let maxAbsLat = min(89, max(abs(a.latitude), abs(b.latitude)) + latMargin)
            let lonMargin = 2 * reach / (111_319.5 * max(cos(maxAbsLat * .pi / 180), 0.01))
            let s = min(a.latitude, b.latitude) - latMargin, n = max(a.latitude, b.latitude) + latMargin
            let w = min(a.longitude, b.longitude) - lonMargin, e = max(a.longitude, b.longitude) + lonMargin
            south = min(south, s); north = max(north, n); west = min(west, w); east = max(east, e)
            let x0 = Self.index(w, cellDegrees), x1 = Self.index(e, cellDegrees)
            let y0 = Self.index(s, cellDegrees), y1 = Self.index(n, cellDegrees)
            if (x1 - x0 + 1) * (y1 - y0 + 1) > Self.maxCellsPerSegment {
                everywhere.append(i)
                continue
            }
            for x in x0...x1 { for y in y0...y1 { cells[Cell(x: x, y: y), default: []].append(i) } }
        }
        self.south = south; self.west = west; self.north = north; self.east = east
    }

    private static func index(_ degrees: Double, _ cell: Double) -> Int { Int((degrees / cell).rounded(.down)) }

    /// Metres from `coordinate` to the line, exact when within `reach`; infinity for a point
    /// farther than that from every segment near it (no closer than `reach` either way).
    func metresOff(_ coordinate: CLLocationCoordinate2D) -> Double {
        guard coordinate.latitude >= south, coordinate.latitude <= north,
              coordinate.longitude >= west, coordinate.longitude <= east else { return .infinity }
        let near = cells[Cell(x: Self.index(coordinate.longitude, cellDegrees), y: Self.index(coordinate.latitude, cellDegrees))] ?? []
        if near.isEmpty && everywhere.isEmpty { return .infinity }
        return measure.metresOff(coordinate, nearestOf: everywhere.isEmpty ? near : near + everywhere)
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
