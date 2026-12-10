import SwiftUI

/// What the phone shows while the car's screen has the map: the turns still to come and a way
/// to end the trip, on black. No map.
///
/// This is what Apple Maps does. Seen on 2026-11-15 with Apple's CarPlay Simulator: a trip
/// started on the car screen, Maps opened on the phone, and the phone showed a black screen
/// with the list of turns and a red End Route button while the car drew the map. A second
/// moving map in a cup holder is no use to the driver, and here it was the cost that mattered:
/// Mapbox draws on the main thread, and drawing two maps took 50 to 70% of a core against 17%
/// for the car's map alone, which is what slowed and then froze the car screen.
struct CarTripPhoneView: View {
    /// Room kept clear above End Route for a notice shown over this list, so the last turn is
    /// never under it.
    var extraBottomInset: CGFloat = 0
    let navigation: NavigationViewModel
    let onEndRoute: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 10) {
                    summary
                    if let step = navigation.currentStep {
                        row(for: step, distance: navigation.formattedDistanceToNextStep ?? step.formattedDistance, isCurrent: true)
                    }
                    ForEach(navigation.upcomingSteps) { step in
                        row(for: step, distance: step.formattedDistance, isCurrent: false)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 96 + extraBottomInset)
            }
            Button(role: .destructive, action: onEndRoute) {
                Text("End Route")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Color.red, in: .capsule)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
            .accessibilityIdentifier("carTripEndRoute")
        }
        .environment(\.colorScheme, .dark)
        .accessibilityIdentifier("carTripPhoneView")
    }

    private var summary: some View {
        HStack(spacing: 8) {
            Image(systemName: "car.fill")
            Text("On your car's screen")
            Spacer()
            Text("\(navigation.formattedArrival) · \(TripDuration.text(minutes: navigation.remainingMinutes)) · \(navigation.formattedRemainingDistance)")
                .monospacedDigit()
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func row(for step: RouteStep, distance: String, isCurrent: Bool) -> some View {
        HStack(spacing: 16) {
            Image(systemName: step.maneuverIcon)
                .font(.system(size: 30, weight: .bold))
                .frame(width: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(distance).font(.title3.weight(.bold)).monospacedDigit()
                Text(step.instruction)
                    .font(.body)
                    .foregroundStyle(isCurrent ? .primary : .secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Color(white: isCurrent ? 0.17 : 0.11), in: .rect(cornerRadius: 22))
        .accessibilityElement(children: .combine)
    }
}
