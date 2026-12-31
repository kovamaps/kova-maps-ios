import SwiftUI

extension View {
    /// The Liquid Glass both driving panels are made of: the turn banner on top and the trip card
    /// at the bottom, so they always read as one set. The glass is untinted, so the map behind it
    /// decides how bright it is: the panel is light or dark with the map, not the phone. A Day map
    /// on a dark phone left white text on pale glass, at 3.9:1. Text on it is `.primary`, never a
    /// fixed white.
    func navigationPanelGlass() -> some View {
        modifier(NavigationPanelGlass())
    }
}

enum NavigationPanel {
    static let shape = RoundedRectangle(cornerRadius: 46)
}

private struct NavigationPanelGlass: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(MapLook.storageKey) private var look = MapLook.auto.rawValue

    func body(content: Content) -> some View {
        let isDark = (MapLook(rawValue: look) ?? .auto).drawsDark(in: colorScheme)
        content
            .clipShape(NavigationPanel.shape)
            .glassEffect(.regular, in: NavigationPanel.shape)
            .environment(\.colorScheme, isDark ? .dark : .light)
    }
}
