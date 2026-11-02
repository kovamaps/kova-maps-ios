import SwiftUI

extension View {
    /// Lets a photo run edge to edge across a card whose content is inset for iPhone Duo's
    /// status-bar column. The safe area reserves that whole right edge though the status bar
    /// only sits in the top corner, so a card that honours it everywhere framed its photos with
    /// a dead strip; with photos bleeding through it, the inset reads as margin around text.
    func bleedsThroughHorizontalSafeArea(when isEnabled: Bool = true) -> some View {
        modifier(BleedsThroughHorizontalSafeArea(isEnabled: isEnabled))
    }

    /// Pads the trailing edge just enough to clear any reserved region this view overlaps, and
    /// not at all when it doesn't. For controls that must never sit under the clock.
    func clearsReservedRegions() -> some View {
        modifier(ClearsReservedRegions())
    }
}

private struct BleedsThroughHorizontalSafeArea: ViewModifier {
    let isEnabled: Bool
    @State private var insets = EdgeInsets()

    func body(content: Content) -> some View {
        // Ignoring the safe area inside the bled frame keeps the row's own children (a row of
        // stretching buttons, a card's background) from re-insetting for the same column.
        content
            .ignoresSafeArea(.container, edges: isEnabled ? .horizontal : [])
            .padding(.leading, isEnabled ? -insets.leading : 0)
            .padding(.trailing, isEnabled ? -insets.trailing : 0)
            .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets = $0 }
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
