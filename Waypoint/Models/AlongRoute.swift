import CoreLocation
import Foundation

/// Where a place sits relative to the road still to be driven: how far ahead, and how far off
/// to the side. This is what makes a list of stops usable from the driver's seat, and what
/// Google's and Apple's own lists are ordered by. It is plain geometry on the route already in
/// hand, so it costs no request.
enum AlongRoute {
    struct Position: Equatable, Sendable {
        /// Metres of route between the car and the point on the route nearest the place.
        let metresAhead: Double
        /// Metres from that point to the place, as the crow flies.
        let metresOff: Double
    }

    /// Further off the route than this is a detour, not a stop on the way.
    static let maximumMetresOff = 2_500.0

    /// How far ahead to look, in metres of route: the next few minutes, the next quarter hour,
    /// and well down the road. A point past the end of the route is dropped.
    static let sampleDistances: [Double] = [3_000, 14_000, 35_000]

    private static func metres(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let latitude = (a.latitude + b.latitude) / 2 * .pi / 180
        let dx = (b.longitude - a.longitude) * 111_320 * cos(latitude)
        let dy = (b.latitude - a.latitude) * 110_540
        return (dx * dx + dy * dy).squareRoot()
    }

    static func position(of place: CLLocationCoordinate2D, on route: [CLLocationCoordinate2D]) -> Position? {
        guard route.count > 1 else { return nil }
        var travelled = 0.0
        var best: Position?
        let scale = cos(place.latitude * .pi / 180) * 111_320
        for index in 0..<(route.count - 1) {
            let a = route[index], b = route[index + 1]
            let length = metres(a, b)
            // The place projected onto this stretch, in metres east and north of its start.
            let bx = (b.longitude - a.longitude) * scale, by = (b.latitude - a.latitude) * 110_540
            let px = (place.longitude - a.longitude) * scale, py = (place.latitude - a.latitude) * 110_540
            let along = length > 0 ? min(1, max(0, (px * bx + py * by) / (length * length))) : 0
            let ox = px - bx * along, oy = py - by * along
            let off = (ox * ox + oy * oy).squareRoot()
            if best == nil || off < best!.metresOff {
                best = Position(metresAhead: travelled + length * along, metresOff: off)
            }
            travelled += length
        }
        return best
    }

    /// The points on the route at each of `distances` metres from its start. A route shorter
    /// than the first distance gives its midpoint, so a trip's last mile can still be searched.
    static func samplePoints(on route: [CLLocationCoordinate2D], at distances: [Double] = sampleDistances) -> [CLLocationCoordinate2D] {
        guard let first = route.first else { return [] }
        guard route.count > 1 else { return [first] }
        var points: [CLLocationCoordinate2D] = []
        var wanted = distances.sorted()[...]
        var travelled = 0.0
        for index in 0..<(route.count - 1) {
            let a = route[index], b = route[index + 1]
            let length = metres(a, b)
            while let next = wanted.first, next <= travelled + length {
                let t = length > 0 ? (next - travelled) / length : 0
                points.append(CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                                     longitude: a.longitude + (b.longitude - a.longitude) * t))
                wanted = wanted.dropFirst()
            }
            travelled += length
        }
        return points.isEmpty ? [route[route.count / 2]] : points
    }

    /// "2.4 mi ahead · on your route", "800 ft ahead · 0.3 mi off route".
    static func text(for position: Position, locale: Locale = .current) -> String {
        let ahead = distanceText(position.metresAhead, locale: locale)
        let side = position.metresOff < 150 ? "on your route" : "\(distanceText(position.metresOff, locale: locale)) off route"
        return "\(ahead) ahead · \(side)"
    }

    static func distanceText(_ metres: Double, locale: Locale = .current) -> String {
        if locale.measurementSystem == .metric {
            return metres < 1_000 ? "\(Int((metres / 50).rounded()) * 50) m" : String(format: "%.1f km", metres / 1_000)
        }
        let feet = metres * 3.28084
        if feet < 1_000 { return "\(max(50, Int((feet / 50).rounded()) * 50)) ft" }
        let miles = metres / 1_609.344
        return miles < 10 ? String(format: "%.1f mi", miles) : "\(Int(miles.rounded())) mi"
    }
}
