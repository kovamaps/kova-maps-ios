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
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** One entry of the floor button. */
@Immutable
data class FloorOption(val key: String, val label: String)

/** What the floor button shows: the building's floors, highest first, and the one on screen. */
@Immutable
data class FloorControl(val options: List<FloorOption>, val selectedKey: String?)

/** Where to fly the map: a target and a Google zoom level. */
@Immutable
data class IndoorFlight(val target: LatLng, val zoom: Float)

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
}

/**
 * Decides when the map is looking into a building that has a floor plan, which renderer draws
 * it (Google's own indoor plan or ours from OpenStreetMap cells), and which floor shows.
 * Port of `IndoorViewModel.swift`, with Google's indoor buildings in place of Mapbox's.
 *
 * All methods and state are for the main thread ([scope] must run there).
 */
@Stable
class IndoorState(
    private val scope: CoroutineScope,
    private val cells: IndoorCellStore,
    private val directory: VenueDirectory,
    private val placeSearch: IndoorPlaceSearch?,
    private val allowed: () -> Boolean = { true },
    private val arrival: VenueArrival = VenueArrival(),
) {
    // region Observable state

    /** The chosen building and what is inside it, on every floor. */
    var features by mutableStateOf<List<IndoorFeature>>(emptyList()); private set
    var levels by mutableStateOf<List<IndoorLevel>>(emptyList()); private set
    var selectedLevel by mutableStateOf<Double?>(null); private set
    /** Every place in the venue: Google's (no floor) merged with OpenStreetMap's (with floors). */
    var pois by mutableStateOf<List<IndoorPoi>>(emptyList()); private set
    /** What the building calls itself: "Grand Central Terminal", "Terminal 4". */
    var venueName by mutableStateOf<String?>(null); private set
    private var listedVenue by mutableStateOf<KnownVenue?>(null)
    private var foundAirport by mutableStateOf<KnownVenue?>(null)
    private var venueIsTerminal by mutableStateOf(false)
    /** Camera distance in steps of 1.4x; the raw distance changes every frame of a pinch. */
    var zoomStep by mutableIntStateOf(0); private set
    private var googleFloors by mutableStateOf<List<FloorOption>>(emptyList())
    private var googleActiveKey by mutableStateOf<String?>(null)

    // endregion

    private var cameraDistance = Double.MAX_VALUE
    private var mapHeightDp = IndoorCamera.DEFAULT_MAP_HEIGHT_DP
    private var latestCenter: LatLng? = null
    private var lastCell: IndoorCell? = null
    private var loadJob: Job? = null
    private var applyJob: Job? = null
    private var loadGeneration = 0
    private var applySequence = 0
    private var venueId: Long? = null
    private var venueBoundary: List<LatLng> = emptyList()
    private var venueCenter: LatLng? = null
    /** The floor most of the venue is on: where places with no floor of their own are shown. */
    private var mainLevel: Double? = null
    /** Mapped places with a floor inside a listed venue that has no outline of its own (a mall). */
    private var looseFeatures: List<IndoorFeature> = emptyList()
    /** Everything in the loaded cells, for finding the terminal Google's building belongs to. */
    private var loadedFeatures: List<IndoorFeature> = emptyList()
    private var externalPlaces: List<IndoorPoi> = emptyList()
    private var placesCenter: LatLng? = null
    private var placesLoaded = false
    private var placesJob: Job? = null
    /** Terminals Google has shown a floor plan for this session, by footprint id. */
    private val foundAirports = LinkedHashMap<Long, KnownVenue>()
    private var map: GoogleMap? = null

    init {
        scope.launch { directory.refreshIfNeeded() }
        // A venue added in the dashboard arrives mid-session: look again without waiting for a pan.
        scope.launch { directory.venues.drop(1).collect { refreshVenue(); reapply() } }
    }

    // region What the screen reads

    /** The listed venue under the camera, else an airport the map found on its own. */
    val knownVenue: KnownVenue? get() = listedVenue ?: foundAirport

    /** True while there is a mapped building under the camera worth drawing. */
    val isShowing: Boolean get() = levels.isNotEmpty() && selectedLevel != null

    /**
     * Our OpenStreetMap plan draws only where the base map has none of its own: everywhere
     * except the airports Google draws inside (docs/INDOOR.md sections 1 and 7a).
     */
    val drawsOwnFloorPlan: Boolean get() = isShowing && knownVenue?.usesBuiltInPlan != true

    /**
     * Pass to `MapProperties.isIndoorEnabled`. Google's plan is switched off while ours draws,
     * so a station is never drawn twice. The one exception is a terminal that is not in the
     * venue list: Google stays on there, because its building coming into focus is the only way
     * to learn that Google maps that airport inside (see [detectAirport]).
     */
    val googleIndoorEnabled: Boolean get() = !drawsOwnFloorPlan || (listedVenue == null && venueIsTerminal)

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
        if (drawsOwnFloorPlan) {
            val value = key.toDoubleOrNull() ?: return
            if (levels.any { it.value == value }) selectedLevel = value
            return
        }
        val index = key.toIntOrNull() ?: return
        val level = map?.focusedBuilding?.levels?.getOrNull(index) ?: return
        level.activate()
        googleActiveKey = key
    }

    /**
     * A directory row was picked: switch to its floor and return where to fly, at the 220 m
     * the spec gives. Only our own plan changes floor; a place's OpenStreetMap floor number
     * can't be matched to one of Google's levels with any confidence.
     */
    fun select(poi: IndoorPoi): IndoorFlight {
        val current = selectedLevel
        if (current == null || !poi.floors.contains(current)) {
            poi.floors.firstOrNull { floor -> levels.any { it.value == floor } }?.let { selectedLevel = it }
        }
        return IndoorFlight(poi.coordinate, IndoorCamera.zoom(DIRECTORY_DISTANCE, poi.coordinate.latitude, mapHeightDp))
    }

    // endregion

    // region Google's indoor buildings

    /** Pass to `GoogleMap(indoorStateChangeListener = …)`. */
    val googleListener: IndoorStateChangeListener = object : IndoorStateChangeListener {
        override fun onIndoorBuildingFocused() = refreshGoogleBuilding()
        override fun onIndoorLevelActivated(building: IndoorBuilding) = refreshGoogleBuilding()
    }

    /** Called by the overlay once the map exists, and with null when it goes away. */
    fun attach(map: GoogleMap?) {
        this.map = map
        refreshGoogleBuilding()
    }

    fun refreshGoogleBuilding() {
        val building = runCatching { map?.focusedBuilding }.getOrNull()
        val floors = building?.levels.orEmpty().mapIndexed { index, level ->
            FloorOption(index.toString(), IndoorFloors.googleLabel(level.shortName, level.name))
        }
        if (floors != googleFloors) googleFloors = floors
        val active = building?.activeLevelIndex?.takeIf { it >= 0 }?.toString()
        if (active != googleActiveKey) googleActiveKey = active
        detectAirport()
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
        if (googleFloors.isEmpty() || cameraDistance > KnownVenue.MAX_CAMERA_DISTANCE) return
        if (KnownVenue.at(center, directory.venues.value) != null) return
        val terminal = loadedFeatures
            .filter { it.kind == IndoorFeature.Kind.FOOTPRINT && it.isTerminal && it.coordinates.size >= 4 }
            .map { it to if (IndoorPlanner.contains(it.coordinates, center)) 0.0 else IndoorPlanner.boundaryDistance(it.coordinates, center) }
            .filter { it.second <= TERMINAL_REACH }
            .minByOrNull { it.second }?.first ?: return
        if (foundAirports.containsKey(terminal.id)) return
        foundAirports[terminal.id] = KnownVenue.foundAirport(terminalName = terminal.name, center = terminal.centroid)
        refreshVenue()
        reapply()
    }

    // endregion

    // region Camera

    /**
     * Call as the camera moves (a few times a second is plenty) and when it settles.
     * [zoom] is Google's; [mapHeightDp] is the map view's height, which the distance
     * conversion needs (see [IndoorCamera]).
     */
    fun cameraChanged(center: LatLng, zoom: Float, mapHeightDp: Double = IndoorCamera.DEFAULT_MAP_HEIGHT_DP) {
        val distance = IndoorCamera.distance(zoom, center.latitude, mapHeightDp)
        this.mapHeightDp = mapHeightDp
        cameraDistance = distance
        latestCenter = center
        refreshVenue()
        val step = IndoorCamera.zoomStep(distance)
        if (step != zoomStep) zoomStep = step
        if (distance > KnownVenue.MAX_CAMERA_DISTANCE) {
            loadGeneration += 1
            loadJob?.cancel(); loadJob = null
            applyJob?.cancel(); applyJob = null
            lastCell = null
            reset()
            return
        }
        val cell = IndoorCell.of(center)
        if (cell != lastCell || loadJob == null) {
            lastCell = cell
            loadGeneration += 1
            val generation = loadGeneration
            loadJob?.cancel()
            applyJob?.cancel()
            // Started only after it is stored, so a load that fails at once can clear itself.
            val job = scope.launch(start = CoroutineStart.LAZY) {
                var loaded = cells.hasLoaded(cell)
                var attempt = 0
                // A failed load isn't cached; it is retried up to three times with a growing pause.
                while (!loaded && attempt < 3 && allowed()) {
                    if (attempt > 0) delay(attempt * 3_000L)
                    loaded = cells.load(cell)
                    attempt += 1
                }
                // The centre cell may use the network; its eight neighbours never do.
                for (neighbour in cell.neighbours) cells.loadStoredOnly(neighbour)
                if (generation != loadGeneration) return@launch
                // Still not loaded: forget the task, so the next camera move tries again.
                if (!loaded) loadJob = null
                apply(cell, generation)
            }
            loadJob = job
            job.start()
        } else {
            val generation = loadGeneration
            applyJob?.cancel()
            applyJob = scope.launch { apply(cell, generation) }
        }
    }

    private fun refreshVenue() {
        val center = latestCenter
        val near = center != null && cameraDistance <= KnownVenue.MAX_CAMERA_DISTANCE
        // The listed venue only counts while the camera is within 1,400 m.
        val listed = if (near) KnownVenue.at(center!!, directory.venues.value) else null
        val found = if (near) foundAirports.values
            .filter { Geo.distance(it.center, center!!) <= it.radius }
            .minByOrNull { Geo.distance(it.center, center!!) } else null
        if (listed != listedVenue) listedVenue = listed
        if (found != foundAirport) foundAirport = found
    }

    private fun reapply() {
        val cell = lastCell ?: return
        val generation = loadGeneration
        applyJob?.cancel()
        applyJob = scope.launch { apply(cell, generation) }
    }

    private class Resolved(
        val all: List<IndoorFeature>,
        val venue: IndoorPlanner.Venue?,
        val levels: List<Double>,
        val defaultLevel: Double?,
        val loose: List<IndoorFeature>,
    )

    /** Works out the building under the camera from the loaded cells, then commits it. */
    private suspend fun apply(cell: IndoorCell, generation: Int) {
        applySequence += 1
        val sequence = applySequence
        val center = latestCenter ?: return
        val distance = cameraDistance
        val known = knownVenue
        val all = cells.cachedFeatures(listOf(cell) + cell.neighbours)
        val resolved = withContext(Dispatchers.Default) {
            val seen = HashSet<Long>()
            val unique = all.filter { seen.add(it.id) }
            val venue = IndoorPlanner.selectVenue(unique, center, IndoorPlanner.venueRadius(distance))
            val loose = if (venue == null && known != null) {
                // A mall has no terminal or station outline to draw a plan inside, but the
                // stores someone has mapped with a floor still give their own floor, and their
                // neighbours'.
                val boundary = IndoorPlanner.venueSearchArea(known).second
                unique.filter { it.kind != IndoorFeature.Kind.FOOTPRINT && it.levels.isNotEmpty() && IndoorPlanner.contains(boundary, it.centroid) }
            } else emptyList()
            Resolved(
                all = unique,
                venue = venue,
                levels = venue?.contents.orEmpty().flatMap { it.levels }.distinct().sorted(),
                defaultLevel = venue?.let { IndoorPlanner.defaultLevel(it.contents) },
                loose = loose,
            )
        }
        // Only the newest look at the newest data may change the screen.
        if (sequence != applySequence || generation != loadGeneration) return
        commit(resolved, center)
    }

    private fun commit(resolved: Resolved, center: LatLng) {
        loadedFeatures = resolved.all
        val venue = resolved.venue
        if (venue == null) {
            // Only clear what a mapped building left behind; resetting on every camera move
            // would cancel the place search below before it ever finished.
            if (venueId != null || features.isNotEmpty()) reset()
            val known = knownVenue
            if (known != null) {
                if (!sameItems(resolved.loose, looseFeatures)) {
                    looseFeatures = resolved.loose
                    mainLevel = if (resolved.loose.size >= IndoorPlanner.MINIMUM_FEATURES) IndoorPlanner.defaultLevel(resolved.loose) else null
                    if (placesLoaded) rebuildPois()
                }
                // No floor plan here, but the venue is listed: its places fill the directory.
                // Searched over the venue itself, not wherever the camera happens to sit.
                val area = IndoorPlanner.venueSearchArea(known)
                venueBoundary = area.second
                loadPlacesIfNeeded(area.first)
            }
            detectAirport()
            return
        }
        if (venueId != venue.footprint.id) reset()
        venueId = venue.footprint.id
        venueBoundary = venue.footprint.coordinates
        venueCenter = venue.footprint.centroid
        mainLevel = resolved.defaultLevel
        if (venue.footprint.isTerminal != venueIsTerminal) venueIsTerminal = venue.footprint.isTerminal
        val scoped = listOf(venue.footprint) + venue.contents
        val changed = !sameItems(scoped, features)
        // Kept as the same list while nothing changed, so the drawn plan isn't rebuilt on every pan.
        if (changed) features = scoped
        loadPlacesIfNeeded(venueCenter ?: center)
        if (changed) rebuildPois()
        val newLevels = resolved.levels.map(::IndoorLevel)
        if (newLevels != levels) levels = newLevels
        val previous = selectedLevel
        if (previous == null || !resolved.levels.contains(previous)) selectedLevel = resolved.defaultLevel
        detectAirport()
    }

    private fun sameItems(a: List<IndoorFeature>, b: List<IndoorFeature>): Boolean {
        if (a.size != b.size) return false
        for (i in a.indices) if (a[i] !== b[i]) return false
        return true
    }

    private fun reset() {
        placesJob?.cancel()
        placesJob = null
        externalPlaces = emptyList()
        placesCenter = null
        placesLoaded = false
        venueId = null
        venueBoundary = emptyList()
        venueCenter = null
        looseFeatures = emptyList()
        mainLevel = null
        if (features.isNotEmpty()) features = emptyList()
        if (levels.isNotEmpty()) levels = emptyList()
        if (selectedLevel != null) selectedLevel = null
        if (pois.isNotEmpty()) pois = emptyList()
        if (venueName != null) venueName = null
        if (venueIsTerminal) venueIsTerminal = false
    }

    // endregion

    // region Places

    private fun loadPlacesIfNeeded(center: LatLng) {
        val previous = placesCenter
        if (previous != null && Geo.distance(previous, center) < 150) return
        val search = placeSearch
        if (search == null || !allowed()) {
            // OpenStreetMap's places alone.
            if (!placesLoaded) { placesLoaded = true; rebuildPois() }
            return
        }
        placesCenter = center
        placesLoaded = false
        placesJob?.cancel()
        val requested = venueId
        val boundary = venueBoundary
        val radius = boundary.maxOfOrNull { Geo.distance(it, center) } ?: 200.0
        placesJob = scope.launch {
            val found = try {
                search(center, radius)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                emptyList()
            }
            if (venueId != requested) return@launch
            externalPlaces = found.filter { IndoorPlanner.contains(venueBoundary, it.coordinate) }
            placesLoaded = true
            rebuildPois()
        }
    }

    private fun rebuildPois() {
        val mapped = features.ifEmpty { looseFeatures }
        pois = IndoorPlanner.mergePlaces(mapped, externalPlaces, mainLevel)
        val name = IndoorPlanner.venueName(externalPlaces, features, venueCenter)
        if (name != venueName) venueName = name
    }

    // endregion

    // region Arrival

    /**
     * Call with each location fix. Returns where to fly when the person has just arrived inside
     * a venue (once per visit), else null.
     *
     * @param accuracy the fix's horizontal accuracy in metres; negative when the fix has none.
     * @param cameraIsFree false while the person has moved the map, has a place selected, or
     *   is in directions or navigation. The arrival is still owed once it turns true.
     */
    fun locationChanged(location: LatLng, accuracy: Double, cameraIsFree: Boolean): IndoorFlight? {
        val found = foundAirports.values.minByOrNull { Geo.distance(it.center, location) }
        val venue = VenueArrival.venue(location, directory.venues.value, found)
        arrival.venueToPresent(accuracy, venue, cameraIsFree) ?: return null
        return IndoorFlight(location, IndoorCamera.zoom(VenueArrival.CAMERA_DISTANCE, location.latitude, mapHeightDp))
    }

    // endregion

    companion object {
        /** Camera distance a directory row flies to (docs/INDOOR.md section 7). */
        const val DIRECTORY_DISTANCE = 220.0
        /** How far outside a terminal's outline the camera centre may sit and still be "at" it. */
        const val TERMINAL_REACH = 150.0
    }
}

@Composable
fun rememberIndoorState(services: IndoorServices): IndoorState {
    val scope = rememberCoroutineScope()
    return remember(services) {
        IndoorState(scope, services.cells, services.directory, services.placeSearch, services.allowed, services.arrival)
    }
}
