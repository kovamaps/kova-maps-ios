import SwiftUI

/// Kova's route colours: a teal line with a deeper teal edge, alternates in a pale teal, and traffic drawn as the whole width of the line in amber or red with its own edge.
///
/// The edge used to be the line colour mixed toward black, which turned the route navy-outlined
/// and heavy — closer to Google's look than Apple's. Apple's edge is a deeper shade of the same
/// blue, so the line reads as one bright ribbon.
enum RouteLineStyle {
    static let blue = Brand.accent
    static let blueEdge = Brand.accentDeep
    /// The routes you didn't pick: the same blue, washed out, so they read as options for this
    /// trip rather than as unrelated grey roads.
    static let alternate = Brand.accentSoft
    static let alternateEdge = Brand.accent.opacity(0.55)

    /// The edge drawn under a line of `color`.
    static func edge(for color: Color) -> Color {
        if color == blue || color == .blue { return blueEdge }
        if color == alternate { return alternateEdge }
        return color.mix(with: .black, by: 0.25)
    }

    /// Driving routes use Apple's blue; anything else (a subway line's colour) keeps its own.
    static func fill(for color: Color) -> Color {
        color == .blue ? blue : color
    }
}
