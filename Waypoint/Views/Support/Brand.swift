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

extension Brand {
    /// Kova's control shape. Map controls, chips and pins are all tiles, never circles or pills.
    static let tile = RoundedRectangle(cornerRadius: 16, style: .continuous)
    static let smallTile = RoundedRectangle(cornerRadius: 12, style: .continuous)

    /// The Kova mark: a kite. It is the position marker, the compass needle and the search mark.
    struct Kite: Shape {
        func path(in rect: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: rect.midX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.62))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.62))
            p.closeSubpath()
            return p
        }
    }

    /// The small point under a pin or route tag.
    struct Stem: Shape {
        func path(in rect: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            p.closeSubpath()
            return p
        }
    }
}
