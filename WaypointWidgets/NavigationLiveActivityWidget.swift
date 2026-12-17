import ActivityKit
import SwiftUI
import WidgetKit

struct NavigationLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NavigationActivityAttributes.self) { context in
            lockScreenView(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    if let ride = context.state.ride {
                        Text(ride.line).font(.headline).lineLimit(1).privacySensitive()
                    } else {
                        Image(systemName: "location.north.line.fill")
                            .foregroundStyle(.blue)
                            .padding(.leading, 4)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(context.state.arrivalDate, style: .time).font(.headline)
                        Text(TripDuration.text(minutes: context.state.remainingMinutes)).font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let ride = context.state.ride {
                        RideSummary(ride: ride)
                    } else {
                        Text(context.state.currentInstruction)
                            .privacySensitive()
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                    }
                }
            } compactLeading: {
                symbol(context.state.ride)
            } compactTrailing: {
                if let ride = context.state.ride, let stops = ride.stops {
                    Text(ride.getOffNext ? "Exit" : "\(stops)")
                        .accessibilityLabel(ride.getOffNext ? "Get off next" : "\(stops) stops left")
                } else {
                    Text(TripDuration.compact(minutes: context.state.remainingMinutes))
                }
            } minimal: {
                symbol(context.state.ride)
            }
        }
    }

    @ViewBuilder
    private func symbol(_ ride: TransitRideStatus?) -> some View {
        if let ride {
            Image(systemName: ride.getOffNext ? "bell.fill" : "tram.fill")
                .foregroundStyle(ride.getOffNext ? Color.orange : Color.blue)
                .accessibilityLabel(ride.getOffNext ? "Get off next" : "Transit")
        } else {
            Image(systemName: "location.north.line.fill").foregroundStyle(.blue)
        }
    }

    private func lockScreenView(context: ActivityViewContext<NavigationActivityAttributes>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let ride = context.state.ride {
                HStack {
                    Label(ride.line, systemImage: "tram.fill")
                        .font(.headline).lineLimit(1).privacySensitive()
                    Spacer()
                    Text(context.state.arrivalDate, style: .time)
                        .font(.subheadline).accessibilityLabel("Trip arrival \(context.state.arrivalDate, style: .time)")
                }
                RideSummary(ride: ride)
            } else {
                HStack {
                    Text(context.attributes.destinationName)
                        .privacySensitive()
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                    Text(context.state.arrivalDate, style: .time)
                        .font(.headline)
                }
                Text(context.state.currentInstruction)
                    .privacySensitive()
                    .font(.subheadline)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    Text(TripDuration.text(minutes: context.state.remainingMinutes))
                    Text("·")
                    Text(context.state.remainingDistanceText)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding()
        .activityBackgroundTint(Color.black.opacity(0.8))
        .activitySystemActionForegroundColor(Color.white)
    }
}

private struct RideSummary: View {
    let ride: TransitRideStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let estimate = ride.estimatedExit {
                Text("Scheduled exit \(estimate, style: .time)")
            } else if ride.getOffNext {
                Label("Get off next", systemImage: "bell.fill")
                    .foregroundStyle(.orange)
            } else if let stops = ride.stops {
                Text("\(stops) stops left")
            }
            if !ride.exit.isEmpty {
                Text("Exit at \(ride.exit)").font(.subheadline).lineLimit(2).privacySensitive()
            }
        }
        .font(.headline)
        .accessibilityElement(children: .combine)
    }
}
