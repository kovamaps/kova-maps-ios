package com.kovamaps.android.data.net

import android.content.Context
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
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

open class HttpException(val code: Int, val body: String) : IOException("HTTP $code: ${body.take(300)}")

/**
 * The slice of [Http] the lookup services need, so tests can answer for the network. Both throw
 * [HttpException] for a non-2xx reply and [IOException] when the request could not be made.
 */
interface HttpFetcher {
    suspend fun get(url: String, headers: Map<String, String> = emptyMap(), timeoutMs: Long = 30_000): String
    suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String> = emptyMap(), timeoutMs: Long = 30_000): String
}

/**
 * One OkHttp client for the whole app. No request carries a Google key: Places, Routes and
 * Gemini go through Kova's Google proxy ([GoogleProxy]), whose headers [proxy] puts on the
 * photo requests the image loader makes.
 */
class Http(
    @Suppress("UNUSED_PARAMETER") context: Context,
    photoGate: GooglePhotoGate? = null,
    proxy: () -> GoogleProxy? = { null },
) : HttpFetcher {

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
        // The proxy's headers on its photo route (the image loader can't set them itself).
        .addInterceptor(Interceptor { chain -> proxy()?.interceptor?.intercept(chain) ?: chain.proceed(chain.request()) })
        // ...and keeps them off every hop to another origin (the photo redirect).
        .addNetworkInterceptor(Interceptor { chain -> proxy()?.networkInterceptor?.intercept(chain) ?: chain.proceed(chain.request()) })
        // Place photos are billed one by one: each asks the gate before it goes out.
        .apply { photoGate?.let { addInterceptor(it.interceptor) } }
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
}
