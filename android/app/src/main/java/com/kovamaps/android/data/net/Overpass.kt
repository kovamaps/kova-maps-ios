package com.kovamaps.android.data.net

import com.kovamaps.android.BuildConfig
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import java.net.URLEncoder

/**
 * The public Overpass servers and how Kova asks them, in one place for every caller (cameras,
 * traffic signals, speed limits, lanes, indoor plans).
 *
 * They are free, shared and rate-limited: one busy server (429 and 504 at rush hour) left the
 * map without an answer, and the next one usually has room. So a question goes to each in turn.
 */
object Overpass {
    val ENDPOINTS = listOf(
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
        "https://maps.mail.ru/osm/tools/overpass/api/interpreter",
    )

    /** Overpass answers 406 to requests that don't say who they are. The app and its version, nothing about the person. */
    val USER_AGENT = "KovaMaps-Android/${BuildConfig.VERSION_NAME}"
    val HEADERS = mapOf("User-Agent" to USER_AGENT)
    const val FORM = "application/x-www-form-urlencoded"

    private val json = Json { ignoreUnknownKeys = true; isLenient = true }

    fun body(query: String): String = "data=" + URLEncoder.encode(query, "UTF-8")

    /**
     * The elements of a reply, or null when it is no answer: a busy server can say 200 with an
     * HTML error page, and a query that ran out of time or memory comes back 200 with a `remark`
     * and a short list. Read as "nothing here", either would be kept as the truth for weeks.
     */
    fun elements(text: String): JsonArray? {
        val root = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonObject ?: return null
        if ("remark" in root) return null
        return root["elements"] as? JsonArray
    }

    /**
     * Asks each server in turn and returns the first reply [parse] accepts, or null when none
     * gave one. A failed request, a non-2xx status and a reply [parse] turns down (null) all
     * move on to the next server.
     */
    suspend fun <T : Any> ask(
        http: HttpFetcher,
        query: String,
        timeoutMs: Long = 30_000,
        endpoints: List<String> = ENDPOINTS,
        parse: suspend (String) -> T?,
    ): T? {
        val body = body(query)
        for (endpoint in endpoints) {
            try {
                parse(http.post(endpoint, body, FORM, HEADERS, timeoutMs))?.let { return it }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // The next server gets its turn.
            }
        }
        return null
    }
}
