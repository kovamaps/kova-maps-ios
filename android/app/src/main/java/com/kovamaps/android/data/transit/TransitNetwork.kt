package com.kovamaps.android.data.transit

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.Transient
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.tan

/**
 * A stop from the `transit_stops` table: every agency outside New York, whose own system ships
 * inside the app. See docs/TRANSIT.md for the contract shared with iOS and web.
 */
@Serializable
data class TransitStop(
    val agency: String,
    @SerialName("agency_name") val agencyName: String = "",
    @SerialName("stop_id") val stopId: String,
    val name: String = "",
    val latitude: Double,
    val longitude: Double,
    /** rail, metro, tram, ferry or bus: the heaviest kind of service calling here. */
    val mode: String = "bus",
    /** Short names of the routes calling here, shortest first. */
    val routes: List<String> = emptyList(),
) {
    /** `id` and `updated_at` change on every import; this pair is the row's lasting identity. */
    val key: String get() = "$agency:$stopId"
    val coordinate: LatLng get() = LatLng(latitude, longitude)
    val isBus: Boolean get() = mode == "bus"
    /** False for a row whose position is not a place on Earth; such a row is never drawn or kept. */
    val hasUsablePosition: Boolean get() = TransitNetwork.isUsable(latitude, longitude)
}

/** A rail line from `transit_lines` (trains, metros, streetcars, people movers, ferries). */
@Serializable
data class TransitLine(
    val agency: String,
    @SerialName("line_id") val lineId: String,
    val name: String = "",
    /** "RRGGBB" as the agency publishes it, or null. */
    val color: String? = null,
    val mode: String = "rail",
    /**
     * `[[longitude, latitude], ...]`, each point kept as it came: a point that is not a pair of
     * numbers (a null, a word, a bare number) must cost the line that one point, not every
     * other. Read as numbers, one malformed point failed the whole row and the line vanished.
     */
    val path: List<JsonElement> = emptyList(),
) {
    val key: String get() = "$agency:$lineId"

    /**
     * The path as the stretches that can be drawn, built once. Anything that is not a list
     * starting with two numbers is not a point, and neither is one that is not a place on Earth (a latitude of
     * 2,854, the two numbers swapped the wrong way for the western hemisphere): drawn, it would
     * send the line off across the map. The line is cut there, never closed up: the points
     * either side of a bad one were not neighbours, and joining them would draw track where
     * there is none. A stretch needs two points, so a good point alone between two bad ones is
     * not drawn at all.
     */
    @Transient
    val runs: List<List<LatLng>> = buildList {
        var run = ArrayList<LatLng>()
        fun close() {
            if (run.size >= 2) add(run)
            run = ArrayList()
        }
        for (element in path) {
            val pair = element as? JsonArray
            val longitude = pair?.getOrNull(0).number()
            val latitude = pair?.getOrNull(1).number()
            if (longitude != null && latitude != null && TransitNetwork.isUsable(latitude, longitude)) run.add(LatLng(latitude, longitude)) else close()
        }
        close()
    }
}

/** A JSON number as a Double; null for a string (even one of digits), a null, a list or an object. */
private fun JsonElement?.number(): Double? =
    (this as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull

/** Where a feature is backed by data that only exists for one area. */
object TransitRegion {
    /** Rough box covering the five boroughs. Inside it the Supabase network is never asked for. */
    fun isWithinNYC(c: LatLng): Boolean =
        c.latitude in 40.47..40.93 && c.longitude in -74.28..-73.68

    /**
     * The wider box in which the bundled subway lines draw, so they do not vanish while the
     * middle of the map sits over New Jersey or Nassau with the city still on screen.
     */
    fun drawsSubwayLines(c: LatLng): Boolean =
        c.latitude in 40.4..41.1 && c.longitude in -74.35..-73.6
}

/**
 * How the map asks for transit: in fixed squares, so panning around a city reuses what is
 * loaded and the same square is never asked for twice.
 */
object TransitNetwork {
    /** A square of the world, [size] degrees a side. */
    data class Cell(val row: Int, val column: Int, val size: Double) {
        val south: Double get() = edge(row)
        val west: Double get() = edge(column)
        val north: Double get() = edge(row + 1)
        val east: Double get() = edge(column + 1)

        // Rounded to a millionth of a degree so 1426 x 0.02 asks for 28.52, not
        // 28.520000000000003, and one square's north is exactly the next one's south.
        private fun edge(index: Int): Double = Math.round(index * size * 1e6) / 1e6

        /** A name safe for a file, unique per square and size. */
        val fileKey: String get() = "${size}_${row}_$column"

        companion object {
            fun of(c: LatLng, size: Double) =
                Cell(floor(c.latitude / size).toInt(), floor(c.longitude / size).toInt(), size)

            /**
             * Every square any part of which lies within [radius] metres of [c]: the one [c] is in
             * first, then the rest nearest first, [limit] at most. What is drawn reaches [radius]
             * from the middle of the map, so a stop just across a square's edge is wanted as much
             * as one on this side of it.
             */
            fun covering(c: LatLng, radius: Double, size: Double, limit: Int): List<Cell> {
                val centre = of(c, size)
                val latitude = radius / METRES_PER_DEGREE
                val longitude = latitude / cos(Math.toRadians(min(abs(c.latitude), 85.0)))
                val rows = floor((c.latitude - latitude) / size).toInt()..floor((c.latitude + latitude) / size).toInt()
                val columns = floor((c.longitude - longitude) / size).toInt()..floor((c.longitude + longitude) / size).toInt()
                return rows.flatMap { row -> columns.map { column -> Cell(row, column, size) } }
                    .map { it to if (it == centre) -1.0 else it.distance(c) }
                    .filter { it.second <= radius }
                    .sortedBy { it.second }
                    .take(limit.coerceAtLeast(1))
                    .map { it.first }
            }
        }

        /** Metres from [point] to the nearest part of this square; 0 inside it. */
        fun distance(point: LatLng): Double =
            Geo.distance(point, LatLng(point.latitude.coerceIn(south, north), point.longitude.coerceIn(west, east)))
    }

    /** A degree of latitude, in metres. */
    private const val METRES_PER_DEGREE = 111_320.0

    /** Stations and lines: a degree a side, one request covers a metro area. */
    const val RAIL_CELL_SIZE = 1.0
    /** Bus stops: about two kilometres a side, a few hundred stops at most. */
    const val BUS_CELL_SIZE = 0.02
    /** Bus stops only mean something at street zoom, as with New York's. */
    const val BUS_STOP_MAX_CAMERA_DISTANCE = 1_800.0
    /** Bus stops are named only at the closer of the two bus zooms. */
    const val BUS_STOP_NAME_MAX_CAMERA_DISTANCE = 850.0
    /** Stations show from across a city; lines from across a region. */
    const val STATION_MAX_CAMERA_DISTANCE = 60_000.0
    const val STATION_NAME_MAX_CAMERA_DISTANCE = 30_000.0
    const val LINE_MAX_CAMERA_DISTANCE = 250_000.0
    /** Rows per request. A reply this long may not be everything, so the next page is asked for. */
    const val STOPS_LIMIT = 1000
    const val LINES_LIMIT = 200
    /** Pages read for one square before giving up on having all of it. */
    const val MAX_PAGES = 5
    const val MAX_STATIONS_DRAWN = 24

    /** New York's bundled network: lines, their roundels, stations (bus stops share the 1.8 km rule). */
    const val SUBWAY_LINE_MAX_CAMERA_DISTANCE = 45_000.0
    const val SUBWAY_BULLET_MAX_CAMERA_DISTANCE = 22_000.0
    const val SUBWAY_STATION_MAX_CAMERA_DISTANCE = 9_000.0
    const val MAX_SUBWAY_BULLETS_DRAWN = 40
    const val MAX_SUBWAY_STATIONS_DRAWN = 18

    /** 14 bus stops while they are bare icons, 20 once close enough to be named. */
    fun busStopLimit(cameraDistance: Double): Int =
        if (cameraDistance < BUS_STOP_NAME_MAX_CAMERA_DISTANCE) 20 else 14

    /** How far from the middle of the map a regional station is drawn. */
    fun stationRadius(cameraDistance: Double): Double = max(1_500.0, cameraDistance * 0.8)

    /** How far from the middle of the map a bus stop is drawn. */
    fun busStopRadius(cameraDistance: Double): Double = max(450.0, cameraDistance * 0.7)

    /**
     * PostgREST query for the stops inside a cell. Ordered by the row's lasting identity, so a
     * second page continues where the first stopped and the same rows come back every time. Rail cells ask for everything but buses. */
    fun stopsQuery(cell: Cell, buses: Boolean): List<Pair<String, String>> = listOf(
        "select" to "agency,agency_name,stop_id,name,latitude,longitude,mode,routes",
        "mode" to if (buses) "eq.bus" else "neq.bus",
        "latitude" to "gte.${cell.south}",
        "latitude" to "lt.${cell.north}",
        "longitude" to "gte.${cell.west}",
        "longitude" to "lt.${cell.east}",
        "order" to "agency.asc,stop_id.asc",
        "limit" to STOPS_LIMIT.toString(),
    )

    /** Every line whose box overlaps the cell: two boxes overlap when each starts before the other ends. */
    fun linesQuery(cell: Cell): List<Pair<String, String>> = listOf(
        "select" to "agency,line_id,name,color,mode,path",
        "south" to "lte.${cell.north}",
        "north" to "gte.${cell.south}",
        "west" to "lte.${cell.east}",
        "east" to "gte.${cell.west}",
        "order" to "agency.asc,line_id.asc",
        "limit" to LINES_LIMIT.toString(),
    )

    /**
     * The nearest few to the middle of the map, closest first, so a dense downtown doesn't put
     * hundreds of labels on screen. Ties keep their incoming order, so the result is stable.
     */
    fun <T> nearest(items: Collection<T>, center: LatLng, radius: Double, limit: Int, coordinate: (T) -> LatLng): List<T> =
        items.asSequence()
            .map { it to Geo.distance(center, coordinate(it)) }
            .filter { it.second <= radius }
            .sortedBy { it.second }
            .take(limit)
            .map { it.first }
            .toList()

    /**
     * Google Maps zoom to the camera distance in metres that every iOS threshold is written in.
     *
     * iOS (`MapboxCameraBridge.distance`) treats the camera as framing the map's height through a
     * 45-degree field of view over a 512-point Mercator world:
     * `distance = worldMetres(lat) * viewHeight / (512 * 2^mapboxZoom * 2 * tan(22.5deg))`.
     * Google's zoom 0 is a 256-dp world, one level more than Mapbox's for the same picture, so
     * `mapboxZoom = googleZoom - 1` and the 512 becomes 256. [viewHeightDp] is the map's height
     * in dp, the counterpart of iOS points. Tilt is ignored, as it is on iOS.
     *
     * On an 800-dp-tall map over New York that puts 45 km at zoom 11.3, 22 km at 12.3, 9 km at
     * 13.6, 1.8 km at 16.0 and 850 m at 17.0.
     */
    fun cameraDistance(zoom: Double, latitude: Double, viewHeightDp: Double): Double {
        val world = 40_075_016.686 * cos(Math.toRadians(min(abs(latitude), 85.0)))
        return world * viewHeightDp.coerceAtLeast(1.0) / (256.0 * 2.0.pow(zoom) * 2 * tan(Math.PI / 8))
    }

    /**
     * Lines thicken as you zoom in: thin enough at city zoom that 29 overlapping trunks don't
     * turn into a solid mass, thick enough at street zoom to be the dominant thing on screen.
     */
    fun lineWidthDp(cameraDistance: Double): Float = when {
        cameraDistance < 3_000 -> 5.5f
        cameraDistance < 9_000 -> 4.5f
        cameraDistance < 22_000 -> 3.5f
        else -> 2.5f
    }

    /** A real position: both numbers finite, latitude within ±90 and longitude within ±180. */
    fun isUsable(latitude: Double, longitude: Double): Boolean =
        latitude.isFinite() && longitude.isFinite() && latitude in -90.0..90.0 && longitude in -180.0..180.0

    private val json = Json { ignoreUnknownKeys = true; coerceInputValues = true; isLenient = true }

    /**
     * A reply that had rows, none of which could be used. It is not "nothing here": the square
     * would be kept for a week as empty when really the reply was broken (a renamed column, a
     * half-written import). Thrown so it is handled as a failed request and never cached.
     */
    class UnusableReply(rows: Int) : Exception("None of the $rows rows in the reply could be read")

    /**
     * Rows as PostgREST sends them. A reply that is not a list throws (so it is never cached),
     * and so does one with rows but not a single usable one ([UnusableReply]); `[]` is a real
     * answer and gives an empty list. A single malformed row is skipped rather than costing the
     * whole square, and a row whose position is not on Earth ([isUsable]) is malformed like any
     * other. Rows repeating a unique pair keep the first.
     */
    fun parseStops(text: String): List<TransitStop> = stopsPage(text).rows

    /**
     * One reply: the rows that could be used, and every element it held. The count of elements,
     * not of usable rows, is what says whether the reply was cut off at the limit.
     */
    class Page<R>(val rows: List<R>, val elements: List<JsonElement>)

    /** [parseStops], keeping the reply's elements. */
    fun stopsPage(text: String): Page<TransitStop> {
        val rows = json.parseToJsonElement(text) as JsonArray
        val stops = rows.mapNotNull { runCatching { json.decodeFromJsonElement<TransitStop>(it) }.getOrNull() }
            .filter { it.hasUsablePosition }
        if (stops.isEmpty() && rows.isNotEmpty()) throw UnusableReply(rows.size)
        return Page(stops.distinctBy { it.key }, rows)
    }

    /** As [parseStops]; a line without two usable points in a row cannot be drawn and counts as unusable. */
    fun parseLines(text: String): List<TransitLine> = linesPage(text).rows

    /** [parseLines], keeping the reply's elements. */
    fun linesPage(text: String): Page<TransitLine> {
        val rows = json.parseToJsonElement(text) as JsonArray
        val lines = rows.mapNotNull { runCatching { json.decodeFromJsonElement<TransitLine>(it) }.getOrNull() }
            .filter { it.runs.isNotEmpty() }
        if (lines.isEmpty() && rows.isNotEmpty()) throw UnusableReply(rows.size)
        return Page(lines.distinctBy { it.key }, rows)
    }
}

/** Colours as opaque 0xAARRGGBB ints, so this layer stays free of Compose and testable on the JVM. */
object TransitColors {
    const val GRAY = 0xFF8E8E93.toInt()
    const val BUS_BLUE = 0xFF0A84FF.toInt()
    const val STATION_INDIGO = 0xFF5E5CE6.toInt()

    /** "RRGGBB" (with or without #) to a colour; anything else is null. */
    fun parse(hex: String?): Int? {
        val digits = hex?.trim()?.removePrefix("#") ?: return null
        if (digits.length != 6) return null
        return digits.toIntOrNull(16)?.let { it or 0xFF000000.toInt() }
    }

    /** For lines whose agency publishes no colour. The system colours iOS uses, in their dark-mode values. */
    fun forMode(mode: String): Int = when (mode) {
        "ferry" -> 0xFF32ADE6.toInt()
        "tram" -> 0xFFFF9500.toInt()
        "metro" -> 0xFFAF52DE.toInt()
        else -> STATION_INDIGO
    }

    /** The agency's colour, else a colour by mode. */
    fun line(color: String?, mode: String): Int = parse(color) ?: forMode(mode)

    /** 0 (black) to 1 (white), the WCAG relative luminance. */
    fun luminance(argb: Int): Double {
        fun channel(v: Int): Double {
            val c = v / 255.0
            return if (c <= 0.03928) c / 12.92 else ((c + 0.055) / 1.055).pow(2.4)
        }
        return 0.2126 * channel(argb shr 16 and 0xFF) + 0.7152 * channel(argb shr 8 and 0xFF) + 0.0722 * channel(argb and 0xFF)
    }

    /**
     * A line colour that can be seen on the map it is drawn over. Agencies publish black and
     * navy lines (Staten Island's is 08179C), which disappear into the dark map, and the odd
     * white one, which disappears into the light map; those are pulled toward the other end.
     * Every other colour is returned untouched.
     */
    fun legible(argb: Int, darkMap: Boolean): Int {
        val l = luminance(argb)
        return when {
            darkMap && l < 0.10 -> blend(argb, 0xFFFFFFFF.toInt(), 0.45)
            !darkMap && l > 0.80 -> blend(argb, 0xFF000000.toInt(), 0.35)
            else -> argb
        }
    }

    /** Black letters on the light badges (the Broadway line's yellow), white on the rest. */
    fun usesDarkText(argb: Int): Boolean = luminance(argb) > 0.5

    private fun blend(from: Int, to: Int, t: Double): Int {
        fun mix(shift: Int): Int {
            val a = from shr shift and 0xFF
            val b = to shr shift and 0xFF
            return Math.round(a + (b - a) * t).toInt() shl shift
        }
        return 0xFF000000.toInt() or mix(16) or mix(8) or mix(0)
    }
}
