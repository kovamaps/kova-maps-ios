import Foundation

/// The transit itinerary as the detail sheet lists it, built only from what the provider and the
/// bundled MTA data actually say. Kept apart from SwiftUI so the mapping can be tested.
enum TransitItinerary {
    /// One step of the provider's response, reduced to what ordering needs.
    struct RawStep: Equatable {
        let isWalk: Bool
        /// Which ride this step is, for a ride; nil for a walk.
        let rideIndex: Int?
        /// The provider's own duration for this step; nil or 0 when it didn't say.
        let seconds: Double?
    }

    private static func ordered(_ steps: [RawStep], rideCount: Int) -> Bool {
        let rides = steps.filter { !$0.isWalk }
        return rides.count == rideCount && rides.enumerated().allSatisfy { $0.element.rideIndex == $0.offset }
    }

    /// A missing instruction duration makes the approach time unknown, even if other
    /// instructions have times. Only a ride as the very first step proves a zero walk.
    static func boardingWalk(steps: [RawStep], rideCount: Int) -> Int? {
        guard rideCount > 0, ordered(steps, rideCount: rideCount) else { return nil }
        let approach = steps.prefix(while: { $0.isWalk })
        guard !approach.isEmpty else { return 0 }
        var total = 0.0
        for step in approach {
            guard let seconds = step.seconds, seconds.isFinite, seconds > 0 else { return nil }
            total += seconds
        }
        return walkMinutes(seconds: total)
    }

    /// Walks and rides in the order they are travelled.
    ///
    /// Google returns a walk as several steps, one per instruction ("Head north", "Turn left"),
    /// so consecutive walk steps are added up into the one walk a rider sees, and the walk from
    /// the last stop to the destination is kept. A walk with no known duration is left out rather
    /// than shown as "0 min". When the steps don't account for every ride exactly once, in order,
    /// the walks can't be placed with confidence, so only the rides are returned.
    static func legs(steps: [RawStep], rides: [TransitStep]) -> [DirectionsLeg] {
        let ridesOnly = rides.map { DirectionsLeg.transit($0) }
        guard !steps.isEmpty, ordered(steps, rideCount: rides.count) else { return ridesOnly }

        var legs: [DirectionsLeg] = []
        var walkSeconds: Double = 0
        func closeWalk() {
            if let minutes = walkMinutes(seconds: walkSeconds) { legs.append(.walk(minutes: minutes)) }
            walkSeconds = 0
        }
        for step in steps {
            if step.isWalk {
                if let seconds = step.seconds, seconds.isFinite, seconds > 0 { walkSeconds += seconds }
            } else if let index = step.rideIndex {
                closeWalk()
                legs.append(.transit(rides[index]))
            }
        }
        closeWalk()
        return legs
    }

    /// Whole minutes, rounded up so a 40-second walk reads "1 min" rather than vanishing; nil for
    /// no time at all.
    static func walkMinutes(seconds: Double) -> Int? {
        guard seconds.isFinite, seconds > 0, seconds / 60 < Double(Int.max) else { return nil }
        return Int((seconds / 60).rounded(.up))
    }

    /// When the trip reaches the destination: the last ride's scheduled arrival plus the walks
    /// after it. Nil when the last ride has no arrival time.
    static func arrivalDate(legs: [DirectionsLeg]) -> Date? {
        guard let lastRide = legs.lastIndex(where: { if case .transit = $0 { return true } else { return false } }),
              case .transit(let step) = legs[lastRide],
              let iso = step.arrivalISO,
              let arrival = Formatters.iso8601.date(from: iso) else { return nil }
        let walkMinutes = legs[(lastRide + 1)...].reduce(0) { total, leg in
            if case .walk(let minutes) = leg { return total + minutes }
            return total
        }
        return arrival.addingTimeInterval(Double(walkMinutes) * 60)
    }

    // MARK: - Wording

    /// Where a walk leads: the next ride's stop, or the destination after the last ride.
    static func walkTitle(at index: Int, in legs: [DirectionsLeg], destinationName: String) -> String {
        let nextRide = legs.dropFirst(index + 1).lazy.compactMap { leg -> TransitStep? in
            if case .transit(let step) = leg { return step }
            return nil
        }.first
        if let nextRide {
            let stop = nextRide.departureStop.trimmingCharacters(in: .whitespacesAndNewlines)
            return stop.isEmpty ? "Walk to your stop" : "Walk to \(stop)"
        }
        let destination = destinationName.trimmingCharacters(in: .whitespacesAndNewlines)
        return destination.isEmpty ? "Walk to your destination" : "Walk to \(destination)"
    }

    /// "Board the A" for the first ride, "Transfer to the A" for any ride after it.
    static func boardTitle(line: String, isTransfer: Bool) -> String {
        isTransfer ? "Transfer to the \(line)" : "Board the \(line)"
    }

    /// "Exit at Atlantic Av-Barclays Ctr", or a plain "Get off" when the provider named no stop.
    static func exitTitle(stop: String) -> String {
        let name = stop.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Get off" : "Exit at \(name)"
    }

    /// "Toward Flatbush Av-Brooklyn College"; nil when there's no headsign to show.
    static func headsignText(_ headsign: String?) -> String? {
        guard let value = headsign?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return "Toward \(value)"
    }

    /// "Subway · MTA New York City Transit". Either half is dropped when it wasn't returned, and
    /// the whole line is nil when neither was.
    static func operatorText(vehicleName: String?, agency: String?) -> String? {
        let parts = [vehicleName, agency]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var unique: [String] = []
        for part in parts where !unique.contains(where: { $0.caseInsensitiveCompare(part) == .orderedSame }) {
            unique.append(part)
        }
        return unique.isEmpty ? nil : unique.joined(separator: " · ")
    }

    /// Scheduled minutes on board, from the ride's own departure and arrival times.
    static func rideMinutes(departureISO: String?, arrivalISO: String?) -> Int? {
        guard let departureISO, let arrivalISO,
              let start = Formatters.iso8601.date(from: departureISO),
              let end = Formatters.iso8601.date(from: arrivalISO) else { return nil }
        let minutes = Int(end.timeIntervalSince(start) / 60)
        return minutes > 0 ? minutes : nil
    }

    /// "Ride 8 stops, 17 min" — each half dropped when it isn't known.
    static func rideSummary(numStops: Int?, minutes: Int?) -> String {
        var parts: [String] = []
        if let stops = numStops, stops > 0 {
            parts.append("Ride \(stops) stop\(stops == 1 ? "" : "s")")
        }
        if let minutes { parts.append("\(minutes) min") }
        return parts.isEmpty ? "Ride" : parts.joined(separator: ", ")
    }

    /// The same summary spoken in full: "Ride 8 stops, 17 minutes".
    static func spokenRideSummary(numStops: Int?, minutes: Int?) -> String {
        var parts: [String] = []
        if let stops = numStops, stops > 0 {
            parts.append("Ride \(stops) stop\(stops == 1 ? "" : "s")")
        }
        if let minutes { parts.append("\(minutes) minute\(minutes == 1 ? "" : "s")") }
        return parts.isEmpty ? "Ride" : parts.joined(separator: ", ")
    }

    /// "Direct" or "1 transfer"; nil for a trip with no rides.
    static func transfersText(rideCount: Int) -> String? {
        guard rideCount > 0 else { return nil }
        let transfers = rideCount - 1
        return transfers == 0 ? "Direct" : "\(transfers) transfer\(transfers == 1 ? "" : "s")"
    }

    /// The header's second line: "33 min · 1 transfer · $2.90", leaving out what isn't known.
    static func tripFacts(duration: String?, rideCount: Int, fare: String?) -> String? {
        let parts = [duration, transfersText(rideCount: rideCount), fare.map { "\($0) fare" }]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What goes under each live departure chip. GTFS-RT says when a train comes, not whether
    /// it's late, so a subway chip shows the clock time; a bus chip shows how many stops away the
    /// bus is when Bus Time reports it.
    static func departureChipDetail(time: Date, stopsAway: Int?) -> String {
        if let stopsAway, stopsAway >= 0 {
            return stopsAway == 0 ? "At the stop" : "\(stopsAway) stop\(stopsAway == 1 ? "" : "s") away"
        }
        return Formatters.clockTime.string(from: time)
    }

    /// "Departs in 6 minutes, live, 1 stop away".
    static func departureChipAccessibilityLabel(minutes: Int, detail: String) -> String {
        let when = minutes == 0 ? "Departs now" : "Departs in \(minutes) minute\(minutes == 1 ? "" : "s")"
        return "\(when), live, \(detail)"
    }

    /// "1 minute", "6 minutes": for VoiceOver, where "1 minutes" is read as written.
    static func spokenMinutes(_ minutes: Int) -> String {
        minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }

    /// "Departs now, then in 6 and 12 minutes" — the live board as a sentence.
    static func spokenDepartures(_ minutes: [Int]) -> String {
        let shown = Array(minutes.prefix(3))
        guard let first = shown.first else { return "" }
        let lead = first == 0 ? "Departs now" : "Departs in \(spokenMinutes(first))"
        let rest = shown.dropFirst().map { spokenMinutes($0) }
        guard !rest.isEmpty else { return lead }
        return lead + ", then in " + ListFormatter.localizedString(byJoining: rest)
    }
}

