import CoreLocation

/// The spherical geometry behind the speed camera coverage cones, kept out of the views so it
/// can be tested without a map.
///
/// Everything here works on a sphere of the Earth's mean radius rather than projecting to flat
/// map points. At 100m the difference is centimetres, but the sphere doesn't care which way is
/// north or how far from the equator you are, and a flat projection does: a cone built in
/// Mercator points near the poles comes out visibly squashed.
enum RadarGeometry {
    static let earthRadiusMeters = 6_371_008.8

    /// The point `distanceMeters` away from `origin` along an initial bearing, clockwise from
    /// true north. The standard great-circle "destination point" formula.
    static func destination(
        from origin: CLLocationCoordinate2D,
        bearingDegrees: Double,
        distanceMeters: Double
    ) -> CLLocationCoordinate2D {
        let angular = distanceMeters / earthRadiusMeters
        let bearing = bearingDegrees * .pi / 180
        let lat1 = origin.latitude * .pi / 180
        let lon1 = origin.longitude * .pi / 180

        let lat2 = asin(sin(lat1) * cos(angular) + cos(lat1) * sin(angular) * cos(bearing))
        let lon2 = lon1 + atan2(
            sin(bearing) * sin(angular) * cos(lat1),
            cos(angular) - sin(lat1) * sin(lat2)
        )
        return CLLocationCoordinate2D(
            latitude: lat2 * 180 / .pi,
            longitude: normalizedLongitude(lon2 * 180 / .pi)
        )
    }

    /// Initial bearing from `from` to `to`, in 0..<360.
    static func bearing(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        let lat1 = from.latitude * .pi / 180
        let lat2 = to.latitude * .pi / 180
        let deltaLon = (to.longitude - from.longitude) * .pi / 180
        let y = sin(deltaLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(deltaLon)
        return normalizedBearing(atan2(y, x) * 180 / .pi)
    }

    /// Great-circle ground distance, in metres.
    static func distance(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        let lat1 = from.latitude * .pi / 180
        let lat2 = to.latitude * .pi / 180
        let deltaLat = lat2 - lat1
        let deltaLon = (to.longitude - from.longitude) * .pi / 180
        let a = sin(deltaLat / 2) * sin(deltaLat / 2)
            + cos(lat1) * cos(lat2) * sin(deltaLon / 2) * sin(deltaLon / 2)
        return 2 * earthRadiusMeters * atan2(sqrt(a), sqrt(1 - a))
    }

    /// The signed shortest turn from `from` to `to`, in -180...180. Plain subtraction breaks
    /// across the 359°/0° seam: a camera facing 350° and a car heading 10° are 20° apart, not 340.
    static func angularDifference(from: Double, to: Double) -> Double {
        var delta = (to - from).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        return delta
    }

    static func normalizedBearing(_ degrees: Double) -> Double {
        let wrapped = degrees.truncatingRemainder(dividingBy: 360)
        return wrapped < 0 ? wrapped + 360 : wrapped
    }

    private static func normalizedLongitude(_ degrees: Double) -> Double {
        var wrapped = (degrees + 180).truncatingRemainder(dividingBy: 360)
        if wrapped < 0 { wrapped += 360 }
        return wrapped - 180
    }

    /// The outline of a coverage sector: the pole, then the arc from one edge of the beam to the
    /// other. `MapPolygon` closes the ring itself, so the last point runs back to the pole.
    ///
    /// A beam of 360° or more has no edges to come back along, so it returns just the ring —
    /// a disc around the pole rather than a pie with a seam drawn through it.
    ///
    /// - Parameters:
    ///   - headingDegrees: Where the centre of the beam points, clockwise from true north.
    ///   - beamAngle: Total spread, split evenly either side of the heading.
    ///   - maxStepDegrees: Largest angle between neighbouring arc points. 5° keeps a 100m arc
    ///     within ~10cm of a true circle, well under anything a map can draw.
    static func sector(
        origin: CLLocationCoordinate2D,
        headingDegrees: Double,
        beamAngle: Double,
        radiusMeters: Double,
        maxStepDegrees: Double = 5
    ) -> [CLLocationCoordinate2D] {
        guard radiusMeters > 0, beamAngle > 0 else { return [] }
        let isFullCircle = beamAngle >= 360
        let spread = min(beamAngle, 360)
        let steps = max(Int((spread / max(maxStepDegrees, 0.5)).rounded(.up)), isFullCircle ? 12 : 2)
        let start = headingDegrees - spread / 2
        let stepSize = spread / Double(steps)

        // A full circle's last step lands back on its first, so it stops one short.
        let arc = (0..<(isFullCircle ? steps : steps + 1)).map { step in
            destination(
                from: origin,
                bearingDegrees: normalizedBearing(start + Double(step) * stepSize),
                distanceMeters: radiusMeters
            )
        }
        return isFullCircle ? arc : [origin] + arc
    }

    /// Whether `point` sits inside a camera's coverage.
    static func isInside(_ point: CLLocationCoordinate2D, coverageOf camera: SpeedCamera) -> Bool {
        guard distance(from: camera.coordinate, to: point) <= camera.rangeMeters else { return false }
        if camera.isOmnidirectional { return true }
        let bearingToPoint = bearing(from: camera.coordinate, to: point)
        return abs(angularDifference(from: camera.headingDegrees, to: bearingToPoint)) <= camera.beamAngle / 2
    }
}

extension SpeedCamera {
    /// The cone outline, ready for a `MapPolygon`.
    var coveragePolygon: [CLLocationCoordinate2D] {
        RadarGeometry.sector(
            origin: coordinate,
            headingDegrees: headingDegrees,
            beamAngle: beamAngle,
            radiusMeters: rangeMeters
        )
    }
}
