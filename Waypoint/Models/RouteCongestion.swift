import CoreLocation
import Foundation
import SwiftUI

/// How well traffic is moving on one stretch of road.
///
/// Raw values `normal`, `slow` and `jam` predate the finer scale and are kept so routes saved
/// by older builds still decode; `slow` now means heavy (orange).
enum CongestionLevel: String, Codable, CaseIterable {
    case normal, moderate, slow, jam, severe

    /// Apple only paints the trouble; clear road draws nothing so the route's own blue shows.
    /// Yellow is moderate, orange heavy, red a jam and dark red standing traffic, as Apple and
    /// Google Maps grade it. Each is saturated enough to read on the day and the night map, and
    /// distinct from the route blue and from each other.
    var overlayColor: Color? {
        switch self {
        case .normal: nil
        case .moderate: Color(red: 1.0, green: 0.80, blue: 0.0)
        case .slow: Color(red: 1.0, green: 0.52, blue: 0.0)
        case .jam: Color(red: 0.92, green: 0.17, blue: 0.16)
        case .severe: Color(red: 0.62, green: 0.04, blue: 0.10)
        }
    }

    /// Heavy enough that the route row should say there's traffic.
    var isHeavy: Bool { self == .jam || self == .severe }
}

/// A stretch of a route's own geometry drawn at one congestion level.
struct CongestionSpan: Identifiable {
    let id = UUID()
    let coordinates: [CLLocationCoordinate2D]
    /// Point indices into `RouteOption.coordinates`, the same index navigation progress uses.
    let range: Range<Int>
    let level: CongestionLevel

    /// Slices intervals out of the polyline they index, dropping clear stretches.
    static func spans(
        from intervals: [(start: Int, end: Int, level: CongestionLevel)],
        on coordinates: [CLLocationCoordinate2D]
    ) -> [CongestionSpan] {
        guard coordinates.count > 1 else { return [] }
        return intervals.compactMap { interval in
            guard interval.level != .normal else { return nil }
            let start = max(0, min(interval.start, coordinates.count - 1))
            let end = max(start, min(interval.end, coordinates.count - 1))
            guard end > start else { return nil }
            // An interval's end index is the next one's start; drawing through it keeps the line joined.
            return CongestionSpan(
                coordinates: Array(coordinates[start...end]),
                range: start..<(end + 1),
                level: interval.level
            )
        }
    }

    /// The part still ahead of `progressIndex`, so traffic already driven through stops being drawn.
    ///
    /// `carPoint` is where the driver actually is along the segment that starts at
    /// `progressIndex`. Without it the colour starts at that segment's first point, which on a
    /// long straight road can be hundreds of metres behind the car.
    func coordinates(after progressIndex: Int?, startingAt carPoint: CLLocationCoordinate2D? = nil) -> [CLLocationCoordinate2D] {
        guard let progressIndex else { return coordinates }
        if range.upperBound <= progressIndex { return [] }
        guard progressIndex >= range.lowerBound else { return coordinates }
        var ahead = Array(coordinates.dropFirst(progressIndex - range.lowerBound))
        if let carPoint, !ahead.isEmpty { ahead[0] = carPoint }
        return ahead
    }
}
