import SwiftUI

extension View {
    /// The Liquid Glass both driving panels are made of: the turn banner on top and the trip card
    /// at the bottom, so they always read as one set. Clear glass, so the map shows through. It is
    /// light or dark with the phone, so text on it has to be too: `.primary`, never a fixed white,
    /// which vanished on a Day map.
    func navigationPanelGlass() -> some View {
        modifier(NavigationPanelGlass())
    }
}

extension View {
    /// A soft halo of the glass's own shade behind the panels' text, so the map can stay clear
    /// around it.
    func navigationPanelText() -> some View { modifier(NavigationPanelText()) }

    /// The shade of the panels' small labels: "Then", "arrival", "min", "mi".
    func navigationPanelLabel() -> some View { modifier(NavigationPanelLabel()) }

    /// A closer, darker halo behind the panels' small text on a night map, on top of
    /// `navigationPanelText`.
    func navigationPanelSmallText() -> some View { modifier(NavigationPanelSmallText()) }
}

private struct NavigationPanelSmallText: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.navigationMapIsDark) private var mapIsDark

    func body(content: Content) -> some View {
        let shade = Color.black.opacity(NavigationPanel.smallTextHaloOpacity(isDark: colorScheme == .dark, mapIsDark: mapIsDark))
        // Twice: one shadow spreads too thin behind thin letters, even in solid black.
        content.shadow(color: shade, radius: 3).shadow(color: shade, radius: 3)
    }
}

private struct NavigationPanelLabel: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.foregroundStyle(.primary.opacity(NavigationPanel.labelOpacity(isDark: colorScheme == .dark)))
    }
}

private struct NavigationPanelText: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.shadow(color: (colorScheme == .dark ? Color.black : .white).opacity(NavigationPanel.haloOpacity), radius: 5)
    }
}

extension EnvironmentValues {
    /// Whether the map under the driving panels is drawn dark. Not always as the phone is: Map
    /// Light can hold a Day map on a dark phone.
    @Entry var navigationMapIsDark = false
}

enum NavigationPanel {
    static let shape = RoundedRectangle(cornerRadius: 46)

    /// The small labels ("Then", "arrival"): a step back from the numbers in light. Full white in
    /// dark, where a pale street took 85% down to 4:1; their size is the step back there.
    /// Stronger letters, not a darker panel, so the glass stays as clear.
    static func labelOpacity(isDark: Bool) -> Double { isDark ? 1 : 0.85 }

    static let haloOpacity = 0.6

    /// Mapbox draws highways yellow at night, far paler than its streets, and white letters on one
    /// fell to 3.7:1. Only the small text gets this, so the glass around it stays as clear.
    static func smallTextHaloOpacity(isDark: Bool, mapIsDark: Bool) -> Double { isDark && mapIsDark ? 0.9 : 0 }

    /// How much of a blurred copy of the map lies over the sharp one. Clear glass alone doesn't
    /// blur, and street and place names ran through the instructions. More than this turns the
    /// panels milky by day and gray at night.
    static let blur = 0.3

    /// How much of the phone's own white or black is laid over the map: only what the text needs.
    /// Little or none where the phone and the map agree; about half where they don't, which keeps
    /// white labels at 4.5:1 over the palest street.
    static func wash(isDark: Bool, mapIsDark: Bool) -> Double {
        switch (isDark, mapIsDark) {
        case (false, false): 0
        case (false, true): 0.3
        case (true, true): 0.2
        case (true, false): 0.52
        }
    }
}

private struct NavigationPanelGlass: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.navigationMapIsDark) private var mapIsDark

    func body(content: Content) -> some View {
        let isDark = colorScheme == .dark
        content
            .background {
                if !reduceTransparency {
                    ZStack {
                        Rectangle().fill(.ultraThinMaterial).opacity(NavigationPanel.blur)
                        (isDark ? Color.black : .white).opacity(NavigationPanel.wash(isDark: isDark, mapIsDark: mapIsDark))
                    }
                }
            }
            .clipShape(NavigationPanel.shape)
            // Clear glass has nothing to fall back on where less transparency is asked for.
            .glassEffect(reduceTransparency ? .regular : .clear, in: NavigationPanel.shape)
    }
}
