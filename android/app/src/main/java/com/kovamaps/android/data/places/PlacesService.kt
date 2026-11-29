package com.kovamaps.android.data.places

import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.net.HttpFetcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import java.util.concurrent.ConcurrentHashMap

class PlacesNotConfigured : Exception("Google Places is not configured (MAPS_API_KEY).")

/**
 * Google Places API (New) over REST. Mirrors `GooglePlacesService.swift`: autocomplete while
 * typing, Text Search for a query, Nearby Search for the discovery shelves, Details for the
 * place card. Field masks are kept tight because Google bills by field tier: lists and shelves
 * ask for the Pro fields only ([ListFields.PRO]); stars, prices and hours come from the place
 * card's own Details call.
 *
 * Searches are cached in memory and on disk ([cacheDir]`/search`) for [NEARBY_TTL] /
 * [TEXT_TTL], keyed by the query and a centre rounded to about a kilometre, so a cold start or
 * a return to the same area costs nothing.
 */
class PlacesService(
    private val http: HttpFetcher,
    private val apiKey: String,
    private val cacheDir: java.io.File? = null,
    private val photos: PlacePhotos? = null,
    private val now: () -> Long = System::currentTimeMillis,
) {
    val isConfigured: Boolean get() = apiKey.isNotBlank()

    /** Which fields a list call asks for, and so which SKU it is billed at. */
    enum class ListFields {
        /** Name, type, address, location, photos: Nearby/Text Search Pro. Every shelf and list. */
        PRO,
        /** Adds rating, rating count, price and opening hours: Enterprise. Only the assistant, which reasons over them. */
        ENTERPRISE,
    }

    private val json = Json {
        ignoreUnknownKeys = true
        explicitNulls = false
        encodeDefaults = true
        isLenient = true
        coerceInputValues = true
    }

    private val detailsCache = ConcurrentHashMap<String, Pair<Long, Place>>()
    private val searchCache = ConcurrentHashMap<String, Pair<Long, List<Place>>>()
    private val searchDir: java.io.File? get() = cacheDir?.let { java.io.File(it, "search") }
    /** One lock per search key: two screens asking for the same uncached search pay for it once. */
    private val searchLocks = HashMap<String, SearchLock>()
    private class SearchLock { val mutex = Mutex(); var users = 0 }

    private suspend fun postJson(url: String, body: String, headers: Map<String, String>): String =
        http.post(url, body, "application/json; charset=utf-8", headers)

    private fun headers(fieldMask: String) = mapOf(
        "X-Goog-Api-Key" to apiKey,
        "X-Goog-FieldMask" to fieldMask,
    )

    @Serializable
    data class Suggestion(
        val placeId: String,
        val primaryText: String,
        val secondaryText: String?,
        val types: List<String>,
        val distanceMeters: Int?,
    )

    suspend fun autocomplete(input: String, near: LatLng?, sessionToken: String?): List<Suggestion> {
        if (!isConfigured) throw PlacesNotConfigured()
        if (input.isBlank()) return emptyList()
        val body = buildJsonObject {
            put("input", input)
            near?.let {
                putJsonObject("locationBias") {
                    putJsonObject("circle") {
                        putJsonObject("center") { put("latitude", it.latitude); put("longitude", it.longitude) }
                        put("radius", 30_000.0)
                    }
                }
                putJsonObject("origin") { put("latitude", it.latitude); put("longitude", it.longitude) }
            }
            sessionToken?.let { put("sessionToken", it) }
        }
        val text = postJson(
            "https://places.googleapis.com/v1/places:autocomplete",
            body.toString(),
            mapOf("X-Goog-Api-Key" to apiKey),
        )
        val response = json.decodeFromString<AutocompleteResponse>(text)
        return response.suggestions.orEmpty().mapNotNull { s ->
            val p = s.placePrediction ?: return@mapNotNull null
            Suggestion(
                placeId = p.placeId,
                primaryText = p.structuredFormat?.mainText?.text ?: p.text?.text ?: return@mapNotNull null,
                secondaryText = p.structuredFormat?.secondaryText?.text,
                types = p.types.orEmpty(),
                distanceMeters = p.distanceMeters,
            )
        }
    }

    suspend fun searchText(
        query: String,
        near: LatLng?,
        radiusMeters: Double = 20_000.0,
        maxResults: Int = 12,
        fields: ListFields = ListFields.PRO,
    ): List<Place> {
        if (!isConfigured) throw PlacesNotConfigured()
        val key = "text|${query.lowercase().trim()}|${near?.rounded(gridDigits(radiusMeters))}|${radiusMeters.toInt()}|$maxResults|$fields"
        return search(key, TEXT_TTL) { fetchText(query, near, radiusMeters, maxResults, fields) }
    }

    private suspend fun fetchText(query: String, near: LatLng?, radiusMeters: Double, maxResults: Int, fields: ListFields): List<Place> {
        val body = buildJsonObject {
            put("textQuery", query)
            put("maxResultCount", maxResults.coerceIn(1, 20))
            near?.let {
                putJsonObject("locationBias") {
                    putJsonObject("circle") {
                        putJsonObject("center") { put("latitude", it.latitude); put("longitude", it.longitude) }
                        put("radius", radiusMeters.coerceIn(1.0, 50_000.0))
                    }
                }
            }
        }
        val text = postJson(
            "https://places.googleapis.com/v1/places:searchText",
            body.toString(),
            headers(fields.mask),
        )
        return json.decodeFromString<PlacesResponse>(text).places.orEmpty()
    }

    suspend fun searchNearby(
        includedTypes: List<String>,
        near: LatLng,
        radiusMeters: Double = 2_000.0,
        maxResults: Int = 10,
        primaryTypesOnly: Boolean = false,
        fields: ListFields = ListFields.PRO,
    ): List<Place> {
        if (!isConfigured) throw PlacesNotConfigured()
        val key = "nearby|${includedTypes.joinToString(",")}|${near.rounded(gridDigits(radiusMeters))}|${radiusMeters.toInt()}|$maxResults|$primaryTypesOnly|$fields"
        return search(key, NEARBY_TTL) { fetchNearby(includedTypes, near, radiusMeters, maxResults, primaryTypesOnly, fields) }
    }

    private suspend fun fetchNearby(
        includedTypes: List<String>,
        near: LatLng,
        radiusMeters: Double,
        maxResults: Int,
        primaryTypesOnly: Boolean,
        fields: ListFields,
    ): List<Place> {
        val body = buildJsonObject {
            put(if (primaryTypesOnly) "includedPrimaryTypes" else "includedTypes", buildJsonArray { includedTypes.forEach { add(kotlinx.serialization.json.JsonPrimitive(it)) } })
            put("maxResultCount", maxResults.coerceIn(1, 20))
            put("rankPreference", "POPULARITY")
            putJsonObject("locationRestriction") {
                putJsonObject("circle") {
                    putJsonObject("center") { put("latitude", near.latitude); put("longitude", near.longitude) }
                    put("radius", radiusMeters.coerceIn(1.0, 50_000.0))
                }
            }
        }
        val text = postJson(
            "https://places.googleapis.com/v1/places:searchNearby",
            body.toString(),
            headers(fields.mask),
        )
        return json.decodeFromString<PlacesResponse>(text).places.orEmpty()
    }

    /**
     * [sessionToken] is the autocomplete session the place was picked from: sending it ends the
     * session, so its autocomplete requests are not billed one by one.
     */
    suspend fun details(placeId: String, sessionToken: String? = null): Place {
        if (!isConfigured) throw PlacesNotConfigured()
        cached(detailsCache, placeId, SIX_HOURS)?.let { return it }
        val disk = cacheDir?.let { java.io.File(it, "place-" + placeId.replace(Regex("[^A-Za-z0-9_-]"), "_") + ".json") }
        // A fresh disk copy saves a billed call; a stale one is still better than nothing offline.
        // (A copy found here means no Details call, so an autocomplete session picked into it is
        // not closed and its few requests bill one by one: still cheaper than a Details call.)
        withContext(Dispatchers.IO) {
            disk?.takeIf { it.exists() && System.currentTimeMillis() - it.lastModified() < SIX_HOURS }
                ?.let { f -> runCatching { json.decodeFromString<Place>(f.readText()) }.getOrNull() }
        }?.let { detailsCache[placeId] = System.currentTimeMillis() to it; index(it); return it }
        val text = try {
            val session = sessionToken?.let { "?sessionToken=" + java.net.URLEncoder.encode(it, "UTF-8") }.orEmpty()
            http.get("https://places.googleapis.com/v1/places/$placeId$session", headers(DETAIL_FIELDS))
        } catch (e: java.io.IOException) {
            // Offline, a copy up to 30 days old beats nothing; older ones are never shown.
            withContext(Dispatchers.IO) {
                disk?.takeIf { it.exists() && System.currentTimeMillis() - it.lastModified() < THIRTY_DAYS }
                    ?.let { f -> runCatching { json.decodeFromString<Place>(f.readText()) }.getOrNull() }
            }?.let { return it }
            throw e
        }
        val place = json.decodeFromString<Place>(text)
        detailsCache[placeId] = System.currentTimeMillis() to place
        withContext(Dispatchers.IO) { disk?.let { runCatching { it.parentFile?.mkdirs(); it.writeText(text) } } }
        index(place)
        return place
    }

    /** A previously opened place matching a saved name and pin, read from disk. Works offline. */
    fun cachedMatch(name: String, near: LatLng): Place? {
        val dir = cacheDir ?: return null
        val id = runCatching { java.io.File(dir, matchKey(name, near)).readText() }.getOrNull() ?: return null
        val f = java.io.File(dir, "place-" + id.replace(Regex("[^A-Za-z0-9_-]"), "_") + ".json")
        // Never older than 30 days, like the offline copy in details().
        if (!f.exists() || System.currentTimeMillis() - f.lastModified() >= THIRTY_DAYS) return null
        return runCatching { json.decodeFromString<Place>(f.readText()) }.getOrNull()
    }

    private fun index(place: Place) {
        val c = place.coordinate ?: return
        val dir = cacheDir ?: return
        runCatching { dir.mkdirs(); java.io.File(dir, matchKey(place.name, c)).writeText(place.id) }
    }

    private fun matchKey(name: String, c: LatLng): String {
        val n = name.lowercase().filter { it.isLetterOrDigit() }.take(60)
        return "match-$n-${Math.round(c.latitude * 500)}-${Math.round(c.longitude * 500)}.txt"
    }

    /** Any one photo straight from Google, at 400 or 800 px. The Android key headers are added by the shared client. */
    fun photoUrl(photoName: String, maxWidthPx: Int = 800): String? {
        if (!isConfigured) return null
        return photos?.direct(photoName, maxWidthPx)
            ?: "https://places.googleapis.com/v1/$photoName/media?maxWidthPx=${PlacePhotos.bucket(maxWidthPx)}&key=$apiKey"
    }

    /**
     * A place's lead photo, the one a card, a row or a directory entry shows: from Kova's shared
     * photo cache, falling back to Google. Null when the place has no photo to show.
     */
    fun leadPhotoUrl(place: Place, maxWidthPx: Int): String? {
        val first = place.photos?.firstOrNull()?.name ?: return null
        return photos?.lead(place.id, first, maxWidthPx) ?: photoUrl(first, maxWidthPx)
    }

    /** One of [place]'s photos: its first through [leadPhotoUrl], any other straight from Google. */
    fun photoUrl(place: Place, photo: Place.Photo, maxWidthPx: Int): String? =
        if (photo.name == place.photos?.firstOrNull()?.name) leadPhotoUrl(place, maxWidthPx) else photoUrl(photo.name, maxWidthPx)

    /** A Google place's lead photo by id alone (venue directories). Only Kova's cache can answer it. */
    fun leadPhotoUrl(placeId: String, maxWidthPx: Int): String? = photos?.lead(placeId, null, maxWidthPx)

    // MARK: - Search cache

    private suspend fun search(key: String, ttl: Long, fetch: suspend () -> List<Place>): List<Place> {
        cachedSearch(key, ttl)?.let { return it }
        // Locks are counted out and in, and dropped by the last one out, so the map doesn't keep
        // one for every place ever searched and no caller can be left holding a dropped lock.
        val entry = synchronized(searchLocks) { searchLocks.getOrPut(key) { SearchLock() }.also { it.users++ } }
        return try {
            entry.mutex.withLock { cachedSearch(key, ttl) ?: fetch().also { storeSearch(key, it) } }
        } finally {
            synchronized(searchLocks) { if (--entry.users == 0) searchLocks.remove(key) }
        }
    }

    private suspend fun cachedSearch(key: String, ttl: Long): List<Place>? {
        cached(searchCache, key, ttl)?.let { return it }
        return withContext(Dispatchers.IO) { diskSearch(key, ttl) }
    }

    private fun diskSearch(key: String, ttl: Long): List<Place>? {
        cached(searchCache, key, ttl)?.let { return it }
        val file = searchFile(key) ?: return null
        if (!file.exists()) return null
        val stamp = file.lastModified()
        val age = now() - stamp
        // Expired: not deleted here, outside the search's lock, where it could be a fresh copy
        // another search just wrote. Pruning after each write clears old files.
        if (age !in 0..ttl) return null
        val places = runCatching { json.decodeFromString<List<Place>>(file.readText()) }.getOrNull() ?: return null
        // Replaced while it was read: what was read may be the old copy under the new date.
        if (file.lastModified() != stamp) return null
        // Never over a newer copy in memory (a search that finished meanwhile).
        searchCache.compute(key) { _, held -> if (held != null && held.first >= stamp) held else stamp to places }
        return places
    }

    private suspend fun storeSearch(key: String, places: List<Place>) {
        val at = now()
        searchCache[key] = at to places
        val file = searchFile(key) ?: return
        withContext(Dispatchers.IO) { writeSearch(file, places, at) }
    }

    /** Writes and pruning take turns, so pruning never deletes a copy written while it looked. */
    private val diskLock = Any()

    private fun writeSearch(file: java.io.File, places: List<Place>, at: Long) = synchronized(diskLock) {
        runCatching {
            file.parentFile?.mkdirs()
            // Its own temporary file, so two writers never truncate each other's copy.
            val tmp = java.io.File.createTempFile(file.nameWithoutExtension, ".tmp", file.parentFile)
            tmp.writeText(json.encodeToString(places))
            tmp.setLastModified(at)
            if (!tmp.renameTo(file)) { file.delete(); tmp.renameTo(file) }
            file.setLastModified(at)
            pruneSearchDir()
        }
    }

    /** Keeps the newest [MAX_SEARCH_FILES]; anything past the longest TTL is gone anyway. */
    private fun pruneSearchDir() {
        searchDir?.listFiles { f -> f.name.endsWith(".tmp") && f.lastModified() < now() - 3_600_000L }?.forEach { it.delete() }
        val files = searchDir?.listFiles { f -> f.name.endsWith(".json") } ?: return
        val stale = now() - NEARBY_TTL
        files.filter { it.lastModified() < stale }.forEach { it.delete() }
        val left = files.filter { it.exists() }
        if (left.size > MAX_SEARCH_FILES) left.sortedBy { it.lastModified() }.take(left.size - MAX_SEARCH_FILES).forEach { it.delete() }
    }

    /** About 1 km cells for area searches; about 110 m for a lookup around one pin. */
    private fun gridDigits(radiusMeters: Double): Int = if (radiusMeters < 1_000) 3 else 2

    private fun searchFile(key: String): java.io.File? {
        val dir = searchDir ?: return null
        val digest = java.security.MessageDigest.getInstance("SHA-256").digest(key.toByteArray())
        return java.io.File(dir, digest.joinToString("") { "%02x".format(it) }.take(40) + ".json")
    }

    private fun <T> cached(cache: ConcurrentHashMap<String, Pair<Long, T>>, key: String, ttl: Long): T? {
        val entry = cache[key] ?: return null
        if (now() - entry.first > ttl) {
            // Only this expired entry: a fresh one put there meanwhile stays.
            cache.remove(key, entry)
            return null
        }
        return entry.second
    }

    private fun LatLng.rounded(digits: Int): String {
        val f = Math.pow(10.0, digits.toDouble())
        return "${Math.round(latitude * f) / f},${Math.round(longitude * f) / f}"
    }

    @Serializable
    private data class AutocompleteResponse(val suggestions: List<SuggestionWrapper>? = null)

    @Serializable
    private data class SuggestionWrapper(val placePrediction: PlacePrediction? = null)

    @Serializable
    private data class PlacePrediction(
        val placeId: String,
        val text: Place.LocalizedText? = null,
        val structuredFormat: StructuredFormat? = null,
        val types: List<String>? = null,
        val distanceMeters: Int? = null,
    )

    @Serializable
    private data class StructuredFormat(val mainText: Place.LocalizedText? = null, val secondaryText: Place.LocalizedText? = null)

    @Serializable
    private data class PlacesResponse(val places: List<Place>? = null)

    @Suppress("unused")
    private fun JsonObject.noop() = Unit

    companion object {
        private const val SIX_HOURS = 6 * 3_600_000L
        private const val THIRTY_DAYS = 30L * 24 * 3_600_000L
        /** Free-text results: what people type changes, and a result list goes stale faster. */
        const val TEXT_TTL = 2 * 3_600_000L
        /** Shelves, categories and venue lists: the same few searches for an area; as long as a place card is kept. */
        const val NEARBY_TTL = 6 * 3_600_000L
        private const val MAX_SEARCH_FILES = 200

        /** Nearby/Text Search Pro: no rating, count, price or hours (each of those makes a call Enterprise). */
        val PRO_LIST_FIELDS = listOf(
            "places.id", "places.displayName", "places.primaryTypeDisplayName", "places.primaryType",
            "places.types", "places.photos", "places.formattedAddress", "places.shortFormattedAddress",
            "places.location",
        ).joinToString(",")

        /** Enterprise: the Pro fields plus the ones the assistant reasons over. */
        val ENTERPRISE_LIST_FIELDS = PRO_LIST_FIELDS + "," + listOf(
            "places.rating", "places.userRatingCount", "places.priceLevel",
            "places.currentOpeningHours.openNow", "places.currentOpeningHours.periods",
        ).joinToString(",")

        private val ListFields.mask: String
            get() = when (this) {
                ListFields.PRO -> PRO_LIST_FIELDS
                ListFields.ENTERPRISE -> ENTERPRISE_LIST_FIELDS
            }

        private val DETAIL_FIELDS = listOf(
            "id", "displayName", "primaryTypeDisplayName", "primaryType", "types", "formattedAddress",
            "shortFormattedAddress", "internationalPhoneNumber", "nationalPhoneNumber", "websiteUri",
            "rating", "userRatingCount", "businessStatus", "currentOpeningHours", "photos", "reviews",
            "editorialSummary", "location", "priceLevel", "googleMapsUri", "paymentOptions",
            "goodForChildren", "restroom", "outdoorSeating", "servesVegetarianFood", "takeout",
            "delivery", "dineIn",
        ).joinToString(",")

        /** Category shortcuts shown under the search bar, same set as the iOS sheet. */
        val categories: List<Category> = listOf(
            Category("Restaurants", listOf("restaurant"), "🍽️"),
            Category("Coffee", listOf("cafe", "coffee_shop"), "☕"),
            Category("Gas", listOf("gas_station"), "⛽"),
            Category("Groceries", listOf("grocery_store", "supermarket"), "🛒"),
            Category("Hotels", listOf("hotel", "lodging"), "🏨"),
            Category("Parking", listOf("parking"), "🅿️"),
            Category("EV Charging", listOf("electric_vehicle_charging_station"), "🔌"),
            Category("Pharmacies", listOf("pharmacy", "drugstore"), "💊"),
            Category("Bars", listOf("bar"), "🍸"),
            Category("Parks", listOf("park"), "🌳"),
        )
    }

    data class Category(val title: String, val types: List<String>, val emoji: String)
}
