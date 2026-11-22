package com.kovamaps.android.data.navigation

import com.kovamaps.android.data.model.LatLng

/** How a running trip's remaining stops are written down, so a trip resumed after the app is killed still visits them. */
object SavedTrip {
    fun encodeStops(stops: List<LatLng>): String = stops.joinToString(";") { "${it.latitude},${it.longitude}" }

    /** Unreadable entries are dropped rather than guessed at. */
    fun decodeStops(text: String?): List<LatLng> = text.orEmpty().split(";").mapNotNull { pair ->
        val parts = pair.split(",")
        val lat = parts.getOrNull(0)?.toDoubleOrNull() ?: return@mapNotNull null
        val lng = parts.getOrNull(1)?.toDoubleOrNull() ?: return@mapNotNull null
        if (parts.size != 2 || lat !in -90.0..90.0 || lng !in -180.0..180.0) null else LatLng(lat, lng)
    }
}
