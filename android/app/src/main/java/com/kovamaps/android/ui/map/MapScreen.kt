package com.kovamaps.android.ui.map

import android.app.Activity
import android.content.Intent
import android.speech.RecognizerIntent
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Favorite
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material.icons.filled.MyLocation
import androidx.compose.material.icons.filled.Traffic
import androidx.compose.material3.BottomSheetScaffold
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SheetValue
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberBottomSheetScaffoldState
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.rememberStandardBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.google.android.gms.maps.CameraUpdateFactory
import com.google.android.gms.maps.model.CameraPosition
import com.google.android.gms.maps.model.JointType
import com.google.android.gms.maps.model.LatLngBounds
import com.google.android.gms.maps.model.MapStyleOptions
import com.google.android.gms.maps.model.RoundCap
import com.google.maps.android.compose.GoogleMap
import com.google.maps.android.compose.MapProperties
import com.google.maps.android.compose.MapType
import com.google.maps.android.compose.MapUiSettings
import com.google.maps.android.compose.MarkerComposable
import com.google.maps.android.compose.Polyline
import com.google.maps.android.compose.rememberCameraPositionState
import com.google.maps.android.compose.rememberMarkerState
import com.kovamaps.android.data.model.Congestion
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.reports.IncidentKind
import com.kovamaps.android.ui.account.AccountSheet
import com.kovamaps.android.data.transit.TransitOverlayVisibility
import com.kovamaps.android.ui.assistant.AssistantSheet
import com.kovamaps.android.data.indoor.IndoorCamera
import com.kovamaps.android.ui.indoor.IndoorControls
import com.kovamaps.android.ui.indoor.IndoorFlight
import com.kovamaps.android.ui.indoor.rememberIndoorState
import com.kovamaps.android.ui.directions.DirectionsSheet
import com.kovamaps.android.ui.navigation.NavigationHud
import com.kovamaps.android.ui.place.PlaceSheet
import com.kovamaps.android.ui.search.PlaceRow
import com.kovamaps.android.ui.search.SearchSheet
import com.kovamaps.android.ui.theme.KovaBlue
import com.kovamaps.android.ui.theme.RouteAlternate
import com.kovamaps.android.ui.theme.TrafficJam
import com.kovamaps.android.ui.theme.TrafficSlow
import kotlinx.coroutines.launch
import com.google.android.gms.maps.model.LatLng as GLatLng

private fun LatLng.g() = GLatLng(latitude, longitude)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MapScreen(viewModel: MapViewModel, requestLocation: () -> Unit) {
    val sheet by viewModel.sheet.collectAsStateWithLifecycle()
    val navigation by viewModel.navigation.collectAsStateWithLifecycle()
    val results by viewModel.results.collectAsStateWithLifecycle()
    val favorites by viewModel.store.favorites.collectAsStateWithLifecycle()
    val incidents by viewModel.incidents.collectAsStateWithLifecycle()
    val hasPermission by viewModel.hasLocationPermission.collectAsStateWithLifecycle()
    val mapStyle by viewModel.mapStyle.collectAsStateWithLifecycle()
    val traffic by viewModel.trafficLayer.collectAsStateWithLifecycle()
    val requestedPanel by viewModel.requestedPanel.collectAsStateWithLifecycle()
    val alongRoute by viewModel.alongRoute.collectAsStateWithLifecycle()
    var showAlong by remember { mutableStateOf(false) }
    val cameras by viewModel.cameras.collectAsStateWithLifecycle()
    val trafficSignals by viewModel.trafficSignals.collectAsStateWithLifecycle()
    val cameraAlert by viewModel.cameraAlert.collectAsStateWithLifecycle()
    val prefs by viewModel.settingsRepo.settings.collectAsStateWithLifecycle()
    val externalNavigation by viewModel.externalNavigation.collectAsStateWithLifecycle()
    /** The traffic camera whose live picture is open. */
    var liveCamera by remember { mutableStateOf<com.kovamaps.android.data.cameras.SpeedCamera?>(null) }
    val dark = isSystemInDarkTheme()
    val scope = rememberCoroutineScope()
    val snackbar = remember { SnackbarHostState() }
    val density = LocalDensity.current

    val cameraPositionState = rememberCameraPositionState {
        position = CameraPosition.fromLatLngZoom(GLatLng(40.7580, -73.9855), 12f)
    }

    var showAssistant by remember { mutableStateOf(false) }
    var showAccount by remember { mutableStateOf(false) }
    var showReport by remember { mutableStateOf(false) }
    var showAddStop by remember { mutableStateOf(false) }
    var editFavorite by remember { mutableStateOf<com.kovamaps.android.data.model.FavoritePlace?>(null) }

    val navigating = navigation != null

    // The transit network draws only while the Transit map is on and nothing specific is up.
    val activeCategory by viewModel.activeCategory.collectAsStateWithLifecycle()
    val transit = rememberTransitOverlayState(
        cameraPositionState,
        visible = TransitOverlayVisibility(
            modeShowsTransit = mapStyle == MapStyle.TRANSIT,
            hasDirections = sheet is Sheet.Directions,
            isNavigating = navigating,
            hasSelectedPlace = sheet is Sheet.PlaceDetail,
            isBrowsingCategory = activeCategory != null,
        ).drawsSystemwideTransit,
    )

    // Indoor venues: our own floor plans, Google's plan at airports, one floor button for both.
    val indoor = rememberIndoorState(viewModel.getApplication<com.kovamaps.android.KovaApp>().graph.indoor)
    val location by viewModel.location.collectAsStateWithLifecycle()
    val mapHeightDp = androidx.compose.ui.platform.LocalConfiguration.current.screenHeightDp.toFloat()
    val flyIndoor: (IndoorFlight) -> Unit = { flight ->
        scope.launch { runCatching { cameraPositionState.animate(CameraUpdateFactory.newLatLngZoom(flight.target.g(), flight.zoom), 700) } }
    }
    // The person's own drag or pinch. It ends indoor follow, until the recenter button.
    val movedByHand = cameraPositionState.cameraMoveStartedReason == com.google.maps.android.compose.CameraMoveStartedReason.GESTURE
    val peek = when (sheet) {
        Sheet.Search -> 190.dp
        is Sheet.PlaceDetail -> 230.dp
        is Sheet.Directions -> 300.dp
        Sheet.Navigating -> 0.dp
    }
    val scaffoldState = rememberBottomSheetScaffoldState(
        bottomSheetState = rememberStandardBottomSheetState(initialValue = SheetValue.PartiallyExpanded, skipHiddenState = false),
    )
    // The map really showing: down to wherever the sheet's top edge is now. The floor buttons
    // and the indoor camera maths both go by this, not by the height of the screen.
    val visibleMapHeightDp = { runCatching { scaffoldState.bottomSheetState.requireOffset() / density.density }.getOrDefault(mapHeightDp - peek.value) }
    IndoorMapEffects(
        state = indoor,
        cameraPositionState = cameraPositionState,
        mapHeightDp = { IndoorCamera.viewportHeightDp(visibleMapHeightDp(), mapHeightDp) },
        location = location,
        // Arrival never fights the person: not while navigating, not with a place card or
        // directions open, not after they have dragged the map.
        cameraIsFree = !navigating && sheet is Sheet.Search && !movedByHand,
        movedByHand = movedByHand,
        onArrive = flyIndoor,
    )

    LaunchedEffect(sheet) {
        if (sheet == Sheet.Navigating) scaffoldState.bottomSheetState.hide()
        else if (scaffoldState.bottomSheetState.currentValue == SheetValue.Hidden || sheet !is Sheet.Search) scaffoldState.bottomSheetState.partialExpand()
    }

    LaunchedEffect(requestedPanel) {
        when (requestedPanel) {
            "assistant" -> showAssistant = true
            "favorites" -> scaffoldState.bottomSheetState.expand()
        }
        if (requestedPanel != null) viewModel.requestedPanel.value = null
    }

    LaunchedEffect(Unit) { viewModel.toast.collect { snackbar.showSnackbar(it) } }

    val tripWarning by viewModel.tripStorageWarning.collectAsStateWithLifecycle()
    LaunchedEffect(tripWarning) {
        tripWarning?.let {
            snackbar.showSnackbar(it)
            viewModel.dismissTripStorageWarning(it)
        }
    }
    val unreadablePlaces by viewModel.sync.unreadablePlaces.collectAsStateWithLifecycle()
    LaunchedEffect(unreadablePlaces > 0) {
        if (unreadablePlaces > 0 && snackbar.showSnackbar(
                "Some saved places couldn't be opened.", actionLabel = "Account",
                duration = androidx.compose.material3.SnackbarDuration.Long,
            ) == androidx.compose.material3.SnackbarResult.ActionPerformed
        ) showAccount = true
    }

    // Read the camera inside a snapshotFlow so panning doesn't recompose the whole screen.
    LaunchedEffect(cameraPositionState) {
        androidx.compose.runtime.snapshotFlow { cameraPositionState.isMoving }.collect { moving ->
            if (!moving) {
                val t = cameraPositionState.position.target
                viewModel.mapCenter = LatLng(t.latitude, t.longitude)
            }
        }
    }
    val darkStyle = remember { MapStyleOptions(DARK_MAP_STYLE) }

    // Camera requests from the view model; the padding keeps targets above the sheet.
    LaunchedEffect(Unit) {
        viewModel.camera.collect { request ->
            runCatching {
                when (request) {
                    is CameraRequest.Center -> {
                        // The first fix landed inside a venue: the arrival flight frames it, and
                        // this unanimated first-fix recenter must not cut that flight short.
                        if (!request.animate && indoor.arrivalInFlight) return@runCatching
                        val update = CameraUpdateFactory.newLatLngZoom(request.target.g(), request.zoom)
                        if (request.animate) cameraPositionState.animate(update, 600) else cameraPositionState.move(update)
                    }
                    is CameraRequest.Fit -> {
                        val builder = LatLngBounds.builder()
                        request.points.forEach { builder.include(it.g()) }
                        cameraPositionState.animate(CameraUpdateFactory.newLatLngBounds(builder.build(), request.paddingPx), 700)
                    }
                    is CameraRequest.Follow -> cameraPositionState.animate(
                        CameraUpdateFactory.newCameraPosition(CameraPosition(request.target.g(), request.zoom, request.tilt, request.bearing)), 900,
                    )
                    CameraRequest.Reset -> cameraPositionState.animate(
                        CameraUpdateFactory.newCameraPosition(CameraPosition(cameraPositionState.position.target, 15.5f, 0f, 0f)), 500,
                    )
                }
            }
        }
    }

    val voiceSearch = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode == Activity.RESULT_OK) {
            result.data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)?.firstOrNull()?.let { viewModel.submitSearch(it) }
        }
    }

    BackHandler(enabled = sheet !is Sheet.Search || navigating) {
        when {
            navigating -> viewModel.endNavigation()
            sheet is Sheet.Directions -> viewModel.closeDirections()
            sheet is Sheet.PlaceDetail -> viewModel.closePlace()
        }
    }

    val photoUrl: (Place.Photo, Int) -> String? = remember(viewModel) { { p, w -> (viewModel.getApplication<com.kovamaps.android.KovaApp>()).graph.places.photoUrl(p.name, w) } }

    BottomSheetScaffold(
        scaffoldState = scaffoldState,
        sheetPeekHeight = peek,
        sheetShape = RoundedCornerShape(topStart = 22.dp, topEnd = 22.dp),
        sheetContainerColor = MaterialTheme.colorScheme.surface,
        sheetSwipeEnabled = !navigating,
        snackbarHost = { SnackbarHost(snackbar) },
        sheetContent = {
            Box(Modifier.fillMaxWidth().fillMaxHeight(0.9f)) {
                when (val s = sheet) {
                    Sheet.Search -> SearchSheet(
                        viewModel,
                        photoUrl,
                        onVoiceSearch = {
                            runCatching {
                                voiceSearch.launch(
                                    Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
                                        .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                                        .putExtra(RecognizerIntent.EXTRA_PROMPT, "Search Kova Maps"),
                                )
                            }.onFailure { scope.launch { snackbar.showSnackbar("Voice search isn't available on this device") } }
                        },
                        onAccount = { showAccount = true },
                        onAskKova = { showAssistant = true },
                        onEditFavorite = { editFavorite = it },
                    )
                    is Sheet.PlaceDetail -> PlaceSheet(
                        place = s.place,
                        loading = s.loading,
                        isFavorite = viewModel.isFavorite(s.place),
                        photoUrl = photoUrl,
                        onClose = viewModel::closePlace,
                        onDirections = { mode -> if (mode == null) viewModel.directions(s.place) else viewModel.directions(s.place, mode) },
                        onToggleFavorite = { viewModel.toggleFavorite(s.place) },
                    )
                    is Sheet.Directions -> DirectionsSheet(
                        state = s,
                        onClose = viewModel::closeDirections,
                        onMode = viewModel::setMode,
                        onSelect = viewModel::selectRoute,
                        onGo = { viewModel.startNavigation() },
                        onAddStop = { showAddStop = true },
                        onRemoveStop = viewModel::removeStop,
                        onTiming = viewModel::setTiming,
                    )
                    Sheet.Navigating -> Spacer(Modifier.height(1.dp))
                }
            }
        },
    ) { _ ->
        Box(Modifier.fillMaxSize()) {
            val bottomPadding = if (navigating) 120.dp else peek
            GoogleMap(
                modifier = Modifier.fillMaxSize(),
                cameraPositionState = cameraPositionState,
                properties = MapProperties(
                    isMyLocationEnabled = hasPermission,
                    mapType = when (mapStyle) {
                        MapStyle.STANDARD, MapStyle.TRANSIT -> MapType.NORMAL
                        MapStyle.SATELLITE -> MapType.HYBRID
                        MapStyle.TERRAIN -> MapType.TERRAIN
                    },
                    isTrafficEnabled = traffic || navigation?.mode == TravelMode.DRIVE,
                    isBuildingEnabled = !indoor.flattenBuildings,
                    isIndoorEnabled = indoor.googleIndoorEnabled,
                    mapStyleOptions = if (dark && (mapStyle == MapStyle.STANDARD || mapStyle == MapStyle.TRANSIT)) darkStyle else null,
                ),
                uiSettings = MapUiSettings(
                    zoomControlsEnabled = false,
                    myLocationButtonEnabled = false,
                    compassEnabled = !navigating,
                    mapToolbarEnabled = false,
                    indoorLevelPickerEnabled = false, // Kova's floor button drives Google's levels
                    tiltGesturesEnabled = true,
                ),
                contentPadding = PaddingValues(top = if (navigating) 140.dp else 72.dp, bottom = bottomPadding),
                onMapLongClick = { viewModel.dropPin(LatLng(it.latitude, it.longitude)) },
                indoorStateChangeListener = indoor.googleListener,
                onMapClick = { if (sheet is Sheet.PlaceDetail) viewModel.closePlace() },
                onPOIClick = { poi ->
                    viewModel.openPlaceId(poi.placeId, Place(poi.placeId, Place.LocalizedText(poi.name), location = LatLng(poi.latLng.latitude, poi.latLng.longitude)))
                },
            ) {
                val plainMap = mapStyle == MapStyle.STANDARD || mapStyle == MapStyle.TRANSIT
                // Under everything else, so routes and pins draw above the plan and the network.
                IndoorOverlay(
                    state = indoor,
                    dark = dark && plainMap,
                    // A trip or a route on screen is not replaced by a place card.
                    selectable = !navigating && sheet !is Sheet.Directions,
                    onSelect = { poi -> viewModel.openIndoorPlace(poi.name, poi.coordinate, poi.placeId) },
                )
                TransitOverlay(transit, darkMap = dark)

                // Routes
                val directions = sheet as? Sheet.Directions
                val nav = navigation
                when {
                    nav != null -> {
                        RouteLines(nav.route, selected = true, traveledTo = nav.progress?.segmentIndex)
                        nav.route.stopIndices.forEach { idx ->
                            nav.route.coordinates.getOrNull(idx)?.let { c ->
                                com.google.maps.android.compose.Marker(state = rememberMarkerStateAt(c.g()), title = "Stop", zIndex = 4f,
                                    icon = com.google.android.gms.maps.model.BitmapDescriptorFactory.defaultMarker(com.google.android.gms.maps.model.BitmapDescriptorFactory.HUE_AZURE))
                            }
                        }
                    }
                    directions != null -> {
                        directions.routes.filter { it.id != directions.selected?.id }.forEach { RouteLines(it, selected = false, traveledTo = null, onClick = { viewModel.selectRoute(it.id) }) }
                        directions.selected?.let { RouteLines(it, selected = true, traveledTo = null) }
                        directions.stops.forEach { stop ->
                            stop.coordinate?.let { c ->
                                com.google.maps.android.compose.Marker(state = rememberMarkerStateAt(c.g()), title = stop.name,
                                    icon = com.google.android.gms.maps.model.BitmapDescriptorFactory.defaultMarker(com.google.android.gms.maps.model.BitmapDescriptorFactory.HUE_AZURE))
                            }
                        }
                    }
                }

                // Search results and the selected place
                val selectedPlace = (sheet as? Sheet.PlaceDetail)?.place ?: directions?.destination ?: nav?.destination
                if (!navigating) {
                    results.forEach { place ->
                        val c = place.coordinate ?: return@forEach
                        if (place.id == selectedPlace?.id) return@forEach
                        androidx.compose.runtime.key(place.id) { MarkerComposable(keys = arrayOf(place.id), state = rememberMarkerStateAt(c.g()), title = place.name, onClick = { viewModel.open(place); true }) {
                            PinDot(Color(0xFFE5484D), place.name.take(1))
                        } }
                    }
                    val resultCoords = results.mapNotNullTo(HashSet()) { it.coordinate }
                    favorites.forEach { f ->
                        if (f.coordinate in resultCoords) return@forEach
                        androidx.compose.runtime.key(f.id) { MarkerComposable(keys = arrayOf(f.id, f.emoji ?: ""), state = rememberMarkerStateAt(f.coordinate.g()), title = f.displayTitle, onClick = { viewModel.open(f); true }, zIndex = 1f) {
                            Box(Modifier.size(28.dp).background(Color.White, CircleShape), contentAlignment = Alignment.Center) {
                                if (f.emoji != null) Text(f.emoji) else Icon(Icons.Default.Favorite, null, tint = Color(0xFFFF375F), modifier = Modifier.size(16.dp))
                            }
                        } }
                    }
                }
                selectedPlace?.coordinate?.let { c ->
                    com.google.maps.android.compose.Marker(state = rememberMarkerStateAt(c.g()), title = selectedPlace.name, zIndex = 3f)
                }

                // Cameras near the drive as small sign-like tiles, and the lights and stop signs
                // along it. Only on a driving trip, so the map at rest stays as clean as it was.
                if (nav != null && nav.mode == TravelMode.DRIVE && !nav.arrived) {
                    CameraOverlay(
                        cameras = if (prefs.cameraAlerts) cameras else emptyList(),
                        signals = trafficSignals,
                        usesMiles = !com.kovamaps.android.ui.common.Format.usesMetric(),
                        onOpenLive = { liveCamera = it },
                    )
                }

                // Traffic incidents from the shared reports table
                incidents.forEach { incident -> androidx.compose.runtime.key(incident.id) {
                    MarkerComposable(
                        keys = arrayOf(incident.id),
                        state = rememberMarkerStateAt(incident.coordinate.g()),
                        title = incident.kind.rawValue,
                        zIndex = 2f,
                        onClick = { viewModel.removeIncident(incident); true },
                    ) {
                        Box(Modifier.size(30.dp).background(Color.White, CircleShape), contentAlignment = Alignment.Center) { Text(incident.kind.emoji) }
                    }
                } }
            }

            IndoorControls(
                state = indoor,
                mapIsFree = !navigating,
                visibleMapHeightDp = visibleMapHeightDp,
                onFly = flyIndoor,
                // 44 dp clears Google's logo, which sits at the bottom left just above the sheet.
                modifier = Modifier.align(Alignment.BottomStart).padding(start = 12.dp, bottom = peek + 44.dp),
            )

            // Floating controls
            if (!navigating) {
                Column(Modifier.align(Alignment.TopEnd).statusBarsPadding().padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    FilledIconButton(onClick = viewModel::cycleMapStyle, colors = IconButtonDefaults.filledIconButtonColors(containerColor = MaterialTheme.colorScheme.surface)) {
                        Icon(Icons.Default.Layers, "Map style", tint = MaterialTheme.colorScheme.onSurface)
                    }
                    FilledIconButton(onClick = viewModel::toggleTraffic, colors = IconButtonDefaults.filledIconButtonColors(containerColor = if (traffic) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surface)) {
                        Icon(Icons.Default.Traffic, "Traffic", tint = if (traffic) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSurface)
                    }
                }
                Column(Modifier.align(Alignment.BottomEnd).padding(end = 12.dp, bottom = peek + 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (viewModel.assistant.isAvailable && sheet is Sheet.Search) {
                        FilledIconButton(onClick = { showAssistant = true }, modifier = Modifier.size(48.dp), colors = IconButtonDefaults.filledIconButtonColors(containerColor = MaterialTheme.colorScheme.surface)) {
                            Text("✨", style = MaterialTheme.typography.titleMedium)
                        }
                    }
                    // Inside a venue the button goes back to the floor plan and follows again.
                    FilledIconButton(onClick = { indoor.recenter()?.let(flyIndoor) ?: viewModel.recenter() }, modifier = Modifier.size(48.dp), colors = IconButtonDefaults.filledIconButtonColors(containerColor = MaterialTheme.colorScheme.surface)) {
                        Icon(Icons.Default.MyLocation, "My location", tint = MaterialTheme.colorScheme.primary)
                    }
                }
                // Below Tower's banner when one is showing, not underneath it.
                AnimatedVisibility(visible = !hasPermission, modifier = Modifier.align(Alignment.TopStart).statusBarsPadding().padding(top = com.kovamaps.android.ui.remote.LocalTopNoticeInset.current).padding(12.dp)) {
                    Surface(shape = RoundedCornerShape(14.dp), color = MaterialTheme.colorScheme.surface, shadowElevation = 4.dp) {
                        Row(Modifier.padding(start = 14.dp, end = 6.dp, top = 6.dp, bottom = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text("Location is off", style = MaterialTheme.typography.labelLarge)
                            TextButton(onClick = requestLocation) { Text("Turn on") }
                        }
                    }
                }
            } else {
                navigation?.let { nav ->
                    val lanes by viewModel.lanes.collectAsStateWithLifecycle()
                    val speedometer by viewModel.speedometer.collectAsStateWithLifecycle()
                    NavigationHud(nav, onEnd = viewModel::endNavigation, onMute = viewModel::toggleMute, onReport = { showReport = true }, onSearchAlong = { showAlong = true }, lanes = lanes, speedometer = speedometer,
                        cameraAlert = cameraAlert.takeIf { nav.mode == TravelMode.DRIVE && prefs.cameraAlerts })
                    Column(Modifier.align(Alignment.CenterEnd).padding(end = 12.dp)) {
                        FilledIconButton(onClick = viewModel::recenter, colors = IconButtonDefaults.filledIconButtonColors(containerColor = MaterialTheme.colorScheme.surface)) {
                            Icon(Icons.Default.MyLocation, "Recenter", tint = MaterialTheme.colorScheme.primary)
                        }
                    }
                }
            }
        }
    }

    liveCamera?.let { camera ->
        ModalBottomSheet(onDismissRequest = { liveCamera = null }) { TrafficCameraSheet(camera, onDone = { liveCamera = null }) }
    }
    // Ask Kova proposed a drive or a favorite: nothing starts or is saved until the person says so.
    val assistantProposal by viewModel.assistantProposal.collectAsStateWithLifecycle()
    assistantProposal?.let { proposal ->
        val (title, name, confirm) = when (proposal) {
            is com.kovamaps.android.data.gemini.KovaAssistant.Action.StartNavigation ->
                Triple("Start navigation?", proposal.destination.name, "Start")
            is com.kovamaps.android.data.gemini.KovaAssistant.Action.ConfirmFavorite ->
                Triple("Add to favorites?", proposal.title, "Add")
            else -> Triple("", "", "")
        }
        // Where it really is: a name alone can be made to look like somewhere else.
        val detail = when (proposal) {
            is com.kovamaps.android.data.gemini.KovaAssistant.Action.StartNavigation -> listOfNotNull(
                proposal.destination.formattedAddress ?: proposal.destination.shortFormattedAddress,
                "${com.kovamaps.android.ui.common.Format.distance(proposal.route.distanceMeters.toDouble())} · ${com.kovamaps.android.ui.common.Format.duration(proposal.route.durationSeconds)} by ${proposal.mode.label.lowercase()}",
            ).joinToString("\n")
            is com.kovamaps.android.data.gemini.KovaAssistant.Action.ConfirmFavorite -> proposal.subtitle.ifBlank {
                String.format(java.util.Locale.US, "%.5f, %.5f", proposal.coordinate.latitude, proposal.coordinate.longitude)
            }
            else -> ""
        }
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { viewModel.declineAssistantProposal(proposal) },
            title = { Text(title) },
            text = {
                Column {
                    Text(name, fontWeight = androidx.compose.ui.text.font.FontWeight.SemiBold)
                    if (detail.isNotBlank()) Text(detail, style = MaterialTheme.typography.bodyMedium)
                    Spacer(Modifier.height(8.dp))
                    Text("Suggested by Ask Kova.", style = MaterialTheme.typography.bodySmall)
                }
            },
            confirmButton = { androidx.compose.material3.TextButton(onClick = { viewModel.confirmAssistantProposal(proposal) }) { Text(confirm) } },
            dismissButton = { androidx.compose.material3.TextButton(onClick = { viewModel.declineAssistantProposal(proposal) }) { Text("Cancel") } },
        )
    }
    // Another app asked Kova to start a drive: nothing starts until the person says so.
    // One prompt at a time: another app's request waits while Ask Kova's is answered.
    externalNavigation?.takeIf { it.lookupOnly && assistantProposal == null }?.let { request ->
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { viewModel.declineExternalNavigation(id = request.id) },
            title = { Text("Look up this place?") },
            text = {
                Column {
                    Text(request.name, fontWeight = androidx.compose.ui.text.font.FontWeight.SemiBold)
                    Spacer(Modifier.height(8.dp))
                    Text(request.requestedBy?.let { "Shared by $it." } ?: "Another app shared this with Kova.", style = MaterialTheme.typography.bodySmall)
                }
            },
            confirmButton = { androidx.compose.material3.TextButton(onClick = { viewModel.showExternalPlace(request.id) }) { Text("Search") } },
            dismissButton = { androidx.compose.material3.TextButton(onClick = { viewModel.declineExternalNavigation(id = request.id) }) { Text("Cancel") } },
        )
    }
    externalNavigation?.takeIf { !it.lookupOnly && assistantProposal == null }?.let { request ->
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { viewModel.declineExternalNavigation(id = request.id) },
            title = { Text(if (request.startDrive) "Start navigation?" else "Get directions?") },
            text = {
                Column {
                    Text(request.name, fontWeight = androidx.compose.ui.text.font.FontWeight.SemiBold)
                    Spacer(Modifier.height(8.dp))
                    Text(
                        request.requestedBy?.let { "Requested by $it." } ?: "Another app sent this destination to Kova.",
                        style = MaterialTheme.typography.bodySmall,
                    )
                }
            },
            confirmButton = { androidx.compose.material3.TextButton(onClick = { viewModel.confirmExternalNavigation(request.id) }) { Text(if (request.startDrive) "Start" else "Directions") } },
            dismissButton = {
                Row {
                    androidx.compose.material3.TextButton(onClick = { viewModel.showExternalPlace(request.id) }) { Text("Show place") }
                    androidx.compose.material3.TextButton(onClick = { viewModel.declineExternalNavigation(id = request.id) }) { Text("Cancel") }
                }
            },
        )
    }
    if (showAssistant) {
        ModalBottomSheet(onDismissRequest = { showAssistant = false }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            AssistantSheet(viewModel.assistant, onOpenPlace = { showAssistant = false; viewModel.open(it) })
        }
    }
    if (showAccount) {
        ModalBottomSheet(onDismissRequest = { showAccount = false }) {
            AccountSheet(viewModel.sync, favorites.size, onDone = { showAccount = false }, settings = viewModel.settingsRepo)
        }
    }
    if (showAlong) {
        ModalBottomSheet(onDismissRequest = { showAlong = false; viewModel.clearAlongRoute() }) {
            Column(Modifier.navigationBarsPadding().fillMaxHeight(0.7f)) {
                Text("Search along route", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold, modifier = Modifier.padding(horizontal = 20.dp))
                androidx.compose.foundation.lazy.LazyRow(contentPadding = PaddingValues(horizontal = 16.dp, vertical = 10.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    val options = listOf("⛽ Gas" to listOf("gas_station"), "☕ Coffee" to listOf("cafe", "coffee_shop"), "🍔 Food" to listOf("restaurant", "fast_food_restaurant"),
                        "🔌 EV" to listOf("electric_vehicle_charging_station"), "🅿️ Parking" to listOf("parking"), "🚻 Rest stop" to listOf("rest_stop", "gas_station"))
                    items(options.size) { i -> com.kovamaps.android.ui.common.Chip(options[i].first) { viewModel.searchAlongRoute(options[i].second) } }
                }
                androidx.compose.foundation.lazy.LazyColumn {
                    items(alongRoute.size) { i -> PlaceRow(alongRoute[i], photoUrl, viewModel.userLatLng) { viewModel.addStopDuringNavigation(alongRoute[i]); showAlong = false } }
                }
            }
        }
    }
    if (showReport) {
        ModalBottomSheet(onDismissRequest = { showReport = false }) {
            Column(Modifier.navigationBarsPadding().padding(horizontal = 20.dp, vertical = 8.dp)) {
                Text("Report", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                Text("Shared with other Kova Maps drivers nearby for the next two hours.", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.height(12.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    IncidentKind.entries.forEach { kind ->
                        Button(onClick = { viewModel.report(kind); showReport = false }, modifier = Modifier.weight(1f), shape = RoundedCornerShape(14.dp), contentPadding = PaddingValues(vertical = 14.dp, horizontal = 4.dp)) {
                            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                                Text(kind.emoji, style = MaterialTheme.typography.titleLarge)
                                Text(kind.rawValue, style = MaterialTheme.typography.labelSmall, maxLines = 2, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
                            }
                        }
                    }
                }
                Spacer(Modifier.height(12.dp))
            }
        }
    }
    if (showAddStop) {
        val d = sheet as? Sheet.Directions
        ModalBottomSheet(onDismissRequest = { showAddStop = false }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            AddStopSheet(viewModel, photoUrl, onPick = { viewModel.addStop(it); showAddStop = false })
        }
        if (d == null) showAddStop = false
    }
    editFavorite?.let { favorite ->
        ModalBottomSheet(onDismissRequest = { editFavorite = null }) {
            EditFavoriteSheet(favorite, onSave = { viewModel.store.updateFavorite(it); editFavorite = null }, onDelete = { viewModel.store.removeFavorite(favorite.id); editFavorite = null }, onOpen = { editFavorite = null; viewModel.open(favorite) })
        }
    }
}

@Composable
private fun RouteLines(route: Route, selected: Boolean, traveledTo: Int?, onClick: (() -> Unit)? = null) {
    val points = route.coordinates.map { it.g() }
    val click: (com.google.android.gms.maps.model.Polyline) -> Unit = { onClick?.invoke() }
    if (!selected) {
        // Alternates stay quiet: thin, translucent, tappable.
        Polyline(points = points, color = RouteAlternate.copy(alpha = 0.55f), width = 12f, zIndex = 0.5f, jointType = JointType.ROUND,
            startCap = RoundCap(), endCap = RoundCap(), clickable = onClick != null, onClick = click)
        return
    }
    val width = 20f
    val dotted = listOf(com.google.android.gms.maps.model.Dot(), com.google.android.gms.maps.model.Gap(14f))
    // White casing under the whole route so it reads on any map style.
    Polyline(points = points, color = Color.White, width = width + 8f, zIndex = 1f, jointType = JointType.ROUND, startCap = RoundCap(), endCap = RoundCap())
    when (route.mode) {
        TravelMode.WALK -> Polyline(points = points, color = KovaBlue, width = width, pattern = dotted, zIndex = 2f)
        TravelMode.TRANSIT -> route.steps.forEach { step ->
            val pts = step.coordinates.map { it.g() }
            if (pts.size < 2) return@forEach
            val transit = step.transit
            if (transit == null) {
                Polyline(points = pts, color = KovaBlue, width = width * 0.8f, pattern = dotted, zIndex = 2f)
            } else {
                val color = transit.color?.let { runCatching { Color(android.graphics.Color.parseColor(it)) }.getOrNull() } ?: KovaBlue
                Polyline(points = pts, color = color, width = width, zIndex = 3f, jointType = JointType.ROUND, startCap = RoundCap(), endCap = RoundCap())
            }
        }
        else -> {
            Polyline(points = points, color = KovaBlue, width = width, zIndex = 2f, jointType = JointType.ROUND, startCap = RoundCap(), endCap = RoundCap())
            // Tower's traffic_coloring switch: off leaves the plain route line. Reading the tick
            // redraws the line when the switch changes, not at the next camera move.
            val flags by com.kovamaps.android.data.remote.RemoteFlags.changes.collectAsStateWithLifecycle()
            val coloring = remember(flags) { com.kovamaps.android.data.remote.RemoteFlags.allows(com.kovamaps.android.data.remote.RemoteConfig.Feature.TRAFFIC_COLORING) }
            if (coloring) route.congestion.forEach { span ->
                val slice = points.subList(span.startIndex.coerceIn(0, points.size - 1), (span.endIndex + 1).coerceIn(1, points.size))
                if (slice.size >= 2) Polyline(points = slice, color = if (span.level == Congestion.JAM) TrafficJam else TrafficSlow, width = width, zIndex = 3f, jointType = JointType.ROUND)
            }
        }
    }
    if (traveledTo != null && traveledTo > 0) {
        Polyline(points = points.subList(0, (traveledTo + 1).coerceAtMost(points.size)), color = Color(0xFF9AA3AF), width = width, zIndex = 4f, jointType = JointType.ROUND)
    }
}

@Composable
private fun PinDot(color: Color, label: String, large: Boolean = false) {
    Box(Modifier.size(if (large) 40.dp else 30.dp).background(color, CircleShape).padding(2.dp), contentAlignment = Alignment.Center) {
        Box(Modifier.fillMaxSize().background(Color.White.copy(alpha = 0.2f), CircleShape), contentAlignment = Alignment.Center) {
            Text(label, color = Color.White, style = if (large) MaterialTheme.typography.titleMedium else MaterialTheme.typography.labelMedium, fontWeight = FontWeight.Bold)
        }
    }
}

@Composable
private fun AddStopSheet(viewModel: MapViewModel, photoUrl: (Place.Photo, Int) -> String?, onPick: (Place) -> Unit) {
    var text by remember { mutableStateOf("") }
    var found by remember { mutableStateOf<List<Place>>(emptyList()) }
    val scope = rememberCoroutineScope()
    val here = viewModel.userLatLng
    Column(Modifier.navigationBarsPadding().fillMaxHeight(0.8f)) {
        Text("Add a stop", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold, modifier = Modifier.padding(horizontal = 20.dp))
        OutlinedTextField(
            value = text, onValueChange = { text = it }, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
            placeholder = { Text("Gas, coffee, a place…") }, singleLine = true,
            keyboardActions = androidx.compose.foundation.text.KeyboardActions(onSearch = {
                scope.launch { found = runCatching { viewModel.getApplication<com.kovamaps.android.KovaApp>().graph.places.searchText(text, here) }.getOrDefault(emptyList()) }
            }),
            keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(imeAction = androidx.compose.ui.text.input.ImeAction.Search),
        )
        Row(Modifier.padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            listOf("Gas" to "gas_station", "Coffee" to "cafe", "Food" to "restaurant", "EV" to "electric_vehicle_charging_station", "Parking" to "parking").forEach { (label, type) ->
                com.kovamaps.android.ui.common.Chip(label) {
                    scope.launch { found = runCatching { here?.let { viewModel.getApplication<com.kovamaps.android.KovaApp>().graph.places.searchNearby(listOf(type), it, 4_000.0, 10, true) } ?: emptyList() }.getOrDefault(emptyList()) }
                }
            }
        }
        androidx.compose.foundation.lazy.LazyColumn(Modifier.fillMaxWidth()) {
            items(found.size) { i -> PlaceRow(found[i], photoUrl, here) { onPick(found[i]) } }
        }
    }
}

@Composable
private fun EditFavoriteSheet(
    favorite: com.kovamaps.android.data.model.FavoritePlace,
    onSave: (com.kovamaps.android.data.model.FavoritePlace) -> Unit,
    onDelete: () -> Unit,
    onOpen: () -> Unit,
) {
    var title by remember { mutableStateOf(favorite.customTitle ?: "") }
    var emoji by remember { mutableStateOf(favorite.emoji ?: "") }
    var colorHex by remember { mutableStateOf(favorite.colorHex) }
    Column(Modifier.navigationBarsPadding().padding(horizontal = 20.dp, vertical = 8.dp)) {
        Text(favorite.title, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
        Text(favorite.subtitle, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Spacer(Modifier.height(12.dp))
        OutlinedTextField(value = title, onValueChange = { title = it }, label = { Text("Label (Home, Work, Gym…)") }, singleLine = true, modifier = Modifier.fillMaxWidth())
        Spacer(Modifier.height(8.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            listOf("🏠", "💼", "🏋️", "☕", "🍕", "🛒", "✈️", "❤️").forEach { e ->
                Surface(onClick = { emoji = if (emoji == e) "" else e }, shape = CircleShape, color = if (emoji == e) MaterialTheme.colorScheme.primaryContainer else MaterialTheme.colorScheme.surfaceVariant, modifier = Modifier.size(38.dp)) {
                    Box(contentAlignment = Alignment.Center) { Text(e) }
                }
            }
        }
        Spacer(Modifier.height(8.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            listOf("#0A84FF", "#FF375F", "#30D158", "#FF9F0A", "#BF5AF2", "#64D2FF").forEach { hex ->
                val c = Color(android.graphics.Color.parseColor(hex))
                Box(
                    Modifier.size(30.dp).background(c, CircleShape)
                        .then(if (colorHex == hex) Modifier.padding(0.dp) else Modifier)
                        .border(if (colorHex == hex) 3.dp else 0.dp, MaterialTheme.colorScheme.onSurface, CircleShape)
                        .clickable { colorHex = if (colorHex == hex) null else hex },
                )
            }
        }
        Spacer(Modifier.height(16.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = { onSave(favorite.copy(customTitle = title.ifBlank { null }, emoji = emoji.ifBlank { null }, colorHex = colorHex)) }, modifier = Modifier.weight(1f), shape = RoundedCornerShape(14.dp)) { Text("Save") }
            TextButton(onClick = onOpen) { Text("Open") }
            TextButton(onClick = onDelete, colors = androidx.compose.material3.ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)) { Text("Remove") }
        }
        Spacer(Modifier.height(8.dp))
    }
}

/** A restrained dark style: Google's night palette with POI labels kept legible. */
private const val DARK_MAP_STYLE = """
[
  {"elementType":"geometry","stylers":[{"color":"#1c2230"}]},
  {"elementType":"labels.text.fill","stylers":[{"color":"#9aa4b5"}]},
  {"elementType":"labels.text.stroke","stylers":[{"color":"#1c2230"}]},
  {"featureType":"administrative","elementType":"geometry","stylers":[{"color":"#3a4457"}]},
  {"featureType":"landscape.man_made","elementType":"geometry.fill","stylers":[{"color":"#2a3448"}]},
  {"featureType":"landscape.man_made","elementType":"geometry.stroke","stylers":[{"color":"#8090ae"}]},
  {"featureType":"poi","elementType":"labels.text.fill","stylers":[{"color":"#8e98a9"}]},
  {"featureType":"poi.park","elementType":"geometry","stylers":[{"color":"#1f3327"}]},
  {"featureType":"road","elementType":"geometry.fill","stylers":[{"color":"#2b3447"}]},
  {"featureType":"road","elementType":"geometry.stroke","stylers":[{"color":"#1c2230"}]},
  {"featureType":"road.highway","elementType":"geometry.fill","stylers":[{"color":"#3d4a63"}]},
  {"featureType":"road.highway","elementType":"geometry.stroke","stylers":[{"color":"#2b3447"}]},
  {"featureType":"transit","elementType":"geometry","stylers":[{"color":"#2a3345"}]},
  {"featureType":"water","elementType":"geometry","stylers":[{"color":"#0e1626"}]},
  {"featureType":"water","elementType":"labels.text.fill","stylers":[{"color":"#4f5f7a"}]}
]
"""

/** A marker state that follows [position] across recompositions. */
@Composable
private fun rememberMarkerStateAt(position: GLatLng): com.google.maps.android.compose.MarkerState {
    val state = rememberMarkerState(position = position)
    androidx.compose.runtime.SideEffect { if (state.position != position) state.position = position }
    return state
}
