package com.kovamaps.android.data.geo

import com.kovamaps.android.data.model.LatLng
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

/** Spherical geometry helpers. Everything is in metres and degrees. */
object Geo {
    private const val EARTH_RADIUS = 6_371_008.8

    fun distance(a: LatLng, b: LatLng): Double {
        val dLat = Math.toRadians(b.latitude - a.latitude)
        val dLng = Math.toRadians(b.longitude - a.longitude)
        val lat1 = Math.toRadians(a.latitude)
        val lat2 = Math.toRadians(b.latitude)
        val h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLng / 2) * sin(dLng / 2)
        return 2 * EARTH_RADIUS * atan2(sqrt(h), sqrt(1 - h))
    }

    /** Initial bearing from [a] to [b], 0..360 clockwise from north. */
    fun bearing(a: LatLng, b: LatLng): Double {
        val lat1 = Math.toRadians(a.latitude)
        val lat2 = Math.toRadians(b.latitude)
        val dLng = Math.toRadians(b.longitude - a.longitude)
        val y = sin(dLng) * cos(lat2)
        val x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLng)
        return (Math.toDegrees(atan2(y, x)) + 360) % 360
    }

    /** Smallest signed difference between two headings, in -180..180. */
    fun headingDelta(from: Double, to: Double): Double {
        var d = (to - from) % 360
        if (d > 180) d -= 360
        if (d < -180) d += 360
        return d
    }

    data class Projection(
        /** Index of the segment start in the polyline. */
        val segmentIndex: Int,
        /** 0..1 along that segment. */
        val fraction: Double,
        val point: LatLng,
        val distanceMeters: Double,
    )

    /**
     * Nearest point on the polyline to [p], searched from [fromIndex] onward within [window]
     * segments. Navigation uses the window so a route that doubles back on itself can't snap
     * the driver to a later stretch they haven't reached.
     */
    fun project(path: List<LatLng>, p: LatLng, fromIndex: Int = 0, window: Int = Int.MAX_VALUE): Projection? {
        if (path.size < 2) return null
        val start = fromIndex.coerceIn(0, path.size - 2)
        val end = if (window == Int.MAX_VALUE) path.size - 2 else (start + window).coerceAtMost(path.size - 2)
        var best: Projection? = null
        val cosLat = cos(Math.toRadians(p.latitude))
        for (i in start..end) {
            val a = path[i]
            val b = path[i + 1]
            // Equirectangular projection is accurate enough over a few hundred metres and
            // avoids a trig call per vertex.
            val ax = (a.longitude - p.longitude) * cosLat
            val ay = a.latitude - p.latitude
            val bx = (b.longitude - p.longitude) * cosLat
            val by = b.latitude - p.latitude
            val dx = bx - ax
            val dy = by - ay
            val len2 = dx * dx + dy * dy
            val t = if (len2 == 0.0) 0.0 else ((-ax * dx - ay * dy) / len2).coerceIn(0.0, 1.0)
            val point = LatLng(a.latitude + (b.latitude - a.latitude) * t, a.longitude + (b.longitude - a.longitude) * t)
            val d = distance(p, point)
            if (best == null || d < best.distanceMeters) best = Projection(i, t, point, d)
        }
        return best
    }

    /**
     * Metres from [p] to the line [line], measured to the line rather than to its vertices.
     * Flat-earth metres about [p]: plenty at the tens of metres this is used for.
     */
    fun distanceToLine(p: LatLng, line: List<LatLng>): Double {
        if (line.isEmpty()) return Double.MAX_VALUE
        if (line.size == 1) return distance(p, line[0])
        val mx = METRES_PER_DEGREE * cos(Math.toRadians(p.latitude))
        var best = Double.MAX_VALUE
        var ax = (line[0].longitude - p.longitude) * mx
        var ay = (line[0].latitude - p.latitude) * METRES_PER_DEGREE
        for (i in 1 until line.size) {
            val bx = (line[i].longitude - p.longitude) * mx
            val by = (line[i].latitude - p.latitude) * METRES_PER_DEGREE
            val dx = bx - ax
            val dy = by - ay
            val len2 = dx * dx + dy * dy
            val t = if (len2 > 0) ((-ax * dx - ay * dy) / len2).coerceIn(0.0, 1.0) else 0.0
            val px = ax + dx * t
            val py = ay + dy * t
            val d = sqrt(px * px + py * py)
            if (d < best) best = d
            ax = bx; ay = by
        }
        return best
    }

    const val METRES_PER_DEGREE = 111_320.0

    /** Cumulative distance from the start of [path] to each vertex. */
    fun cumulativeDistances(path: List<LatLng>): DoubleArray {
        val out = DoubleArray(path.size)
        for (i in 1 until path.size) out[i] = out[i - 1] + distance(path[i - 1], path[i])
        return out
    }

    fun bounds(points: List<LatLng>): Pair<LatLng, LatLng>? {
        if (points.isEmpty()) return null
        var minLat = 90.0; var maxLat = -90.0; var minLng = 180.0; var maxLng = -180.0
        for (p in points) {
            if (p.latitude < minLat) minLat = p.latitude
            if (p.latitude > maxLat) maxLat = p.latitude
            if (p.longitude < minLng) minLng = p.longitude
            if (p.longitude > maxLng) maxLng = p.longitude
        }
        return LatLng(minLat, minLng) to LatLng(maxLat, maxLng)
    }

    fun approxEqual(a: LatLng, b: LatLng, epsilon: Double = 1e-6) =
        abs(a.latitude - b.latitude) < epsilon && abs(a.longitude - b.longitude) < epsilon
}
