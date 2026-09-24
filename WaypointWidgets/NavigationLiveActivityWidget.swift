import ActivityKit
import SwiftUI
import WidgetKit

/// Laid out the way Apple Maps' own navigation activity is: the turn arrow and the distance to it
/// lead, the street is under them, and arrival sits at the bottom. The turn is what a glance at
/// the Lock Screen or the island is for; the ETA is secondary.
struct NavigationLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NavigationActivityAttributes.self) { context in
            ActivityContent(context: context)
                .activityBackgroundTint(Color.black.opacity(0.8))
                .activitySystemActionForegroundColor(Color.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        ManeuverGlyph(icon: context.state.maneuverIcon, size: 30)
                        if let distance = context.state.distanceToManeuverText {
                            Text(distance)
                                .font(.title2.weight(.bold))
                                .minimumScaleFactor(0.7)
                                .lineLimit(1)
                        }
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(context.state.arrivalDate, style: .time).font(.headline)
                        Text("arrival").font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(context.state.currentInstruction)
                            .font(.headline)
                            .lineLimit(2)
                        TripSummary(state: context.state)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                ManeuverGlyph(icon: context.state.maneuverIcon, size: 16)
            } compactTrailing: {
                Text(context.state.distanceToManeuverText ?? "\(context.state.remainingMinutes) min")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
            } minimal: {
                ManeuverGlyph(icon: context.state.maneuverIcon, size: 16)
            }
            .keylineTint(.blue)
        }
        // iOS 27 carries the activity to the Watch Smart Stack, CarPlay's dashboard and the Mac
        // menu bar, which all use the small family. Without it they get the Lock Screen layout
        // shrunk to fit.
        .supplementalActivityFamilies([.small, .medium])
    }
}

private struct ActivityContent: View {
    let context: ActivityViewContext<NavigationActivityAttributes>
    @Environment(\.activityFamily) private var family

    var body: some View {
        switch family {
        case .small: small
        default: medium
        }
    }

    private var medium: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                ManeuverGlyph(icon: context.state.maneuverIcon, size: 38)
                VStack(alignment: .leading, spacing: 1) {
                    if let distance = context.state.distanceToManeuverText {
                        Text(distance)
                            .font(.title.weight(.bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    Text(context.state.currentInstruction)
                        .font(.headline)
                        .foregroundStyle(context.state.distanceToManeuverText == nil ? .primary : .secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            TripSummary(state: context.state)
        }
        .padding()
    }

    private var small: some View {
        HStack(spacing: 8) {
            ManeuverGlyph(icon: context.state.maneuverIcon, size: 24)
            VStack(alignment: .leading, spacing: 0) {
                Text(context.state.distanceToManeuverText ?? "\(context.state.remainingMinutes) min")
                    .font(.headline.weight(.bold))
                    .lineLimit(1)
                Text(context.state.currentInstruction)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
    }
}

/// "12:41 arrival · 14 min · 3.2 mi" — Apple's footer line.
private struct TripSummary: View {
    let state: NavigationActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 4) {
            Text(state.arrivalDate, style: .time)
            Text("arrival")
            Text("·")
            Text("\(state.remainingMinutes) min")
            Text("·")
            Text(state.remainingDistanceText)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

private struct ManeuverGlyph: View {
    let icon: String?
    let size: CGFloat

    var body: some View {
        Image(systemName: icon ?? "location.north.line.fill")
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(icon == nil ? .blue : .white)
            .frame(minWidth: size)
            .contentTransition(.symbolEffect(.replace))
    }
}
