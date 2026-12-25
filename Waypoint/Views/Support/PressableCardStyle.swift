import SwiftUI

/// Press feedback for the large photo cards (Trending, Guides, City Guides) and the tinted
/// action chips.
///
/// These were all `.buttonStyle(.plain)`, which renders no press state at all — a tap on a
/// guide card looked identical to not touching it until the sheet finished presenting, which
/// reads as lag. Apple's cards dip and dim slightly the instant they're touched, which is what
/// makes the response feel immediate even when the content behind it takes a moment.
struct PressableCardStyle: ButtonStyle {
    /// Large photo cards can take a deeper dip than small chips without looking rubbery.
    var scale: CGFloat = 0.97
    var dim: Double = 0.12
    /// The card's own corners, so the dimming stays inside them.
    var cornerRadius: CGFloat = 18

    func makeBody(configuration: Configuration) -> some View {
        Pressed(configuration: configuration, scale: scale, dim: dim, cornerRadius: cornerRadius)
    }

    /// A view, for the environment: with Reduce Motion on, a press dims and doesn't dip.
    private struct Pressed: View {
        let configuration: Configuration
        let scale: CGFloat
        let dim: Double
        let cornerRadius: CGFloat
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
            .overlay {
                // Dimming via an overlay rather than `.opacity` so the card doesn't go
                // translucent and let the map show through mid-press.
                Color.black
                    .opacity(configuration.isPressed ? dim : 0)
                    .allowsHitTesting(false)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            }
            // The dimming dips with the card, or it shows as a dark rim round it.
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            // Snappy on the way down, softer on release — matches how UIKit's own cells feel.
            .animation(
                configuration.isPressed ? .snappy(duration: 0.12) : .smooth(duration: 0.28),
                value: configuration.isPressed
            )
        }
    }
}

extension ButtonStyle where Self == PressableCardStyle {
    /// For the large photo cards.
    static var pressableCard: PressableCardStyle { PressableCardStyle() }
    static func pressableCard(cornerRadius: CGFloat) -> PressableCardStyle { PressableCardStyle(cornerRadius: cornerRadius) }
    /// Shallower, for rows and small chips where a big dip would look excessive.
    static var pressableRow: PressableCardStyle { pressableRow(cornerRadius: 18) }
    static func pressableRow(cornerRadius: CGFloat) -> PressableCardStyle {
        PressableCardStyle(scale: 0.985, dim: 0.08, cornerRadius: cornerRadius)
    }
}
