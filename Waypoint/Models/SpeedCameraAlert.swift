import CoreLocation
import SwiftUI

/// The camera the driver needs to know about right now, and how urgently.
struct SpeedCameraAlert: Equatable, Sendable {
    enum Level: Int, Comparable, Sendable {
        /// The road ahead runs into this camera's coverage.
        case approaching
        /// The car is inside the coverage now.
        case inZone

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        var tint: Color {
            switch self {
            case .approaching: .orange
            case .inZone: .red
            }
        }
    }

    let camera: SpeedCamera
    let level: Level
    /// Metres until the car enters the coverage — zero once it's inside.
    let distanceMeters: Double
    /// Only true when the camera's limit is actually known and the car is over it.
    let isOverLimit: Bool

    /// "0.2 mi", "450 ft", "300 m": the run-in to the coverage, rounded so it ticks down
    /// calmly rather than every fix. Nil once the car is inside.
    func formattedDistance(usesMiles: Bool) -> String? {
        guard level == .approaching else { return nil }
        return Self.formatted(metres: distanceMeters, usesMiles: usesMiles)
    }

    static func formatted(metres: Double, usesMiles: Bool) -> String {
        if usesMiles {
            let feet = metres * 3.28084
            return feet < 1_000 ? "\(Int((feet / 50).rounded() * 50)) ft" : String(format: "%.1f mi", metres / 1_609.344)
        }
        return metres < 1_000 ? "\(Int((metres / 10).rounded() * 10)) m" : String(format: "%.1f km", metres / 1_000)
    }

    /// The same distance for VoiceOver: "0.2 miles", "450 feet".
    static func spoken(_ formatted: String) -> String {
        let units = [(" mi", " miles"), (" ft", " feet"), (" km", " kilometres"), (" m", " metres")]
        for (short, long) in units where formatted.hasSuffix(short) {
            return formatted.dropLast(short.count) + long
        }
        return formatted
    }
}

/// Decides which camera, if any, deserves the driver's attention.
///
/// "Approaching" means the car's current course runs into the cone within the lookahead, not
/// just "a camera is near". Near is useless at a junction: the red-light camera on the cross
/// street is 40m away and will never see you, and alerting on it teaches drivers to ignore the
/// alert. Projecting the course is a straight line, so a camera just round a bend shows up a
/// little later than on a straight road — the late side is the honest side to err on.
enum SpeedCameraAlertEvaluator {
    /// How far down the road to look: about 20 seconds of travel, but never so little that a
    /// slow crawl gets no warning, and never so much that a highway alert fires for a camera two
    /// junctions away.
    static func lookaheadMeters(speedMetersPerSecond speed: Double) -> Double {
        min(max(speed * 20, 250), 800)
    }

    /// Below this the GPS course is noise — at a standstill it swings wildly with every fix.
    static let minimumSpeedForCourse = 2.0

    static let sampleSpacingMeters = 10.0

    static func evaluate(
        location: CLLocation,
        cameras: [SpeedCamera],
        alerting: (SpeedCamera.CameraType) -> Bool = { _ in true }
    ) -> SpeedCameraAlert? {
        let position = location.coordinate
        let speed = max(location.speed, 0)
        let course: Double? = location.course >= 0 && speed >= minimumSpeedForCourse ? location.course : nil
        let lookahead = lookaheadMeters(speedMetersPerSecond: speed)

        var best: SpeedCameraAlert?
        for camera in cameras where camera.type.alertsDriver && alerting(camera.type) {
            let toPole = RadarGeometry.distance(from: position, to: camera.coordinate)
            // Nothing past the lookahead plus the cone's own reach can be entered in time.
            guard toPole <= lookahead + camera.rangeMeters else { continue }

            let candidate: SpeedCameraAlert?
            if RadarGeometry.isInside(position, coverageOf: camera) {
                candidate = alert(for: camera, level: .inZone, distance: 0, speed: speed)
            } else if let course, let entry = entryDistance(from: position, course: course, lookahead: lookahead, into: camera) {
                candidate = alert(for: camera, level: .approaching, distance: entry, speed: speed)
            } else {
                candidate = nil
            }

            guard let candidate else { continue }
            if let current = best {
                if candidate.level > current.level
                    || (candidate.level == current.level && candidate.distanceMeters < current.distanceMeters) {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        return best
    }

    /// Metres along `course` at which the car first crosses into the camera's coverage, or nil
    /// if the projected line misses it within the lookahead.
    static func entryDistance(
        from position: CLLocationCoordinate2D,
        course: Double,
        lookahead: Double,
        into camera: SpeedCamera
    ) -> Double? {
        var travelled = sampleSpacingMeters
        while travelled <= lookahead {
            let ahead = RadarGeometry.destination(from: position, bearingDegrees: course, distanceMeters: travelled)
            if RadarGeometry.isInside(ahead, coverageOf: camera) { return travelled }
            travelled += sampleSpacingMeters
        }
        return nil
    }

    private static func alert(
        for camera: SpeedCamera,
        level: SpeedCameraAlert.Level,
        distance: Double,
        speed: Double
    ) -> SpeedCameraAlert {
        let overLimit = camera.maxSpeedKph.map { speed * 3.6 > Double($0) } ?? false
        return SpeedCameraAlert(camera: camera, level: level, distanceMeters: distance, isOverLimit: overLimit)
    }
}
