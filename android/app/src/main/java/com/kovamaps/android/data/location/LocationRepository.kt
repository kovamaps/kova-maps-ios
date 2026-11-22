package com.kovamaps.android.data.location

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.os.Looper
import androidx.core.content.ContextCompat
import com.google.android.gms.location.LocationCallback
import com.google.android.gms.location.LocationRequest
import com.google.android.gms.location.LocationResult
import com.google.android.gms.location.LocationServices
import com.google.android.gms.location.Priority
import com.kovamaps.android.data.model.LatLng
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.tasks.await

class LocationRepository(private val context: Context) {
    private val client = LocationServices.getFusedLocationProviderClient(context)

    val hasPermission: Boolean
        get() = ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED

    /**
     * The provider's cached fix: it can be minutes old and from somewhere else. Good for a first
     * blue dot or a search centre; a trip only takes it when it [isFresh].
     */
    @SuppressLint("MissingPermission")
    suspend fun lastKnown(): Location? {
        if (!hasPermission) return null
        return runCatching { client.lastLocation.await() }.getOrNull()
    }

    @SuppressLint("MissingPermission")
    suspend fun current(): Location? {
        if (!hasPermission) return null
        return runCatching {
            client.getCurrentLocation(Priority.PRIORITY_HIGH_ACCURACY, null).await()
        }.getOrNull() ?: lastKnown()
    }

    /**
     * Continuous fixes. [navigation] asks for the 1 Hz high-accuracy stream turn-by-turn needs;
     * otherwise a gentler cadence that keeps the blue dot honest without draining the battery.
     */
    @SuppressLint("MissingPermission")
    fun updates(navigation: Boolean): Flow<Location> = callbackFlow {
        if (!hasPermission) {
            close()
            return@callbackFlow
        }
        val request = LocationRequest.Builder(
            if (navigation) Priority.PRIORITY_HIGH_ACCURACY else Priority.PRIORITY_BALANCED_POWER_ACCURACY,
            if (navigation) 1_000L else 5_000L,
        ).setMinUpdateIntervalMillis(if (navigation) 500L else 2_000L)
            .setMinUpdateDistanceMeters(if (navigation) 0f else 5f)
            .build()
        val callback = object : LocationCallback() {
            override fun onLocationResult(result: LocationResult) {
                result.lastLocation?.let { trySend(it) }
            }
        }
        client.requestLocationUpdates(request, callback, Looper.getMainLooper())
        awaitClose { client.removeLocationUpdates(callback) }
    }
}

fun Location.toLatLng() = LatLng(latitude, longitude)

/** This fix as the camera warnings judge it: where, which way, how fast. */
fun Location.cameraFix() = com.kovamaps.android.data.cameras.SpeedCameraAlertEvaluator.Fix(
    coordinate = toLatLng(),
    courseDegrees = bearing.toDouble().takeIf { hasBearing() },
    speed = if (hasSpeed()) speed.toDouble() else -1.0,
    timeMs = time,
)

/**
 * When this fix was taken by the monotonic clock ([android.os.SystemClock.elapsedRealtime]), in
 * milliseconds, or null when it carries no such stamp.
 */
fun Location.elapsedMsOrNull(): Long? = elapsedRealtimeNanos.takeIf { it > 0 }?.let { it / 1_000_000 }

/**
 * How old this fix is, by the monotonic clock the fix was stamped with
 * ([Location.getElapsedRealtimeNanos]), so a device clock set wrong cannot make every fix look
 * stale. Falls back to the fix's wall-clock time only when it carries no elapsed-realtime stamp.
 */
fun Location.ageMs(
    nowElapsedNanos: Long = android.os.SystemClock.elapsedRealtimeNanos(),
    nowWallMs: Long = System.currentTimeMillis(),
): Long = if (elapsedRealtimeNanos > 0) (nowElapsedNanos - elapsedRealtimeNanos) / 1_000_000 else nowWallMs - time

/** Whether this fix is about where the device is now: under ten seconds old, and not stamped well into the future. */
fun Location.isFresh(
    nowElapsedNanos: Long = android.os.SystemClock.elapsedRealtimeNanos(),
    nowWallMs: Long = System.currentTimeMillis(),
): Boolean = ageMs(nowElapsedNanos, nowWallMs).let { it < 10_000 && it > -5_000 }
