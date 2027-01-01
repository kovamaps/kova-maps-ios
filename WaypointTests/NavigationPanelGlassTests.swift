import SwiftUI
import XCTest
@testable import Waypoint

@MainActor
final class NavigationPanelGlassTests: XCTestCase {
    /// The map shows through as it is, or nearly, unless the phone's text colour would fail on it.
    func testTheWashIsHeavyOnlyWhereThePhoneAndTheMapDisagree() {
        XCTAssertEqual(NavigationPanel.wash(isDark: false, mapIsDark: false), 0)
        XCTAssertLessThan(NavigationPanel.wash(isDark: true, mapIsDark: true), NavigationPanel.wash(isDark: true, mapIsDark: false))
        for isDark in [false, true] {
            for mapIsDark in [false, true] {
                XCTAssertLessThan(NavigationPanel.wash(isDark: isDark, mapIsDark: mapIsDark), 0.6)
            }
        }
    }

    /// Readable labels must not cost the clear glass: no more of it is covered than in #246.
    func testTheGlassStaysAsClear() {
        XCTAssertLessThanOrEqual(NavigationPanel.blur, 0.3)
        XCTAssertLessThanOrEqual(NavigationPanel.wash(isDark: true, mapIsDark: true), 0.2)
        XCTAssertLessThanOrEqual(NavigationPanel.wash(isDark: true, mapIsDark: false), 0.52)
        XCTAssertLessThanOrEqual(NavigationPanel.wash(isDark: false, mapIsDark: true), 0.3)
    }

    /// The small text drawn on the real panel, over the palest and darkest parts of Mapbox's day
    /// and night maps, measured in the picture (#256).
    func testSmallLabelsReadOnBrightAndDarkParts() throws {
        // Highways are yellow on a dark map, and palest at dusk.
        let night = ["highway": UIColor(red: 0.83, green: 0.66, blue: 0.25, alpha: 1), "street": UIColor(red: 0.50, green: 0.52, blue: 0.60, alpha: 1),
                     "building": UIColor(red: 0.05, green: 0.06, blue: 0.14, alpha: 1)]
        let day = ["block": UIColor(red: 0.96, green: 0.94, blue: 0.93, alpha: 1), "street": UIColor(red: 0.74, green: 0.77, blue: 0.85, alpha: 1)]
        for style in [UIUserInterfaceStyle.dark, .light] {
            for (mapIsDark, parts) in [(true, night), (false, day)] {
                for (part, colour) in parts {
                    // The trip card's labels, and the banner's smaller "Then" line.
                    for (word, font) in [("mi", Font.title3.weight(.medium)), ("Then", .system(size: 15, weight: .semibold))] {
                        let contrast = try labelContrast(word, font: font, style: style, mapIsDark: mapIsDark, street: colour)
                        XCTAssertGreaterThanOrEqual(contrast, 4.5, "\(word), \(style == .dark ? "dark" : "light") phone, \(mapIsDark ? "night" : "day") map, \(part)")
                    }
                }
            }
        }
    }

    /// The label's strokes against the panel right beside them, after all the layers.
    private func labelContrast(_ word: String, font: Font, style: UIUserInterfaceStyle, mapIsDark: Bool, street: UIColor) throws -> Double {
        let size = CGSize(width: 240, height: 120)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = style
        window.rootViewController = UIHostingController(rootView: ZStack {
            Color(uiColor: street)
            Text(word).font(font).navigationPanelLabel().navigationPanelSmallText()
                .frame(width: 200, height: 92)
                .navigationPanelText()
                .navigationPanelGlass()
                .environment(\.navigationMapIsDark, mapIsDark)
        }.ignoresSafeArea())
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.preferredRange = .standard
        let picture = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: picture)
        attachment.lifetime = .keepAlways
        add(attachment)

        // The middle of the panel, which holds the word and a little of the glass around it.
        let box = CGRect(x: 90 * 3, y: 45 * 3, width: 60 * 3, height: 30 * 3)
        let image = try XCTUnwrap(picture.cgImage?.cropping(to: box))
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        func linear(_ byte: UInt8) -> Double {
            let value = Double(byte) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let light = (0..<width * height).map { 0.2126 * linear(bytes[$0 * 4]) + 0.7152 * linear(bytes[$0 * 4 + 1]) + 0.0722 * linear(bytes[$0 * 4 + 2]) }
        let sorted = light.sorted()
        let glyph = style == .dark ? sorted[sorted.count * 995 / 1000] : sorted[sorted.count * 5 / 1000]
        let middle = (glyph + sorted[sorted.count / 2]) / 2
        let isGlyph = light.map { style == .dark ? $0 > middle : $0 < middle }
        func touches(_ x: Int, _ y: Int, within reach: Int) -> Bool {
            for row in max(0, y - reach)...min(height - 1, y + reach) {
                for column in max(0, x - reach)...min(width - 1, x + reach) where isGlyph[row * width + column] { return true }
            }
            return false
        }
        // Past the soft edge of the strokes, and no further than the glass they are read against.
        var beside: [Double] = []
        for y in 0..<height {
            for x in 0..<width where !touches(x, y, within: 3) && touches(x, y, within: 8) { beside.append(light[y * width + x]) }
        }
        XCTAssertGreaterThan(beside.count, 500, "no label in the picture")
        let worst = beside.map { (max(glyph, $0) + 0.05) / (min(glyph, $0) + 0.05) }.sorted()
        return worst[worst.count / 20]
    }
}
