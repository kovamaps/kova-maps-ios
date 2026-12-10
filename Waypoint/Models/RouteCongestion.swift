import CoreLocation
import Foundation
import SwiftUI

/// How well traffic is moving on one stretch of road.
enum CongestionLevel: String, Codable {
    case normal, slow, jam

    /// Apple only paints the trouble; clear road draws nothing so the route's own blue shows.
    var overlayColor: Color? {
        switch self {
        case .normal: nil
        // Blue is moving, yellow is slow, red is heavy — the same three the traffic layer on
        // the roads uses, so a route and the streets around it mean the same thing.
        case .slow: Color(red: 1.0, green: 0.80, blue: 0.0)
        case .jam: Color(red: 0.92, green: 0.17, blue: 0.16)
        }
    }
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
