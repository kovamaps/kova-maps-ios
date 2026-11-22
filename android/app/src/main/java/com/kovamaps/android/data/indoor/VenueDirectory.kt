package com.kovamaps.android.data.indoor

import android.util.Log
import com.kovamaps.android.data.model.LatLng
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import java.io.File

/**
 * The venues the app maps inside: the bundled list plus the `venues` table in Supabase.
 *
 * The bundled list is what ships; the table is what grows. The last downloaded copy is used
 * first, then the table is fetched once per launch (plain REST with the public anon key, so
 * it works signed out) and merged over the bundled entries by short name. Port of
 * `VenueDirectory.swift`.
 *
 * @param storeFile where the last downloaded rows are kept (`venues.json` in the cache folder).
 * @param fetch returns the table's rows as JSON text, or throws. Null when Supabase isn't set up.
 * @param allowed when it returns false no rows are fetched; venues already known stay.
 */
class VenueDirectory(
    private val storeFile: File?,
    private val fetch: (suspend () -> String)?,
    private val allowed: () -> Boolean = { true },
) {
    private val _venues = MutableStateFlow(KnownVenue.bundled)
    val venues: StateFlow<List<KnownVenue>> = _venues.asStateFlow()

    private val mutex = Mutex()
    private var loadedStored = false
    private var refreshed = false

    /** Loads the stored copy, then fetches the table once per launch. Safe to call repeatedly. */
    suspend fun refreshIfNeeded() = mutex.withLock {
        if (!loadedStored) {
            loadedStored = true
            val stored = withContext(Dispatchers.IO) { runCatching { storeFile?.takeIf { it.exists() }?.readText() }.getOrNull() }
            stored?.let { parseRows(it) }?.let { _venues.value = merge(KnownVenue.bundled, it) }
        }
        val fetch = fetch ?: return@withLock
        // Switched off remotely: not counted as this launch's fetch, so switching back on works.
        if (refreshed || !allowed()) return@withLock
        refreshed = true
        try {
            val text = fetch()
            val remote = parseRows(text) ?: run { Log.w(TAG, "Venue list: unreadable rows"); return@withLock }
            _venues.value = merge(KnownVenue.bundled, remote)
            withContext(Dispatchers.IO) {
                runCatching {
                    val file = storeFile ?: return@runCatching
                    file.parentFile?.mkdirs()
                    val temp = File(file.parentFile, file.name + ".tmp")
                    temp.writeText(text)
                    if (!temp.renameTo(file)) { file.writeText(text); temp.delete() }
                }
            }
            Log.i(TAG, "Venue list: ${remote.size} from the table, ${_venues.value.size} in all")
        } catch (e: kotlinx.coroutines.CancellationException) {
            refreshed = false
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "Venue list fetch failed: ${e.message}")
        }
    }

    @Serializable
    private data class Row(
        val short_name: String,
        val name: String,
        val latitude: Double,
        val longitude: Double,
        val radius_m: Double,
        val kind: String,
        /** Where the floor plan comes from: "mapbox", "osm" or both. Missing in older copies. */
        val sources: List<String>? = null,
    ) {
        val venue: KnownVenue?
            get() {
                if (latitude !in -90.0..90.0 || longitude !in -180.0..180.0 || !(radius_m > 0)) return null
                return KnownVenue(
                    name = name, shortName = short_name, center = LatLng(latitude, longitude), radius = radius_m,
                    kind = KnownVenue.Kind.from(kind), hasBuiltInPlan = sources?.contains("mapbox"),
                )
            }
    }

    companion object {
        private const val TAG = "KovaIndoor"
        private val json = Json { ignoreUnknownKeys = true; explicitNulls = false }

        /** The columns are a contract (docs/INDOOR.md section 9). */
        const val QUERY = "/rest/v1/venues?select=short_name,name,latitude,longitude,radius_m,kind,sources&enabled=eq.true"

        fun url(projectUrl: String): String = projectUrl.trimEnd('/') + QUERY

        /** The table's rows as venues, dropping rows with impossible values. Null when the text isn't the table. */
        fun parseRows(text: String): List<KnownVenue>? =
            runCatching { json.decodeFromString(ListSerializer(Row.serializer()), text).mapNotNull { it.venue } }.getOrNull()

        /** Remote rows win over bundled ones with the same short name; the rest of the bundle stays. */
        fun merge(bundled: List<KnownVenue>, remote: List<KnownVenue>): List<KnownVenue> {
            val byShortName = LinkedHashMap<String, KnownVenue>()
            for (venue in bundled) byShortName.putIfAbsent(venue.shortName, venue)
            for (venue in remote) byShortName[venue.shortName] = venue
            return byShortName.values.toList()
        }
    }
}
