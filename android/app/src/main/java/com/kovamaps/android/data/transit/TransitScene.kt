package com.kovamaps.android.data.transit

import com.kovamaps.android.data.model.LatLng
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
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
                    TransitDot("bullets:${cluster.id}", TransitDotKind.BULLETS, cluster.coordinate, "", showsName = false, badges = badges(cluster.lines, rail))
                }
        } else emptyList()

        // Stations come in later than the lines: at the zoom where you're reading street names,
        // not the one where you're seeing the system.
        val subwayStations = if (rail != null && distance < TransitNetwork.SUBWAY_STATION_MAX_CAMERA_DISTANCE) {
            val radius = max(700.0, distance * 0.65)
            TransitNetwork.nearest(rail.stationIndex.within(radius, center), center, radius, TransitNetwork.MAX_SUBWAY_STATIONS_DRAWN) { it.coordinate }
                .map { station ->
                    TransitDot(
                        "subway:${station.id}", TransitDotKind.SUBWAY_STATION, station.coordinate, station.name, showsName = true,
                        badges = badges(station.lines, rail),
                        description = "${station.name} station, ${station.lines.joinToString(", ")} trains",
                    )
                }
        } else emptyList()

        val regionalStations = if (distance <= TransitNetwork.STATION_MAX_CAMERA_DISTANCE) {
            TransitNetwork.nearest(regional.stations, center, max(1_500.0, distance * 0.8), TransitNetwork.MAX_STATIONS_DRAWN) { it.coordinate }
                .map { stop ->
                    TransitDot(
                        "station:${stop.key}", TransitDotKind.REGIONAL_STATION, stop.coordinate, stop.name,
                        showsName = distance < TransitNetwork.STATION_NAME_MAX_CAMERA_DISTANCE, mode = stop.mode,
                        description = listOf("${stop.name} station", stop.agencyName, stop.routes.joinToString(", ")).filter { it.isNotBlank() }.joinToString(", "),
                    )
                }
        } else emptyList()

        val showsBusNames = distance < TransitNetwork.BUS_STOP_NAME_MAX_CAMERA_DISTANCE
        val busRadius = max(450.0, distance * 0.7)
        val busLimit = TransitNetwork.busStopLimit(distance)
        val closeEnoughForBuses = distance < TransitNetwork.BUS_STOP_MAX_CAMERA_DISTANCE
        val mtaBusStops = if (buses != null && closeEnoughForBuses) {
            TransitNetwork.nearest(buses.index.within(busRadius, center), center, busRadius, busLimit) { it.coordinate }
                .map { busDot("mtabus:${it.id}", it.coordinate, it.name, it.routes, showsBusNames) }
        } else emptyList()
        val regionalBusStops = if (closeEnoughForBuses) {
            TransitNetwork.nearest(regional.busStops, center, busRadius, busLimit) { it.coordinate }
                .map { busDot("bus:${it.key}", it.coordinate, it.name, it.routes, showsBusNames) }
        } else emptyList()

        return TransitScene(
            subwayLines = if (drawsSubway) rail!!.polylines else emptyList(),
            regionalLines = if (distance <= TransitNetwork.LINE_MAX_CAMERA_DISTANCE) regional.lines else emptyList(),
            lineWidthDp = TransitNetwork.lineWidthDp(distance),
            bullets = bullets,
            stations = subwayStations + regionalStations,
            busStops = mtaBusStops + regionalBusStops,
        )
    }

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

/** The one thing the map talks to: New York's bundled network and the database's, as a scene. */
class TransitRepository(
    private val mta: MtaTransitStore,
    private val directory: TransitDirectory,
    /** The remote switch. Off hides the whole layer, New York's included, and stops every request. */
    private val allowed: () -> Boolean = { true },
) {
    /** Emits whenever something finished loading, so a map standing still fills in too. */
    val changes: Flow<Unit> = combine(mta.rail, mta.buses, directory.state) { _, _, _ -> }

    /**
     * What to draw for this camera, and the side effect iOS's `cameraChanged` has: asks for
     * whatever this view needs and isn't loaded. Safe to call from any thread, on every frame.
     *
     * @param visible `TransitOverlayVisibility.drawsSystemwideTransit`.
     */
    fun scene(center: LatLng, cameraDistance: Double, visible: Boolean): TransitScene {
        val enabled = visible && allowed()
        directory.cameraChanged(center, cameraDistance, enabled)
        if (!enabled) return TransitScene.EMPTY
        if (TransitPlanner.wantsMtaRail(center, cameraDistance)) mta.requestRail()
        if (TransitPlanner.wantsMtaBuses(center, cameraDistance)) mta.requestBuses()
        return TransitPlanner.scene(center, cameraDistance, mta.rail.value, mta.buses.value, directory.state.value)
    }

    companion object {
        /** Wires the bundled files and the database reader together; `AppGraph` supplies the pieces. */
        fun create(
            openAsset: (String) -> InputStream,
            fetch: suspend (url: String, headers: Map<String, String>) -> String,
            supabaseUrl: String?,
            anonKey: String,
            cacheDir: java.io.File?,
            scope: CoroutineScope,
            allowed: () -> Boolean = { true },
        ) = TransitRepository(
            MtaTransitStore(openAsset, scope),
            TransitDirectory(supabaseUrl, anonKey, fetch, cacheDir, scope, allowed),
            allowed,
        )
    }
}
