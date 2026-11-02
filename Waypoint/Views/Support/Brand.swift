import SwiftUI

/// Kova Maps' own palette. One accent colour replaces the system blue everywhere that blue
/// meant "Waypoint" (route, position, selection, tappable text), so changing the brand is a
/// one-line edit here. Transit line colours stay the MTA's own.
enum Brand {
    /// Deep teal — matches the AccentColor asset.
    static let accent = Color(red: 0.055, green: 0.502, blue: 0.612)
    /// A darker shade for casings and pressed states.
    static let accentDeep = Color(red: 0.03, green: 0.34, blue: 0.43)
    /// A washed-out shade for secondary routes.
    static let accentSoft = Color(red: 0.62, green: 0.82, blue: 0.87)
    /// The warm counterpoint: destination pins, "now" moments, the speeding alert halo.
    static let warm = Color(red: 0.98, green: 0.45, blue: 0.30)
}
