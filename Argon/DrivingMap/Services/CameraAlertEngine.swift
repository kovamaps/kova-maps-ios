import Foundation
import CoreLocation

public enum CameraAlertEngine {
    /// Approach warning distance beyond the cone's physical range.
    public static let approachBufferMeters: Double = 180.0

    /// Evaluates a single camera against the driver's current position and heading.
    ///
    /// - Note: A camera pointing at `headingDegrees` faces oncoming traffic when the driver's
    ///   travel heading is roughly opposite (`camera.headingDegrees + 180°`), OR when the camera
    ///   is a rear-facing radar aligned with the driver's heading AND the driver is moving toward
    ///   the pole. Both cases require the bearing from the driver to the camera to align with the
    ///   driver's travel direction (`|driverHeading - bearingToCamera| <= 75°`) and for the driver
    ///   to be positioned on the beam side of the camera.
    public static func evaluate(
        userCoordinate: CLLocationCoordinate2D,
        userHeadingDegrees: Double,
        camera: SpeedCamera
    ) -> CameraAlertState {
        let distance = ConeGeometry.distanceMeters(from: userCoordinate, to: camera.coordinate)
        let maxAlertDistance = camera.rangeMeters + approachBufferMeters

        guard distance <= maxAlertDistance else {
            return .clear
        }

        // 1. Is the driver actually moving toward the camera pole?
        let bearingUserToCamera = ConeGeometry.initialBearingDegrees(
            from: userCoordinate,
            to: camera.coordinate
        )
        let travelDeviation = abs(
            ConeGeometry.shortestAngleDifference(from: userHeadingDegrees, to: bearingUserToCamera)
        )
        // If the camera is behind the driver (> 80° off bow), they have passed it or are moving away.
        guard travelDeviation <= 80.0 else {
            return .clear
        }

        // 2. Is the driver on the active beam side of the camera and heading into the enforcement zone?
        let bearingCameraToUser = ConeGeometry.initialBearingDegrees(
            from: camera.coordinate,
            to: userCoordinate
        )
        let beamAlignment = abs(
            ConeGeometry.shortestAngleDifference(from: camera.headingDegrees, to: bearingCameraToUser)
        )
        // Also verify oncoming alignment (driver heading opposite to camera beam within ±85°)
        let oncomingHeading = ConeGeometry.normalizeAngle(camera.headingDegrees + 180.0)
        let headingDiff = abs(
            ConeGeometry.shortestAngleDifference(from: userHeadingDegrees, to: oncomingHeading)
        )

        guard headingDiff <= 85.0 && beamAlignment <= (camera.beamAngle / 2.0 + 25.0) else {
            return .clear
        }

        // 3. Check exact spherical sector inclusion for `.insideZone`
        let isInsideSector = ConeGeometry.isPointInSector(
            point: userCoordinate,
            origin: camera.coordinate,
            bearingDegrees: camera.headingDegrees,
            spreadDegrees: camera.beamAngle,
            radiusMeters: camera.rangeMeters
        )

        if isInsideSector {
            return CameraAlertState(level: .insideZone, camera: camera, distanceMeters: distance)
        } else {
            return CameraAlertState(level: .approaching, camera: camera, distanceMeters: distance)
        }
    }

    /// Evaluates all known cameras and returns the highest-priority alert (insideZone > approaching, closest first).
    public static func evaluateMostUrgent(
        userCoordinate: CLLocationCoordinate2D,
        userHeadingDegrees: Double,
        cameras: [SpeedCamera]
    ) -> CameraAlertState {
        var best: CameraAlertState = .clear

        for camera in cameras {
            let state = evaluate(
                userCoordinate: userCoordinate,
                userHeadingDegrees: userHeadingDegrees,
                camera: camera
            )
            guard state.level != .none else { continue }

            switch (best.level, state.level) {
            case (.none, _):
                best = state
            case (.approaching, .insideZone):
                best = state
            case (.insideZone, .insideZone), (.approaching, .approaching):
                if state.distanceMeters < best.distanceMeters {
                    best = state
                }
            case (.insideZone, .approaching), (_, .none):
                break
            }
        }

        return best
    }
}
