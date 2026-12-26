import SwiftUI

/// Apple Maps' speed limit sign. Renders the US/regional variants shown during navigation.
struct SpeedLimitSign: View {
    let speedLimit: Int
    /// "mph" or "km/h" — drives which sign style is used, matching regional conventions.
    let unitLabel: String
    /// Over a camera's limit, on the run-in or inside its zone: a red edge and a slow red glow
    /// behind the sign. Opacity only, so it costs no layout; still under Reduce Motion.
    var isCameraWarning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title) private var ringSide: CGFloat = 58

    var body: some View {
        sign
            // Before the glow, so the shadow isn't redrawn with every step of its fade.
            .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
            .background {
                if isCameraWarning {
                    let glow = RoundedRectangle(cornerRadius: unitLabel == "mph" ? 9 : ringSide).fill(Color.red).padding(-4)
                    if reduceMotion {
                        glow.opacity(0.7)
                    } else {
                        glow.phaseAnimator([0.85, 0.3]) { view, opacity in view.opacity(opacity) } animation: { _ in .easeInOut(duration: 0.7) }
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Speed limit \(speedLimit) \(unitLabel)" + (isCameraWarning ? ", over the limit at a camera ahead" : ""))
    }

    @ViewBuilder
    private var sign: some View {
        if unitLabel == "mph" { usSign } else { ringSign }
    }

    /// Outside the US: the number in a red ring, as on the car's screen, with no words to be in
    /// the wrong language. The ring is always red, so a camera's warning thickens it.
    private var ringSign: some View {
        Text("\(speedLimit)")
            .scaledFont(size: 26, weight: .bold, relativeTo: .title)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .foregroundStyle(.black)
            .padding(.horizontal, 8)
            .frame(width: ringSide, height: ringSide)
            .background(.white, in: Circle())
            .overlay { Circle().strokeBorder(.red, lineWidth: isCameraWarning ? 7 : 5) }
    }

    private var usSign: some View {
        VStack(spacing: 0) {
            Text("SPEED\nLIMIT")
                .scaledFont(size: 9, weight: .bold, relativeTo: .caption2)
                .multilineTextAlignment(.center)
                .foregroundStyle(.black)
                .lineSpacing(-2)
            Text("\(speedLimit)")
                .scaledFont(size: 30, weight: .heavy, relativeTo: .title)
                .foregroundStyle(.black)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.white, in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isCameraWarning ? Color.red : .black, lineWidth: isCameraWarning ? 3 : 2)
        )
    }
}
