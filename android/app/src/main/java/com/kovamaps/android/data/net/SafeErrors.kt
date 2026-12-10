package com.kovamaps.android.data.net

import io.github.jan.supabase.exceptions.HttpRequestException
import io.github.jan.supabase.exceptions.RestException
import java.io.IOException

/**
 * An exception whose message Kova wrote itself (fixed wording, or a reason from Kova's own
 * proxy or Tower) and that may be shown as it is.
 */
interface ShownToPerson

/**
 * What the person may read about a failure. SDK and network exceptions are never shown as they
 * are: supabase-kt's [RestException] and [HttpRequestException] put the request's URL and headers
 * in their message, including `Authorization: Bearer <access token>` and `apikey`.
 */
object SafeErrors {
    /** Fixed wording for [e]; [fallback] for anything Kova did not word itself. */
    fun text(e: Throwable, fallback: String): String = when (e) {
        is ShownToPerson -> e.message?.let(::scrub)?.takeIf { it.isNotBlank() } ?: fallback
        is RestException -> when (e.statusCode) {
            401, 403 -> "Your session has expired. Sign in again."
            429 -> "Too many requests right now. Try again in a minute."
            in 500..599 -> "Kova's server is having trouble. Try again shortly."
            else -> "$fallback (${e.statusCode})"
        }
        is HttpRequestException -> "You're offline"
        is HttpException -> "$fallback (${e.code})"
        is IOException -> "You're offline"
        else -> fallback
    }

    private val bearer = Regex("""(?i)\bbearer\s+[A-Za-z0-9._~+/=-]+""")
    private val jwt = Regex("""\beyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*""")
    private val headerValue = Regex("""(?i)\b(authorization|apikey|x-api-key|x-goog-api-key|x-kova-install)(["']?\s*[:=]\s*\[?["']?)[^,\]\s"'}]+""")
    private val queryKey = Regex("""(?i)([?&](?:key|access_token|refresh_token|token|code|code_verifier)=)[^&#\s]+""")
    private val supabaseKey = Regex("""\bsb_(?:publishable|secret)_[A-Za-z0-9_-]+""")

    /** [text] with tokens, keys and auth codes replaced, for logs and for any message shown. */
    fun scrub(text: String): String = text
        .replace(bearer, "Bearer [redacted]")
        .replace(headerValue) { "${it.groupValues[1]}${it.groupValues[2]}[redacted]" }
        .replace(jwt, "[redacted]")
        .replace(queryKey) { "${it.groupValues[1]}[redacted]" }
        .replace(supabaseKey, "[redacted]")
}
