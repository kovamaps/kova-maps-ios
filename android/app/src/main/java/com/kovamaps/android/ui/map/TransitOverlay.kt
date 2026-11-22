// HOSTING THE TRANSIT OVERLAY (not wired into MapScreen/MapViewModel yet; these are the lines to add)
//
// 1. A Transit map mode. In MapViewModel: `enum class MapStyle { STANDARD, TRANSIT, SATELLITE, TERRAIN }`.
//    In MapScreen's MapProperties: `MapStyle.TRANSIT -> MapType.NORMAL`, and keep the dark style on it:
//    `mapStyleOptions = if (dark && (mapStyle == MapStyle.STANDARD || mapStyle == MapStyle.TRANSIT)) darkStyle else null`
//    The existing `cycleMapStyle()` then steps through it; nothing else is needed to toggle.
//
// 2. In MapScreen, after `cameraPositionState` is created. The overlay is on only while the Transit
//    map is on and nothing specific is up: no route preview, no navigation, no place card, no category.
//        val activeCategory by viewModel.activeCategory.collectAsStateWithLifecycle()
//        val transit = rememberTransitOverlayState(
//            cameraPositionState,
//            visible = TransitOverlayVisibility(
//                modeShowsTransit = mapStyle == MapStyle.TRANSIT,
//                hasDirections = sheet is Sheet.Directions,
//                isNavigating = navigation != null,
//                hasSelectedPlace = sheet is Sheet.PlaceDetail,
//                isBrowsingCategory = activeCategory != null,
//            ).drawsSystemwideTransit,
//        )
//
// 3. Inside the `GoogleMap { ... }` content, before the routes so everything else draws above it:
//        TransitOverlay(transit, darkMap = dark)
//
// 4. The remote switch: `graph.transitAllowed = { /* the remote flag */ }` in AppGraph. While it
//    answers false nothing is fetched and nothing is drawn, New York's bundled network included.
//
// Camera distance: every threshold below is iOS's, in metres from the camera to the middle of the
// map. Google's zoom is converted with `TransitNetwork.cameraDistance` (see there for the formula),
// using the map's height in dp. Pass `viewHeightDp` if the map does not fill the screen.

package com.kovamaps.android.ui.map

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import com.google.android.gms.maps.model.BitmapDescriptor
import com.google.android.gms.maps.model.BitmapDescriptorFactory
import com.google.android.gms.maps.model.JointType
import com.google.android.gms.maps.model.RoundCap
import com.google.maps.android.compose.CameraPositionState
import com.google.maps.android.compose.GoogleMapComposable
import com.google.maps.android.compose.Marker
import com.google.maps.android.compose.MarkerState
import com.google.maps.android.compose.Polyline
import com.kovamaps.android.KovaApp
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.transit.TransitColors
import com.kovamaps.android.data.transit.TransitDot
import com.kovamaps.android.data.transit.TransitDotKind
import com.kovamaps.android.data.transit.TransitNetwork
import com.kovamaps.android.data.transit.TransitPlanner
import com.kovamaps.android.data.transit.TransitPolyline
import com.kovamaps.android.data.transit.TransitRepository
import com.kovamaps.android.data.transit.TransitScene
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.withContext
import com.google.android.gms.maps.model.LatLng as GLatLng

/**
 * What the Transit map is drawing. The scene is replaced only when something in it changed, and
 * the lists inside it that did not change are the same objects as before, so a pan that brings
 * no stop in or out recomposes nothing.
 */
@Stable
class TransitOverlayState(private val repository: TransitRepository) {
    var scene: TransitScene by mutableStateOf(TransitScene.EMPTY)
        private set

    /**
     * Feed it the camera. [zoom] is Google's; it is turned into the camera distance iOS measures
     * in, for a map [viewHeightDp] tall. [visible] false empties the map and stops the requests.
     */
    suspend fun update(center: LatLng, zoom: Float, viewHeightDp: Float, visible: Boolean) {
        val previous = scene
        val distance = TransitNetwork.cameraDistance(zoom.toDouble(), center.latitude, viewHeightDp.toDouble())
        // Off the main thread: the first look at New York's bus stops sorts through a few hundred.
        val next = withContext(Dispatchers.Default) { TransitPlanner.reuse(previous, repository.scene(center, distance, visible)) }
        if (next !== previous) scene = next
    }
}

/**
 * The state for [TransitOverlay], kept in step with the camera. Follows the map as it moves
 * (frames that arrive while one is being worked out are skipped) and fills in when a file or a
 * reply finishes loading with the map standing still.
 */
@Composable
fun rememberTransitOverlayState(
    cameraPositionState: CameraPositionState,
    visible: Boolean,
    repository: TransitRepository = (LocalContext.current.applicationContext as KovaApp).graph.transit,
    viewHeightDp: Float = LocalConfiguration.current.screenHeightDp.toFloat(),
): TransitOverlayState {
    val state = remember(repository) { TransitOverlayState(repository) }
    val visibleNow by rememberUpdatedState(visible)
    val heightNow by rememberUpdatedState(viewHeightDp)
    LaunchedEffect(state, cameraPositionState) {
        data class View(val center: LatLng, val zoom: Float, val height: Float, val visible: Boolean)
        snapshotFlow {
            val position = cameraPositionState.position
            View(LatLng(position.target.latitude, position.target.longitude), position.zoom, heightNow, visibleNow)
        }
            .combine(repository.changes) { view, _ -> view }
            .conflate()
            .collect { state.update(it.center, it.zoom, it.height, it.visible) }
    }
    return state
}

/**
 * The transit network, drawn the way the iOS app draws it: New York's subway lines with their
 * roundels, stations and bus stops from the bundled MTA data; everywhere else the lines,
 * stations and bus stops held in Supabase. Lines sit under everything else on the map.
 *
 * @param darkMap whether the map underneath is the dark style. Near-black line colours are
 *   lifted on it so they can be seen, and names are white with a dark edge instead of the reverse.
 */
@Composable
@GoogleMapComposable
fun TransitOverlay(state: TransitOverlayState, darkMap: Boolean = isSystemInDarkTheme()) {
    val scene = state.scene
    if (scene.isEmpty) return
    val density = LocalDensity.current.density
    val icons = remember(density) { IconCache(density) }
    val width = scene.lineWidthDp * density
    TransitLines(scene.subwayLines, width, darkMap)
    TransitLines(scene.regionalLines, width, darkMap)
    TransitDots(scene.bullets, icons, darkMap, zIndex = 0.3f)
    TransitDots(scene.busStops, icons, darkMap, zIndex = 0.4f)
    TransitDots(scene.stations, icons, darkMap, zIndex = 0.5f)
}

@Composable
@GoogleMapComposable
private fun TransitLines(lines: List<TransitPolyline>, widthPx: Float, darkMap: Boolean) {
    lines.forEach { line ->
        key(line.key) {
            // The points are converted once per line, not on every pass.
            val points = remember(line.points) { line.points.map { GLatLng(it.latitude, it.longitude) } }
            val color = remember(line.color, darkMap) { Color(TransitColors.legible(line.color, darkMap)) }
            Polyline(
                points = points,
                color = color,
                width = widthPx,
                zIndex = 0.2f,
                jointType = JointType.ROUND,
                startCap = remember { RoundCap() },
                endCap = remember { RoundCap() },
            )
        }
    }
}

@Composable
@GoogleMapComposable
private fun TransitDots(dots: List<TransitDot>, icons: IconCache, darkMap: Boolean, zIndex: Float) {
    dots.forEach { dot ->
        key(dot.key) {
            val markerState = remember { MarkerState(GLatLng(dot.position.latitude, dot.position.longitude)) }
            val icon = icons.get(dot, darkMap)
            val isBullets = dot.kind == TransitDotKind.BULLETS
            Marker(
                state = markerState,
                icon = icon.descriptor,
                anchor = Offset(icon.anchorX, 0.5f),
                // The name is on the map only at the closer zooms; a tap gives it at any.
                title = dot.description.takeIf { !isBullets && it.isNotBlank() },
                zIndex = zIndex,
                // Show the name without the camera jumping to the stop, which is what a marker does by default.
                onClick = { marker ->
                    if (!isBullets) marker.showInfoWindow()
                    true
                },
            )
        }
    }
}

/** Marker pictures by what they show. A station's picture is made once however often it comes and goes. */
private class IconCache(private val density: Float) {
    class Icon(val descriptor: BitmapDescriptor, val anchorX: Float)

    private val cache = object : android.util.LruCache<TransitMarkerIcons.Look, Icon>(400) {}

    fun get(dot: TransitDot, darkMap: Boolean): Icon {
        val look = TransitMarkerIcons.look(dot, darkMap)
        cache.get(look)?.let { return it }
        val rendered = TransitMarkerIcons.render(look, density)
        return Icon(BitmapDescriptorFactory.fromBitmap(rendered.bitmap), rendered.anchorX).also { cache.put(look, it) }
    }
}
