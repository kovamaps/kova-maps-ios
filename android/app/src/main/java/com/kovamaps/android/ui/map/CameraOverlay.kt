package com.kovamaps.android.ui.map

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Videocam
import androidx.compose.material.icons.filled.VideocamOff
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.painter.Painter
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.dp
import coil.compose.AsyncImage
import coil.request.CachePolicy
import coil.request.ImageRequest
import com.google.android.gms.maps.model.BitmapDescriptor
import com.google.android.gms.maps.model.BitmapDescriptorFactory
import com.google.maps.android.compose.GoogleMapComposable
import com.google.maps.android.compose.Marker
import com.google.maps.android.compose.MarkerState
import com.kovamaps.android.data.cameras.SpeedCamera
import com.kovamaps.android.data.cameras.SpeedCameraService
import com.kovamaps.android.data.cameras.TrafficSignal
import kotlinx.coroutines.delay
import com.google.android.gms.maps.model.LatLng as GLatLng

/**
 * The cameras near a drive and the lights and stop signs along it. Only while driving a route,
 * so the map at rest stays as clean as it was.
 */
@Composable
@GoogleMapComposable
fun CameraOverlay(cameras: List<SpeedCamera>, signals: List<TrafficSignal>, usesMiles: Boolean, onOpenLive: (SpeedCamera) -> Unit) {
    val density = LocalDensity.current.density
    val icons = remember(density) { CameraIconCache(density) }
    signals.forEach { signal ->
        key("signal", signal.id) {
            val position = GLatLng(signal.coordinate.latitude, signal.coordinate.longitude)
            val state = remember { MarkerState(position) }
            if (state.position != position) SideEffect { state.position = position }
            val icon = icons.signal(signal.kind)
            Marker(
                state = state, icon = icon.descriptor, anchor = Offset(icon.anchorX, icon.anchorY), zIndex = 1.5f,
                title = if (signal.kind == TrafficSignal.Kind.STOP) "Stop sign" else "Traffic light",
                // Named on a tap, without the map jumping to it.
                onClick = { it.showInfoWindow(); true },
            )
        }
    }
    cameras.forEach { camera ->
        key("camera", camera.id) {
            val position = GLatLng(camera.coordinate.latitude, camera.coordinate.longitude)
            val state = remember { MarkerState(position) }
            if (state.position != position) SideEffect { state.position = position }
            val icon = icons.camera(camera, usesMiles)
            Marker(
                state = state, icon = icon.descriptor, anchor = Offset(icon.anchorX, icon.anchorY), zIndex = 2.5f,
                title = camera.description(usesMiles),
                // A traffic camera opens its live picture; the rest say what they are.
                onClick = { if (camera.liveImageUrl != null) onOpenLive(camera) else it.showInfoWindow(); true },
            )
        }
    }
}

/** Marker pictures by what they show: a city of cameras is a handful of bitmaps. */
private class CameraIconCache(private val density: Float) {
    class Icon(val descriptor: BitmapDescriptor, val anchorX: Float, val anchorY: Float)

    private val cameras = HashMap<CameraMarkerIcons.Look, Icon>()
    private val signals = HashMap<TrafficSignal.Kind, Icon>()

    private fun icon(rendered: CameraMarkerIcons.Rendered) = Icon(BitmapDescriptorFactory.fromBitmap(rendered.bitmap), rendered.anchorX, rendered.anchorY)

    fun camera(camera: SpeedCamera, usesMiles: Boolean): Icon =
        CameraMarkerIcons.Look(camera.type, camera.limitNumber(usesMiles)).let { look -> cameras.getOrPut(look) { icon(CameraMarkerIcons.render(look, density)) } }

    fun signal(kind: TrafficSignal.Kind): Icon = signals.getOrPut(kind) { icon(CameraMarkerIcons.signal(kind, density)) }
}

/**
 * A traffic camera's live picture. NYC DOT replaces each still every few seconds, so the sheet
 * asks for it again on the same beat while it is open.
 */
@Composable
fun TrafficCameraSheet(camera: SpeedCamera, onDone: () -> Unit) {
    val base = camera.liveImageUrl ?: return
    // A new stamp makes a new address, so no cache hands back the old frame.
    var stamp by remember(camera.id) { mutableLongStateOf(System.currentTimeMillis() / 1000) }
    // The last good frame stays up through a dropped refresh.
    var lastFrame by remember(camera.id) { mutableStateOf<Painter?>(null) }
    var failed by remember(camera.id) { mutableStateOf(false) }
    LaunchedEffect(camera.id) {
        while (true) {
            delay(LIVE_REFRESH_MS)
            stamp = System.currentTimeMillis() / 1000
        }
    }
    Column(Modifier.navigationBarsPadding().padding(horizontal = 20.dp).padding(bottom = 16.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Default.Videocam, null)
            Spacer(Modifier.width(8.dp))
            Text(camera.type.title, style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f))
            TextButton(onClick = onDone) { Text("Done") }
        }
        camera.name?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant) }
        Spacer(Modifier.height(12.dp))
        Box(
            Modifier.fillMaxWidth().aspectRatio(4f / 3f).clip(RoundedCornerShape(14.dp)).background(MaterialTheme.colorScheme.surfaceVariant),
            contentAlignment = Alignment.Center,
        ) {
            AsyncImage(
                model = ImageRequest.Builder(LocalContext.current)
                    .data(SpeedCameraService.liveFrameUrl(base, stamp))
                    .memoryCachePolicy(CachePolicy.DISABLED).diskCachePolicy(CachePolicy.DISABLED)
                    .build(),
                contentDescription = "Live picture from ${camera.name ?: "the traffic camera"}",
                placeholder = lastFrame,
                error = lastFrame,
                onSuccess = { lastFrame = it.painter; failed = false },
                onError = { failed = true },
                contentScale = ContentScale.Fit,
                modifier = Modifier.fillMaxSize(),
            )
            if (lastFrame == null) {
                if (failed) Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Default.VideocamOff, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    Spacer(Modifier.width(8.dp))
                    Text("Picture unavailable", color = MaterialTheme.colorScheme.onSurfaceVariant)
                } else CircularProgressIndicator()
            }
        }
        Spacer(Modifier.height(10.dp))
        Text("Live from NYC DOT · updates every few seconds", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

/** How often the live still is asked for again. */
const val LIVE_REFRESH_MS = 4_000L
