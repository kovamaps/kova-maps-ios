package com.kovamaps.android.data.places

import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.net.GoogleProxy
import com.kovamaps.android.data.net.Http
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.concurrent.ConcurrentHashMap

class PlacesNotConfigured : Exception("Google Places is not configured (SUPABASE_URL / SUPABASE_ANON_KEY).")

/**
 * Google Places API (New), through Kova's Google proxy ([GoogleProxy]; no key in the app).
 * Mirrors `GooglePlacesService.swift`: autocomplete while typing, Text Search for a query,
 * Nearby Search for the discovery shelves, Details for the place card. Field masks are kept
 * tight because Google bills by field tier, and every field is on the proxy's allowlist.
 */
class PlacesService(private val http: Http, private val proxy: GoogleProxy, private val cacheDir: java.io.File? = null) {
    val isConfigured: Boolean get() = proxy.isConfigured

    private val detailsCache = ConcurrentHashMap<String, Pair<Long, Place>>()
    private val searchCache = ConcurrentHashMap<String, Pair<Long, List<Place>>>()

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
            put("input", input.trim().take(200))
            near?.let {
                putJsonObject("locationBias") {
                    putJsonObject("circle") {
                        putJsonObject("center") { put("latitude", it.latitude); put("longitude", it.longitude) }
                        put("radius", 30_000.0)
                    }
                }
                putJsonObject("origin") { put("latitude", it.latitude); put("longitude", it.longitude) }
            }
            sessionToken?.takeIf { SESSION_TOKEN.matches(it) }?.let { put("sessionToken", it) }
            GoogleProxy.languageCode()?.let { put("languageCode", it) }
        }
        val text = proxy.post("places/autocomplete", body)
        val response = http.json.decodeFromString<AutocompleteResponse>(text)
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

    suspend fun searchText(query: String, near: LatLng?, radiusMeters: Double = 20_000.0, maxResults: Int = 12): List<Place> {
        if (!isConfigured) throw PlacesNotConfigured()
        val key = "text|${query.lowercase().trim()}|${near?.rounded(2)}|$maxResults"
        cached(searchCache, key, IN_USE_MILLIS)?.let { return it }
        val body = buildJsonObject {
            put("textQuery", query.trim().take(300))
            put("fieldMask", LIST_FIELDS)
            put("maxResultCount", maxResults.coerceIn(1, 20))
            GoogleProxy.languageCode()?.let { put("languageCode", it) }
            near?.let {
                putJsonObject("locationBias") {
                    putJsonObject("circle") {
                        putJsonObject("center") { put("latitude", it.latitude); put("longitude", it.longitude) }
                        put("radius", radiusMeters.coerceIn(1.0, 50_000.0))
                    }
                }
            }
        }
        val text = proxy.post("places/textsearch", body)
        val places = http.json.decodeFromString<PlacesResponse>(text).places.orEmpty()
        hold(searchCache, key, places)
        return places
    }

    suspend fun searchNearby(
        includedTypes: List<String>,
        near: LatLng,
        radiusMeters: Double = 2_000.0,
        maxResults: Int = 10,
        primaryTypesOnly: Boolean = false,
    ): List<Place> {
        if (!isConfigured) throw PlacesNotConfigured()
        val key = "nearby|${includedTypes.joinToString(",")}|${near.rounded(2)}|${radiusMeters.toInt()}|$maxResults|$primaryTypesOnly"
        cached(searchCache, key, IN_USE_MILLIS)?.let { return it }
        val body = buildJsonObject {
            put(if (primaryTypesOnly) "includedPrimaryTypes" else "includedTypes", buildJsonArray { includedTypes.take(10).forEach { add(kotlinx.serialization.json.JsonPrimitive(it)) } })
            put("fieldMask", LIST_FIELDS)
            put("maxResultCount", maxResults.coerceIn(1, 20))
            GoogleProxy.languageCode()?.let { put("languageCode", it) }
            put("rankPreference", "POPULARITY")
            putJsonObject("locationRestriction") {
                putJsonObject("circle") {
                    putJsonObject("center") { put("latitude", near.latitude); put("longitude", near.longitude) }
                    put("radius", radiusMeters.coerceIn(1.0, 50_000.0))
                }
            }
        }
        val text = proxy.post("places/nearbysearch", body)
        val places = http.json.decodeFromString<PlacesResponse>(text).places.orEmpty()
        hold(searchCache, key, places)
        return places
    }

    /**
     * The place card's full record. Kept in memory for minutes only ([IN_USE_MILLIS]): Google's terms let an
     * app keep place ids indefinitely and coordinates for 30 days, and nothing else, so the full
     * record (name, hours, reviews, phone...) never goes to disk. What does go to disk is the
     * small index [cachedPlaceId] reads: a hash of a saved name and pin, pointing at a place id.
     * [sessionToken] closes the autocomplete session that led here, so Google bills the pair
     * as one lookup.
     */
    suspend fun details(placeId: String, sessionToken: String? = null): Place {
        if (!isConfigured) throw PlacesNotConfigured()
        cached(detailsCache, placeId, IN_USE_MILLIS)?.let { return it }
        val text = proxy.post("places/details", buildJsonObject {
            put("placeId", placeId)
            put("fieldMask", DETAIL_FIELDS)
            GoogleProxy.languageCode()?.let { put("languageCode", it) }
            sessionToken?.takeIf { SESSION_TOKEN.matches(it) }?.let { put("sessionToken", it) }
        })
        val place = http.json.decodeFromString<Place>(text)
        hold(detailsCache, placeId, place)
        index(place)
        return place
    }

    /** The place id last matched to a saved name and pin, from disk; works offline. */
    suspend fun cachedPlaceId(name: String, near: LatLng): String? {
        val dir = cacheDir ?: return null
        return withContext(Dispatchers.IO) {
            purgeOnce(dir)
            runCatching { java.io.File(dir, matchKey(name, near)).readText().trim() }.getOrNull()?.takeIf { PLACE_ID.matches(it) }
        }
    }

    /** The in-memory record for [placeId], if one is still fresh. */
    fun cachedDetails(placeId: String): Place? = cached(detailsCache, placeId, IN_USE_MILLIS)

    private suspend fun index(place: Place) {
        val c = place.coordinate ?: return
        val dir = cacheDir ?: return
        if (!PLACE_ID.matches(place.id)) return
        withContext(Dispatchers.IO) {
            purgeOnce(dir)
            runCatching { dir.mkdirs(); java.io.File(dir, matchKey(place.name, c)).writeText(place.id) }
        }
    }

    /** `match-<sha-256 of the name and a ~200 m grid cell>`: neither the name nor the pin is on disk. */
    private fun matchKey(name: String, c: LatLng): String {
        val n = name.lowercase().filter { it.isLetterOrDigit() }.take(60)
        val cell = "$n|${Math.round(c.latitude * 500)}|${Math.round(c.longitude * 500)}"
        val digest = java.security.MessageDigest.getInstance("SHA-256").digest(cell.toByteArray())
        return INDEX_PREFIX + digest.joinToString("") { "%02x".format(it) } + ".txt"
    }

    /**
     * Earlier builds kept every opened place's full record on disk (`place-<id>.json`) and an
     * index named after the place (`match-<name>-<lat>-<lng>.txt`); both go, once.
     */
    private fun purgeOnce(dir: java.io.File) {
        if (!purged.compareAndSet(false, true)) return
        runCatching { dir.listFiles()?.forEach { if (!it.name.startsWith(INDEX_PREFIX)) it.deleteRecursively() } }
    }
    private val purged = java.util.concurrent.atomic.AtomicBoolean(false)

    /** The proxy's photo address; its headers are added by the shared OkHttp client at fetch time. */
    fun photoUrl(photoName: String, maxWidthPx: Int = 800): String? = proxy.photoUrl(photoName, maxWidthPx)

    /** Keeps [value] for [IN_USE_MILLIS], dropping expired entries and, past [IN_USE_ENTRIES], the oldest. */
    private fun <T> hold(cache: ConcurrentHashMap<String, Pair<Long, T>>, key: String, value: T) {
        val now = System.currentTimeMillis()
        cache.entries.removeIf { now - it.value.first > IN_USE_MILLIS }
        cache[key] = now to value
        while (cache.size > IN_USE_ENTRIES) {
            val oldest = cache.entries.minByOrNull { it.value.first } ?: break
            cache.remove(oldest.key, oldest.value)
        }
    }

    /** Forgets every held response at once (sign-out, account change, memory pressure). */
    fun forgetResponses() {
        detailsCache.clear()
        searchCache.clear()
    }

    private fun <T> cached(cache: ConcurrentHashMap<String, Pair<Long, T>>, key: String, ttl: Long): T? {
        val entry = cache[key] ?: return null
        if (System.currentTimeMillis() - entry.first > ttl) {
            cache.remove(key)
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
        /**
         * How long a full Places response stays in memory: long enough to go back to a list or
         * reopen a card just closed without paying twice, no longer. Google's terms give names,
         * hours and the rest no caching allowance (the proxy marks them `no-store`), so this is
         * screen state that outlives the screen by minutes, never a cache.
         */
        const val IN_USE_MILLIS = 5 * 60_000L
        /** At most this many responses of each kind are held at once. */
        const val IN_USE_ENTRIES = 40
        private val SESSION_TOKEN = Regex("^[A-Za-z0-9_-]{1,64}$")
        private val PLACE_ID = Regex("^[A-Za-z0-9_-]{1,300}$")
        /** Version 2 of the index (hashed names); anything else in the folder is from before. */
        private const val INDEX_PREFIX = "match2-"

        private val LIST_FIELDS = listOf(
            "places.id", "places.displayName", "places.primaryTypeDisplayName", "places.primaryType",
            "places.types", "places.rating", "places.userRatingCount", "places.photos",
            "places.formattedAddress", "places.shortFormattedAddress", "places.location",
            "places.priceLevel", "places.currentOpeningHours.openNow", "places.currentOpeningHours.periods",
        ).joinToString(",")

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
