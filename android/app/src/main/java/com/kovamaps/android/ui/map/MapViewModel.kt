@file:OptIn(kotlinx.coroutines.FlowPreview::class)
package com.kovamaps.android.ui.map

import android.app.Application
import android.location.Location
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.kovamaps.android.data.store.LocalStore
import com.kovamaps.android.KovaApp
import com.kovamaps.android.data.gemini.KovaAssistant
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.location.ageMs
import com.kovamaps.android.data.location.isFresh
import com.kovamaps.android.data.location.cameraFix
import com.kovamaps.android.data.location.toLatLng
import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.model.RecentSearch
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.navigation.NavigationEngine
import com.kovamaps.android.data.navigation.NavigationService
import com.kovamaps.android.data.navigation.SavedTrip
import com.kovamaps.android.data.navigation.TripLedger
import com.kovamaps.android.data.navigation.VoiceGuidance
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.reports.IncidentKind
import com.kovamaps.android.data.reports.ReportedIncident
import com.kovamaps.android.data.weather.WeatherService
import com.kovamaps.android.ui.common.Format
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.flow.updateAndGet
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ensureActive
import java.util.UUID

/** Which bottom sheet is showing. One state machine so the map and the sheet never disagree. */
/** When a trip should happen. Leave-at works for drive and transit, arrive-by for transit only (Routes API). */
sealed interface Timing {
    data object Now : Timing
    data class LeaveAt(val at: java.time.Instant) : Timing
    data class ArriveBy(val at: java.time.Instant) : Timing
}

sealed interface Sheet {
    data object Search : Sheet
    data class PlaceDetail(val place: Place, val loading: Boolean = false) : Sheet
    data class Directions(
        val destination: Place,
        val mode: TravelMode,
        val routes: List<Route>,
        val selectedId: String?,
        val loading: Boolean,
        val error: String? = null,
        val stops: List<Place> = emptyList(),
        val timing: Timing = Timing.Now,
    ) : Sheet {
        val selected: Route? get() = routes.firstOrNull { it.id == selectedId } ?: routes.firstOrNull()
    }
    data object Navigating : Sheet
}

/**
 * Shown beside the map on a driving trip.
 *
 * [limit] is the number on the sign, and the sign is the local one: miles an hour inside the
 * United States' rectangle ([usSign]), kilometres an hour in the red ring everywhere else,
 * whatever units the rider chose. A sign carries no unit, so a converted number on it (105 on a
 * US rectangle for a posted 65) would read as the posted one. Null when no posted limit is known
 * for this road.
 *
 * [speed] is the rider's own speed in the units they chose, labelled with [unit]. [over] is
 * judged in those units too, so it does not depend on which sign is drawn.
 */
data class Speedometer(val speed: Int?, val limit: Int?, val unit: String, val usSign: Boolean = unit == "mph", val over: Boolean = false) {
    /** The units the sign's number is in, spoken out for a screen reader, since the sign does not show them. */
    val limitUnitWords: String get() = if (usSign) "miles per hour" else "kilometres per hour"
    val speedUnitWords: String get() = if (unit == "mph") "miles per hour" else "kilometres per hour"

    companion object {
        /**
         * [metresPerSecond] is the car's speed, [limitKph] the posted limit, [usesMiles] the
         * rider's choice of units and [usSign] whether the road is in the United States.
         */
        fun of(metresPerSecond: Float?, limitKph: Int?, usesMiles: Boolean, usSign: Boolean): Speedometer {
            val speed = metresPerSecond?.let { Math.round(it * if (usesMiles) 2.23694f else 3.6f) }
            val limit = limitKph?.let { com.kovamaps.android.data.speed.SpeedLimitService.inUnits(it, miles = usSign) }
            // Compared as the two numbers the rider would compare: both in their own units.
            val limitInRidersUnits = limitKph?.let { com.kovamaps.android.data.speed.SpeedLimitService.inUnits(it, miles = usesMiles) }
            return Speedometer(speed, limit, if (usesMiles) "mph" else "km/h", usSign, over = speed != null && limitInRidersUnits != null && speed > limitInRidersUnits)
        }
    }
}

data class NavigationState(
    val destination: Place,
    val mode: TravelMode,
    val route: Route,
    val progress: NavigationEngine.Progress?,
    val rerouting: Boolean = false,
    val arrived: Boolean = false,
    val muted: Boolean = false,
    val stopsRemaining: Int = 0,
)

sealed interface CameraRequest {
    data class Center(val target: LatLng, val zoom: Float = 15.5f, val animate: Boolean = true) : CameraRequest
    data class Fit(val points: List<LatLng>, val paddingPx: Int = 120) : CameraRequest
    data class Follow(val target: LatLng, val bearing: Float, val zoom: Float, val tilt: Float) : CameraRequest
    data object Reset : CameraRequest
}

enum class MapStyle(val label: String) { STANDARD("Standard map"), TRANSIT("Transit map"), SATELLITE("Satellite"), TERRAIN("Terrain") }

/** No owner known yet: the app has not settled on whose session it holds. Never an account id. */
private const val UNSETTLED = "\u0000unsettled"

class MapViewModel(application: Application) : AndroidViewModel(application) {
    private val graph = (application as KovaApp).graph
    val config = graph.config
    val store = graph.store
    val sync = graph.sync
    val assistant: KovaAssistant = graph.assistant
    private val places = graph.places
    private val routes = graph.routes
    private val locationRepo = graph.location
    val settingsRepo = graph.settings

    private val _sheet = MutableStateFlow<Sheet>(Sheet.Search)
    val sheet: StateFlow<Sheet> = _sheet.asStateFlow()

    private val _location = MutableStateFlow<Location?>(null)
    val location: StateFlow<Location?> = _location.asStateFlow()
    val hasLocationPermission = MutableStateFlow(locationRepo.hasPermission)

    private val _camera = MutableSharedFlow<CameraRequest>(extraBufferCapacity = 8)
    val camera: SharedFlow<CameraRequest> = _camera

    private val _query = MutableStateFlow("")
    val query: StateFlow<String> = _query.asStateFlow()
    private val _suggestions = MutableStateFlow<List<PlacesService.Suggestion>>(emptyList())
    val suggestions: StateFlow<List<PlacesService.Suggestion>> = _suggestions.asStateFlow()
    private val _results = MutableStateFlow<List<Place>>(emptyList())
    val results: StateFlow<List<Place>> = _results.asStateFlow()
    private val _searching = MutableStateFlow(false)
    val searching: StateFlow<Boolean> = _searching.asStateFlow()
    private val _searchError = MutableStateFlow<String?>(null)
    val searchError: StateFlow<String?> = _searchError.asStateFlow()
    private val _activeCategory = MutableStateFlow<PlacesService.Category?>(null)
    val activeCategory: StateFlow<PlacesService.Category?> = _activeCategory.asStateFlow()

    private val _discover = MutableStateFlow<List<Pair<String, List<Place>>>>(emptyList())
    val discover: StateFlow<List<Pair<String, List<Place>>>> = _discover.asStateFlow()

    private val _weather = MutableStateFlow<WeatherService.Current?>(null)
    val weather: StateFlow<WeatherService.Current?> = _weather.asStateFlow()

    private val _navigation = MutableStateFlow<NavigationState?>(null)
    val navigation: StateFlow<NavigationState?> = _navigation.asStateFlow()

    private val _incidents = MutableStateFlow<List<ReportedIncident>>(emptyList())
    val incidents: StateFlow<List<ReportedIncident>> = _incidents.asStateFlow()

    private val _mapStyle = MutableStateFlow(MapStyle.STANDARD)
    val mapStyle: StateFlow<MapStyle> = _mapStyle.asStateFlow()
    private val _trafficLayer = MutableStateFlow(false)
    val trafficLayer: StateFlow<Boolean> = _trafficLayer.asStateFlow()

    private val _toast = MutableSharedFlow<String>(extraBufferCapacity = 4)
    val toast: SharedFlow<String> = _toast
    private val _tripStorageWarning = MutableStateFlow<String?>(null)
    val tripStorageWarning = _tripStorageWarning.asStateFlow()
    fun dismissTripStorageWarning(warning: String) { _tripStorageWarning.compareAndSet(warning, null) }

    /** Set by the activity when launched for the assistant or favorites. */
    val requestedPanel = MutableStateFlow<String?>(null)

    private var locationJob: Job? = null
    private var searchJob: Job? = null
    private var directionsJob: Job? = null
    private var discoverJob: Job? = null
    private var sessionToken: String? = null
    private val autocomplete = MutableStateFlow<AutocompleteRequest?>(null)
    private var voice: VoiceGuidance? = null
    private var spoken = HashSet<String>()
    private var engine: NavigationEngine? = null
    private val guidance by lazy { graph.driveGuidance(viewModelScope) }
    /** Lanes for the next maneuver, once it is close. Empty when there is nothing to show. */
    val lanes: StateFlow<com.kovamaps.android.data.navigation.DriveGuidance.LaneStrip?> get() = guidance.lanes
    /** The camera warning for the drive, shared with the car's screen: see [com.kovamaps.android.data.cameras.CameraAlertCenter]. */
    val cameraAlert get() = graph.cameraAlerts.current
    val cameras get() = graph.cameras.cameras
    /** Lights and stop signs on the route near the car. */
    val trafficSignals get() = graph.trafficSignals.nearby
    /** Which route reply may still act on the trip: see [TripLedger]. */
    private val trips = TripLedger()
    /**
     * Whose trip is running or saved: the owner of the lists on screen when it began (null for
     * signed out). [UNSETTLED] until the app knows whose session it holds.
     */
    // Seeded at construction, so a change before the watcher first runs is still seen as one.
    private var tripOwner: String? = if (store.loaded.value) store.owner.value else UNSETTLED
    /** The sign-in ([SyncCoordinator.accountEpoch]) [tripOwner] was seen under: the same person signed in afresh is a change too. */
    private var tripEpoch: Long = sync.accountEpoch.value

    private val _speedometer = MutableStateFlow<Speedometer?>(null)
    /** The car's speed in the rider's units and the posted limit as the local sign writes it, during a driving trip. */
    val speedometer: StateFlow<Speedometer?> = _speedometer.asStateFlow()
    private var discoverCenter: LatLng? = null
    private var hasCenteredOnUser = false

    val userLatLng: LatLng? get() = _location.value?.toLatLng()

    /** Where the map is looking; updated by the screen when the camera settles. */
    @Volatile var mapCenter: LatLng? = null

    /** The anchor for "nearby": the user when known, otherwise the area on screen. */
    val searchCenter: LatLng? get() = userLatLng ?: mapCenter

    init {
        // The home-screen widget follows favorites from the app's own scope (AppGraph.sync).
        viewModelScope.launch {
            settingsRepo.settings.collect {
                com.kovamaps.android.data.store.SettingsRepository.units = it.units; _trafficLayer.value = it.showTraffic
                // A change of units redraws the sign and the speed at once, not at the next limit.
                _navigation.value?.let { nav -> updateSpeedometer(nav.mode, _location.value, guidance.speedLimitKph.value) }
            }
        }
        sync.start()
        viewModelScope.launch {
            sync.sessionGeneration.drop(1).collect {
                clearSearch()
                placeLookups.begin()
                discoverJob?.cancel()
                discoverCenter = null
                _discover.value = emptyList()
                if (_sheet.value is Sheet.PlaceDetail) _sheet.value = Sheet.Search
            }
        }
        // A trip, a route on its way and a pending prompt belong to the account they began under.
        viewModelScope.launch {
            kotlinx.coroutines.flow.combine(store.loaded, store.owner, sync.accountEpoch) { loaded, owner, epoch -> Triple(loaded, owner, epoch) }
                // The values as they are now, not as emitted: an emission can arrive after a
                // later change was already acted on.
                .collect { checkTripSignIn() }
        }
        assistant.userLocation = { userLatLng }
        viewModelScope.launch { assistant.actions.collect(::handleAssistantAction) }
        observeQuery()
        if (locationRepo.hasPermission) startLocation()
        // "End" in the trip's notification goes through the trip's own teardown. With no trip
        // running there can still be one on its way: a saved trip waiting for a fix or a route
        // to resume with. End is the driver's last word on that one too, so it loses its place
        // (and the saved trip goes) rather than starting a moment after being told to stop.
        viewModelScope.launch {
            NavigationService.endRequests.collect {
                trips.endRequested()
                if (_navigation.value != null) endNavigation() else clearTrip()
            }
        }
        resumeSavedTrip()
    }

    // MARK: - Location

    fun onPermissionResult(granted: Boolean) {
        hasLocationPermission.value = granted
        if (granted) startLocation()
    }

    private var appVisible = true

    /**
     * Browsing only needs the blue dot while the map is on screen. In the background the stream
     * stops unless a trip is running, which keeps its 1 Hz fixes for guidance.
     */
    fun onAppVisible(visible: Boolean) {
        appVisible = visible
        if (!locationRepo.hasPermission) return
        if (visible) {
            if (locationJob?.isActive != true) startLocation(navigation = _navigation.value != null)
        } else if (_navigation.value == null) {
            locationJob?.cancel()
            locationJob = null
        }
    }

    private fun startLocation(navigation: Boolean = false) {
        if (!navigation && !appVisible) return
        locationJob?.cancel()
        locationJob = viewModelScope.launch {
            // The provider's cached fix puts the blue dot up at once. It can be minutes old and
            // from somewhere else, so a trip is only told about it when it is fresh.
            locationRepo.lastKnown()?.let { onLocation(it, cached = true) }
            locationRepo.updates(navigation).collect { onLocation(it) }
        }
    }

    @androidx.annotation.VisibleForTesting internal fun locationForTest(location: Location) = onLocation(location)

    private fun onLocation(location: Location, cached: Boolean = false) {
        _location.value = location
        val here = location.toLatLng()
        if (!hasCenteredOnUser) {
            hasCenteredOnUser = true
            _camera.tryEmit(CameraRequest.Center(here, 15f, animate = false))
            refreshDiscover(here)
            refreshIncidents(here)
            viewModelScope.launch { _weather.value = runCatching { graph.weather.current(here) }.getOrNull() }
        }
        if (cached && !location.isFresh()) return
        checkTripSignIn()
        _navigation.value?.let { tick(it, location) }
    }

    fun recenter() {
        val here = userLatLng
        if (here == null) {
            _toast.tryEmit(if (hasLocationPermission.value) "Finding your location…" else "Turn on location to see where you are")
            return
        }
        val nav = _navigation.value
        if (nav != null) {
            followCamera(nav, _location.value)
        } else {
            _camera.tryEmit(CameraRequest.Center(here, 16f))
        }
    }

    fun cycleMapStyle() {
        // The button steps through the styles, so each press says which one it landed on.
        val next = _mapStyle.updateAndGet { MapStyle.entries[(it.ordinal + 1) % MapStyle.entries.size] }
        _toast.tryEmit(next.label)
    }

    fun toggleTraffic() = _trafficLayer.update { !it }

    // MARK: - Search

    init {
        // A limit can land (or expire) between fixes; the readout follows it at once.
        viewModelScope.launch {
            guidance.speedLimitKph.collect { limit ->
                _navigation.value?.let { nav -> updateSpeedometer(nav.mode, _location.value, limit) }
            }
        }
    }

    @OptIn(FlowPreview::class)
    private class AutocompleteRequest(val text: String)

    private fun observeQuery() {
        viewModelScope.launch {
            autocomplete.collectLatest { request ->
                if (request == null) return@collectLatest
                delay(220)
                val token = sessionToken ?: UUID.randomUUID().toString().also { sessionToken = it }
                val found = try {
                    places.autocomplete(request.text, searchCenter, token)
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    emptyList()
                }
                if (autocomplete.value === request) _suggestions.value = found
            }
        }
    }

    private fun resetAutocomplete() {
        autocomplete.value = null
        sessionToken = null
        _suggestions.value = emptyList()
    }

    fun setQuery(text: String) {
        if (_query.value == text) return
        _query.value = text
        _suggestions.value = emptyList()
        autocomplete.value = text.takeIf { it.trim().length >= 2 }?.let(::AutocompleteRequest)
        if (text.isBlank()) {
            resetAutocomplete()
            if (_activeCategory.value == null) { _results.value = emptyList(); _searchError.value = null }
        }
    }

    fun submitSearch(text: String = _query.value) {
        val q = text.trim()
        if (q.isEmpty()) return
        _query.value = q
        resetAutocomplete()
        _activeCategory.value = null
        runSearch { places.searchText(q, searchCenter) }
    }

    fun searchCategory(category: PlacesService.Category) {
        val here = searchCenter
        _activeCategory.value = category
        _query.value = ""
        resetAutocomplete()
        runSearch {
            if (here != null) places.searchNearby(category.types, here, radiusMeters = 3_000.0, maxResults = 15, primaryTypesOnly = true)
            else places.searchText(category.title, null)
        }
    }

    private fun runSearch(block: suspend () -> List<Place>) {
        searchJob?.cancel()
        searchJob = viewModelScope.launch {
            _searching.value = true
            _searchError.value = null
            try {
                val found = block()
                ensureActive()
                _results.value = found
                if (found.isEmpty()) _searchError.value = "No places found"
                else found.mapNotNull { it.coordinate }.takeIf { it.size > 1 }?.let { _camera.tryEmit(CameraRequest.Fit(it)) }
                    ?: found.firstOrNull()?.coordinate?.let { _camera.tryEmit(CameraRequest.Center(it)) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _searchError.value = friendly(e)
            } finally {
                _searching.value = false
            }
        }
    }

    fun clearSearch() {
        searchJob?.cancel()
        _query.value = ""
        resetAutocomplete()
        _results.value = emptyList()
        _activeCategory.value = null
        _searchError.value = null
        _searching.value = false
    }

    fun clearRecents() = store.clearRecents()

    private fun refreshDiscover(center: LatLng) {
        if (!places.isConfigured) return
        val previous = discoverCenter
        if (previous != null && Geo.distance(previous, center) < 1_500) return
        discoverCenter = center
        discoverJob?.cancel()
        discoverJob = viewModelScope.launch {
            val shelves = listOf(
                "Top rated nearby" to listOf("restaurant"),
                "Coffee & cafés" to listOf("cafe", "coffee_shop"),
                "Things to do" to listOf("tourist_attraction", "museum", "park"),
            )
            val built = shelves.mapNotNull { (title, types) ->
                runCatching { places.searchNearby(types, center, radiusMeters = 2_500.0, maxResults = 10, primaryTypesOnly = true) }
                    .getOrNull()?.filter { (it.rating ?: 0.0) >= 4.0 && !it.photos.isNullOrEmpty() }
                    ?.sortedByDescending { (it.rating ?: 0.0) * Math.log10((it.userRatingCount ?: 1).toDouble() + 1) }
                    ?.takeIf { it.size >= 3 }?.let { title to it }
            }
            _discover.value = built
        }
    }

    // MARK: - Places

    /**
     * The autocomplete session's token goes with the details call, which closes the session (so
     * Google bills the typing and the pick as one lookup).
     */
    fun open(suggestion: PlacesService.Suggestion) {
        val session = sessionToken
        resetAutocomplete()
        _query.value = suggestion.primaryText
        openPlaceId(suggestion.placeId, Place(suggestion.placeId, Place.LocalizedText(suggestion.primaryText), formattedAddress = suggestion.secondaryText), sessionToken = session)
    }

    fun open(place: Place) {
        if (place.id.startsWith("local:") || place.photos != null && place.reviews != null) {
            showPlace(place)
        } else {
            openPlaceId(place.id, place)
        }
    }

    /** A reply that comes back after the person has moved on is dropped; see [PlaceLookupGuard]. */
    private val placeLookups = PlaceLookupGuard()

    fun openPlaceId(placeId: String, placeholder: Place? = null, moveCamera: Boolean = true, sessionToken: String? = null) {
        val token = placeLookups.begin()
        val atStart = _sheet.value
        placeholder?.let { _sheet.value = Sheet.PlaceDetail(it, loading = true); if (moveCamera) it.coordinate?.let { c -> _camera.tryEmit(CameraRequest.Center(c, 16f)) } }
        viewModelScope.launch {
            try {
                val full = places.details(placeId, sessionToken)
                if (placeLookups.accepts(token, placeholder?.id, atStart, _sheet.value)) showPlace(full, moveCamera = moveCamera)
            } catch (e: Exception) {
                if (!placeLookups.accepts(token, placeholder?.id, atStart, _sheet.value)) return@launch
                if (placeholder != null) _sheet.value = Sheet.PlaceDetail(placeholder, loading = false)
                _toast.tryEmit(friendly(e))
            }
        }
    }

    /**
     * A place tapped on a floor plan. Its card opens and the camera stays where it is: the
     * place is already on screen, at a zoom where the floor plan reads. Nothing happens while
     * navigating or with directions open.
     */
    fun openIndoorPlace(name: String, coordinate: LatLng, placeId: String?) {
        if (_navigation.value != null || _sheet.value !is Sheet.Search && _sheet.value !is Sheet.PlaceDetail) return
        if (placeId != null) openPlaceId(placeId, Place(placeId, Place.LocalizedText(name), location = coordinate), moveCamera = false)
        else openCoordinate(name, "", coordinate, moveCamera = false)
    }

    fun open(favorite: FavoritePlace) = openCoordinate(favorite.title, favorite.subtitle, favorite.coordinate)
    fun open(recent: RecentSearch) = openCoordinate(recent.title, recent.subtitle, recent.coordinate)

    /** A saved place carries only a name and a pin; Google is asked to match it to a real record. */
    private fun openCoordinate(title: String, subtitle: String, coordinate: LatLng, moveCamera: Boolean = true) {
        val token = placeLookups.begin()
        val atStart = _sheet.value
        val bare = Place.bare(title, subtitle, coordinate)
        _sheet.value = Sheet.PlaceDetail(bare, loading = true)
        if (moveCamera) _camera.tryEmit(CameraRequest.Center(coordinate, 16f))
        viewModelScope.launch {
            // A place matched before is opened by its id (kept on disk; nothing else of Google's is).
            val known = places.cachedPlaceId(title, coordinate)
            val shown = bare.id
            val full = known?.let { id -> runCatching { places.details(id) }.getOrNull() }
                ?: runCatching { places.searchText(title, coordinate, radiusMeters = 250.0, maxResults = 1).firstOrNull() }
                    .getOrNull()?.takeIf { it.coordinate != null && Geo.distance(it.coordinate!!, coordinate) < 250 }
                    ?.let { runCatching { places.details(it.id) }.getOrNull() }
            if (placeLookups.accepts(token, shown, atStart, _sheet.value)) _sheet.value = Sheet.PlaceDetail(full ?: bare, loading = false)
        }
    }

    /** A launcher widget may still hold a tap from the previous owner. Resolve the id locally. */
    fun openWidgetDirections(favoriteId: String, owner: String?) {
        viewModelScope.launch {
            if (!store.loaded.value) store.loaded.first { it }
            if (userLatLng == null) kotlinx.coroutines.withTimeoutOrNull(8_000) { _location.first { it != null } }
            val saved = store.snapshot()?.takeIf { it.owner == owner }?.favorites?.firstOrNull { it.id == favoriteId } ?: return@launch
            directions(Place.bare(saved.displayTitle, saved.subtitle, saved.coordinate))
        }
    }

    fun dropPin(at: LatLng) {
        if (_navigation.value != null) return
        val pin = Place.bare("Dropped pin", String.format(java.util.Locale.US, "%.5f, %.5f", at.latitude, at.longitude), at)
        showPlace(pin, remember = false)
        // Fill in the street address once the on-device geocoder answers.
        viewModelScope.launch {
            val address = reverseGeocode(at) ?: return@launch
            val current = _sheet.value as? Sheet.PlaceDetail ?: return@launch
            if (current.place.id == pin.id) _sheet.value = current.copy(place = pin.copy(formattedAddress = address))
        }
    }

    private suspend fun reverseGeocode(at: LatLng): String? = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
        if (!android.location.Geocoder.isPresent()) return@withContext null
        runCatching {
            @Suppress("DEPRECATION")
            android.location.Geocoder(getApplication(), java.util.Locale.getDefault())
                .getFromLocation(at.latitude, at.longitude, 1)?.firstOrNull()?.let { a ->
                    (0..a.maxAddressLineIndex).joinToString(", ") { a.getAddressLine(it) }.ifBlank { null }
                }
        }.getOrNull()
    }

    private fun showPlace(place: Place, remember: Boolean = true, moveCamera: Boolean = true) {
        _sheet.value = Sheet.PlaceDetail(place, loading = false)
        if (moveCamera) place.coordinate?.let { _camera.tryEmit(CameraRequest.Center(it, 16f)) }
        if (remember && !place.id.startsWith("local:")) {
            store.addRecent(place.name, place.formattedAddress ?: place.shortFormattedAddress ?: "", place.coordinate ?: return)
        }
    }

    fun closePlace() {
        _sheet.value = Sheet.Search
        if (_results.value.isNotEmpty()) _results.value.mapNotNull { it.coordinate }.takeIf { it.size > 1 }?.let { _camera.tryEmit(CameraRequest.Fit(it)) }
    }

    /** Returns whether the place is a favorite afterwards: the stored state, also when the toggle is refused. */
    fun toggleFavorite(place: Place): Boolean {
        val coordinate = place.coordinate ?: return isFavorite(place)
        val result = store.toggleFavorite(place.name, place.formattedAddress ?: place.shortFormattedAddress ?: "", coordinate)
        _toast.tryEmit(when (result) {
            LocalStore.FavoriteToggle.ADDED -> "Saved to Favorites"
            LocalStore.FavoriteToggle.REMOVED -> "Removed from Favorites"
            LocalStore.FavoriteToggle.REJECTED -> "Can't change favorites while signing out"
            LocalStore.FavoriteToggle.UNAVAILABLE -> "Favorites aren't available yet"
        })
        return when (result) {
            LocalStore.FavoriteToggle.ADDED -> true
            LocalStore.FavoriteToggle.REMOVED -> false
            // Refused: nothing changed, so the heart keeps showing what is stored.
            LocalStore.FavoriteToggle.REJECTED, LocalStore.FavoriteToggle.UNAVAILABLE -> isFavorite(place)
        }
    }

    fun isFavorite(place: Place): Boolean = store.isFavorite(place.name, place.formattedAddress ?: place.shortFormattedAddress ?: "")

    // MARK: - Directions

    fun directions(to: Place, mode: TravelMode = defaultMode(), stops: List<Place> = emptyList(), timing: Timing = (_sheet.value as? Sheet.Directions)?.timing ?: Timing.Now) {
        requestDirections(to, mode, stops, timing)
    }

    private fun requestDirections(
        to: Place,
        mode: TravelMode,
        stops: List<Place>,
        timing: Timing,
        onRoute: ((Route) -> Unit)? = null,
    ) {
        val destination = to.coordinate ?: run { _toast.tryEmit("That place has no location"); return }
        val origin = userLatLng
        if (origin == null) {
            _toast.tryEmit(if (hasLocationPermission.value) "Waiting for your location…" else "Turn on location to get directions")
            return
        }
        directionsJob?.cancel()
        val current = _sheet.value as? Sheet.Directions
        val loading = Sheet.Directions(to, mode, if (current?.destination?.id == to.id && current.mode == mode) current.routes else emptyList(), null, loading = true, stops = stops, timing = timing)
        _sheet.value = loading
        directionsJob = viewModelScope.launch {
            val found = try {
                routes.compute(origin, destination, mode, intermediates = stops.mapNotNull { it.coordinate },
                    departureTime = (timing as? Timing.LeaveAt)?.at,
                    arrivalTime = (timing as? Timing.ArriveBy)?.at?.takeIf { mode == TravelMode.TRANSIT },
                    avoidTolls = settingsRepo.current.avoidTolls, avoidHighways = settingsRepo.current.avoidHighways, avoidFerries = settingsRepo.current.avoidFerries)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                ensureActive()
                if (_sheet.value == loading) _sheet.value = loading.copy(routes = emptyList(), loading = false, error = friendly(e))
                return@launch
            }
            ensureActive()
            if (_sheet.value != loading) return@launch
            val first = found.firstOrNull()
            _sheet.value = loading.copy(routes = found, selectedId = first?.id, loading = false,
                error = if (first == null) "No ${mode.label.lowercase()} route found" else null)
            first?.let { route ->
                _camera.tryEmit(CameraRequest.Fit(route.coordinates + origin, 160))
                onRoute?.invoke(route)
            }
        }
    }

    private fun defaultMode(): TravelMode = TravelMode.entries.firstOrNull { it.name == settingsRepo.current.defaultMode } ?: TravelMode.DRIVE

    fun setMode(mode: TravelMode) {
        val d = _sheet.value as? Sheet.Directions ?: return
        directions(d.destination, mode, d.stops)
    }

    fun setTiming(timing: Timing) {
        val d = _sheet.value as? Sheet.Directions ?: return
        directions(d.destination, d.mode, d.stops, timing)
    }

    fun selectRoute(id: String) {
        _sheet.update { s -> if (s is Sheet.Directions) s.copy(selectedId = id) else s }
        (_sheet.value as? Sheet.Directions)?.selected?.let { route ->
            userLatLng?.let { here -> _camera.tryEmit(CameraRequest.Fit(route.coordinates + here, 160)) }
        }
    }

    fun addStop(place: Place) {
        val d = _sheet.value as? Sheet.Directions ?: return
        if (d.stops.size >= com.kovamaps.android.data.routes.RoutesService.MAX_STOPS) {
            _toast.tryEmit("A route can have up to ${com.kovamaps.android.data.routes.RoutesService.MAX_STOPS} stops.")
            return
        }
        directions(d.destination, d.mode, d.stops + place)
    }

    fun removeStop(place: Place) {
        val d = _sheet.value as? Sheet.Directions ?: return
        directions(d.destination, d.mode, d.stops - place)
    }

    fun closeDirections() {
        directionsJob?.cancel()
        val d = _sheet.value as? Sheet.Directions
        _sheet.value = d?.let { Sheet.PlaceDetail(it.destination) } ?: Sheet.Search
    }

    // MARK: - Navigation

    fun startNavigation(route: Route? = null) {
        val d = _sheet.value as? Sheet.Directions
        val chosen = route ?: d?.selected ?: return
        val destination = d?.destination ?: return
        begin(destination, d.mode, chosen, d.stops.size)
    }

    fun startNavigation(destination: Place, mode: TravelMode, route: Route) = begin(destination, mode, route, 0)

    // MARK: - Active trip persistence (a trip survives the app being killed, as on iOS)

    /** Epoch changes end the trip even while the next account's lists are loading. */
    private fun checkTripSignIn() {
        val epoch = sync.accountEpoch.value
        val owner = currentOwner()
        if (tripOwner == UNSETTLED) {
            // Account restoration can advance the epoch before the first trip can begin.
            tripOwner = owner
            tripEpoch = epoch
            return
        }
        if (tripEpoch == epoch && (owner == UNSETTLED || tripOwner == owner)) return
        tripOwner = owner
        tripEpoch = epoch
        // Someone else, or nobody: what the last account had going stops here.
        trips.endRequested()
        directionsJob?.cancel()
        externalJob?.cancel()
        _externalNavigation.value = null
        _assistantProposal.value = null
        if (_navigation.value != null) endNavigation() else clearTrip()
        if (_sheet.value is Sheet.Directions || _sheet.value is Sheet.PlaceDetail || _sheet.value == Sheet.Navigating) _sheet.value = Sheet.Search
    }

    private fun saveTrip(destination: Place, mode: TravelMode) {
        val coordinate = destination.coordinate ?: return
        val saved = graph.savedTrip.save(SavedTrip.Snapshot(
            destination.name, destination.formattedAddress, coordinate, mode.name,
            engine?.remainingStops().orEmpty(), SavedTrip.ownerKey(currentOwner()), System.currentTimeMillis(),
        ))
        if (!saved) warnTripNotSaved("This trip couldn't be saved. It won't resume after you close Kova.")
    }

    /** Keeps the saved trip's stops in step with the trip: the ones still ahead, in order. */
    private fun saveStops() {
        // False also when no saved record is left to update: the trip will not resume either way.
        if (!graph.savedTrip.saveStops(engine?.remainingStops().orEmpty(), System.currentTimeMillis())) {
            warnTripNotSaved("The updated stops couldn't be saved. This trip won't resume after you close Kova.")
        }
    }

    /** The trip [warnTripNotSaved] last warned about: each reroute after a failure is not another warning. */
    private var tripWarned: Int? = null

    private fun warnTripNotSaved(message: String) {
        if (tripWarned == trips.trip) return
        tripWarned = trips.trip
        _tripStorageWarning.value = message
    }

    private fun clearTrip() = SavedTrip.clear(getApplication<Application>())

    /** The owner of the lists on screen, or [UNSETTLED] before the app knows. */
    private fun currentOwner(): String? = if (store.loaded.value) store.owner.value else UNSETTLED

    private fun resumeSavedTrip() {
        // Read once, here: the destination and the stops still ahead when the app was closed
        // belong together. Read later, the stops could be those of a trip started meanwhile.
        val saved = try {
            graph.savedTrip.snapshot(System.currentTimeMillis())
        } catch (_: Exception) {
            _tripStorageWarning.value = "The saved trip couldn't be opened or resumed."
            return
        } ?: return
        val dest = Place.bare(saved.name, saved.address, saved.destination)
        val mode = TravelMode.entries.firstOrNull { it.name == saved.mode } ?: TravelMode.DRIVE
        val token = trips.trip
        viewModelScope.launch {
            // Only the account that saved it picks it up: wait until the app knows whose
            // session it holds, then compare. A trip from before owners were saved is dropped.
            val settled = kotlinx.coroutines.withTimeoutOrNull(com.kovamaps.android.data.navigation.TripResume.FIX_TIMEOUT_MS) { store.loaded.first { it } }
            if (settled == null || !trips.isCurrent(token)) return@launch
            val owner = store.owner.value
            if (saved.owner == null || saved.owner != SavedTrip.ownerKey(owner)) { clearTrip(); return@launch }
            val epoch = sync.accountEpoch.value
            // From a fresh fix only: what `_location` holds as the app opens is the provider's
            // cached fix, which may be minutes old and from somewhere else. And not once the
            // driver has started a trip, ended one, or pressed End while this waited: see [TripResume].
            val route = com.kovamaps.android.data.navigation.TripResume.route(trips, token, _location, isFresh = { it.isFresh() }) { here ->
                runCatching { routes.compute(here.toLatLng(), saved.destination, mode, intermediates = saved.stops, alternatives = false, avoidTolls = settingsRepo.current.avoidTolls, avoidHighways = settingsRepo.current.avoidHighways, avoidFerries = settingsRepo.current.avoidFerries) }.getOrNull()?.firstOrNull()
            } ?: return@launch
            // Still that account's lists on screen once the route is in.
            // Still that sign-in, too: the same person signed out and in meanwhile ended this.
            if (!store.loaded.value || store.owner.value != owner || sync.accountEpoch.value != epoch || !trips.isCurrent(token)) return@launch
            _toast.tryEmit("Resuming your trip to ${dest.name}")
            begin(dest, mode, route, saved.stops.size)
        }
    }

    private fun begin(destination: Place, mode: TravelMode, route: Route, stops: Int) {
        // No trip while the lists are hidden for a session change: whose would it be?
        if (!store.loaded.value) return
        tripOwner = store.owner.value
        tripEpoch = sync.accountEpoch.value
        if (mode == TravelMode.TRANSIT) {
            _toast.tryEmit("Transit trips show the itinerary; turn-by-turn is for drive, walk and bike")
            return
        }
        engine = NavigationEngine(route)
        trips.tripChanged()
        spoken = HashSet()
        saveTrip(destination, mode)
        voice = voice ?: VoiceGuidance(getApplication())
        voice?.muted = !settingsRepo.current.voiceGuidance
        _navigation.value = NavigationState(destination, mode, route, progress = null, stopsRemaining = stops, muted = !settingsRepo.current.voiceGuidance)
        _sheet.value = Sheet.Navigating
        startLocation(navigation = true)
        NavigationService.update(getApplication(), "Navigating to ${destination.name}", route.steps.firstOrNull()?.instruction ?: "Starting route", starting = true)
        voice?.speak("Starting route to ${destination.name}. ${route.steps.firstOrNull()?.instruction ?: ""}")
        // Camera warnings are for drivers. They wait for the turn being spoken rather than cut it off.
        if (mode == TravelMode.DRIVE) graph.cameraAlerts.attach(this, com.kovamaps.android.data.cameras.CameraAlertCenter.Surface.PHONE, speak = { text, heard -> voice?.speak(text, afterCurrent = true, onOutcome = heard) ?: heard(true) })
        else endCameras()
        _location.value?.let { followCamera(_navigation.value!!, it) }
        refreshIncidents(route.coordinates[route.coordinates.size / 2], radius = 0.4)
    }

    private fun tick(state: NavigationState, location: Location) {
        val engine = engine ?: return
        val progress = engine.update(
            location.toLatLng(), location.bearing.toDouble().takeIf { location.hasBearing() },
            location.accuracy.toDouble().takeIf { location.hasAccuracy() }, location.ageMs(),
        )
        // Every stop this fix reached comes off the count, so it stays in step with the route.
        val reached = progress.reachedStopIndices
        val next = state.copy(progress = progress, arrived = progress.arrived || state.arrived, stopsRemaining = (state.stopsRemaining - reached.size).coerceAtLeast(0))
        _navigation.value = next
        followCamera(next, location)
        guidance.onFix(location, state.mode, state.route, progress)
        updateSpeedometer(state.mode, location, guidance.speedLimitKph.value)
        // Arrival is spoken once, below, with the destination's name.
        if (!progress.arrived) engine.announcement(progress, spoken)?.let { voice?.speak(it) }
        if (state.mode == TravelMode.DRIVE && !progress.arrived) {
            // The car's screen may feed the same fix; the centre judges each fix once.
            graph.cameraAlerts.update(location.cameraFix())
            graph.trafficSignals.onFix(progress.snapped, state.route.coordinates, progress.segmentIndex)
        }
        reached.lastOrNull()?.let {
            voice?.speak("Arrived at stop ${it + 1}. Continue to the next stop.")
            // A route still being worked out was asked for with this stop on it: its reply is
            // now out of date and is dropped, or it would send the trip back to the stop.
            trips.stopsChanged()
            saveStops()
        }
        NavigationService.update(
            getApplication(),
            progress.nextStep?.let { "${Format.shortDistance(progress.distanceToNextManeuverMeters)} · ${it.instruction}" } ?: "Arriving",
            "${Format.duration(progress.remainingSeconds)} · ${Format.distance(progress.remainingMeters)} · arrive ${Format.eta(progress.remainingSeconds)}",
        )
        if (progress.arrived && state.arrived) {
            // Already said, and the timer below is already running.
        } else if (progress.arrived) {
            voice?.speak("You have arrived at ${state.destination.name}.")
            // Only this trip: one started inside the four seconds is not ended by it.
            val token = trips.trip
            viewModelScope.launch { delay(4_000); if (trips.isCurrent(token) && _navigation.value?.arrived == true) endNavigation() }
        } else if (progress.offRoute && !trips.rerouting) {
            reroute(next, location)
        }
    }

    private fun updateSpeedometer(mode: TravelMode, location: Location?, limitKph: Int?) {
        if (mode != TravelMode.DRIVE) { _speedometer.value = null; return }
        val miles = !Format.usesMetric()
        // Null when the feature is switched off, whatever the service still holds.
        val limit = guidance.speed.display(usesMiles = false, limitKph)?.first
        // The sign follows the road, not the units, in its shape and in its number: a rectangle
        // in miles an hour in the United States, a red ring in kilometres an hour elsewhere.
        val usSign = location?.let { com.kovamaps.android.data.geo.ServiceRegion.isWithinUnitedStates(it.toLatLng()) } ?: miles
        _speedometer.value = Speedometer.of(location?.takeIf { it.hasSpeed() }?.speed, limit, miles, usSign)
    }

    /** Installs a new route for the running trip, and tells guidance at once. */
    private fun installRoute(current: NavigationState, fresh: Route, stopsRemaining: Int = current.stopsRemaining) {
        trips.routeInstalled()
        engine = NavigationEngine(fresh)
        spoken = HashSet()
        guidance.routeReplaced(fresh)
        _navigation.value = current.copy(route = fresh, rerouting = false, progress = null, stopsRemaining = stopsRemaining)
        saveStops()
    }

    private fun reroute(state: NavigationState, location: Location) {
        // Each request has its own number and holds the slot: only the one holding it installs
        // its route or clears "rerouting", so an older one that failed cannot clear a newer one's.
        val request = trips.beginReroute()
        _navigation.update { it?.copy(rerouting = true) }
        voice?.speak("Rerouting")
        // The stops still ahead stay on the trip: a reroute straight to the destination would drop them.
        val stops = engine?.remainingStops().orEmpty()
        viewModelScope.launch {
            val destination = state.destination.coordinate ?: run {
                if (trips.release(request)) _navigation.update { it?.copy(rerouting = false) }
                return@launch
            }
            val asked = runCatching { routes.compute(location.toLatLng(), destination, state.mode, intermediates = stops, alternatives = false, avoidTolls = settingsRepo.current.avoidTolls, avoidHighways = settingsRepo.current.avoidHighways, avoidFerries = settingsRepo.current.avoidFerries) }
            val found = asked.getOrDefault(emptyList())
            val fresh = found.firstOrNull()
            // The trip this was asked for has ended (or another has started): not its route.
            if (!trips.isCurrent(request.trip)) return@launch
            val current = _navigation.value ?: return@launch
            // Another route was installed while this one was being worked out (a stop was
            // added), or a later request has the slot: that one is newer, this reply would undo
            // it, and "rerouting" is no longer this request's to clear.
            if (!trips.holds(request)) return@launch
            if (current.arrived) {
                if (trips.release(request)) _navigation.update { it?.copy(rerouting = false) }
            } else if (fresh != null && trips.mayInstall(request)) {
                installRoute(current, fresh)
            } else if (fresh != null) {
                // A stop was reached meanwhile: this route would go back to it. The next fix asks afresh.
                if (trips.release(request)) _navigation.update { it?.copy(rerouting = false) }
            } else {
                // Said, not left silent: the driver is off route with no new one yet.
                _toast.tryEmit((asked.exceptionOrNull() as? com.kovamaps.android.data.net.GoogleProxyException)?.let { com.kovamaps.android.data.net.SafeErrors.text(it, "Couldn't find a new route yet.") } ?: "Couldn't find a new route yet. Trying again shortly.")
                // Still "rerouting" through the wait, so the next off-route fix does not ask again at once.
                delay(10_000)
                if (trips.release(request)) _navigation.update { it?.copy(rerouting = false) }
            }
        }
    }

    private fun followCamera(state: NavigationState, location: Location?) {
        location ?: return
        val progress = state.progress
        val speed = location.speed.takeIf { location.hasSpeed() } ?: 0f
        // Zoom out as speed rises, the way the iPhone app does: 18 at a crawl, ~15.5 on a highway.
        val zoom = (18f - (speed / 30f) * 2.5f).coerceIn(15.5f, 18f)
        val target = progress?.snapped ?: location.toLatLng()
        _camera.tryEmit(CameraRequest.Follow(target, (progress?.bearing ?: location.bearing.toDouble()).toFloat(), zoom, tilt = 50f))
    }

    private val _alongRoute = MutableStateFlow<List<Place>>(emptyList())
    val alongRoute: StateFlow<List<Place>> = _alongRoute.asStateFlow()

    /** Gas, coffee, food… near the road still ahead, ranked by how little detour they add. */
    fun searchAlongRoute(types: List<String>) {
        val nav = _navigation.value ?: return
        val ahead = nav.route.coordinates.drop(nav.progress?.segmentIndex ?: 0)
        if (ahead.size < 2) return
        viewModelScope.launch {
            val probes = listOf(0.15, 0.4, 0.7).map { ahead[(ahead.size * it).toInt().coerceIn(0, ahead.size - 1)] }
            val found = probes.flatMap { p -> runCatching { places.searchNearby(types, p, 1_500.0, 6, true) }.getOrDefault(emptyList()) }
                .distinctBy { it.id }
                .mapNotNull { pl -> pl.coordinate?.let { c -> pl to (Geo.project(ahead, c)?.distanceMeters ?: Double.MAX_VALUE) } }
                .filter { it.second < 1_200 }
                .sortedBy { it.second }
                .map { it.first }
                .take(8)
            _alongRoute.value = found
            if (found.isEmpty()) _toast.tryEmit("Nothing found along your route")
        }
    }

    /** Detour through [stop] and carry on to the same destination. */
    fun addStopDuringNavigation(stop: Place) {
        val nav = _navigation.value ?: return
        val here = userLatLng ?: return
        if ((engine?.remainingStops()?.size ?: 0) >= com.kovamaps.android.data.routes.RoutesService.MAX_STOPS) {
            _toast.tryEmit("A route can have up to ${com.kovamaps.android.data.routes.RoutesService.MAX_STOPS} stops.")
            return
        }
        val stopC = stop.coordinate ?: return
        val dest = nav.destination.coordinate ?: return
        _alongRoute.value = emptyList()
        val token = trips.trip
        val revision = trips.routeRevision
        // After the stops already ahead, as on iOS: a stop found further on must not send the
        // trip past the earlier ones and back.
        val stops = engine?.remainingStops().orEmpty() + stopC
        viewModelScope.launch {
            val fresh = runCatching { routes.compute(here, dest, nav.mode, intermediates = stops, alternatives = false, avoidTolls = settingsRepo.current.avoidTolls, avoidHighways = settingsRepo.current.avoidHighways, avoidFerries = settingsRepo.current.avoidFerries) }.getOrDefault(emptyList()).firstOrNull()
            // Ended while the route was being worked out: the trip is not brought back.
            if (!trips.isCurrent(token)) return@launch
            val current = _navigation.value ?: return@launch
            if (current.arrived) return@launch
            if (fresh == null) { _toast.tryEmit("Couldn't add that stop"); return@launch }
            // The route changed underneath (a reroute, another stop): this reply was worked out
            // from the old one and would lose what the newer one added.
            if (revision != trips.routeRevision) { _toast.tryEmit("The route changed. Add the stop again."); return@launch }
            installRoute(current, fresh, stopsRemaining = stops.size)
            voice?.speak("Adding ${stop.name} as a stop.")
        }
    }

    fun clearAlongRoute() { _alongRoute.value = emptyList() }

    fun toggleMute() {
        val v = voice ?: return
        v.muted = !v.muted
        _navigation.update { it?.copy(muted = v.muted) }
    }

    fun endNavigation() {
        val state = _navigation.value
        _navigation.value = null
        engine = null
        trips.tripChanged()
        guidance.end()
        endCameras()
        _speedometer.value = null
        clearTrip()
        NavigationService.stop(getApplication())
        // Ended from the notification with the app in the background: the trip's 1 Hz fixes stop
        // too, and the gentler stream starts when the map is next on screen.
        if (appVisible) startLocation(navigation = false) else { locationJob?.cancel(); locationJob = null }
        _sheet.value = state?.let { Sheet.PlaceDetail(it.destination) } ?: Sheet.Search
        _camera.tryEmit(CameraRequest.Reset)
        userLatLng?.let { _camera.tryEmit(CameraRequest.Center(it, 15.5f)) }
    }

    /** The phone's trip no longer feeds the camera warnings; the car's, if it has one, carries on. */
    private fun endCameras() {
        graph.cameraAlerts.detach(this)
        graph.trafficSignals.end()
    }

    // MARK: - Traffic reports

    fun refreshIncidents(center: LatLng, radius: Double = 0.15) {
        if (!graph.reports.isAvailable) return
        viewModelScope.launch {
            runCatching { graph.reports.recent(center, radius) }.onSuccess { _incidents.value = it }
        }
    }

    fun report(kind: IncidentKind) {
        val here = userLatLng ?: run { _toast.tryEmit("Waiting for your location…"); return }
        if (sync.account.value == null) { _toast.tryEmit("Sign in to report traffic"); return }
        viewModelScope.launch {
            runCatching { graph.reports.report(kind, here) }
                .onSuccess { _toast.tryEmit("Reported ${kind.rawValue.lowercase()}. Thanks!"); refreshIncidents(here) }
                .onFailure { _toast.tryEmit(friendly(it)) }
        }
    }

    fun removeIncident(incident: ReportedIncident) {
        viewModelScope.launch {
            runCatching { if (incident.isMine) graph.reports.delete(incident.id) else graph.reports.flag(incident.id) }
                .onSuccess { _incidents.update { list -> list.filterNot { it.id == incident.id } }; _toast.tryEmit(if (incident.isMine) "Report removed" else "Thanks, flagged") }
                .onFailure { _toast.tryEmit(friendly(it)) }
        }
    }

    // MARK: - Assistant and intents

    @androidx.annotation.VisibleForTesting
    internal fun handleAssistantAction(action: KovaAssistant.Action) {
        // From a conversation that has since ended (signed out, someone else, cleared): ignored.
        if (!assistant.isCurrent(action.conversation)) return
        when (action) {
            is KovaAssistant.Action.ShowPlaces -> {
                _activeCategory.value = null
                _results.value = action.places
                _searchError.value = null
                action.places.mapNotNull { it.coordinate }.takeIf { it.isNotEmpty() }?.let { _camera.tryEmit(CameraRequest.Fit(it)) }
            }
            // Opened by the model, not the person: not a recent search of theirs.
            is KovaAssistant.Action.ShowPlace -> showPlace(action.place, remember = false)
            is KovaAssistant.Action.ShowRoute -> {
                _sheet.value = Sheet.Directions(action.destination, action.mode, action.routes, action.routes.firstOrNull()?.id, loading = false)
                action.routes.firstOrNull()?.let { r -> _camera.tryEmit(CameraRequest.Fit(r.coordinates + listOfNotNull(userLatLng), 160)) }
            }
            // The model read third-party text on the way here: the person decides, not it.
            is KovaAssistant.Action.StartNavigation, is KovaAssistant.Action.ConfirmFavorite -> _assistantProposal.value = action
        }
    }

    /** A drive or favorite Ask Kova proposed, waiting for the person's tap. */
    private val _assistantProposal = MutableStateFlow<KovaAssistant.Action?>(null)
    val assistantProposal: StateFlow<KovaAssistant.Action?> = _assistantProposal

    fun confirmAssistantProposal(proposal: KovaAssistant.Action) {
        if (_assistantProposal.value !== proposal) return
        _assistantProposal.value = null
        // Signed out, someone else, or the conversation cleared since: nothing happens.
        if (!assistant.isCurrent(proposal.conversation)) return
        when (proposal) {
            is KovaAssistant.Action.StartNavigation -> if (_navigation.value == null) begin(proposal.destination, proposal.mode, proposal.route, 0)
            is KovaAssistant.Action.ConfirmFavorite ->
                _toast.tryEmit(if (assistant.saveConfirmed(proposal)) "Added ${proposal.title} to favorites" else "Couldn't add ${proposal.title}")
            else -> Unit
        }
    }

    fun declineAssistantProposal(proposal: KovaAssistant.Action) {
        if (_assistantProposal.value === proposal) _assistantProposal.value = null
    }

    /** An incoming destination, displayed before any location-bearing lookup or route request. */
    data class ExternalNavigation(
        val name: String,
        val coordinate: LatLng?,
        val requestedBy: String?,
        val startDrive: Boolean,
        val id: Long,
        /** Only a name to look up (shared text, `geo:` with a query): searched after a tap. */
        val lookupOnly: Boolean = false,
    )

    private val _externalNavigation = MutableStateFlow<ExternalNavigation?>(null)
    val externalNavigation: StateFlow<ExternalNavigation?> = _externalNavigation
    private var externalRequests = 0L
    private var externalJob: Job? = null

    fun confirmExternalNavigation(id: Long) {
        val request = _externalNavigation.value?.takeIf { it.id == id } ?: return
        _externalNavigation.value = null
        externalJob = viewModelScope.launch {
            val account = sync.sessionGeneration.value
            // Whose lists were on screen when the person tapped: the drive is theirs or nobody's.
            val owner = currentOwner()
            val atStart = _sheet.value
            val place = resolveExternal(request.name, request.coordinate, request.name, near = userLatLng)
            if (place == null) {
                _toast.tryEmit("Couldn't find “${request.name}”")
                return@launch
            }
            if (userLatLng == null) kotlinx.coroutines.withTimeoutOrNull(8_000) { _location.first { it != null } }
            if (id != externalRequests || sync.sessionGeneration.value != account ||
                _sheet.value != atStart || _navigation.value != null) return@launch
            requestDirections(place, TravelMode.DRIVE, emptyList(), Timing.Now) { route ->
                if (request.startDrive && id == externalRequests && sync.sessionGeneration.value == account && _navigation.value == null &&
                    owner != UNSETTLED && currentOwner() == owner) {
                    begin(place, TravelMode.DRIVE, route, 0)
                }
            }
        }
    }

    fun declineExternalNavigation(id: Long = _externalNavigation.value?.id ?: -1) {
        if (_externalNavigation.value?.id == id) _externalNavigation.value = null
    }

    /** Opens a place shared by another app without using the user's location as search bias. */
    fun showExternalPlace(id: Long) {
        val request = _externalNavigation.value?.takeIf { it.id == id } ?: return
        _externalNavigation.value = null
        handleExternal(request.name, request.coordinate, navigate = false, confirmed = true)
    }

    fun handleExternal(
        query: String?,
        coordinate: LatLng?,
        navigate: Boolean,
        requestedBy: String? = null,
        previewDirections: Boolean = false,
        confirmed: Boolean = false,
    ) {
        val generation = ++externalRequests
        externalJob?.cancel()
        _externalNavigation.value = null
        val name = query?.trim()?.take(200)?.takeIf { it.isNotBlank() }
            ?: coordinate?.let { String.format(java.util.Locale.US, "%.5f, %.5f", it.latitude, it.longitude) }
            ?: return
        if (navigate || previewDirections) {
            _externalNavigation.value = ExternalNavigation(name, coordinate, requestedBy, startDrive = navigate, id = generation)
            return
        }
        // Text from another app is a billed place search: shown first, looked up only on a tap.
        if (coordinate == null && !confirmed) {
            _externalNavigation.value = ExternalNavigation(name, null, requestedBy, startDrive = false, id = generation, lookupOnly = true)
            return
        }
        externalJob = viewModelScope.launch {
            val place = resolveExternal(query, coordinate, name)
            if (generation != externalRequests) return@launch
            if (place == null) _toast.tryEmit("Couldn't find “$name”")
            else showPlace(place, remember = false)
        }
    }

    private suspend fun resolveExternal(query: String?, coordinate: LatLng?, name: String, near: LatLng? = null): Place? {
        if (coordinate != null) return Place.bare(name, null, coordinate)
        if (query.isNullOrBlank()) return null
        return try {
            places.searchText(query, near, maxResults = 1).firstOrNull()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
    }

    private fun friendly(e: Throwable): String = when {
        e is com.kovamaps.android.data.places.PlacesNotConfigured || e is com.kovamaps.android.data.routes.RoutesNotConfigured ||
            e is com.kovamaps.android.data.net.GoogleNotConfigured -> "Add SUPABASE_URL and SUPABASE_ANON_KEY to android/local.properties to enable Google data"
        // The proxy's reason, already in words to show (a daily limit, sign in for more, busy).
        else -> com.kovamaps.android.data.net.SafeErrors.text(e, "Something went wrong")
    }

    override fun onCleared() {
        endCameras()
        voice?.shutdown()
        NavigationService.stop(getApplication())
        super.onCleared()
    }
}
