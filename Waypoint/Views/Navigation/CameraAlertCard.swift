import SwiftUI

/// The camera ahead, under the turn banner on a drive: its pin, what it is, the limit it holds and
/// how far off it is, counting down. A Liquid Glass card like the rest of the trip's, turning red
/// while the car is over that limit.
struct CameraAlertCard: View {
    let card: CameraApproach.Card
    var usesMiles = Preferences.usesMiles()
    var isCompact = false
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize

    /// At the accessibility sizes the countdown goes under the name: beside it, "Speed Camera"
    /// was cut to "Spee-d Ca…" on a phone.
    private var isStacked: Bool { textSize.isAccessibilitySize }

    private var countdown: some View {
        Text(card.distance ?? "Now")
            .scaledFont(size: isCompact ? 21 : 25, weight: .semibold, design: .rounded, relativeTo: .title2)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
    }

    var body: some View {
        HStack(spacing: isCompact ? 10 : 12) {
            // The limit is written out beside it, so the pin goes without its plate.
            CameraPin(type: card.type, diameter: isCompact ? 32 : 38)
            VStack(alignment: .leading, spacing: 1) {
                Text(card.type.title)
                    .scaledFont(size: isCompact ? 15 : 17, weight: .semibold, relativeTo: .headline)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                if isStacked { countdown }
                if let detail {
                    Text(detail)
                        .scaledFont(size: isCompact ? 13 : 15, weight: card.isOverLimit ? .semibold : .regular, relativeTo: .subheadline)
                        .foregroundStyle(card.isOverLimit ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                        .lineLimit(isStacked ? 2 : 1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !isStacked { countdown }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(card.isOverLimit ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.1), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
        .foregroundStyle(card.isOverLimit ? Color.white : Color.primary)
        .padding(.leading, isCompact ? 12 : 14)
        .padding(.trailing, 2)
        .padding(.vertical, isCompact ? 6 : 8)
        .glassEffect(card.isOverLimit ? .regular.tint(Color(red: 0.82, green: 0.12, blue: 0.12)) : .regular,
                     in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        // Flicked back up under the banner it came from.
        .gesture(DragGesture(minimumDistance: 14).onEnded { if $0.translation.height < -14 { onDismiss() } })
        // At arm's length in a car mount, and never taller than the map can spare.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: card)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenText)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityAction(named: "Dismiss", onDismiss)
        .accessibilityIdentifier("cameraAlertCard")
    }

    private var unit: String { usesMiles ? "mph" : "km/h" }

    private var detail: String? {
        guard let limit = card.limit else { return nil }
        return card.isOverLimit ? "Slow down · Limit \(limit) \(unit)" : "Limit \(limit) \(unit)"
    }

    /// "Speed camera in 0.2 miles, limit 25 mph, you're over the limit".
    var spokenText: String {
        var text = card.type.plainName + (card.distance.map { " in " + SpeedCameraAlert.spoken($0) } ?? ", now")
        if let limit = card.limit { text += ", limit \(limit) \(unit)" }
        if card.isOverLimit { text += ", you're over the limit" }
        return text
    }
}

/// Where the card comes and goes. Reads the countdown in a view of its own, so a tick redraws the
/// card and not the whole map screen.
struct CameraAlertCardSlot: View {
    let center: CameraAlertCenter
    /// False with the trip list pulled up or no room between the banner and the trip bar.
    let isShown: Bool
    let isCompact: Bool
    /// The card's height with its gap, at the text size in use: what the screen keeps free for it.
    let onHeight: (CGFloat) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Between the banner above and the card.
    static let gap: CGFloat = 6

    var body: some View {
        // A container that is always there: a removed view needs a parent to animate it out.
        VStack(spacing: 0) {
            if isShown, let card = center.card {
                CameraAlertCard(card: card, isCompact: isCompact) {
                    Haptics.tap()
                    center.dismissCard()
                }
                .padding(.top, Self.gap)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                // The next camera's card replaces this one rather than morphing into it.
                .id(card.cameraID)
            }
        }
        .frame(maxWidth: .infinity)
        // Measured whether or not it is shown: the height decides if there is room to show it.
        .background(alignment: .top) {
            if let card = center.card {
                CameraAlertCard(card: card, isCompact: isCompact) {}
                    .padding(.top, Self.gap)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
                    .hidden()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: center.card?.cameraID)
        .onChange(of: isShown && center.showsCard, initial: true) { _, isUp in center.setCardOnScreen(isUp) }
        .onDisappear { center.setCardOnScreen(false) }
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isShown)
    }
}
