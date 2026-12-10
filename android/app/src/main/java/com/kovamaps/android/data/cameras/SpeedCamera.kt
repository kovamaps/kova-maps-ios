package com.kovamaps.android.data.cameras

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import kotlinx.serialization.Serializable
import java.util.Locale
import kotlin.math.abs
import kotlin.math.asin
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * One enforcement device on the road, plus the patch of road it can actually see.
 *
 * The position and kind come from real data (OpenStreetMap, city and state camera lists, NYC DOT). The coverage ([beamAngle],
 * [rangeMeters]) is not something any public dataset records, so it is the kind's typical
 * coverage. Where the direction the camera faces isn't known either, [beamAngle] is a full 360°:
 * a disc round the pole instead of a cone pointing a way nobody said it points.
 */
@Serializable
data class SpeedCamera(
    /** Stable between fetches: the map keeps a marker by it, and a warning is spoken once per id. */
    val id: String,
    val coordinate: LatLng,
    /** Where the camera points, clockwise from true north. Meaningless when [isOmnidirectional]. */
    val headingDegrees: Double,
    /** Total spread of the beam, in degrees. 360 means the direction isn't known. */
    val beamAngle: Double,
    val rangeMeters: Double,
    val type: CameraType,
    /** The limit the camera enforces, where the data says so. Never set on a toll. */
    val maxSpeedKph: Int? = null,
    /** What the source calls it: "Verrazzano-Narrows Bridge", "QBB @ Crescent St". */
    val name: String? = null,
    /** A live still from a traffic camera, refreshed by the source every few seconds. */
    val liveImageUrl: String? = null,
) {
    val isOmnidirectional: Boolean get() = beamAngle >= 360

    /** The enforced limit as a bare number in the rider's units: what the marker shows under its tile. */
    fun limitNumber(usesMiles: Boolean): String? = maxSpeedKph?.let { if (usesMiles) "${(it * 0.621371).roundToInt()}" else "$it" }

    /** "25 mph" / "40 km/h", when the limit is known. */
    fun formattedLimit(usesMiles: Boolean): String? = limitNumber(usesMiles)?.let { if (usesMiles) "$it mph" else "$it km/h" }

    /** What a screen reader says for the marker. */
    fun description(usesMiles: Boolean): String = listOfNotNull(type.title, name, formattedLimit(usesMiles)).joinToString(", ")

    companion object {
        /** Node and way ids are separate number spaces in OSM; [index] separates the cones of a node tagged with more than one direction. */
        fun osmNodeId(node: Long, index: Int = 0) = "osm:n$node:$index"
        fun osmWayId(way: Long) = "osm:w$way"
        /** A row of Kova's own camera table (an agency's list), by the table's id. */
        fun officialId(row: String) = "kova:$row"
    }
}

@Serializable
enum class CameraType(val title: String, val defaultBeamAngle: Double, val defaultRangeMeters: Double) {
    RED_LIGHT("Red-Light Camera", 60.0, 60.0),
    /** Section control: one camera at each end, timing the car between them. */
    AVERAGE_SPEED("Average Speed", 40.0, 90.0),
    FIXED_RADAR("Fixed Radar", 40.0, 100.0),
    /** A cashless gantry: cameras and tag readers over the lanes that bill the plate. OSM `highway=toll_gantry`, or `enforcement=toll`. */
    TOLL_GANTRY("Toll Camera", 360.0, 60.0),
    /** A staffed or machine toll plaza across the road. OSM `barrier=toll_booth`. */
    TOLL_BOOTH("Toll Plaza", 360.0, 80.0),
    /** A traffic-watch camera (a DOT webcam). It sees the road and fines nobody: drawn with its live picture, never alerted on. */
    TRAFFIC_CAMERA("Traffic Camera", 360.0, 40.0),
    /** Fines a car driving in a bus lane. Only from an agency's own list (`bus_lane`); OpenStreetMap has no tag for it. */
    BUS_LANE("Bus Lane Camera", 60.0, 60.0),
    /** Fines a car that rolls through a stop sign. Only from an agency's own list (`stop_sign`). */
    STOP_SIGN("Stop Sign Camera", 60.0, 40.0);

    /** A warning about a webcam would teach drivers to tune the warnings out. */
    val alertsDriver: Boolean get() = this != TRAFFIC_CAMERA

    /** A toll bills the plate whatever the speed: no limit to hold, no "over the limit" to say. */
    val isToll: Boolean get() = this == TOLL_GANTRY || this == TOLL_BOOTH

    /** Whether a speed limit means anything to this camera. A bus-lane or stop-sign camera fines something else. */
    val enforcesSpeed: Boolean get() = this == FIXED_RADAR || this == AVERAGE_SPEED || this == RED_LIGHT

    /** What to do inside the zone, under the warning's title. Null for a toll, which has its own line. */
    val zoneAdvice: String?
        get() = when (this) {
            BUS_LANE -> "Keep out of the bus lane"
            STOP_SIGN -> "Come to a full stop"
            TOLL_GANTRY, TOLL_BOOTH -> null
            else -> "Hold your speed"
        }
}

/** The spherical geometry behind the coverage zones, on top of [Geo]. */
object RadarGeometry {
    private const val EARTH_RADIUS = 6_371_008.8

    /** The point [distanceMeters] from [origin] along a bearing clockwise from true north. */
    fun destination(origin: LatLng, bearingDegrees: Double, distanceMeters: Double): LatLng {
        val angular = distanceMeters / EARTH_RADIUS
        val bearing = Math.toRadians(bearingDegrees)
        val lat1 = Math.toRadians(origin.latitude)
        val lon1 = Math.toRadians(origin.longitude)
        val lat2 = asin(sin(lat1) * cos(angular) + cos(lat1) * sin(angular) * cos(bearing))
        val lon2 = lon1 + atan2(sin(bearing) * sin(angular) * cos(lat1), cos(angular) - sin(lat1) * sin(lat2))
        var lon = (Math.toDegrees(lon2) + 180) % 360
        if (lon < 0) lon += 360
        return LatLng(Math.toDegrees(lat2), lon - 180)
    }

    fun normalizedBearing(degrees: Double): Double = (degrees % 360).let { if (it < 0) it + 360 else it }

    /** Whether [point] sits inside a camera's coverage. */
    fun isInside(point: LatLng, camera: SpeedCamera): Boolean {
        if (Geo.distance(camera.coordinate, point) > camera.rangeMeters) return false
        if (camera.isOmnidirectional) return true
        return abs(Geo.headingDelta(camera.headingDegrees, Geo.bearing(camera.coordinate, point))) <= camera.beamAngle / 2
    }
}

/** The camera the driver needs to know about right now, and how urgently. */
data class SpeedCameraAlert(
    val camera: SpeedCamera,
    val level: Level,
    /** Metres until the car enters the coverage; zero once it is inside. */
    val distanceMeters: Double,
    /** Only true when the camera's limit is known and the car is over it. */
    val isOverLimit: Boolean,
) {
    enum class Level { APPROACHING, IN_ZONE }

    /**
     * What the warning calls the camera. Every toll is a "Toll Camera", plaza or gantry: the
     * driver is billed the same way, and the marker is where the two are told apart.
     */
    val kindName: String get() = if (camera.type.isToll) CameraType.TOLL_GANTRY.title else camera.type.title

    /** "Toll Camera ahead": the warning without its distance. */
    val headline: String get() = "$kindName ahead"

    /** The whole warning on one line, as a toast or a screen reader gives it: "Toll Camera ahead · 500 ft". */
    fun warning(usesMiles: Boolean): String =
        if (level == Level.APPROACHING) "$headline · ${distanceText(distanceMeters, usesMiles)}" else headline

    /**
     * What is said when the camera first comes up: the same warning with its distance, the
     * units in words so no voice reads "ft" as letters. "Toll Camera ahead, 500 feet".
     */
    fun spokenWarning(usesMiles: Boolean): String =
        if (level == Level.APPROACHING) "$headline, ${spokenDistance(distanceMeters, usesMiles)}" else headline

    /** The warning bar's first line. Tolls get their own wording. */
    val title: String
        get() = when {
            level == Level.APPROACHING -> headline
            camera.type.isToll -> "Passing ${kindName.lowercase(Locale.US)}"
            isOverLimit -> "Over the limit in a camera zone"
            else -> "In ${camera.type.title.lowercase(Locale.US)} zone"
        }

    /** The warning bar's second line: the distance on the way in; inside, the toll's name or what to do. */
    fun detail(usesMiles: Boolean): String = when {
        // A toll bills the plate or tag whatever the speed: "hold your speed" means nothing there.
        level == Level.IN_ZONE && camera.type.isToll -> camera.name ?: TOLL_BILLING
        level == Level.IN_ZONE -> camera.type.zoneAdvice ?: "Hold your speed"
        else -> distanceText(distanceMeters, usesMiles)
    }

    /**
     * The car screen's one-glance line: "0.2 mi · 25 mph" on the way in. Inside a toll's zone it
     * is the toll's name or how it bills, the same as the phone's bar: "Now" under a toll says
     * nothing, least of all when the first fix of a trip is already under the gantry.
     */
    fun carSubtitle(usesMiles: Boolean): String {
        val first = when {
            level == Level.APPROACHING -> distanceText(distanceMeters, usesMiles)
            camera.type.isToll -> return camera.name ?: TOLL_BILLING
            else -> "Now"
        }
        return listOfNotNull(first, camera.formattedLimit(usesMiles).takeIf { !camera.type.isToll }).joinToString(" · ")
    }

    companion object {
        const val TOLL_BILLING = "Billed by tag or plate"

        /** [distanceText] for a voice: the same rounding, the unit as a word. */
        fun spokenDistance(metres: Double, usesMiles: Boolean): String {
            val text = distanceText(metres, usesMiles)
            val number = text.substringBefore(' ')
            val one = number == "1" || number == "1.0"
            val unit = when (text.substringAfter(' ')) {
                "ft" -> if (one) "foot" else "feet"
                "mi" -> if (one) "mile" else "miles"
                "m" -> if (one) "meter" else "meters"
                else -> if (one) "kilometer" else "kilometers"
            }
            return "${number.removeSuffix(".0")} $unit"
        }

        /** Feet to the nearest 50 (metres to the nearest 10), then miles or kilometres to one decimal. */
        fun distanceText(metres: Double, usesMiles: Boolean): String {
            if (usesMiles) {
                val feet = metres * 3.28084
                return if (feet < 1_000) "${(feet / 50).roundToInt() * 50} ft" else String.format(Locale.US, "%.1f mi", metres / 1_609.344)
            }
            return if (metres < 1_000) "${(metres / 10).roundToInt() * 10} m" else String.format(Locale.US, "%.1f km", metres / 1_000)
        }
    }
}

/**
 * Decides which camera, if any, deserves the driver's attention.
 *
 * "Approaching" means the car's course runs into the coverage within the lookahead, not just
 * "a camera is near". Near is useless at a junction: the red-light camera on the cross street
 * is 40 m away and will never see the car, and alerting on it teaches drivers to ignore the
 * alert. The course is projected as a straight line, so a camera just round a bend comes up a
 * little later than on a straight road: the late side is the honest side to err on.
 */
object SpeedCameraAlertEvaluator {
    /** One GPS fix, as the judgment needs it. */
    data class Fix(
        val coordinate: LatLng,
        /** Clockwise from true north, or null when the fix has none. */
        val courseDegrees: Double?,
        /** Metres per second; negative or unknown reads as standing still. */
        val speed: Double,
        val timeMs: Long,
    )

    /** About 20 seconds of travel: never so little a crawl gets no warning, never so much a motorway alert fires two junctions early. */
    fun lookaheadMeters(speed: Double): Double = (speed * 20).coerceIn(250.0, 800.0)

    /** Below this the GPS course is noise: at a standstill it swings with every fix. */
    const val MINIMUM_SPEED_FOR_COURSE = 2.0
    const val SAMPLE_SPACING_METERS = 10.0

    fun evaluate(fix: Fix, cameras: List<SpeedCamera>): SpeedCameraAlert? {
        val speed = fix.speed.coerceAtLeast(0.0)
        val course = fix.courseDegrees?.takeIf { speed >= MINIMUM_SPEED_FOR_COURSE }
        val lookahead = lookaheadMeters(speed)
        var best: SpeedCameraAlert? = null
        for (camera in cameras) {
            if (!camera.type.alertsDriver) continue
            // Nothing past the lookahead plus the zone's own reach can be entered in time.
            if (Geo.distance(fix.coordinate, camera.coordinate) > lookahead + camera.rangeMeters) continue
            val candidate = when {
                RadarGeometry.isInside(fix.coordinate, camera) -> alert(camera, SpeedCameraAlert.Level.IN_ZONE, 0.0, speed)
                course != null -> entryDistance(fix.coordinate, course, lookahead, camera)?.let { alert(camera, SpeedCameraAlert.Level.APPROACHING, it, speed) }
                else -> null
            } ?: continue
            val current = best
            if (current == null || candidate.level > current.level ||
                (candidate.level == current.level && candidate.distanceMeters < current.distanceMeters)
            ) best = candidate
        }
        return best
    }

    /** Metres along [course] at which the car first crosses into the coverage, or null if the line misses it within [lookahead]. */
    fun entryDistance(position: LatLng, course: Double, lookahead: Double, camera: SpeedCamera): Double? {
        var travelled = SAMPLE_SPACING_METERS
        while (travelled <= lookahead) {
            if (RadarGeometry.isInside(RadarGeometry.destination(position, course, travelled), camera)) return travelled
            travelled += SAMPLE_SPACING_METERS
        }
        return null
    }

    private fun alert(camera: SpeedCamera, level: SpeedCameraAlert.Level, distance: Double, speed: Double) =
        SpeedCameraAlert(camera, level, distance, isOverLimit = camera.maxSpeedKph?.let { speed * 3.6 > it } ?: false)
}
