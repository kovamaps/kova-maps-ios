package com.kovamaps.android.data.indoor

import android.util.Log
import com.kovamaps.android.data.model.LatLng
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File
import kotlin.math.floor

/** One square of the indoor grid. The size and the file naming are a contract (docs/INDOOR.md section 9). */
data class IndoorCell(val row: Int, val column: Int) {
    /** `indoor_<row>_<column>`: the bundled and published file name, without `.json`. */
    val fileName: String get() = "indoor_${row}_$column"

    /** The eight cells around this one; a terminal often spills over a cell edge. */
    val neighbours: List<IndoorCell>
        get() = (-1..1).flatMap { dr -> (-1..1).mapNotNull { dc -> if (dr == 0 && dc == 0) null else IndoorCell(row + dr, column + dc) } }

    companion object {
        /** Degrees; about 660 m. */
        const val SIZE = 0.006

        fun of(coordinate: LatLng) = IndoorCell(floor(coordinate.latitude / SIZE).toInt(), floor(coordinate.longitude / SIZE).toInt())
    }
}

/** Where cells come from when they are neither in memory, on disk nor bundled. */
interface IndoorCellNetwork {
    /** The cell's published file from the CDN, or null when it isn't there or the request failed. */
    suspend fun published(cell: IndoorCell): String?

    /** One Overpass server's answer to [query], or null on any failure. */
    suspend fun overpass(query: String, endpoint: String): String?
}

/**
 * Loads OpenStreetMap indoor geometry a cell at a time. Port of `IndoorMapService.swift`.
 *
 * Order: memory, disk cache younger than 14 days, the copy bundled in the app, the CDN, and
 * the public Overpass servers as a last resort. A failed load is not cached.
 *
 * @param cacheDir folder for downloaded cells (`IndoorMaps/<row>_<column>.json` inside it).
 * @param bundled the bundled cell file's text for a file name like `indoor_6774_-12298`, or null.
 * @param allowed when it returns false nothing new is loaded; cells already in memory stay.
 */
class IndoorCellStore(
    private val cacheDir: File?,
    private val bundled: (fileName: String) -> String?,
    private val network: IndoorCellNetwork?,
    private val allowed: () -> Boolean = { true },
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val mutex = Mutex()
    private val cache = HashMap<IndoorCell, List<IndoorFeature>>()
    private val inFlight = HashMap<IndoorCell, CompletableDeferred<List<IndoorFeature>?>>()

    suspend fun cachedFeatures(cells: List<IndoorCell>): List<IndoorFeature> =
        mutex.withLock { cells.flatMap { cache[it].orEmpty() } }

    suspend fun hasLoaded(cell: IndoorCell): Boolean = mutex.withLock { cache.containsKey(cell) }

    /**
     * Loads a cell only from what is bundled or already on disk, never the network, so
     * neighbouring cells cost nothing.
     */
    suspend fun loadStoredOnly(cell: IndoorCell) {
        if (!allowed() || hasLoaded(cell)) return
        val stored = stored(cell) ?: return
        mutex.withLock { cache.putIfAbsent(cell, stored) }
    }

    /** Loads a cell once. A failed request isn't cached, so the next attempt retries it. */
    suspend fun load(cell: IndoorCell): Boolean {
        // Switched off remotely: nothing new is fetched. Plans already on screen stay.
        if (!allowed()) return hasLoaded(cell)
        if (hasLoaded(cell)) return true
        stored(cell)?.let { features ->
            mutex.withLock { cache.putIfAbsent(cell, features) }
            return true
        }
        var owner = false
        val running = mutex.withLock {
            if (cache.containsKey(cell)) return true
            inFlight[cell] ?: CompletableDeferred<List<IndoorFeature>?>().also { inFlight[cell] = it; owner = true }
        }
        if (!owner) return running.await() != null
        var result: List<IndoorFeature>? = null
        try {
            result = fetch(cell)
        } finally {
            // Also on cancellation, so a second caller waiting on this fetch is never left hanging.
            mutex.withLockNonCancellable {
                result?.let { cache[cell] = it }
                inFlight.remove(cell)
            }
            running.complete(result)
        }
        return result != null
    }

    private suspend fun Mutex.withLockNonCancellable(block: () -> Unit) =
        withContext(kotlinx.coroutines.NonCancellable) { withLock { block() } }

    private suspend fun fetch(cell: IndoorCell): List<IndoorFeature>? {
        val network = network ?: return null
        network.published(cell)?.let { text ->
            parse(text)?.let { features ->
                Log.i(TAG, "Indoor cell ${cell.row},${cell.column}: ${features.size} published features")
                save(text, cell)
                return features
            }
        }
        // The main Overpass server times out under load (504s); another instance answers instead.
        val query = overpassQuery(cell)
        for (endpoint in OVERPASS_ENDPOINTS) {
            currentCoroutineContext().ensureActive()
            val text = network.overpass(query, endpoint) ?: continue
            val features = parse(text) ?: continue
            Log.i(TAG, "Indoor cell ${cell.row},${cell.column}: ${features.size} features")
            save(text, cell)
            return features
        }
        return null
    }

    private suspend fun parse(text: String): List<IndoorFeature>? =
        withContext(Dispatchers.Default) { OverpassIndoorResponse.featuresOrNull(text) }

    // region Stored floor plans

    /** The disk copy if it is fresh, else the bundled copy. Read and parsed off the main thread. */
    private suspend fun stored(cell: IndoorCell): List<IndoorFeature>? = withContext(Dispatchers.IO) {
        val cached = cacheFile(cell)?.takeIf { it.isFile && now() - it.lastModified() < MAX_CACHE_AGE_MS }
        cached?.let { file -> runCatching { file.readText() }.getOrNull()?.let { OverpassIndoorResponse.featuresOrNull(it) } }?.let { return@withContext it }
        runCatching { bundled(cell.fileName) }.getOrNull()?.let { OverpassIndoorResponse.featuresOrNull(it) }
    }

    private fun cacheFile(cell: IndoorCell): File? = cacheDir?.let { File(it, "IndoorMaps/${cell.row}_${cell.column}.json") }

    private suspend fun save(text: String, cell: IndoorCell) = withContext(Dispatchers.IO) {
        runCatching {
            val file = cacheFile(cell) ?: return@runCatching
            file.parentFile?.mkdirs()
            val temp = File(file.parentFile, file.name + ".tmp")
            temp.writeText(text)
            if (!temp.renameTo(file)) { file.writeText(text); temp.delete() }
            file.setLastModified(now())
        }
    }

    // endregion

    companion object {
        private const val TAG = "KovaIndoor"
        const val MAX_CACHE_AGE_MS = 14L * 24 * 3600 * 1000

        /** Plans built nightly for the venues in the directory and served from the site's CDN. */
        const val PUBLISHED_BASE_URL = "https://kovamaps.com/indoor/"

        fun publishedUrl(cell: IndoorCell): String = "$PUBLISHED_BASE_URL${cell.fileName}.json"

        val OVERPASS_ENDPOINTS = listOf(
            "https://overpass-api.de/api/interpreter",
            "https://maps.mail.ru/osm/tools/overpass/api/interpreter",
            "https://overpass.private.coffee/api/interpreter",
        )

        /** The cell's box widened by 0.002 degrees a side, so a terminal straddling an edge comes back whole. */
        fun overpassQuery(cell: IndoorCell): String {
            val margin = 0.002
            val south = cell.row * IndoorCell.SIZE - margin
            val west = cell.column * IndoorCell.SIZE - margin
            val north = south + IndoorCell.SIZE + margin * 2
            val east = west + IndoorCell.SIZE + margin * 2
            val box = "($south,$west,$north,$east)"
            val parts = listOf(
                "way[indoor]", "way[level][shop]", "way[level][amenity]", "way[highway=steps][level]", "way[aeroway=gate]",
                "node[shop][level]", "node[amenity][level]", "node[aeroway=gate]",
                "way[aeroway=terminal]", "way[building=train_station]", "way[building=transportation]",
                "rel[aeroway=terminal]", "rel[building=train_station]", "rel[building=transportation]",
            )
            return "[out:json][timeout:25];(" + parts.joinToString("") { "$it$box;" } + ");out tags geom;"
        }
    }
}
