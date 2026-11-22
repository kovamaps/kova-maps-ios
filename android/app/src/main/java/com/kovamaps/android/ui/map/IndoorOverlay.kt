/*
 * HOW TO HOST INDOOR MAPS IN MapScreen.kt
 * ---------------------------------------
 * Nothing here is wired into MapScreen.kt or MapViewModel.kt yet. These are the exact lines.
 * `graph.indoor` already exists in AppGraph.
 *
 * 1. Near the other state at the top of MapScreen(), after `cameraPositionState` is created:
 *
 *        val indoor = rememberIndoorState(viewModel.getApplication<com.kovamaps.android.KovaApp>().graph.indoor)
 *        val location by viewModel.location.collectAsStateWithLifecycle()
 *        val mapHeightDp = androidx.compose.ui.platform.LocalConfiguration.current.screenHeightDp.toFloat()
 *        val flyIndoor: (IndoorFlight) -> Unit = { flight ->
 *            scope.launch { runCatching { cameraPositionState.animate(CameraUpdateFactory.newLatLngZoom(flight.target.g(), flight.zoom), 700) } }
 *        }
 *        IndoorMapEffects(
 *            state = indoor,
 *            cameraPositionState = cameraPositionState,
 *            mapHeightDp = mapHeightDp,
 *            location = location,
 *            // Arrival never fights the person: not while navigating, not with a place card or
 *            // directions open, not after they have dragged the map (the recenter button frees it).
 *            cameraIsFree = !navigating && sheet is Sheet.Search &&
 *                cameraPositionState.cameraMoveStartedReason != com.google.maps.android.compose.CameraMoveStartedReason.GESTURE,
 *            onArrive = flyIndoor,
 *        )
 *
 *    (`navigating` and `sheet` must be declared above it; move the block below `val navigating`.)
 *
 * 2. In the GoogleMap(...) call, change three arguments and add one:
 *
 *        properties = MapProperties(
 *            ...
 *            isBuildingEnabled = !indoor.flattenBuildings,     // was: true
 *            isIndoorEnabled = indoor.googleIndoorEnabled,     // was: true
 *        ),
 *        uiSettings = MapUiSettings(
 *            ...
 *            indoorLevelPickerEnabled = false,                 // was: true; Kova's floor button drives Google's levels
 *        ),
 *        indoorStateChangeListener = indoor.googleListener,    // new
 *
 * 3. Inside the GoogleMap content lambda, first, so routes and pins draw above the plan:
 *
 *        IndoorOverlay(
 *            state = indoor,
 *            dark = dark && mapStyle == MapStyle.STANDARD,
 *            onSelect = { poi ->
 *                val id = poi.placeId
 *                if (id != null) viewModel.openPlaceId(id, Place(id, Place.LocalizedText(poi.name), location = poi.coordinate))
 *                else viewModel.openCoordinateFromLink(poi.name, poi.coordinate, directions = false)
 *            },
 *        )
 *
 *    The overlay draws nothing while Google's plan is the one showing (airports) or no venue is
 *    under the camera, and keeps drawing during navigation, as on iOS. To hide it on satellite
 *    or terrain, wrap the call in `if (mapStyle == MapStyle.STANDARD)`.
 *
 * 4. Inside the `Box(Modifier.fillMaxSize())` that holds the map, after the GoogleMap and outside
 *    the `if (!navigating)` block (the controls hide themselves):
 *
 *        IndoorControls(
 *            state = indoor,
 *            mapIsFree = !navigating,                          // both buttons hide and the directory closes while navigating
 *            visibleMapHeightDp = mapHeightDp - peek.value,    // both buttons hide under 300 dp of visible map
 *            onFly = flyIndoor,
 *            // 44 dp clears Google's logo, which sits at the bottom left just above the sheet.
 *            modifier = Modifier.align(Alignment.BottomStart).padding(start = 12.dp, bottom = peek + 44.dp),
 *        )
 *
 *    The floor button shows only when the building on screen has more than one floor; the
 *    Browse button only when a listed or found venue (or a mapped building with a name) is
 *    under the camera.
 *
 * Imports for MapScreen.kt:
 *        import com.kovamaps.android.ui.indoor.IndoorControls
 *        import com.kovamaps.android.ui.indoor.IndoorFlight
 *        import com.kovamaps.android.ui.indoor.rememberIndoorState
 *
 * The remote switch: `AppGraph.indoor` is built with `allowed = { true }`. Replace that lambda
 * with the remote flag; nothing else changes.
 */
package com.kovamaps.android.ui.map

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.location.Location
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.google.android.gms.maps.model.BitmapDescriptor
import com.google.android.gms.maps.model.BitmapDescriptorFactory
import com.google.android.gms.maps.model.JointType
import com.google.android.gms.maps.model.RoundCap
import com.google.maps.android.compose.CameraPositionState
import com.google.maps.android.compose.GoogleMapComposable
import com.google.maps.android.compose.MapEffect
import com.google.maps.android.compose.MapsComposeExperimentalApi
import com.google.maps.android.compose.Marker
import com.google.maps.android.compose.MarkerComposable
import com.google.maps.android.compose.MarkerState
import com.google.maps.android.compose.Polygon
import com.google.maps.android.compose.Polyline
import com.kovamaps.android.data.indoor.IndoorFeature
import com.kovamaps.android.data.indoor.IndoorPoi
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.ui.indoor.IndoorFlight
import com.kovamaps.android.ui.indoor.IndoorPoiStyle
import com.kovamaps.android.ui.indoor.IndoorState
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.conflate
import com.google.android.gms.maps.model.LatLng as GLatLng

/**
 * Feeds the indoor state from outside the map: the camera, a few times a second while it
 * moves and once when it stops, and each location fix for the arrival behaviour.
 */
@Composable
fun IndoorMapEffects(
    state: IndoorState,
    cameraPositionState: CameraPositionState,
    mapHeightDp: Float,
    location: Location?,
    cameraIsFree: Boolean,
    onArrive: (IndoorFlight) -> Unit,
) {
    LaunchedEffect(state, cameraPositionState, mapHeightDp) {
        // Conflated, with a pause after each: the newest position always arrives, never every frame.
        snapshotFlow { cameraPositionState.position }.conflate().collect { position ->
            state.cameraChanged(LatLng(position.target.latitude, position.target.longitude), position.zoom, mapHeightDp.toDouble())
            delay(120)
        }
    }
    val arrive by rememberUpdatedState(onArrive)
    // Keyed on the camera too: an arrival held back while the map was busy is owed once it frees up.
    LaunchedEffect(state, location, cameraIsFree) {
        val fix = location ?: return@LaunchedEffect
        val accuracy = if (fix.hasAccuracy()) fix.accuracy.toDouble() else -1.0
        state.locationChanged(LatLng(fix.latitude, fix.longitude), accuracy, cameraIsFree)?.let { arrive(it) }
    }
}

/**
 * Our own floor plan, drawn on the Google map the way iOS draws it: a lighter footprint, thin
 * room outlines, category-coloured dots for most places, and icon badges with names for the
 * ones people look for, plus yellow gate tags at airports. Also connects Google's own indoor
 * buildings to [state], so it must stay in the map's content even when it draws nothing.
 *
 * Must be called inside `GoogleMap { }`.
 */
@OptIn(MapsComposeExperimentalApi::class)
@Composable
@GoogleMapComposable
fun IndoorOverlay(state: IndoorState, dark: Boolean, onSelect: (IndoorPoi) -> Unit) {
    MapEffect(state) { map ->
        state.attach(map)
        try { awaitCancellation() } finally { state.attach(null) }
    }
    // Switching Google's plan back on doesn't always announce the building again; ask.
    LaunchedEffect(state, state.googleIndoorEnabled) { state.refreshGoogleBuilding() }

    if (!state.drawsOwnFloorPlan) return
    val features = state.visibleFeatures
    val labels = state.visibleLabels
    val shapes = remember { HashMap<Long, PlanShape>() }
    val scene = remember(features, labels) {
        if (shapes.size > 6_000) shapes.clear()
        val all = features.map { feature -> shapes.getOrPut(feature.id) { PlanShape(feature) } }
        IndoorScene(
            // Big spaces first so rooms drawn on top of a concourse stay visible.
            areas = all.filter { it.isArea }.sortedBy { it.order },
            lines = all.filter { !it.isArea && it.points.size > 1 },
            dots = labels.dots.filter { it.category != IndoorPoi.Category.GATE }.take(MAX_DOTS),
            places = labels.badges.filter { it.category != IndoorPoi.Category.GATE }.take(MAX_BADGES),
            gates = labels.badges.filter { it.category == IndoorPoi.Category.GATE }.take(MAX_GATES),
        )
    }
    IndoorPlanLayers(scene, dark, onSelect)
}

// Google markers don't hide each other when they collide, as Mapbox's annotations do, so the
// caps are lower than on iOS; the label grid has already thinned what reaches here.
private const val MAX_DOTS = 200
private const val MAX_BADGES = 80
private const val MAX_GATES = 40

/** A feature ready to draw: its points are converted once and reused across floor changes. */
@Immutable
private class PlanShape(feature: IndoorFeature) {
    val id: Long = feature.id
    val kind: IndoorFeature.Kind = feature.kind
    val isArea: Boolean = feature.isArea
    val points: List<GLatLng> = feature.coordinates.map { GLatLng(it.latitude, it.longitude) }
    val order: Int = when (kind) {
        IndoorFeature.Kind.FOOTPRINT -> -1
        IndoorFeature.Kind.AREA -> 0
        IndoorFeature.Kind.CORRIDOR -> 1
        IndoorFeature.Kind.ROOM -> 2
        IndoorFeature.Kind.SHOP, IndoorFeature.Kind.AMENITY, IndoorFeature.Kind.GATE -> 3
        IndoorFeature.Kind.STAIRS, IndoorFeature.Kind.WALL -> 4
    }
}

@Immutable
private class IndoorScene(
    val areas: List<PlanShape>,
    val lines: List<PlanShape>,
    val dots: List<IndoorPoi>,
    val places: List<IndoorPoi>,
    val gates: List<IndoorPoi>,
)

/** The plan's palette. Slate on the dark map, pale grey on the light one; corridors a step lighter than rooms. */
private object PlanPalette {
    fun fill(kind: IndoorFeature.Kind, dark: Boolean): Color = if (dark) when (kind) {
        IndoorFeature.Kind.FOOTPRINT -> Color(0xF2576382)
        IndoorFeature.Kind.CORRIDOR -> Color(0xF27885A3)
        IndoorFeature.Kind.AREA -> Color(0xF2667391)
        IndoorFeature.Kind.SHOP, IndoorFeature.Kind.AMENITY -> Color(0xF25C6987)
        else -> Color(0xF25E6B8A)
    } else when (kind) {
        IndoorFeature.Kind.FOOTPRINT -> Color(0xF7F2F2F5)
        IndoorFeature.Kind.CORRIDOR -> Color(0xF7FCFCFC)
        IndoorFeature.Kind.AREA -> Color(0xF7EDEDF2)
        IndoorFeature.Kind.SHOP, IndoorFeature.Kind.AMENITY -> Color(0xF7E6E6EB)
        else -> Color(0xF7E8E8ED)
    }

    fun outline(dark: Boolean): Color = if (dark) Color(0xFF9EABC7) else Color(0xFFB8B8B8)
    val stairs = Color(0xCCFF9F0A)
    fun text(dark: Boolean): Color = if (dark) Color.White else Color(0xFF14181F)
    fun halo(dark: Boolean): Color = if (dark) Color(0xFF1C2230) else Color.White
}

@Composable
@GoogleMapComposable
private fun IndoorPlanLayers(scene: IndoorScene, dark: Boolean, onSelect: (IndoorPoi) -> Unit) {
    val density = LocalDensity.current
    val hairline = with(density) { 1.dp.toPx() }
    val outline = PlanPalette.outline(dark)
    val select by rememberUpdatedState(onSelect)

    // Under the route line (zIndex 0.5 and up in MapScreen) and above the base map.
    scene.areas.forEach { shape ->
        key(shape.id) {
            Polygon(
                points = shape.points,
                fillColor = PlanPalette.fill(shape.kind, dark),
                strokeColor = outline,
                strokeWidth = hairline,
                strokeJointType = JointType.ROUND,
                zIndex = 0.1f + shape.order * 0.02f,
            )
        }
    }
    scene.lines.forEach { shape ->
        key(shape.id) {
            Polyline(
                points = shape.points,
                color = if (shape.kind == IndoorFeature.Kind.STAIRS) PlanPalette.stairs else outline,
                width = if (shape.kind == IndoorFeature.Kind.WALL) hairline else hairline * 2,
                startCap = RoundCap(),
                endCap = RoundCap(),
                zIndex = 0.3f,
            )
        }
    }

    // One small bitmap per category, shared by every dot.
    val dotIcons = remember(density) { HashMap<IndoorPoi.Category, BitmapDescriptor>() }
    scene.dots.forEach { poi ->
        key(poi.id) {
            Marker(
                state = remember(poi.coordinate) { MarkerState(GLatLng(poi.coordinate.latitude, poi.coordinate.longitude)) },
                icon = dotIcons.getOrPut(poi.category) { dotIcon(IndoorPoiStyle.color(poi.category), density.density) },
                anchor = Offset(0.5f, 0.5f),
                title = poi.name,
                zIndex = 0.5f,
                onClick = { select(poi); true },
            )
        }
    }
    scene.places.forEach { poi ->
        key(poi.id) {
            MarkerComposable(
                keys = arrayOf(poi.id, poi.name, dark),
                state = remember(poi.coordinate) { MarkerState(GLatLng(poi.coordinate.latitude, poi.coordinate.longitude)) },
                anchor = Offset(0.5f, 0.5f),
                title = poi.name,
                zIndex = 0.7f,
                onClick = { select(poi); true },
            ) { IndoorPoiBadge(poi, dark) }
        }
    }
    scene.gates.forEach { poi ->
        key(poi.id) {
            MarkerComposable(
                keys = arrayOf(poi.id, poi.name),
                state = remember(poi.coordinate) { MarkerState(GLatLng(poi.coordinate.latitude, poi.coordinate.longitude)) },
                anchor = Offset(0.5f, 0.5f),
                title = poi.name,
                zIndex = 0.6f,
                onClick = { select(poi); true },
            ) { IndoorGateTag(poi.name) }
        }
    }
}

/** A coloured dot with a white rim, 11 dp across. */
private fun dotIcon(color: Color, density: Float): BitmapDescriptor {
    val size = (11 * density).toInt().coerceAtLeast(6)
    val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
    val canvas = Canvas(bitmap)
    val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    val rim = density
    paint.color = Color.White.copy(alpha = 0.85f).toArgb()
    canvas.drawCircle(size / 2f, size / 2f, size / 2f, paint)
    paint.color = color.toArgb()
    canvas.drawCircle(size / 2f, size / 2f, size / 2f - rim, paint)
    return BitmapDescriptorFactory.fromBitmap(bitmap)
}

/**
 * A place badge: a coloured disc with a white glyph and the name beside it, outlined in the
 * map's own colour so it reads on the dark style as well as the light one.
 */
@Composable
private fun IndoorPoiBadge(poi: IndoorPoi, dark: Boolean) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp), modifier = Modifier.padding(2.dp)) {
        Box(
            Modifier.size(22.dp).background(IndoorPoiStyle.color(poi.category), CircleShape).border(1.5.dp, Color.White.copy(alpha = 0.9f), CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            Icon(IndoorPoiStyle.icon(poi), contentDescription = null, tint = Color.White, modifier = Modifier.size(13.dp))
        }
        val style = TextStyle(fontSize = 12.sp, fontWeight = FontWeight.SemiBold, lineHeight = 14.sp)
        Box(Modifier.widthIn(max = 110.dp)) {
            Text(poi.name, style = style.copy(drawStyle = Stroke(width = with(LocalDensity.current) { 3.dp.toPx() })), color = PlanPalette.halo(dark), maxLines = 3, overflow = TextOverflow.Ellipsis)
            Text(poi.name, style = style, color = PlanPalette.text(dark), maxLines = 3, overflow = TextOverflow.Ellipsis)
        }
    }
}

/** Airport gate tag: the yellow "B20" label. */
@Composable
private fun IndoorGateTag(name: String) {
    Text(
        name,
        fontSize = 11.sp,
        fontWeight = FontWeight.Bold,
        color = Color.Black,
        maxLines = 1,
        modifier = Modifier.background(IndoorPoiStyle.color(IndoorPoi.Category.GATE), RoundedCornerShape(4.dp)).padding(horizontal = 5.dp, vertical = 2.dp),
    )
}
