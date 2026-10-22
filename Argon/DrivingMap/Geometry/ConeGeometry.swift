import Foundation
import CoreLocation

public enum ConeGeometry {
    public static let earthRadiusMeters: Double = 6_371_000.0

    /// Normalizes any angle in degrees into [0, 360)
    public static func normalizeAngle(_ degrees: Double) -> Double {
        let mod = degrees.truncatingRemainder(dividingBy: 360.0)
        return mod < 0 ? mod + 360.0 : mod
    }

    /// Shortest signed angular difference in degrees within [-180, 180]
    public static func shortestAngleDifference(from a: Double, to b: Double) -> Double {
        let diff = (b - a + 540.0).truncatingRemainder(dividingBy: 360.0) - 180.0
        return diff
    }

    /// Computes destination coordinate on a sphere given origin, initial bearing (degrees), and distance (meters).
    public static func destinationCoordinate(
        from origin: CLLocationCoordinate2D,
        bearingDegrees: Double,
        distanceMeters: Double
    ) -> CLLocationCoordinate2D {
        let angularDistance = distanceMeters / earthRadiusMeters
        let bearingRad = bearingDegrees * .pi / 180.0
        let lat1 = origin.latitude * .pi / 180.0
        let lon1 = origin.longitude * .pi / 180.0

        let sinLat1 = sin(lat1)
        let cosLat1 = cos(lat1)
        let sinAd = sin(angularDistance)
        let cosAd = cos(angularDistance)

        let sinLat2 = sinLat1 * cosAd + cosLat1 * sinAd * cos(bearingRad)
        let lat2 = asin(max(-1.0, min(1.0, sinLat2)))

        let y = sin(bearingRad) * sinAd * cosLat1
        let x = cosAd - sinLat1 * sinLat2
        let lon2 = lon1 + atan2(y, x)

        let normalizedLon = ((lon2 * 180.0 / .pi) + 540.0).truncatingRemainder(dividingBy: 360.0) - 180.0
        return CLLocationCoordinate2D(latitude: lat2 * 180.0 / .pi, longitude: normalizedLon)
    }

    /// Haversine distance in meters between two coordinates.
    public static func distanceMeters(
        from a: CLLocationCoordinate2D,
        to b: CLLocationCoordinate2D
    ) -> Double {
        let dLat = (b.latitude - a.latitude) * .pi / 180.0
        let dLon = (b.longitude - a.longitude) * .pi / 180.0
        let lat1 = a.latitude * .pi / 180.0
        let lat2 = b.latitude * .pi / 180.0

        let sinDLat = sin(dLat / 2.0)
        let sinDLon = sin(dLon / 2.0)
        let h = sinDLat * sinDLat + cos(lat1) * cos(lat2) * sinDLon * sinDLon
        let c = 2.0 * atan2(sqrt(max(0.0, h)), sqrt(max(0.0, 1.0 - h)))
        return earthRadiusMeters * c
    }

    /// Initial forward azimuth (bearing) in degrees [0, 360) from coordinate `a` to coordinate `b`.
    public static func initialBearingDegrees(
        from a: CLLocationCoordinate2D,
        to b: CLLocationCoordinate2D
    ) -> Double {
        let lat1 = a.latitude * .pi / 180.0
        let lat2 = b.latitude * .pi / 180.0
        let dLon = (b.longitude - a.longitude) * .pi / 180.0

        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let theta = atan2(y, x) * 180.0 / .pi
        return normalizeAngle(theta)
    }

    /// Returns closed polygon coordinates for a radar sector:
    /// `[origin, arc_0, arc_1, ..., arc_steps, origin]`
    public static func sectorCoordinates(
        origin: CLLocationCoordinate2D,
        bearingDegrees: Double,
        spreadDegrees: Double,
        radiusMeters: Double,
        steps: Int = 18
    ) -> [CLLocationCoordinate2D] {
        let safeSteps = max(2, steps)
        let halfSpread = spreadDegrees / 2.0
        let startBearing = bearingDegrees - halfSpread
        let stepAngle = spreadDegrees / Double(safeSteps)

        var points: [CLLocationCoordinate2D] = []
        points.reserveCapacity(safeSteps + 3)
        points.append(origin)

        for i in 0...safeSteps {
            let angle = normalizeAngle(startBearing + Double(i) * stepAngle)
            let arcPoint = destinationCoordinate(
                from: origin,
                bearingDegrees: angle,
                distanceMeters: radiusMeters
            )
            points.append(arcPoint)
        }

        points.append(origin)
        return points
    }

    /// Determines whether `point` lies inside the spherical sector defined by origin, bearing, spread, and radius.
    public static func isPointInSector(
        point: CLLocationCoordinate2D,
        origin: CLLocationCoordinate2D,
        bearingDegrees: Double,
        spreadDegrees: Double,
        radiusMeters: Double
    ) -> Bool {
        let dist = distanceMeters(from: origin, to: point)
        guard dist <= radiusMeters else { return false }
        if dist < 0.5 { return true }

        let bearingToPoint = initialBearingDegrees(from: origin, to: point)
        let angleDiff = abs(shortestAngleDifference(from: bearingDegrees, to: bearingToPoint))
        return angleDiff <= (spreadDegrees / 2.0)
    }
}
