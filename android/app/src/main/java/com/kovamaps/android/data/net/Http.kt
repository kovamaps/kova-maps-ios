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
class Http(context: Context) {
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
        .addInterceptor(GoogleHeadersInterceptor(packageName, certSha1))
        .build()

    suspend fun get(url: String, headers: Map<String, String> = emptyMap()): String =
        execute(Request.Builder().url(url).apply { headers.forEach { (k, v) -> header(k, v) } }.build())

    suspend fun postJson(url: String, body: String, headers: Map<String, String> = emptyMap()): String =
        execute(
            Request.Builder()
                .url(url)
                .post(body.toRequestBody("application/json; charset=utf-8".toMediaType()))
                .apply { headers.forEach { (k, v) -> header(k, v) } }
                .build(),
        )

    private suspend fun execute(request: Request): String = withContext(Dispatchers.IO) {
        suspendCancellableCoroutine { continuation ->
            val call = client.newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (continuation.isActive) continuation.resumeWithException(e)
                }

                override fun onResponse(call: Call, response: Response) {
                    response.use {
                        val text = it.body?.string().orEmpty()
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
