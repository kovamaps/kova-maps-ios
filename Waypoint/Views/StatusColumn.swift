import SwiftUI
import UIKit

/// iPhone Duo's closed screen keeps the clock and signal in a column on the right. The safe area
/// reserves that whole edge, but the stack only fills the top of it, so the strip below is free.
enum StatusColumn {
    /// Bottom of the clock and signal stack, in points from the top of the screen. The occlusion
    /// region only covers the camera corner, not the clock, so no API reports this; it's measured
    /// from the device.
    private static let stackBottom: CGFloat = 165

    /// True on a portrait window with a wide trailing inset. Read from the window because a view
    /// that has ignored the safe area no longer sees the inset itself.
    @MainActor
    static var isPresent: Bool {
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first
        guard let window else { return false }
        return window.safeAreaInsets.right >= 60 && window.bounds.height > window.bounds.width
    }

    /// Where the column ends in `proxy`'s coordinates, or 0 when there's no column.
    @MainActor
    static func bottom(in proxy: GeometryProxy) -> CGFloat {
        guard isPresent else { return 0 }
        var bottom = stackBottom - proxy.frame(in: .global).minY
        if #available(iOS 27.1, *) {
            // A Live Activity grows the camera region; stay below it when it's taller than the stack.
            let regions = proxy.reservedRegions(kind: .occlusion).filter { $0.frame.maxY < proxy.size.height * 0.4 }
            bottom = max(bottom, regions.map(\.frame.maxY).max() ?? 0)
        }
        return bottom
    }
}

extension View {
    /// For a card that floats over the map: takes the full width while its top sits below the
    /// status column, and goes back to the safe area when dragged up beside the clock.
    func usesFullWidthBelowStatusColumn() -> some View {
        modifier(FullWidthBelowStatusColumn())
    }
}

private struct FullWidthBelowStatusColumn: ViewModifier {
    @State private var isBelow = false

    func body(content: Content) -> some View {
        content
            .ignoresSafeArea(.container, edges: isBelow ? .horizontal : [])
            .background {
                GeometryReader { proxy in
                    Color.clear.onChange(of: StatusColumn.isPresent && StatusColumn.bottom(in: proxy) <= 0, initial: true) { _, below in
                        isBelow = below
                    }
                }
            }
    }
}
