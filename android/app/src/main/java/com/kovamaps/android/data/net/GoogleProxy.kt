package com.kovamaps.android.data.net

import com.kovamaps.android.data.sync.SupabaseBackend
import kotlinx.coroutines.ensureActive
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.Interceptor
import java.util.Locale

/**
 * Kova's Google proxy: every Places, Routes and Gemini call goes to the Supabase `google` edge
 * function, which holds the Google key and spends it within per-user, per-install, per-IP and
 * global budgets. The app ships no Google REST or Gemini key. The contract is kova-web's
 * `docs/google-proxy.md`; route bodies there are a strict subset of Google's own, so the
 * services build Google-shaped JSON and send it here.
 *
 * Every request carries the public anon key as `apikey`, the signed-in user's token as the
 * bearer (the anon key when signed out), this install's id and `x-kova-platform: android`.
 */
class GoogleProxy(
    private val http: HttpFetcher,
    supabaseUrl: String,
    private val anonKey: String,
    /** The signed-in user's access token, or null. */
    private val accessToken: () -> String? = { null },
    /**
     * After the proxy rejected the given token: a fresh token for the same sign-in, or null.
     * Never another session's: a request made as one account is not retried as the next.
     */
    private val refreshToken: suspend (rejected: String) -> String? = { null },
    /** This install's random id, or null to send none (Share install count off: [com.kovamaps.android.data.AppGraph.proxyInstallId]). */
    private val installId: () -> String? = { null },
) {
    val base: String? = SupabaseBackend.projectUrl(supabaseUrl)?.let { "$it/functions/v1/google" }
    private val baseUrl: HttpUrl? = base?.toHttpUrlOrNull()

    val isConfigured: Boolean get() = base != null && anonKey.isNotBlank()

    private val json = Json { ignoreUnknownKeys = true; isLenient = true }

    fun headers(token: String?): Map<String, String> = buildMap {
        put("apikey", anonKey)
        put("Authorization", "Bearer ${token ?: anonKey}")
        put("x-kova-platform", PLATFORM)
        runCatching { installId() }.getOrNull()?.takeIf { INSTALL_ID.matches(it) }?.let { put("x-kova-install", it) }
    }

    /**
     * POSTs [body] to `/<route>` and returns the reply text. A rejected user token (401) is
     * refreshed once and, if still rejected, the call is made signed out, so an expired session
     * never costs the person their map. Errors come back as [GoogleProxyException].
     */
    suspend fun post(route: String, body: JsonObject, timeoutMs: Long = 30_000): String {
        val base = base?.takeIf { isConfigured } ?: throw GoogleNotConfigured()
        val url = "$base/$route"
        val text = body.toString()
        suspend fun send(token: String?) = http.post(url, text, JSON, headers(token), timeoutMs)

        val first = accessToken()
        val refused = try {
            return send(first)
        } catch (e: HttpException) {
            if (e.code != 401 || first == null) throw translate(e)
            e
        }
        // The fallback stays bound to the session that started the request.
        val rejected = first ?: throw translate(refused)
        fun stillSameSession(): Boolean = accessToken()?.let { it == rejected || SupabaseBackend.sameSignIn(it, rejected) } == true
        if (!stillSameSession()) throw translate(refused)
        val refreshed = refreshToken(rejected)
        kotlinx.coroutines.currentCoroutineContext().ensureActive()
        if (!stillSameSession()) throw translate(refused)
        if (refreshed != null && refreshed != first) {
            try {
                return send(refreshed)
            } catch (e: HttpException) {
                if (e.code != 401) throw translate(e)
            }
        }
        if (!stillSameSession()) throw translate(refused)
        try {
            return send(null)
        } catch (e: HttpException) {
            throw translate(e)
        }
    }

    /**
     * The photo route for [photoName] (`places/<id>/photos/<ref>`) at one of three fixed widths:
     * each width is billed as its own photo, so asking for few sizes keeps them cached and cheap.
     * The headers are added by [interceptor] when the image loader fetches it.
     */
    fun photoUrl(photoName: String, maxWidthPx: Int): String? {
        val base = base?.takeIf { isConfigured } ?: return null
        if (!PHOTO_NAME.matches(photoName)) return null
        val width = PHOTO_WIDTHS.firstOrNull { it >= maxWidthPx } ?: PHOTO_WIDTHS.last()
        return "$base/places/photo?name=${java.net.URLEncoder.encode(photoName, "UTF-8")}&maxWidth=$width"
    }

    /** Whether [url] is this proxy's photo route. */
    fun isPhoto(url: HttpUrl): Boolean = isProxyOrigin(url) && url.encodedPath == baseUrl!!.encodedPath + "/places/photo"

    /** Same scheme, host and port as the proxy. */
    fun isProxyOrigin(url: HttpUrl): Boolean {
        val base = baseUrl ?: return false
        return url.scheme == base.scheme && url.host == base.host && url.port == base.port
    }

    /**
     * For the shared OkHttp client (an application interceptor): puts the proxy's headers on
     * photo requests, which the image loader can't, and like [post] retries once signed out when
     * the user's token is refused.
     */
    val interceptor = Interceptor { chain ->
        val request = chain.request()
        if (!isPhoto(request.url) || request.header("apikey") != null) return@Interceptor chain.proceed(request)
        fun with(token: String?) = request.newBuilder().apply { headers(token).forEach { (k, v) -> header(k, v) } }.build()
        val token = runCatching { accessToken() }.getOrNull()
        val response = chain.proceed(with(token))
        if (response.code != 401 || token == null || accessToken() != token) return@Interceptor response
        response.close()
        chain.proceed(with(null))
    }

    /**
     * For the shared OkHttp client (a network interceptor, so it sees every hop): the proxy's
     * headers never leave for another origin. The photo route answers with a redirect to
     * Google's image host, and OkHttp would otherwise carry the anon key and install id there.
     */
    val networkInterceptor = Interceptor { chain ->
        val request = chain.request()
        if (isProxyOrigin(request.url) || PROXY_HEADERS.none { request.header(it) != null }) return@Interceptor chain.proceed(request)
        chain.proceed(request.newBuilder().apply { PROXY_HEADERS.forEach { removeHeader(it) } }.build())
    }

    /** A rejected call, with the proxy's reason in words a person can act on. */
    fun translate(e: HttpException): GoogleProxyException {
        val reply = runCatching { json.parseToJsonElement(e.body) as? JsonObject }.getOrNull()
        val error = (reply?.get("error") as? JsonPrimitive)?.takeIf { it.isString }?.content
        val limit = (reply?.get("limit") as? JsonPrimitive)?.takeIf { it.isString }?.content
        val message = when (e.code) {
            429 -> when (limit) {
                "anon", "anonx" -> "You've reached today's limit for map lookups without an account. Sign in for more."
                null -> "Too many map lookups at once. Try again in a minute."
                else -> error?.take(160) ?: "Today's limit for map lookups is reached. Try again tomorrow."
            }
            403 -> if (error == "sign in required") "Sign in to use this." else "Kova's map service refused the request."
            401 -> "Kova's map service didn't accept this app's key."
            503 -> "Google features are unavailable right now. Try again later."
            400, 413 -> "Kova couldn't make that request."
            else -> "Kova's map service answered ${e.code}."
        }
        return GoogleProxyException(e.code, e.body, message, limit, signInRequired = e.code == 403 && error == "sign in required")
    }

    companion object {
        const val PLATFORM = "android"
        private val PROXY_HEADERS = listOf("apikey", "Authorization", "x-kova-install", "x-kova-platform")
        private const val JSON = "application/json; charset=utf-8"
        val PHOTO_WIDTHS = listOf(400, 800, 1600)
        private val INSTALL_ID = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
        private val PHOTO_NAME = Regex("^places/[A-Za-z0-9_-]{1,300}/photos/[A-Za-z0-9_-]{1,1000}$")
        private val LANGUAGE = Regex("^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8}){0,2}$")

        /** The device language in the shape the proxy accepts (`en`, `en-US`, `zh-Hans-CN`), or null. */
        fun languageCode(locale: Locale = Locale.getDefault()): String? {
            val parts = listOf(locale.language, locale.script, locale.country).filter { it.isNotBlank() }
            return parts.joinToString("-").takeIf { LANGUAGE.matches(it) }
                ?: locale.language.takeIf { LANGUAGE.matches(it) }
        }
    }
}

class GoogleNotConfigured : java.io.IOException("Kova's map service is not configured in this build (SUPABASE_URL / SUPABASE_ANON_KEY)."), ShownToPerson

/** The proxy said no. [message] is fit to show; [limit] names a daily budget when that was the reason. */
class GoogleProxyException(
    code: Int,
    body: String,
    override val message: String,
    val limit: String?,
    val signInRequired: Boolean,
) : HttpException(code, body), ShownToPerson {
    /** A daily budget (or sign-in) will not change by asking again soon. */
    val isFinalForToday: Boolean get() = limit != null || signInRequired
}
