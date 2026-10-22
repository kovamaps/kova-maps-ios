import CoreLocation
import MapKit
import Observation
import SwiftUI

/// The two map surfaces the drive screen offers.
enum DriveMapLayer: String, CaseIterable, Identifiable {
    case standard, satellite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: "Default"
        case .satellite: "3D Satellite"
        }
    }

    var subtitle: String {
        switch self {
        case .standard: "Vector map with live traffic"
        case .satellite: "Aerial imagery with terrain and buildings"
        }
    }

    var symbol: String {
        switch self {
        case .standard: "map.fill"
        case .satellite: "globe.americas.fill"
        }
    }

    /// Both run `.realistic` elevation: that's what makes buildings and terrain stand up once the
    /// cockpit view tilts the camera. On `.flat` the 3D button would only tilt a flat sheet.
    var style: MapStyle {
        switch self {
        case .standard:
            // Traffic on — this is a driving screen. Shops and cafés off: at speed they're
            // clutter competing with the camera markers for the same glance.
            .standard(elevation: .realistic, pointsOfInterest: .excludingAll, showsTraffic: true)
        case .satellite:
            .imagery(elevation: .realistic)
        }
    }
}

/// Top-down map versus a camera tilted behind the car.
enum DrivePerspective: Equatable {
    case topDown, cockpit

    var pitch: Double {
        switch self {
        case .topDown: 0
        case .cockpit: DriveMapController.cockpitPitch
        }
    }

    var toggled: Self { self == .topDown ? .cockpit : .topDown }
}

/// Mirrors what the one location button cycles through, same as Apple Maps' own.
enum DriveTrackingMode: Equatable {
    /// The driver has panned away; nothing moves the camera but their fingers.
    case freeRoam
    /// Centred on the car, north up.
    case centerOnUser
    /// Centred on the car and turned to face the way it's going.
    case headingFollow

    var symbol: String {
        switch self {
        case .freeRoam: "location"
        case .centerOnUser: "location.fill"
        case .headingFollow: "location.north.line.fill"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .freeRoam: "Center on my location"
        case .centerOnUser: "Following my location. Tap to follow heading"
        case .headingFollow: "Following heading. Tap to face north"
        }
    }

    /// The next state a tap on the button moves to.
    var next: Self {
        switch self {
        case .freeRoam: .centerOnUser
        case .centerOnUser: .headingFollow
        case .headingFollow: .centerOnUser
        }
    }
}

/// Owns the drive screen's camera: where it points, how tilted it is, and what's under it.
///
/// Following is driven by hand, one camera per GPS fix, rather than by MapKit's
/// `.userLocation(followsHeading:)`. That was the first version, and in the simulator it failed exactly
/// where a drive screen needs it most: a tracking position carries no pitch or distance of its own,
/// so every time control was handed back to it MapKit re-applied its default zoom — the cockpit
/// view tilted, then drifted back out to a ~3km overview where 100m camera cones are hidden under
/// their own markers. Building the camera ourselves is what lets tilt, distance and heading all
/// hold at once. `.userLocation` survives only as the opening position, before the first fix.
@Observable
@MainActor
final class DriveMapController {
    nonisolated static let cockpitPitch: Double = 60
    /// Close enough to read street names and see a cone on the road, far enough to see the next
    /// junction coming.
    nonisolated static let cockpitDistance: Double = 650
    nonisolated static let topDownDistance: Double = 1_400
    /// Matches the GPS cadence, so each glide ends about when the next fix lands and the map
    /// moves continuously instead of in hops.
    nonisolated static let followAnimationDuration: Double = 1.0
    static let flightDuration: Double = 0.7

    var cameraPosition: MapCameraPosition = .userLocation(followsHeading: false, fallback: .automatic)
    private(set) var tracking: DriveTrackingMode = .centerOnUser
    private(set) var perspective: DrivePerspective = .topDown
    var layer: DriveMapLayer = .standard

    /// The camera as last reported by the map, for building the next one from.
    private(set) var currentCamera: MapCamera?
    /// While a deliberate move (tilt, recentre, north-up) is in the air, fixes don't steer —
    /// a fix landing mid-flight would otherwise cut the animation short.
    private var flightEndsAt: Date = .distantPast

    var isRotated: Bool {
        guard let heading = currentCamera?.heading else { return false }
        return abs(RadarGeometry.angularDifference(from: 0, to: heading)) > 1
    }

    // MARK: Map feedback

    func cameraDidChange(_ camera: MapCamera) {
        currentCamera = camera
    }

    /// Called when the map writes a new position back into the binding. A position the user
    /// dragged to has stopped following, and the button has to say so.
    func positionDidChange() {
        if cameraPosition.positionedByUser, !cameraPosition.followsUserLocation, tracking != .freeRoam {
            tracking = .freeRoam
        }
    }

    /// Keeps the camera on the car. Called on every GPS fix.
    ///
    /// - Parameter compassHeading: The device heading, used for heading-follow when the car is
    ///   too slow for its GPS course to mean anything.
    func follow(_ fix: CLLocation, compassHeading: Double?, reduceMotion: Bool) {
        guard tracking != .freeRoam, Date() >= flightEndsAt else { return }
        let target = followCamera(at: fix.coordinate, course: Self.heading(for: fix, compass: compassHeading))
        withAnimation(reduceMotion ? nil : .linear(duration: Self.followAnimationDuration)) {
            cameraPosition = .camera(target)
        }
    }

    // MARK: Commands

    /// The location button.
    func cycleTracking(userLocation: CLLocation?, compassHeading: Double?, reduceMotion: Bool) {
        setTracking(tracking.next, userLocation: userLocation, compassHeading: compassHeading, reduceMotion: reduceMotion)
    }

    /// Centre-on-user is north-up; heading-follow turns to face the road. Either way the map
    /// flies to the car at the current perspective's tilt and height.
    func setTracking(
        _ mode: DriveTrackingMode,
        userLocation: CLLocation?,
        compassHeading: Double?,
        reduceMotion: Bool
    ) {
        tracking = mode
        guard mode != .freeRoam, let userLocation else { return }
        fly(to: followCamera(
            at: userLocation.coordinate,
            course: Self.heading(for: userLocation, compass: compassHeading)
        ), reduceMotion: reduceMotion)
    }

    /// The 2D/3D button.
    func togglePerspective(userLocation: CLLocationCoordinate2D?, reduceMotion: Bool) {
        perspective = perspective.toggled
        let target = Self.camera(
            for: perspective,
            from: currentCamera,
            centeredOn: tracking == .freeRoam ? nil : userLocation
        )
        guard let target else { return }
        fly(to: target, reduceMotion: reduceMotion)
    }

    /// The compass: straighten to north without giving up following.
    func alignNorth(reduceMotion: Bool) {
        guard let camera = currentCamera else { return }
        if tracking == .headingFollow { tracking = .centerOnUser }
        fly(to: MapCamera(
            centerCoordinate: camera.centerCoordinate,
            distance: camera.distance,
            heading: 0,
            pitch: camera.pitch
        ), reduceMotion: reduceMotion)
    }

    /// Flies to something the driver picked — a search result, a camera in the list. Stops
    /// following, or the next fix would yank the map straight back.
    func focus(on coordinate: CLLocationCoordinate2D, distance: Double = 900, reduceMotion: Bool) {
        tracking = .freeRoam
        fly(to: MapCamera(
            centerCoordinate: coordinate,
            distance: distance,
            heading: currentCamera?.heading ?? 0,
            pitch: perspective.pitch
        ), reduceMotion: reduceMotion)
    }

    // MARK: Internals

    private func followCamera(at coordinate: CLLocationCoordinate2D, course: Double?) -> MapCamera {
        let current = currentCamera?.heading ?? 0
        let heading: Double
        switch tracking {
        case .headingFollow:
            // Unwound onto the side of the seam the camera is already on, so 350° → 10° turns
            // 20° right instead of spinning 340° left.
            heading = course.map { MapViewModel.shortWay(to: $0, from: current) } ?? current
        case .centerOnUser, .freeRoam:
            heading = MapViewModel.shortWay(to: 0, from: current)
        }
        return MapCamera(
            centerCoordinate: coordinate,
            distance: perspective == .cockpit ? Self.cockpitDistance : Self.topDownDistance,
            heading: heading,
            pitch: perspective.pitch
        )
    }

    /// The way the car faces: GPS course while moving, the compass when crawling or stopped.
    nonisolated static func heading(for fix: CLLocation, compass: Double?) -> Double? {
        if fix.course >= 0, fix.speed >= SpeedCameraAlertEvaluator.minimumSpeedForCourse {
            return fix.course
        }
        return compass
    }

    private func fly(to camera: MapCamera, reduceMotion: Bool) {
        guard !reduceMotion else {
            cameraPosition = .camera(camera)
            return
        }
        flightEndsAt = Date().addingTimeInterval(Self.flightDuration)
        withAnimation(.smooth(duration: Self.flightDuration)) {
            cameraPosition = .camera(camera)
        }
    }

    /// The camera a perspective change should land on. Pure, so the tilt behaviour is testable
    /// without a map on screen.
    ///
    /// Tilting in also pulls in: at 60° from the height of a top-down city view the horizon is
    /// most of the screen and the road is a sliver at the bottom. Tilting back out restores a
    /// height that shows the neighbourhood.
    nonisolated static func camera(
        for perspective: DrivePerspective,
        from current: MapCamera?,
        centeredOn userLocation: CLLocationCoordinate2D?
    ) -> MapCamera? {
        guard let current else {
            guard let userLocation else { return nil }
            return MapCamera(
                centerCoordinate: userLocation,
                distance: perspective == .cockpit ? cockpitDistance : topDownDistance,
                heading: 0,
                pitch: perspective.pitch
            )
        }
        let distance: Double
        switch perspective {
        case .cockpit: distance = min(current.distance, cockpitDistance)
        case .topDown: distance = max(current.distance, topDownDistance)
        }
        return MapCamera(
            centerCoordinate: userLocation ?? current.centerCoordinate,
            distance: distance,
            heading: current.heading,
            pitch: perspective.pitch
        )
    }
}
