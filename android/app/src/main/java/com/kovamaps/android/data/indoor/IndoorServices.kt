package com.kovamaps.android.data.indoor

import android.content.Context
import android.util.Log
import com.kovamaps.android.data.AppConfig
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.sync.SupabaseBackend
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.Callback
import okhttp3.FormBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.File
import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume

/** Searches for places in a circle; the directory's second source beside OpenStreetMap. */
typealias IndoorPlaceSearch = suspend (center: LatLng, radiusMeters: Double) -> List<IndoorPoi>

/**
 * Everything indoor maps need that outlives a screen: the venue directory, the cell loader
 * and the place search. Built once in `AppGraph`.
 *
 * @param allowed the remote switch. While it returns false nothing is asked of the network:
 *   not the venue table, not the CDN or Overpass, not Google's place search. What needs no
 *   network keeps working: bundled and downloaded floor plans and the stored venue list.
 * @param switchChanges emits whenever [allowed] may have changed, so a map that is standing
 *   still picks the change up. Its values are ignored.
 */
class IndoorServices(
    context: Context,
    http: Http,
    config: AppConfig,
    places: PlacesService,
    val allowed: () -> Boolean = { true },
    val switchChanges: Flow<*> = emptyFlow<Unit>(),
) {
    private val appContext = context.applicationContext

    val directory = VenueDirectory(
        storeFile = File(appContext.cacheDir, "venues.json"),
        fetch = SupabaseBackend.projectUrl(config.supabaseUrl)?.takeIf { config.supabaseAnonKey.isNotBlank() }?.let { base ->
            {
                http.get(
                    VenueDirectory.url(base),
                    mapOf("apikey" to config.supabaseAnonKey, "Authorization" to "Bearer ${config.supabaseAnonKey}"),
                )
            }
        },
        allowed = allowed,
    )

    val cells = IndoorCellStore(
        cacheDir = appContext.cacheDir,
        // Opened one file at a time, on the loader's IO thread, only for the cells the map asks for.
        bundled = { name -> runCatching { appContext.assets.open("indoor/$name.json").use { it.readBytes().decodeToString() } }.getOrNull() },
        network = OkHttpIndoorNetwork(http.client),
        allowed = allowed,
        build = com.kovamaps.android.BuildConfig.VERSION_CODE.toString(),
    )

    /** Once per visit, across screen rotations: kept here, not in the screen's state. */
    val arrival = VenueArrival()

    /** Null when Google Places isn't configured: the directory then lists OpenStreetMap's places alone. */
    val placeSearch: IndoorPlaceSearch? = if (places.isConfigured) GoogleIndoorPlaces(places)::search else null
}

/** The published cells (R2, the site) and Overpass over the app's shared OkHttp client, with the timeouts iOS uses. */
class OkHttpIndoorNetwork(client: OkHttpClient) : IndoorCellNetwork {
    private val published = client.newBuilder().callTimeout(10, TimeUnit.SECONDS).build()
    private val overpass = client.newBuilder().callTimeout(20, TimeUnit.SECONDS).build()

    override suspend fun published(url: String): String? =
        execute(published, Request.Builder().url(url).build(), onlyOk = true)

    override suspend fun overpass(query: String, endpoint: String): String? = execute(
        overpass,
        Request.Builder().url(endpoint)
            // Overpass answers 406 to requests that don't identify themselves.
            .header("User-Agent", com.kovamaps.android.data.net.Overpass.USER_AGENT)
            .header("Accept", "*/*")
            .post(FormBody.Builder().add("data", query).build())
            .build(),
        onlyOk = false,
    )

    private suspend fun execute(client: OkHttpClient, request: Request, onlyOk: Boolean): String? = withContext(Dispatchers.IO) {
        suspendCancellableCoroutine { continuation ->
            val call = client.newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    Log.w(TAG, "Indoor fetch failed: ${com.kovamaps.android.data.net.SafeErrors.scrub(e.message.orEmpty())}")
                    if (continuation.isActive) continuation.resume(null)
                }

                override fun onResponse(call: Call, response: Response) {
                    val text = response.use {
                        val ok = if (onlyOk) it.code == 200 else it.isSuccessful
                        if (!ok) { Log.w(TAG, "Indoor fetch got HTTP ${it.code}"); null }
                        else runCatching { it.body?.string() }.getOrNull()
                    }
                    if (continuation.isActive) continuation.resume(text)
                }
            })
        }
    }

    private companion object { const val TAG = "KovaIndoor" }
}

/**
 * Google Places in place of the Apple place search iOS uses for the directory.
 *
 * One Nearby Search per venue (20 places, most popular first). iOS spends up to 24 free Apple
 * searches on a venue; Google bills each request and `PlacesService` caches by a rounded
 * centre, so a grid of searches would cost more and collide in that cache.
 */
class GoogleIndoorPlaces(private val places: PlacesService) {
    suspend fun search(center: LatLng, radiusMeters: Double): List<IndoorPoi> =
        places.searchNearby(TYPES, center, radiusMeters = radiusMeters.coerceIn(50.0, 1_000.0), maxResults = 20)
            .mapNotNull(::poi)

    companion object {
        /** What people browse a venue for; all are Places API (New) "Table A" types. */
        val TYPES = listOf("restaurant", "cafe", "bar", "bakery", "store", "pharmacy", "atm", "tourist_attraction", "movie_theater", "museum")

        fun poi(place: Place): IndoorPoi? {
            val coordinate = place.coordinate ?: return null
            val name = place.displayName?.text?.takeIf { it.isNotEmpty() } ?: return null
            val types = listOfNotNull(place.primaryType) + place.types.orEmpty()
            return IndoorPoi(
                id = "google:${place.id}",
                name = name,
                // The primary type decides when it says something; a café inside a bookshop is a café.
                category = place.primaryType?.let { IndoorPoi.category(listOf(it), name) }?.takeIf { it != IndoorPoi.Category.SERVICE }
                    ?: IndoorPoi.category(types, name),
                level = null,
                coordinate = coordinate,
                hint = place.primaryType,
                statedFloor = StatedFloor.floor(place.formattedAddress) ?: StatedFloor.floor(place.shortFormattedAddress) ?: StatedFloor.floor(name),
                placeId = place.id,
            )
        }
    }
}
