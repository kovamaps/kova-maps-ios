import Foundation

/// Keep the scheduled rehearsal independent of the two live ride predictions.
enum MapboxConnectionLab {
    struct Connection: Identifiable {
        let id: Int
        let arrivingLine: String
        let departingLine: String
        let arrivalStop: String
        let departureStop: String
        let scheduledBoard: Date?
        let scheduledArrival: Date?
        let scheduledGap: TimeInterval?
        let walkingSeconds: TimeInterval?

        // Same station access allowance used by TransitCatchability. No platform geometry.
        static let boardingBuffer: TimeInterval = 120

        func liveMargin(inbound: ConnectionPredictions.Match, outbound: ConnectionPredictions.Match,
                        now: Date) -> TimeInterval? {
            guard inbound.current(at: now), let arrival = inbound.arrival,
                  arrival > inbound.board, outbound.board > inbound.board else { return nil }
            return margin(arriving: arrival, outbound: outbound, now: now)
        }

        /// When the lab opens onboard the feed may have already dropped the boarding
        /// stop. Don't infer a train from its exit alone. Label this scenario separately.
        func onScheduleMargin(outbound: ConnectionPredictions.Match, now: Date) -> TimeInterval? {
            guard let scheduledBoard, scheduledBoard <= now, let scheduledArrival,
                  scheduledArrival > scheduledBoard else { return nil }
            return margin(arriving: scheduledArrival, outbound: outbound, now: now)
        }

        private func margin(arriving arrival: Date, outbound: ConnectionPredictions.Match,
                            now: Date) -> TimeInterval? {
            guard scheduledGap != nil, let walkingSeconds, outbound.current(at: now),
                  outbound.board > now else { return nil }
            // Once walking, never promise more spare time than remains until departure.
            let ready = arrival.addingTimeInterval(walkingSeconds + Self.boardingBuffer)
            return outbound.board.timeIntervalSince(max(ready, now))
        }

        func cushion(delayMinutes: Double) -> TimeInterval? {
            guard let scheduledGap, let walkingSeconds,
                  delayMinutes.isFinite, (0...15).contains(delayMinutes) else { return nil }
            return scheduledGap - walkingSeconds - delayMinutes * 60
        }
    }

    static func connections(for route: RouteOption) -> [Connection] {
        guard route.transitSteps.count > 1 else { return [] }
        let segments = route.transitSegments
        let rides = segments.enumerated().filter { !$0.element.isWalk }
        // Reject partial, duplicate or out-of-order mappings instead of assuming no walk.
        let complete = rides.map { $0.element.rideIndex } == route.transitSteps.indices.map { Optional($0) }
        return (1..<route.transitSteps.count).map { index in
            let inbound = route.transitSteps[index - 1]
            let outbound = route.transitSteps[index]
            let arrival = date(inbound.arrivalISO)
            var gap: TimeInterval?
            if let arrival, let departure = date(outbound.departureISO) {
                let seconds = departure.timeIntervalSince(arrival)
                if seconds.isFinite, seconds >= 0 { gap = seconds }
            }
            var walking: TimeInterval?
            if complete {
                let between = segments[(rides[index - 1].offset + 1)..<rides[index].offset]
                if between.allSatisfy({ $0.isWalk && ($0.seconds ?? 0).isFinite && ($0.seconds ?? 0) > 0 }) {
                    let sum = between.reduce(0) { $0 + ($1.seconds ?? 0) }
                    if sum > 0, sum.isFinite {
                        walking = sum
                    } else if between.isEmpty, inbound.usesMTAData, outbound.usesMTAData,
                              let first = MTASubwayData.connectionStations(line: inbound.displayLine,
                                  from: inbound.departureStop, to: inbound.arrivalStop),
                              let second = MTASubwayData.connectionStations(line: outbound.displayLine,
                                  from: outbound.departureStop, to: outbound.arrivalStop),
                              first.exit == second.boarding {
                        walking = 0
                    }
                }
            }
            return Connection(id: index, arrivingLine: inbound.displayLine, departingLine: outbound.displayLine,
                              arrivalStop: inbound.arrivalStop, departureStop: outbound.departureStop,
                              scheduledBoard: date(inbound.departureISO), scheduledArrival: arrival,
                              scheduledGap: gap, walkingSeconds: walking)
        }
    }

    static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, abs(seconds) < 86_400 * 365 else { return "Unavailable" }
        let magnitude = Int(abs(seconds).rounded(.down))
        return "\(magnitude / 60)m \(magnitude % 60)s"
    }
}
