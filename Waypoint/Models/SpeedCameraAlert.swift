import CoreLocation

/// The camera the driver needs to know about right now, and how urgently.
struct SpeedCameraAlert: Equatable, Sendable {
    enum Level: Int, Comparable, Sendable {
        /// The road ahead runs into this camera's coverage.
        case approaching
        /// The car is inside the coverage now.
        case inZone

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let camera: SpeedCamera
    let level: Level
    /// Metres until the car enters the coverage — zero once it's inside.
    let distanceMeters: Double
    /// Only true when the camera's limit is actually known and the car is over it.
    let isOverLimit: Bool
    /// Metres until the camera itself, along the route while the car is on it. What the driver is
    /// shown counting down; `distanceMeters` decides when to warn.
    var metresToCamera: Double?

    /// The countdown in words, nil at the camera: "0.2 mi", "450 ft".
    func countdownText(usesMiles: Bool) -> String? {
        guard let metresToCamera else { return formattedDistance(usesMiles: usesMiles) }
        return metresToCamera <= CameraApproach.nowMetres ? nil : Self.formatted(metres: metresToCamera, usesMiles: usesMiles)
    }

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

/// The warning as the map draws it: which camera, how urgent, whether the car is over its
/// limit. It changes when the warning does, not as the distance counts down (that is
/// `CameraAlertCenter.shownDistance`, read by the warned marker alone), so the map's content
/// and the other markers are not rebuilt on the run-in.
struct ShownCameraWarning: Equatable, Sendable {
    let cameraID: UUID
    let level: SpeedCameraAlert.Level
    let isOverLimit: Bool
    /// The camera's limit in the driver's units, when known.
    let limit: Int?

    init(_ alert: SpeedCameraAlert, usesMiles: Bool) {
        cameraID = alert.camera.id
        level = alert.level
        isOverLimit = alert.isOverLimit
        limit = alert.camera.type == .redLight ? nil : alert.camera.limit(usesMiles: usesMiles)
    }
}

/// Decides which camera, if any, deserves the driver's attention.
///
/// "Approaching" means the car's current course runs into the cone within the lookahead, not
/// just "a camera is near". Near is useless at a junction: the red-light camera on the cross
/// street is 40m away and will never see you, and alerting on it teaches drivers to ignore the
/// alert. Projecting the course is a straight line, so a camera just round a bend shows up a
/// little later than on a straight road — the late side is the honest side to err on.
///
/// While the car is on its route, the route is the road ahead instead (`onRoute`): a camera round
/// the bend is warned about in time, and one on the street alongside or across isn't at all.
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
        alerting: (SpeedCamera.CameraType) -> Bool = { _ in true },
        onRoute: ((SpeedCamera) -> RoutePass?)? = nil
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
            // A toll is judged on the route before it gets here (`CameraAlertCenter.alertable`).
            var pass: RoutePass?
            if let onRoute, !camera.type.isToll {
                pass = onRoute(camera)
                if pass == nil { continue }
            }
            // The way the car will be going at the camera: the route's, else its own.
            let course = pass?.course ?? course
            // "NB" watches northbound cars, not the ones across the median or on the side street.
            if let course, camera.watchesNamedTraffic, !watches(camera, course: course, within: 60) { continue }
            // A pair of cameras, one per direction (14th St NW's northbound and southbound,
            // 20 m apart, pointing opposite ways): only the one watching this direction warns.
            // Past the northbound camera the car sat in the southbound one's cone, behind it,
            // and was told it was in its zone. A lone camera is left alone (OSM's `direction` is
            // mapped both ways, and a rear-facing camera watches traffic driving away from it),
            // and so are cameras on a junction's other approaches, which don't point opposite.
            if let course, !watches(camera, course: course),
               cameras.contains(where: { other in
                   other.id != camera.id && other.type == camera.type && !other.isOmnidirectional
                       && abs(RadarGeometry.angularDifference(from: other.headingDegrees, to: camera.headingDegrees)) >= 135
                       && watches(other, course: course)
                       && RadarGeometry.distance(from: other.coordinate, to: camera.coordinate) <= pairMetres
               }) { continue }

            let candidate: SpeedCameraAlert?
            if let pass {
                let entry = pass.metres - camera.rangeMeters
                candidate = entry > lookahead ? nil
                    : alert(for: camera, level: entry > 0 ? .approaching : .inZone, distance: max(0, entry), toCamera: pass.metres, speed: speed)
            } else if RadarGeometry.isInside(position, coverageOf: camera) {
                candidate = alert(for: camera, level: .inZone, distance: 0, toCamera: toPole, speed: speed)
            } else if let course, let entry = entryDistance(from: position, course: course, lookahead: lookahead, into: camera) {
                candidate = alert(for: camera, level: .approaching, distance: entry, toCamera: toPole, speed: speed)
            } else {
                candidate = nil
            }

            guard let candidate else { continue }
            if let current = best {
                if isMorePressing(candidate, than: current) { best = candidate }
            } else {
                best = candidate
            }
        }
        return best
    }

    /// Where the route ahead passes a camera: how far along it, and which way it runs there.
    struct RoutePass: Equatable {
        let metres: Double
        let course: CLLocationDirection
    }

    /// How close the other camera of a one-per-direction pair stands.
    static let pairMetres = 40.0

    /// Whether a car on `course` is driving into the camera's view rather than away from it:
    /// within 90° of the way the watched traffic goes (opposite the way the camera points).
    /// Every camera watches every way when its direction isn't known.
    static func watches(_ camera: SpeedCamera, course: Double, within degrees: Double = 90) -> Bool {
        if camera.isOmnidirectional { return true }
        let watchedTraffic = RadarGeometry.normalizedBearing(camera.headingDegrees + 180)
        return abs(RadarGeometry.angularDifference(from: course, to: watchedTraffic)) <= degrees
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

    /// Inside two zones at once, the camera that comes first; of a speed and a red-light camera
    /// on one pole, the one that sees further, so the warning up doesn't change its mind halfway.
    private static func isMorePressing(_ a: SpeedCameraAlert, than b: SpeedCameraAlert) -> Bool {
        if a.level != b.level { return a.level > b.level }
        if a.distanceMeters != b.distanceMeters { return a.distanceMeters < b.distanceMeters }
        let ahead = (a.metresToCamera ?? 0) - (b.metresToCamera ?? 0)
        if abs(ahead) > 5 { return ahead < 0 }
        return a.camera.rangeMeters > b.camera.rangeMeters
    }

    private static func alert(
        for camera: SpeedCamera,
        level: SpeedCameraAlert.Level,
        distance: Double,
        toCamera: Double,
        speed: Double
    ) -> SpeedCameraAlert {
        let overLimit = camera.maxSpeedKph.map { speed * 3.6 > Double($0) } ?? false
        return SpeedCameraAlert(camera: camera, level: level, distanceMeters: distance, isOverLimit: overLimit,
                                metresToCamera: toCamera)
    }
}
