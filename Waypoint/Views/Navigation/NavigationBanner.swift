import SwiftUI

/// Top-of-screen next-maneuver banner during driving navigation.
///
/// A floating Liquid Glass maneuver card, in the same clear glass as the trip card at the bottom
/// (see `navigationPanelGlass`).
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
                    .foregroundStyle(.primary)
                    .frame(width: isCompact ? 36 : 46)

                VStack(alignment: .leading, spacing: 1) {
                    if let distanceToNextStepText {
                        Text(distanceToNextStepText)
                            .scaledFont(size: isCompact ? 28 : 34, weight: .semibold, design: .rounded, relativeTo: .largeTitle)
                            .foregroundStyle(.primary)
                    }
                    Text(currentInstruction)
                        .accessibilityIdentifier("currentNavigationInstruction")
                        .font(distanceToNextStepText == nil
                              ? .system(size: isCompact ? 21 : 26, weight: .semibold)
                              : .system(size: isCompact ? 17 : 19, weight: .regular))
                        .foregroundStyle(.primary)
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
                                    .foregroundStyle(.primary)
                                    .frame(width: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(step.formattedDistance)
                                        .scaledFont(size: 17, weight: .semibold, design: .rounded, relativeTo: .body)
                                        .foregroundStyle(.primary)
                                    Text(step.instruction.nilIfEmpty ?? "Continue")
                                        .scaledFont(size: 15, relativeTo: .subheadline)
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .overlay(alignment: .top) {
                                Divider().padding(.leading, 64)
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
                    Divider().padding(.horizontal, 16)
                }
                .accessibilityIdentifier("navigationStepList")
                .transition(.opacity)
            }

            // Apple renders the upcoming maneuver as a "Then" line under a divider
            // inside the same panel, not as a second full-strength banner.
            if let nextInstruction, !showsStepList {
                HStack(spacing: 10) {
                    Text("Then")
                        .scaledFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .navigationPanelLabel()
                    Image(systemName: nextManeuverIcon)
                        .scaledFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(.primary)
                    Text(nextInstruction)
                        .scaledFont(size: 15, relativeTo: .subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .navigationPanelSmallText()
                .padding(.horizontal, 20)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .top) {
                    Divider().padding(.horizontal, 16)
                }
            }
        }
        .navigationPanelText()
        .navigationPanelGlass()
        .contentShape(NavigationPanel.shape)
        .onTapGesture {
            guard !upcomingSteps.isEmpty else { return }
            Haptics.tap()
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { isExpanded.toggle() }
        }
        .accessibilityAddTraits(upcomingSteps.isEmpty ? [] : .isButton)
        .accessibilityHint(upcomingSteps.isEmpty ? "" : (isExpanded ? "Hides the list of turns" : "Shows every turn left on this trip"))
        .padding(.horizontal, 10)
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
