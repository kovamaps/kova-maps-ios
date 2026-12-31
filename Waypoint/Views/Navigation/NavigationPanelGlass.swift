import SwiftUI

extension View {
    /// The Liquid Glass both driving panels are made of: the turn banner on top and the trip card
    /// at the bottom, so they always read as one set. The glass is untinted and light or dark with
    /// the phone, so text on it has to be too: `.primary`, never a fixed white, which vanished on
    /// a Day map.
    func navigationPanelGlass() -> some View {
        clipShape(NavigationPanel.shape)
            .glassEffect(.regular, in: NavigationPanel.shape)
    }
}

enum NavigationPanel {
    static let shape = RoundedRectangle(cornerRadius: 46)
}
