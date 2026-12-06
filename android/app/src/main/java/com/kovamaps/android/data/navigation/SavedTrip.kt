package com.kovamaps.android.data.navigation

import com.kovamaps.android.data.model.LatLng

/** How a running trip's remaining stops are written down, so a trip resumed after the app is killed still visits them. */
object SavedTrip {
    /** The preferences file the running trip is written to. */
    const val PREFS = "active_trip"
    /** A trip left this long ago is not picked up again. */
    const val RESUME_WITHIN_MS = 3 * 3_600_000L

    /** A saved trip read in one go: its destination and its stops belong together and are never read at different times. */
    data class Snapshot(val name: String, val address: String?, val destination: LatLng, val mode: String?, val stops: List<LatLng>, val owner: String? = null)

    /** Key holding whose trip it is ([ownerKey]); a trip saved without it is not resumed. */
    const val OWNER = "owner"

    /** How an owner is written: the account id, or "guest" for signed out. */
    fun ownerKey(accountId: String?): String = accountId?.let { "account:$it" } ?: "guest"

    /** Whether a trip saved at [savedAt] is still worth resuming at [now]. A stamp from the future is not trusted. */
    fun isResumable(savedAt: Long, now: Long) = savedAt != 0L && now - savedAt in 0..RESUME_WITHIN_MS

    /** The saved trip as it stands right now, or null when there is none to resume. */
    fun snapshot(prefs: android.content.SharedPreferences, now: Long): Snapshot? {
        if (!isResumable(prefs.getLong("at", 0L), now)) return null
        val name = prefs.getString("name", null) ?: return null
        val destination = LatLng(prefs.getFloat("lat", 0f).toDouble(), prefs.getFloat("lng", 0f).toDouble())
        return Snapshot(name, prefs.getString("address", null), destination, prefs.getString("mode", null), decodeStops(prefs.getString("stops", null)), prefs.getString(OWNER, null))
    }

    fun encodeStops(stops: List<LatLng>): String = stops.joinToString(";") { "${it.latitude},${it.longitude}" }

    /** Unreadable entries are dropped rather than guessed at. */
    fun decodeStops(text: String?): List<LatLng> = text.orEmpty().split(";").mapNotNull { pair ->
        val parts = pair.split(",")
        val lat = parts.getOrNull(0)?.toDoubleOrNull() ?: return@mapNotNull null
        val lng = parts.getOrNull(1)?.toDoubleOrNull() ?: return@mapNotNull null
        if (parts.size != 2 || lat !in -90.0..90.0 || lng !in -180.0..180.0) null else LatLng(lat, lng)
    }
}
