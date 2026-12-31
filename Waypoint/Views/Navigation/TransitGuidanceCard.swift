import SwiftUI

/// The card that rides with you on a transit trip, step by step in Apple Maps' wording: the walk to
/// the station with the next departures, the train to board, where to get off and what comes after,
/// then the walk to the door. It follows where you actually are (`TransitGuidance`).
struct TransitGuidanceCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let navigation: NavigationViewModel
    /// The map's live buses come from here too, so the map screen owns it.
    let bus: MTABusRealtimeService
    let onClose: () -> Void
    let onMore: () -> Void

    @State private var realtime = MTARealtimeService()
    /// The ride `realtime` is for.
    @State private var liveRideID: UUID?
    @State private var isForeground = PhoneScreen.showsApp

    private struct LiveDataKey: Equatable {
        let ride: UUID?
        let isForeground: Bool
    }
    private struct BusKey: Equatable {
        let watch: MTABusRealtimeService.Watch?
        let isForeground: Bool
    }
    @ScaledMetric(relativeTo: .title2) private var iconSize: CGFloat = 40

    /// The stop Bus Time is asked about: where the rider gets on until they have, then where they
    /// get off, which every bus still ahead of that stop, theirs among them, is on its way to.
    static func busWatch(boarding: TransitStep?, riding: TransitStep?) -> MTABusRealtimeService.Watch? {
        guard let ride = boarding ?? riding, ride.usesMTAData, !ride.isSubway,
              let stops = MTASubwayData.busRide(line: ride.displayLine, from: ride.departureStop, to: ride.arrivalStop,
                                                departure: ride.departureCoordinate, arrival: ride.arrivalCoordinate) else { return nil }
        return boarding != nil ? .init(line: stops.line, stopID: stops.boarding, direction: stops.direction, visits: 4)
            : .init(line: stops.line, stopID: stops.exit, direction: stops.direction, visits: 10)
    }

    var body: some View {
        let leg = navigation.transitGuidanceLeg
        let guidance = TransitGuidance(leg: leg, destinationName: navigation.destinationName)
        // The train to catch: the one ahead while walking to it and while waiting for it.
        let boarding = guidance.phase == .walkToStop || guidance.phase == .board ? (leg.ride ?? leg.upcoming) : nil

        HStack(alignment: .top, spacing: 12) {
            icon(guidance, ride: leg.ride ?? leg.upcoming)
                .frame(width: iconSize, height: iconSize)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(guidance.title)
                    .scaledFont(size: 20, weight: .bold, relativeTo: .title3)
                    .lineLimit(3)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("transitGuidanceTitle")
                if let detail = guidance.detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack(alignment: .center, spacing: 8) {
                    footer(guidance, boarding: boarding, after: leg.upcoming)
                    Spacer(minLength: 0)
                    Button(action: onMore) {
                        Text("More")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.blue)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show transit itinerary")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .scaledFont(size: 14, weight: .bold, relativeTo: .footnote)
                    .foregroundStyle(.primary)
                    .frame(width: 32, height: 32)
                    .background(Color.secondary.opacity(0.18), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, -6)
            .padding(.trailing, -6)
            .accessibilityLabel("End transit navigation")
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.top, 16)
        .padding(.bottom, 6)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        // Tapping the card, or pulling it up, opens the whole itinerary.
        .onTapGesture { onMore() }
        .highPriorityGesture(
            DragGesture(minimumDistance: 18).onEnded { if $0.translation.height < -18 { onMore() } }
        )
        // The card sits over the map being followed: past this size it would leave none of it.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: guidance)
        // Not behind the lock screen, where a trip keeps the app running; back on screen, the last
        // board stays and is asked for again at once.
        .tracksForeground($isForeground)
        .task(id: LiveDataKey(ride: boarding?.id, isForeground: isForeground)) {
            guard isForeground else { return }
            await keepDeparturesCurrent(for: boarding)
        }
        .task(id: BusKey(watch: Self.busWatch(boarding: boarding, riding: leg.ride), isForeground: isForeground)) {
            // Behind the lock screen nobody is watching; the buses are asked for at once on return.
            guard isForeground else { return }
            await bus.follow(Self.busWatch(boarding: boarding, riding: leg.ride))
        }
        .onDisappear { bus.stop() }
    }

    // MARK: Parts

    @ViewBuilder
    private func icon(_ guidance: TransitGuidance, ride: TransitStep?) -> some View {
        switch guidance.phase {
        case .walkToStop, .walkToDestination:
            Image(systemName: "figure.walk").resizable().scaledToFit().padding(4)
        case .board:
            if let ride { LineGlyph(step: ride, size: iconSize) }
        case .ride:
            Image(systemName: "rectangle.portrait.and.arrow.right").resizable().scaledToFit().padding(5)
        }
    }

    @ViewBuilder
    private func footer(_ guidance: TransitGuidance, boarding: TransitStep?, after: TransitStep?) -> some View {
        if let boarding {
            // The badge is already the icon while boarding.
            if guidance.phase == .walkToStop { LineBadge(step: boarding).accessibilityLabel(boarding.spokenLine) }
            departures(of: boarding)
        } else if let transfer = guidance.transfer, let after {
            LineBadge(step: after).accessibilityHidden(true)
            Text(transfer)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private func departures(of ride: TransitStep) -> some View {
        let coming = bus.arrivals.filter(\.isLive)
        let live = ride.isSubway ? liveMinutes : coming.prefix(3).map(\.minutesAway)
        // How far the first bus is, which its minutes in traffic say less well.
        let away = ride.isSubway ? nil : coming.first?.stopsAway.map { TransitItinerary.stopsAway($0) }
        if !live.isEmpty {
            HStack(spacing: 5) {
                // One line when it fits, else the distance goes under the minutes.
                ViewThatFits(in: .horizontal) {
                    Text([TransitItinerary.departures(live), away].compactMap { $0 }.joined(separator: " · "))
                        .lineLimit(1)
                        .fixedSize()
                    VStack(alignment: .leading, spacing: 1) {
                        Text(TransitItinerary.departures(live))
                        if let away { Text(away).foregroundStyle(.secondary) }
                    }
                }
                .font(.subheadline.weight(.medium))
                Image(systemName: "dot.radiowaves.up.forward")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.green)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(([TransitItinerary.spokenDepartures(live), away].compactMap { $0 } + ["live"]).joined(separator: ", "))
        } else if let departs = ride.departureISO.flatMap(Formatters.iso8601.date(from:)) {
            // The timetable's, and said as such: no live glyph.
            TimelineView(.periodic(from: .now, by: 15)) { context in
                Text(TransitItinerary.scheduledDeparture(departs, now: context.date))
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
            }
        }
    }

    // MARK: Live departures

    private var liveMinutes: [Int] {
        guard case .live = realtime.status else { return [] }
        return realtime.departures.prefix(3).map(\.minutesAway)
    }

    /// The MTA's own predictions for the train ahead, refreshed while the card shows it. A bus has
    /// its own feed (`busWatch`); anywhere else the card gives the timetable.
    private func keepDeparturesCurrent(for ride: TransitStep?) async {
        if ride?.id != liveRideID {
            realtime = MTARealtimeService()
            liveRideID = ride?.id
        }
        guard let ride, ride.usesMTAData, ride.isSubway else { return }
        let service = realtime
        while !Task.isCancelled {
            await service.load(line: ride.displayLine, boardingStop: ride.departureStop, exitStop: ride.arrivalStop, force: true)
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }
}
