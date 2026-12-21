import Observation
import SwiftUI

/// Runs `action` when `value` changes, from a view of its own.
///
/// SwiftUI tracks `@Observable` reads per `body`. A `.onChange(of: model.heading)` written on a
/// big screen reads the heading in that screen's `body`, so every compass sample re-ran the whole
/// screen (MapScreen's is thousands of lines and builds the map's content). Read here instead,
/// only this empty view is invalidated, and `action` still runs on every change.
struct ObservedChange<Value: Equatable>: View {
    let value: () -> Value
    var initial = false
    let action: (Value, Value) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: value(), initial: initial) { old, new in action(old, new) }
    }
}

/// The map's bearing while it turns. Kept out of `@State` on the screen: a rotation reports
/// every couple of degrees, and a `@State` the screen's `body` reads re-runs all of it each time.
/// Only the views that draw the bearing (the compass) read `degrees`.
@Observable
@MainActor
final class LiveMapBearing {
    var degrees: Double?
}

/// The compass needle's angle, carried on past a full turn instead of wrapping.
///
/// A bearing is only known within ±180°, so turning through south took the needle from -179° to
/// 179°, and any animation in flight swung it the long way round.
enum CompassAngle {
    /// The angle that shows `heading`, on whichever turn is nearest to `current`.
    static func continuing(from current: Double?, to heading: Double) -> Double {
        guard let current else { return heading }
        return current + (heading - current).remainder(dividingBy: 360)
    }
}

/// A length that changes every frame of a drag: the search sheet's measured height, or how far
/// the closed iPhone Duo's inline card has been pulled. Only small views read `value`; the
/// screen reads what it needs through `ObservedChange` (thresholds) or a view of its own.
@Observable
@MainActor
final class LiveLength {
    var value: CGFloat = 0
}
