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
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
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
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val _venues = MutableStateFlow(KnownVenue.bundled)
    val venues: StateFlow<List<KnownVenue>> = _venues.asStateFlow()

    private val mutex = Mutex()
    private var loadedStored = false
    private var refreshed = false
    private var lastFailure: Long? = null

    /**
     * Loads the stored copy (no network, so also with the switch off), then fetches the table
     * once per launch. Safe to call repeatedly: a launch that started switched off, or whose
     * fetch failed, fetches on a later call, at most once a minute after a failure.
     */
    suspend fun refreshIfNeeded() = mutex.withLock {
        if (!loadedStored) {
            loadedStored = true
            val stored = withContext(Dispatchers.IO) { runCatching { storeFile?.takeIf { it.exists() }?.readText() }.getOrNull() }
            stored?.let { parseRows(it) }?.let { _venues.value = merge(KnownVenue.bundled, it) }
        }
        val fetch = fetch ?: return@withLock
        if (refreshed) return@withLock
        lastFailure?.let { if (now() - it < RETRY_AFTER_MS) return@withLock }
        // Switched off remotely: not counted as this launch's fetch, so switching back on works.
        // Asked last, immediately before the request.
        if (!allowed()) return@withLock
        try {
            val text = fetch()
            val remote = parseRows(text) ?: throw IllegalStateException("unreadable rows")
            refreshed = true
            lastFailure = null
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
            throw e
        } catch (e: Exception) {
            lastFailure = now()
            Log.w(TAG, "Venue list fetch failed: ${com.kovamaps.android.data.net.SafeErrors.scrub(e.message.orEmpty())}")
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

        const val RETRY_AFTER_MS = 60_000L

        /**
         * The table's rows as venues, read one row at a time: a row that will not decode (a
         * null `kind`, a missing `radius_m`) or has impossible values is skipped and the rest
         * are kept. Null when the text isn't the table: not a list, or a list in which no row
         * at all can be read (so a changed table never wipes the stored copy).
         */
        fun parseRows(text: String): List<KnownVenue>? {
            val array = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonArray ?: return null
            var readable = 0
            val venues = array.mapNotNull { element ->
                val row = runCatching { json.decodeFromJsonElement(Row.serializer(), element) }.getOrNull() ?: return@mapNotNull null
                readable += 1
                row.venue
            }
            return if (array.isNotEmpty() && readable == 0) null else venues
        }

        /** Remote rows win over bundled ones with the same short name; the rest of the bundle stays. */
        fun merge(bundled: List<KnownVenue>, remote: List<KnownVenue>): List<KnownVenue> {
            val byShortName = LinkedHashMap<String, KnownVenue>()
            for (venue in bundled) byShortName.putIfAbsent(venue.shortName, venue)
            for (venue in remote) byShortName[venue.shortName] = venue
            return byShortName.values.toList()
        }
    }
}
