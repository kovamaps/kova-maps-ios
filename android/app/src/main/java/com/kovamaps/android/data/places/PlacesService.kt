package com.kovamaps.android.data.places

import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.net.GoogleProxy
import com.kovamaps.android.data.net.Http
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

class PlacesNotConfigured : Exception("Google Places is not configured (SUPABASE_URL / SUPABASE_ANON_KEY)."), com.kovamaps.android.data.net.ShownToPerson

/**
 * Google Places API (New), through Kova's Google proxy ([GoogleProxy]; no key in the app).
 * Mirrors `GooglePlacesService.swift`: autocomplete while typing, Text Search for a query,
 * Nearby Search for the discovery shelves, Details for the place card. Field masks are kept
 * tight because Google bills by field tier, and every field is on the proxy's allowlist.
 */
class PlacesService(private val http: Http, private val proxy: GoogleProxy, private val cacheDir: java.io.File? = null) {
    val isConfigured: Boolean get() = proxy.isConfigured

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
        return places
    }

    /**
     * The response belongs to the active place card. Only the place-ID index is retained.
     * The session token closes the autocomplete session that led here.
     */
    suspend fun details(placeId: String, sessionToken: String? = null): Place {
        if (!isConfigured) throw PlacesNotConfigured()
        val text = proxy.post("places/details", buildJsonObject {
            put("placeId", placeId)
            put("fieldMask", DETAIL_FIELDS)
            GoogleProxy.languageCode()?.let { put("languageCode", it) }
            sessionToken?.takeIf { SESSION_TOKEN.matches(it) }?.let { put("sessionToken", it) }
        })
        val place = http.json.decodeFromString<Place>(text)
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

    private suspend fun index(place: Place) {
        val c = place.coordinate ?: return
        val dir = cacheDir ?: return
        if (!PLACE_ID.matches(place.id)) return
        withContext(Dispatchers.IO) {
            purgeOnce(dir)
            runCatching { dir.mkdirs(); java.io.File(dir, matchKey(place.name, c)).writeText(place.id) }
        }
    }

    /** Removes the on-disk place index (an account leaving the phone takes its traces with it). */
    suspend fun forgetDisk() {
        val dir = cacheDir ?: return
        withContext(Dispatchers.IO) { runCatching { dir.listFiles()?.forEach { it.deleteRecursively() } } }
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

    companion object {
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
