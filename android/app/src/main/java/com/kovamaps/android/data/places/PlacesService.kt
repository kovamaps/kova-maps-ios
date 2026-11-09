package com.kovamaps.android.data.places

import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.net.Http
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
 * place card. Field masks are kept tight because Google bills by field tier.
 */
class PlacesService(private val http: Http, private val apiKey: String) {
    val isConfigured: Boolean get() = apiKey.isNotBlank()

    private val detailsCache = ConcurrentHashMap<String, Pair<Long, Place>>()
    private val searchCache = ConcurrentHashMap<String, Pair<Long, List<Place>>>()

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
        val text = http.postJson(
            "https://places.googleapis.com/v1/places:autocomplete",
            body.toString(),
            mapOf("X-Goog-Api-Key" to apiKey),
        )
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
        cached(searchCache, key, TWO_HOURS)?.let { return it }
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
        val text = http.postJson(
            "https://places.googleapis.com/v1/places:searchText",
            body.toString(),
            headers(LIST_FIELDS),
        )
        val places = http.json.decodeFromString<PlacesResponse>(text).places.orEmpty()
        searchCache[key] = System.currentTimeMillis() to places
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
        cached(searchCache, key, TWO_HOURS)?.let { return it }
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
        val text = http.postJson(
            "https://places.googleapis.com/v1/places:searchNearby",
            body.toString(),
            headers(LIST_FIELDS),
        )
        val places = http.json.decodeFromString<PlacesResponse>(text).places.orEmpty()
        searchCache[key] = System.currentTimeMillis() to places
        return places
    }

    suspend fun details(placeId: String): Place {
        if (!isConfigured) throw PlacesNotConfigured()
        cached(detailsCache, placeId, SIX_HOURS)?.let { return it }
        val text = http.get(
            "https://places.googleapis.com/v1/places/$placeId",
            headers(DETAIL_FIELDS),
        )
        val place = http.json.decodeFromString<Place>(text)
        detailsCache[placeId] = System.currentTimeMillis() to place
        return place
    }

    /** Photo address; the Android key headers are added by the shared OkHttp client at fetch time. */
    fun photoUrl(photoName: String, maxWidthPx: Int = 800): String? {
        if (!isConfigured) return null
        return "https://places.googleapis.com/v1/$photoName/media?maxWidthPx=$maxWidthPx&key=$apiKey"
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
        private const val TWO_HOURS = 2 * 3_600_000L
        private const val SIX_HOURS = 6 * 3_600_000L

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
