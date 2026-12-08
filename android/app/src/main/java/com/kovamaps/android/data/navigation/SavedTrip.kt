package com.kovamaps.android.data.navigation

import android.content.Context
import android.content.SharedPreferences
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.secure.SealedValues
import com.kovamaps.android.data.secure.SecretBox
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** How a running trip's remaining stops are written down, so a trip resumed after the app is killed still visits them. */
object SavedTrip {
    /** The preferences file the running trip is written to. */
    const val PREFS = "active_trip"
    /** A trip left this long ago is not picked up again. */
    const val RESUME_WITHIN_MS = 3 * 3_600_000L

    /** A saved trip read in one go: its destination and its stops belong together and are never read at different times. */
    @Serializable
    data class Snapshot(
        val name: String,
        val address: String?,
        val destination: LatLng,
        val mode: String?,
        val stops: List<LatLng>,
        val owner: String?,
        val savedAt: Long,
    )

    /** Key holding whose trip it is ([ownerKey]); a trip saved without it is not resumed. */
    const val OWNER = "owner"

    /** How an owner is written: the account id, or "guest" for signed out. */
    fun ownerKey(accountId: String?): String = accountId?.let { "account:$it" } ?: "guest"

    /** Whether a trip saved at [savedAt] is still worth resuming at [now]. A stamp from the future is not trusted. */
    fun isResumable(savedAt: Long, now: Long) = savedAt != 0L && now - savedAt in 0..RESUME_WITHIN_MS

    /** Clears both the current record and any older plaintext fields. */
    fun clear(context: Context, durable: Boolean = false) = synchronized(this) {
        val edit = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().clear()
        if (durable) check(edit.commit()) { "Could not clear the saved trip" } else edit.apply()
    }

    /** One ciphertext holds the destination, owner, timestamp and stops together. */
    internal class Storage(
        private val prefs: SharedPreferences,
        box: SecretBox,
        private val deleteFile: () -> Unit = {},
    ) {
        private val sealed = SealedValues(box)

        /**
         * The saved trip, or null. A record that cannot be read, or a plaintext one that cannot be
         * sealed, is removed (plaintext included) and the failure rethrown, so the caller can say
         * the trip will not resume; it is never left on disk to be tried again.
         */
        fun snapshot(now: Long): Snapshot? = synchronized(SavedTrip) {
            try {
                read(now)
            } catch (e: Exception) {
                discard()
                throw e
            }
        }

        fun save(trip: Snapshot): Boolean = synchronized(SavedTrip) {
            keepOnlyOnSuccess { write(trip) }
        }

        /**
         * Rewrites the saved trip's stops. False when they could not be written, the record
         * then being removed, and also when there is no record to update (never saved, expired
         * or removed earlier): either way the trip will not resume, and the caller says so.
         */
        fun saveStops(stops: List<LatLng>, now: Long): Boolean = synchronized(SavedTrip) {
            var found = false
            keepOnlyOnSuccess {
                val trip = read(now) ?: return@keepOnlyOnSuccess
                found = true
                write(trip.copy(stops = stops))
            } && found
        }

        private inline fun keepOnlyOnSuccess(writeRecord: () -> Unit): Boolean = try {
            writeRecord()
            true
        } catch (_: Exception) {
            // The record can no longer be trusted to resume the correct trip and stops.
            discard()
            false
        }

        /** Removes every field, the sealed record and any plaintext alike; the file itself if that fails. */
        private fun discard() {
            if (!prefs.edit().clear().commit()) deleteFile()
        }

        private fun read(now: Long): Snapshot? {
            prefs.getString(RECORD, null)?.let { value ->
                val trip = Json.decodeFromString<Snapshot>(sealed.open(value, LABEL))
                if (isResumable(trip.savedAt, now)) return trip
                prefs.edit().clear().apply()
                return null
            }
            val savedAt = prefs.getLong("at", 0L)
            val name = prefs.getString("name", null)
            if (!isResumable(savedAt, now) || name == null) {
                if (prefs.all.isNotEmpty()) prefs.edit().clear().apply()
                return null
            }
            val destination = LatLng(prefs.getFloat("lat", 0f).toDouble(), prefs.getFloat("lng", 0f).toDouble())
            val trip = Snapshot(name, prefs.getString("address", null), destination, prefs.getString("mode", null),
                decodeStops(prefs.getString("stops", null)), prefs.getString(OWNER, null), savedAt)
            // Remove the plaintext and install its ciphertext in one commit.
            write(trip)
            return trip
        }

        private fun write(trip: Snapshot) {
            val value = sealed.seal(Json.encodeToString(Snapshot.serializer(), trip), LABEL)
            check(prefs.edit().clear().putString(RECORD, value).commit()) { "Could not save the trip" }
        }

        private companion object {
            const val RECORD = "sealed_trip"
            const val LABEL = "kova/active_trip"
        }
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
