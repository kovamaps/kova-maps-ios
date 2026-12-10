import SwiftUI

/// Top-of-screen next-maneuver banner during driving navigation.
///
/// A floating Liquid Glass maneuver card, following the translucent blue-gray treatment in
/// current Apple Maps navigation.
struct NavigationBanner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let currentInstruction: String
    let nextInstruction: String?
    var distanceToNextStepText: String? = nil
    /// SF Symbol matching the current/next step's actual maneuver (turn left, merge, roundabout,
    /// etc.) rather than always showing a generic turn-right arrow.
    var currentManeuverIcon: String = "arrow.up"
    var nextManeuverIcon: String = "arrow.up"
    /// Every maneuver after the one in the headline, in driving order. Tapping the banner opens
    /// them as a list under it, the way Apple Maps' banner unrolls into the rest of the trip.
    var upcomingSteps: [RouteStep] = []
    @Binding var isExpanded: Bool
    /// The narrow card that sits beside the status pill on iPhone Duo's closed screen.
    var isCompact = false
    /// Tallest the step list may grow before it scrolls.
    var maxListHeight: CGFloat = 320

    private var showsStepList: Bool { isExpanded && !upcomingSteps.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: isCompact ? 10 : 16) {
                Image(systemName: currentManeuverIcon)
                    .scaledFont(size: isCompact ? 30 : 38, weight: .semibold, relativeTo: .largeTitle)
                    .foregroundStyle(.white)
                    .frame(width: isCompact ? 36 : 46)

                VStack(alignment: .leading, spacing: 1) {
                    if let distanceToNextStepText {
                        Text(distanceToNextStepText)
                            .scaledFont(size: isCompact ? 28 : 34, weight: .semibold, design: .rounded, relativeTo: .largeTitle)
                            .foregroundStyle(.white)
                    }
                    Text(currentInstruction)
                        .accessibilityIdentifier("currentNavigationInstruction")
                        .font(distanceToNextStepText == nil
                              ? .system(size: isCompact ? 21 : 26, weight: .semibold)
                              : .system(size: isCompact ? 17 : 19, weight: .regular))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, isCompact ? 14 : 18)
            .padding(.top, isCompact ? 10 : 14)
            .padding(.bottom, nextInstruction == nil ? (isCompact ? 12 : 16) : (isCompact ? 9 : 12))

            if showsStepList {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(upcomingSteps) { step in
                            HStack(alignment: .center, spacing: 14) {
                                Image(systemName: step.maneuverIcon)
                                    .scaledFont(size: 20, weight: .semibold, relativeTo: .title3)
                                    .foregroundStyle(.white)
                                    .frame(width: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(step.formattedDistance)
                                        .scaledFont(size: 17, weight: .semibold, design: .rounded, relativeTo: .body)
                                        .foregroundStyle(.white)
                                    Text(step.instruction.nilIfEmpty ?? "Continue")
                                        .scaledFont(size: 15, relativeTo: .subheadline)
                                        .foregroundStyle(.white.opacity(0.85))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .overlay(alignment: .top) {
                                Rectangle().fill(Color.white.opacity(0.14)).frame(height: 0.5).padding(.leading, 64)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                // As tall as its rows up to the cap, then it scrolls: a two-turn trip must not
                // hang a half-empty panel over the road.
                .frame(maxHeight: maxListHeight)
                .fixedSize(horizontal: false, vertical: true)
                .scrollBounceBehavior(.basedOnSize)
                .overlay(alignment: .top) {
                    Rectangle().fill(Color.white.opacity(0.18)).frame(height: 0.5).padding(.horizontal, 16)
                }
                .accessibilityIdentifier("navigationStepList")
                .transition(.opacity)
            }

            // Apple renders the upcoming maneuver as a "Then" line on a slightly darker shelf
            // inside the same panel, not as a second full-strength banner.
            if let nextInstruction, !showsStepList {
                HStack(spacing: 10) {
                    Text("Then")
                        .scaledFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                    Image(systemName: nextManeuverIcon)
                        .scaledFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(.white)
                    Text(nextInstruction)
                        .scaledFont(size: 15, relativeTo: .subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(Color.white.opacity(0.18))
                        .frame(height: 0.5)
                        .padding(.horizontal, 16)
                }
            }
        }
        // Tinted dark so the white maneuver text reads on any map light — on a Day map the
        // untinted glass went near-white and "Head east" all but vanished.
        // Liquid Glass to match the trip bar below, with just enough dark in it that the
        // white text still reads over a bright day map.
        .glassEffect(.regular.tint(.black.opacity(0.28)), in: RoundedRectangle(cornerRadius: isCompact ? 28 : 34))
        .contentShape(RoundedRectangle(cornerRadius: isCompact ? 28 : 34))
        .onTapGesture {
            guard !upcomingSteps.isEmpty else { return }
            Haptics.tap()
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { isExpanded.toggle() }
        }
        .accessibilityAddTraits(upcomingSteps.isEmpty ? [] : .isButton)
        .accessibilityHint(upcomingSteps.isEmpty ? "" : (isExpanded ? "Hides the list of turns" : "Shows every turn left on this trip"))
        .padding(.horizontal, 10)
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        // Scales with the user's text size, but capped: past accessibility1 the maneuver text
        // pushes the banner far enough down the windshield view to hide the road ahead. Apple
        // constrains its driving UI the same way.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: currentInstruction)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: nextInstruction)
    }
}

extension String {
    /// MapKit leaves the in-progress step's `instructions` as an empty string rather than nil,
    /// which slips past `??` and renders a blank line.
    var nilIfEmpty: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}
