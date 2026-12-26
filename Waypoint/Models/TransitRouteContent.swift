import CoreLocation
import SwiftUI

/// A transit itinerary as the map draws it, worked out apart from the map so it can be tested:
/// one flat line per ride in the operator's colour, dashes for the walks, a bead and a name for
/// every station, the line's badge on each ride, and the change of trains under a transfer's name.
/// The look follows Apple Maps on macOS and iOS 27.
struct TransitRouteContent: Equatable {
    struct Line: Equatable {
        let coordinates: [CLLocationCoordinate2D]
        /// "RRGGBB"; nil for a walk, which is coloured by the light.
        let color: String?
        /// Already ridden or walked.
        let isDone: Bool

        static func == (a: Self, b: Self) -> Bool {
            a.color == b.color && a.isDone == b.isDone && a.coordinates.elementsEqual(b.coordinates) {
                $0.latitude == $1.latitude && $0.longitude == $1.longitude
            }
        }
    }

    struct Stop: Equatable {
        /// Empty for a stop whose name is already written beside it (the far side of a transfer).
        let name: String
        let latitude, longitude: Double
        let color: String
        let role: TransitStationDot.Role
        /// The image of "Q ▸ L" under a transfer's name, or "".
        let transfer: String
        let isDone: Bool
    }

    struct Badge: Equatable {
        let image: String
        let latitude, longitude: Double
        let isDone: Bool
    }

    /// Everything the drawing depends on. Two contents with one key are the same drawing, so a
    /// location fix that moves nothing on the line costs a comparison of a few numbers.
    struct Key: Equatable {
        var routeID: UUID?
        /// How far along the route the rider is; nil before the trip starts.
        var progress: Int?
        var stops = 0
        var isDark = false
    }

    var key = Key()
    var lines: [Line] = []
    var stops: [Stop] = []
    var badges: [Badge] = []

    static func == (a: Self, b: Self) -> Bool { a.key == b.key }

    var isEmpty: Bool { lines.isEmpty }

    /// Two platforms this close are one station to a rider changing trains there.
    static let transferMetres = 250.0
    /// How far a station may stand from its line and still be drawn on it.
    static let snapMetres = 150.0

    init() {}

    @MainActor
    init(route: RouteOption, progress: Int?, isDark: Bool) {
        key = Key(routeID: route.id, progress: progress, stops: route.transitStationDots.count, isDark: isDark)
        var paths: [Int: TransitPath] = [:]
        var reached: [Int: Double] = [:]
        var colors: [Int: String] = [:]
        for segment in route.transitSegments {
            let path = TransitPath(segment.drawnCoordinates ?? segment.coordinates)
            guard path.points.count > 1 else { continue }
            let cut = progress.map { Self.reached(on: segment, path: path, progress: $0) } ?? 0
            let color = segment.isWalk ? nil : Self.drawn(UIColor(segment.color).hexString.replacingOccurrences(of: "#", with: ""), isDark: isDark)
            if cut <= 0 {
                lines.append(Line(coordinates: path.points, color: color, isDone: false))
            } else if cut >= path.length {
                lines.append(Line(coordinates: path.points, color: color, isDone: true))
            } else {
                let (done, ahead) = path.split(at: cut)
                lines.append(Line(coordinates: done, color: color, isDone: true))
                lines.append(Line(coordinates: ahead, color: color, isDone: false))
            }
            guard let ride = segment.rideIndex, let color else { continue }
            paths[ride] = path
            reached[ride] = cut
            colors[ride] = color
            // A wordy name ("Babylon Branch") is too long for a badge on the line.
            if let label = segment.lineLabel, !label.isEmpty, label.count <= 8, let middle = path.point(at: path.length / 2) {
                badges.append(Badge(image: TransitBadge.row([[label, color]]), latitude: middle.latitude, longitude: middle.longitude,
                                    isDone: cut >= path.length / 2))
            }
        }

        lines = Self.joiningWalks(lines)

        let dots = route.transitStationDots
        for dot in dots {
            let color = colors[dot.rideIndex] ?? "6B7A90"
            let nearest = paths[dot.rideIndex]?.nearest(to: dot.coordinate)
            let onLine = nearest.flatMap { $0.offset <= Self.snapMetres ? $0 : nil }
            let place = onLine?.point ?? dot.coordinate
            var name = dot.name, transfer = ""
            switch dot.role {
            case .exit:
                if let next = dots.first(where: { $0.rideIndex == dot.rideIndex + 1 && $0.role == .board }), Self.isTransfer(from: dot, to: next),
                   let from = Self.label(ofRide: dot.rideIndex, in: route), let to = Self.label(ofRide: next.rideIndex, in: route) {
                    transfer = TransitBadge.transfer(from: [from, color], to: [to, colors[next.rideIndex] ?? "6B7A90"], isDark: isDark)
                }
            case .board:
                // Written once: the exit's name, with the change under it, stands for both.
                if let before = dots.first(where: { $0.rideIndex == dot.rideIndex - 1 && $0.role == .exit }),
                   Self.isTransfer(from: before, to: dot), Self.sameName(before.name, dot.name) { name = "" }
            case .passing: break
            }
            let done = progress != nil && (reached[dot.rideIndex] ?? 0) > 0 && (onLine?.along ?? 0) < (reached[dot.rideIndex] ?? 0)
            stops.append(Stop(name: name, latitude: place.latitude, longitude: place.longitude, color: color, role: dot.role,
                              transfer: transfer, isDone: done))
        }
    }

    /// A walk comes one segment per instruction; drawn as one line, so its dashes run on evenly.
    private static func joiningWalks(_ lines: [Line]) -> [Line] {
        lines.reduce(into: []) { joined, line in
            if line.color == nil, let last = joined.last, last.color == nil, last.isDone == line.isDone,
               let end = last.coordinates.last, let start = line.coordinates.first, end.latitude == start.latitude, end.longitude == start.longitude {
                joined[joined.count - 1] = Line(coordinates: last.coordinates + line.coordinates.dropFirst(), color: nil, isDone: line.isDone)
            } else {
                joined.append(line)
            }
        }
    }

    /// Metres of a leg's drawn path already travelled. The leg's own points carry the progress;
    /// the drawn path (the track itself) has others, so the place is looked up on it.
    private static func reached(on segment: TransitSegment, path: TransitPath, progress: Int) -> Double {
        if progress < segment.range.lowerBound { return 0 }
        if progress >= segment.range.upperBound - 1 { return path.length }
        // A leg after the first starts one point back, on the last point of the leg before it.
        let index = progress - segment.range.lowerBound + (segment.range.lowerBound > 0 ? 1 : 0)
        guard segment.coordinates.indices.contains(index) else { return 0 }
        return path.nearest(to: segment.coordinates[index])?.along ?? 0
    }

    private static func label(ofRide index: Int, in route: RouteOption) -> String? {
        route.transitSteps.indices.contains(index) ? route.transitSteps[index].displayLine.nilIfEmpty : nil
    }

    private static func isTransfer(from exit: TransitStationDot, to board: TransitStationDot) -> Bool {
        RadarGeometry.distance(from: exit.coordinate, to: board.coordinate) <= transferMetres
    }

    /// "14 St–Union Sq" and "14 St - Union Sq" are one name.
    static func sameName(_ a: String, _ b: String) -> Bool {
        func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        return plain(a) == plain(b)
    }

    /// The operator's colour, except where it would vanish: a black line on the night map, a
    /// white one on the day map.
    static func drawn(_ hex: String, isDark: Bool) -> String {
        let light = TransitBadge.luminance(hex)
        return (isDark ? light < 0.02 : light > 0.85) ? "8A94A6" : hex
    }
}

/// A line on the map with distances along it. Flat-earth maths over a city's width, which is
/// centimetres out at most, and quick enough to run on every fix.
struct TransitPath {
    let points: [CLLocationCoordinate2D]
    private let along: [Double]
    private let metresPerLongitude: Double
    private static let metresPerLatitude = 111_195.0

    var length: Double { along.last ?? 0 }

    init(_ points: [CLLocationCoordinate2D]) {
        self.points = points
        metresPerLongitude = Self.metresPerLatitude * cos((points.first?.latitude ?? 0) * .pi / 180)
        var total = 0.0, along: [Double] = points.isEmpty ? [] : [0]
        for (a, b) in zip(points, points.dropFirst()) {
            total += hypot((b.longitude - a.longitude) * metresPerLongitude, (b.latitude - a.latitude) * Self.metresPerLatitude)
            along.append(total)
        }
        self.along = along
    }

    /// The nearest place on the line, how far along it is, and how far off the point stood.
    func nearest(to target: CLLocationCoordinate2D) -> (point: CLLocationCoordinate2D, along: Double, offset: Double)? {
        guard points.count > 1 else { return nil }
        var best: (point: CLLocationCoordinate2D, along: Double, offset: Double)?
        for index in 1..<points.count {
            let a = points[index - 1], b = points[index]
            let dx = (b.longitude - a.longitude) * metresPerLongitude, dy = (b.latitude - a.latitude) * Self.metresPerLatitude
            let px = (target.longitude - a.longitude) * metresPerLongitude, py = (target.latitude - a.latitude) * Self.metresPerLatitude
            let square = dx * dx + dy * dy
            let t = square > 0 ? min(max((px * dx + py * dy) / square, 0), 1) : 0
            let offset = hypot(px - dx * t, py - dy * t)
            if offset < best?.offset ?? .infinity {
                best = (Self.between(a, b, t), along[index - 1] + (along[index] - along[index - 1]) * t, offset)
            }
        }
        return best
    }

    func point(at metres: Double) -> CLLocationCoordinate2D? {
        guard points.count > 1 else { return points.first }
        let index = min(max(along.firstIndex { $0 >= metres } ?? points.count - 1, 1), points.count - 1)
        let span = along[index] - along[index - 1]
        return Self.between(points[index - 1], points[index], span > 0 ? min(max((metres - along[index - 1]) / span, 0), 1) : 0)
    }

    /// The part behind and the part ahead, meeting at the cut.
    func split(at metres: Double) -> (done: [CLLocationCoordinate2D], ahead: [CLLocationCoordinate2D]) {
        guard let cut = point(at: metres) else { return ([], points) }
        let behind = along.filter { $0 < metres }.count
        let after = along.firstIndex { $0 > metres } ?? points.count
        return (Array(points[..<behind]) + [cut], [cut] + Array(points[after...]))
    }

    private static func between(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ t: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t, longitude: a.longitude + (b.longitude - a.longitude) * t)
    }
}

/// Builds the drawing once per key: the map asks for it on every fix and every pass of the screen.
@MainActor
final class TransitRouteContentCache {
    private var last = TransitRouteContent()

    func content(for route: RouteOption?, progress: Int?, isDark: Bool) -> TransitRouteContent {
        guard let route, !route.transitSegments.isEmpty else { return TransitRouteContent() }
        let key = TransitRouteContent.Key(routeID: route.id, progress: progress, stops: route.transitStationDots.count, isDark: isDark)
        if last.key != key { last = TransitRouteContent(route: route, progress: progress, isDark: isDark) }
        return last
    }
}
