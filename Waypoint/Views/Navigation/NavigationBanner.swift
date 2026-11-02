import SwiftUI

/// Top-of-screen next-maneuver banner during driving navigation.
///
/// A floating Liquid Glass maneuver card, tinted deep teal, with a brand-coloured turn tile.
struct NavigationBanner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let currentInstruction: String
    let nextInstruction: String?
    var distanceToNextStepText: String? = nil
    /// SF Symbol matching the current/next step's actual maneuver (turn left, merge, roundabout,
    /// etc.) rather than always showing a generic turn-right arrow.
    var currentManeuverIcon: String = "arrow.up"
    var nextManeuverIcon: String = "arrow.up"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 16) {
                Image(systemName: currentManeuverIcon)
                    .scaledFont(size: 30, weight: .bold, relativeTo: .title)
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(Brand.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    if let distanceToNextStepText {
                        Text(distanceToNextStepText)
                            .scaledFont(size: 34, weight: .semibold, design: .rounded, relativeTo: .largeTitle)
                            .foregroundStyle(.white)
                    }
                    Text(currentInstruction)
                        .font(distanceToNextStepText == nil
                              ? .system(size: 26, weight: .semibold)
                              : .system(size: 19, weight: .regular))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .glassEffect(.regular.tint(Brand.accentDeep.opacity(0.6)), in: RoundedRectangle(cornerRadius: 28, style: .continuous))

            // The step after this one hangs off the card as its own small chip.
            if let nextInstruction {
                HStack(spacing: 10) {
                    Text("Next")
                        .scaledFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                    Image(systemName: nextManeuverIcon)
                        .scaledFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(.white)
                    Text(nextInstruction)
                        .scaledFont(size: 15, relativeTo: .subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .glassEffect(.regular.tint(Brand.accentDeep.opacity(0.6)), in: Brand.tile)
            }
        }
        // Tinted dark so the white maneuver text reads on any map light — on a Day map the
        // untinted glass went near-white and "Head east" all but vanished.
        .padding(.horizontal, 10)
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        // Scales with the user's text size, but capped: past accessibility1 the maneuver text
        // pushes the banner far enough down the windshield view to hide the road ahead. Apple
        // constrains its driving UI the same way.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: currentInstruction)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: nextInstruction)
        .accessibilityIdentifier("navigationBanner")
    }
}

extension String {
    /// MapKit leaves the in-progress step's `instructions` as an empty string rather than nil,
    /// which slips past `??` and renders a blank line.
    var nilIfEmpty: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}
