package com.kovamaps.android.data.lanes

import com.kovamaps.android.data.lanes.LaneGuidanceService.OsmWay
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.HttpFetcher
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import java.time.Instant
import kotlin.math.PI
import kotlin.math.asinh
import kotlin.math.floor
import kotlin.math.tan

/**
 * Kova's published lane tiles: OpenStreetMap's `turn:lanes` ways for whole states as plain files
 * on the CDN, one zoom-14 tile (about 2 km) each. Port of the iOS `LaneTileService`; the rules
 * are the reader's contract in docs/LANE_TILES.md.
 *
 * A tile answers every junction in its square in one small download, with no shared Overpass
 * server to queue behind. Null means "ask Overpass": the tile is outside what was built, holds
 * no tagged way, could not be fetched, or its manifest is too old to trust. A failure is never
 * "no lanes here".
 *
 * One difference from iOS: the manifest's age is counted from when this phone read it, without
 * the CDN's `Age` header (the shared fetcher hands back the body only). The CDN holds the
 * manifest for an hour, so a copy is at most an hour older than it looks, well inside the day a
 * manifest may be used for and the two days a replaced generation's tiles stay up.
 */
class LaneTiles(
    private val http: HttpFetcher,
    host: String = HOST,
    private val now: () -> Long = System::currentTimeMillis,
) {
    class Manifest(val generation: String, val freshUntilMs: Long, private val covered: Map<String, List<IntRange>>, private val populated: Map<String, List<IntRange>>) {
        /** Whether the build covers this tile and wrote a file for it. */
        fun contains(x: Int, y: Int): Boolean {
            val row = y.toString()
            return covered[row]?.any { x in it } == true && populated[row]?.any { x in it } == true
        }
    }

    private val root = host.trimEnd('/') + "/lanes/v1"
    private val mutex = Mutex()
    private var manifest: Manifest? = null
    private var validatedAt = 0L
    private var retryManifestAfter = Long.MIN_VALUE
    private val tiles = HashMap<String, List<OsmWay>>()

    /** The lane-tagged ways of the tile [near] is in, or null when the tiles have no answer there. */
    suspend fun ways(near: LatLng): List<OsmWay>? = mutex.withLock { load(near) }

    private suspend fun load(near: LatLng): List<OsmWay>? {
        val (x, y) = tile(near) ?: return null
        // A tile that fails is asked for once more under a manifest fetched again: the generation
        // may have changed under the copy held.
        for (refresh in listOf(false, true)) {
            val current = currentManifest(refresh) ?: return null
            if (!current.contains(x, y)) return null
            val key = "${current.generation}/$ZOOM/$x/$y.json"
            tiles[key]?.let { return it }
            val decoded = get("$root/$key")?.let { parseTile(it, x, y) }
            if (decoded == null || manifest?.generation != current.generation || current.freshUntilMs <= now()) continue
            if (tiles.size >= MAX_TILES) tiles.clear()
            tiles[key] = decoded
            return decoded
        }
        return null
    }

    private suspend fun currentManifest(refresh: Boolean): Manifest? {
        val time = now()
        val held = manifest
        if (!refresh && held != null && time - validatedAt < REVALIDATE_MS && held.freshUntilMs > time) return held
        val usablePrevious = held?.takeIf { time - validatedAt < MAX_AGE_MS && it.freshUntilMs > time }
        if (!refresh && time < retryManifestAfter) return usablePrevious
        val text = get("$root/manifest.json")
        if (text == null) {
            // A request that fails validates nothing: the copy held stands until it is a day old.
            retryManifestAfter = now() + RETRY_MS
            return if (refresh) null else usablePrevious
        }
        val value = parseManifest(text)?.takeIf { it.freshUntilMs > now() }
        if (value == null) {
            retryManifestAfter = now() + RETRY_MS
            manifest = null
            tiles.clear()
            return null
        }
        retryManifestAfter = Long.MIN_VALUE
        if (held?.generation != value.generation) tiles.clear()
        manifest = value
        validatedAt = now()
        return value
    }

    private suspend fun get(url: String): String? = try {
        // Short: the junction is a few hundred metres off, and Overpass still has to have its turn.
        http.get(url, timeoutMs = REQUEST_MS)
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        null
    }

    companion object {
        const val HOST = "https://tiles.kovamaps.com"
        const val ZOOM = 14
        private const val SCALE = 1 shl ZOOM
        private const val MAX_TILES = 32
        const val REQUEST_MS = 2_000L
        /** The manifest is read again at least this often. */
        const val REVALIDATE_MS = 3_600_000L
        /** And never used when older than this. */
        const val MAX_AGE_MS = 24 * 3_600_000L
        const val RETRY_MS = 300_000L
        private val GENERATION = Regex("^g[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}$")
        private val json = Json { ignoreUnknownKeys = true; isLenient = true }

        /** The zoom-14 Web Mercator tile a point is in, or null for a point that is nowhere. */
        fun tile(c: LatLng): Pair<Int, Int>? {
            if (!c.latitude.isFinite() || !c.longitude.isFinite() || c.latitude !in -90.0..90.0 || c.longitude !in -180.0..180.0) return null
            val latitude = Math.toRadians(c.latitude.coerceIn(-85.05112878, 85.05112878))
            val x = floor((c.longitude + 180) / 360 * SCALE).toInt().coerceIn(0, SCALE - 1)
            val y = floor((1 - asinh(tan(latitude)) / PI) / 2 * SCALE).toInt().coerceIn(0, SCALE - 1)
            return x to y
        }

        /**
         * The manifest, or null when it is not one this build may read: only `format` 2, with a
         * well-formed generation and a `fresh_until` date. Whether that date has passed is the
         * caller's to check.
         */
        fun parseManifest(text: String): Manifest? {
            val root = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonObject ?: return null
            if ((root["format"] as? JsonPrimitive)?.intOrNull != 2) return null
            val generation = (root["generation"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.takeIf { GENERATION.matches(it) } ?: return null
            val freshUntil = (root["fresh_until"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?.let { runCatching { Instant.parse(it).toEpochMilli() }.getOrNull() } ?: return null
            // Rows of `y`, each a list of runs of `x`, both ends included.
            fun runs(name: String): Map<String, List<IntRange>>? {
                val rows = root[name] as? JsonObject ?: return null
                return rows.mapValues { (_, value) ->
                    (value as? JsonArray ?: return null).map { run ->
                        val ends = (run as? JsonArray)?.map { (it as? JsonPrimitive)?.intOrNull ?: return null } ?: return null
                        if (ends.size != 2) return null
                        ends[0]..ends[1]
                    }
                }
            }
            return Manifest(generation, freshUntil, runs("covered") ?: return null, runs("populated") ?: return null)
        }

        /**
         * One tile's ways, or null when the text is not the tile asked for (a captive portal's
         * page, another tile) or any way in it cannot be read: half a tile would be taken as
         * "no lanes" at the junctions it left out. A way is `{t: tags, g: [lon, lat, ...]}`, the
         * points in ten-millionths of a degree, each one a step from the point before.
         */
        fun parseTile(text: String, x: Int, y: Int): List<OsmWay>? {
            val root = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonObject ?: return null
            if ((root["x"] as? JsonPrimitive)?.intOrNull != x || (root["y"] as? JsonPrimitive)?.intOrNull != y) return null
            return (root["w"] as? JsonArray ?: return null).map { element ->
                val way = element as? JsonObject ?: return null
                val tags = (way["t"] as? JsonObject ?: return null).mapValues { (_, v) -> (v as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null }
                val steps = (way["g"] as? JsonArray ?: return null).map { (it as? JsonPrimitive)?.longOrNull ?: return null }
                if (steps.size < 4 || steps.size % 2 != 0) return null
                var longitude = 0L
                var latitude = 0L
                val geometry = ArrayList<LatLng>(steps.size / 2)
                for (i in steps.indices step 2) {
                    longitude += steps[i]
                    latitude += steps[i + 1]
                    val point = LatLng(latitude / 10_000_000.0, longitude / 10_000_000.0)
                    if (point.latitude !in -90.0..90.0 || point.longitude !in -180.0..180.0) return null
                    geometry += point
                }
                OsmWay(tags, geometry)
            }
        }
    }
}
