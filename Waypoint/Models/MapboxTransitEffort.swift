import Foundation

/// Comparisons describe only the returned itineraries, not service reliability or accessibility.
enum MapboxTransitEffort {
    /// Sum before rounding, including access, transfer and destination walks. Missing estimates
    /// stay unknown; old cached routes must never look like zero-walking options.
    static func walkingMinutes(durations: [String?]) -> Int? {
        guard !durations.isEmpty else { return nil }
        var total = 0.0
        for raw in durations {
            guard let raw, raw.hasSuffix("s"),
                  let seconds = Double(raw.dropLast()), seconds.isFinite, seconds >= 0 else { return nil }
            total += seconds
        }
        guard total.isFinite, total < Double(Int.max) else { return nil }
        return Int(ceil(total / 60))
    }

    static func summary(for route: RouteOption) -> String? {
        guard !route.transitSteps.isEmpty else { return nil }
        let transfers = route.transitSteps.count - 1
        let rides = transfers == 0 ? "No transfers" : "\(transfers) transfer\(transfers == 1 ? "" : "s")"
        guard let minutes = route.transitWalkingMinutes else { return rides }
        let walk = minutes == 0 ? "Under 1 min walking" : "About \(minutes) min walking"
        return "\(rides) · \(walk)"
    }

    static func comparison(for route: RouteOption, alternatives: [RouteOption]) -> String? {
        guard !route.transitSteps.isEmpty, route.travelTime.isFinite, route.travelTime > 0,
              let fastest = alternatives.filter({
                  !$0.transitSteps.isEmpty && $0.travelTime.isFinite && $0.travelTime > 0
              }).min(by: { $0.travelTime < $1.travelTime }),
              route.id != fastest.id else { return nil }
        var benefits: [String] = []
        let fewer = fastest.transitSteps.count - route.transitSteps.count
        if fewer > 0 { benefits.append("\(fewer) fewer transfer\(fewer == 1 ? "" : "s")") }
        if let walk = route.transitWalkingMinutes, let baseline = fastest.transitWalkingMinutes,
           baseline - walk >= 2 {
            benefits.append("\(baseline - walk) min less walking")
        }
        guard !benefits.isEmpty else { return nil }
        let seconds = max(0, route.travelTime - fastest.travelTime)
        guard seconds < Double(Int.max) else { return nil }
        let extra = Int(ceil(seconds / 60))
        let cost = extra == 0 ? "same estimated time" : "about \(extra) min longer"
        return benefits.joined(separator: " · ") + " — " + cost + " vs. fastest option"
    }
}
