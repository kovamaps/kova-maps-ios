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
