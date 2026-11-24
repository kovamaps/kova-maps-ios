import CoreLocation
import Foundation
import SwiftUI

/// A source-qualified event keeps overlapping publishers distinct and warning IDs stable across refreshes.
struct RoadworkEvent: Identifiable, Sendable {
    enum Kind: String, Sendable {
        case closure, laneClosure, roadwork

        var symbol: String {
            switch self {
            case .closure: "road.lanes"
            case .laneClosure: "arrow.triangle.merge"
            case .roadwork: "exclamationmark.triangle.fill"
            }
        }
        var tint: Color { self == .closure ? .red : .orange }
        var spokenWarning: String {
            switch self {
            case .closure: "Road closed ahead"
            case .laneClosure: "Lane closure ahead"
            case .roadwork: "Road work ahead"
            }
        }
    }

    let id: String
    let kind: Kind
    let title: String
    let description: String
    let roadName: String
    let coordinate: CLLocationCoordinate2D
    let startDate: Date?
    let endDate: Date?
    let source: String

    /// Upcoming work within a day helps trip planning; expired work must never block routing.
    func isActive(now: Date = Date()) -> Bool {
        (endDate == nil || endDate! >= now) &&
        (startDate == nil || startDate! <= now.addingTimeInterval(86_400))
    }

    /// Feature-by-feature validation prevents one malformed agency record from discarding a state.
    /// WZDx places dates and impact beside core_details; accepting both locations covers older producers.
    nonisolated static func parse(_ data: Data, source: String, sourceID: String) throws -> [Self] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let features = root["features"] as? [Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        func date(_ value: Any?) -> Date? {
            guard let text = value as? String else { return nil }
            return fractional.date(from: text) ?? plain.date(from: text)
        }
        var seen = Set<String>()
        return features.compactMap { value in
            guard let feature = value as? [String: Any],
                  let properties = feature["properties"] as? [String: Any],
                  let core = properties["core_details"] as? [String: Any],
                  let type = core["event_type"] as? String, ["work-zone", "detour"].contains(type),
                  let geometry = feature["geometry"] as? [String: Any],
                  let geometryType = geometry["type"] as? String else { return nil }
            let upstreamID: String
            if let string = feature["id"] as? String, !string.isEmpty { upstreamID = string }
            else if let number = feature["id"] as? NSNumber { upstreamID = number.stringValue }
            else { return nil }
            let point: [Double]?
            switch geometryType {
            case "Point": point = geometry["coordinates"] as? [Double]
            case "LineString", "MultiPoint": point = (geometry["coordinates"] as? [[Double]])?.first
            default: return nil
            }
            guard let point, point.count >= 2, point[0].isFinite, point[1].isFinite,
                  (-180...180).contains(point[0]), (-90...90).contains(point[1]) else { return nil }
            let impact = (properties["vehicle_impact"] ?? core["vehicle_impact"]) as? String ?? ""
            let lanes = properties["lanes"] as? [[String: Any]] ?? []
            let allClosed = !lanes.isEmpty && lanes.allSatisfy { ($0["status"] as? String) == "closed" }
            let kind: Kind
            if ["all-lanes-closed", "road-closed"].contains(impact) || allClosed { kind = .closure }
            else if impact == "some-lanes-closed" || lanes.contains(where: { ($0["status"] as? String) == "closed" }) { kind = .laneClosure }
            else { kind = .roadwork }
            let road = (core["road_names"] as? [String] ?? []).joined(separator: ", ")
            let direction = core["direction"] as? String ?? ""
            let title = [kind.spokenWarning.replacingOccurrences(of: " ahead", with: ""), road, direction]
                .filter { !$0.isEmpty && $0 != "unknown" }.joined(separator: " · ")
            let id = sourceID + ":" + upstreamID
            guard seen.insert(id).inserted else { return nil }
            return Self(id: id, kind: kind, title: title,
                        description: core["description"] as? String ?? "", roadName: road,
                        coordinate: CLLocationCoordinate2D(latitude: point[1], longitude: point[0]),
                        startDate: date(properties["start_date"] ?? core["start_date"]),
                        endDate: date(properties["end_date"] ?? core["end_date"]), source: source)
        }
    }
}
