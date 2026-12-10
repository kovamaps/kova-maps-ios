package com.kovamaps.android.data.sync

import android.content.Context
import android.content.pm.verify.domain.DomainVerificationManager
import android.content.pm.verify.domain.DomainVerificationUserState
import android.os.Build
import java.net.URI
import java.net.URLDecoder

/**
 * The two addresses a sign-in may come back to, and nothing else:
 *
 *  - `https://app.kovamaps.com/auth/android`, a verified App Link. Android hands it to this app
 *    only after checking app.kovamaps.com's `/.well-known/assetlinks.json` names this package and
 *    signing certificate, so no other app can receive it. Preferred whenever it is verified.
 *  - `com.kovamaps.android://login-callback`, the custom scheme, for installs where the App Link
 *    is not (yet) verified. Another app could register the same scheme, but the code it might
 *    catch is useless without this install's PKCE verifier.
 *
 * The match is exact: scheme, host, path, no port, no user info. A link to anywhere else on
 * app.kovamaps.com, or with extra path segments, is not a sign-in callback.
 */
object AuthCallback {
    const val SCHEME = "com.kovamaps.android"
    const val HOST = "login-callback"
    const val CUSTOM_SCHEME_URL = "$SCHEME://$HOST"

    const val APP_LINK_HOST = "app.kovamaps.com"
    const val APP_LINK_PATH = "/auth/android"
    const val APP_LINK_URL = "https://$APP_LINK_HOST$APP_LINK_PATH"

    sealed interface Result {
        data class Code(val code: String) : Result
        data class Failed(val message: String) : Result
    }

    /** The callback in [link], or null when [link] is not exactly one of the two callback addresses. */
    fun parse(link: String): Result? {
        val uri = runCatching { URI(link.trim()) }.getOrNull() ?: return null
        if (!isCallback(uri)) return null
        val query = queryParameters(uri.rawQuery)
        // Fixed wording only: anyone can open this address, so nothing it carries is shown.
        if (query.containsKey("error")) return Result.Failed(CANCELLED)
        val code = query["code"]?.takeIf { CODE.matches(it) } ?: return Result.Failed(UNFINISHED)
        return Result.Code(code)
    }

    fun isCallback(uri: URI): Boolean {
        if (uri.rawUserInfo != null || uri.port != -1 || uri.rawFragment != null) return false
        val scheme = uri.scheme?.lowercase() ?: return false
        val host = uri.host?.lowercase() ?: return false
        val path = uri.rawPath.orEmpty()
        return when (scheme) {
            SCHEME -> host == HOST && path.isEmpty()
            "https" -> host == APP_LINK_HOST && path == APP_LINK_PATH
            else -> false
        }
    }

    private fun queryParameters(raw: String?): Map<String, String> {
        if (raw.isNullOrEmpty()) return emptyMap()
        val out = LinkedHashMap<String, String>()
        for (pair in raw.split('&')) {
            val parts = pair.split('=', limit = 2)
            val name = runCatching { URLDecoder.decode(parts[0], "UTF-8") }.getOrNull() ?: continue
            val value = runCatching { URLDecoder.decode(parts.getOrElse(1) { "" }, "UTF-8") }.getOrNull() ?: continue
            // A repeated parameter is a forged link, not a choice to make: refuse it whole.
            if (out.put(name, value) != null) return mapOf("error" to "duplicate_parameter")
        }
        return out
    }

    const val CANCELLED = "Sign-in was cancelled. Try again."
    const val UNFINISHED = "Sign-in did not finish. Try again."

    /** Supabase's auth codes are UUIDs; leave room for format changes, nothing exotic. */
    private val CODE = Regex("^[A-Za-z0-9._~-]{8,512}$")

    /**
     * The App Link when Android has verified app.kovamaps.com for this install (Android 12 and
     * later can say so), the custom scheme otherwise. Asking for the App Link before it is
     * verified would leave the person on a web page instead of back in the app.
     */
    fun redirectUrl(context: Context): String =
        if (appLinkVerified(context)) APP_LINK_URL else CUSTOM_SCHEME_URL

    private fun appLinkVerified(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return false
        return runCatching {
            val manager = context.getSystemService(DomainVerificationManager::class.java) ?: return false
            val state = manager.getDomainVerificationUserState(context.packageName) ?: return false
            state.isLinkHandlingAllowed &&
                state.hostToStateMap[APP_LINK_HOST] == DomainVerificationUserState.DOMAIN_STATE_VERIFIED
        }.getOrDefault(false)
    }
}
