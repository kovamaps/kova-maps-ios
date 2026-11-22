// Hosted in MapScreen: on only while the Transit map is on and no route, navigation, place card
// or category is up. Kova Tower's `transit` switch is connected in AppGraph.
//
// Camera distance: every threshold is iOS's, in metres from the camera to the middle of the map.
// Google's zoom is converted with `TransitNetwork.cameraDistance`, using the map's height in dp.
//
// Z-order. Lines are at 0.05, under our own indoor floor plans (0.08 and up), so a plan covers
// the lines crossing its building. Markers are drawn above every line and shape whatever their
// number, so the dots only order among markers: roundels 0.3, bus stops 0.4, stations 0.5, all
// under the indoor plan's own markers (0.6, 0.7) and every pin (1 and up).

package com.kovamaps.android.ui.map

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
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
import com.kovamaps.android.data.transit.TransitNetwork
import com.kovamaps.android.data.transit.TransitPlanner
import com.kovamaps.android.data.transit.TransitPolyline
import com.kovamaps.android.data.transit.TransitRepository
import com.kovamaps.android.data.transit.TransitScene
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.withContext
import com.google.android.gms.maps.model.LatLng as GLatLng

/** One look at the map: where the camera is, how tall the map is, and whether transit should show. */
data class TransitView(
    val center: LatLng,
    /** Google's zoom. */
    val zoom: Float,
    /** The visible map's height in dp; the thresholds are measured against it. */
    val viewHeightDp: Float,
    /** `TransitOverlayVisibility.drawsSystemwideTransit`. */
    val visible: Boolean,
    /** The camera is at rest. While it moves, scenes are drawn from what is loaded and little is asked for. */
    val settled: Boolean = true,
)

/**
 * What the Transit map is drawing. The scene is replaced only when something in it changed, and
 * the lists inside it that did not change are the same objects as before, so a pan that brings
 * no stop in or out recomposes nothing.
 *
 * @param compute where a scene is worked out: off the main thread, since the first look at New
 *   York's bus stops sorts through a few hundred.
 */
@Stable
class TransitOverlayState(
    private val repository: TransitRepository,
    private val compute: CoroutineDispatcher = Dispatchers.Default,
) {
    var scene: TransitScene by mutableStateOf(TransitScene.EMPTY)
        private set

    /**
     * Feed it one view. The zoom is turned into the camera distance iOS measures in, for a map
     * [TransitView.viewHeightDp] tall. Not visible empties the map and cancels the requests.
     */
    suspend fun update(view: TransitView) {
        val previous = scene
        val distance = TransitNetwork.cameraDistance(view.zoom.toDouble(), view.center.latitude, view.viewHeightDp.toDouble())
        val next = withContext(compute) {
            TransitPlanner.reuse(previous, repository.scene(view.center, distance, view.visible, view.settled))
        }
        if (next !== previous) scene = next
    }

    /**
     * Keeps the scene in step with [views] until cancelled: every new view, and every time
     * something finishes loading or the remote switch may have changed with the map standing
     * still. Views that arrive while one is being worked out are skipped. When it ends (the
     * screen is disposed), whatever was loading for this map is cancelled.
     */
    suspend fun follow(views: Flow<TransitView>) {
        try {
            views.combine(repository.changes) { view, _ -> view }
                .conflate()
                .collect { update(it) }
        } finally {
            repository.release()
        }
    }
}

/**
 * The state for [TransitOverlay], kept in step with the camera. Follows the map as it moves
 * and fills in when a file or a reply finishes loading with the map standing still.
 *
 * @param viewHeightDp the height of the visible map in dp. Every zoom threshold is a camera
 *   distance, and the distance for a zoom depends on how tall the map is, so a host whose map
 *   does not fill the screen (a split view, a map above a fixed panel) must pass the map's own
 *   height. The default, the screen's height, is right only for a full-screen map.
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
        state.follow(
            snapshotFlow {
                val position = cameraPositionState.position
                TransitView(
                    LatLng(position.target.latitude, position.target.longitude), position.zoom, heightNow, visibleNow,
                    settled = !cameraPositionState.isMoving,
                )
            },
        )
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
    // Marker text follows the system font size, up to TransitMarkerIcons.MAX_TEXT_SCALE.
    val textScale = TransitMarkerIcons.textScale(LocalConfiguration.current.fontScale)
    val icons = remember(density, textScale) { IconCache(density, textScale) }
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
            val color = remember(line.color, darkMap) { Color(TransitColors.legible(line.color, darkMap)) }
            // One polyline per stretch: a gap in the path stays a gap on the map.
            line.runs.forEachIndexed { index, run ->
                key(index) {
                    // The points are converted once per stretch, not on every pass.
                    val points = remember(run) { run.map { GLatLng(it.latitude, it.longitude) } }
                    Polyline(
                        points = points,
                        color = color,
                        width = widthPx,
                        zIndex = LINE_Z_INDEX,
                        jointType = JointType.ROUND,
                        startCap = remember { RoundCap() },
                        endCap = remember { RoundCap() },
                    )
                }
            }
        }
    }
}

@Composable
@GoogleMapComposable
private fun TransitDots(dots: List<TransitDot>, icons: IconCache, darkMap: Boolean, zIndex: Float) {
    dots.forEach { dot ->
        key(dot.key) {
            val position = remember(dot.position) { GLatLng(dot.position.latitude, dot.position.longitude) }
            val markerState = remember { MarkerState(position) }
            // The same stop can come back from a refresh somewhere else: the marker follows it.
            if (markerState.position != position) SideEffect { markerState.position = position }
            val icon = icons.get(dot, darkMap)
            Marker(
                state = markerState,
                icon = icon.descriptor,
                anchor = Offset(icon.anchorX, 0.5f),
                // The name is on the map only at the closer zooms; a tap gives it at any. Roundels
                // too: their title names the lines, for TalkBack and for a tap.
                title = dot.description.takeIf { it.isNotBlank() },
                zIndex = zIndex,
                // Show the name without the camera jumping to the stop, which is what a marker does by default.
                onClick = { marker ->
                    marker.showInfoWindow()
                    true
                },
            )
        }
    }
}

/** Under our own indoor floor plans, which start at 0.08. */
private const val LINE_Z_INDEX = 0.05f

/** Marker pictures by what they show. A station's picture is made once however often it comes and goes. */
private class IconCache(private val density: Float, private val textScale: Float) {
    class Icon(val descriptor: BitmapDescriptor, val anchorX: Float)

    private val cache = object : android.util.LruCache<TransitMarkerIcons.Look, Icon>(400) {}

    fun get(dot: TransitDot, darkMap: Boolean): Icon {
        val look = TransitMarkerIcons.look(dot, darkMap)
        cache.get(look)?.let { return it }
        val rendered = TransitMarkerIcons.render(look, density, textScale)
        return Icon(BitmapDescriptorFactory.fromBitmap(rendered.bitmap), rendered.anchorX).also { cache.put(look, it) }
    }
}
