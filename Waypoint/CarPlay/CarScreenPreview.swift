#if DEBUG
import CoreLocation
import SwiftUI

/// The car screen's map, shown on the phone at a car screen's size. For trying car changes on
/// the simulator, which has no car screen here: launch with `WaypointDebugCarScreen` set
/// (`WaypointDebugCarScreenDark` for the night map).
struct CarScreenPreview: UIViewControllerRepresentable {
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "WaypointDebugCarScreen") }
    /// A common car screen: 800 × 480 pixels at 2x.
    static let size = CGSize(width: 400, height: 240)

    var location: CLLocation?
    var matchedCourse: CLLocationDirection?
    var route: [CLLocationCoordinate2D]
    var isDriving: Bool

    func makeUIViewController(context: Context) -> CarPlayMapViewController {
        let controller = CarPlayMapViewController()
        if UserDefaults.standard.bool(forKey: "WaypointDebugCarScreenDark") { controller.forcedInterfaceStyle = .dark }
        return controller
    }

    func updateUIViewController(_ controller: CarPlayMapViewController, context: Context) {
        if let location, UserDefaults.standard.bool(forKey: "WaypointDebugCarScreenLongRoute") {
            // What a 40 mile trip did before build 23: the whole line again on every fix.
            controller.draw(route: Self.longRoute(from: location.coordinate))
        } else if context.coordinator.routeCount != route.count {
            context.coordinator.routeCount = route.count
            controller.draw(route: route)
        }
        guard let location else { return }
        if isDriving {
            controller.follow(location, matchedCourse: matchedCourse, heading: nil)
        } else {
            controller.center(on: location)
        }
    }

    /// About 40 miles of winding road, 12,000 points.
    static func longRoute(from start: CLLocationCoordinate2D) -> [CLLocationCoordinate2D] {
        (0..<12_000).map { index in
            let along = Double(index) * 0.00005
            return CLLocationCoordinate2D(latitude: start.latitude + along + sin(Double(index) / 40) * 0.0004,
                                          longitude: start.longitude + along * 0.6 + cos(Double(index) / 55) * 0.0004)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var routeCount = -1 }
}
#endif
