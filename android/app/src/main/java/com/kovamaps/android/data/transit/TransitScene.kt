package com.kovamaps.android.data.transit

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.launch
import java.io.InputStream
import kotlin.math.max

/** A coloured roundel or route tag beside a stop: "A" on MTA blue, "M15" on bus blue. */
data class TransitBadge(val text: String, val color: Int, val darkText: Boolean = false)

enum class TransitDotKind { SUBWAY_STATION, REGIONAL_STATION, BUS_STOP, BULLETS }

/**
 * One marker of the overlay. Everything the drawing needs and nothing else, so two dots that
 * would look the same compare equal and the map leaves the marker alone.
 */
data class TransitDot(
    /** Stable across camera changes and across imports: the MTA stop id or "agency:stop_id". */
    val key: String,
    val kind: TransitDotKind,
    val position: LatLng,
    val name: String,
    val showsName: Boolean,
    val badges: List<TransitBadge> = emptyList(),
    /** rail, metro, tram, ferry or bus; picks the pictogram of a regional station. */
    val mode: String = "",
    /** Spoken by TalkBack and shown when the dot is tapped. */
    val description: String = "",
)

/** Everything the Transit map draws for one camera position. Immutable, so comparing is cheap. */
data class TransitScene(
    val subwayLines: List<TransitPolyline> = emptyList(),
    val regionalLines: List<TransitPolyline> = emptyList(),
    val lineWidthDp: Float = 2.5f,
    val bullets: List<TransitDot> = emptyList(),
    val stations: List<TransitDot> = emptyList(),
    val busStops: List<TransitDot> = emptyList(),
) {
    val isEmpty: Boolean
        get() = subwayLines.isEmpty() && regionalLines.isEmpty() && bullets.isEmpty() && stations.isEmpty() && busStops.isEmpty()

    companion object { val EMPTY = TransitScene() }
}

/**
 * Whether the whole-network overlay should be on the map right now.
 *
 * The Transit map is a browsing control: the network shows while you look around and is put
 * away the moment you look at something specific, so a route you picked is the brightest thing
 * on screen instead of disappearing into the system it runs on.
 */
data class TransitOverlayVisibility(
    val modeShowsTransit: Boolean,
    /** A route is being previewed. */
    val hasDirections: Boolean = false,
    /** Turn-by-turn is running. */
    val isNavigating: Boolean = false,
    /** A place is pinned and its card is up. */
    val hasSelectedPlace: Boolean = false,
    /** A category like "Restaurants" is filling the map with its own pins. */
    val isBrowsingCategory: Boolean = false,
) {
    val drawsSystemwideTransit: Boolean
        get() = modeShowsTransit && !hasDirections && !isNavigating && !hasSelectedPlace && !isBrowsingCategory
}

/** What to draw for a camera, given what is loaded. Pure, so every threshold and cap is tested. */
object TransitPlanner {
    /** New York's lines, roundels and stations are needed here: load the two small files. */
    fun wantsMtaRail(center: LatLng, distance: Double): Boolean =
        TransitRegion.drawsSubwayLines(center) && distance < TransitNetwork.SUBWAY_LINE_MAX_CAMERA_DISTANCE

    /** New York's bus stops are needed here: load the large file. */
    fun wantsMtaBuses(center: LatLng, distance: Double): Boolean =
        TransitRegion.drawsSubwayLines(center) && distance < TransitNetwork.BUS_STOP_MAX_CAMERA_DISTANCE

    fun scene(center: LatLng, distance: Double, rail: MtaRail?, buses: MtaBuses?, regional: RegionalTransit): TransitScene {
        val drawsSubway = rail != null && wantsMtaRail(center, distance)

        val bullets = if (drawsSubway && distance < TransitNetwork.SUBWAY_BULLET_MAX_CAMERA_DISTANCE) {
            val radius = max(distance, 1_000.0) * 0.8
            TransitNetwork.nearest(rail!!.bulletIndex.within(radius, center), center, radius, TransitNetwork.MAX_SUBWAY_BULLETS_DRAWN) { it.coordinate }
                .map { cluster ->
                    val badges = badges(cluster.lines, rail)
                    TransitDot(
                        "bullets:${cluster.id}", TransitDotKind.BULLETS, cluster.coordinate, "", showsName = false, badges = badges,
                        // A roundel is a picture of a letter; this is what TalkBack and a tap say.
                        description = badges.joinToString(", ") { it.text } + if (badges.size == 1) " train" else " trains",
                    )
                }
        } else emptyList()

        // Each source's stops in reach, every one of them: nothing is cut until the two
        // sources have been put together and the stops both carry are down to one. Cutting
        // each to the cap first let a repeat take a place and push a nearer stop off the map.

        // Stations come in later than the lines: at the zoom where you're reading street names,
        // not the one where you're seeing the system.
        val subwayStations = if (rail != null && distance < TransitNetwork.SUBWAY_STATION_MAX_CAMERA_DISTANCE) {
            val radius = max(700.0, distance * 0.65)
            candidates(rail.stationIndex.within(radius, center), center, radius, { "subway:${it.id}" }, { it.name }, { it.coordinate }) { station, key ->
                TransitDot(
                    key, TransitDotKind.SUBWAY_STATION, station.coordinate, station.name, showsName = true,
                    badges = badges(station.lines, rail),
                    description = "${station.name} station, ${station.lines.joinToString(", ")} trains",
                )
            }
        } else emptyList()

        val regionalStations = if (distance <= TransitNetwork.STATION_MAX_CAMERA_DISTANCE) {
            candidates(regional.stations, center, TransitNetwork.stationRadius(distance), { "station:${it.key}" }, { it.name }, { it.coordinate }) { stop, key ->
                TransitDot(
                    key, TransitDotKind.REGIONAL_STATION, stop.coordinate, stop.name,
                    showsName = distance < TransitNetwork.STATION_NAME_MAX_CAMERA_DISTANCE, mode = stop.mode,
                    description = listOf("${stop.name} station", stop.agencyName, stop.routes.joinToString(", ")).filter { it.isNotBlank() }.joinToString(", "),
                )
            }
        } else emptyList()

        val showsBusNames = distance < TransitNetwork.BUS_STOP_NAME_MAX_CAMERA_DISTANCE
        val busRadius = TransitNetwork.busStopRadius(distance)
        val busLimit = TransitNetwork.busStopLimit(distance)
        val closeEnoughForBuses = distance < TransitNetwork.BUS_STOP_MAX_CAMERA_DISTANCE
        val mtaBusStops = if (buses != null && closeEnoughForBuses) {
            candidates(buses.index.within(busRadius, center), center, busRadius, { "mtabus:${it.id}" }, { it.name }, { it.coordinate }) { stop, key ->
                busDot(key, stop.coordinate, stop.name, stop.routes, showsBusNames)
            }
        } else emptyList()
        val regionalBusStops = if (closeEnoughForBuses) {
            candidates(regional.busStops, center, busRadius, { "bus:${it.key}" }, { it.name }, { it.coordinate }) { stop, key ->
                busDot(key, stop.coordinate, stop.name, stop.routes, showsBusNames)
            }
        } else emptyList()

        return TransitScene(
            subwayLines = if (drawsSubway) rail!!.polylines else emptyList(),
            regionalLines = if (distance <= TransitNetwork.LINE_MAX_CAMERA_DISTANCE) regional.lines else emptyList(),
            lineWidthDp = TransitNetwork.lineWidthDp(distance),
            bullets = bullets,
            // Near New York's edge both sources answer; together they still keep to one cap,
            // and New York's stations to their own smaller one within it.
            stations = unique(subwayStations, regionalStations, TransitNetwork.MAX_STATIONS_DRAWN, TransitNetwork.MAX_SUBWAY_STATIONS_DRAWN).map { it.dot() },
            busStops = unique(mtaBusStops, regionalBusStops, busLimit).map { it.dot() },
        )
    }

    /**
     * A stop that may be drawn: what telling two sources' stops apart needs, and the dot itself
     * only once it has a place under the cap, so nothing is built for the hundreds that do not.
     */
    internal class Candidate(val key: String, val name: String, val position: LatLng, val distance: Double, val dot: () -> TransitDot)

    /** Everything of one source within [radius] of the middle of the map, nearest first, uncapped. */
    private fun <T> candidates(
        items: Collection<T>, center: LatLng, radius: Double,
        key: (T) -> String, name: (T) -> String, coordinate: (T) -> LatLng, dot: (T, String) -> TransitDot,
    ): List<Candidate> = items.mapNotNull { item ->
        val position = coordinate(item)
        val metres = Geo.distance(center, position)
        if (metres > radius) return@mapNotNull null
        val itemKey = key(item)
        Candidate(itemKey, name(item), position, metres) { dot(item, itemKey) }
    }.sortedBy { it.distance }

    /**
     * Two sources' stops in reach as one list: nearest first, at most [limit], of which at most
     * [firstLimit] from [first]. Both lists come nearest first and uncut. The stops both sources
     * carry are found first and each is counted once, as [first]'s record; only then is the
     * cap applied, so a repeat never costs a nearer stop its place.
     *
     * Which stops are one stop is decided one to one, by name and place: a pair with the same
     * name within [SAME_STOP_METERS] of each other is one stop, and each stop can be in one
     * pair only. The closest pairs are made first, so one of [first]'s stops stands for the
     * single nearest of [second]'s that shares its name and no more. Two platforms of [second]
     * that sit either side of one stop of [first] are two stops, and the farther is drawn. Only
     * a pair from different sources is ever taken for one stop: two stops in one feed that
     * share a name are the two sides of a street or two bays of a terminal.
     *
     * There is no id to match on instead. New York's bundled stops carry the MTA's own GTFS
     * ids; the database's carry another agency's, as "agency:stop_id", and it holds no MTA
     * feed, so the same station never has the same id in both. (Their marker keys could not
     * meet either: each source's are under its own prefix.) Two candidates that do arrive with
     * one key are still drawn once, as [first]'s, because a key is one marker on the map.
     *
     * A stop of [first] left out by [firstLimit] stands for nothing and takes no part in the
     * pairing at all: it cannot claim a stop of [second] that a kept stop of [first] would
     * otherwise stand for (which would draw that station twice), and its own twin in [second]
     * is an ordinary stop of [second] that takes a place by its distance like any other, so a
     * station both sources carry is never lost to both.
     *
     * A pair is one stop under [limit] too, placed by the nearer of its two records. The two
     * are up to [SAME_STOP_METERS] apart, so [limit] can fall between them: were [second]'s
     * record simply struck out for having a twin, the nearer half of the pair would be gone
     * and the farther left out by the cap, and the station would not be drawn at all. So
     * [second]'s record gives way only when [first]'s is in fact drawn, which is whenever
     * either of them is in reach of the cap.
     */
    internal fun unique(first: List<Candidate>, second: List<Candidate>, limit: Int, firstLimit: Int = limit): List<Candidate> {
        if (second.isEmpty()) return first.take(minOf(limit, firstLimit))
        if (first.isEmpty()) return second.take(limit)
        // [first] is nearest first, so its cap keeps exactly its first [firstLimit]. Nothing
        // past them is looked at again.
        val ours = if (first.size > firstLimit) first.subList(0, maxOf(firstLimit, 0)) else first
        // For each of [second]'s stops, the stop of [ours] it repeats, or -1.
        val repeats = IntArray(second.size) { -1 }
        val oursByKey = HashMap<String, Int>()
        ours.forEachIndexed { index, dot -> oursByKey.putIfAbsent(dot.key, index) }
        val keyed = BooleanArray(ours.size)
        second.forEachIndexed { index, dot -> oursByKey[dot.key]?.let { repeats[index] = it; keyed[it] = true } }

        val openByName = HashMap<String, MutableList<Int>>()
        second.forEachIndexed { index, dot ->
            if (repeats[index] < 0 && dot.name.isNotBlank()) openByName.getOrPut(dot.name.lowercase()) { ArrayList() } += index
        }
        class Twin(val ours: Int, val theirs: Int, val metres: Double)
        val twins = ArrayList<Twin>()
        ours.forEachIndexed { index, dot ->
            if (dot.name.isBlank() || keyed[index]) return@forEachIndexed
            for (other in openByName[dot.name.lowercase()].orEmpty()) {
                val metres = Geo.distance(dot.position, second[other].position)
                if (metres <= SAME_STOP_METERS) twins += Twin(index, other, metres)
            }
        }
        // Closest pairs first; the sort is stable, so equal distances go by the lists' own order.
        twins.sortBy { it.metres }
        val paired = BooleanArray(ours.size)
        for (twin in twins) {
            if (paired[twin.ours] || repeats[twin.theirs] >= 0) continue
            paired[twin.ours] = true
            repeats[twin.theirs] = twin.ours
        }

        // Where each of [ours] stands in the queue for [limit]: its own distance, or that of
        // the record of [second] it stands for when that one is nearer.
        val reach = DoubleArray(ours.size) { ours[it].distance }
        var moved = false
        second.forEachIndexed { index, dot ->
            val mine = repeats[index]
            if (mine >= 0 && dot.distance < reach[mine]) { reach[mine] = dot.distance; moved = true }
        }
        val queue = if (moved) ours.indices.sortedBy { reach[it] } else ours.indices.toList()
        val others = second.filterIndexed { index, _ -> repeats[index] < 0 }

        // Both are nearest first; at equal distances [first]'s stop stays ahead.
        val out = ArrayList<Candidate>(minOf(limit, ours.size + others.size))
        var a = 0
        var b = 0
        while (out.size < limit && (a < queue.size || b < others.size)) {
            out += if (b >= others.size || (a < queue.size && reach[queue[a]] <= others[b].distance)) ours[queue[a++]] else others[b++]
        }
        // A stop that came in on its twin's distance goes back to where its own puts it.
        if (moved) out.sortBy { it.distance }
        return out
    }

    /**
     * [unique] for dots already made: nearest first, at most [limit]. With only one source
     * present its list is returned as it is.
     */
    internal fun merged(first: List<TransitDot>, second: List<TransitDot>, center: LatLng, limit: Int): List<TransitDot> {
        if (second.isEmpty()) return if (first.size <= limit) first else first.take(limit)
        if (first.isEmpty()) return if (second.size <= limit) second else second.take(limit)
        fun List<TransitDot>.asCandidates() =
            map { dot -> Candidate(dot.key, dot.name, dot.position, Geo.distance(center, dot.position)) { dot } }.sortedBy { it.distance }
        return unique(first.asCandidates(), second.asCandidates(), limit).map { it.dot() }
    }

    /** Two sources' stops with one name this close together are one stop. */
    const val SAME_STOP_METERS = 30.0

    /** Route tags cap at two: a stop served by six routes would draw a chain wider than its street. */
    private fun busDot(key: String, position: LatLng, name: String, routes: List<String>, showsName: Boolean) = TransitDot(
        key, TransitDotKind.BUS_STOP, position, name, showsName,
        badges = routes.take(2).map { TransitBadge(it, TransitColors.BUS_BLUE) },
        mode = "bus",
        description = "$name bus stop" + if (routes.isEmpty()) "" else ", ${routes.joinToString(", ")}",
    )

    /** One roundel per bullet a rider would recognise, so "6" and "6X" are a single 6. */
    private fun badges(lines: List<String>, rail: MtaRail): List<TransitBadge> =
        lines.distinctBy { MtaTransit.bulletLabel(it) }.map { line ->
            val color = rail.officialColor(line) ?: TransitColors.GRAY
            TransitBadge(MtaTransit.bulletLabel(line), color, TransitColors.usesDarkText(color))
        }

    /**
     * Keeps every list of [previous] that did not change, so a pan that moves nothing in or out
     * hands the map the very same objects and nothing is redrawn.
     */
    fun reuse(previous: TransitScene, next: TransitScene): TransitScene {
        if (previous == next) return previous
        return next.copy(
            subwayLines = if (previous.subwayLines == next.subwayLines) previous.subwayLines else next.subwayLines,
            regionalLines = if (previous.regionalLines == next.regionalLines) previous.regionalLines else next.regionalLines,
            bullets = if (previous.bullets == next.bullets) previous.bullets else next.bullets,
            stations = if (previous.stations == next.stations) previous.stations else next.stations,
            busStops = if (previous.busStops == next.busStops) previous.busStops else next.busStops,
        )
    }
}

/**
 * The bundled MTA files, read from assets off the main thread and only when the map first needs
 * them: the two subway files (275 KB) when the Transit map first looks at New York, the bus file
 * (1.5 MB, 11,350 stops) when it first reaches street zoom there.
 */
class MtaTransitStore(private val open: (String) -> InputStream, private val scope: CoroutineScope) {
    private val _rail = MutableStateFlow<MtaRail?>(null)
    val rail: StateFlow<MtaRail?> = _rail.asStateFlow()
    private val _buses = MutableStateFlow<MtaBuses?>(null)
    val buses: StateFlow<MtaBuses?> = _buses.asStateFlow()
    private var railRequested = false
    private var busesRequested = false

    @Synchronized fun requestRail() {
        if (railRequested) return
        railRequested = true
        scope.launch(Dispatchers.IO) {
            // A missing or damaged file leaves New York without its overlay; it must not take the map down.
            _rail.value = runCatching { MtaTransit.parseRail(read("MTASubwayLines.json"), read("MTASubwayStops.json")) }.getOrNull()
        }
    }

    @Synchronized fun requestBuses() {
        if (busesRequested) return
        busesRequested = true
        scope.launch(Dispatchers.IO) {
            _buses.value = runCatching { MtaBuses(MtaTransit.parseBusStops(read("MTABusStops.json"))) }.getOrNull()
        }
    }

    private fun read(name: String): String = open("$ASSET_DIR/$name").bufferedReader().use { it.readText() }

    companion object { const val ASSET_DIR = "transit" }
}

/**
 * The one thing the map talks to: New York's bundled network and the database's, as a scene.
 *
 * The remote switch (given to [TransitDirectory]) stops network requests and nothing else:
 * New York's bundled network, and squares already in memory or on disk, draw whatever it says.
 *
 * @param switchChanges ticks when the remote switch may have changed, so a map standing still
 *   acts on it at once (asks for what it was not allowed to before). Its values are not read.
 */
class TransitRepository(
    private val mta: MtaTransitStore,
    private val directory: TransitDirectory,
    switchChanges: Flow<*> = emptyFlow<Unit>(),
) {
    /**
     * Emits whenever something finished loading or the switch may have changed, so a map
     * standing still fills in too. Emits once on collection.
     */
    val changes: Flow<Unit> = merge(
        combine(mta.rail, mta.buses, directory.state) { _, _, _ -> },
        switchChanges.map { },
    )

    /**
     * What to draw for this camera, and the side effect iOS's `cameraChanged` has: notes what
     * this view needs and isn't loaded. Safe to call from any thread, on every frame; the
     * database is only asked once the camera has settled or stayed put (see [TransitDirectory]).
     *
     * @param visible `TransitOverlayVisibility.drawsSystemwideTransit`. False draws nothing and
     *   cancels whatever was loading.
     * @param settled whether the camera has come to rest.
     */
    fun scene(center: LatLng, cameraDistance: Double, visible: Boolean, settled: Boolean = true): TransitScene {
        directory.cameraChanged(center, cameraDistance, visible, settled)
        if (!visible) return TransitScene.EMPTY
        // Bundled files, read from the app itself: no request, so no switch.
        if (TransitPlanner.wantsMtaRail(center, cameraDistance)) mta.requestRail()
        if (TransitPlanner.wantsMtaBuses(center, cameraDistance)) mta.requestBuses()
        return TransitPlanner.scene(center, cameraDistance, mta.rail.value, mta.buses.value, directory.state.value)
    }

    /** The map hid the overlay or went away: cancel every load and timer started for it. */
    fun release() = directory.release()

    companion object {
        /**
         * Wires the bundled files and the database reader together; `AppGraph` supplies the pieces.
         *
         * @param allowed the remote switch; false stops requests, never what is already held.
         * @param switchChanges see [TransitRepository].
         */
        fun create(
            openAsset: (String) -> InputStream,
            fetch: suspend (url: String, headers: Map<String, String>) -> String,
            supabaseUrl: String?,
            anonKey: String,
            cacheDir: java.io.File?,
            scope: CoroutineScope,
            allowed: () -> Boolean = { true },
            switchChanges: Flow<*> = emptyFlow<Unit>(),
        ) = TransitRepository(
            MtaTransitStore(openAsset, scope),
            TransitDirectory(supabaseUrl, anonKey, fetch, cacheDir, scope, allowed),
            switchChanges,
        )
    }
}
