package com.kovamaps.android.data.transit

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.hypot
import kotlin.math.max

/**
 * A bucketed spatial index over a fixed set of coordinates, for "what's near the camera".
 *
 * The overlays are asked on every camera change, and filtering all 11,000 bus stops each time
 * is dropped-frame territory. Items are bucketed into cells once, so a query only measures the
 * handful near the cells its radius touches. Degree-sized cells: this only indexes New York, so
 * the longitude distortion just makes them slightly rectangular.
 */
class GeoGrid<T>(items: List<T>, private val cellSize: Double = 0.01, private val coordinate: (T) -> LatLng) {
    private val cells = HashMap<Long, MutableList<T>>()

    init {
        for (item in items) {
            val c = coordinate(item)
            cells.getOrPut(key(cellX(c), cellY(c))) { ArrayList() }.add(item)
        }
    }

    private fun cellX(c: LatLng) = floor(c.longitude / cellSize).toInt()
    private fun cellY(c: LatLng) = floor(c.latitude / cellSize).toInt()
    private fun key(x: Int, y: Int): Long = (x.toLong() shl 32) or (y.toLong() and 0xFFFFFFFFL)

    /** Every item within [radiusMeters] of [center], unsorted. */
    fun within(radiusMeters: Double, center: LatLng): List<T> {
        val reach = ceil(radiusMeters / 111_000 / cellSize).toInt() + 1
        val x0 = cellX(center)
        val y0 = cellY(center)
        val out = ArrayList<T>()
        for (dx in -reach..reach) for (dy in -reach..reach) {
            val bucket = cells[key(x0 + dx, y0 + dy)] ?: continue
            for (item in bucket) if (Geo.distance(center, coordinate(item)) <= radiusMeters) out.add(item)
        }
        return out
    }
}

/** One subway service's track, in its official colour. */
data class SubwayLine(
    val id: String,
    val color: Int,
    /** The true centreline. */
    val coordinates: List<LatLng>,
    /** Nudged sideways for display, so services sharing a trunk draw side by side. */
    val drawn: List<LatLng>,
)

/** A subway station, one per complex, carrying every service that calls there. */
data class SubwayStation(
    val id: String,
    val name: String,
    val coordinate: LatLng,
    /** In the MTA's own published reading order. */
    val lines: List<String>,
)

data class MtaBusStop(val id: String, val name: String, val coordinate: LatLng, val routes: List<String>)

/** A place on the map where one or more lines announce themselves with their roundels. */
data class BulletCluster(val id: String, val coordinate: LatLng, val lines: List<String>)

/** Lines, roundels and stations: 275 KB of JSON between them, loaded together. */
class MtaRail(val lines: List<SubwayLine>, val stations: List<SubwayStation>, val bullets: List<BulletCluster>) {
    val stationIndex = GeoGrid(stations) { it.coordinate }
    val bulletIndex = GeoGrid(bullets) { it.coordinate }
    private val colors = lines.associate { it.id to it.color }
    /** The lines as drawn: one object each for the life of the app, so the map never rebuilds them. */
    val polylines: List<TransitPolyline> = lines.map { TransitPolyline("subway:${it.id}", it.color, listOf(it.drawn)) }

    /** The MTA's published colour for a service, or null for anything that isn't one of these lines. */
    fun officialColor(line: String): Int? = colors[line.uppercase()]
}

/** Every bus stop in the five boroughs: 1.5 MB of JSON, loaded only once the map reaches street zoom there. */
class MtaBuses(val stops: List<MtaBusStop>) {
    val index = GeoGrid(stops) { it.coordinate }
}

/**
 * New York's network from the MTA's own GTFS, in the same three files the iOS app bundles
 * (`MTASubwayLines.json`, `MTASubwayStops.json`, `MTABusStops.json`).
 */
object MtaTransit {
    @Serializable
    private data class RawLine(val color: String = "", val points: List<List<Double>> = emptyList())

    @Serializable
    private data class RawStop(val id: String, val name: String = "", val lat: Double, val lon: Double, val min: Int = 0)

    @Serializable
    private data class RawPattern(val headsign: String = "", val stops: List<RawStop> = emptyList())

    private val json = Json { ignoreUnknownKeys = true; coerceInputValues = true }

    /** Only these draw on the subway overlay; everything else in the stop files is a bus. */
    val SUBWAY_ROUTES: Set<String> = setOf(
        "1", "2", "3", "4", "5", "6", "6X", "7", "7X", "A", "B", "C", "D", "E", "F", "FS", "FX",
        "G", "GS", "H", "J", "L", "M", "N", "Q", "R", "SI", "W", "Z",
    )

    /** Numbered lines first, then the lettered trunks as the MTA prints them: "A C", "B D". */
    private val READING_ORDER = listOf(
        "1", "2", "3", "4", "5", "6", "6X", "7", "7X", "A", "C", "E", "B", "D", "F",
        "FX", "M", "G", "J", "Z", "L", "N", "Q", "R", "W", "S", "FS", "GS", "H", "SI",
    )

    fun rank(line: String): Int = READING_ORDER.indexOf(line).let { if (it < 0) READING_ORDER.size else it }

    /**
     * What a roundel says. Express variants share their local's bullet ("6X" is a 6 in a
     * diamond on the platform), so the X is dropped, as the iOS station labels do.
     */
    fun bulletLabel(line: String): String = line.replace("X", "")

    /** Two platforms this close under one name are one station to a rider. */
    private const val COMPLEX_RADIUS = 250.0
    /** Roughly a mile between roundels, and how close two must be to stack into one marker. */
    private const val BULLET_SPACING = 1_600.0
    private const val BULLET_CLUSTER_RADIUS = 220.0

    fun parseRail(linesJson: String, stopsJson: String): MtaRail {
        val lines = parseLines(linesJson)
        return MtaRail(lines, parseStations(stopsJson), bulletClusters(lines))
    }

    /** `{"A": {"color": "0062CF", "points": [[lat, lon], ...]}}` (latitude first, unlike Supabase). */
    fun parseLines(text: String): List<SubwayLine> =
        json.decodeFromString<Map<String, RawLine>>(text).map { (id, raw) ->
            val coordinates = raw.points.mapNotNull { if (it.size == 2) LatLng(it[0], it[1]) else null }
            SubwayLine(id, TransitColors.parse(raw.color) ?: TransitColors.GRAY, coordinates, offset(coordinates, displayOffsetMeters(id)))
        }.sortedBy { it.id }

    /**
     * Every subway station, deduplicated across the lines that serve it.
     *
     * GTFS gives a station the same stop id on every route of a trunk, but the id is per trunk,
     * not per complex: A and C share "A12" at 145 St while B and D sit on "D13" a few metres
     * away. Same name and within 250 m is one marker carrying every service; the other "145 St"
     * stops, blocks away on the 1 and the 3, stay separate.
     */
    fun parseStations(stopsJson: String): List<SubwayStation> {
        class Entry(val stop: RawStop) { val lines = HashSet<String>() }
        val byStop = HashMap<String, Entry>()
        for ((route, directions) in patterns(stopsJson).toSortedMap()) {
            if (route !in SUBWAY_ROUTES) continue
            for ((_, pattern) in directions.toSortedMap()) for (stop in pattern.stops) {
                byStop.getOrPut(stop.id) { Entry(stop) }.lines.add(route)
            }
        }
        class Merged(val id: String, val name: String, val coordinate: LatLng) { val lines = HashSet<String>() }
        val merged = ArrayList<Merged>()
        for (entry in byStop.values.sortedBy { it.stop.id }) {
            val point = LatLng(entry.stop.lat, entry.stop.lon)
            val same = merged.firstOrNull { it.name == entry.stop.name && Geo.distance(it.coordinate, point) < COMPLEX_RADIUS }
                ?: Merged(entry.stop.id, entry.stop.name, point).also { merged.add(it) }
            same.lines.addAll(entry.lines)
        }
        return merged.map { m -> SubwayStation(m.id, m.name, m.coordinate, m.lines.sortedWith(compareBy({ rank(it) }, { it }))) }
    }

    /** Bus stop ids are already one per physical stop, so this only unions routes onto an id. */
    fun parseBusStops(busJson: String): List<MtaBusStop> {
        class Entry(val stop: RawStop) { val routes = HashSet<String>() }
        val byStop = HashMap<String, Entry>()
        for ((route, directions) in patterns(busJson).toSortedMap()) {
            if (route in SUBWAY_ROUTES) continue
            for ((_, pattern) in directions.toSortedMap()) for (stop in pattern.stops) {
                byStop.getOrPut(stop.id) { Entry(stop) }.routes.add(route)
            }
        }
        return byStop.values.sortedBy { it.stop.id }.map {
            MtaBusStop(it.stop.id, busStopDisplayName(it.stop.name), LatLng(it.stop.lat, it.stop.lon), it.routes.sorted())
        }
    }

    private fun patterns(text: String): Map<String, Map<String, RawPattern>> = json.decodeFromString(text)

    /**
     * The file publishes "SEAVIEW AV/PENNSYLVANIA AV": all caps, cross streets joined by a
     * slash. Title-cased with an ampersand it reads "Seaview Av & Pennsylvania Av". A letter
     * straight after a digit stays small, so "43RD ST" is "43rd St" and not "43Rd St".
     */
    fun busStopDisplayName(raw: String): String {
        val out = StringBuilder(raw.length + 4)
        var previous = ' '
        for (ch in raw.replace("/", " & ")) {
            out.append(if (previous.isLetterOrDigit() || previous == '\'') ch.lowercaseChar() else ch.uppercaseChar())
            previous = ch
        }
        return out.toString().replace(Regex("\\s+"), " ").trim()
    }

    /**
     * How far to shift each trunk's drawn line off the shared centreline. Services on the same
     * tracks have the same shape, so drawn straight only the last one painted is visible:
     * Eighth Avenue was a single blue line with the B and D hidden underneath.
     */
    fun displayOffsetMeters(service: String): Double = when (service) {
        "A", "C", "E" -> -2.4
        "B", "D", "F", "FX", "M" -> 2.4
        "1", "2", "3" -> -2.4
        "4", "5", "6", "6X" -> 0.0
        "7", "7X" -> 2.4
        "N", "Q", "R", "W" -> 2.4
        else -> 0.0
    }

    /** Shifts a path perpendicular to its own direction of travel, so the nudge follows every curve. */
    fun offset(coordinates: List<LatLng>, meters: Double): List<LatLng> {
        if (coordinates.size < 2 || meters == 0.0) return coordinates
        return coordinates.indices.map { i ->
            val before = coordinates[max(0, i - 1)]
            val after = coordinates[minOf(coordinates.size - 1, i + 1)]
            val here = coordinates[i]
            val lonScale = max(cos(Math.toRadians(here.latitude)), 0.2)
            val east = (after.longitude - before.longitude) * 111_320 * lonScale
            val north = (after.latitude - before.latitude) * 111_320
            val length = hypot(east, north)
            if (length <= 0) here
            else LatLng(
                here.latitude + (east / length * meters) / 111_320,
                here.longitude + (-north / length * meters) / (111_320 * lonScale),
            )
        }
    }

    /**
     * A roundel every mile along each line (the first half a mile in, so it isn't stranded at
     * the terminal), stacked where services share a corridor: the "A C B D" column over Eighth
     * Avenue rather than four badges scattered down four overlapping lines.
     */
    fun bulletClusters(lines: List<SubwayLine>): List<BulletCluster> {
        class Candidate(val point: LatLng, val line: String)
        val candidates = ArrayList<Candidate>()
        for (line in lines) {
            val points = line.coordinates
            if (points.size <= 2) continue
            var travelled = 0.0
            var nextMark = BULLET_SPACING / 2
            for (i in 1 until points.size) {
                travelled += Geo.distance(points[i - 1], points[i])
                if (travelled >= nextMark) {
                    candidates.add(Candidate(points[i], line.id))
                    nextMark += BULLET_SPACING
                }
            }
        }
        val clusters = ArrayList<BulletCluster>()
        val claimed = BooleanArray(candidates.size)
        for (i in candidates.indices) {
            if (claimed[i]) continue
            claimed[i] = true
            val here = candidates[i]
            val members = linkedSetOf(here.line)
            for (j in candidates.indices) {
                if (claimed[j] || Geo.distance(here.point, candidates[j].point) >= BULLET_CLUSTER_RADIUS) continue
                claimed[j] = true
                members.add(candidates[j].line)
            }
            clusters.add(
                BulletCluster(
                    id = "${here.point.latitude},${here.point.longitude}",
                    coordinate = here.point,
                    lines = members.sortedWith(compareBy({ rank(it) }, { it })),
                ),
            )
        }
        return clusters
    }
}
