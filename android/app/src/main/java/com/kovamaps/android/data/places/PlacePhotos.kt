package com.kovamaps.android.data.places

import com.kovamaps.android.data.net.GoogleCallRefused
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.Interceptor
import okhttp3.Request
import okhttp3.Response
import java.io.IOException

/**
 * Where a place photo is fetched from, and the fallback when that fails.
 *
 * A place's lead photo (the one on a shelf card, a search row, a directory row or the top of
 * its card) comes from Kova's shared photo cache, the `google` edge function's
 * `GET /functions/v1/google/places/photo-cached?place=<id>&w=<400|800>`: Google is paid once
 * per place and size for every phone together, not once per phone. Any further photo on a place
 * card, and the lead photo whenever the cache can't answer, comes straight from Google, through
 * [com.kovamaps.android.data.net.GoogleCallGate] and its daily photo budget.
 *
 * Widths are rounded to 400 or 800 so the same photo is asked for (and cached) at one of two
 * sizes rather than at every size a screen happens to draw.
 */
class PlacePhotos(
    supabaseProjectUrl: String?,
    private val anonKey: String,
    private val mapsKey: String,
    /** Tower's `photo_cache` switch. */
    private val cacheAllowed: () -> Boolean,
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val cacheBase: HttpUrl? = supabaseProjectUrl?.takeIf { anonKey.isNotBlank() }
        ?.trimEnd('/')?.let { "$it$CACHE_PATH".toHttpUrlOrNull() }

    /** A place's lead photo: Kova's cache first, Google itself as the fallback. Null when there is neither. */
    fun lead(placeId: String?, photoName: String?, widthPx: Int): String? {
        val id = placeId?.takeIf { it.isNotBlank() && !it.startsWith("local:") } ?: photoName?.let(::placeIdOf)
        val base = cacheBase
        if (id == null || base == null || !cacheAllowed()) return photoName?.let { direct(it, widthPx) }
        return base.newBuilder()
            .addQueryParameter("place", id)
            .addQueryParameter("w", bucket(widthPx).toString())
            // Read and removed on this phone; never sent. Lets the fallback ask Google for the same photo.
            .apply { if (photoName != null && mapsKey.isNotBlank()) addQueryParameter(FALLBACK_PARAM, photoName) }
            .build().toString()
    }

    /** Any photo straight from Google. The Android key headers are added by the shared client. */
    fun direct(photoName: String, widthPx: Int): String? {
        if (mapsKey.isBlank()) return null
        return "https://places.googleapis.com/v1/$photoName/media?maxWidthPx=${bucket(widthPx)}&key=$mapsKey"
    }

    // MARK: - The fallback, on the shared OkHttp client

    @Volatile private var failures = 0
    @Volatile private var skipCacheUntil = 0L

    /**
     * Goes before the Google gate on the app's client. Sends a cache request with the project's
     * anon key; when the cache is unreachable or answers with a server error or "not found", the
     * same photo is asked of Google instead. After [FAILURES_BEFORE_SKIP] failures in a row the
     * cache is skipped for [SKIP_MS], so an endpoint that is down (or not yet deployed) costs one
     * wasted round trip per photo for a few photos, not for every one.
     */
    val interceptor = Interceptor { chain ->
        val request = chain.request()
        if (!isCachedPhoto(request.url)) return@Interceptor chain.proceed(request)
        val fallback = request.url.queryParameter(FALLBACK_PARAM)?.let { name ->
            val w = request.url.queryParameter("w")?.toIntOrNull() ?: 800
            direct(name, w)
        }
        fun google(): Response = fallback?.let { chain.proceed(Request.Builder().url(it).build()) }
            ?: throw IOException("Kova's photo cache is unavailable and the photo has no Google fallback")
        if (now() < skipCacheUntil) return@Interceptor google()
        val sent = request.newBuilder()
            .url(request.url.newBuilder().removeAllQueryParameters(FALLBACK_PARAM).build())
            .header("apikey", anonKey)
            .header("Authorization", "Bearer $anonKey")
            .build()
        val response = try {
            chain.proceed(sent)
        } catch (e: GoogleCallRefused) {
            throw e // switched off, or a debug build: Google directly would be refused too
        } catch (e: IOException) {
            failed()
            return@Interceptor google()
        }
        val code = response.code
        val isImage = response.body?.contentType()?.type == "image"
        if (response.isSuccessful && isImage) {
            failures = 0
            return@Interceptor response
        }
        // A 429 is the cache's own limit: going around it to Google would defeat it.
        if (code == 429) return@Interceptor response
        response.close()
        failed()
        google()
    }

    @Synchronized private fun failed() {
        failures += 1
        if (failures >= FAILURES_BEFORE_SKIP) {
            skipCacheUntil = now() + SKIP_MS
            failures = 0
        }
    }

    companion object {
        const val CACHE_PATH = "/functions/v1/google/places/photo-cached"
        const val FALLBACK_PARAM = "kova_photo"
        const val FAILURES_BEFORE_SKIP = 3
        const val SKIP_MS = 15 * 60_000L

        /** The two sizes every photo is asked for at. Billing is per request, not per pixel. */
        fun bucket(widthPx: Int): Int = if (widthPx <= 400) 400 else 800

        /** `places/<id>/photos/<ref>` → `<id>`. */
        fun placeIdOf(photoName: String): String? =
            photoName.split('/').takeIf { it.size >= 4 && it[0] == "places" && it[2] == "photos" }?.get(1)?.takeIf { it.isNotEmpty() }

        fun isCachedPhoto(url: HttpUrl): Boolean = url.encodedPath.endsWith(CACHE_PATH)
    }
}
