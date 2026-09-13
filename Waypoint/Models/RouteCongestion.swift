import CoreLocation
import Foundation
import SwiftUI

/// How well traffic is moving on one stretch of road.
enum CongestionLevel: String, Codable {
    case normal, slow, jam

    /// Google's `speedReadingIntervals` speed enum. Unknown values are nil, never assumed clear.
    init?(googleSpeed: String) {
        switch googleSpeed {
        case "NORMAL": self = .normal
        case "SLOW": self = .slow
        case "TRAFFIC_JAM": self = .jam
        default: return nil
        }
    }

    /// Apple only paints the trouble; clear road draws nothing so the route's own blue shows.
    var overlayColor: Color? {
        switch self {
        case .normal: nil
        case .slow: Color(red: 0.97, green: 0.68, blue: 0.13)
        case .jam: Color(red: 0.86, green: 0.21, blue: 0.20)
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

    /// Slices Google's intervals out of the polyline they index, dropping clear stretches.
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
            // Google's end index is the next interval's start; drawing through it keeps the line joined.
            return CongestionSpan(
                coordinates: Array(coordinates[start...end]),
                range: start..<(end + 1),
                level: interval.level
            )
        }
    }

    /// The part still ahead of `progressIndex`, so traffic already driven through stops being drawn.
    func coordinates(after progressIndex: Int?) -> [CLLocationCoordinate2D] {
        guard let progressIndex else { return coordinates }
        if range.upperBound <= progressIndex { return [] }
        guard progressIndex > range.lowerBound else { return coordinates }
        return Array(coordinates.dropFirst(progressIndex - range.lowerBound))
    }
}
