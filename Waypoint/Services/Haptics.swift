import UIKit

/// Shared haptics.
///
/// The app previously created a `UIImpactFeedbackGenerator` inline at three call sites and fired
/// it immediately. That works, but the Taptic Engine has to spin up from cold each time, so the
/// tap lands a beat late — `prepare()` on a retained generator is what makes it feel
/// simultaneous with the touch. Retaining them here also keeps the feel consistent instead of
/// each screen picking its own intensity.
@MainActor
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let selection = UISelectionFeedbackGenerator()
    private static let notification = UINotificationFeedbackGenerator()

    /// Off from Settings → Accessibility. Read on every call, so the switch takes hold at once.
    static var isEnabled: Bool { Preferences.haptics() }

    /// Call when a press becomes likely (e.g. a sheet is about to open) so the engine is warm.
    static func prepare() {
        light.prepare()
        medium.prepare()
        selection.prepare()
    }

    /// Moving between options — direction modes, map styles, tracking states.
    static func select() {
        guard isEnabled else { return }
        selection.selectionChanged()
        selection.prepare()
    }

    /// Opening a card or committing a small action.
    static func tap() {
        guard isEnabled else { return }
        light.impactOccurred()
        light.prepare()
    }

    /// Weightier commitments — starting navigation, saving a favourite.
    static func commit() {
        guard isEnabled else { return }
        medium.impactOccurred()
        medium.prepare()
    }

    static func success() {
        guard isEnabled else { return }
        notification.notificationOccurred(.success)
    }

    static func warning() {
        guard isEnabled else { return }
        notification.notificationOccurred(.warning)
    }
}
