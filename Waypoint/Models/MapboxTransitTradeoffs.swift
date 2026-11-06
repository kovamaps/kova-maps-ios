import Foundation

/// Presentation-only comparison of the transit alternatives already returned by the provider.
/// Never infer total walking from `transitLegs`: that display list can omit the final walk.
enum MapboxTransitTradeoffs {
    enum Preference: String, CaseIterable, Identifiable {
        case fastest = "Fastest"
        case lessWalking = "Less walking"
        case fewerTransfers = "Fewer transfers"
        var id: Self { self }
    }

    static func walkingMinutes(_ route: RouteOption) -> Int? {
        guard !route.transitSteps.isEmpty, !route.transitSegments.isEmpty,
              route.transitSegments.filter({ !$0.isWalk }).count == route.transitSteps.count else { return nil }
        let walks = route.transitSegments.filter(\.isWalk)
        // Missing/zero durations are decoded as zero by the provider. Treat them as unknown.
        guard walks.allSatisfy({ ($0.seconds ?? 0).isFinite && ($0.seconds ?? 0) > 0 }) else { return nil }
        let seconds = walks.reduce(0) { $0 + ($1.seconds ?? 0) }
        guard seconds.isFinite, seconds < Double(Int.max / 60) else { return nil }
        return Int(ceil(seconds / 60))
    }

    static func transfers(_ route: RouteOption) -> Int? {
        route.transitSteps.isEmpty ? nil : route.transitSteps.count - 1
    }

    static func ranked(_ routes: [RouteOption], by preference: Preference) -> [RouteOption] {
        func score(_ route: RouteOption) -> Double {
            switch preference {
            case .fastest: return route.travelTime.isFinite && route.travelTime > 0 ? route.travelTime : .infinity
            case .lessWalking: return walkingMinutes(route).map(Double.init) ?? .infinity
            case .fewerTransfers: return transfers(route).map(Double.init) ?? .infinity
            }
        }
        return routes.enumerated().sorted { lhs, rhs in
            let a = score(lhs.element), b = score(rhs.element)
            if a != b { return a < b }
            let aTime = lhs.element.travelTime, bTime = rhs.element.travelTime
            if aTime.isFinite, bTime.isFinite, aTime != bTime { return aTime < bTime }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    static func summary(_ route: RouteOption, among routes: [RouteOption]) -> String {
        var parts: [String] = []
        if let count = transfers(route) {
            parts.append(count == 0 ? "Direct ride" : "\(count) transfer\(count == 1 ? "" : "s")")
        }
        parts.append(walkingMinutes(route).map { "~\($0) min walking" } ?? "Walking time unavailable")
        let times = routes.map(\.travelTime).filter { $0.isFinite && $0 > 0 }
        if let fastest = times.min(), route.travelTime.isFinite, route.travelTime > fastest {
            let extra = ceil((route.travelTime - fastest) / 60)
            if extra < Double(Int.max) { parts.append("+\(Int(extra)) min vs fastest") }
        }
        return parts.joined(separator: " · ")
    }
}
