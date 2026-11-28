package com.kovamaps.android.data.lanes

import com.kovamaps.android.data.cache.DiskCache
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.net.Overpass
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull
import java.io.File
import java.util.Locale
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * Which lane to be in for the upcoming turn. A port of the iOS `LaneGuidanceService`, rule for
 * rule.
 *
 * Google's public Routes API carries no lane data (that is a Navigation SDK feature), so the
 * lanes come from Mapbox: a short trace of the route around the junction is map-matched, and the
 * intersection at the junction says which lanes exist and which serve the route. OpenStreetMap's
 * `turn:lanes` tags are the fallback, for named turns only. When there is no data the strip does
 * not appear; it never invents a lane count, and a strip lit for some other movement is dropped
 * rather than shown.
 *
 * Every member is confined to [scope]'s dispatcher (the main thread in the app).
 */
class LaneGuidanceService(
    private val scope: CoroutineScope,
    private val http: HttpFetcher,
    cacheDirectory: File,
    private val mapboxToken: String,
    /** Milliseconds on a clock that never steps backwards, for the request gaps. */
    private val uptime: () -> Long = { System.nanoTime() / 1_000_000 },
    cache: DiskCache<CachedLanes>? = null,
    /** Kova's published lane tiles, read before the shared Overpass servers are asked. Null: Overpass only. */
    private val tiles: LaneTiles? = null,
) {
    /**
     * One painted lane on the approach. [serving] holds the markings in it that take the route
     * through this maneuver (empty unless [isRecommended]); a through-and-right lane lit for a
     * right turn serves with its right arrow only.
     */
    data class Lane(val id: Int, val indications: List<Indication>, val isRecommended: Boolean, val serving: List<Indication> = emptyList())

    enum class Indication {
        LEFT, SLIGHT_LEFT, SHARP_LEFT, THROUGH, RIGHT, SLIGHT_RIGHT, SHARP_RIGHT, REVERSE, MERGE_LEFT, MERGE_RIGHT, NONE;

        /**
         * The maneuvers this lane marking gets you through. A lane painted for a plain left also
         * serves a sharp left: the paint is coarser than the turn classification is.
         */
        val servedManeuvers: Set<String>
            get() = when (this) {
                LEFT -> setOf("TURN_LEFT", "TURN_SHARP_LEFT", "TURN_SLIGHT_LEFT")
                SLIGHT_LEFT -> setOf("TURN_SLIGHT_LEFT", "TURN_LEFT")
                SHARP_LEFT -> setOf("TURN_SHARP_LEFT", "TURN_LEFT")
                RIGHT -> setOf("TURN_RIGHT", "TURN_SHARP_RIGHT", "TURN_SLIGHT_RIGHT")
                SLIGHT_RIGHT -> setOf("TURN_SLIGHT_RIGHT", "TURN_RIGHT")
                SHARP_RIGHT -> setOf("TURN_SHARP_RIGHT", "TURN_RIGHT")
                REVERSE -> setOf("UTURN_LEFT", "UTURN_RIGHT")
                THROUGH, NONE, MERGE_LEFT, MERGE_RIGHT -> setOf("STRAIGHT")
            }

        companion object {
            /** OSM writes these with underscores and a couple of names of its own. */
            fun fromOsm(raw: String): Indication? = when (raw.trim()) {
                "left" -> LEFT
                "slight_left" -> SLIGHT_LEFT
                "sharp_left" -> SHARP_LEFT
                "through" -> THROUGH
                "right" -> RIGHT
                "slight_right" -> SLIGHT_RIGHT
                "sharp_right" -> SHARP_RIGHT
                "reverse" -> REVERSE
                "merge_to_left" -> MERGE_LEFT
                "merge_to_right" -> MERGE_RIGHT
                "none", "" -> NONE
                else -> null
            }

            /** Mapbox writes these with spaces. */
            fun fromMapbox(raw: String): Indication? = when (raw) {
                "left" -> LEFT
                "slight left" -> SLIGHT_LEFT
                "sharp left" -> SHARP_LEFT
                "straight" -> THROUGH
                "right" -> RIGHT
                "slight right" -> SLIGHT_RIGHT
                "sharp right" -> SHARP_RIGHT
                "uturn" -> REVERSE
                "none" -> NONE
                else -> null
            }
        }
    }

    /**
     * `raw` is null when the junction genuinely carries no lanes: a real answer, worth
     * remembering. Failures are not stored at all.
     */
    @Serializable
    data class CachedLanes(
        val raw: String?,
        /**
         * Where the way out was 150 m on when this was stored. A hit only counts if today's route
         * leaves the same way to within 6 m, so rounding never lets a shallow fork's other arm
         * reuse these lanes.
         */
        val arm: List<Double>? = null,
    )

    /** The route around one junction: a thinned trace for Mapbox, and the ways in and out. */
    class Trace(
        val path: List<LatLng>,
        val inBearing: Double,
        /** Measured ~200 m past the junction, where the two arms of a highway fork have pulled apart. */
        val outBearing: Double,
        /** The way out ~60 m on: which side the road leaves to. */
        val sideBearing: Double,
        /** Where the way out is 150 m on, to ~11 m. */
        val armSignature: String,
        val armPoint: LatLng,
    )

    private data class Key(val trip: String, val step: Int)

    private sealed interface Lookup {
        /** [store] is false for an answer from a lane tile: those belong to their tile's generation, not the junction cache. */
        data class Answered(val raw: String?, val store: Boolean = true) : Lookup
        data object Failed : Lookup
    }

    // Lane paint is as static as a speed limit sign. Fresh for 30 days, kept for 90, so an expired
    // junction's arrows can go up at once while the current markings are fetched underneath.
    private val cache = cache ?: DiskCache(
        File(cacheDirectory, "lane-guidance-mapbox-v4"), CachedLanes.serializer(), 30 * DAY_MS, 90 * DAY_MS,
    )

    private val _lanes = MutableStateFlow<List<Lane>>(emptyList())
    /** The lanes across the road at the upcoming maneuver, left to right. Empty when there is nothing to show. */
    val lanes: StateFlow<List<Lane>> = _lanes.asStateFlow()

    /** Which maneuver of which trip the current strip belongs to. */
    private var loaded: Key? = null
    private var lastRequest = Long.MIN_VALUE / 4
    /** Junctions whose lookup failed, and when (by [uptime]) they may be asked again. */
    private val retryAfter = HashMap<String, Long>()
    private var staleRetry: Key? = null
    private var inFlightKey: Key? = null
    private var loadedGeometry: Int? = null
    /**
     * The request holding the slot. When what it asked about is gone (a new route, new geometry)
     * its claim is voided the moment it loses the slot, which also stops a write of its answer
     * already on its way to the disk. A request that only lost the slot (the trip ended, the next
     * junction came up) publishes nothing more, but its answer was good and what it writes stays.
     */
    private var inFlightToken: Hold? = null
    private var activeLoad: Any? = null
    private var inFlight: Job? = null
    private var traceMemo: Memo? = null

    /** One request's hold on the slot: its claim on the disk write, and whether the line it asked about has been replaced. */
    private class Hold {
        val claim = DiskCache.Claim()
        var replaced = false
    }

    private class Memo(val key: Key, val geometry: Int, val trace: Trace?, val cacheKey: String)

    /**
     * The lanes, only if they are the ones loaded for this trip and step: a lookup still out for
     * the junction just passed must not label the next one.
     */
    fun lanes(trip: String?, step: Int): List<Lane>? {
        if (trip == null || loaded != Key(trip, step) || _lanes.value.isEmpty()) return null
        return _lanes.value
    }

    /**
     * The trip is over (ended, or arrived). The strip comes down and the request out is
     * cancelled, but nothing it asked about has changed: an answer of its already written, or
     * on its way to the disk, was good and is kept for the next drive.
     */
    fun reset() {
        retryAfter.clear()
        clear(replaced = false)
        lastRequest = Long.MIN_VALUE / 4
    }

    /**
     * The trip has a new route. Whatever was loaded, shown or still being asked described a
     * junction of the old one: the strip comes down and the request out loses its claim, so its
     * answer is neither shown nor written down. The waits for junctions that failed, and the gap
     * between requests, stand: they protect the same servers whatever the route.
     */
    fun routeChanged() = clear(replaced = true)

    private fun clear(replaced: Boolean) {
        staleRetry = null
        traceMemo = null
        activeLoad = null
        loadedGeometry = null
        dropClaim(replaced)
        _lanes.value = emptyList()
        loaded = null
    }

    /**
     * Takes the slot from whichever request holds it: it publishes nothing from here on. With
     * [replaced], the line it asked about is gone (a new route, new geometry): it stores
     * nothing either, and what it has just stored is taken back.
     */
    private fun dropClaim(replaced: Boolean) {
        inFlightToken?.let { if (replaced) { it.replaced = true; it.claim.void() } }
        inFlightToken = null
        inFlightKey = null
        inFlight?.cancel()
        inFlight = null
    }

    /**
     * Call on each fix during a drive. Everything it needs about the trip is passed in, so this
     * stays a lookup service rather than another thing that knows how navigation works.
     * [pivotIndex] is the maneuver's index in [route].
     */
    suspend fun refreshIfNeeded(
        tripId: String?,
        stepIndex: Int,
        maneuver: String?,
        maneuverCoordinate: LatLng?,
        approachBearing: Double?,
        distanceToManeuver: Double?,
        route: List<LatLng>,
        pivotIndex: Int?,
    ) {
        if (tripId == null || maneuverCoordinate == null || distanceToManeuver == null) return clearIfShowing()
        val key = Key(tripId, stepIndex)
        // Far enough out that this junction isn't the one being driven into yet.
        if (distanceToManeuver > FETCH_WITHIN_METRES) return clearIfShowing()
        // New geometry for the same step (a reroute landed): what was worked out for the old line
        // goes, shown arrows included, and whatever was asked about it must not land.
        val geometry = fingerprint(route, pivotIndex)
        if (loadedGeometry != geometry && (loaded == key || inFlightKey == key)) {
            _lanes.value = emptyList(); loaded = null; staleRetry = null; traceMemo = null
            dropClaim(replaced = true); activeLoad = null
        }
        loadedGeometry = geometry
        // A shown stale strip whose refresh failed may try again once its wait is over.
        if (loaded == key && staleRetry != key) return
        load(key, maneuver, maneuverCoordinate, approachBearing, pivotIndex, route)
    }

    private fun clearIfShowing() {
        // A disk read still out must not put lanes up after the car left the range.
        activeLoad = null
        if (_lanes.value.isEmpty() && loaded == null) return
        _lanes.value = emptyList()
        // A lookup still out for this junction keeps its claim: its answer was asked and paid
        // for, and is stored (and shown, if the car is back on the approach) when it lands.
        if (inFlightKey != null && inFlightKey == loaded) return
        loaded = null
        staleRetry = null
    }

    private suspend fun load(key: Key, stepManeuver: String?, coordinate: LatLng, bearing: Double?, pivotIndex: Int?, route: List<LatLng>) {
        // This load's identity, taken first: geometry changes, resets and clears void it, and
        // nothing this load does after a suspension happens unless it still holds it.
        val load = Any()
        activeLoad = load
        // The line this load is about; anything it publishes later must still match it.
        val geometry = loadedGeometry
        // Arrows for another junction come down first, before any wait or backoff below can leave
        // them over this one.
        loaded?.let { if (it != key) { _lanes.value = emptyList(); loaded = null; staleRetry = null } }
        // Worked out once per maneuver: through a backoff or the 4 s gap, later fixes reuse it.
        val held = traceMemo
        val trace: Trace?
        val cacheKey: String
        if (held != null && held.key == key && held.geometry == loadedGeometry) {
            trace = held.trace; cacheKey = held.cacheKey
        } else {
            trace = junctionTrace(route, pivotIndex, coordinate)
            // The turn taken is part of the answer (which lanes are lit), so the key holds the
            // way in, the way out near and far, and the turn as worked out.
            cacheKey = storeKey(coordinate, bearing, stepManeuver, trace)
            // Only an answer from navigation's own index is kept; a guess is redone next fix.
            if (pivotIndex != null && trace != null) traceMemo = Memo(key, loadedGeometry ?: 0, trace, cacheKey)
        }
        // No trace (navigation and the geometry disagree, or too little route): no lanes from any
        // source. OSM alone, with the car's course from a kilometre out, is a guess.
        if (trace == null) { _lanes.value = emptyList(); loaded = key; return }
        // Google names ramps, forks and merges but not which way the road bends; that comes from
        // the route itself.
        val maneuver = effectiveManeuver(stepManeuver, trace)
        if (staleRetry == key) {
            // Only the refresh is due; the stale strip is already up.
            retryAfter[cacheKey]?.let { if (uptime() < it) return }
        }
        var showingStale = staleRetry == key
        val cached = if (staleRetry != key) cache.cached(cacheKey) else null
        if (activeLoad !== load || loadedGeometry != geometry) return
        val storedArm = cached?.value?.arm
        if (cached != null && storedArm != null && storedArm.size == 2 &&
            Geo.distance(LatLng(storedArm[0], storedArm[1]), trace.armPoint) > 6
        ) {
            // Same key, different arm: treated as never stored.
        } else if (cached != null) {
            loaded = key
            _lanes.value = cached.value.raw?.let { parse(it, maneuver) } ?: emptyList()
            // Fresh is the whole answer. An expired entry still goes up straight away, but it is
            // refreshed underneath instead of being trusted forever.
            if (cached.isFresh) {
                // A stored "no lanes" predates our own tiles, or their newest generation: the
                // tile still gets its say, as it would have on a fresh lookup. Not stored.
                val tileSource = tiles
                if (cached.value.raw == null && tileSource != null && osmCanPaint(maneuver)) scope.launch {
                    val tiled = tileSource.ways(coordinate)?.let { approachLanes(it, coordinate, trace.inBearing) }
                        ?.let { parse(it, maneuver) }.orEmpty()
                    if (tiled.isNotEmpty() && activeLoad === load && loadedGeometry == geometry && loaded == key) _lanes.value = tiled
                }
                return
            }
            showingStale = true
            // Due a refresh from now on, even if the gap below makes this fix skip it.
            staleRetry = key
        }
        // Checked after the disk: a junction whose refresh failed still shows what is stored.
        retryAfter[cacheKey]?.let { if (uptime() < it) return }

        // One request every few seconds at most.
        if (uptime() - lastRequest < 4_000) return
        lastRequest = uptime()
        loaded = key
        // The previous junction's arrows come down the moment a new one is being looked up.
        // Arrows already up from an expired entry stay put: blanking them to re-fetch what they
        // probably still say would be a flicker for nothing.
        if (!showingStale) _lanes.value = emptyList()

        // One refresh per junction at a time: a slow one is not cancelled and restarted by the next fix.
        if (inFlightKey == key && inFlight != null) return
        // A request still out for another junction of the same line gives up the slot; what it
        // asked about has not changed.
        dropClaim(replaced = false)
        inFlightKey = key
        val token = Hold()
        inFlightToken = token
        /** Whether this request still holds the slot, for the line and junction still on show. */
        fun holdsPlace() = inFlightToken === token && token.claim.held && loadedGeometry == geometry && loaded == key
        // Started only once it holds the slot: on an immediate dispatcher a lookup that finishes
        // without suspending would otherwise clear the slot before it was registered.
        val job = scope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                // Mapbox first. OSM is the fallback for named turns only.
                var lookup = fetchMapbox(coordinate, trace.path)
                val usable = lookup is Lookup.Answered && lookup.raw != null
                // OSM paints only named turns; for a derived one it would only be stored as an
                // empty answer that blocks Mapbox for a month.
                if (!usable && osmCanPaint(maneuver)) {
                    // Our own tile first: one small file off the CDN. Only a row that lights
                    // something for this turn counts; anything less leaves Overpass its turn.
                    val tiled = tiles?.ways(coordinate)?.let { approachLanes(it, coordinate, trace.inBearing) }
                        ?.takeIf { parse(it, maneuver).isNotEmpty() }
                    if (tiled != null) {
                        lookup = Lookup.Answered(tiled, store = false)
                    } else {
                        val osm = fetchOsm(coordinate, trace.inBearing)
                        if (osm is Lookup.Answered && osm.raw != null) {
                            lookup = osm
                        } else if (osm is Lookup.Failed) {
                            // No OpenStreetMap server answered: whatever Mapbox said, half the
                            // question is still open, and "no lanes here" is not stored for a
                            // month on it. With OSM's own "nothing" Mapbox's answer stands (and
                            // if Mapbox failed, that is a failure still: OSM rarely tags lanes).
                            lookup = Lookup.Failed
                        }
                    }
                }
                if (lookup !is Lookup.Answered) {
                    // Refused or timed out: forget this junction was looked up, so a later fix
                    // tries again. Arrows already up from an expired entry stay.
                    if (loaded == key && _lanes.value.isEmpty()) loaded = null
                    if (loaded == key && _lanes.value.isNotEmpty()) staleRetry = key
                    // Mapbox bills each request: a junction that failed waits 30 s, then 5 min.
                    retryAfter[cacheKey] = uptime() + if (retryAfter[cacheKey] == null) 30_000 else 300_000
                    return@launch
                }
                // Only the request that still owns the slot, for the line still on show, publishes.
                suspend fun owns() = currentCoroutineContext().isActive && holdsPlace()
                if (!owns()) return@launch
                if (staleRetry == key) staleRetry = null
                // An answer for a line no longer on show is not written down either. The write
                // happens on another thread while fixes keep arriving here: it lands only if
                // the claim is still held at the moment it would (a new route voids it), and if
                // the line has been replaced by the time the write is back, it is undone
                // (below, in `finally`: losing its place cancels this request, and a cancelled
                // one never gets to see what the write returned).
                if (lookup.store) cache.store(CachedLanes(lookup.raw, listOf(trace.armPoint.latitude, trace.armPoint.longitude)), cacheKey, claim = token.claim)
                if (!owns()) return@launch
                _lanes.value = lookup.raw?.let { parse(it, maneuver) } ?: emptyList()
            } finally {
                // Cleared only by the request that holds the slot, never an older one.
                if (inFlightToken === token) { inFlight = null; inFlightKey = null }
                // A write that landed for a request whose line was then replaced (a new route,
                // new geometry) is taken back, by the id the claim recorded at the rename: that
                // very entry, not one another trip has written since. Here, and not cancellable,
                // because the usual way to lose the place is to be cancelled while the write is
                // on its way back from the disk. Only for that: a request that lost its place
                // because the trip ended or arrived, or was cancelled with its trip surface,
                // keeps what it wrote. The answer was good, and was paid for.
                val committed = token.claim.committedId
                if (token.replaced && committed != null) kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) { cache.remove(cacheKey, onlyIfId = committed) }
            }
        }
        inFlight = job
        job.start()
        job.join()
    }

    private suspend fun fetchMapbox(coordinate: LatLng, path: List<LatLng>): Lookup {
        val url = mapboxUrl(path, mapboxToken) ?: return Lookup.Failed
        return try {
            Lookup.Answered(mapboxRaw(http.get(url, timeoutMs = 8_000), coordinate))
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Lookup.Failed
        }
    }

    private suspend fun fetchOsm(coordinate: LatLng, bearing: Double?): Lookup {
        // Every way within 30 m of the junction carrying any flavour of turn:lanes, with its
        // geometry, which is what says whether it's the road being driven or the one crossing it.
        val query = "[out:json][timeout:5];way(around:30,${coordinate.latitude},${coordinate.longitude})[~\"^turn:lanes\"~\".\"];out geom 12;"
        // Three servers in turn, each told who is asking, so one full server or a block on
        // anonymous clients does not leave every junction without lanes. Short in all: a
        // junction a few hundred metres off is no use answered after it.
        val started = uptime()
        for (endpoint in Overpass.ENDPOINTS.take(OVERPASS_SERVERS)) {
            val left = OVERPASS_BUDGET_MS - (uptime() - started)
            if (left <= 1_000) break
            try {
                val text = http.post(endpoint, Overpass.body(query), Overpass.FORM, Overpass.HEADERS, timeoutMs = minOf(OVERPASS_REQUEST_MS, left))
                val root = json.parseToJsonElement(text) as? JsonObject ?: continue
                // Overpass adds a remark only when the query did not run to its end, whatever it
                // says (even nothing, even not text): a 200 with one is no answer, and is not
                // kept as "no lanes here".
                if ("remark" in root) continue
                val elements = root["elements"] as? JsonArray ?: continue
                return Lookup.Answered(approachLanes(elements.mapNotNull { OsmWay.from(it) }, coordinate, bearing))
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                continue
            }
        }
        return Lookup.Failed
    }

    /** One tagged way from an Overpass reply. */
    class OsmWay(val tags: Map<String, String>, val geometry: List<LatLng>) {
        companion object {
            fun from(element: JsonElement): OsmWay? {
                val o = element as? JsonObject ?: return null
                val tags = (o["tags"] as? JsonObject)?.mapNotNull { (k, v) -> (v as? JsonPrimitive)?.content?.let { k to it } }?.toMap() ?: return null
                val geometry = (o["geometry"] as? JsonArray)?.mapNotNull { p ->
                    val point = p as? JsonObject ?: return@mapNotNull null
                    LatLng((point["lat"] as? JsonPrimitive)?.doubleOrNull ?: return@mapNotNull null, (point["lon"] as? JsonPrimitive)?.doubleOrNull ?: return@mapNotNull null)
                } ?: return null
                return OsmWay(tags, geometry)
            }
        }
    }

    class NoAnswerException(message: String) : Exception(message)

    companion object {
        private const val DAY_MS = 24L * 3600 * 1000
        private val json = Json { ignoreUnknownKeys = true; isLenient = true }

        /** Far enough out to have an answer before it's needed, close enough not to ask about a junction three minutes away. */
        const val FETCH_WITHIN_METRES = 1200.0
        const val MAPBOX_PREFIX = "mapbox:"
        /** How many of the Overpass servers a lane lookup tries, in [Overpass.ENDPOINTS]' order. */
        const val OVERPASS_SERVERS = 3
        /** The longest a lane lookup may take across every Overpass server. */
        const val OVERPASS_BUDGET_MS = 8_000L
        /** And the longest any one of them is waited for. */
        const val OVERPASS_REQUEST_MS = 4_000L
        /** Farthest apart the entry node and the junction node of one divided junction can be. */
        const val ENTRY_NODE_METRES = 15.0

        /**
         * About a quarter mile out on town roads. At highway speed that is under 15 seconds, too
         * late to cross lanes calmly, so from 45 mph the arrows go up half a mile out.
         */
        fun showWithinMetres(metresPerSecond: Double?) = if ((metresPerSecond ?: 0.0) >= 20) 800.0 else 400.0

        /** Whether the arrows should be on screen: fetched early, shown once "which lane" is the live question. */
        fun isVisible(distanceToManeuver: Double?, metresPerSecond: Double? = null) =
            distanceToManeuver != null && distanceToManeuver <= showWithinMetres(metresPerSecond)

        /** Cheap identity for a route's line near the maneuver and the maneuver's place on it. */
        fun fingerprint(route: List<LatLng>, pivot: Int?): Int {
            var hash = if (pivot == null) 1 else 0
            if (route.isEmpty()) return hash
            // By distance, not point count: 400 m back and 500 m on, more than the trace reads,
            // however sparse the line. A change 30 km ahead must not blank the strip on show.
            var lo = 0
            var hi = route.size - 1
            if (pivot != null && pivot in route.indices) {
                val cosLat = cos(Math.toRadians(route[pivot].latitude))
                fun step(a: Int, b: Int): Double {
                    val dy = (route[a].latitude - route[b].latitude) * Geo.METRES_PER_DEGREE
                    val dx = (route[a].longitude - route[b].longitude) * Geo.METRES_PER_DEGREE * cosLat
                    return sqrt(dx * dx + dy * dy)
                }
                lo = pivot
                var back = 0.0
                while (lo > 0 && back < 400) { back += step(lo - 1, lo); lo-- }
                hi = pivot
                var ahead = 0.0
                while (hi < route.size - 1 && ahead < 500) { ahead += step(hi, hi + 1); hi++ }
                // The pivot's place within the window, so a change behind it that shifts indices
                // does not count as a change here.
                hash = 31 * hash + (pivot - lo)
            }
            for (i in lo..hi) {
                hash = 31 * hash + route[i].latitude.hashCode()
                hash = 31 * hash + route[i].longitude.hashCode()
            }
            return hash
        }

        /**
         * The stored-answer key: the junction, the way in, the way out near and far, where the
         * way out is 150 m on, and the turn as worked out, so two turns there never share one.
         */
        fun storeKey(coordinate: LatLng, bearing: Double?, maneuver: String?, trace: Trace?): String =
            cacheKey(coordinate, trace?.inBearing ?: bearing) +
                "|out:" + (trace?.let { bucket(it.outBearing, 10) } ?: "-") +
                "|near:" + (trace?.let { bucket(it.sideBearing, 10) } ?: "-") +
                "|arm:" + (trace?.armSignature ?: "-") +
                "|" + (effectiveManeuver(maneuver, trace) ?: "-")

        private fun bucket(bearing: Double, size: Int) = ((bearing / size).roundToInt() * size % 360).toString()

        /** About 11 m of latitude, and 15 degrees of approach. */
        private fun cacheKey(coordinate: LatLng, bearing: Double?): String {
            val latitude = Math.round(coordinate.latitude * 10_000) / 10_000.0
            val longitude = Math.round(coordinate.longitude * 10_000) / 10_000.0
            val heading = bearing?.let { (it / 15).roundToInt() * 15 % 360 } ?: -1
            return "$latitude,$longitude|$heading"
        }

        /**
         * The route around the maneuver at [pivot] (its index on the route, from navigation), so
         * the right pass of a junction is used even when the route goes through it twice. Without
         * an index, the first route point within 20 m stands in. The window stops where the route
         * comes back to the junction after leaving it, so another pass is never in the trace.
         */
        fun junctionTrace(route: List<LatLng>, pivot: Int?, around: LatLng): Trace? {
            if (route.size <= 2) return null
            val cosLat = cos(Math.toRadians(around.latitude))
            fun distance(a: LatLng, b: LatLng): Double {
                val dy = (a.latitude - b.latitude) * Geo.METRES_PER_DEGREE
                val dx = (a.longitude - b.longitude) * Geo.METRES_PER_DEGREE * cosLat
                return sqrt(dx * dx + dy * dy)
            }
            var nearest: Int
            if (pivot != null) {
                // Navigation's index is the answer; if it does not land near the junction the two
                // disagree, and no guess is better than the wrong pass.
                if (pivot !in route.indices || distance(route[pivot], around) >= 30) return null
                nearest = pivot
            } else {
                nearest = route.indexOfFirst { distance(it, around) < 20 }
                if (nearest < 0) return null
            }
            // The corner itself: the closest point to the junction near the pivot.
            while (nearest + 1 < route.size && distance(route[nearest + 1], around) < distance(route[nearest], around)) nearest++
            // Back at the junction after having left it (more than 40 m away) is another pass.
            // Judged on segments, so a long segment crossing the junction without a point near it
            // is caught too.
            fun segmentDistance(a: LatLng, b: LatLng): Double {
                val ax = (a.longitude - around.longitude) * Geo.METRES_PER_DEGREE * cosLat
                val ay = (a.latitude - around.latitude) * Geo.METRES_PER_DEGREE
                val bx = (b.longitude - around.longitude) * Geo.METRES_PER_DEGREE * cosLat
                val by = (b.latitude - around.latitude) * Geo.METRES_PER_DEGREE
                val dx = bx - ax
                val dy = by - ay
                val t = (-(ax * dx + ay * dy) / maxOf(dx * dx + dy * dy, 1e-9)).coerceIn(0.0, 1.0)
                val px = ax + t * dx
                val py = ay + t * dy
                return sqrt(px * px + py * py)
            }
            var start = nearest
            var back = 0.0
            var left = false
            while (start > 0 && back < 250) {
                if (distance(route[start], around) > 40) left = true
                if (left && segmentDistance(route[start - 1], route[start]) < 30) break
                back += distance(route[start - 1], route[start]); start--
            }
            var end = nearest
            var ahead = 0.0
            left = false
            while (end < route.size - 1 && ahead < 300) {
                if (distance(route[end], around) > 40) left = true
                if (left && segmentDistance(route[end], route[end + 1]) < 30) break
                ahead += distance(route[end], route[end + 1]); end++
            }
            val along = DoubleArray(end - start + 1)
            for (i in 1 until along.size) along[i] = along[i - 1] + distance(route[start + i - 1], route[start + i])
            val pivotAlong = along[nearest - start]
            val path = arrayListOf(route[start])
            var last = 0.0
            for (i in 1 until along.size) {
                if (along[i] - last >= 25 || start + i == end || start + i == nearest) { path += route[start + i]; last = along[i] }
            }
            // Interpolated at exactly that distance along the route (clamped to the window), not
            // the next vertex past it, which on a sparse ramp can be beyond an S-bend.
            fun point(metres: Double): LatLng {
                val target = (pivotAlong + metres).coerceIn(0.0, along[along.size - 1])
                val j = (1 until along.size).firstOrNull { along[it] >= target } ?: return route[end]
                val a = route[start + j - 1]
                val b = route[start + j]
                val span = along[j] - along[j - 1]
                val t = if (span > 0) (target - along[j - 1]) / span else 0.0
                return LatLng(a.latitude + (b.latitude - a.latitude) * t, a.longitude + (b.longitude - a.longitude) * t)
            }
            val before = point(-40.0)
            val after = point(200.0)
            val near = point(60.0)
            val corner = route[nearest]
            if (distance(before, corner) <= 5 || distance(corner, after) <= 5 || distance(corner, near) <= 5) return null
            val arm = point(150.0)
            return Trace(
                path, Geo.bearing(before, corner), Geo.bearing(corner, after), Geo.bearing(corner, near),
                String.format(Locale.US, "%.4f,%.4f", arm.latitude, arm.longitude), arm,
            )
        }

        fun mapboxUrl(path: List<LatLng>, token: String): String? {
            if (path.size < 2 || token.isBlank() || token.startsWith("$")) return null
            val coords = path.joinToString(";") { String.format(Locale.US, "%.6f,%.6f", it.longitude, it.latitude) }
            // Only the two ends are stops; every point between is just the trace. Without this
            // each sample was its own leg, and the junction could fall on a leg boundary.
            return "https://api.mapbox.com/matching/v5/mapbox/driving/$coords?steps=true&overview=false&tidy=true" +
                "&radiuses=${path.joinToString(";") { "20" }}&waypoints=0;${path.size - 1}&access_token=$token"
        }

        /** [malformed]: the intersection carries a `lanes` value that cannot be read in full, which says nothing about its lanes either way. */
        private const val ENCODING_CHARACTERS = "|;*"

        private class Node(val distance: Double, val location: LatLng, val lanes: List<JsonObject>?, val malformed: Boolean = false)

        /**
         * One lane as Mapbox writes it: an object whose `indications` are all text and whose
         * flags, when present, are true or false. An indication holding one of the characters
         * the cache encoding is built from (`|` between lanes, `;` between indications, `*` for
         * a lit lane) is no indication Mapbox writes, and stored it would read back as other lanes.
         */
        private fun laneWellFormed(e: JsonElement): Boolean {
            val lane = e as? JsonObject ?: return false
            val indications = lane["indications"] as? JsonArray ?: return false
            if (indications.any { i -> (i as? JsonPrimitive)?.takeIf { it.isString }?.content?.none { it in ENCODING_CHARACTERS } != true }) return false
            return listOf("valid", "active").all { name -> lane[name]?.let { (it as? JsonPrimitive)?.takeIf { p -> !p.isString }?.booleanOrNull != null } ?: true }
        }

        /** `[longitude, latitude]` as a coordinate, or null unless it is exactly two numbers on the globe. */
        private fun readLocation(e: JsonElement?): LatLng? {
            val location = e as? JsonArray ?: return null
            if (location.size != 2) return null
            val lon = (location[0] as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull ?: return null
            val lat = (location[1] as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull ?: return null
            if (!lat.isFinite() || !lon.isFinite() || lat < -90 || lat > 90 || lon < -180 || lon > 180) return null
            return LatLng(lat, lon)
        }

        /**
         * The lanes Mapbox gives for the intersection at the junction, encoded for the cache as
         * `mapbox:left|straight*|straight;right*` (a star marks a lane that serves the route).
         * Null means the junction has no lanes. Throws [NoAnswerException] when the reply is no
         * answer at all, which must not be cached as one: that includes an intersection that
         * lists lanes but whose `location` cannot be read, since it may be this very junction.
         */
        fun mapboxRaw(text: String, coordinate: LatLng): String? {
            val root = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonObject ?: throw NoAnswerException("not JSON")
            // NoMatch / NoSegment say the trace could not be matched, not that there are no lanes.
            if ((root["code"] as? JsonPrimitive)?.content != "Ok") throw NoAnswerException("not matched")
            // In trace order, so "before the junction" means something.
            val all = ArrayList<Node>()
            for (matching in (root["matchings"] as? JsonArray).orEmpty()) {
                for (leg in ((matching as? JsonObject)?.get("legs") as? JsonArray).orEmpty()) {
                    for (step in ((leg as? JsonObject)?.get("steps") as? JsonArray).orEmpty()) {
                        for (i in ((step as? JsonObject)?.get("intersections") as? JsonArray).orEmpty()) {
                            val intersection = i as? JsonObject ?: continue
                            val here = readLocation(intersection["location"])
                            if (here == null) {
                                // Lanes with no place to put them may be this junction's: the
                                // reply cannot say "no lanes here", nor which lanes are here.
                                if (intersection["lanes"]?.takeUnless { it is kotlinx.serialization.json.JsonNull } != null) throw NoAnswerException("lanes at an unreadable location")
                                continue
                            }
                            // A lanes list with any lane that cannot be read is not a shorter
                            // list: the count and the order are the answer, and one lane short
                            // puts every arrow over the wrong lane.
                            val listed = intersection["lanes"]?.takeUnless { it is kotlinx.serialization.json.JsonNull }
                            val lanes = (listed as? JsonArray)?.takeIf { it.all(::laneWellFormed) }?.map { it as JsonObject }
                            all += Node(Geo.distance(here, coordinate), here, lanes, malformed = listed != null && lanes == null)
                        }
                    }
                }
            }
            // The intersection at the junction itself, chosen before looking at lanes: picking
            // the nearest one *with* lanes let a junction 20 m on lend its arrows to this turn.
            val k = all.indices.minByOrNull { all[it].distance } ?: throw NoAnswerException("no intersections")
            if (all[k].distance > 20) throw NoAnswerException("no intersection at the junction")
            // A divided junction has several nodes: the lanes sit on the entry node, which can be
            // a little before the nearest one. Only the node just before it, and only as close as
            // the two halves of one divided road: a junction 20 m back is a separate junction
            // whose lanes were lit for going through it, not for this turn. Never one after it.
            val chosen = if (all[k].lanes == null && !all[k].malformed && k > 0 && (all[k - 1].lanes != null || all[k - 1].malformed) && all[k - 1].distance <= 30 &&
                Geo.distance(all[k - 1].location, all[k].location) <= ENTRY_NODE_METRES
            ) k - 1 else k
            // Lanes that could not be read are no answer: not shown, and not kept as "no lanes here".
            if (all[chosen].malformed) throw NoAnswerException("unreadable lanes")
            val lanes = all[chosen].lanes ?: return null
            if (lanes.size < 2) return null
            fun JsonObject.flag(name: String) = (this[name] as? JsonPrimitive)?.booleanOrNull
            // Mapbox's preferred lanes (`active`) when it names them, else every lane that works.
            val preferred = lanes.any { it.flag("active") == true }
            val lit = lanes.map { if (preferred) it.flag("active") == true else it.flag("valid") == true }
            // No lane lit is no answer: it goes to the fallback instead of being cached as blank.
            if (lit.none { it }) throw NoAnswerException("no lane lit")
            return MAPBOX_PREFIX + lanes.indices.joinToString("|") { i ->
                (lanes[i]["indications"] as? JsonArray).orEmpty().mapNotNull { (it as? JsonPrimitive)?.content }.joinToString(";") + if (lit[i]) "*" else ""
            }
        }

        private fun JsonArray?.orEmpty(): List<JsonElement> = this ?: emptyList()

        fun parseMapbox(raw: String): List<Lane> {
            val fields = raw.removePrefix(MAPBOX_PREFIX).split("|")
            if (fields.size < 2 || fields.size > 12) return emptyList()
            val lanes = fields.mapIndexed { index, field ->
                val recommended = field.endsWith("*")
                val indications = (if (recommended) field.dropLast(1) else field).split(";").mapNotNull { Indication.fromMapbox(it) }
                Lane(index, indications.ifEmpty { listOf(Indication.NONE) }, recommended)
            }
            return if (lanes.any { it.isRecommended }) lanes else emptyList()
        }

        /**
         * The `turn:lanes` value for the road being driven into this junction, or null when none
         * of the tagged ways nearby is one you're on. A way only counts when it runs roughly the
         * way the car is going, and the closest one that *ends* at the junction wins, because
         * that's the stretch with the paint on it.
         */
        fun approachLanes(ways: List<OsmWay>, at: LatLng, travelling: Double?): String? {
            var bestScore = Double.MAX_VALUE
            var best: String? = null
            for (way in ways) {
                val points = way.geometry
                if (points.size < 2) continue
                val nearest = points.indices.minByOrNull { Geo.distance(at, points[it]) } ?: continue
                // The approach meets the junction: a road that only passes within the query
                // radius (a frontage road alongside) has its own lanes, not these.
                if (Geo.distance(at, points[nearest]) > 8) continue
                val ahead = minOf(nearest + 1, points.size - 1)
                val behind = maxOf(nearest - 1, 0)
                if (ahead == behind) continue
                val wayBearing = Geo.bearing(points[behind], points[ahead])
                val isOneWay = way.tags["oneway"] == "yes"
                val alignment = travelling?.let { abs(Geo.headingDelta(it, wayBearing)) }
                // Without a heading a one-way's own direction is the only assumption available
                // and a two-way is ambiguous: skipped rather than guessed at, since a backwards
                // lane strip is a wrong instruction, not a missing one.
                val runsForward = when {
                    alignment != null -> if (alignment < 60 || alignment > 120) alignment < 60 else continue // cross street
                    isOneWay -> true
                    else -> continue
                }
                if (isOneWay && !runsForward) continue
                val value = way.tags[if (runsForward) "turn:lanes:forward" else "turn:lanes:backward"]
                    ?: (if (isOneWay || way.tags["turn:lanes:forward"] == null) way.tags["turn:lanes"] else null)
                if (value.isNullOrEmpty()) continue
                // How far the junction is from where this way finishes in the direction of
                // travel. A way that ends well away from it is the road out of it (or another
                // road), and its markings are for the next junction.
                val score = Geo.distance(at, if (runsForward) points.last() else points.first())
                if (score > 25) continue
                if (score < bestScore) { bestScore = score; best = value }
            }
            return best
        }

        /** Whether OSM's lanes can be used for this maneuver: not for one worked out from the geometry, where nothing would check its guessed side. */
        fun osmCanPaint(maneuver: String?) = maneuver !in DERIVED

        private val DERIVED = setOf("KEEP", "SLIGHT_LEFT", "SLIGHT_RIGHT")

        /**
         * The step's maneuver when it names a real turn; otherwise one from the route's bend at
         * the junction, 60 m on: SLIGHT_LEFT / SLIGHT_RIGHT past 4 degrees, KEEP under that.
         */
        fun effectiveManeuver(maneuver: String?, trace: Trace?): String? {
            if (maneuver != null && (maneuver.startsWith("TURN_") || maneuver.startsWith("UTURN") || maneuver.startsWith("ROUNDABOUT"))) return maneuver
            // Google names the side of a ramp or a fork (RAMP_RIGHT, FORK_LEFT). That is better
            // evidence than the bend of the first 60 m, which an exit lane dropping off a road
            // that curves the other way gets wrong.
            if (maneuver != null && (maneuver.startsWith("RAMP_") || maneuver.startsWith("FORK_"))) {
                if (maneuver.endsWith("_LEFT")) return "SLIGHT_LEFT"
                if (maneuver.endsWith("_RIGHT")) return "SLIGHT_RIGHT"
            }
            if (trace == null) return maneuver
            val bend = Geo.headingDelta(trace.inBearing, trace.sideBearing)
            return when {
                bend < -4 -> "SLIGHT_LEFT"
                bend > 4 -> "SLIGHT_RIGHT"
                else -> "KEEP"
            }
        }

        private val LEFTISH = setOf(Indication.LEFT, Indication.SLIGHT_LEFT, Indication.SHARP_LEFT, Indication.MERGE_LEFT)
        private val RIGHTISH = setOf(Indication.RIGHT, Indication.SLIGHT_RIGHT, Indication.SHARP_RIGHT, Indication.MERGE_RIGHT)

        /** Turns a stored lane string (Mapbox's or OSM's) into lanes, marking the ones that get you through [maneuver]. */
        fun parse(raw: String, maneuver: String?): List<Lane> {
            val isMapbox = raw.startsWith(MAPBOX_PREFIX)
            // OSM with a turn worked out from the geometry: its lit lanes would come from that
            // guess alone, with nothing to check it against (a main road curving right past an
            // exit-only lane would light the exit). No strip.
            if (!isMapbox && maneuver in DERIVED) return emptyList()
            val wanted = maneuver ?: "STRAIGHT"
            if (isMapbox) {
                val lanes = parseMapbox(raw)
                // The lit lanes must actually point the maneuver's way, or they were matched to
                // another turn: no strip beats a wrong one. Roundabouts and U-turns are left
                // alone; their paint is its own thing.
                if (wanted.startsWith("ROUNDABOUT") || wanted.startsWith("UTURN")) return lanes.map { if (it.isRecommended) it.copy(serving = it.indications) else it }
                val gentle = wanted.contains("SLIGHT") || wanted.contains("FORK") || wanted.contains("RAMP") || wanted.contains("MERGE")
                val keepOn = wanted == "KEEP"
                fun serves(indication: Indication): Boolean {
                    if (wanted in indication.servedManeuvers) return true
                    if (wanted.contains("LEFT") && indication in LEFTISH) return true
                    if (wanted.contains("RIGHT") && indication in RIGHTISH) return true
                    // Keeping on, with no side to go by: only lanes that carry on.
                    return (gentle || keepOn || wanted == "STRAIGHT") && (indication == Indication.THROUGH || indication == Indication.NONE)
                }
                // Each lit lane on its own: a lane lit for a movement this maneuver is not making
                // is not lit here. If that leaves none, the strip was for another turn.
                val checked = lanes.map { lane ->
                    val serving = if (lane.isRecommended) lane.indications.filter(::serves) else emptyList()
                    lane.copy(isRecommended = serving.isNotEmpty(), serving = serving)
                }
                return if (checked.any { it.isRecommended }) checked else emptyList()
            }
            val parsed = raw.split("|").map { field -> field.split(";").mapNotNull { Indication.fromOsm(it) } }
            if (parsed.isEmpty() || parsed.size > 12) return emptyList()
            val lanes = parsed.mapIndexed { index, indications ->
                val filled = indications.ifEmpty { listOf(Indication.NONE) }
                val serving = filled.filter { wanted in it.servedManeuvers }
                Lane(index, filled, serving.isNotEmpty(), serving)
            }
            // Nothing matching means the paint here doesn't describe this turn: a strip with no
            // lane highlighted asks the driver a question instead of answering one.
            return if (lanes.any { it.isRecommended }) lanes else emptyList()
        }
    }
}
