package com.kovamaps.android.data.net

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

class HttpException(val code: Int, val body: String) : IOException("HTTP $code: ${body.take(300)}")

/**
 * One OkHttp client for the whole app. Google's REST APIs are called with a key restricted to
 * this Android package, which they verify through the `X-Android-Package` / `X-Android-Cert`
 * headers — so those go on every googleapis.com request here, in one place.
 */
/**
 * The slice of [Http] the lookup services need, so tests can answer for the network. Both throw
 * [HttpException] for a non-2xx reply and [IOException] when the request could not be made.
 */
interface HttpFetcher {
    suspend fun get(url: String, headers: Map<String, String> = emptyMap(), timeoutMs: Long = 30_000): String
    suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String> = emptyMap(), timeoutMs: Long = 30_000): String
}

class Http(
    context: Context,
    googleGate: GoogleCallGate? = null,
    placePhotos: com.kovamaps.android.data.places.PlacePhotos? = null,
) : HttpFetcher {
    private val packageName = context.packageName
    private val certSha1: String = signingSha1(context)

    val json = Json {
        ignoreUnknownKeys = true
        explicitNulls = false
        encodeDefaults = true
        isLenient = true
        coerceInputValues = true
    }

    val client: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        // First: a photo from Kova's cache that fails is asked of Google instead, and that request
        // goes through the headers and the gate below like any other.
        .apply { placePhotos?.let { addInterceptor(it.interceptor) } }
        .addInterceptor(GoogleHeadersInterceptor(packageName, certSha1))
        // Every Google Places request asks the gate before it goes out.
        .apply { googleGate?.let { addInterceptor(it.interceptor) } }
        // And again on every hop OkHttp makes itself (redirects, retries), which the line above never sees.
        .apply { googleGate?.let { addNetworkInterceptor(it.networkGuard) } }
        .addNetworkInterceptor(PhotoCacheHeaders)
        .build()

    suspend fun postJson(url: String, body: String, headers: Map<String, String> = emptyMap()): String =
        execute(
            Request.Builder()
                .url(url)
                .post(body.toRequestBody("application/json; charset=utf-8".toMediaType()))
                .apply { headers.forEach { (k, v) -> header(k, v) } }
                .build(),
        )

    override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String =
        execute(Request.Builder().url(url).apply { headers.forEach { (k, v) -> header(k, v) } }.build(), timeoutMs)

    override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String =
        execute(
            Request.Builder().url(url).post(body.toRequestBody(contentType.toMediaType()))
                .apply { headers.forEach { (k, v) -> header(k, v) } }.build(),
            timeoutMs,
        )

    /** [timeoutMs] bounds the whole call (connect, send and read), on top of the client's own timeouts. */
    private suspend fun execute(request: Request, timeoutMs: Long? = null): String = withContext(Dispatchers.IO) {
        suspendCancellableCoroutine { continuation ->
            // The per-call limit bounds the whole call and the wait for bytes; without the second
            // a 45 s request would still fail at the client's 30 s read timeout.
            val caller = if (timeoutMs == null) client else client.newBuilder()
                .callTimeout(timeoutMs, TimeUnit.MILLISECONDS).readTimeout(timeoutMs, TimeUnit.MILLISECONDS).build()
            val call = caller.newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (continuation.isActive) continuation.resumeWithException(e)
                }

                override fun onResponse(call: Call, response: Response) {
                    response.use {
                        // The body can still fail after the headers arrived (a stall, a dropped
                        // connection); the caller must hear of it rather than wait for ever.
                        val text = try {
                            it.body?.string().orEmpty()
                        } catch (e: IOException) {
                            if (continuation.isActive) continuation.resumeWithException(e)
                            return
                        }
                        if (!continuation.isActive) return
                        if (it.isSuccessful) continuation.resume(text)
                        else continuation.resumeWithException(HttpException(it.code, text))
                    }
                }
            })
        }
    }

    private class GoogleHeadersInterceptor(private val pkg: String, private val cert: String) : Interceptor {
        override fun intercept(chain: Interceptor.Chain): Response {
            val request = chain.request()
            if (!request.url.host.endsWith("googleapis.com")) return chain.proceed(request)
            return chain.proceed(
                request.newBuilder()
                    .header("X-Android-Package", pkg)
                    .header("X-Android-Cert", cert)
                    .build(),
            )
        }
    }

    companion object {
        /** Upper-case hex SHA-1 of the signing certificate, the form Google's key restriction expects. */
        fun signingSha1(context: Context): String = runCatching {
            val pm = context.packageManager
            val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val info = pm.getPackageInfo(context.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
                info.signingInfo?.apkContentsSigners
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(context.packageName, PackageManager.GET_SIGNATURES).signatures
            }
            val first = signatures?.firstOrNull() ?: return@runCatching ""
            MessageDigest.getInstance("SHA-1").digest(first.toByteArray())
                .joinToString("") { "%02X".format(it) }
        }.getOrDefault("")
    }
}

/**
 * Place photos are kept in the image disk cache for at most [MAX_AGE_SECONDS] and then fetched
 * again; the image loader reads this header (`respectCacheHeaders`). Google's own replies say
 * not to cache, which would buy every photo again on every view. 30 days is the longest period
 * Google's Places terms name for any cached content (coordinates); whether photo images may be
 * kept that long is for the owner to confirm, and this one constant is the only place to change.
 */
internal object PhotoCacheHeaders : Interceptor {
    const val MAX_AGE_SECONDS = 30L * 24 * 3600

    override fun intercept(chain: Interceptor.Chain): Response =
        rewrite(chain.call().request().url, chain.request().url, chain.proceed(chain.request()))

    /**
     * [asked] is the address the image was asked for, before any redirect or fallback; [wire]
     * the one this reply came from. A photo bought from Google (asked of it directly, or of
     * Kova's cache that then fell back to Google) gets the bounded lifetime. What Kova's cache
     * serves itself, or from its own signed Storage link, keeps the lifetime it sent.
     */
    fun rewrite(asked: okhttp3.HttpUrl, wire: okhttp3.HttpUrl, response: Response): Response {
        val fromGoogle = wire.host == GoogleCallGate.PLACES_HOST || wire.host.endsWith(".googleusercontent.com")
        val isPlacePhoto = GoogleCallGate.isPhoto(asked) ||
            com.kovamaps.android.data.places.PlacePhotos.isCachedPhoto(asked) && fromGoogle
        if (!isPlacePhoto || !response.isSuccessful || response.body?.contentType()?.type != "image") return response
        return response.newBuilder()
            .header("Cache-Control", "public, max-age=$MAX_AGE_SECONDS")
            .removeHeader("Pragma").removeHeader("Expires").removeHeader("Vary")
            .build()
    }
}
