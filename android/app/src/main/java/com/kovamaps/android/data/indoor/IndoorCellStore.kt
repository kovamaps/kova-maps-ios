package com.kovamaps.android.data.indoor

import android.util.Log
import com.kovamaps.android.data.model.LatLng
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File
import kotlin.math.floor

/** One square of the indoor grid. The size and the file naming are a contract (docs/INDOOR.md section 9). */
data class IndoorCell(val row: Int, val column: Int) {
    /** `indoor_<row>_<column>`: the bundled and published file name, without `.json`. */
    val fileName: String get() = "indoor_${row}_$column"

    /** Metres from [point] to the nearest part of this cell's square; 0 inside it. */
    fun distance(point: LatLng): Double {
        val south = row * SIZE
        val west = column * SIZE
        val nearest = LatLng(point.latitude.coerceIn(south, south + SIZE), point.longitude.coerceIn(west, west + SIZE))
        return com.kovamaps.android.data.geo.Geo.distance(point, nearest)
    }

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
    /** A published cell file's text (see [IndoorCellStore.publishedUrls]), or null when it isn't there or the request failed. */
    suspend fun published(url: String): String?

    /** One Overpass server's answer to [query], or null on any failure. */
    suspend fun overpass(query: String, endpoint: String): String?
}

/**
 * Loads OpenStreetMap indoor geometry a cell at a time. Port of `IndoorMapService.swift`.
 *
 * Order: memory, disk cache younger than 14 days, the copy bundled in the app, Kova's cells on
 * R2 ([R2_BASE_URL]), the older copy on the site ([PUBLISHED_BASE_URL]), and the public Overpass
 * servers as a last resort. A failed load is not cached.
 *
 * A disk copy older than 14 days is still a floor plan. When nothing fresher is stored it is
 * loaded as a stale copy: drawn at once, so the plan is there with no signal or with the
 * network failing, and still asked for from the network ([fetch], [isFresh]) until a new copy
 * replaces it.
 *
 * A new build of the app does not wait out the 14 days: the first time it reads the disk
 * cache, every copy an earlier build saved is marked expired ([build]), so it is refreshed
 * when the map is next over it and is still drawn meanwhile.
 *
 * Three things differ from iOS on purpose:
 * - iOS deletes the saved cells on a new build; here they are only marked expired, so a plan
 *   seen before still opens with no signal after an update.
 * - The remote switch stops the network only. Memory, disk and bundled cells need no network
 *   and keep loading while it is off ("do not fetch new indoor plans").
 * - A cell that failed is not asked for again until its pause is over, however the map is
 *   panned: 3 s, then 6 s, then 5 minutes doubling up to half an hour.
 *
 * @param cacheDir folder for downloaded cells (`IndoorMaps/<row>_<column>.json` inside it).
 * @param bundled the bundled cell file's text for a file name like `indoor_6774_-12298`, or null.
 * @param allowed the remote switch, asked immediately before every network request.
 * @param build the app's build number; null leaves the copies of other builds alone.
 */
class IndoorCellStore(
    private val cacheDir: File?,
    private val bundled: (fileName: String) -> String?,
    private val network: IndoorCellNetwork?,
    private val allowed: () -> Boolean = { true },
    private val now: () -> Long = System::currentTimeMillis,
    private val maxCellsInMemory: Int = MAX_CELLS_IN_MEMORY,
    private val build: String? = null,
) {
    /** How a network load ended. */
    enum class Fetch {
        /** The cell is in memory now. */
        LOADED,
        /** Every source was asked and none had it. Not cached; see [retryDelay]. */
        FAILED,
        /** It failed recently and nothing was asked this time. */
        COOLING,
        /** The remote switch is off, so nothing (or nothing further) was asked. */
        OFF,
    }

    private class Failure(val count: Int, val retryAt: Long)

    private val mutex = Mutex()
    /**
     * Decoded cells, least recently used first, at most [MAX_CELLS_IN_MEMORY]. The map reads
     * nine at a time (the centre and its neighbours); without a cap a long drive through a city
     * kept every cell it had crossed for the life of the app. A cell dropped here is still on
     * disk or in the bundle and loads again from there.
     */
    private val cache = object : LinkedHashMap<IndoorCell, List<IndoorFeature>>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<IndoorCell, List<IndoorFeature>>?): Boolean {
            val drop = size > maxCellsInMemory
            if (drop && eldest != null) stale.remove(eldest.key)
            return drop
        }
    }
    /** Cells held in [cache] from a disk copy past [MAX_CACHE_AGE_MS]: shown, and still due a refresh. */
    private val stale = HashSet<IndoorCell>()
    private val inFlight = HashMap<IndoorCell, CompletableDeferred<Fetch>>()
    /** Cells that failed, oldest failure first; see [trimFailures]. */
    private val failures = LinkedHashMap<IndoorCell, Failure>()
    /** At most this many cells are on the network at once, whoever asks. */
    private val gate = Semaphore(MAX_CONCURRENT)

    suspend fun cachedFeatures(cells: List<IndoorCell>): List<IndoorFeature> =
        mutex.withLock { cells.flatMap { cache[it].orEmpty() } }

    /** Asking counts as a use: the cells the map is over are the last to be dropped. */
    suspend fun hasLoaded(cell: IndoorCell): Boolean = mutex.withLock { cache[cell] != null }

    /** How many cells are held decoded, and how many failures are remembered. For tests. */
    internal suspend fun heldCounts(): Pair<Int, Int> = mutex.withLock { cache.size to failures.size }

    /** True when [cell] is in memory and not from an expired disk copy: there is nothing to refresh. */
    suspend fun isFresh(cell: IndoorCell): Boolean = mutex.withLock { cache[cell] != null && cell !in stale }

    /**
     * Loads a cell from memory, disk or the bundle, never the network, so it costs nothing and
     * works with the remote switch off. True when the cell is in memory afterwards. An expired
     * disk copy is loaded when there is nothing fresher; [isFresh] then answers false.
     */
    suspend fun loadStored(cell: IndoorCell): Boolean {
        if (hasLoaded(cell)) return true
        val (features, expired) = stored(cell) ?: return false
        mutex.withLock { if (cache.putIfAbsent(cell, features) == null && expired) stale.add(cell) }
        return true
    }

    /** Milliseconds until [cell] may be asked for again after a failure; 0 when it may be now. */
    suspend fun retryDelay(cell: IndoorCell): Long =
        mutex.withLock { failures[cell]?.let { (it.retryAt - now()).coerceAtLeast(0) } ?: 0 }

    /** True when a copy of [cell] was downloaded once and has since gone stale: it exists, so it is worth refreshing. */
    suspend fun hasExpiredCopy(cell: IndoorCell): Boolean = withContext(Dispatchers.IO) {
        cacheFile(cell)?.let { it.isFile && now() - it.lastModified() >= MAX_CACHE_AGE_MS } == true
    }

    /**
     * Loads a cell, from the network when it is stored nowhere or only as an expired copy. A
     * failure isn't cached, and starts a pause during which further calls return
     * [Fetch.COOLING] without asking anyone. An expired copy is in memory before the network
     * is asked and stays there when the network fails (or is switched off), so the result can
     * be [Fetch.FAILED] with the cell drawn all the same; a later call asks again.
     */
    suspend fun fetch(cell: IndoorCell): Fetch {
        if (loadStored(cell) && isFresh(cell)) return Fetch.LOADED
        if (network == null) return Fetch.FAILED
        // Switched off remotely: nothing is fetched, and it does not count as a failure.
        if (!allowed()) return Fetch.OFF
        var owner = false
        val running = mutex.withLock {
            if (cache.containsKey(cell) && cell !in stale) return Fetch.LOADED
            failures[cell]?.let { if (now() < it.retryAt) return Fetch.COOLING }
            inFlight[cell] ?: CompletableDeferred<Fetch>().also { inFlight[cell] = it; owner = true }
        }
        if (!owner) return running.await()
        var outcome = Fetch.FAILED
        var features: List<IndoorFeature>? = null
        var finished = false
        try {
            gate.withPermit {
                val downloaded = download(cell, network)
                features = downloaded
                outcome = when {
                    downloaded != null -> Fetch.LOADED
                    // Stopped by the switch part way: not a failure of the cell.
                    !allowed() -> Fetch.OFF
                    else -> Fetch.FAILED
                }
            }
            finished = true
        } finally {
            // Also on cancellation, so a second caller waiting on this fetch is never left hanging.
            withContext(NonCancellable) {
                mutex.withLock {
                    features?.let { cache[cell] = it; stale.remove(cell); failures.remove(cell) }
                    // A cancelled load says nothing about the cell, so it starts no pause.
                    if (finished && outcome == Fetch.FAILED) {
                        val time = now()
                        // A history whose pause ended more than [FAILURE_MEMORY_MS] ago is over:
                        // read before the trim below would have dropped it, its count would
                        // carry a cell nobody has asked about for an hour straight to a long pause.
                        val before = failures.remove(cell)?.takeIf { time - it.retryAt < FAILURE_MEMORY_MS }
                        val count = (before?.count ?: 0) + 1
                        failures[cell] = Failure(count, time + pauseAfter(count))
                        trimFailures(time)
                    }
                    inFlight.remove(cell)
                }
            }
            running.complete(outcome)
        }
        return outcome
    }

    /**
     * Keeps the failure history small. An entry whose pause ended more than [FAILURE_MEMORY_MS]
     * ago is forgotten: the count it carries only exists to lengthen the next pause, and after
     * that long the cell starts afresh. (It is not dropped the moment its pause ends, or a cell
     * that keeps failing would never get past the first, shortest pause.) Past
     * [MAX_FAILURES_REMEMBERED] the oldest failures go first. Called under [mutex].
     */
    private fun trimFailures(time: Long) {
        failures.values.removeAll { time - it.retryAt >= FAILURE_MEMORY_MS }
        val oldest = failures.keys.iterator()
        while (failures.size > MAX_FAILURES_REMEMBERED && oldest.hasNext()) {
            oldest.next()
            oldest.remove()
        }
    }

    /**
     * R2, then the site's copy, then each Overpass server. A published file that is missing,
     * fails or is not a whole cell moves on to the next source. The switch is asked again before
     * every request, so a load already under way when it flips sends nothing further.
     */
    private suspend fun download(cell: IndoorCell, network: IndoorCellNetwork): List<IndoorFeature>? {
        for (url in publishedUrls(cell)) {
            currentCoroutineContext().ensureActive()
            if (!allowed()) return null
            val text = network.published(url) ?: continue
            val features = parse(text) ?: continue
            Log.i(TAG, "Indoor cell ${cell.row},${cell.column}: ${features.size} published features")
            save(text, cell)
            return features
        }
        // The main Overpass server times out under load (504s); another instance answers instead.
        val query = overpassQuery(cell)
        for (endpoint in OVERPASS_ENDPOINTS) {
            currentCoroutineContext().ensureActive()
            if (!allowed()) return null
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

    /**
     * The disk copy if it is fresh, else the bundled copy, else the disk copy however old (the
     * second value is then true). Read and parsed off the main thread.
     */
    private suspend fun stored(cell: IndoorCell): Pair<List<IndoorFeature>, Boolean>? = withContext(Dispatchers.IO) {
        val file = cacheFile(cell)?.takeIf { it.isFile }
        val expired = file != null && now() - file.lastModified() >= MAX_CACHE_AGE_MS
        fun disk() = file?.let { runCatching { it.readText() }.getOrNull() }?.let { OverpassIndoorResponse.featuresOrNull(it) }
        if (!expired) disk()?.let { return@withContext it to false }
        runCatching { bundled(cell.fileName) }.getOrNull()?.let { OverpassIndoorResponse.featuresOrNull(it) }?.let { return@withContext it to false }
        if (expired) disk()?.let { it to true } else null
    }

    /** Only ever called on an IO thread: the first call may mark an earlier build's copies expired. */
    private fun cacheFile(cell: IndoorCell): File? = cacheDir?.let {
        otherBuildsExpired
        File(it, "$CACHE_FOLDER/${cell.row}_${cell.column}.json")
    }

    /**
     * Cells saved by another build came from what was published then (before R2, only the
     * venues the site built). Once per build they are all dated to the epoch, which makes them
     * expired copies: the bundle or a fresh download takes over, and until one does the old
     * plan is still there to draw. The build is remembered in a file beside them, so clearing
     * the cache starts over cleanly.
     */
    private val otherBuildsExpired: Unit by lazy { expireOtherBuilds() }

    private fun expireOtherBuilds() {
        val build = build ?: return
        val folder = cacheDir?.let { File(it, CACHE_FOLDER) } ?: return
        runCatching {
            val marker = File(folder, BUILD_MARKER)
            if (marker.isFile && marker.readText() == build) return
            folder.listFiles { file -> file.name.endsWith(".json") }?.forEach { if (!it.setLastModified(0)) it.delete() }
            folder.mkdirs()
            marker.writeText(build)
        }
    }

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
        const val MAX_CONCURRENT = 2
        /** Decoded cells kept in memory: the nine on screen several times over. */
        const val MAX_CELLS_IN_MEMORY = 32
        /** Failed cells remembered at once. */
        const val MAX_FAILURES_REMEMBERED = 64
        /** How long after its pause ended a failure is still counted toward the next pause. */
        const val FAILURE_MEMORY_MS = 3_600_000L

        /** The quick retries a load gets before its cell is left alone for minutes. */
        const val QUICK_RETRIES = 3

        /** How long a cell is left alone after its [failures]th failure in a row. */
        fun pauseAfter(failures: Int): Long = when {
            failures <= 0 -> 0
            failures < QUICK_RETRIES -> failures * 3_000L
            else -> (300_000L shl (failures - QUICK_RETRIES).coerceAtMost(3)).coerceAtMost(1_800_000L)
        }

        private const val CACHE_FOLDER = "IndoorMaps"
        /** Holds the build number the saved cells were last checked against. */
        private const val BUILD_MARKER = "build"

        /**
         * Every cell the iOS repo builds (`IndoorCells/`), on Cloudflare R2. `v1` is the file
         * format; there is no manifest, a cell is `indoor_<row>_<column>.json` under it. A cell
         * that was built and found empty is there too, as an answer with no elements.
         */
        const val R2_BASE_URL = "https://tiles.kovamaps.com/indoor/v1/"

        /** The older copy on the site, built nightly for the venues in the directory. Asked after R2. */
        const val PUBLISHED_BASE_URL = "https://kovamaps.com/indoor/"

        /** Where a cell is published, in the order asked: R2, then the site. Same as iOS. */
        fun publishedUrls(cell: IndoorCell): List<String> = listOf(R2_BASE_URL, PUBLISHED_BASE_URL).map { "$it${cell.fileName}.json" }

        /** The servers every Overpass caller in the app goes through, in the same order. */
        val OVERPASS_ENDPOINTS = com.kovamaps.android.data.net.Overpass.ENDPOINTS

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
            // `body`, not `tags`: with `tags` Overpass prints a relation without its members, so a
            // terminal or station mapped as a multipolygon came back with no outline at all.
            return "[out:json][timeout:25];(" + parts.joinToString("") { "$it$box;" } + ");out body geom;"
        }
    }
}
