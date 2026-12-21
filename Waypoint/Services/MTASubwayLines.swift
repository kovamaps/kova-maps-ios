import CoreLocation
import Foundation
import MapKit
import OSLog
import SwiftUI

/// Subway line geometry for the transit map, in each line's official colour.
///
/// MapKit has no transit map style — `MKStandardMapConfiguration` only offers default/muted
/// emphasis, so Apple's transit map (coloured subway lines drawn over the streets) isn't
/// something a third-party app can switch on. The geometry is public in MTA's GTFS `shapes.txt`
/// though, so the lines are drawn from that instead, with the colours the MTA publishes: the J's
/// brown, the G's green, the L's grey.
///
/// Bundled and simplified to ~25m precision — these render at city zoom, not survey precision —
/// which keeps all 29 lines at 125KB and costs nothing to display.
@MainActor
enum MTASubwayLines {
    struct Line: Identifiable {
        let id: String
        let color: Color
        let coordinates: [CLLocationCoordinate2D]
        /// Drawn coordinates nudged off the true centreline for display.
        /// Preserved directly so map rendering does not unpack `polyline` on every frame.
        let drawnCoordinates: [CLLocationCoordinate2D]
        /// Built once at load. The map's content closure re-runs on every location fix, and
        /// handing `MapPolyline` raw coordinates there meant re-copying all 29 lines' points
        /// each time — for a rider moving through the city, several times a second.
        let polyline: MKPolyline
    }

    private struct Raw: Decodable {
        let color: String
        let points: [[Double]]
    }

    /// Tests: whether the bundled geometry has been decoded.
    private(set) static var geometryIsLoaded = false

    static let all: [Line] = {
        geometryIsLoaded = true
        guard let url = Bundle.main.url(forResource: "MTASubwayLines", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            Logger.navigation.error("MTASubwayLines.json missing from the bundle")
            return []
        }
        do {
            let decoded = try JSONDecoder().decode([String: Raw].self, from: data)
            return decoded.map { id, raw in
                let coordinates = raw.points.compactMap {
                    $0.count == 2 ? CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) : nil
                }
                // The drawn line is nudged off the true centreline; `coordinates` keeps the
                // real geometry, because ride snapping measures against it.
                let drawn = offset(coordinates, meters: displayOffsetMetres(for: id))
                return Line(
                    id: id,
                    color: Color(hex: raw.color) ?? .gray,
                    coordinates: coordinates,
                    drawnCoordinates: drawn,
                    polyline: MKPolyline(coordinates: drawn, count: drawn.count)
                )
            }
        } catch {
            Logger.navigation.error("Subway lines failed to decode: \(error.localizedDescription)")
            return []
        }
    }()

    /// The MTA's own published colour for a subway line's letter/number — Google's transit
    /// colour data doesn't reliably match brand colour (the J sometimes comes back generic
    /// brown-ish, sometimes not brown at all), and this bundle is already the source of truth
    /// for the colour the line draws on the map, so badges and the same line should match it.
    /// `nil` for anything that isn't one of these 29 lines — buses and other agencies fall back
    /// to whatever Google supplied.
    static func officialColor(forLine line: String) -> Color? {
        byID[line.uppercased()]
    }

    /// Written out rather than read from `all`: asking for one badge's colour (or opening the map
    /// modes card, whose Transit tile draws five) decoded all 29 lines' geometry on the main
    /// thread. `MapScreenPerFixTests` checks this against the bundled file.
    private static let byID: [String: Color] = {
        let services: [(hex: String, ids: [String])] = [
            ("D82233", ["1", "2", "3"]),
            ("009952", ["4", "5", "6", "6X"]),
            ("9A38A1", ["7", "7X"]),
            ("0062CF", ["A", "C", "E"]),
            ("EB6800", ["B", "D", "F", "FX", "M"]),
            ("799534", ["G"]),
            ("8E5C33", ["J", "Z"]),
            ("7C858C", ["L", "FS", "GS", "H"]),
            ("F6BC26", ["N", "Q", "R", "W"]),
            ("08179C", ["SI"]),
        ]
        var colors: [String: Color] = [:]
        for service in services {
            for id in service.ids { colors[id] = Color(hex: service.hex) }
        }
        return colors
    }()

    /// How far to shift each trunk's drawn line sideways off the shared centreline.
    ///
    /// Services that run the same tracks have the same GTFS shape, so drawing them straight
    /// stacks four lines in exactly one place and only the last one painted is visible — Eighth
    /// Avenue was a single blue line with the B and D hidden underneath it. Apple lays them side
    /// by side, which is where the blue-beside-orange corridor comes from. A couple of metres is
    /// enough: at street zoom it separates them, and at city zoom they still read as one trunk.
    private static func displayOffsetMetres(for service: String) -> Double {
        switch service {
        case "A", "C", "E": -2.4
        case "B", "D", "F", "FX", "M": 2.4
        case "1", "2", "3": -2.4
        case "4", "5", "6", "6X": 0
        case "7", "7X": 2.4
        case "N", "Q", "R", "W": 2.4
        default: 0
        }
    }

    /// Shifts a path perpendicular to its own direction of travel, so the nudge follows every
    /// curve instead of sliding the whole line one compass direction.
    private static func offset(
        _ coordinates: [CLLocationCoordinate2D],
        meters: Double
    ) -> [CLLocationCoordinate2D] {
        guard coordinates.count > 1, meters != 0 else { return coordinates }
        return coordinates.indices.map { index in
            let before = coordinates[max(0, index - 1)]
            let after = coordinates[min(coordinates.count - 1, index + 1)]
            let latitude = coordinates[index].latitude
            let longitudeScale = max(cos(latitude * .pi / 180), 0.2)
            let east = (after.longitude - before.longitude) * 111_320 * longitudeScale
            let north = (after.latitude - before.latitude) * 111_320
            let length = hypot(east, north)
            guard length > 0 else { return coordinates[index] }
            return CLLocationCoordinate2D(
                latitude: latitude + (east / length * meters) / 111_320,
                longitude: coordinates[index].longitude
                    + (-north / length * meters) / (111_320 * longitudeScale)
            )
        }
    }

    /// One of Apple's line-letter roundels — the "A" in a blue circle sitting on the line.
    struct Bullet: Identifiable, Equatable {
        let id: String
        let color: Color
    }

    /// A place on the map where one or more lines announce themselves.
    ///
    /// Apple stacks the roundels where services share a corridor — the "D B C A" column over
    /// Eighth Avenue — rather than scattering four separate badges down four overlapping lines,
    /// so candidates within `bulletClusterRadius` of each other are merged into one marker.
    struct BulletCluster: Identifiable {
        let id: String
        let coordinate: CLLocationCoordinate2D
        let bullets: [Bullet]
    }

    /// Roughly a mile between roundels: often enough to identify a line while panning, sparse
    /// enough that the map isn't a chain of badges.
    private static let bulletSpacing: CLLocationDistance = 1_600
    private static let bulletClusterRadius: CLLocationDistance = 220

    static let bulletClusters: [BulletCluster] = {
        var candidates: [(point: MKMapPoint, line: String, color: Color)] = []
        for line in all {
            let points = line.coordinates.map(MKMapPoint.init)
            guard points.count > 2 else { continue }
            var travelled: CLLocationDistance = 0
            // Half a spacing in, so a line's first roundel isn't stranded at its terminal.
            var nextMark = bulletSpacing / 2
            for (previous, current) in zip(points, points.dropFirst()) {
                travelled += previous.distance(to: current)
                if travelled >= nextMark {
                    candidates.append((current, line.id, line.color))
                    nextMark += bulletSpacing
                }
            }
        }

        var clusters: [BulletCluster] = []
        var claimed = [Bool](repeating: false, count: candidates.count)
        for (index, candidate) in candidates.enumerated() where !claimed[index] {
            claimed[index] = true
            var bullets = [Bullet(id: candidate.line, color: candidate.color)]
            for (other, neighbour) in candidates.enumerated()
            where !claimed[other] && candidate.point.distance(to: neighbour.point) < bulletClusterRadius {
                claimed[other] = true
                guard !bullets.contains(where: { $0.id == neighbour.line }) else { continue }
                bullets.append(Bullet(id: neighbour.line, color: neighbour.color))
            }
            clusters.append(
                BulletCluster(
                    id: "\(candidate.point.x)-\(candidate.point.y)",
                    coordinate: candidate.point.coordinate,
                    bullets: bullets
                )
            )
        }
        return clusters
    }()

    /// Spatial index over the roundel clusters, so the browse map queries a handful of nearby
    /// cells instead of filtering all ~300 clusters on every camera update.
    static let bulletIndex = GeoGrid(items: bulletClusters) { $0.coordinate }

    private static let pointsByID: [String: [MKMapPoint]] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.id, $0.coordinates.map(MKMapPoint.init)) }
    )

    /// The real track alignment for one ride, sliced out of the bundled GTFS shape.
    ///
    /// Google's transit polyline is an approximation: it runs near-straight between stations
    /// where the track actually curves, which is most of why our lines read as angular next to
    /// Apple's. Apple draws the true alignment because they hold the shape data — and so do we,
    /// in `MTASubwayLines.json`.
    ///
    /// Returns nil rather than guessing whenever the ride doesn't sit on the bundled path. The
    /// bundle carries one representative shape per line, so an A to Lefferts — a branch that
    /// shape doesn't cover — keeps Google's geometry instead of being dragged a mile onto the
    /// Rockaway trunk. `referenceLength` is the Google leg's own length: a slice that runs far
    /// longer or shorter means the two endpoints projected onto opposite branches, and it's
    /// rejected too.
    static func ridePath(
        line: String,
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        referenceLength: CLLocationDistance
    ) -> [CLLocationCoordinate2D]? {
        guard let points = pointsByID[line.uppercased()], points.count >= 2 else { return nil }

        let startPoint = MKMapPoint(start)
        let endPoint = MKMapPoint(end)
        guard let first = nearestIndex(to: startPoint, in: points),
              let last = nearestIndex(to: endPoint, in: points),
              first.distance <= snapTolerance,
              last.distance <= snapTolerance,
              first.index != last.index
        else { return nil }

        let lower = min(first.index, last.index)
        let upper = max(first.index, last.index)
        var slice = Array(points[lower...upper])
        if first.index > last.index { slice.reverse() }

        let length = zip(slice, slice.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
        guard referenceLength > 0, length / referenceLength > 0.5, length / referenceLength < 1.8 else {
            return nil
        }

        // Anchored to Google's own endpoints so the ride still meets the walking legs exactly.
        // The nearest shape vertex can sit up to `snapTolerance` from the platform, and a gap
        // there would be more visible than the curves this is fixing.
        return [start] + slice.map(\.coordinate) + [end]
    }

    /// A station platform and the track vertex nearest it are rarely the same point — the shape
    /// is simplified to ~25m and platforms sit beside the track — so this has to be loose enough
    /// to match yet tight enough to reject a parallel branch.
    private static let snapTolerance: CLLocationDistance = 150

    private static func nearestIndex(
        to point: MKMapPoint,
        in points: [MKMapPoint]
    ) -> (index: Int, distance: CLLocationDistance)? {
        var best: (index: Int, distance: CLLocationDistance)?
        for (index, candidate) in points.enumerated() {
            let distance = point.distance(to: candidate)
            if best == nil || distance < best!.distance { best = (index, distance) }
        }
        return best
    }
}
