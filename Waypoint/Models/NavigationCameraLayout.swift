import UIKit

/// Keeps the driver's position horizontally centered in the usable map area. Padding moves
/// the projection center directly instead of estimating a geographic look-ahead offset.
enum NavigationCameraLayout {
    static func padding(height: Double, topCoverage: Double, bottomCoverage: Double) -> UIEdgeInsets {
        let height = max(1, height)
        let top = min(max(0, topCoverage), height * 0.4)
        let bottom = min(max(0, bottomCoverage), height * 0.4)
        let driverY = top + (height - top - bottom) * 0.65
        // Mapbox centers a coordinate in the padded viewport.
        return UIEdgeInsets(top: max(0, 2 * driverY - height + bottom), left: 0, bottom: bottom, right: 0)
    }
}
