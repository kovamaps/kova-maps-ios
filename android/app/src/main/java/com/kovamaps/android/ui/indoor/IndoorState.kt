package com.kovamaps.android.ui.indoor

import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import com.google.android.gms.maps.GoogleMap
import com.google.android.gms.maps.model.IndoorBuilding
import com.google.maps.android.compose.IndoorStateChangeListener
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.indoor.IndoorCamera
import com.kovamaps.android.data.indoor.IndoorCell
import com.kovamaps.android.data.indoor.IndoorCellStore
import com.kovamaps.android.data.indoor.IndoorFeature
import com.kovamaps.android.data.indoor.IndoorLevel
import com.kovamaps.android.data.indoor.IndoorNames
import com.kovamaps.android.data.indoor.IndoorPlaceSearch
import com.kovamaps.android.data.indoor.IndoorPlanner
import com.kovamaps.android.data.indoor.IndoorPoi
import com.kovamaps.android.data.indoor.IndoorServices
import com.kovamaps.android.data.indoor.KnownVenue
import com.kovamaps.android.data.indoor.VenueArrival
import com.kovamaps.android.data.indoor.VenueDirectory
import com.kovamaps.android.data.model.LatLng
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.math.floor
import kotlin.math.max

/** One entry of the floor button. */
@Immutable
data class FloorOption(val key: String, val label: String)

/** What the floor button shows: the building's floors, highest first, and the one on screen. */
@Immutable
data class FloorControl(val options: List<FloorOption>, val selectedKey: String?)

/** Where to fly the map: a target and a Google zoom level. */
@Immutable
data class IndoorFlight(val target: LatLng, val zoom: Float)

/** One level of the building Google has in focus, as Google names it. */
data class GoogleLevel(val shortName: String?, val name: String?)

/** Google's indoor building in focus. An interface so the rules around it run without a map. */
interface GoogleIndoorSource {
    /** The focused building's levels in Google's order; empty when no building is in focus. */
    fun levels(): List<GoogleLevel>
    fun activeIndex(): Int?
    /** Throws when there is no such level to activate, so a floor that was not switched is not taken for one that was. */
    fun activate(index: Int)
    /** The middle of the map at this instant, or null when the source cannot say. */
    fun cameraCenter(): LatLng? = null
}

private class MapIndoorSource(private val map: GoogleMap) : GoogleIndoorSource {
    override fun levels(): List<GoogleLevel> = map.focusedBuilding?.levels.orEmpty().map { GoogleLevel(it.shortName, it.name) }
    override fun activeIndex(): Int? = map.focusedBuilding?.activeLevelIndex
    override fun activate(index: Int) {
        (map.focusedBuilding?.levels?.getOrNull(index) ?: error("No level $index in the building in focus")).activate()
    }
    override fun cameraCenter(): LatLng = map.cameraPosition.target.let { LatLng(it.latitude, it.longitude) }
}

object IndoorFloors {
    /**
     * Google gives each level a short name as the building signs it ("2", "L1", "B1", "G").
     * Those are shown as they are; a bare negative number reads "B1", as our own floors do.
     */
    fun googleLabel(shortName: String?, name: String?): String {
        val short = shortName?.trim().orEmpty()
        short.toIntOrNull()?.let { return IndoorLevel(it.toDouble()).label }
        if (short.isNotEmpty()) return short
        return name?.trim()?.takeIf { it.isNotEmpty() }?.take(3) ?: "–"
    }

    fun own(levels: List<IndoorLevel>, selected: Double?): FloorControl =
        FloorControl(levels.sortedByDescending { it.value }.map { FloorOption(it.value.toString(), it.label) }, selected?.toString())

    /**
     * The floor number a Google short name states outright: "2" is 2, "-1" and "B1" are -1.
     * Every other form ("G", "M", "L2", "UL") is a sign, not a number, and gives null.
     */
    fun googleNumber(shortName: String?): Int? {
        val short = shortName?.trim().orEmpty()
        short.toIntOrNull()?.let { return it }
        if (short.length >= 2 && (short[0] == 'B' || short[0] == 'b')) {
            return short.substring(1).toIntOrNull()?.takeIf { it > 0 }?.let { -it }
        }
        return null
    }

    /** The floors of what is inside a building, leaving its outline out. */
    fun contentLevels(mapped: List<IndoorFeature>): List<Double> =
        mapped.filter { it.kind != IndoorFeature.Kind.FOOTPRINT }.flatMap { it.levels }.distinct()

    /**
     * The Google level a directory row's floor stands for, or null when it can't be told
     * reliably (and then the floor is left alone). The rule, all of it required:
     *
     * 1. The row's floor is a whole number.
     * 2. Exactly one Google level's short name states that number ([googleNumber]).
     * 3. The two numberings agree for this building: every whole floor in [venueLevels] (the
     *    floors our own data has for the venue) has a Google level of the same number. A plan
     *    counted from 0 under signs counted from 1 fails this, because its floor 0 has no twin.
     */
    fun googleIndex(floors: List<Double>, venueLevels: List<Double>, shortNames: List<String?>): Int? {
        val numbers = shortNames.map(::googleNumber)
        if (venueLevels.any { it == floor(it) && it.toInt() !in numbers }) return null
        for (value in floors) {
            if (value != floor(value)) continue
            val matches = numbers.indices.filter { numbers[it] == value.toInt() }
            if (matches.size == 1) return matches[0]
        }
        return null
    }
}

/**
 * Which venue the map is showing: the listed (or found) venue and the mapped building, as one
 * value. Places, searches and the directory are keyed on it, so nothing loaded for one venue
 * can appear under another.
 */
@Immutable
data class VenueIdentity(val venue: String?, val footprint: IndoorFeature.Key?) {
    /** A plain string of the same identity, for saved UI state. */
    val key: String get() = (venue ?: "") + "|" + (footprint?.toString() ?: "")

    companion object {
        /** Short names are unique in the venue list; the centre tells apart terminals found by the map. */
        fun venueKey(venue: KnownVenue): String = "${venue.shortName}@${venue.center.latitude},${venue.center.longitude}"
    }
}

/**
 * Everything the screen shows about the venue under the camera, published as one value: who
 * the venue is, which renderer draws it, its floors and its places. Nothing here changes on
 * its own, so a title can never sit over another venue's floors or list.
 */
@Immutable
data class IndoorSnapshot(
    val identity: VenueIdentity? = null,
    /** The listed venue: under the camera centre, or the one the building on screen belongs to. */
    val listedVenue: KnownVenue? = null,
    /** An airport the map found on its own, when no listed venue applies. */
    val foundAirport: KnownVenue? = null,
    /** The chosen building and what is inside it, on every floor. */
    val features: List<IndoorFeature> = emptyList(),
    val levels: List<IndoorLevel> = emptyList(),
    val selectedLevel: Double? = null,
    /** Every place in the venue: Google's (no floor) merged with OpenStreetMap's (with floors). */
    val pois: List<IndoorPoi> = emptyList(),
    /** What the building calls itself: "Grand Central Terminal", "Terminal 4". */
    val venueName: String? = null,
    val venueIsTerminal: Boolean = false,
    /** An airport meant for Google's plan where Google turned out to have none: ours draws. */
    val ownPlanFallback: Boolean = false,
) {
    val knownVenue: KnownVenue? get() = listedVenue ?: foundAirport

    companion object { val EMPTY = IndoorSnapshot() }
}

/**
 * Decides when the map is looking into a building that has a floor plan, which renderer draws
 * it (Google's own indoor plan or ours from OpenStreetMap cells), and which floor shows.
 * Port of `IndoorViewModel.swift`, with Google's indoor buildings in place of Mapbox's.
 *
 * All methods and state are for the main thread ([scope] must run there).
 *
 * @param allowed the remote switch; it stops network requests only (see `IndoorCellStore`).
 * @param switchChanges emits when [allowed] may have changed.
 * @param settleMs how long the camera must hold still before anything is asked of the network.
 * @param googleWaitMs how long a settled map waits for Google's building before our plan
 *   stands in at an airport meant for Google's.
 */
@Stable
class IndoorState(
    private val scope: CoroutineScope,
    private val cells: IndoorCellStore,
    private val directory: VenueDirectory,
    private val placeSearch: IndoorPlaceSearch?,
    private val allowed: () -> Boolean = { true },
    private val arrival: VenueArrival = VenueArrival(),
    switchChanges: Flow<*> = emptyFlow<Unit>(),
    private val settleMs: Long = SETTLE_MS,
    private val googleWaitMs: Long = GOOGLE_WAIT_MS,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 },
) {
    // region Observable state

    /** The venue on screen. One value, replaced whole. */
    var snapshot by mutableStateOf(IndoorSnapshot.EMPTY); private set
    /** Camera distance in steps of 1.4x; the raw distance changes every frame of a pinch. */
    var zoomStep by mutableIntStateOf(0); private set
    /**
     * The camera centre, moved only when the camera has gone a good part of a screen from it.
     * Markers and shapes are chosen by distance from here, so the choice does not churn on
     * every frame of a pan.
     */
    var markerAnchor by mutableStateOf<LatLng?>(null); private set
    private var googleFloors by mutableStateOf<List<FloorOption>>(emptyList())
    private var googleActiveKey by mutableStateOf<String?>(null)

    // endregion

    val features: List<IndoorFeature> get() = snapshot.features
    val levels: List<IndoorLevel> get() = snapshot.levels
    val selectedLevel: Double? get() = snapshot.selectedLevel
    val pois: List<IndoorPoi> get() = snapshot.pois
    val venueName: String? get() = snapshot.venueName
    /** The venue the list and the floors belong to, for the directory to hold on to. */
    val identityKey: String? get() = snapshot.identity?.key

    /** What the snapshot was built from; needed again when the place search answers. */
    private class Context(
        val identity: VenueIdentity,
        /** The building's features, or for a venue with no outline the mapped places inside its square. */
        val mapped: List<IndoorFeature>,
        val features: List<IndoorFeature>,
        /** The floor most of the venue is on: where places with no floor of their own are shown. */
        val mainLevel: Double?,
        val center: LatLng,
        val boundary: List<LatLng>,
        val hasFootprint: Boolean,
    )

    private var cameraDistance = Double.MAX_VALUE
    private var mapHeightDp = IndoorCamera.DEFAULT_MAP_HEIGHT_DP
    private var latestCenter: LatLng? = null
    private var latestZoom: Float? = null
    private var lastCell: IndoorCell? = null
    /** True once the camera has held still for [settleMs]; network work waits for it. */
    private var settled = false
    private var storedJob: Job? = null
    private var applyJob: Job? = null
    private var settleJob: Job? = null
    private var networkJob: Job? = null
    private var networkCell: IndoorCell? = null
    private var loadGeneration = 0
    private var applySequence = 0
    private var context: Context? = null
    /** Everything in the loaded cells, for finding the terminal Google's building belongs to. */
    private var loadedFeatures: List<IndoorFeature> = emptyList()

    /** The searched places, and the one venue they belong to. */
    private var externalFor: VenueIdentity? = null
    private var externalPlaces: List<IndoorPoi> = emptyList()
    private var placesLoaded = false
    private var placesRetryAt = 0L
    private var placesJob: Job? = null
    /** Search results by venue for the session, so going back to a terminal asks Google nothing. */
    private val placesCache = object : LinkedHashMap<VenueIdentity, List<IndoorPoi>>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<VenueIdentity, List<IndoorPoi>>?) = size > 12
    }

    /** Terminals Google has shown a floor plan for this session, by footprint. */
    private val foundAirports = LinkedHashMap<IndoorFeature.Key, KnownVenue>()
    private var google: GoogleIndoorSource? = null
    private var googleLevels: List<GoogleLevel> = emptyList()
    /**
     * Where the camera was when the Google building in focus was first seen there: at its focus
     * event, or when its levels were first read. Null with none in focus. Google's building has
     * no position of its own, and this is the one thing that says where it is, so it is read
     * from the map itself at that instant ([cameraNow]), not from the last camera report.
     */
    private var googleAnchor: LatLng? = null
    /** The floor chosen by hand in each Google building this session; see [googleBuildingKey]. */
    private val googleChoices = ArrayList<FloorChoice>()
    /** The building whose remembered floor has been dealt with for this spell of focus. */
    private var restoredKey: GoogleBuilding? = null
    private var restoreJob: Job? = null
    private var restoreFor: GoogleBuilding? = null

    /** A Google building as far as it can be told apart from another; see [googleBuildingKey] and [sameGoogleBuilding]. */
    private data class GoogleBuilding(val where: String, val names: String, val anchor: LatLng)

    /**
     * The mapped outline [point] belongs to, of the loaded ones: the one it is inside, or else
     * the one it is within [GOOGLE_FOCUS_SLACK] of, when there is exactly one such. The outline
     * is OpenStreetMap's and the building Google's, and the two do not trace one wall to the
     * metre, so a point a few steps outside the line is still that building's. Between two
     * outlines that are both that close (terminals side by side) it cannot be told whose the
     * point is, and the answer is none.
     *
     * The one rule for every question of "whose building is this point in": whether Google has
     * a building at the terminal on screen ([googleFocusedAtTerminal]), whether the building in
     * focus is the one a picked row is in ([googleBuildingIsAt]), and whether a remembered
     * floor's building is the one in focus ([sameGoogleBuilding]). With a stricter rule for the
     * last two, a focus point accepted as the terminal's from just outside its line was then
     * treated as being in no building at all, and a row or a remembered floor further into the
     * terminal than the no-outline distance was never matched to it.
     */
    private fun outlineAt(point: LatLng): IndoorFeature.Key? = outlineOf(loadedFeatures, point)

    /**
     * Whether two focus points belong to one building, as far as that can be known. In two
     * different mapped outlines ([outlineAt]) they do not, however close. In the same outline
     * they do, up to [far] apart. With no outline to go by (nothing of ours mapped there, or a
     * point beyond the margin, or between two outlines) only [near] counts: beyond that it
     * could as well be the building next door.
     */
    private fun oneBuilding(a: LatLng, b: LatLng, near: Double, far: Double): Boolean {
        val apart = Geo.distance(a, b)
        val outlineA = outlineAt(a)
        val outlineB = outlineAt(b)
        if (outlineA != null && outlineB != null) return outlineA == outlineB && apart <= far
        return apart <= near
    }

    /**
     * Whether a remembered floor's building is the one in focus now. The venue and the level
     * names must match, and then the two focus points must be one building's ([oneBuilding]):
     * within [GOOGLE_BUILDING_NEAR] of each other, or inside one mapped outline and within
     * [GOOGLE_BUILDING_REACH].
     *
     * Two terminals of one airport can carry the very same level names and sit well inside
     * 120 m of each other, so distance alone up to that reach gave one terminal's chosen floor
     * to its neighbour. Between the two distances, with no outline to say the points are one
     * building, the answer is "cannot tell", and that is treated as another building: its floor
     * is not put back and its own choice is kept beside the first. Losing a remembered floor
     * is the cheap mistake.
     */
    private fun sameGoogleBuilding(a: GoogleBuilding, b: GoogleBuilding): Boolean =
        a.where == b.where && a.names == b.names && oneBuilding(a.anchor, b.anchor, GOOGLE_BUILDING_NEAR, GOOGLE_BUILDING_REACH)

    /** The middle of the map right now: asked of the map when it can say, else the last camera report. */
    private fun cameraNow(): LatLng? = runCatching { google?.cameraCenter() }.getOrNull() ?: latestCenter

    private class FloorChoice(val building: GoogleBuilding, var index: Int)

    /**
     * The floor a directory pick is owed, and the one place it is owed at: the venue the row
     * was picked in and the row's own coordinate. It is only ever given to a Google building
     * known to be the one at that coordinate ([googleBuildingIsAt]), with the camera there, and
     * it does not outlive the pick: used up by the one activation that gives it, or dropped
     * when the camera turns away from the place, the venue changes, another row is picked, a
     * floor is chosen by hand (on either plan), or [until] passes. While it cannot be told
     * whose building is in focus it simply waits.
     */
    private class PendingFloor(
        val floors: List<Double>,
        val venueLevels: List<Double>,
        val until: Long,
        /** The listed (or found) venue the row belongs to; null where the building is in no list. */
        val venue: String?,
        /** The building the row belongs to, which stands for the venue when [venue] is null. */
        val footprint: IndoorFeature.Key?,
        val target: LatLng,
        /** The nearest the camera has come to [target] since the pick. */
        var closest: Double,
    ) {
        fun isFor(identity: VenueIdentity?): Boolean =
            identity != null && if (venue != null) identity.venue == venue else identity.venue == null && identity.footprint == footprint
    }
    private var pendingFloor: PendingFloor? = null
    private var pendingJob: Job? = null
    /**
     * Airports meant for Google's plan where Google had no building once the map had settled.
     * A mark is taken back as soon as Google shows a building there; see [scheduleGoogleFallback].
     */
    private val googleAbsent = HashSet<VenueIdentity>()
    private var fallbackJob: Job? = null
    private var fallbackFor: VenueIdentity? = null

    private var following = false
    private var venueOfLastFix: KnownVenue? = null
    private var followTarget: LatLng? = null
    private var lastFix: LatLng? = null
    private var lastFixInVenue = false
    private var arrivalAt: Long? = null

    init {
        scope.launch { directory.refreshIfNeeded() }
        // A venue added in the dashboard arrives mid-session: look again without waiting for a pan.
        scope.launch { directory.venues.drop(1).collect { reapply(); scheduleSettle() } }
        // The remote switch may have changed: fetch the venue table if this launch has not, and
        // pick up a centre cell or a place search that was skipped or failed. A map standing
        // still gets no camera event to do it.
        scope.launch {
            switchChanges.collect {
                directory.refreshIfNeeded()
                val cell = lastCell ?: return@collect
                if (settled) { startNetwork(cell); ensurePlaces() } else scheduleSettle()
            }
        }
    }

    // region What the screen reads

    /** The listed venue the screen is on, else an airport the map found on its own. */
    val knownVenue: KnownVenue? get() = snapshot.knownVenue

    /** True while there is a mapped building under the camera worth drawing. */
    val isShowing: Boolean get() = snapshot.levels.isNotEmpty() && snapshot.selectedLevel != null

    /**
     * Our OpenStreetMap plan draws only where the base map has none of its own: everywhere
     * except the airports Google draws inside (docs/INDOOR.md sections 1 and 7a), and at those
     * too once Google has shown it has no building there.
     */
    val drawsOwnFloorPlan: Boolean get() = isShowing && (knownVenue?.usesBuiltInPlan != true || snapshot.ownPlanFallback)

    /**
     * Pass to `MapProperties.isIndoorEnabled`. Google's plan is switched off while ours draws,
     * so a station is never drawn twice. There are two exceptions, both places where Google's
     * building coming into focus is the only way to learn something. One is a terminal that is
     * not in the venue list: that is how an airport Google maps inside is found (see
     * [detectAirport]). The other is an airport where our plan is standing in because Google
     * showed no building: Google stays on so that a building which was only slow to arrive is
     * noticed, and the plan handed back to it (see [scheduleGoogleFallback]).
     */
    val googleIndoorEnabled: Boolean
        get() = !drawsOwnFloorPlan || snapshot.ownPlanFallback || (snapshot.listedVenue == null && snapshot.venueIsTerminal)

    private val googleShowing: Boolean get() = googleIndoorEnabled && googleFloors.isNotEmpty()

    /** 3D buildings are flattened while either plan is showing: `isBuildingEnabled = !flattenBuildings`. */
    val flattenBuildings: Boolean get() = drawsOwnFloorPlan || googleShowing

    /** The floor button, or null when the building on screen has one floor or none. */
    val floorControl: FloorControl?
        get() = when {
            drawsOwnFloorPlan -> if (levels.size > 1) IndoorFloors.own(levels, selectedLevel) else null
            googleShowing && googleFloors.size > 1 -> FloorControl(googleFloors, googleActiveKey)
            else -> null
        }

    /** "JFK", "Brookfield Pl"; null when there is no venue to browse. */
    val browseTitle: String?
        get() {
            knownVenue?.let { return it.shortName }
            val name = venueName
            return if (isShowing && name != null) IndoorNames.shortName(name) else null
        }

    val directoryTitle: String get() = knownVenue?.name ?: venueName ?: "Directory"

    /** The chosen floor's shapes: the footprint under everything, then what is on that floor. */
    val visibleFeatures: List<IndoorFeature> by derivedStateOf {
        val level = selectedLevel
        if (level == null) emptyList()
        else features.filter { (it.kind == IndoorFeature.Kind.FOOTPRINT || it.levels.contains(level)) && it.coordinates.size > 1 }
    }

    /** Which places on the chosen floor get an icon and a name, and which are a dot, at this zoom. */
    val visibleLabels: IndoorPlanner.Labels by derivedStateOf {
        val level = selectedLevel
        if (level == null) IndoorPlanner.Labels(emptyList(), emptyList())
        else {
            val distance = IndoorCamera.steppedDistance(zoomStep)
            IndoorPlanner.declutter(IndoorPlanner.visiblePlaces(pois, level, distance), distance)
        }
    }

    // endregion

    // region Floors

    fun selectFloor(key: String) {
        // A floor chosen by hand, on our plan or on Google's, is the last word: a pick still
        // owed its floor must not arrive afterwards and change it. (Our plan can be the one
        // showing with a pick armed: it stands in when Google is slow, after the pick.)
        dropPendingFloor()
        if (drawsOwnFloorPlan) {
            val value = key.toDoubleOrNull() ?: return
            if (levels.any { it.value == value }) publish(snapshot.copy(selectedLevel = value))
            return
        }
        val index = key.toIntOrNull() ?: return
        if (index !in googleLevels.indices) return
        activateGoogle(index, remember = true)
    }

    private fun activateGoogle(index: Int, remember: Boolean): Boolean {
        val source = google ?: return false
        runCatching { source.activate(index) }.onFailure { return false }
        googleActiveKey = index.toString()
        if (remember) googleBuildingKey()?.let { building ->
            val choice = googleChoices.filter { sameGoogleBuilding(it.building, building) }
                .minByOrNull { Geo.distance(it.building.anchor, building.anchor) }
            if (choice != null) choice.index = index else {
                googleChoices.add(FloorChoice(building, index))
                if (googleChoices.size > MAX_FLOOR_CHOICES) googleChoices.removeAt(0)
            }
        }
        return true
    }

    /**
     * A directory row was picked: switch to its floor and return where to fly, at the 220 m
     * the spec gives. Our own plan switches to the row's floor. Google's plan switches only
     * when the floor can be matched to one of its levels by number ([IndoorFloors.googleIndex]),
     * and only the building in focus where the row is: the flight may bring another building
     * into focus, so the floor is owed to the place ([PendingFloor]) and given once the camera
     * is there, never to whichever building happens to be in focus when the row is tapped.
     */
    fun select(poi: IndoorPoi): IndoorFlight {
        // The person asked to look at this place: the map stops following them, or the next
        // fix would fly it straight back. The recenter button brings follow back.
        following = false
        // An arrival flight still owed for the venue they are standing in is used up too: it
        // would otherwise fire on the next fix and undo the pick just the same.
        arrival.markPresented(venueOfLastFix)
        val current = selectedLevel
        if (current == null || !poi.floors.contains(current)) {
            poi.floors.firstOrNull { floor -> levels.any { it.value == floor } }?.let { publish(snapshot.copy(selectedLevel = it)) }
        }
        if (!drawsOwnFloorPlan && poi.floors.isNotEmpty()) {
            // The floors of what is inside the building, not of its outline: a relation outline
            // is given floor 0 for want of anything better, and that 0 has no twin among
            // Google's levels, which would veto every match at such a terminal.
            val venueLevels = IndoorFloors.contentLevels(context?.mapped.orEmpty())
            val identity = snapshot.identity
            // Another pick replaces the last one's floor outright.
            dropPendingFloor()
            pendingFloor = PendingFloor(
                poi.floors, venueLevels, clock() + PENDING_FLOOR_MS,
                venue = identity?.venue, footprint = identity?.footprint, target = poi.coordinate,
                closest = latestCenter?.let { Geo.distance(it, poi.coordinate) } ?: Double.MAX_VALUE,
            )
            // Already looking at the place: the building in focus is the one it is in.
            applyPendingFloor()
        } else {
            dropPendingFloor()
        }
        return IndoorFlight(poi.coordinate, IndoorCamera.zoom(DIRECTORY_DISTANCE, poi.coordinate.latitude, mapHeightDp))
    }

    private fun dropPendingFloor() {
        pendingFloor = null
        pendingJob?.cancel()
        pendingJob = null
    }

    /** The pick still owed its floor, or null; one that has run out of time is dropped here. */
    private fun livePendingFloor(): PendingFloor? {
        val pending = pendingFloor ?: return null
        if (clock() > pending.until) { dropPendingFloor(); return null }
        return pending
    }

    /**
     * Whether the Google building in focus is the one at [target]. A building is in focus
     * because it was under the middle of the map when it gained focus, so that point
     * ([googleAnchor]) is the building's, and it must be one building's with the row's:
     * within [PENDING_FLOOR_REACH] of it, or in the same mapped outline ([outlineAt], so a
     * focus point a few metres outside the terminal's line still counts as in it).
     *
     * The camera being at the row is not enough. A flight to a row in the next terminal arrives
     * before Google has moved its focus there, and the levels we hold then are still those of
     * the terminal being left. Its focus point is back where the flight began, so it fails
     * this, and the pick waits for the focus event that comes with the camera at the row.
     */
    private fun googleBuildingIsAt(target: LatLng): Boolean {
        val anchor = googleAnchor ?: return false
        return oneBuilding(anchor, target, PENDING_FLOOR_REACH, Double.MAX_VALUE)
    }

    /**
     * Gives the picked row's floor to Google's building, when that building is the one at the
     * row: the venue is still the one the row was picked in, the camera is within
     * [PENDING_FLOOR_REACH] of the row's coordinate, and the building in focus is known to be
     * the one there ([googleBuildingIsAt]). Until all three hold the pick stays owed. It is
     * used up only by the floor actually being given: an activation that fails leaves it owed.
     *
     * Returns whether the floor was given by this call.
     */
    private fun applyPendingFloor(): Boolean {
        val pending = livePendingFloor() ?: return false
        if (!pending.isFor(snapshot.identity)) return false
        val center = cameraNow() ?: return false
        if (Geo.distance(center, pending.target) > PENDING_FLOOR_REACH) return false
        if (!googleIndoorEnabled || snapshot.ownPlanFallback || googleLevels.isEmpty()) return false
        // Never the levels read at some earlier event: what Google has in focus now. If that is
        // not what we hold, a focus change went unheard; reading it afresh comes back here.
        val live = runCatching { google?.levels() }.getOrNull().orEmpty()
        if (live != googleLevels) {
            refreshGoogleBuilding()
            return false
        }
        if (!googleBuildingIsAt(pending.target)) return false
        val names = googleLevels.map { it.shortName }
        val index = IndoorFloors.googleIndex(pending.floors, pending.venueLevels, names) ?: return false
        // The floor showing is asked of the map, not taken from what the last level event
        // said: Google can change floor with that event still on its way, and a pick must not
        // count as given because of a floor that is no longer the one on screen.
        val showing = runCatching { google?.activeIndex() }.getOrNull()
        if (showing == index) {
            if (googleActiveKey != index.toString()) googleActiveKey = index.toString()
        } else if (!activateGoogle(index, remember = false)) {
            // Not remembered as the building's chosen floor: the person picked a place, not a floor.
            return false
        }
        // Given, once. The floor remembered for this building must not now be put back over it.
        dropPendingFloor()
        restoreJob?.cancel(); restoreJob = null; restoreFor = null
        restoredKey = googleBuildingKey()
        return true
    }

    /**
     * The camera moved while a pick is owed its floor. Turning away from the place (further
     * from it, by more than [PENDING_FLOOR_REACH], than the camera has already been) ends the
     * pick: the person is looking somewhere else now. Arriving tries to give the floor after a
     * short wait, which succeeds when the building in focus is already known to be the row's
     * (one terminal, one Google building: no focus event comes). Otherwise the focus event at
     * the place gives it (see [refreshGoogleBuilding]).
     */
    private fun pendingFloorCameraMoved(center: LatLng) {
        val pending = livePendingFloor() ?: return
        val distance = Geo.distance(center, pending.target)
        if (distance < pending.closest) pending.closest = distance
        if (distance > pending.closest + PENDING_FLOOR_REACH) { dropPendingFloor(); return }
        if (distance > PENDING_FLOOR_REACH || pendingJob?.isActive == true) return
        pendingJob = scope.launch {
            delay(PENDING_FLOOR_FOCUS_MS)
            pendingJob = null
            applyPendingFloor()
        }
    }

    // endregion

    // region Google's indoor buildings

    /** Pass to `GoogleMap(indoorStateChangeListener = …)`. */
    val googleListener: IndoorStateChangeListener = object : IndoorStateChangeListener {
        override fun onIndoorBuildingFocused() = googleBuildingFocused()
        override fun onIndoorLevelActivated(building: IndoorBuilding) = refreshGoogleBuilding()
    }

    /** Called by the overlay once the map exists, and with null when it goes away. */
    fun attach(map: GoogleMap?) = attachSource(map?.let { MapIndoorSource(it) })

    fun attachSource(source: GoogleIndoorSource?) {
        google = source
        refreshGoogleBuilding()
    }

    /**
     * Google says the building in focus changed. Two buildings can carry the very same list of
     * level names (two terminals of one airport), so the event itself, not a change in the
     * names, is what marks a new building; see [googleBuildingKey].
     */
    fun googleBuildingFocused() = refreshGoogleBuilding(focusChanged = true)

    fun refreshGoogleBuilding(focusChanged: Boolean = false) {
        val found = runCatching { google?.levels() }.getOrNull().orEmpty()
        val hadNone = googleLevels.isEmpty()
        googleAnchor = when {
            found.isEmpty() -> null
            // First seen now, so here: the map's own centre at this instant. The last camera
            // report can be a fraction of a second, and many metres of a flight, behind it.
            focusChanged || hadNone || found != googleLevels || googleAnchor == null -> cameraNow()
            else -> googleAnchor
        }
        googleLevels = found
        val floors = found.mapIndexed { index, level -> FloorOption(index.toString(), IndoorFloors.googleLabel(level.shortName, level.name)) }
        if (floors != googleFloors) googleFloors = floors
        val active = runCatching { google?.activeIndex() }.getOrNull()?.takeIf { it >= 0 && found.isNotEmpty() }?.toString()
        if (active != googleActiveKey) googleActiveKey = active
        applyPendingFloor()
        scheduleGoogleRestore()
        detectAirport()
        scheduleGoogleFallback()
        // A building Google maps inside makes the cell under it worth asking for (see [worthFetching]).
        if (hadNone && found.isNotEmpty()) scheduleSettle()
    }

    /**
     * What the chosen Google floor is remembered under for the session. Google's building has
     * no id, no name and no position, so the key is ours, in three parts:
     *
     * - the venue identity (the listed venue's short name and centre plus the OpenStreetMap
     *   outline's type and id), where there is one;
     * - the building's own list of level names, which keeps a choice from being applied to a
     *   building with different floors;
     * - where the camera was when the building gained focus. A building is in focus because it
     *   is under the middle of the map, so that point is inside it. Two terminals of one airport
     *   can share both of the other parts; they do not share this. Two keys are the same
     *   building when [sameGoogleBuilding] says the points are one building's. Coming back to a
     *   large building from its far side is then taken for a new one, and its floor is not put
     *   back: losing a remembered floor is the cheap mistake, changing the floor of a building
     *   the person never touched is not.
     */
    private fun googleBuildingKey(): GoogleBuilding? {
        if (googleLevels.isEmpty()) return null
        val anchor = googleAnchor ?: latestCenter ?: return null
        return GoogleBuilding(snapshot.identity?.key ?: "-", googleLevels.joinToString(",") { it.shortName ?: it.name ?: "?" }, anchor)
    }

    /**
     * Coming back to a building whose floor was chosen by hand puts that floor back. Waits a
     * moment first: the venue and Google's building change one after the other on a pan, and
     * the key is only right once both have.
     *
     * A building counts as dealt with ([restoredKey]) only once this has actually looked up
     * its floor and, where there was one to put back, either seen from the map itself that it
     * is the floor showing or put it back. An activation that fails
     * leaves the building not dealt with, and it is tried again the next time this is called
     * for it: at Google's next focus or level event, or when a cell's contents are committed.
     * A camera move alone does not try again.
     * While a directory pick is still owed its floor the pick comes first, and this waits for
     * it instead of giving up: a pick that runs out without being given leaves the remembered
     * floor to be put back.
     *
     * While our own plan stands in at an airport, Google's floors are not on screen to be
     * changed, and a wait that ends then changes nothing. The building is left not dealt with,
     * and the moment the plan is handed back to Google this is scheduled again for it (see
     * [scheduleGoogleFallback]), whatever brought the handover about.
     */
    private fun scheduleGoogleRestore() {
        val key = googleBuildingKey()
        if (key == restoredKey) return
        if (key == null) {
            restoreJob?.cancel(); restoreJob = null; restoreFor = null
            restoredKey = null
            return
        }
        if (key == restoreFor && restoreJob?.isActive == true) return
        restoreJob?.cancel()
        restoreFor = key
        restoreJob = scope.launch {
            delay(settleMs.coerceAtMost(400))
            while (true) {
                val pending = livePendingFloor() ?: break
                delay((pending.until - clock()).coerceAtLeast(0) + 20)
            }
            restoreFor = null
            val current = googleBuildingKey() ?: return@launch
            // Our own plan is drawing: Google's floors are not on screen to be changed. Not
            // marked as dealt with, so the handover back to Google's plan schedules this again.
            if (!googleIndoorEnabled || snapshot.ownPlanFallback) return@launch
            val index = googleChoices.filter { sameGoogleBuilding(it.building, current) }
                .minByOrNull { Geo.distance(it.building.anchor, current.anchor) }?.index
            // Nothing to put back, or a floor this building does not have: dealt with.
            if (index == null || index !in googleLevels.indices) { restoredKey = current; return@launch }
            // The floor showing is asked of the map, not taken from what the last level event
            // said: Google can change floor (back to its default, on regaining focus) with that
            // event still on its way, and the building must not count as dealt with because of
            // a floor that is no longer the one on screen.
            val showing = runCatching { google?.activeIndex() }.getOrNull()
            if (showing == index) {
                if (googleActiveKey != index.toString()) googleActiveKey = index.toString()
                restoredKey = current
                return@launch
            }
            // Marked before the switch, so the level event the switch itself causes is not
            // taken for a new visit; taken back if the floor was not switched after all.
            restoredKey = current
            if (!activateGoogle(index, remember = false) && restoredKey == current) restoredKey = null
        }
    }

    /**
     * An airport meant for Google's plan (its row lists `mapbox`, or lists nothing) where
     * Google has no indoor building: without this it would show no plan at all. Once the map
     * has settled close in over the terminal's outline and Google still reports no building
     * after [googleWaitMs], our own plan draws there, and at once on a later visit.
     *
     * That is a guess from one silence, and Google can simply be slow (a cold start, a weak
     * signal), so it is not final. Google's indoor layer is left on under our plan
     * ([googleIndoorEnabled]), and the moment it reports a building with the camera over the
     * same outline the mark is taken back and the plan is Google's again.
     *
     * "Reports" means a building first seen while the camera was over this outline: its focus
     * point ([googleAnchor]) is inside it, or a few metres off ([googleFocusedAtTerminal]).
     * Levels still held from a building that gained focus somewhere else, before the camera
     * came here, say nothing about this terminal. The camera arriving over it with those in
     * hand takes no mark back, and they do not count as Google having a building here either:
     * the wait runs, and ends in our plan, just as it does with no levels at all.
     */
    private fun scheduleGoogleFallback() {
        val identity = snapshot.identity
        val ctx = context
        val center = latestCenter
        val over = ctx != null && ctx.hasFootprint && center != null && IndoorPlanner.contains(ctx.boundary, center)
        val seenHere = over && googleFocusedAtTerminal()
        if (identity != null && snapshot.ownPlanFallback && seenHere) {
            googleAbsent.remove(identity)
            publish(snapshot.copy(ownPlanFallback = false))
            // The plan is Google's again. A pick that was waiting on that has its floor first.
            // Failing that, the floor remembered for the building is owed: a wait for it that
            // ended while our plan stood in changed nothing, and nothing else may come to ask
            // again (no focus event, the camera standing still), so it is scheduled from here.
            // The building has not been dealt with on this showing, whatever was noted before.
            if (!applyPendingFloor()) {
                if (restoredKey != null && restoredKey == googleBuildingKey()) restoredKey = null
                scheduleGoogleRestore()
            }
        }
        val current = snapshot
        // "Nothing from Google here" is no building in focus at this terminal: none at all, or
        // one still held from somewhere else, which says nothing about this place and must not
        // keep our plan from standing in.
        val due = identity != null && over && current.levels.isNotEmpty() &&
            current.knownVenue?.usesBuiltInPlan == true && !current.ownPlanFallback &&
            google != null && !googleFocusedAtTerminal() && settled &&
            (latestZoom ?: 0f) >= GOOGLE_FOCUS_ZOOM
        if (!due) {
            fallbackJob?.cancel(); fallbackJob = null; fallbackFor = null
            return
        }
        if (fallbackFor == identity && fallbackJob?.isActive == true) return
        fallbackJob?.cancel()
        fallbackFor = identity
        fallbackJob = scope.launch {
            delay(googleWaitMs)
            // This wait is over: whatever is decided below, a later call starts afresh.
            fallbackJob = null; fallbackFor = null
            // Ask once more: a focus event can be missed. What Google has now, if it is not
            // what we hold, is read in, and that reading decides (it starts a new wait if there
            // is still nothing here).
            val now = runCatching { google?.levels() }.getOrNull().orEmpty()
            if (now != googleLevels) { refreshGoogleBuilding(); return@launch }
            if (snapshot.identity != identity || !settled) return@launch
            // The same question as when the wait began, asked of things as they are now.
            if (snapshot.ownPlanFallback || googleFocusedAtTerminal()) return@launch
            googleAbsent.add(identity!!)
            publish(snapshot.copy(ownPlanFallback = true))
        }
    }

    /**
     * Whether Google has a building in focus at the terminal on screen: it holds levels, and
     * the building they belong to gained focus with the middle of the map inside the
     * terminal's outline ([googleAnchor]), or within [GOOGLE_FOCUS_SLACK] of it and of no other
     * outline. The outline is OpenStreetMap's and the building Google's, and the two do not
     * trace one wall to the metre: a focus point a few steps outside the line is still this
     * terminal's, unless it is inside the terminal next door or as close to that one's line.
     * This is [outlineAt]'s rule, the same one picks and remembered floors go by.
     *
     * The one test for both directions, so they cannot disagree: our plan stands in only while
     * this is false, and is handed back only once it is true.
     */
    private fun googleFocusedAtTerminal(): Boolean {
        val ctx = context ?: return false
        if (!ctx.hasFootprint || googleLevels.isEmpty()) return false
        val anchor = googleAnchor ?: return false
        if (IndoorPlanner.contains(ctx.boundary, anchor)) return true
        if (IndoorPlanner.boundaryDistance(ctx.boundary, anchor) > GOOGLE_FOCUS_SLACK) return false
        // Beside this terminal's line. Its own outline is among the loaded ones, so the point
        // is this terminal's exactly when the rule names it; null is "between two".
        val mine = ctx.identity.footprint ?: return true
        return outlineAt(anchor) == mine
    }

    /**
     * Android's stand-in for docs/INDOOR.md section 3. iOS reads the airport code from the name
     * of Mapbox's building; Google's indoor buildings have no name and no position. So an
     * airport is found when three things hold at once: Google has a building in focus, the
     * venue list has nothing at the camera centre, and the loaded OpenStreetMap cells have an
     * `aeroway=terminal` outline under the camera centre or within [TERMINAL_REACH] of it.
     * That terminal becomes a venue of radius 2,500 m that uses Google's plan, and is
     * remembered until the app closes.
     */
    private fun detectAirport() {
        val center = latestCenter ?: return
        if (googleLevels.isEmpty() || cameraDistance > KnownVenue.MAX_CAMERA_DISTANCE) return
        if (KnownVenue.at(center, directory.venues.value) != null) return
        val terminal = loadedFeatures
            .filter { it.kind == IndoorFeature.Kind.FOOTPRINT && it.isTerminal && it.coordinates.size >= 4 }
            .map { it to if (IndoorPlanner.contains(it.coordinates, center)) 0.0 else IndoorPlanner.boundaryDistance(it.coordinates, center) }
            .filter { it.second <= TERMINAL_REACH }
            .minByOrNull { it.second }?.first ?: return
        if (foundAirports.containsKey(terminal.key)) return
        foundAirports[terminal.key] = KnownVenue.foundAirport(terminalName = terminal.name, center = terminal.centroid)
        reapply()
    }

    // endregion

    // region Camera

    /**
     * Call as the camera moves (a few times a second is plenty) and when it settles.
     * [zoom] is Google's; [mapHeightDp] is the map view's height, which the distance
     * conversion needs (see [IndoorCamera]).
     *
     * What is stored (memory, disk, bundle) is loaded and drawn at once, for the centre cell
     * and its eight neighbours alike. The network is asked only after the camera has held
     * still for [settleMs], only for the centre cell, and only when [worthFetching] says so.
     */
    fun cameraChanged(center: LatLng, zoom: Float, mapHeightDp: Double = IndoorCamera.DEFAULT_MAP_HEIGHT_DP) {
        val distance = IndoorCamera.distance(zoom, center.latitude, mapHeightDp)
        this.mapHeightDp = mapHeightDp
        cameraDistance = distance
        latestCenter = center
        latestZoom = zoom
        settled = false
        val step = IndoorCamera.zoomStep(distance)
        if (step != zoomStep) zoomStep = step
        val anchor = markerAnchor
        if (anchor == null || Geo.distance(anchor, center) > max(15.0, distance * 0.12)) markerAnchor = center
        // A building already in focus before the first camera position arrived is pinned here.
        if (googleAnchor == null && googleLevels.isNotEmpty()) googleAnchor = center
        pendingFloorCameraMoved(center)
        scheduleGoogleFallback()
        if (distance > KnownVenue.MAX_CAMERA_DISTANCE) {
            loadGeneration += 1
            storedJob?.cancel(); storedJob = null
            applyJob?.cancel(); applyJob = null
            settleJob?.cancel(); settleJob = null
            networkJob?.cancel(); networkJob = null; networkCell = null
            lastCell = null
            clear()
            return
        }
        val cell = IndoorCell.of(center)
        if (cell != lastCell) {
            lastCell = cell
            loadGeneration += 1
            val generation = loadGeneration
            // One cell on the network at a time: the load for the cell just left is dropped.
            networkJob?.cancel(); networkJob = null; networkCell = null
            storedJob?.cancel()
            applyJob?.cancel()
            storedJob = scope.launch {
                cells.loadStored(cell)
                for (neighbour in cell.neighbours) cells.loadStored(neighbour)
                if (generation == loadGeneration) apply(cell, generation)
            }
        } else if (storedJob?.isActive != true) {
            reapply()
        }
        scheduleSettle()
    }

    /** Restarts the wait for a still camera. When it ends, the network may be used. */
    private fun scheduleSettle() {
        settleJob?.cancel()
        val cell = lastCell ?: return
        settleJob = scope.launch {
            delay(settleMs)
            settled = true
            startNetwork(cell)
            ensurePlaces()
            scheduleGoogleFallback()
        }
    }

    /**
     * Whether [cell] is worth a network request. Most of the world has no venue, and asking
     * our tiles (tiles.kovamaps.com, then the site's copy) and the Overpass servers about every street corner is a storm. A cell is asked
     * for only when one of these holds:
     *
     * 1. A listed venue, or an airport found this session, reaches it: the venue's centre is
     *    within its radius plus [IndoorPlanner.NETWORK_REACH] of the cell's square. The reach is
     *    the furthest a building may sit from the camera centre and still be chosen (600 m), so
     *    every camera position that could show a listed venue's building is covered.
     * 2. Google has an indoor building in focus over it. That is how an airport that is not
     *    in the list is found (docs/INDOOR.md section 3), and it needs the terminal's outline.
     * 3. A copy downloaded before has gone stale: the cell is known to exist.
     *
     * Bundled cells and fresh disk copies never reach this; they are loaded without asking.
     * What this leaves out, on purpose: a station or mall that is in no list, is not bundled,
     * and that Google does not map inside. iOS would ask Overpass for it.
     */
    private suspend fun worthFetching(cell: IndoorCell): Boolean {
        if (IndoorPlanner.venueReaches(cell, directory.venues.value) || IndoorPlanner.venueReaches(cell, foundAirports.values)) return true
        if (googleLevels.isNotEmpty() && latestCenter?.let { IndoorCell.of(it) } == cell) return true
        return cells.hasExpiredCopy(cell)
    }

    /**
     * Fetches the centre cell, retrying a failure up to three times with the store's growing
     * pause. The pause belongs to the cell and outlives this job, so panning away and back
     * does not start the sequence again.
     */
    private fun startNetwork(cell: IndoorCell) {
        // A venue table that could not be fetched at launch (no signal on landing) is asked
        // for again when the map settles; the directory itself allows that once a minute.
        scope.launch { directory.refreshIfNeeded() }
        if (cell != lastCell) return
        if (networkCell == cell && networkJob?.isActive == true) return
        networkJob?.cancel()
        networkCell = cell
        val generation = loadGeneration
        networkJob = scope.launch {
            storedJob?.join()
            var failures = 0
            while (generation == loadGeneration) {
                // A cell drawn from an expired copy is loaded, and still worth asking for.
                if (cells.isFresh(cell) || !worthFetching(cell)) return@launch
                when (cells.fetch(cell)) {
                    IndoorCellStore.Fetch.LOADED -> {
                        if (generation == loadGeneration) apply(cell, generation)
                        return@launch
                    }
                    // Switched off: picked up again when the switch flow ticks.
                    IndoorCellStore.Fetch.OFF -> return@launch
                    IndoorCellStore.Fetch.FAILED -> failures += 1
                    IndoorCellStore.Fetch.COOLING -> Unit
                }
                val wait = cells.retryDelay(cell)
                // A long pause is not waited out here; a later settle on this cell tries again.
                if (failures >= IndoorCellStore.QUICK_RETRIES || wait > MAX_INLINE_WAIT_MS) return@launch
                delay(wait.coerceAtLeast(250))
            }
        }
    }

    private fun reapply() {
        val cell = lastCell ?: return
        if (storedJob?.isActive == true) return
        val generation = loadGeneration
        applyJob?.cancel()
        applyJob = scope.launch { apply(cell, generation) }
    }

    private class Resolved(
        val all: List<IndoorFeature>,
        val venue: IndoorPlanner.Venue?,
        val listed: KnownVenue?,
        val found: KnownVenue?,
        val levels: List<Double>,
        val defaultLevel: Double?,
        val loose: List<IndoorFeature>,
    )

    /** Works out the venue and the building under the camera from the loaded cells, then commits both at once. */
    private suspend fun apply(cell: IndoorCell, generation: Int) {
        applySequence += 1
        val sequence = applySequence
        val center = latestCenter ?: return
        val distance = cameraDistance
        val venues = directory.venues.value
        val airports = LinkedHashMap(foundAirports)
        val all = cells.cachedFeatures(listOf(cell) + cell.neighbours)
        val resolved = withContext(Dispatchers.Default) { resolve(all, center, distance, venues, airports) }
        // Only the newest look at the newest data may change the screen.
        if (sequence != applySequence || generation != loadGeneration) return
        commit(resolved)
    }

    private fun commit(resolved: Resolved) {
        loadedFeatures = resolved.all
        val known = resolved.listed ?: resolved.found
        val venue = resolved.venue
        val identity = when {
            venue != null -> VenueIdentity(known?.let(VenueIdentity::venueKey), venue.footprint.key)
            known != null -> VenueIdentity(VenueIdentity.venueKey(known), null)
            else -> null
        }
        if (identity == null) {
            clear()
            afterCommit()
            return
        }
        val old = snapshot
        val previous = context
        val changed = identity != old.identity
        // A floor owed to a place in another venue is not this venue's to take.
        if (pendingFloor?.isFor(identity) == false) dropPendingFloor()
        // Another venue: its places are its own. Nothing of the last venue's list survives.
        if (changed) resetPlaces(identity)
        val features = if (venue == null) emptyList() else (listOf(venue.footprint) + venue.contents).let {
            // Kept as the same list while nothing changed, so the drawn plan isn't rebuilt on every pan.
            if (!changed && sameItems(it, old.features)) old.features else it
        }
        val mapped = if (venue != null) features else resolved.loose.let {
            if (!changed && previous != null && sameItems(it, previous.mapped)) previous.mapped else it
        }
        val mainLevel = when {
            venue != null -> resolved.defaultLevel
            // A mall has no terminal or station outline to draw a plan inside, but the stores
            // someone has mapped with a floor still give their own floor, and their neighbours'.
            resolved.loose.size >= IndoorPlanner.MINIMUM_FEATURES -> IndoorPlanner.defaultLevel(resolved.loose)
            else -> null
        }
        // Searched over the venue itself, not wherever the camera happens to sit.
        val area = if (venue != null) venue.footprint.centroid to venue.footprint.coordinates else IndoorPlanner.venueSearchArea(known!!)
        val keepPois = !changed && previous != null && previous.mapped === mapped && previous.mainLevel == mainLevel
        context = Context(identity, mapped, features, mainLevel, area.first, area.second, hasFootprint = venue != null)
        val levels = resolved.levels.map(::IndoorLevel).let { if (it == old.levels) old.levels else it }
        val selected = old.selectedLevel?.takeIf { !changed && resolved.levels.contains(it) } ?: resolved.defaultLevel
        publish(
            IndoorSnapshot(
                identity = identity,
                listedVenue = resolved.listed,
                foundAirport = resolved.found,
                features = features,
                levels = levels,
                selectedLevel = selected,
                pois = if (keepPois) old.pois else mergedPois(),
                venueName = if (keepPois) old.venueName else builtName(),
                venueIsTerminal = venue?.footprint?.isTerminal == true,
                ownPlanFallback = identity in googleAbsent,
            ),
        )
        if (settled) ensurePlaces()
        afterCommit()
    }

    private fun afterCommit() {
        detectAirport()
        scheduleGoogleRestore()
        scheduleGoogleFallback()
    }

    private fun publish(next: IndoorSnapshot) {
        val old = snapshot
        if (next == old) return
        // Equal lists keep their old instance, so readers keyed on them are not rebuilt.
        snapshot = if (next.pois !== old.pois && next.pois == old.pois) next.copy(pois = old.pois) else next
    }

    private fun sameItems(a: List<IndoorFeature>, b: List<IndoorFeature>): Boolean {
        if (a.size != b.size) return false
        for (i in a.indices) if (a[i] !== b[i]) return false
        return true
    }

    /** No venue under the camera: everything goes, together. */
    private fun clear() {
        dropPendingFloor()
        resetPlaces(null)
        context = null
        publish(IndoorSnapshot.EMPTY)
    }

    // endregion

    // region Places

    /** Makes [identity] the venue the searched places belong to, starting from what the session already has for it. */
    private fun resetPlaces(identity: VenueIdentity?) {
        placesJob?.cancel()
        placesJob = null
        externalFor = identity
        val cached = identity?.let { placesCache[it] }
        externalPlaces = cached.orEmpty()
        placesLoaded = cached != null
        placesRetryAt = 0
    }

    /**
     * Searches for the venue's places once per venue. The request and its answer are both
     * keyed on the venue's identity: an answer for a venue the map has left is dropped.
     */
    private fun ensurePlaces() {
        val ctx = context ?: return
        val search = placeSearch ?: return
        val identity = ctx.identity
        if (externalFor != identity) resetPlaces(identity)
        if (placesLoaded || placesJob?.isActive == true || clock() < placesRetryAt) return
        // Switched off: OpenStreetMap's places alone, until the switch flow ticks.
        if (!allowed()) return
        val center = ctx.center
        val boundary = ctx.boundary
        val radius = boundary.maxOfOrNull { Geo.distance(it, center) } ?: 200.0
        placesJob = scope.launch {
            val found = try {
                search(center, radius)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                null
            }
            if (externalFor != identity || context?.identity != identity) return@launch
            if (found == null) {
                placesRetryAt = clock() + PLACES_RETRY_MS
                return@launch
            }
            val inside = found.filter { IndoorPlanner.contains(boundary, it.coordinate) }
            placesCache[identity] = inside
            externalPlaces = inside
            placesLoaded = true
            if (snapshot.identity == identity) publish(snapshot.copy(pois = mergedPois(), venueName = builtName()))
        }
    }

    private fun mergedPois(): List<IndoorPoi> {
        val ctx = context ?: return emptyList()
        return IndoorPlanner.mergePlaces(ctx.mapped, externalPlaces, ctx.mainLevel)
    }

    private fun builtName(): String? {
        val ctx = context ?: return null
        return IndoorPlanner.venueName(externalPlaces, ctx.features, if (ctx.hasFootprint) ctx.center else null)
    }

    // endregion

    // region Arrival

    /**
     * Call with each location fix. Returns where to move the map, or null.
     *
     * The first good fix inside a venue flies in at 420 m (once per visit) and turns follow
     * on. While follow is on, each later fix that has moved returns the next position at the
     * zoom the map is at. Follow ends when the person moves the map by hand or leaves the
     * venue, pauses while the camera is not free, and comes back with [recenter].
     *
     * @param accuracy the fix's horizontal accuracy in metres; negative when the fix has none.
     * @param cameraIsFree false while the person has moved the map, has a place selected, or
     *   is in directions or navigation. The arrival is still owed once it turns true.
     * @param movedByHand true while the last camera move was the person's own gesture.
     */
    fun locationChanged(location: LatLng, accuracy: Double, cameraIsFree: Boolean, movedByHand: Boolean = false): IndoorFlight? {
        if (movedByHand) following = false
        val found = foundAirports.values.minByOrNull { Geo.distance(it.center, location) }
        val venue = VenueArrival.venue(location, directory.venues.value, found)
        val good = !accuracy.isNaN() && accuracy >= 0 && accuracy <= VenueArrival.MAXIMUM_ACCURACY
        if (good) {
            lastFix = location
            lastFixInVenue = venue != null
            venueOfLastFix = venue
            // A vague fix never ends a visit, so it never ends follow either.
            if (venue == null) following = false
        }
        if (arrival.venueToPresent(accuracy, venue, cameraIsFree) != null) {
            following = true
            followTarget = location
            arrivalAt = clock()
            return IndoorFlight(location, arrivalZoom(location))
        }
        if (!following || !cameraIsFree || !good || venue == null) return null
        if (followTarget?.let { Geo.distance(it, location) < FOLLOW_STEP } == true) return null
        followTarget = location
        return IndoorFlight(location, latestZoom ?: arrivalZoom(location))
    }

    /**
     * The recenter button. Inside a venue it goes back to the person at floor-plan zoom and
     * turns follow on again; null anywhere else, where the ordinary recenter applies.
     */
    fun recenter(): IndoorFlight? {
        val here = lastFix ?: return null
        if (!lastFixInVenue) return null
        following = true
        followTarget = here
        return IndoorFlight(here, arrivalZoom(here))
    }

    /**
     * True for a moment after an arrival flight starts. The map's first-fix recenter (zoom 15)
     * is produced separately; whichever of the two comes second would win, so the host drops
     * the recenter while this is true and the arrival always has the last word.
     */
    val arrivalInFlight: Boolean get() = arrivalAt?.let { clock() - it < ARRIVAL_HOLD_MS } == true

    private fun arrivalZoom(at: LatLng): Float = IndoorCamera.zoom(VenueArrival.CAMERA_DISTANCE, at.latitude, mapHeightDp)

    // endregion

    companion object {
        /** Camera distance a directory row flies to (docs/INDOOR.md section 7). */
        const val DIRECTORY_DISTANCE = 220.0
        /** How far outside a terminal's outline the camera centre may sit and still be "at" it. */
        const val TERMINAL_REACH = 150.0
        /** How long the camera must hold still before the network is used. */
        const val SETTLE_MS = 600L
        /** How long a settled map waits for Google's building before our plan stands in. */
        const val GOOGLE_WAIT_MS = 4_000L
        /** Google only brings a building into focus close in; further out its silence means nothing. */
        const val GOOGLE_FOCUS_ZOOM = 17.5f
        /** The longest a retry pause is waited out in place. */
        const val MAX_INLINE_WAIT_MS = 10_000L
        const val PLACES_RETRY_MS = 60_000L
        /** How long after a directory pick a newly focused building still takes the row's floor. */
        const val PENDING_FLOOR_MS = 4_000L
        /** How near the row's coordinate the camera must be for the building in focus to be the row's. */
        const val PENDING_FLOOR_REACH = 40.0
        /** How long an arriving camera waits for the building there to take focus before the floor is given. */
        const val PENDING_FLOOR_FOCUS_MS = 300L
        /** Two focus points this close, inside one mapped outline with the same venue and level names, are one Google building. */
        const val GOOGLE_BUILDING_REACH = 120.0
        /** A Google focus point this far outside a terminal's outline still counts as the terminal's. */
        const val GOOGLE_FOCUS_SLACK = 15.0
        /** With no outline to go by, only focus points this close are taken for one building. */
        const val GOOGLE_BUILDING_NEAR = 40.0
        /** Hand-chosen floors remembered for the session. */
        const val MAX_FLOOR_CHOICES = 64
        /** Metres the person must move before a followed map moves with them. */
        const val FOLLOW_STEP = 3.0
        const val ARRIVAL_HOLD_MS = 1_500L

        /** [outlineAt] over [features]: the outline holding [point], else the only one within [GOOGLE_FOCUS_SLACK] of it. */
        internal fun outlineOf(features: List<IndoorFeature>, point: LatLng): IndoorFeature.Key? {
            var beside: IndoorFeature.Key? = null
            var besideSeveral = false
            for (feature in features) {
                if (feature.kind != IndoorFeature.Kind.FOOTPRINT || feature.coordinates.size < 4) continue
                if (IndoorPlanner.contains(feature.coordinates, point)) return feature.key
                if (IndoorPlanner.boundaryDistance(feature.coordinates, point) <= GOOGLE_FOCUS_SLACK) {
                    if (beside != null && beside != feature.key) besideSeveral = true
                    beside = feature.key
                }
            }
            return beside.takeIf { !besideSeveral }
        }

        /**
         * The venue and the building for one camera position, decided together.
         *
         * A building that belongs to a listed venue ([IndoorPlanner.owner]) is only chosen
         * under that venue: with the camera inside venue A, B's building is passed over even
         * when it is the nearest. And a building chosen with no listed venue at the camera
         * centre brings its owner with it, so the title and the choice of renderer are that
         * building's own.
         */
        private fun resolve(
            all: List<IndoorFeature>,
            center: LatLng,
            distance: Double,
            venues: List<KnownVenue>,
            airports: Map<IndoorFeature.Key, KnownVenue>,
        ): Resolved {
            val seen = HashSet<IndoorFeature.Key>()
            val unique = all.filter { seen.add(it.key) }
            val atCamera = KnownVenue.at(center, venues)
            val owners = HashMap<IndoorFeature.Key, KnownVenue?>()
            fun ownerOf(footprint: IndoorFeature): KnownVenue? {
                if (!owners.containsKey(footprint.key)) owners[footprint.key] = IndoorPlanner.owner(footprint, venues)
                return owners[footprint.key]
            }
            val venue = IndoorPlanner.selectVenue(unique, center, IndoorPlanner.venueRadius(distance)) { footprint ->
                atCamera == null || ownerOf(footprint).let { it == null || it == atCamera }
            }
            val listed = atCamera ?: venue?.let { ownerOf(it.footprint) }
            val found = if (listed != null) null else venue?.let { airports[it.footprint.key] }
                ?: airports.values.filter { Geo.distance(it.center, center) <= it.radius }.minByOrNull { Geo.distance(it.center, center) }
            val known = listed ?: found
            val loose = if (venue == null && known != null) {
                val boundary = IndoorPlanner.venueSearchArea(known).second
                unique.filter { it.kind != IndoorFeature.Kind.FOOTPRINT && it.levels.isNotEmpty() && IndoorPlanner.contains(boundary, it.centroid) }
            } else emptyList()
            return Resolved(
                all = unique,
                venue = venue,
                listed = listed,
                found = found,
                levels = venue?.contents.orEmpty().flatMap { it.levels }.distinct().sorted(),
                defaultLevel = venue?.let { IndoorPlanner.defaultLevel(it.contents) },
                loose = loose,
            )
        }
    }
}

/**
 * Drawable shapes kept from one frame to the next, by feature identity. A feature that keeps
 * its identity but changes its geometry, kind or fill (a refreshed cell) gets a new shape; the
 * old one is never drawn for it.
 */
class IndoorShapeCache<T : Any>(private val limit: Int = 6_000, private val build: (IndoorFeature) -> T) {
    private class Entry<T>(val feature: IndoorFeature, val shape: T)

    private val entries = HashMap<IndoorFeature.Key, Entry<T>>()

    val size: Int get() = entries.size

    fun shape(feature: IndoorFeature): T {
        val key = feature.key
        val entry = entries[key]
        if (entry != null && (entry.feature === feature || matches(entry.feature, feature))) return entry.shape
        if (entry == null && entries.size >= limit) entries.clear()
        return build(feature).also { entries[key] = Entry(feature, it) }
    }

    private fun matches(a: IndoorFeature, b: IndoorFeature): Boolean =
        a.kind == b.kind && a.isArea == b.isArea && (a.coordinates === b.coordinates || a.coordinates == b.coordinates)
}

@Composable
fun rememberIndoorState(services: IndoorServices): IndoorState {
    val scope = rememberCoroutineScope()
    return remember(services) {
        IndoorState(scope, services.cells, services.directory, services.placeSearch, services.allowed, services.arrival, services.switchChanges)
    }
}
