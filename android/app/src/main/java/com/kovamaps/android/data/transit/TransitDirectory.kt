package com.kovamaps.android.data.transit

import com.kovamaps.android.data.model.LatLng
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import java.io.File
import java.net.URLEncoder

/**
 * A line ready to draw: who it is, its colour and where it runs. Built once per line.
 *
 * [runs] are its stretches, each drawn as its own polyline and never joined to the next: a path
 * with a point missing from its middle is two stretches with a gap, not one with a made-up segment.
 */
data class TransitPolyline(val key: String, val color: Int, val runs: List<List<LatLng>>)

/** What the database has given us for the part of the world the map is looking at. */
data class RegionalTransit(
    val stations: List<TransitStop> = emptyList(),
    val busStops: List<TransitStop> = emptyList(),
    val lines: List<TransitPolyline> = emptyList(),
) {
    companion object { val EMPTY = RegionalTransit() }
}

/**
 * Transit outside New York, from our own database: stations, bus stops and rail lines for
 * whichever part of the country the Transit map is looking at. A port of iOS's
 * `TransitDirectory`; docs/TRANSIT.md is the contract.
 *
 * Rows are read with the anon key (no sign-in), a square at a time, and the three kinds of row
 * (stations, lines, bus stops) are loaded and shown independently, so one failing never holds
 * back another. A square that has been loaded stays in memory (the most recently used few of
 * each kind); its reply also sits on disk for a week, so a city already looked at costs nothing
 * and still draws with no signal. Nothing here throws.
 *
 * When requests are made:
 *  - only for the squares within reach of what is drawn (the one the camera is over and any
 *    neighbour the draw radius crosses into), and only once the camera has settled or the same
 *    squares have been wanted for [DWELL_MS]; a fling across a state asks for nothing on the way;
 *  - never for a square out of reach: its load is cancelled, and demand is checked again just
 *    before the GET and before anything is shown;
 *  - a square with more rows than one request returns is read page by page, up to
 *    [TransitNetwork.MAX_PAGES]; one still cut off after that is asked for again after
 *    [PARTIAL_FRESH_MS] instead of being kept for a week as though it were whole;
 *  - at most [MAX_CONCURRENT_REQUESTS] at a time;
 *  - a square that failed is left alone for [RETRY_AFTER_MS] and then, if the camera is still
 *    over it, tried again without waiting for the map to move;
 *  - a square held in memory from a copy older than [FRESH_MS] is shown and refreshed.
 *
 * What is shown is every wanted square that is held, merged, with a stop or line that two
 * squares both carry shown once.
 *
 * @param baseUrl the Supabase project URL ("https://xyz.supabase.co"), or null when unconfigured.
 * @param fetch GET a URL with headers and return the body, throwing on any failure.
 * @param allowed the remote switch. It stops network requests and nothing else: squares already
 *   in memory or on disk keep drawing while it answers false. Read again just before each GET.
 */
class TransitDirectory(
    private val baseUrl: String?,
    private val anonKey: String,
    private val fetch: suspend (url: String, headers: Map<String, String>) -> String,
    private val cacheDir: File?,
    private val scope: CoroutineScope,
    private val allowed: () -> Boolean = { true },
    private val now: () -> Long = System::currentTimeMillis,
    private val io: CoroutineDispatcher = Dispatchers.IO,
) {
    private val _state = MutableStateFlow(RegionalTransit.EMPTY)
    val state: StateFlow<RegionalTransit> = _state.asStateFlow()

    private val lock = Any()
    private val gate = Semaphore(MAX_CONCURRENT_REQUESTS)
    /**
     * One object per unique pair. A line crosses several squares and each square's reply carries
     * it again; held by (agency, line_id) it is one polyline however many squares mention it.
     * Holds only lines some square in memory still uses.
     */
    private val linesByKey = HashMap<String, TransitPolyline>()
    /** When the reply each held line came from was fetched, so an older reply never replaces it. */
    private val lineAsOf = HashMap<String, Long>()
    @Volatile private var pruned = false

    private val railStops = Squares(
        "transit_stops", "rail-stops", RAIL_CELL_LIMIT, TransitNetwork.STOPS_LIMIT, { TransitNetwork.stopsQuery(it, buses = false) }, TransitNetwork::stopsPage,
        adopt = { rows, _ -> rows }, key = { it.key }, show = { rows -> update { it.copy(stations = rows) } },
    )
    private val railLines: Squares<TransitLine, TransitPolyline> = Squares(
        "transit_lines", "lines", RAIL_CELL_LIMIT, TransitNetwork.LINES_LIMIT, TransitNetwork::linesQuery, TransitNetwork::linesPage,
        adopt = ::intern, key = { it.key }, show = { rows -> update { it.copy(lines = rows) } }, trimmed = ::forgetUnusedLines,
    )
    private val busStops = Squares(
        "transit_stops", "bus-stops", BUS_CELL_LIMIT, TransitNetwork.STOPS_LIMIT, { TransitNetwork.stopsQuery(it, buses = true) }, TransitNetwork::stopsPage,
        adopt = { rows, _ -> rows }, key = { it.key }, show = { rows -> update { it.copy(busStops = rows) } },
    )

    val isConfigured: Boolean get() = baseUrl != null && anonKey.isNotBlank()

    /**
     * Call on every camera change; cheap when nothing is needed.
     *
     * @param enabled whether the Transit map is on and browsing. False puts everything away and
     *   cancels every load and timer.
     * @param settled whether the camera has come to rest. While it is moving a square is asked
     *   for only after the camera has stayed in it for [DWELL_MS].
     */
    fun cameraChanged(center: LatLng, distance: Double, enabled: Boolean, settled: Boolean = true) {
        synchronized(lock) {
            if (!enabled || TransitRegion.isWithinNYC(center)) {
                releaseLocked()
                return
            }
            // Every square the draw radius reaches, not only the one under the camera: a station
            // just across a square's edge is as much on the map as one on this side of it.
            // Stations stop being drawn past [TransitNetwork.STATION_MAX_CAMERA_DISTANCE], so
            // the reach stops growing there; lines further out come from the squares it covers.
            val railCells = if (distance <= TransitNetwork.LINE_MAX_CAMERA_DISTANCE) {
                val radius = TransitNetwork.stationRadius(minOf(distance, TransitNetwork.STATION_MAX_CAMERA_DISTANCE))
                TransitNetwork.Cell.covering(center, radius, TransitNetwork.RAIL_CELL_SIZE, RAIL_CELL_LIMIT)
            } else emptyList()
            railStops.want(railCells, settled)
            railLines.want(railCells, settled)
            busStops.want(
                if (distance <= TransitNetwork.BUS_STOP_MAX_CAMERA_DISTANCE) {
                    TransitNetwork.Cell.covering(center, TransitNetwork.busStopRadius(distance), TransitNetwork.BUS_CELL_SIZE, BUS_CELL_LIMIT)
                } else emptyList(),
                settled,
            )
        }
    }

    /** The map went away or stopped showing transit: nothing is wanted, so nothing keeps running. */
    fun release() {
        synchronized(lock) { releaseLocked() }
    }

    private fun releaseLocked() {
        railStops.release()
        railLines.release()
        busStops.release()
    }

    /** Publishes only a real change, so an idle camera doesn't wake anyone. */
    private inline fun update(change: (RegionalTransit) -> RegionalTransit) {
        val next = change(_state.value)
        if (next != _state.value) _state.value = next
    }

    /** Runs [block] under the lock after [ms], unless cancelled first. */
    private fun later(ms: Long, block: () -> Unit): Job = scope.launch {
        delay(ms)
        synchronized(lock) { if (isActive) block() }
    }

    /**
     * The drawable form of a reply's lines, fetched at [asOf]. A line already held is reused, so
     * it stays one object; one whose colour or path has changed since replaces the old everywhere
     * it is held, but only when this reply is at least as recent as the one the held line came
     * from. A square read from a copy on disk can be weeks older than a neighbour refreshed a
     * moment ago, and its idea of a shared line must not undo the newer one.
     */
    private fun intern(lines: List<TransitLine>, asOf: Long): List<TransitPolyline> {
        val replaced = HashMap<String, TransitPolyline>()
        val result = lines.map { line ->
            val made = TransitPolyline(line.key, TransitColors.line(line.color, line.mode), line.runs)
            val held = linesByKey[line.key]
            val heldAsOf = lineAsOf[line.key]
            when {
                held == null -> {
                    linesByKey[line.key] = made
                    lineAsOf[line.key] = asOf
                    made
                }
                held == made -> {
                    if (heldAsOf == null || asOf > heldAsOf) lineAsOf[line.key] = asOf
                    held
                }
                heldAsOf != null && asOf < heldAsOf -> held
                else -> {
                    linesByKey[line.key] = made
                    lineAsOf[line.key] = asOf
                    replaced[line.key] = made
                    made
                }
            }
        }
        if (replaced.isNotEmpty()) railLines.rewrite { rows ->
            if (rows.none { it.key in replaced }) rows else rows.map { replaced[it.key] ?: it }
        }
        return result
    }

    private fun forgetUnusedLines() {
        val used = HashSet<String>()
        railLines.forEachHeld { rows -> rows.forEach { used.add(it.key) } }
        linesByKey.keys.retainAll(used)
        lineAsOf.keys.retainAll(used)
    }

    /**
     * One kind of row, square by square: what is held in memory, which squares the camera wants
     * (every one the draw radius reaches, the one under the camera first), and the loads and
     * retry timers that serve them, one per square, with one dwell timer for the set. What is
     * shown is the wanted squares that are held, put together with each row once. Every member
     * is used under [lock]. [R] is a row as parsed, [T] the form it is kept and shown in.
     */
    private inner class Squares<R, T>(
        private val table: String,
        private val fileName: String,
        private val limit: Int,
        /** Rows per request; a reply this long is followed by a request for the next page. */
        private val pageSize: Int,
        private val query: (TransitNetwork.Cell) -> List<Pair<String, String>>,
        private val parse: (String) -> TransitNetwork.Page<R>,
        /** The rows in the form they are kept in; the second argument is when they were fetched. */
        private val adopt: (List<R>, Long) -> List<T>,
        /** A row's lasting identity: a row two squares (or two pages) both carry is shown once. */
        private val key: (T) -> String,
        private val show: (List<T>) -> Unit,
        private val trimmed: () -> Unit = {},
    ) {
        private inner class Entry(
            val rows: List<T>,
            /** When the data was fetched. */
            val asOf: Long,
            /** How long after [asOf] it needs no refresh: [FRESH_MS], or less when it is not the whole square. */
            val freshFor: Long,
        )

        /** Least recently used first. */
        private val held = LinkedHashMap<TransitNetwork.Cell, Entry>(16, 0.75f, true)
        private val failedAt = LinkedHashMap<TransitNetwork.Cell, Long>()
        private var wanted: List<TransitNetwork.Cell> = emptyList()
        private var shown: List<Entry> = emptyList()
        private val loads = HashMap<TransitNetwork.Cell, Job>()
        private val retries = HashMap<TransitNetwork.Cell, Job>()
        private var dwell: Job? = null
        /** Wanted squares that had nothing in memory or on disk while the switch was off, so they are not looked up on every frame. */
        private val emptyWhileOff = HashSet<TransitNetwork.Cell>()

        fun want(cells: List<TransitNetwork.Cell>, settled: Boolean) {
            if (cells.isEmpty()) {
                release()
                return
            }
            if (cells != wanted) {
                // The camera left a square: its load and timers are of no use to anyone. A
                // square still wanted keeps its load.
                val keep = cells.toSet()
                loads.keys.filter { it !in keep }.forEach { loads.remove(it)?.cancel() }
                retries.keys.filter { it !in keep }.forEach { retries.remove(it)?.cancel() }
                emptyWhileOff.retainAll(keep)
                dwell?.cancel()
                dwell = null
                wanted = cells
            }
            refresh()
            // Missing, or shown from an old copy: (re)load it, once the camera means to stay.
            val needed = needed()
            if (needed.isEmpty()) return
            if (settled) {
                dwell?.cancel()
                dwell = null
                needed.forEach { start(it, force = false) }
            } else if (dwell == null && needed.any { it !in loads }) {
                dwell = later(DWELL_MS) {
                    dwell = null
                    needed().forEach { start(it, force = false) }
                }
            }
        }

        private fun needed(): List<TransitNetwork.Cell> = wanted.filter { cell ->
            val entry = held[cell]
            entry == null || now() - entry.asOf >= entry.freshFor
        }

        /**
         * Shows the wanted squares that are held, as one list. With none of them held yet, what
         * was drawn stays until something arrives to replace it.
         */
        private fun refresh() {
            val entries = wanted.mapNotNull { held[it] }
            if (entries.isEmpty()) return
            if (entries.size == shown.size && entries.indices.all { entries[it] === shown[it] }) return
            shown = entries
            show(if (entries.size == 1) entries[0].rows else entries.flatMap { it.rows }.distinctBy(key))
        }

        fun release() {
            stopWork()
            wanted = emptyList()
            shown = emptyList()
            emptyWhileOff.clear()
            show(emptyList())
        }

        private fun stopWork() {
            loads.values.forEach { it.cancel() }
            loads.clear()
            retries.values.forEach { it.cancel() }
            retries.clear()
            dwell?.cancel()
            dwell = null
        }

        private fun start(cell: TransitNetwork.Cell, force: Boolean) {
            if (!isConfigured || loads.containsKey(cell)) return
            // Switched off, all that could be had is the copy on disk, and that has been looked at.
            if (!allowed() && (held.containsKey(cell) || cell in emptyWhileOff)) return
            val failed = failedAt[cell]
            if (!force && failed != null) {
                val wait = RETRY_AFTER_MS - (now() - failed)
                if (wait > 0) {
                    retryAfter(cell, wait.coerceAtMost(RETRY_AFTER_MS))
                    return
                }
            }
            // Lazy, so the load is on record before the body can finish (it runs inline on an unconfined scope).
            val job = scope.launch(start = CoroutineStart.LAZY) {
                val reply = rows(table, query(cell), pageSize, "$fileName-${cell.fileKey}", parse) { synchronized(lock) { cell in wanted } }
                val self = coroutineContext.job
                synchronized(lock) { finished(cell, reply, self) }
            }
            loads[cell] = job
            job.start()
        }

        /** A wanted square is tried again when its cooldown ends, with the map standing still. */
        private fun retryAfter(cell: TransitNetwork.Cell, wait: Long) {
            if (retries.containsKey(cell)) return
            retries[cell] = later(wait) {
                retries.remove(cell)
                if (cell in wanted) start(cell, force = true)
            }
        }

        private fun finished(cell: TransitNetwork.Cell, reply: Reply<R>, job: Job) {
            // Cancelled or superseded while it waited for the lock: the camera has moved on.
            if (loads[cell] !== job || cell !in wanted) return
            loads.remove(cell)
            when (reply.outcome) {
                Outcome.UNWANTED -> return
                Outcome.LOADED -> failedAt.remove(cell)
                // The switch being off is not a failure: nothing to cool down from, nothing to retry.
                Outcome.SWITCHED_OFF -> if (reply.rows == null) emptyWhileOff.add(cell)
                Outcome.FAILED -> {
                    val time = now()
                    failedAt.values.removeAll { time - it >= RETRY_AFTER_MS }
                    failedAt.remove(cell)
                    failedAt[cell] = time
                    while (failedAt.size > FAILED_CELL_LIMIT) failedAt.remove(failedAt.keys.first())
                    retryAfter(cell, RETRY_AFTER_MS)
                }
            }
            if (reply.outcome != Outcome.SWITCHED_OFF) emptyWhileOff.remove(cell)
            val rows = reply.rows ?: return
            // An old copy never replaces what is already held; that is the same copy or a newer one.
            if (reply.outcome != Outcome.LOADED && held.containsKey(cell)) return
            held[cell] = Entry(adopt(rows, reply.asOf).distinctBy(key), reply.asOf, if (reply.complete) FRESH_MS else PARTIAL_FRESH_MS)
            // A drive across a city would otherwise hold every square it passed through. The
            // squares on the map are never the ones let go.
            while (held.size > limit) held.remove(held.keys.firstOrNull { it !in wanted } ?: break)
            trimmed()
            refresh()
        }

        fun forEachHeld(action: (List<T>) -> Unit) = held.values.forEach { action(it.rows) }

        /** Swaps rows in the squares held; a square whose rows changed is shown afresh when next wanted. */
        fun rewrite(change: (List<T>) -> List<T>) {
            for (slot in held.entries) {
                val next = change(slot.value.rows)
                if (next !== slot.value.rows) slot.setValue(Entry(next, slot.value.asOf, slot.value.freshFor))
            }
        }
    }

    internal fun url(table: String, query: List<Pair<String, String>>): String =
        baseUrl!!.trimEnd('/') + "/rest/v1/" + table + "?" +
            query.joinToString("&") { (name, value) -> name + "=" + URLEncoder.encode(value, "UTF-8") }

    private enum class Outcome { LOADED, FAILED, SWITCHED_OFF, UNWANTED }

    /**
     * [rows] null means nothing could be had. [asOf] is when the rows were fetched. [complete]
     * is false when the square has more rows than were read.
     */
    private class Reply<R>(val rows: List<R>?, val asOf: Long, val outcome: Outcome, val complete: Boolean = true)

    /**
     * One square of one table: fresh from disk if we have it, else the network, else whatever
     * old copy is on disk. The network is used only while [wanted] still answers true and the
     * switch is on, both read again once a request slot is free. Nothing unreadable is cached:
     * [parse] throws for a reply that is not a list of rows, and for one that has rows of which
     * none can be used (see [TransitNetwork.UnusableReply]). That is a failure like any other,
     * so the copy on disk is left as it is and the square waits out its cooldown; only a real
     * `[]` is kept as "nothing here".
     */
    private suspend fun <R> rows(
        table: String, query: List<Pair<String, String>>, pageSize: Int, name: String,
        parse: (String) -> TransitNetwork.Page<R>, wanted: () -> Boolean,
    ): Reply<R> =
        withContext(io) {
            prune()
            val file = cacheDir?.let { File(it, "$CACHE_VERSION-$name.json") }
            val modified = file?.takeIf { it.exists() }?.lastModified()
            val age = modified?.let { now() - it }
            // A copy holding as many rows as are ever read was cut off: there may be more.
            val whole = pageSize * TransitNetwork.MAX_PAGES
            if (file != null && modified != null && age != null && age < FRESH_MS) {
                runCatching { parse(file.readText()) }.getOrNull()?.let { page ->
                    val complete = page.elements.size < whole
                    if (complete || age < PARTIAL_FRESH_MS) return@withContext Reply(page.rows, modified, Outcome.LOADED, complete)
                }
            }
            // No signal, the database is down, it answered with something unreadable, or the
            // switch is off: last month's stops beat an empty map.
            fun old(outcome: Outcome): Reply<R> {
                val page = if (file != null && age != null && age < RETENTION_MS) runCatching { parse(file.readText()) }.getOrNull() else null
                return Reply(page?.rows, modified ?: 0L, outcome, page == null || page.elements.size < whole)
            }
            if (!wanted()) return@withContext Reply(null, 0L, Outcome.UNWANTED)
            if (!allowed()) return@withContext old(Outcome.SWITCHED_OFF)
            gate.withPermit {
                // Read again here: the camera may have left, or the switch been turned off, while this waited.
                if (!wanted()) return@withContext Reply(null, 0L, Outcome.UNWANTED)
                if (!allowed()) return@withContext old(Outcome.SWITCHED_OFF)
                try {
                    val headers = mapOf("apikey" to anonKey, "Authorization" to "Bearer $anonKey")
                    val rows = ArrayList<R>()
                    val elements = ArrayList<JsonElement>()
                    var text = ""
                    var pages = 0
                    var complete = false
                    // A full page is not known to be the whole square: read on from where it
                    // stopped (the query is ordered, so the pages do not overlap or skip).
                    while (pages < TransitNetwork.MAX_PAGES) {
                        if (pages > 0) {
                            if (!wanted()) return@withContext Reply(null, 0L, Outcome.UNWANTED)
                            if (!allowed()) return@withContext old(Outcome.SWITCHED_OFF)
                        }
                        text = fetch(url(table, if (pages == 0) query else query + ("offset" to (pages * pageSize).toString())), headers)
                        val page = parse(text)
                        rows += page.rows
                        elements += page.elements
                        pages++
                        if (page.elements.size < pageSize) {
                            complete = true
                            break
                        }
                    }
                    if (file != null) runCatching {
                        file.parentFile?.mkdirs()
                        val partial = File(file.path + ".part")
                        partial.writeText(if (pages == 1) text else JsonArray(elements).toString())
                        if (!partial.renameTo(file)) partial.delete()
                    }
                    Reply(rows, now(), Outcome.LOADED, complete)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    old(Outcome.FAILED)
                }
            }
        }

    /** Once per launch, drop replies too old to be worth showing even with no signal. */
    private fun prune() {
        if (pruned) return
        pruned = true
        runCatching {
            cacheDir?.listFiles()?.forEach { file ->
                if (now() - file.lastModified() > RETENTION_MS || !file.name.startsWith("$CACHE_VERSION-")) file.delete()
            }
        }
    }

    companion object {
        /** Bus-stop squares kept in memory (about two kilometres a side each). */
        const val BUS_CELL_LIMIT = 24
        /**
         * Station squares, and line squares, kept in memory (a degree a side each). Also the most
         * wanted at once: far enough north a degree of longitude is short, and the reach of
         * what is drawn crosses several.
         */
        const val RAIL_CELL_LIMIT = 12
        /** Failed squares remembered per kind; older ones are simply free to be tried again. */
        const val FAILED_CELL_LIMIT = 32
        /** A moving camera has to stay in one square this long before the square is asked for. */
        const val DWELL_MS = 300L
        /** GETs in flight at once, across all three kinds. */
        const val MAX_CONCURRENT_REQUESTS = 3
        /** A square that failed to load is left alone this long before the next try. */
        const val RETRY_AFTER_MS = 30_000L
        /** A square changes when an agency republishes its timetable, a few times a year. */
        const val FRESH_MS = 7L * 24 * 3600 * 1000
        /** A square that was cut off (more rows than were read) is asked for again this soon. */
        const val PARTIAL_FRESH_MS = 3600L * 1000
        const val RETENTION_MS = 60L * 24 * 3600 * 1000
        /**
         * Bump when the selected columns change, so old replies are not read as the new shape.
         * v2: v1 replies were one unordered page, kept as the whole square even when cut off.
         */
        private const val CACHE_VERSION = "v2"
    }
}
