import CoreLocation

/// Smooths the corners of a route line for drawing, the way Apple's route bends through a turn
/// instead of kinking at each point.
///
/// Routing services return a polyline of straight segments. Drawn wide, every vertex shows as a
/// hard elbow — most visibly on ramps and interchanges, where the geometry is sparse. Each corner
/// is replaced by a short quadratic curve that starts and ends a few metres either side of it,
/// so straight stretches stay exactly on the road and only the joint is rounded.
///
/// Display only: navigation keeps matching against the original points.
enum RoundedPath {
    /// The furthest a curve reaches back from a corner. Small enough that a rounded city turn
    /// still sits inside the intersection.
    static let maxCutMeters = 14.0
    /// Gentler bends than this are left as they are.
    static let minTurnDegrees = 6.0

    static func rounded(_ coordinates: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard coordinates.count >= 3 else { return coordinates }
        var out: [CLLocationCoordinate2D] = [coordinates[0]]
        out.reserveCapacity(coordinates.count * 2)

        for i in 1..<(coordinates.count - 1) {
            let corner = coordinates[i]
            // Local flat projection around the corner, in metres.
            let metresPerDegreeLat = 111_320.0
            let metresPerDegreeLon = 111_320.0 * cos(corner.latitude * .pi / 180)
            func toMetres(_ c: CLLocationCoordinate2D) -> (x: Double, y: Double) {
                ((c.longitude - corner.longitude) * metresPerDegreeLon, (c.latitude - corner.latitude) * metresPerDegreeLat)
            }
            func toCoordinate(_ p: (x: Double, y: Double)) -> CLLocationCoordinate2D {
                CLLocationCoordinate2D(
                    latitude: corner.latitude + p.y / metresPerDegreeLat,
                    longitude: corner.longitude + p.x / metresPerDegreeLon
                )
            }

            let back = toMetres(coordinates[i - 1])
            let ahead = toMetres(coordinates[i + 1])
            let backLength = hypot(back.x, back.y)
            let aheadLength = hypot(ahead.x, ahead.y)
            guard backLength > 0.5, aheadLength > 0.5 else {
                out.append(corner)
                continue
            }
            // Angle between the incoming direction (from back) and the outgoing one.
            let dot = (-back.x * ahead.x + -back.y * ahead.y) / (backLength * aheadLength)
            let turn = acos(max(-1, min(1, dot))) * 180 / .pi
            guard turn >= minTurnDegrees else {
                out.append(corner)
                continue
            }

            // Never more than a little under half of either neighbouring segment, so adjacent
            // corners' curves can't overlap.
            let cut = min(maxCutMeters, backLength * 0.45, aheadLength * 0.45)
            let start = (x: back.x / backLength * cut, y: back.y / backLength * cut)
            let end = (x: ahead.x / aheadLength * cut, y: ahead.y / aheadLength * cut)
            let steps = max(2, min(8, Int(turn / 12)))
            for step in 0...steps {
                let t = Double(step) / Double(steps)
                let u = 1 - t
                // Quadratic Bézier with the corner itself (the origin) as the control point.
                let point = (x: u * u * start.x + t * t * end.x, y: u * u * start.y + t * t * end.y)
                out.append(toCoordinate(point))
            }
        }
        out.append(coordinates[coordinates.count - 1])
        return out
    }
}

/// Rounded geometry is worked out once per line, not every time the map redraws — the map's
/// content closure re-runs on every location fix, and a route can be thousands of points.
@MainActor
enum RoundedPathCache {
    private struct Key: Hashable {
        let count: Int
        let first: [Double]
        let middle: [Double]
        let last: [Double]
    }

    private static var store: [Key: [CLLocationCoordinate2D]] = [:]
    private static let capacity = 96

    static func rounded(_ coordinates: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard coordinates.count >= 3 else { return coordinates }
        let mid = coordinates[coordinates.count / 2]
        let key = Key(
            count: coordinates.count,
            first: [coordinates[0].latitude, coordinates[0].longitude],
            middle: [mid.latitude, mid.longitude],
            last: [coordinates[coordinates.count - 1].latitude, coordinates[coordinates.count - 1].longitude]
        )
        if let cached = store[key] { return cached }
        if store.count >= capacity { store.removeAll(keepingCapacity: true) }
        let rounded = RoundedPath.rounded(coordinates)
        store[key] = rounded
        return rounded
    }
}
