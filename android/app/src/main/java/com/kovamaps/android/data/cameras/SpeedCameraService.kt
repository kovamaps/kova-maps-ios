package com.kovamaps.android.data.cameras

import com.kovamaps.android.data.cache.DiskCache
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.net.Overpass
import com.kovamaps.android.data.speed.SpeedLimitService
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.longOrNull
import java.io.File
import java.net.URI
import java.util.UUID
import kotlin.math.abs
import kotlin.math.floor

/**
 * Speed, red-light and toll cameras around the driver, plus traffic webcams, from real sources,
 * never invented.
 *
 * 1. **OpenStreetMap** (Overpass, free and keyless). Cameras are `highway=speed_camera` nodes and
 *    the `device` of a `type=enforcement` relation, which is also where red-light and
 *    average-speed cameras live. OSM records where the pole is and often which way it faces; it
 *    never records beam width or reach, so those are the kind's typical coverage.
 * 2. **Toll points** from OSM too: cashless gantries (`highway=toll_gantry`, or the device of an
 *    `enforcement=toll` relation; a node, or a way across the lanes) and plazas
 *    (`barrier=toll_booth`, a node or a way).
 * 3. **NYC DOT's traffic cameras** (webcams.nyctmc.org, public and keyless), each with a live
 *    still. Drawn on the map, never alerted on.
 * 4. **City and state camera lists** (Washington DC, Arlington, Baltimore, Chicago and more), kept
 *    in Kova's own table and read through its `cameras_in_box` function: the agency's exact
 *    spot, and the direction it enforces where the agency gives one. They join OpenStreetMap's;
 *    where both have the same kind of camera within [OFFICIAL_MATCH_METERS], the agency's stands.
 *
 * Where the sources have nothing, the map shows nothing. One instance for the phone's screen and
 * the car's, so each area is fetched once. Main thread only.
 *
 * @param tollsAllowed Kova Tower's `toll_traffic_cameras` switch. Off: tolls are left out of the
 *   Overpass question, NYC DOT is not asked, and neither kind is published.
 */
class SpeedCameraService(
    private val scope: CoroutineScope,
    private val http: HttpFetcher,
    cacheDir: File,
    private val tollsAllowed: () -> Boolean = { true },
    private val now: () -> Long = System::currentTimeMillis,
    private val parsing: CoroutineDispatcher = Dispatchers.Default,
    /**
     * Cameras come and go on the scale of months: a week-old answer is still a good one, and a
     * two-month-old one beats a blank map in a dead zone.
     * v2: tolls joined the question; an answer from before them would hide every toll for a week.
     */
    private val cache: DiskCache<List<SpeedCamera>> =
        DiskCache(File(cacheDir, CACHE_NAME), ListSerializer(SpeedCamera.serializer()), 7 * DAY_MS, 60 * DAY_MS),
    /** NYC's list changes rarely: a day-old copy is fine and a week-old one beats none. */
    private val trafficCache: DiskCache<List<SpeedCamera>> =
        DiskCache(File(cacheDir, "nyc-traffic-cameras"), ListSerializer(SpeedCamera.serializer()), DAY_MS, 7 * DAY_MS),
    /** Which Overpass servers failed lately: the next area starts with one that did not. */
    private val mirrors: Overpass.MirrorHealth = Overpass.MirrorHealth(now),
    /** Kova's own camera table. Null when the app has no backend: that source has nothing to add. */
    private val official: OfficialCameras? = null,
) : CameraSource {
    /** The Supabase project that holds the agencies' camera lists, and its public key. */
    class OfficialCameras(val projectUrl: String, val anonKey: String) {
        companion object {
            fun of(projectUrl: String?, anonKey: String): OfficialCameras? =
                if (projectUrl.isNullOrBlank() || anonKey.isBlank()) null else OfficialCameras(projectUrl.trimEnd('/'), anonKey)
        }
    }

    private class Area(val key: String, val cameras: List<SpeedCamera>)

    private val _cameras = MutableStateFlow<List<SpeedCamera>>(emptyList())

    /** Everything to draw and judge: the mapped cameras of the last few areas, and the webcams inside them. */
    override val cameras: StateFlow<List<SpeedCamera>> = _cameras.asStateFlow()

    /** The last few areas, newest first: a short list, so driving back and forth doesn't blink markers in and out. */
    private val areas = ArrayList<Area>()
    private var inFlightKey: String? = null
    /** Where the car had got to while a fetch was out: asked for when that fetch is done. */
    private var wanted: LatLng? = null
    /** When an area's fetch last failed. The public servers are often full; asking again on every fix only adds to the queue. */
    private val failedAt = HashMap<String, Long>()
    private var publishedWithTolls = true
    /**
     * Areas held from the agencies' lists alone, because no Overpass server answered: shown, never
     * stored, and asked for again once the wait after a failure is over.
     */
    private val partial = HashSet<String>()
    /**
     * OpenStreetMap's answer for an area whose agency list could not be read. Not stored, since
     * it is not the whole area; kept here so that only the agencies are asked again.
     */
    private val mappedOnly = HashMap<String, List<SpeedCamera>>()
    /** When each [mappedOnly] answer came: one older than [MAPPED_REUSE_MS] is asked for again. */
    private val mappedAt = HashMap<String, Long>()

    private var trafficCameras: List<SpeedCamera> = emptyList()
    private var trafficJob: Job? = null
    private var trafficLoaded = false
    private var trafficFailedAt: Long? = null

    /** Pulls the cameras around [around] unless that area is already held. Cheap to call on every fix. */
    override fun refresh(around: LatLng) {
        val tolls = tollsAllowed()
        // The switch flipped: tolls and webcams leave (or rejoin) the map now, not at the next tile.
        if (tolls != publishedWithTolls) publish()
        if (tolls && isNearNewYorkCity(around)) loadTrafficCamerasIfNeeded()
        val key = areaKey(tileKey(around), tolls)
        if (inFlightKey == key) { wanted = null; return }
        val waiting = failedAt[key]?.let { now() - it in 0L until RETRY_AFTER_MS } == true
        val held = areas.indexOfFirst { it.key == key }
        // An area held whole is the answer. One held from the agencies' lists alone still owes
        // OpenStreetMap's cameras and tolls, and is asked for again when its wait is over.
        if (held >= 0 && (key !in partial || waiting)) {
            wanted = null
            if (held > 0) { areas.add(0, areas.removeAt(held)); publish() }
            return
        }
        if (waiting) { wanted = null; return }
        // A fetch already out is left to finish. Dropped for every new tile, on a motorway with
        // a slow server none would ever finish, and no failure would be noted either: its block
        // of tiles still covers the road just driven, and this tile is asked for when it is done.
        if (inFlightKey != null) { wanted = around; return }
        inFlightKey = key
        scope.launch { load(key, tolls) }
    }

    private suspend fun load(key: String, tolls: Boolean) {
        var finished = false
        try {
            loadArea(key, tolls)
            finished = true
        } finally {
            if (inFlightKey == key) inFlightKey = null
            // Not from a cancelled scope: there is nobody left to fetch for.
            val next = wanted
            wanted = null
            if (finished && next != null) refresh(next)
        }
    }

    private suspend fun loadArea(key: String, tolls: Boolean) {
        val cached = cache.cached(key)
        if (cached != null && cached.isFresh) { partial.remove(key); mappedOnly.remove(key); return remember(cached.value, key) }
        // Both sources at once: the agencies' lists must not wait out a slow Overpass server.
        // OpenStreetMap's answer from a try the agencies failed is not asked for twice.
        // Only a recent one: stored with the agencies' answer, it gets a whole new week.
        val known = mappedOnly[key]?.takeIf { mappedAt[key]?.let { now() - it in 0L until MAPPED_REUSE_MS } == true }
        val (mapped, agency) = coroutineScope {
            val agency = async { fetchOfficial(key) }
            (known ?: fetch(key, tolls)) to agency.await()
        }
        // What this area shows now, if it is held: only ever an area still owed a source.
        val current = areas.firstOrNull { it.key == key }?.cameras
        when {
            mapped != null && agency != null -> {
                // Stored only with both answers: one source alone is not the whole area.
                val fetched = addingOfficial(agency, mapped)
                cache.store(fetched, key)
                failedAt.remove(key)
                partial.remove(key)
                mappedOnly.remove(key)
                remember(fetched, key)
            }
            // OpenStreetMap answered and the agencies' table did not. Written down as fresh,
            // this would hide every agency camera here for a week: shown, not stored, with the
            // agency cameras already known (on screen, or in last month's copy), and the table
            // is asked again when the wait is over.
            mapped != null -> {
                failedAt[key] = now()
                partial += key
                if (known == null) mappedAt[key] = now()
                mappedOnly[key] = mapped
                remember(addingOfficial((current ?: cached?.value).orEmpty().filter { it.isOfficial }, mapped), key)
            }
            // No Overpass server answered, but the agencies' cameras are known: those go up now,
            // over last month's copy if there is one, and OpenStreetMap is asked again later.
            !agency.isNullOrEmpty() -> {
                failedAt[key] = now()
                partial += key
                // What OpenStreetMap last said here (on screen, or held from the try the agencies
                // failed) is newer than the disk's copy, and an area with no copy keeps its tolls.
                val base = current?.filter { !it.isOfficial } ?: mappedOnly[key] ?: cached?.value.orEmpty()
                remember(addingOfficial(agency, base), key)
            }
            // Nobody answered. Every failure starts the wait, or an area still owed a source
            // would be asked for again on every fix.
            else -> {
                failedAt[key] = now()
                when {
                    // What the area already shows (the agencies' cameras) is newer than the disk's copy.
                    current != null -> remember(current, key)
                    // Last month's cameras are still where they were; a blank map because a busy
                    // server said 429 is the worse answer.
                    // Shown as owed a source, so it is asked for again once the wait is over.
                    cached != null -> { partial += key; remember(cached.value, key) }
                }
            }
        }
    }

    private fun remember(cameras: List<SpeedCamera>, key: String) {
        areas.removeAll { it.key == key }
        areas.add(0, Area(key, cameras))
        while (areas.size > MAX_REMEMBERED_AREAS) areas.removeAt(areas.size - 1)
        val kept = areas.mapTo(HashSet()) { it.key }
        partial.retainAll(kept)
        mappedOnly.keys.retainAll(kept)
        mappedAt.keys.retainAll(kept)
        publish()
    }

    /** The 3×3 block of tiles around the area's own, so there is a tile of warning in every direction. */
    private suspend fun fetch(key: String, tolls: Boolean): List<SpeedCamera>? {
        val (row, column) = tile(key) ?: return null
        val query = query(south = (row - 1) * TILE_DEGREES, west = (column - 1) * TILE_DEGREES, north = (row + 2) * TILE_DEGREES, east = (column + 2) * TILE_DEGREES, tolls = tolls)
        return Overpass.ask(http, query, health = mirrors) { text -> withContext(parsing) { parseOverpass(text, includeTolls = tolls) } }
    }

    // MARK: Official camera lists (our own table)

    /**
     * The agencies' cameras in the same 3×3 block of tiles. Empty when the app has no backend:
     * that source has nothing to add, and OpenStreetMap's answer is the whole area. Null when the
     * call failed, which is not the same thing: the area is then still owed its agency cameras.
     */
    private suspend fun fetchOfficial(key: String): List<SpeedCamera>? {
        val source = official ?: return emptyList()
        val (row, column) = tile(key) ?: return emptyList()
        val body = "{\"p_south\":${(row - 1) * TILE_DEGREES},\"p_west\":${(column - 1) * TILE_DEGREES}," +
            "\"p_north\":${(row + 2) * TILE_DEGREES},\"p_east\":${(column + 2) * TILE_DEGREES}}"
        return try {
            val text = http.post(
                source.projectUrl + OFFICIAL_PATH, body, "application/json",
                mapOf("apikey" to source.anonKey, "Authorization" to "Bearer ${source.anonKey}"), timeoutMs = 12_000,
            )
            withContext(parsing) { parseOfficial(text) }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
    }

    // MARK: Traffic cameras (NYC DOT)

    private fun loadTrafficCamerasIfNeeded() {
        if (trafficLoaded || trafficJob != null) return
        trafficFailedAt?.let { if (now() - it in 0L until RETRY_AFTER_MS) return }
        trafficJob = scope.launch {
            try { loadTrafficCameras() } finally { trafficJob = null }
        }
    }

    private suspend fun loadTrafficCameras() {
        val cached = trafficCache.cached(TRAFFIC_KEY)
        if (cached != null) { trafficCameras = cached.value; publish() }
        if (cached != null && cached.isFresh) { trafficLoaded = true; return }
        // Asked again here: the disk read above gave the switch time to flip.
        if (!tollsAllowed()) return
        val fetched = try {
            val text = http.get(NYC_TRAFFIC_CAMERAS_URL, Overpass.HEADERS, timeoutMs = 20_000)
            withContext(parsing) { parseNycTrafficCameras(text) }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
        if (fetched == null) { trafficFailedAt = now(); return }
        trafficLoaded = true
        trafficCameras = fetched
        trafficCache.store(fetched, TRAFFIC_KEY)
        publish()
    }

    private fun publish() {
        val tolls = tollsAllowed()
        publishedWithTolls = tolls
        val seen = HashSet<String>()
        // Webcams only around the areas held, not all of New York's at once.
        val nearby = if (!tolls) emptyList() else trafficCameras.filter { camera -> areas.any { areaContains(it.key, camera.coordinate) } }
        // Each area dropped the OpenStreetMap twins of its own agency cameras, but an agency
        // camera just outside one area's block is inside the next one's: matched again across
        // them all, or that camera would be on the map (and warned about) twice.
        val held = withoutOfficialTwins(
            (areas.flatMap { it.cameras } + nearby).filter { (tolls || !it.type.needsTollSwitch) && seen.add(it.id) },
        )
        // Each area merged its own lanes, but two overlapping areas can each hold a different
        // lane of one gantry: merged again across them all, lowest id first, so the toll keeps
        // one id (and so one warning) whichever area was fetched last.
        val (tollPoints, others) = held.partition { it.type.isToll }
        val next = others + mergingTollLanes(tollPoints.sortedWith(STABLE_ORDER))
        if (next != _cameras.value) _cameras.value = next
    }

    companion object {
        private const val DAY_MS = 24L * 3600 * 1000
        /** v3: the agencies' camera lists joined OpenStreetMap's; a week-old answer from before them would hide every one. */
        const val CACHE_NAME = "speed-cameras-v4"
        /** How long OpenStreetMap's answer from a try the agencies failed is reused. */
        const val MAPPED_REUSE_MS = 60 * 60 * 1000L
        const val OFFICIAL_PATH = "/rest/v1/rpc/cameras_in_box"
        /** An OpenStreetMap camera this close to an agency's camera of the same kind is the same camera. */
        const val OFFICIAL_MATCH_METERS = 40.0
        /** About 2.2 km of latitude per tile. */
        const val TILE_DEGREES = 0.02
        private const val MAX_REMEMBERED_AREAS = 4
        const val RETRY_AFTER_MS = 90_000L
        private const val TRAFFIC_KEY = "all"
        const val NYC_TRAFFIC_CAMERAS_URL = "https://webcams.nyctmc.org/api/cameras"
        /** Mappers often put one toll point on every lane: the Verrazzano gantry is seven nodes within 100 m. */
        const val TOLL_MERGE_METERS = 150.0
        private const val NO_TOLLS = "|notolls"
        /** Nodes before ways, lower numbers first: the order one area's own merge sees them in. */
        internal val STABLE_ORDER = compareBy<SpeedCamera>({ it.id.length }, { it.id })

        private val json = Json { ignoreUnknownKeys = true; isLenient = true }

        /** The kinds Tower's `toll_traffic_cameras` switch takes away. */
        private val CameraType.needsTollSwitch get() = isToll || this == CameraType.TRAFFIC_CAMERA

        /** Roughly the five boroughs plus a margin; outside it NYC DOT's list has nothing to offer. */
        fun isNearNewYorkCity(c: LatLng): Boolean = c.latitude in 40.40..41.00 && c.longitude in -74.35..-73.60

        fun tileKey(c: LatLng): String = "${floor(c.latitude / TILE_DEGREES).toInt()},${floor(c.longitude / TILE_DEGREES).toInt()}"

        /** An answer asked without tolls is kept apart from one asked with them. */
        private fun areaKey(tile: String, tolls: Boolean) = if (tolls) tile else tile + NO_TOLLS

        private fun tile(key: String): Pair<Int, Int>? {
            val parts = key.substringBefore('|').split(',').mapNotNull { it.toIntOrNull() }
            return if (parts.size == 2) parts[0] to parts[1] else null
        }

        /** Whether [coordinate] is in the 3×3 block of tiles an area key fetched. */
        fun areaContains(key: String, coordinate: LatLng): Boolean {
            val (row, column) = tile(key) ?: return false
            return abs(floor(coordinate.latitude / TILE_DEGREES).toInt() - row) <= 1 &&
                abs(floor(coordinate.longitude / TILE_DEGREES).toInt() - column) <= 1
        }

        /**
         * Relations first, so their device nodes can be pulled in by reference: a camera mapped
         * only as a relation member carries no `highway=speed_camera` of its own. A toll plaza or
         * gantry is sometimes a short way across the road; `center` gives those a point.
         */
        fun query(south: Double, west: Double, north: Double, east: Double, tolls: Boolean = true): String {
            val box = "$south,$west,$north,$east"
            val tollClauses = if (!tolls) "" else
                "node[\"highway\"=\"toll_gantry\"]($box);way[\"highway\"=\"toll_gantry\"]($box);" +
                    "node[\"barrier\"=\"toll_booth\"]($box);way[\"barrier\"=\"toll_booth\"]($box);"
            return "[out:json][timeout:25];rel[\"type\"=\"enforcement\"]($box)->.r;" +
                "(node[\"highway\"=\"speed_camera\"]($box);${tollClauses}node(r.r:\"device\");.r;);out body center;"
        }

        private fun JsonObject.text(key: String): String? = (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
        private fun JsonObject.number(key: String): Double? = (this[key] as? JsonPrimitive)?.doubleOrNull
        private fun JsonObject.tags(): Map<String, String> =
            (this["tags"] as? JsonObject)?.mapNotNull { (k, v) -> (v as? JsonPrimitive)?.content?.let { k to it } }?.toMap().orEmpty()

        /**
         * An Overpass reply as cameras, or null when it is no answer (see [Overpass.elements]).
         * Separate from the network call so the tagging rules are tested against real-shaped JSON.
         */
        fun parseOverpass(text: String, includeTolls: Boolean = true): List<SpeedCamera>? {
            val elements = (Overpass.elements(text) ?: return null).mapNotNull { it as? JsonObject }
            fun JsonObject.id() = (this["id"] as? JsonPrimitive)?.longOrNull
            val nodes = elements.filter { it.text("type") == "node" && it.id() != null }.distinctBy { it.id() }.sortedBy { it.id() }

            // What each relation says about the devices it lists. A device's own tags win where
            // both say something: they are the more specific statement.
            val enforcementByDevice = HashMap<Long, Pair<CameraType, String?>>()
            for (relation in elements) {
                if (relation.text("type") != "relation") continue
                val tags = relation.tags()
                val type = cameraType(tags["enforcement"]) ?: continue
                for (member in (relation["members"] as? JsonArray).orEmpty()) {
                    val m = member as? JsonObject ?: continue
                    if (m.text("type") != "node" || m.text("role") != "device") continue
                    enforcementByDevice[(m["ref"] as? JsonPrimitive)?.longOrNull ?: continue] = type to tags["maxspeed"]
                }
            }

            val cameras = ArrayList<SpeedCamera>()
            for (node in nodes) {
                val id = node.id() ?: continue
                val coordinate = LatLng(node.number("lat") ?: continue, node.number("lon") ?: continue)
                val tags = node.tags()
                val relation = enforcementByDevice[id]
                val type = when {
                    relation != null -> relation.first
                    tags["highway"] == "toll_gantry" -> CameraType.TOLL_GANTRY
                    tags["barrier"] == "toll_booth" -> CameraType.TOLL_BOOTH
                    // A bare camera node. Some mappers put the kind on the node rather than a
                    // relation; anything that isn't a kind Kova warns about is dropped.
                    tags["highway"] == "speed_camera" -> cameraType(tags["enforcement"]) ?: continue
                    else -> continue
                }
                // A toll bills the plate at any speed and spans the road: no limit, no cone. A
                // `maxspeed` on a gantry node is the road's, not something the gantry enforces.
                if (type.isToll) {
                    cameras += SpeedCamera(SpeedCamera.osmNodeId(id), coordinate, 0.0, 360.0, type.defaultRangeMeters, type, name = tags["name"] ?: tags["operator"])
                    continue
                }
                val maxSpeed = (tags["maxspeed"] ?: relation?.second)?.let(SpeedLimitService::parseMaxspeed)
                val directions = parseDirections(tags["direction"] ?: tags["camera:direction"])
                if (directions.isEmpty()) {
                    cameras += SpeedCamera(SpeedCamera.osmNodeId(id), coordinate, 0.0, 360.0, type.defaultRangeMeters, type, maxSpeed)
                } else {
                    directions.forEachIndexed { index, heading ->
                        cameras += SpeedCamera(SpeedCamera.osmNodeId(id, index), coordinate, heading, type.defaultBeamAngle, type.defaultRangeMeters, type, maxSpeed)
                    }
                }
            }
            // Plazas and gantries drawn as a way across the road, at the way's centre.
            for (way in elements.filter { it.text("type") == "way" && it.id() != null }.sortedBy { it.id() }) {
                val tags = way.tags()
                val type = when {
                    tags["highway"] == "toll_gantry" -> CameraType.TOLL_GANTRY
                    tags["barrier"] == "toll_booth" -> CameraType.TOLL_BOOTH
                    else -> continue
                }
                val center = way["center"] as? JsonObject ?: continue
                cameras += SpeedCamera(
                    SpeedCamera.osmWayId(way.id() ?: continue), LatLng(center.number("lat") ?: continue, center.number("lon") ?: continue),
                    0.0, 360.0, type.defaultRangeMeters, type, name = tags["name"] ?: tags["operator"],
                )
            }
            return mergingTollLanes(if (includeTolls) cameras else cameras.filterNot { it.type.isToll })
        }

        /**
         * The rows of `cameras_in_box` as cameras, or null when the reply is not the table's
         * shape. Each row is `{id, kind, lat, lon, bearing, mph, name}`. `bearing` is the way
         * the enforced traffic is heading, so the camera faces back at it: its heading is the
         * bearing plus 180. Without one the zone is a disc. A row that cannot be read, or of a
         * kind this build has no marker for, is left out and the rest are kept.
         */
        fun parseOfficial(text: String): List<SpeedCamera>? {
            val rows = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonArray ?: return null
            return rows.mapNotNull { element ->
                val row = element as? JsonObject ?: return@mapNotNull null
                val id = (row["id"] as? JsonPrimitive)?.takeIf { it !is JsonNull }?.content?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
                val type = officialType(row.text("kind")) ?: return@mapNotNull null
                val latitude = row.number("lat")?.takeIf { it in -90.0..90.0 } ?: return@mapNotNull null
                val longitude = row.number("lon")?.takeIf { it in -180.0..180.0 } ?: return@mapNotNull null
                val heading = row.number("bearing")?.takeIf { it.isFinite() }?.let { RadarGeometry.normalizedBearing(it + 180) }
                // A limit only where the camera enforces one: `mph` on a bus-lane row is the road's.
                val limit = row.number("mph")?.takeIf { type.enforcesSpeed && it > 0 && it < 200 }?.let { Math.round(it * 1.609344).toInt() }
                SpeedCamera(
                    SpeedCamera.officialId(id), LatLng(latitude, longitude), heading ?: 0.0,
                    if (heading == null) 360.0 else type.defaultBeamAngle, type.defaultRangeMeters, type,
                    maxSpeedKph = limit, name = row.text("name")?.trim()?.takeIf { it.isNotEmpty() },
                )
            }.distinctBy { it.id }
        }

        /** Whether this camera is a row of an agency's list rather than one OpenStreetMap maps. */
        private val SpeedCamera.isOfficial get() = id.startsWith(SpeedCamera.officialId(""))

        /**
         * [cameras] without the OpenStreetMap ones that an agency camera in the same list stands
         * for (the same kind within [OFFICIAL_MATCH_METERS]), in the order given.
         */
        fun withoutOfficialTwins(cameras: List<SpeedCamera>): List<SpeedCamera> {
            val official = cameras.filter { it.isOfficial }
            if (official.isEmpty()) return cameras
            return cameras.filter { camera ->
                camera.isOfficial ||
                    official.none { it.type == camera.type && Geo.distance(it.coordinate, camera.coordinate) < OFFICIAL_MATCH_METERS }
            }
        }

        /** The table's `kind` as a camera kind, or null for one this build does not know. */
        fun officialType(kind: String?): CameraType? = when (kind) {
            "speed" -> CameraType.FIXED_RADAR
            "red_light" -> CameraType.RED_LIGHT
            "average_speed" -> CameraType.AVERAGE_SPEED
            "stop_sign" -> CameraType.STOP_SIGN
            "bus_lane" -> CameraType.BUS_LANE
            else -> null
        }

        /**
         * The agencies' cameras added to OpenStreetMap's, without a second marker (and a second
         * warning) where OpenStreetMap maps the same kind of camera within
         * [OFFICIAL_MATCH_METERS]: the agency's position and direction win there.
         */
        fun addingOfficial(official: List<SpeedCamera>, mapped: List<SpeedCamera>): List<SpeedCamera> {
            if (official.isEmpty()) return mapped
            val ids = official.mapTo(HashSet()) { it.id }
            val kept = mapped.filter { camera ->
                // A copy of the same row from an older answer gives way too.
                camera.id !in ids &&
                    official.none { it.type == camera.type && Geo.distance(it.coordinate, camera.coordinate) < OFFICIAL_MATCH_METERS }
            }
            return kept + official
        }

        /**
         * Toll points of the same kind within [TOLL_MERGE_METERS] of each other are one toll.
         * Each lane's node would otherwise be its own warning, and the driver would hear "Toll
         * Camera ahead" over and over across one gantry. The first stands for the group (the
         * lowest id when the list is in id order, so the same one at every fetch and every
         * publish), and takes a name from the others if it has none.
         */
        fun mergingTollLanes(cameras: List<SpeedCamera>): List<SpeedCamera> {
            val kept = ArrayList<SpeedCamera>()
            for (camera in cameras) {
                val index = if (!camera.type.isToll) -1 else
                    kept.indexOfFirst { it.type == camera.type && Geo.distance(it.coordinate, camera.coordinate) <= TOLL_MERGE_METERS }
                if (index < 0) kept += camera
                else if (kept[index].name == null && camera.name != null) kept[index] = kept[index].copy(name = camera.name)
            }
            return kept
        }

        /**
         * Speed enforcement and tolls become cameras. `check` (police checkpoints),
         * `mindistance` and friends are real OSM values, but a camera alert isn't the place for them.
         */
        fun cameraType(enforcement: String?): CameraType? = when (enforcement) {
            null, "maxspeed" -> CameraType.FIXED_RADAR
            "traffic_signals" -> CameraType.RED_LIGHT
            "average_speed" -> CameraType.AVERAGE_SPEED
            "toll" -> CameraType.TOLL_GANTRY
            else -> null
        }

        private val CARDINALS = listOf("N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW")

        /**
         * OSM's `direction`: degrees, compass points, or several of either separated by `;` for
         * a camera that watches both ways. `forward`/`backward` are relative to a way this node
         * doesn't carry, so they read as unknown: an honest disc beats a guessed cone.
         */
        fun parseDirections(raw: String?): List<Double> = raw?.split(';').orEmpty().mapNotNull { part ->
            val token = part.trim()
            token.toDoubleOrNull()?.takeIf { it.isFinite() }?.let { return@mapNotNull RadarGeometry.normalizedBearing(it) }
            CARDINALS.indexOf(token.uppercase()).takeIf { it >= 0 }?.let { it * 22.5 }
        }

        /**
         * NYC DOT's list as traffic cameras, or null when the reply is not the list. Online
         * cameras with an https picture only: an offline one would open on a dead picture.
         */
        fun parseNycTrafficCameras(text: String): List<SpeedCamera>? {
            val list = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonArray ?: return null
            val type = CameraType.TRAFFIC_CAMERA
            return list.mapNotNull { element: JsonElement ->
                val o = element as? JsonObject ?: return@mapNotNull null
                if ((o["isOnline"] as? JsonPrimitive)?.content?.lowercase() != "true") return@mapNotNull null
                val id = o.text("id")?.takeIf { runCatching { UUID.fromString(it) }.isSuccess } ?: return@mapNotNull null
                val image = o.text("imageUrl")?.takeIf { url ->
                    runCatching { URI(url) }.getOrNull()?.let { it.scheme == "https" && !it.host.isNullOrEmpty() } == true
                } ?: return@mapNotNull null
                SpeedCamera(
                    "nyc:$id", LatLng(o.number("latitude") ?: return@mapNotNull null, o.number("longitude") ?: return@mapNotNull null),
                    0.0, 360.0, type.defaultRangeMeters, type, name = o.text("name"), liveImageUrl = image,
                )
            }
        }

        /** The picture's address for one refresh: a new `t` each time, so no cache hands back the old frame. */
        fun liveFrameUrl(base: String, stamp: Long): String = base + (if ('?' in base) "&" else "?") + "t=" + stamp
    }
}
