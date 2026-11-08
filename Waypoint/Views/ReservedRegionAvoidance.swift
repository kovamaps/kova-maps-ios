import SwiftUI

extension View {
    /// On iPhone Duo's closed screen iOS stacks the clock and status icons in a vertical rail
    /// down the right edge, which eats the corner every card wants for its buttons. Apps can
    /// ask for the ordinary horizontal bar instead (TikTok does, for its full-screen feed); the
    /// sheet and the search page do the same, so their corners are theirs again.
    @ViewBuilder
    func horizontalStatusBarOnDuo(_ enabled: Bool) -> some View {
        if #available(iOS 27.1, *) {
            toolbarVerticalBehavior(enabled ? .disabled : .automatic)
        } else {
            self
        }
    }

    /// Lets a photo run edge to edge across a card whose content is inset for iPhone Duo's
    /// status-bar column. The safe area reserves that whole right edge though the status bar
    /// only sits in the top corner, so a card that honours it everywhere framed its photos with
    /// a dead strip; with photos bleeding through it, the inset reads as margin around text.
    func bleedsThroughHorizontalSafeArea() -> some View {
        modifier(BleedsThroughHorizontalSafeArea())
    }

    /// Pads the trailing edge just enough to clear any reserved region this view overlaps, and
    /// not at all when it doesn't. For controls that must never sit under the clock.
    func clearsReservedRegions() -> some View {
        modifier(ClearsReservedRegions())
    }
}

/// The card's own safe-area insets, measured once at its root and handed down, so a bled section
/// never measures itself. The first version did: it padded by its measured insets, which moved
/// its frame into the reserved column, which changed the insets it measured, which changed the
/// padding. On iPhone Duo's closed screen that loop never settled and the main thread spun in
/// layout until the app was killed.
private struct HorizontalSafeAreaInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets()
}

extension EnvironmentValues {
    var horizontalSafeAreaInsets: EdgeInsets {
        get { self[HorizontalSafeAreaInsetsKey.self] }
        set { self[HorizontalSafeAreaInsetsKey.self] = newValue }
    }
}

extension View {
    /// Put this on the container (a card's scroll view) whose sections bleed; its frame is not
    /// moved by what its children do, so the measurement is stable.
    func measuresHorizontalSafeArea() -> some View {
        modifier(MeasuresHorizontalSafeArea())
    }
}

private struct MeasuresHorizontalSafeArea: ViewModifier {
    @State private var insets = EdgeInsets()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { new in
                if abs(new.leading - insets.leading) > 0.5 || abs(new.trailing - insets.trailing) > 0.5 {
                    insets = new
                }
            }
            .environment(\.horizontalSafeAreaInsets, insets)
    }
}

private struct BleedsThroughHorizontalSafeArea: ViewModifier {
    @Environment(\.horizontalSafeAreaInsets) private var insets

    func body(content: Content) -> some View {
        // Ignoring the safe area inside the bled frame keeps the row's own children (a row of
        // stretching buttons, a card's background) from re-insetting for the same column.
        content
            .ignoresSafeArea(.container, edges: .horizontal)
            .padding(.leading, -insets.leading)
            .padding(.trailing, -insets.trailing)
    }
}

private struct ClearsReservedRegions: ViewModifier {
    @State private var trailingInset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .padding(.trailing, trailingInset)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onChange(of: Self.inset(in: proxy), initial: true) { _, inset in
                            trailingInset = inset
                        }
                }
            }
    }

    private static func inset(in proxy: GeometryProxy) -> CGFloat {
        guard #available(iOS 27.1, *) else { return 0 }
        let bounds = CGRect(origin: .zero, size: proxy.size)
        return proxy.reservedRegions(kind: .occlusion)
            .filter { $0.frame.intersects(bounds) }
            .map { max(0, bounds.maxX - $0.frame.minX) + 8 }
            .max() ?? 0
    }
}
