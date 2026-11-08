import Foundation

/// Duration weights are independent of SwiftUI. A minimum visual width keeps short walks
/// and unknown durations discoverable; only the remaining width represents elapsed time.
enum MapboxJourneyTimeline {
    static func proportions(_ durations: [Double?]) -> [Double] {
        let valid = durations.map { value -> Double in
            guard let value, value.isFinite, value > 0 else { return 0 }
            return value
        }
        guard let maximum = valid.max(), maximum > 0 else {
            return valid.map { _ in 0 }
        }
        // Scale before summing to avoid overflow for malformed provider durations.
        let scaled = valid.map { $0 / maximum }
        let total = scaled.reduce(0, +)
        return scaled.map { $0 / total }
    }

    static func widths(_ durations: [Double?], available: Double, minimum: Double) -> [Double] {
        guard !durations.isEmpty else { return [] }
        let requestedFloor = minimum.isFinite ? max(0, minimum) : 0
        let budget = available.isFinite ? max(0, available) : 0
        let floor = min(requestedFloor, budget / Double(durations.count))
        let remainder = max(0, budget - floor * Double(durations.count))
        let weights = proportions(durations)
        let unknown = weights.allSatisfy { $0 == 0 }
        return weights.map { floor + remainder * (unknown ? 1 / Double(durations.count) : $0) }
    }

    enum Kind { case walk, ride(Int), transfer(Int), arrive }
    struct Segment: Identifiable {
        let id: Int
        let kind: Kind
        let seconds: Double?
    }

    static func segments(for route: RouteOption) -> [Segment] {
        var result: [Segment] = []
        let connections = MapboxConnectionLab.connections(for: route)
        func append(_ kind: Kind, _ seconds: Double?) {
            if case .walk = kind, let last = result.last, case .walk = last.kind {
                let total: Double?
                if let a = last.seconds, let b = seconds, a.isFinite, b.isFinite, a > 0, b > 0,
                   (a + b).isFinite { total = a + b } else { total = nil }
                result[result.count - 1] = Segment(id: last.id, kind: .walk, seconds: total)
            } else {
                result.append(Segment(id: result.count, kind: kind, seconds: seconds))
            }
        }
        let mappedRides = route.transitSegments.filter { !$0.isWalk }.map(\.rideIndex)
        if route.transitSegments.isEmpty || mappedRides != route.transitSteps.indices.map({ Optional($0) }) {
            for index in route.transitSteps.indices {
                if index > 0 { append(.transfer(index), nil) }
                append(.ride(index), nil)
            }
        } else {
            for segment in route.transitSegments {
                if segment.isWalk {
                    append(.walk, segment.seconds)
                } else if let index = segment.rideIndex, route.transitSteps.indices.contains(index) {
                    if index > 0 {
                        let cushion = connections.first { $0.id == index }?.cushion(delayMinutes: 0)
                        append(.transfer(index), cushion.map { max(0, $0) })
                    }
                    append(.ride(index), segment.seconds)
                }
            }
        }
        append(.arrive, nil)
        return result
    }

    static func durationLabel(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0, seconds / 60 < Double(Int.max) else { return "?" }
        return seconds < 60 ? "<1 min" : "\(Int(ceil(seconds / 60))) min"
    }

    static func arrival(for route: RouteOption) -> String {
        guard let date = arrivalDate(for: route) else { return "Arrival unavailable" }
        return "Arrive " + date.formatted(date: .omitted, time: .shortened)
    }

    /// Destination arrival includes the exit walk; never use "now + duration" for future trips.
    static func arrivalDate(for route: RouteOption) -> Date? {
        guard let last = route.transitSteps.last,
              let iso = last.arrivalISO,
              let ride = route.transitSegments.lastIndex(where: { !$0.isWalk }),
              route.transitSegments[ride].rideIndex == route.transitSteps.count - 1 else {
            return nil
        }
        let formatter = ISO8601DateFormatter()
        var date = formatter.date(from: iso)
        if date == nil {
            formatter.formatOptions.insert(.withFractionalSeconds)
            date = formatter.date(from: iso)
        }
        let walks = route.transitSegments.dropFirst(ride + 1)
        guard let date, walks.allSatisfy({ $0.isWalk && ($0.seconds ?? 0).isFinite && ($0.seconds ?? 0) > 0 }) else {
            return nil
        }
        let seconds = walks.reduce(0) { $0 + ($1.seconds ?? 0) }
        guard seconds.isFinite else { return nil }
        return date.addingTimeInterval(seconds)
    }
}
