import CoreLocation
import Foundation
import MapKit
import OSLog
import SwiftUI

/// Subway line geometry and official colours, from the MTA's GTFS: what a ride's line on a transit
/// route is cut from. The Transit map draws its own lines, branches included (`TransitAtlas`).
///
/// Bundled and simplified to ~25m precision — these render at city zoom, not survey precision —
/// which keeps all 29 lines at 125KB and costs nothing to display.
@MainActor
enum MTASubwayLines {
    struct Line: Identifiable {
        let id: String
        let color: Color
        let coordinates: [CLLocationCoordinate2D]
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
                return Line(
                    id: id,
                    color: Color(hex: raw.color) ?? .gray,
                    coordinates: coordinates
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
