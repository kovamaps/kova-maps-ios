package com.kovamaps.android.data.transit

import com.kovamaps.android.data.model.LatLng
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.net.URLEncoder

/** A line ready to draw: who it is, its colour and where it runs. Built once per line. */
data class TransitPolyline(val key: String, val color: Int, val points: List<LatLng>)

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
 * Rows are read with the anon key (no sign-in), a square at a time. A square that has been
 * loaded stays in memory; its reply also sits on disk for a week, so a city already looked at
 * costs nothing and still draws with no signal. Nothing here throws: a failed square is left
 * alone for half a minute and whatever is already drawn stays drawn.
 *
 * @param baseUrl the Supabase project URL ("https://xyz.supabase.co"), or null when unconfigured.
 * @param fetch GET a URL with headers and return the body, throwing on any failure.
 * @param allowed the remote switch. While it answers false nothing is fetched and nothing shows.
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

    private class RailSquare(val stops: List<TransitStop>, val lines: List<TransitPolyline>)

    private val lock = Any()
    private val railCells = HashMap<TransitNetwork.Cell, RailSquare>()
    private val busCells = LinkedHashMap<TransitNetwork.Cell, List<TransitStop>>()
    private val loading = HashSet<TransitNetwork.Cell>()
    private val failedAt = HashMap<TransitNetwork.Cell, Long>()
    private var shownRailCell: TransitNetwork.Cell? = null
    private var shownBusCell: TransitNetwork.Cell? = null
    /** The squares the camera last asked for, so a reply that arrives after it left is kept but not shown. */
    private var wantedRailCell: TransitNetwork.Cell? = null
    private var wantedBusCell: TransitNetwork.Cell? = null
    /**
     * One object per unique pair. A line crosses several squares and each square's reply carries
     * it again; held by (agency, line_id) it is one polyline however many squares mention it.
     */
    private val linesByKey = HashMap<String, TransitPolyline>()
    @Volatile private var pruned = false

    val isConfigured: Boolean get() = baseUrl != null && anonKey.isNotBlank()

    /** Call on every camera change. [enabled] is whether the Transit map is on and browsing. */
    fun cameraChanged(center: LatLng, distance: Double, enabled: Boolean) {
        synchronized(lock) { cameraChangedLocked(center, distance, enabled) }
    }

    private fun cameraChangedLocked(center: LatLng, distance: Double, enabled: Boolean) {
        if (!enabled || !allowed() || TransitRegion.isWithinNYC(center)) {
            clear()
            return
        }
        if (distance <= TransitNetwork.LINE_MAX_CAMERA_DISTANCE) {
            val cell = TransitNetwork.Cell.of(center, TransitNetwork.RAIL_CELL_SIZE)
            wantedRailCell = cell
            val loaded = railCells[cell]
            if (loaded == null) loadRail(cell)
            else if (shownRailCell != cell) showRail(cell, loaded)
        } else {
            wantedRailCell = null
            shownRailCell = null
            update { it.copy(stations = emptyList(), lines = emptyList()) }
        }

        if (distance <= TransitNetwork.BUS_STOP_MAX_CAMERA_DISTANCE) {
            val cell = TransitNetwork.Cell.of(center, TransitNetwork.BUS_CELL_SIZE)
            wantedBusCell = cell
            val loaded = busCells[cell]
            if (loaded == null) loadBuses(cell)
            else if (shownBusCell != cell) {
                shownBusCell = cell
                update { it.copy(busStops = loaded) }
            }
        } else {
            wantedBusCell = null
            shownBusCell = null
            update { it.copy(busStops = emptyList()) }
        }
    }

    private fun clear() {
        wantedRailCell = null
        wantedBusCell = null
        shownRailCell = null
        shownBusCell = null
        update { RegionalTransit.EMPTY }
    }

    /** Publishes only a real change, so an idle camera doesn't wake anyone. */
    private inline fun update(change: (RegionalTransit) -> RegionalTransit) {
        val next = change(_state.value)
        if (next != _state.value) _state.value = next
    }

    private fun showRail(cell: TransitNetwork.Cell, square: RailSquare) {
        shownRailCell = cell
        update { it.copy(stations = square.stops, lines = square.lines) }
    }

    private fun canLoad(cell: TransitNetwork.Cell): Boolean {
        if (!isConfigured || cell in loading) return false
        val failed = failedAt[cell]
        return failed == null || now() - failed >= RETRY_AFTER_MS
    }

    private fun loadRail(cell: TransitNetwork.Cell) {
        if (!canLoad(cell)) return
        loading.add(cell)
        scope.launch {
            val stops = async { rows("transit_stops", TransitNetwork.stopsQuery(cell, buses = false), "rail-stops-${cell.fileKey}", TransitNetwork::parseStops) }
            val lines = async { rows("transit_lines", TransitNetwork.linesQuery(cell), "lines-${cell.fileKey}", TransitNetwork::parseLines) }
            val loadedStops = stops.await()
            val loadedLines = lines.await()
            synchronized(lock) {
                loading.remove(cell)
                if (loadedStops == null || loadedLines == null) {
                    failedAt[cell] = now()
                    return@synchronized
                }
                failedAt.remove(cell)
                val polylines = loadedLines.map { line ->
                    linesByKey.getOrPut(line.key) { TransitPolyline(line.key, TransitColors.line(line.color, line.mode), line.coordinates) }
                }
                val square = RailSquare(loadedStops, polylines)
                railCells[cell] = square
                // Shown now rather than on the next camera change, so a still map fills in too.
                if (wantedRailCell == cell) showRail(cell, square)
            }
        }
    }

    private fun loadBuses(cell: TransitNetwork.Cell) {
        if (!canLoad(cell)) return
        loading.add(cell)
        scope.launch {
            val stops = rows("transit_stops", TransitNetwork.stopsQuery(cell, buses = true), "bus-stops-${cell.fileKey}", TransitNetwork::parseStops)
            synchronized(lock) {
                loading.remove(cell)
                if (stops == null) {
                    failedAt[cell] = now()
                    return@synchronized
                }
                failedAt.remove(cell)
                busCells[cell] = stops
                // A drive across a city would otherwise hold every square it passed through.
                while (busCells.size > BUS_CELL_LIMIT) {
                    val oldest = busCells.keys.first { it != cell }
                    busCells.remove(oldest)
                    if (shownBusCell == oldest) shownBusCell = null
                }
                if (wantedBusCell == cell) {
                    shownBusCell = cell
                    update { it.copy(busStops = stops) }
                }
            }
        }
    }

    internal fun url(table: String, query: List<Pair<String, String>>): String =
        baseUrl!!.trimEnd('/') + "/rest/v1/" + table + "?" +
            query.joinToString("&") { (name, value) -> name + "=" + URLEncoder.encode(value, "UTF-8") }

    /**
     * One square of one table: fresh from disk if we have it, else the network, else whatever
     * old copy is on disk. Null means nothing could be had, and is never cached.
     */
    private suspend fun <T> rows(table: String, query: List<Pair<String, String>>, name: String, parse: (String) -> List<T>): List<T>? =
        withContext(io) {
            prune()
            val file = cacheDir?.let { File(it, "$CACHE_VERSION-$name.json") }
            val age = file?.takeIf { it.exists() }?.let { now() - it.lastModified() }
            if (file != null && age != null && age < FRESH_MS) {
                runCatching { parse(file.readText()) }.getOrNull()?.let { return@withContext it }
            }
            // The switch is read again here: it may have been turned off since the camera asked.
            if (!isConfigured || !allowed()) return@withContext null
            try {
                val text = fetch(url(table, query), mapOf("apikey" to anonKey, "Authorization" to "Bearer $anonKey"))
                val parsed = parse(text)
                if (file != null) runCatching {
                    file.parentFile?.mkdirs()
                    val partial = File(file.path + ".part")
                    partial.writeText(text)
                    if (!partial.renameTo(file)) partial.delete()
                }
                parsed
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // No signal, the database is down, or it answered with something unreadable:
                // last month's stops beat an empty map.
                if (file != null && age != null && age < RETENTION_MS) runCatching { parse(file.readText()) }.getOrNull() else null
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
        /** Bus-stop squares kept in memory. */
        const val BUS_CELL_LIMIT = 24
        /** A square that failed to load is left alone this long before the next try. */
        const val RETRY_AFTER_MS = 30_000L
        /** A square changes when an agency republishes its timetable, a few times a year. */
        const val FRESH_MS = 7L * 24 * 3600 * 1000
        const val RETENTION_MS = 60L * 24 * 3600 * 1000
        /** Bump when the selected columns change, so old replies are not read as the new shape. */
        private const val CACHE_VERSION = "v1"
    }
}
