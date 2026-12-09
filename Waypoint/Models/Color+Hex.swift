import SwiftUI

extension Color {
    /// Creates a color from a `#RRGGBB` hex string (e.g. Google transit line colors). Nil if unparseable.
    init?(hex: String?) {
        guard var hex else { return nil }
        hex = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    /// The `#RRGGBB` round-trip counterpart to `init(hex:)`, for persisting a `ColorPicker`
    /// selection. Goes through `UIColor` since `Color` has no direct component accessor.
    var hexString: String { UIColor(self).hexString }
}

extension UIColor {
    /// `#RRGGBB` for this colour as it resolves now (a system colour differs between light and
    /// dark mode; resolve it with `resolvedColor(with:)` first to pick one).
    var hexString: String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let byte = { (value: CGFloat) in Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }
}
