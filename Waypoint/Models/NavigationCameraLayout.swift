import UIKit

/// Anchors the driver in the lower portion of the unobstructed map so more road ahead stays
/// visible. Padding moves the projection center directly instead of estimating a geographic
/// look-ahead offset.
enum NavigationCameraLayout {
    private static let driverVerticalFraction = 0.72

    /// How much of the map's height the cards at its foot may claim: more with an open live camera
    /// picture among them, which the car would otherwise drive under.
    static let bottomLimit = 0.4, pictureBottomLimit = 0.56

    static func padding(height: Double, topCoverage: Double, bottomCoverage: Double, bottomLimit: Double = bottomLimit) -> UIEdgeInsets {
        let height = max(1, height)
        let top = min(max(0, topCoverage), height * 0.4)
        let bottom = min(max(0, bottomCoverage), height * bottomLimit)
        let driverY = top + (height - top - bottom) * driverVerticalFraction
        // Mapbox centers a coordinate in the padded viewport.
        return UIEdgeInsets(top: max(0, 2 * driverY - height + bottom), left: 0, bottom: bottom, right: 0)
    }
}
