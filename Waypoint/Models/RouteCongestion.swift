import CoreLocation
import Foundation
import SwiftUI

/// How well traffic is moving on one stretch of road.
enum CongestionLevel: String, Codable {
    case normal, slow, jam

    /// Google's `speedReadingIntervals` speed enum. Unknown values return nil rather than being
    /// folded into `normal` — a stretch we can't read is not a stretch we know is clear.
    init?(googleSpeed: String) {
        switch googleSpeed {
        case "NORMAL": self = .normal
        case "SLOW": self = .slow
        case "TRAFFIC_JAM": self = .jam
        default: return nil
        }
    }

    /// What to paint over the route line, or nil to leave the route's own colour showing.
    ///
    /// Apple only ever paints the trouble. Road that's moving keeps the route's blue, and the
    /// amber and red are laid on top of it — which is why `normal` draws nothing at all. Colour
    /// the clear stretches too and the eye has to work out which of three colours means "fine",
    /// instead of just spotting the two that don't.
    var overlayColor: Color? {
        switch self {
        case .normal: nil
        case .slow: Color(red: 0.97, green: 0.68, blue: 0.13)
        case .jam: Color(red: 0.86, green: 0.21, blue: 0.20)
        }
    }
}

/// One congestion reading at a point on Google's route geometry.
struct CongestionSample: Codable {
    let latitude: Double
    let longitude: Double
    let level: CongestionLevel

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// A contiguous run of *our* route drawn at one congestion level.
struct CongestionSpan: Identifiable {
    let id = UUID()
    let coordinates: [CLLocationCoordinate2D]
    let level: CongestionLevel
}

/// Lays Google's congestion readings onto a route MapKit computed.
///
/// The two services describe the same roads with different geometry — different point counts,
/// points in different places, and sometimes a different road entirely. Google's readings are
/// indexed to *Google's* polyline, so they can't be applied to ours by index; they have to be
/// matched by position on the ground. That's what this does, and the coverage check at the end
/// is what stops it lying when the two services disagree about the route.
enum CongestionMatcher {
    /// How far a route point may sit from the nearest Google reading and still take its colour.
    ///
    /// Generous enough to absorb the two services placing points differently along the same
    /// carriageway, tight enough that a parallel street one block over doesn't inherit the jam
    /// on the avenue beside it.
    static let matchToleranceMetres: Double = 25

    /// The share of the route that must find a reading before any of it is drawn.
    ///
    /// This is the honesty valve. If Google routed down a different street, most of our points
    /// find nothing near them, and the handful that *do* match are junctions and overlaps —
    /// colouring those would put a red stretch on a road the driver isn't going to be on. Below
    /// this bar the whole overlay is thrown away and the route stays plain blue, because no
    /// traffic information is better than traffic information about somewhere else.
    static let minimumCoverage: Double = 0.7

    static func spans(
        onRoute route: [CLLocationCoordinate2D],
        from samples: [CongestionSample]
    ) -> [CongestionSpan] {
        guard route.count >= 2, !samples.isEmpty else { return [] }

        let grid = Grid(samples: samples)
        var levels: [CongestionLevel?] = []
        levels.reserveCapacity(route.count)
        var matched = 0
        for point in route {
            let level = grid.level(near: point, toleranceMetres: matchToleranceMetres)
            if level != nil { matched += 1 }
            levels.append(level)
        }

        guard Double(matched) / Double(route.count) >= minimumCoverage else { return [] }

        return runs(route: route, levels: levels).filter { $0.level != .normal }
    }

    /// Groups neighbouring points that share a level into drawable spans.
    ///
    /// Each new run starts on the previous run's last point rather than the next one, so
    /// consecutive spans share a boundary and the line has no gap where the colour changes.
    private static func runs(
        route: [CLLocationCoordinate2D],
        levels: [CongestionLevel?]
    ) -> [CongestionSpan] {
        var spans: [CongestionSpan] = []
        var runLevel: CongestionLevel?
        var run: [CLLocationCoordinate2D] = []

        func closeRun() {
            if let runLevel, run.count >= 2 {
                spans.append(CongestionSpan(coordinates: run, level: runLevel))
            }
        }

        for (point, level) in zip(route, levels) {
            if level == runLevel, runLevel != nil {
                run.append(point)
            } else {
                closeRun()
                runLevel = level
                run = level == nil ? [] : (run.last.map { [$0, point] } ?? [point])
            }
        }
        closeRun()
        return spans
    }

    /// A coarse spatial index over the readings, so matching a route is one pass over each list
    /// rather than every point against every reading.
    ///
    /// The naive version is fine on a trip across town and quietly quadratic on a long drive —
    /// a few thousand route points against a few thousand readings is millions of distance
    /// calculations, on the main path, every time a reroute lands.
    private struct Grid {
        /// Roughly 30m of latitude. Cells are sized so anything within the match tolerance is
        /// either in the same cell or one of its eight neighbours.
        private static let latitudeStep = 0.00027

        private let longitudeStep: Double
        private var cells: [Cell: [CongestionSample]] = [:]

        private struct Cell: Hashable { let x: Int, y: Int }

        init(samples: [CongestionSample]) {
            // A degree of longitude shrinks towards the poles, so the cell's width is scaled by
            // the latitude the route is actually at — otherwise cells go long and thin in New
            // York and the neighbour search stops covering the tolerance.
            let midLatitude = samples[samples.count / 2].latitude
            longitudeStep = Self.latitudeStep / max(cos(midLatitude * .pi / 180), 0.1)
            for sample in samples {
                cells[cell(for: sample.coordinate), default: []].append(sample)
            }
        }

        private func cell(for coordinate: CLLocationCoordinate2D) -> Cell {
            Cell(
                x: Int((coordinate.longitude / longitudeStep).rounded(.down)),
                y: Int((coordinate.latitude / Self.latitudeStep).rounded(.down))
            )
        }

        func level(near point: CLLocationCoordinate2D, toleranceMetres: Double) -> CongestionLevel? {
            let origin = cell(for: point)
            let here = CLLocation(latitude: point.latitude, longitude: point.longitude)
            var best: (level: CongestionLevel, metres: Double)?

            for dx in -1...1 {
                for dy in -1...1 {
                    for sample in cells[Cell(x: origin.x + dx, y: origin.y + dy)] ?? [] {
                        let metres = here.distance(
                            from: CLLocation(latitude: sample.latitude, longitude: sample.longitude)
                        )
                        if metres <= toleranceMetres, metres < (best?.metres ?? .greatestFiniteMagnitude) {
                            best = (sample.level, metres)
                        }
                    }
                }
            }
            return best?.level
        }
    }
}
