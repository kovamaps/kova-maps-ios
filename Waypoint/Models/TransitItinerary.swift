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

    /// Walks and rides in the order they are travelled.
    ///
    /// Google returns a walk as several steps, one per instruction ("Head north", "Turn left"),
    /// so consecutive walk steps are added up into the one walk a rider sees, and the walk from
    /// the last stop to the destination is kept. A walk with no known duration is left out rather
    /// than shown as "0 min". When the steps don't account for every ride exactly once, in order,
    /// the walks can't be placed with confidence, so only the rides are returned.
    static func legs(steps: [RawStep], rides: [TransitStep]) -> [DirectionsLeg] {
        let ridesOnly = rides.map { DirectionsLeg.transit($0) }
        let rideOrder = steps.compactMap { $0.isWalk ? nil : $0.rideIndex }
        guard !steps.isEmpty, rideOrder == Array(rides.indices) else { return ridesOnly }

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
        return nextRide.map(walkTitle(to:)) ?? walkTitle(toDestination: destinationName)
    }

    /// "Walk to 34 St–Herald Sq station"; a bus stop or a pier goes by its name alone.
    static func walkTitle(to ride: TransitStep) -> String {
        let stop = ride.departureStop.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stop.isEmpty else { return "Walk to your stop" }
        let saysWhat = ["station", "terminal", "stop"].contains { stop.localizedCaseInsensitiveContains($0) }
        return "Walk to \(stop)" + (ride.vehicleNoun == "train" && !saysWhat ? " station" : "")
    }

    static func walkTitle(toDestination name: String) -> String {
        let destination = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return destination.isEmpty ? "Walk to your destination" : "Walk to \(destination)"
    }

    /// "0.2 miles, about 5 min", each half only when it's known.
    static func walkDetail(metres: Double?, seconds: Double?, usesMiles: Bool = Preferences.usesMiles()) -> String? {
        walkDetail(metres: metres, minutes: seconds.flatMap(walkMinutes(seconds:)), usesMiles: usesMiles)
    }

    static func walkDetail(metres: Double?, minutes: Int?, usesMiles: Bool = Preferences.usesMiles()) -> String? {
        let distance = metres.flatMap { $0 >= 10 ? SpeedCameraAlert.spoken(Units.formatDistance(meters: $0, usesMiles: usesMiles)) : nil }
        let time = minutes.map { "about \($0) min" }
        guard let distance else { return time.map { $0.prefix(1).uppercased() + $0.dropFirst() } }
        return time.map { "\(distance), \($0)" } ?? distance
    }

    /// The metres walked before each ride, and after the last (index `rideCount`), from the
    /// route's own walking legs. Nil where the provider sent no path for that walk.
    static func walkMetres(segments: [TransitSegment], rideCount: Int) -> [Double?] {
        var metres = [Double?](repeating: nil, count: rideCount + 1)
        var ride = 0
        for segment in segments {
            if let index = segment.rideIndex { ride = index + 1; continue }
            guard segment.isWalk, metres.indices.contains(ride) else { continue }
            metres[ride] = (metres[ride] ?? 0) + TransitPath(segment.coordinates).length
        }
        return metres
    }

    /// "Board the L train", "Board the M15 bus".
    static func boardTitle(line: String, vehicle: String?) -> String { "Board the \(service(line, vehicle))" }

    /// "Transfer to the L train", under the stop where the ride before it ends.
    static func transferTitle(line: String, vehicle: String?) -> String { "Transfer to the \(service(line, vehicle))" }

    private static func service(_ line: String, _ vehicle: String?) -> String {
        // "Staten Island Ferry ferry"
        guard let vehicle, !line.localizedCaseInsensitiveContains(vehicle) else { return line }
        return "\(line) \(vehicle)"
    }

    /// "Exit train at Atlantic Av-Barclays Ctr", or a plain "Get off" when the provider named no stop.
    static func exitTitle(stop: String, vehicle: String?) -> String {
        let name = stop.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "Get off" }
        return "Exit \(vehicle.map { "\($0) " } ?? "")at \(name)"
    }

    /// The cue that your stop is coming: "After Morgan Av", or "Next stop" for a one-stop ride.
    static func exitDetail(numStops: Int?, stopBefore: String?) -> String? {
        if numStops == 1 { return "Next stop" }
        return stopBefore.map { "After \($0)" }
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

    static func stopsAway(_ stops: Int) -> String {
        stops <= 0 ? "At the stop" : "\(stops) stop\(stops == 1 ? "" : "s") away"
    }

    /// What goes under each live departure chip. GTFS-RT says when a train comes, not whether
    /// it's late, so a subway chip shows the clock time; a bus chip shows how many stops away the
    /// bus is when Bus Time reports it.
    static func departureChipDetail(time: Date, stopsAway: Int?) -> String {
        if let stopsAway, stopsAway >= 0 {
            return Self.stopsAway(stopsAway)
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

    /// "Departs now", "Departs in 2, 3 min", "Departs now, 5 min": the next live departures.
    static func departures(_ minutes: [Int]) -> String {
        let shown = Array(minutes.prefix(3))
        guard let first = shown.first else { return "" }
        if first == 0 {
            let later = shown.dropFirst().map(String.init)
            return later.isEmpty ? "Departs now" : "Departs now, \(later.joined(separator: ", ")) min"
        }
        return "Departs in \(shown.map(String.init).joined(separator: ", ")) min"
    }

    /// "Departs 6:39 PM, in 6 min": the timetable's time.
    static func scheduledDeparture(_ time: Date, now: Date) -> String {
        let clock = Formatters.clockTime.string(from: time)
        let minutes = Int((time.timeIntervalSince(now) / 60).rounded(.up))
        // An hour and more away the clock says it better.
        guard minutes > 0, minutes < 60 else { return minutes == 0 ? "Departs now" : "Scheduled \(clock)" }
        return "Departs \(clock), in \(minutes) min"
    }
}
