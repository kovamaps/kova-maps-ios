package com.kovamaps.android.data.cameras

import com.kovamaps.android.data.cache.DiskCache
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.net.Overpass
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.longOrNull
import java.io.File
import kotlin.math.floor

/** A traffic light or stop sign on the road, as OpenStreetMap maps it. */
@Serializable
data class TrafficSignal(val id: Long, val coordinate: LatLng, val kind: Kind) {
    @Serializable
    enum class Kind { LIGHT, STOP }
}

/**
 * Traffic lights and stop signs along the drive: something to count down to ("left at the second
 * light") that the base map lacks.
 *
 * From OpenStreetMap through Overpass, a 3×3 block of tiles at a time, kept on disk for a month:
 * lights move about as often as roads do. Only the ones on the route are offered, and only the
 * few nearest the car: a light on a side street is noise. Main thread only.
 */
class TrafficSignalService(
    private val scope: CoroutineScope,
    private val http: HttpFetcher,
    cacheDir: File,
    private val now: () -> Long = System::currentTimeMillis,
    private val working: CoroutineDispatcher = Dispatchers.Default,
    private val cache: DiskCache<List<TrafficSignal>> =
        DiskCache(File(cacheDir, "traffic-signals"), ListSerializer(TrafficSignal.serializer()), 30 * DAY_MS),
) {
    private class Area(val key: String, val signals: List<TrafficSignal>)

    private val _nearby = MutableStateFlow<List<TrafficSignal>>(emptyList())

    /** The lights and stop signs on the route near the car, nearest first. */
    val nearby: StateFlow<List<TrafficSignal>> = _nearby.asStateFlow()

    private val areas = ArrayList<Area>()
    private var inFlightKey: String? = null
    private val failedAt = HashMap<String, Long>()
    private var pickJob: Job? = null
    /** What the last pick was made from: the same again within a short walk is not worked out again. */
    private var pickedAt: LatLng? = null
    private var pickedRoute: List<LatLng>? = null
    private var pickedVersion = -1
    private var version = 0

    /**
     * Call on every fix of a driving trip. [route] is the line being driven and [segmentIndex]
     * the car's place on it.
     */
    fun onFix(here: LatLng, route: List<LatLng>, segmentIndex: Int) {
        refresh(here)
        val last = pickedAt
        if (last != null && pickedRoute === route && pickedVersion == version && Geo.distance(last, here) < REPICK_METRES) return
        pickedAt = here; pickedRoute = route; pickedVersion = version
        val all = areas.flatMap { it.signals }
        pickJob?.cancel()
        pickJob = scope.launch {
            val picked = withContext(working) { pick(all, here, routeAhead(route, segmentIndex)) }
            if (picked != _nearby.value) _nearby.value = picked
        }
    }

    /** The trip is over: the markers come down. */
    fun end() {
        pickJob?.cancel()
        pickedAt = null; pickedRoute = null
        _nearby.value = emptyList()
    }

    private fun refresh(around: LatLng) {
        val key = tileKey(around)
        if (areas.firstOrNull()?.key == key || inFlightKey == key) return
        val held = areas.indexOfFirst { it.key == key }
        if (held >= 0) { areas.add(0, areas.removeAt(held)); return }
        failedAt[key]?.let { if (now() - it in 0L until RETRY_AFTER_MS) return }
        inFlightKey = key
        scope.launch {
            try { load(key) } finally { if (inFlightKey == key) inFlightKey = null }
        }
    }

    private suspend fun load(key: String) {
        val cached = cache.cached(key)
        if (cached != null && cached.isFresh) return remember(cached.value, key)
        val fetched = fetch(key)
        when {
            fetched != null -> { cache.store(fetched, key); failedAt.remove(key); remember(fetched, key) }
            cached != null -> remember(cached.value, key)
            else -> failedAt[key] = now()
        }
    }

    private fun remember(signals: List<TrafficSignal>, key: String) {
        areas.removeAll { it.key == key }
        areas.add(0, Area(key, signals))
        while (areas.size > MAX_REMEMBERED_AREAS) areas.removeAt(areas.size - 1)
        version++
    }

    private suspend fun fetch(key: String): List<TrafficSignal>? {
        val parts = key.split(',').mapNotNull { it.toIntOrNull() }
        if (parts.size != 2) return null
        val box = "${(parts[0] - 1) * TILE_DEGREES},${(parts[1] - 1) * TILE_DEGREES},${(parts[0] + 2) * TILE_DEGREES},${(parts[1] + 2) * TILE_DEGREES}"
        val query = "[out:json][timeout:25];node[\"highway\"~\"^(traffic_signals|stop)$\"]($box);out body $ELEMENT_CAP;"
        return Overpass.ask(http, query) { text -> withContext(working) { parseOverpass(text) } }
    }

    companion object {
        private const val DAY_MS = 24L * 3600 * 1000
        const val TILE_DEGREES = 0.03
        private const val MAX_REMEMBERED_AREAS = 3
        private const val ELEMENT_CAP = 6_000
        const val RETRY_AFTER_MS = 90_000L
        /** A light is mapped on the junction's node, so on the route it is within a road's width; a stop sign sits a little before the line. */
        const val ON_ROUTE_METRES = 18.0
        const val WITHIN_METRES = 1_500.0
        const val LIMIT = 12
        private const val REPICK_METRES = 80.0

        fun tileKey(c: LatLng): String = "${floor(c.latitude / TILE_DEGREES).toInt()},${floor(c.longitude / TILE_DEGREES).toInt()}"

        /** Overpass's reply as lights and stop signs, or null when it is no answer. */
        fun parseOverpass(text: String): List<TrafficSignal>? = Overpass.elements(text)?.mapNotNull { element ->
            val node = element as? JsonObject ?: return@mapNotNull null
            val highway = ((node["tags"] as? JsonObject)?.get("highway") as? JsonPrimitive)?.content
            TrafficSignal(
                (node["id"] as? JsonPrimitive)?.longOrNull ?: return@mapNotNull null,
                LatLng((node["lat"] as? JsonPrimitive)?.doubleOrNull ?: return@mapNotNull null, (node["lon"] as? JsonPrimitive)?.doubleOrNull ?: return@mapNotNull null),
                if (highway == "stop") TrafficSignal.Kind.STOP else TrafficSignal.Kind.LIGHT,
            )
        }

        /** The stretch of [route] the markers are judged against: a little behind the car, and as far ahead as markers are shown. */
        fun routeAhead(route: List<LatLng>, segmentIndex: Int): List<LatLng> {
            if (route.size < 2) return route
            val from = segmentIndex.coerceIn(0, route.size - 2)
            var end = from + 1
            var travelled = 0.0
            while (end < route.size - 1 && travelled < WITHIN_METRES + 200) { travelled += Geo.distance(route[end], route[end + 1]); end++ }
            return route.subList((from - 2).coerceAtLeast(0), end + 1)
        }

        /** The few on [line] nearest [here], so the map carries a handful of markers, not a city's worth. */
        fun pick(all: List<TrafficSignal>, here: LatLng, line: List<LatLng>): List<TrafficSignal> {
            val seen = HashSet<Long>()
            return all.asSequence()
                .filter { seen.add(it.id) }
                .map { it to Geo.distance(here, it.coordinate) }
                .filter { it.second <= WITHIN_METRES }
                .filter { Geo.distanceToLine(it.first.coordinate, line) <= ON_ROUTE_METRES }
                .sortedBy { it.second }
                .take(LIMIT)
                .map { it.first }
                .toList()
        }
    }
}
