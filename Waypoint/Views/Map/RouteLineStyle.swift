import SwiftUI

/// Apple Maps' route colours: a bright blue line with a darker blue edge, alternates in a pale
/// blue, and traffic drawn as the whole width of the line in amber or red with its own edge.
///
/// The edge used to be the line colour mixed toward black, which turned the route navy-outlined
/// and heavy — closer to Google's look than Apple's. Apple's edge is a deeper shade of the same
/// blue, so the line reads as one bright ribbon.
enum RouteLineStyle {
    // Bright, with a dark outline, as Google's car map draws its route (compared on the
    // CarPlay Simulator, 2026-11-18): the outline is what makes the line read as sitting on one
    // carriageway of a divided road and not between the two.
    static let blue = Color(red: 0.12, green: 0.58, blue: 1.0)
    static let blueEdge = Color(red: 0.02, green: 0.20, blue: 0.52)
    /// The routes you didn't pick: the same blue, washed out, so they read as options for this
    /// trip rather than as unrelated grey roads.
    static let alternate = Color(red: 0.62, green: 0.78, blue: 1.0)
    static let alternateEdge = Color(red: 0.42, green: 0.63, blue: 0.97)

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
