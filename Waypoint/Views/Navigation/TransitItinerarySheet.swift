import SwiftUI

/// The step-by-step transit itinerary: walk to the station, board the line, ride N stops, exit,
/// walk to the destination, arrive.
///
/// Transit routes have no `RouteStep` turn-by-turn list, so the generic steps sheet just said
/// "Turn-by-turn steps aren't available for this route" — accurate, but useless for the mode
/// where the itinerary *is* the directions. Every value here comes from the Google transit
/// response, the bundled MTA stop data or the MTA's live feeds; anything none of them returned
/// is left out rather than filled in. The wording and the walk/ride order live in
/// `TransitItinerary`, where they're tested.
struct TransitItinerarySheet: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let route: RouteOption
    let destinationName: String
    /// False when the trip was planned for a later departure or arrival time: then the live
    /// "catch this train" cue would be advice for the wrong moment.
    var isLeavingNow: Bool = true
    let onClose: () -> Void

    /// Which rides have their stop list open. Keyed by step so a multi-leg trip tracks each
    /// ride independently.
    @State private var expandedStepIDs: Set<UUID> = []
    /// One MTA feed per ride, so a transfer's own line alerts show on that ride and not the
    /// first ride's on every leg.
    @State private var rideRealtime: [UUID: MTARealtimeService] = [:]
    @State private var busRealtime = MTABusRealtimeService()
    /// The rides `rideRealtime` is for.
    @State private var liveRideIDs: [UUID] = []
    @State private var isForeground = PhoneScreen.showsApp

    private struct LiveDataKey: Equatable {
        let rides: [UUID]
        let isForeground: Bool
    }

    @ScaledMetric(relativeTo: .subheadline) private var connectorHeight: CGFloat = 24
    @ScaledMetric(relativeTo: .subheadline) private var stopConnectorHeight: CGFloat = 26

    private var legs: [DirectionsLeg] { route.transitLegs }
    private var firstRide: TransitStep? { route.transitSteps.first }

    var body: some View {
        NavigationStack {
            List {
                summarySection

                ForEach(Array(legs.enumerated()), id: \.offset) { index, leg in
                    switch leg {
                    case .walk(let minutes):
                        walkRow(index: index, minutes: minutes)
                    case .transit(let step):
                        rideRows(for: step)
                    }
                }

                arriveSection
            }
            .navigationTitle(destinationName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onClose)
                }
            }
        }
        .presentationDetents([.medium, .large])
        // Keyed by the rides: a reroute while the sheet is open brings new steps (new ids), and
        // the feeds start over for them instead of leaving the new rides with no live data.
        // And by being on screen: a trip keeps the app running with the phone locked, and the
        // feeds went on being fetched for nobody. Coming back keeps the last board and
        // refreshes it at once.
        .tracksForeground($isForeground)
        .task(id: LiveDataKey(rides: route.transitSteps.map(\.id), isForeground: isForeground)) {
            guard isForeground else { return }
            let rides = route.transitSteps.map(\.id)
            let isResuming = rides == liveRideIDs
            if !isResuming {
                rideRealtime = [:]
                busRealtime = MTABusRealtimeService()
                liveRideIDs = rides
            }
            await keepLiveDataCurrent(refreshingFirst: isResuming)
        }
    }

    // MARK: Live data

    /// Keeps the board and alerts current while the sheet is open: a prediction from five
    /// minutes ago is how riders miss trains. Cancelled automatically when the sheet closes.
    private func keepLiveDataCurrent(refreshingFirst: Bool) async {
        // The live feeds are the MTA's; a ride anywhere else has none, and shows scheduled times.
        let rides = route.transitSteps.filter(\.usesMTAData)
        guard !rides.isEmpty else { return }
        for ride in rides where rideRealtime[ride.id] == nil {
            rideRealtime[ride.id] = MTARealtimeService()
        }
        let feeds = rides.compactMap { ride in
            rideRealtime[ride.id].map { (line: ride.displayLine, from: ride.departureStop, to: ride.arrivalStop, service: $0) }
        }
        var first = !refreshingFirst
        while !Task.isCancelled {
            let force = !first
            var delay: TimeInterval = 30
            busRealtime.dropStale()
            // In ride order, so the first ride's departure board, the one the rider acts on
            // now, is never waiting behind a later line's feed. The alerts feed is one file for
            // every line: fetched once and handed on, so a refresh costs two requests whatever
            // the number of rides. Later rides read only alerts (no departure fetch, no wait).
            var alertsSource = MTARealtimeService.AlertsSource.fetch
            for (index, feed) in feeds.enumerated() {
                if let payload = await feed.service.load(
                    line: feed.line, boardingStop: feed.from, exitStop: feed.to, force: force,
                    wantsDepartures: index == 0, alertsFrom: alertsSource
                ) {
                    alertsSource = .shared(payload)
                }
                guard !Task.isCancelled else { return }
            }
            // Buses aren't on GTFS-RT, so when the subway feeds have nothing for the first ride
            // try Bus Time with the boarding stop's GTFS id.
            if let ride = firstRide, ride.usesMTAData, let service = rideRealtime[ride.id],
               service.departures.isEmpty, service.status == .idle,
               let stops = MTASubwayData.busRide(line: ride.displayLine, from: ride.departureStop, to: ride.arrivalStop,
                                                 departure: ride.departureCoordinate, arrival: ride.arrivalCoordinate) {
                // A shared answer can have less than 30 s left: ask again when the card does.
                let freshFor = await busRealtime.load(line: stops.line, boardingStopID: "MTA_\(stops.boarding)", direction: stops.direction, force: force)
                delay = MTABusRealtimeService.pollDelay(freshFor: freshFor)
            }
            first = false
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
    }

    /// The one ride that says alerts couldn't be fetched: the feed is shared by every line, so
    /// the note once is the whole story, not repeated on each ride.
    private var alertsNoteRideID: UUID? {
        route.transitSteps.first { step in
            rideRealtime[step.id].map { $0.alertsChecked && !$0.alertsAvailable } ?? false
        }?.id
    }

    private var firstRideRealtime: MTARealtimeService? {
        firstRide.flatMap { rideRealtime[$0.id] }
    }

    /// The next few real vehicles at the first boarding stop, from whichever feed serves the
    /// mode — GTFS-RT for subway, Bus Time for buses. Only the first ride gets these: for a
    /// later ride they'd be departures for now, not for when the rider gets there.
    private var liveChips: [DepartureBoard.Chip] {
        if let departures = firstRideRealtime?.departures, !departures.isEmpty {
            return departures.map {
                .init(minutes: $0.minutesAway,
                      detail: TransitItinerary.departureChipDetail(time: $0.time, stopsAway: nil))
            }
        }
        return busRealtime.arrivals.filter(\.isLive).map {
            .init(minutes: $0.minutesAway,
                  detail: TransitItinerary.departureChipDetail(time: $0.time, stopsAway: $0.stopsAway))
        }
    }

    private var catchableDepartureText: String? {
        guard isLeavingNow, let realtime = firstRideRealtime, case .live = realtime.status,
              !realtime.departures.isEmpty else { return nil }
        // A trip that starts at the station has no walk first: no walk, just the time to enter.
        let walkMinutes: Int
        switch legs.first {
        case .walk(let minutes)?: walkMinutes = minutes
        case .transit?: walkMinutes = 0
        case nil: return nil
        }
        return TransitCatchability.message(walkMinutes: walkMinutes,
                                           departures: realtime.departures.map(\.minutesAway))
    }

    // MARK: Summary and arrival

    private var arrivalDate: Date? { TransitItinerary.arrivalDate(legs: legs) }

    /// "Departs 2:46 PM · Arrive 3:12 PM", each half only when the response gave its time.
    private var timesLine: String? {
        let parts = [route.departureText, arrivalDate.map { "Arrive \(Formatters.clockTime.string(from: $0))" }]
            .compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var factsLine: String? {
        TransitItinerary.tripFacts(duration: nil, rideCount: route.transitSteps.count, fare: route.fare)
    }

    @ViewBuilder
    private var summarySection: some View {
        let hasDuration = route.travelTime > 0
        if hasDuration || timesLine != nil || factsLine != nil {
            Section {
                VStack(alignment: .leading, spacing: 3) {
                    if hasDuration {
                        Text(route.formattedDuration)
                            .font(.title2.weight(.bold))
                    }
                    if let timesLine {
                        Text(timesLine)
                            .font(.subheadline.weight(.medium))
                    }
                    if let factsLine {
                        Text(factsLine)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    [hasDuration ? route.spokenDuration : nil, timesLine, factsLine]
                        .compactMap { $0 }
                        .joined(separator: ", ")
                )
            }
        }
    }

    private var arriveSection: some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Arrive")
                        .font(.headline)
                    Text(destinationName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let arrivalDate {
                        Text("About \(Formatters.clockTime.string(from: arrivalDate))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: "mappin.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.red)
            }
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Walks

    private func walkRow(index: Int, minutes: Int) -> some View {
        let title = TransitItinerary.walkTitle(at: index, in: legs, destinationName: destinationName)
        let ridesBefore = legs.prefix(index).filter { if case .transit = $0 { true } else { false } }.count
        let metres = TransitItinerary.walkMetres(segments: route.transitSegments, rideCount: route.transitSteps.count)[ridesBefore]
        let detail = TransitItinerary.walkDetail(metres: metres, minutes: minutes)
        return Section {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                    if let detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: "figure.walk")
                    .font(.title2)
                    .foregroundStyle(.primary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([title, detail].compactMap { $0 }.joined(separator: ", "))
        }
    }

    // MARK: Rides

    @ViewBuilder
    private func rideRows(for step: TransitStep) -> some View {
        let isFirstRide = step.id == firstRide?.id
        let realtime = rideRealtime[step.id]
        let chips = isFirstRide ? liveChips : []
        let title = TransitItinerary.boardTitle(line: step.displayLine, vehicle: step.vehicleNoun)
        let headsign = TransitItinerary.headsignText(step.headsign)
        let operatorLine = TransitItinerary.operatorText(vehicleName: step.vehicleName, agency: step.agency)

        Section {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.headline)
                        if let headsign {
                            Text(headsign)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if let operatorLine {
                            Text(operatorLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    // Wrap rather than truncate at the accessibility text sizes.
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(
                        [title, headsign, operatorLine].compactMap { $0 }.joined(separator: ", ")
                    )
                    .accessibilityAddTraits(.isHeader)

                    if !chips.isEmpty {
                        // Live from the MTA. The green glyph is Apple's realtime convention and
                        // only appears when the times genuinely are live.
                        HStack(spacing: 6) {
                            Text(TransitItinerary.departures(chips.map(\.minutes)))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Image(systemName: "dot.radiowaves.up.forward")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(TransitItinerary.spokenDepartures(chips.map(\.minutes)) + ", live")
                    } else if let departure = step.formattedDepartureTime {
                        Text("Departs \(departure)")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    if isFirstRide, let realtime, let freshness = TransitFreshness.text(for: realtime.status, now: Date()) {
                        // Say how current the times are, or that they aren't live at all.
                        Text(freshness)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if isFirstRide, let catchableDepartureText {
                        Label(catchableDepartureText, systemImage: "figure.walk.arrival")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(step.tintColor)
                            .padding(.top, 4)
                    }

                    if !chips.isEmpty {
                        DepartureBoard(chips: chips, tint: step.tintColor)
                            .padding(.top, 6)
                    }

                    if let realtime {
                        alerts(realtime, notesUnavailable: step.id == alertsNoteRideID)
                    }
                }
            } icon: {
                LineGlyph(step: step)
            }
        }

        let exitDetail = TransitItinerary.exitDetail(numStops: step.numStops, stopBefore: intermediateStops(for: step)?.last.map { step.stopName($0.stop.name) })
        Section {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(TransitItinerary.exitTitle(stop: step.arrivalStop, vehicle: step.vehicleNoun))
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    // The stop before yours: the cue to get up.
                    if let exitDetail {
                        Text(exitDetail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let arrival = step.formattedArrivalTime {
                        Text("Arrives \(arrival)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: "rectangle.portrait.and.arrow.right")
                    .font(.title2)
                    .foregroundStyle(.primary)
            }
            .accessibilityElement(children: .combine)

            rideStops(for: step)
        }
    }

    private func ride(after step: TransitStep) -> TransitStep? {
        guard let index = route.transitSteps.firstIndex(where: { $0.id == step.id }), index + 1 < route.transitSteps.count else { return nil }
        return route.transitSteps[index + 1]
    }

    /// The line's current alerts, or a note that they couldn't be fetched, so "no alerts" is
    /// never mistaken for good service.
    @ViewBuilder
    private func alerts(_ realtime: MTARealtimeService, notesUnavailable: Bool) -> some View {
        if notesUnavailable {
            Text("Service alerts unavailable. Check the MTA before you go.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        ForEach(realtime.alerts, id: \.self) { alert in
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.white, .orange)
                    .accessibilityHidden(true)
                Text(alert)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.top, 4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Service alert: \(alert)")
        }
    }

    /// Boarding stop, the ride, exit stop. When the bundled MTA data can resolve this line the
    /// intermediate stops expand inline with their scheduled timings; otherwise it stays a plain
    /// count rather than inventing a stop list.
    private func rideStops(for step: TransitStep) -> some View {
        let tint = step.tintColor
        let minutes = TransitItinerary.rideMinutes(departureISO: step.departureISO, arrivalISO: step.arrivalISO)
        let summary = TransitItinerary.rideSummary(numStops: step.numStops, minutes: minutes)
        let spokenSummary = TransitItinerary.spokenRideSummary(numStops: step.numStops, minutes: minutes)
        let isExpanded = expandedStepIDs.contains(step.id)

        return VStack(alignment: .leading, spacing: 8) {
            stopRow(name: step.departureStop, tint: tint, isExit: false)

            if let stops = intermediateStops(for: step) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                        if isExpanded {
                            expandedStepIDs.remove(step.id)
                        } else {
                            expandedStepIDs.insert(step.id)
                        }
                    }
                } label: {
                    HStack(spacing: 10) {
                        connector(tint: tint)
                        Text(isExpanded ? "Hide stops" : summary)
                            .font(.subheadline)
                            .foregroundStyle(.blue)
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.blue)
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                            .accessibilityHidden(true)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(spokenSummary)
                .accessibilityValue(isExpanded ? "Stops shown" : "Stops hidden")
                .accessibilityHint(isExpanded ? "Hides the stops on this ride" : "Lists each stop on this ride")

                if isExpanded {
                    ForEach(stops, id: \.stop.id) { entry in
                        HStack(spacing: 10) {
                            connector(tint: tint, isStop: true)
                            Text(step.stopName(entry.stop.name))
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 0)
                            Text("\(entry.minutesFromBoarding) min")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(step.stopName(entry.stop.name)), \(TransitItinerary.spokenMinutes(entry.minutesFromBoarding)) after boarding")
                    }
                }
            } else {
                HStack(spacing: 10) {
                    connector(tint: tint)
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spokenSummary)
            }

            stopRow(name: step.arrivalStop, tint: tint, isExit: true)
            if let next = ride(after: step) {
                HStack(spacing: 6) {
                    Text(TransitItinerary.transferTitle(line: next.displayLine, vehicle: next.vehicleNoun))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    LineBadge(step: next).accessibilityHidden(true)
                }
                .padding(.leading, 24)
            }
        }
        .padding(.vertical, 2)
    }

    /// A boarding or exit stop. Nothing at all when the provider didn't name it: a ring with no
    /// label beside it would read as a missing stop.
    @ViewBuilder
    private func stopRow(name: String, tint: Color, isExit: Bool) -> some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            HStack(spacing: 10) {
                // A ring where you board, a solid disc where you get off, as on the map.
                Circle()
                    .fill(isExit ? tint : Color(.systemBackground))
                    .strokeBorder(tint, lineWidth: 3.5)
                    .frame(width: 14, height: 14)
                    .accessibilityHidden(true)
                Text(trimmed)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
            }
        }
    }

    /// The vertical line running down the ride, in the line's own colour — small hollow dots for
    /// intermediate stops, matching how Apple draws it. Grows with the text size so the line
    /// stays unbroken at the larger Dynamic Type sizes.
    private func connector(tint: Color, isStop: Bool = false) -> some View {
        ZStack {
            Rectangle()
                .fill(tint)
                .frame(width: 4)
            if isStop {
                Circle()
                    .strokeBorder(tint, lineWidth: 2.5)
                    .background(Circle().fill(Color(.systemBackground)))
                    .frame(width: 9, height: 9)
            }
        }
        .frame(width: 14, height: isStop ? stopConnectorHeight : connectorHeight)
        .accessibilityHidden(true)
    }

    private func intermediateStops(for step: TransitStep) -> [(stop: MTASubwayData.Stop, minutesFromBoarding: Int)]? {
        guard step.usesMTAData else { return nil }
        let stops = MTASubwayData.intermediateStops(
            line: step.displayLine,
            from: step.departureStop,
            to: step.arrivalStop
        )
        // The last entry is the exit stop, which is already drawn below the ride.
        // Nor is a list of stops the provider counts differently: an express passes some of them.
        guard let stops, stops.count > 1, step.numStops == nil || step.numStops == stops.count else { return nil }
        return Array(stops.dropLast())
    }
}

/// The circular line badge — coloured with the operator's own line colour when Google gives one.
/// A longer bus route like "M42" shrinks to fit inside the circle instead of running past its
/// edge, and the circle grows with Dynamic Type.
struct LineGlyph: View {
    let step: TransitStep
    /// Fixed by a caller that scales it itself; else it grows with the text.
    var size: CGFloat?
    @ScaledMetric(relativeTo: .footnote) private var scaled: CGFloat = 30

    var body: some View {
        let side = size ?? scaled
        Text(step.displayLine)
            .font(.system(size: side * 0.5, weight: .bold))
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            .allowsTightening(true)
            .foregroundStyle(step.badgeInk)
            .padding(.horizontal, 3)
            // A bus wears its route on a plate, as on the map; a train on a bullet.
            .frame(width: side, height: step.isSubway ? side : side * 0.62)
            .background(step.tintColor, in: RoundedRectangle(cornerRadius: step.isSubway ? side / 2 : side * 0.14, style: .continuous))
            .frame(width: side, height: side)
            .accessibilityLabel(step.spokenLine)
    }
}

/// Apple's "Upcoming Departures" strip: the next few real departures as chips, minutes on top
/// and what the feed actually knows beneath — the clock time, or how many stops away a bus is.
/// It used to say "On time" under every chip, which no feed here reports.
struct DepartureBoard: View {
    struct Chip: Equatable {
        let minutes: Int
        let detail: String
    }

    let chips: [Chip]
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Upcoming Departures")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(chips.prefix(4).enumerated()), id: \.offset) { index, chip in
                        VStack(spacing: 2) {
                            HStack(spacing: 3) {
                                Text(chip.minutes == 0 ? "Now" : "\(chip.minutes) min")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Image(systemName: "dot.radiowaves.up.forward")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.green)
                            }
                            Text(chip.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                // The first chip is the one you're catching, so it carries the
                                // line's colour the way Apple highlights the active departure.
                                .fill(index == 0 ? tint.opacity(0.22) : Color.secondary.opacity(0.12))
                        )
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(
                            TransitItinerary.departureChipAccessibilityLabel(minutes: chip.minutes, detail: chip.detail)
                        )
                    }
                }
            }
        }
    }
}

/// Wording for how much to trust the departure times on screen.
enum TransitFreshness {
    static func text(for status: MTARealtimeService.Status, now: Date) -> String? {
        switch status {
        case .idle:
            return nil
        case .live(let asOf):
            let seconds = max(0, Int(now.timeIntervalSince(asOf)))
            return seconds < 60 ? "Live · updated \(seconds)s ago" : "Live · updated \(seconds / 60) min ago"
        case .stale(let asOf):
            let minutes = max(1, Int(now.timeIntervalSince(asOf) / 60))
            return "Live times are \(minutes) min old. Showing the schedule"
        case .unavailable:
            return "Live times unavailable. Showing the schedule"
        }
    }
}

/// Combines the route walking estimate with live MTA predictions. A two-minute buffer
/// covers entering the station and reaching the platform; this is guidance, not a guarantee.
enum TransitCatchability {
    static func message(walkMinutes: Int, departures: [Int]) -> String? {
        guard walkMinutes >= 0, !departures.isEmpty else { return nil }
        let needed = walkMinutes + 2
        guard let train = departures.sorted().first(where: { $0 >= needed }) else {
            return "Next catchable train isn't listed yet"
        }
        let allowance = walkMinutes > 0 ? "\(walkMinutes) min walk + 2 min to enter" : "2 min to enter"
        return "Leave now · catch the train in \(train) min (\(allowance))"
    }
}
