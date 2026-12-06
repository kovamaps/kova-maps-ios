package com.kovamaps.android.data.sync

import com.kovamaps.android.data.AppConfig
import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.RecentSearch
import io.github.jan.supabase.SupabaseClient
import io.github.jan.supabase.auth.Auth
import io.github.jan.supabase.auth.FlowType
import io.github.jan.supabase.auth.MemoryCodeVerifierCache
import io.github.jan.supabase.auth.MemorySessionManager
import com.kovamaps.android.data.secure.SecureCodeVerifierCache
import com.kovamaps.android.data.secure.SecureSessionManager
import com.kovamaps.android.data.secure.SecureStore
import io.github.jan.supabase.auth.auth
import io.github.jan.supabase.auth.providers.Google
import io.github.jan.supabase.auth.status.SessionStatus
import io.github.jan.supabase.auth.user.UserInfo
import io.github.jan.supabase.createSupabaseClient
import io.github.jan.supabase.functions.Functions
import io.github.jan.supabase.postgrest.Postgrest
import io.github.jan.supabase.postgrest.from
import io.github.jan.supabase.postgrest.postgrest
import io.github.jan.supabase.postgrest.query.Columns
import io.github.jan.supabase.postgrest.query.Order
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

class SyncNotConfigured : Exception("Accounts are off: SUPABASE_URL / SUPABASE_ANON_KEY are not set.")

data class Account(val id: String, val email: String?, val displayName: String?, val provider: String?)

/**
 * The session the backend holds right now: who it is for, and [key], which names this one
 * sign-in. The key stays the same through every token refresh and is different after signing
 * out and in again, even as the same person.
 */
data class AuthSession(val account: Account, val key: String)

/**
 * The one file that knows a concrete backend exists: Supabase Auth for sign-in and the
 * `sync_snapshots` and `traffic_reports` tables from `supabase/schema.sql`.
 *
 * Sign-in is the browser PKCE flow: Supabase opens Google in a Custom Tab and comes back with a
 * one-time `code`, which only this install can redeem (it alone holds the verifier). The way
 * back is the verified App Link `https://app.kovamaps.com/auth/android` when Android has
 * verified it for this app, and `com.kovamaps.android://login-callback` otherwise; see
 * [AuthCallback] and docs/android-app-links.md. Both must be in the project's Auth redirect
 * allow-list. No Android OAuth client has to exist in Google Cloud for it to work.
 *
 * The session and the verifier are kept sealed by the Keystore ([SecureSessionManager]).
 *
 * Open, with the members its callers gate on open, so tests can answer for the server.
 */
open class SupabaseBackend(
    config: AppConfig,
    /** Sealed storage for the session and PKCE verifier. Without it nothing is written down: a sign-in lasts until the app closes. */
    secure: SecureStore? = null,
    /** The SDK's old plain-text settings file, to move an earlier build's session out of. */
    legacyPrefs: android.content.SharedPreferences? = null,
    /** Which way back from the browser this install can use right now. */
    private val redirectUrl: () -> String = { AuthCallback.CUSTOM_SCHEME_URL },
) {
    // If the SDK can't start (no session storage, a bad config), accounts switch off instead of the app crashing.
    val client: SupabaseClient? = projectUrl(config.supabaseUrl)?.takeIf { config.supabaseAnonKey.isNotBlank() }?.let { url -> runCatching {
        createSupabaseClient(url, config.supabaseAnonKey) {
            defaultSerializer = io.github.jan.supabase.serializer.KotlinXSerializer(Json {
                ignoreUnknownKeys = true
                explicitNulls = false
                encodeDefaults = true
            })
            install(Auth) {
                flowType = FlowType.PKCE
                scheme = AuthCallback.SCHEME
                host = AuthCallback.HOST
                if (secure != null) {
                    sessionManager = SecureSessionManager(secure, legacyPrefs)
                    codeVerifierCache = SecureCodeVerifierCache(secure)
                } else {
                    sessionManager = MemorySessionManager()
                    codeVerifierCache = MemoryCodeVerifierCache()
                }
            }
            install(Postgrest)
            install(Functions)
        }
    }.onFailure { android.util.Log.w("Kova", "Supabase disabled: ${it.message}") }.getOrNull() }

    open val isConfigured: Boolean get() = client != null

    open val sessionStatus: Flow<SessionStatus> get() = client?.auth?.sessionStatus ?: emptyFlow()

    open fun currentAccount(): Account? = currentSession()?.account

    /**
     * The session as the SDK holds it at this moment, not as its status flow last reported it:
     * the flow is heard a little later, on whoever collects it.
     */
    open fun currentSession(): AuthSession? {
        val session = client?.auth?.currentSessionOrNull() ?: return null
        val user = session.user ?: return null
        return AuthSession(user.toAccount(), sessionKey(session.accessToken, user.lastSignInAt?.toString()))
    }

    /** The signed-in user's bearer token for plain REST calls, or null when signed out. */
    open fun accessToken(): String? = client?.auth?.currentAccessTokenOrNull()

    /** After a server refused the token: a refreshed session's token, or null (signed out, or the refresh failed). */
    open suspend fun refreshAccessToken(): String? {
        val auth = client?.auth ?: return null
        if (auth.currentSessionOrNull() == null) return null
        return runCatching { auth.refreshCurrentSession(); auth.currentAccessTokenOrNull() }.getOrNull()
    }

    private fun UserInfo.toAccount(): Account {
        val meta = userMetadata
        return Account(
            id = id,
            email = email,
            displayName = meta?.get("full_name")?.toString()?.trim('"') ?: meta?.get("name")?.toString()?.trim('"'),
            provider = appMetadata?.get("provider")?.toString()?.trim('"'),
        )
    }

    suspend fun signInWithGoogle() {
        val client = client ?: throw SyncNotConfigured()
        client.auth.signInWith(Google, redirectUrl = redirectUrl())
    }

    /**
     * Finishes a sign-in from the link the browser came back with. Only the two exact callback
     * addresses are accepted ([AuthCallback.parse]); anything else is not ours and is left alone.
     * Returns whether the link was a sign-in callback at all.
     */
    open suspend fun completeSignIn(link: String): Boolean {
        val callback = AuthCallback.parse(link) ?: return false
        val client = client ?: return true
        when (callback) {
            is AuthCallback.Result.Code -> client.auth.exchangeCodeForSession(callback.code)
            is AuthCallback.Result.Failed -> {
                // The browser said no (cancelled, denied): the waiting verifier is spent.
                runCatching { client.auth.config.codeVerifierCache?.deleteCodeVerifier() }
                throw IllegalStateException(callback.message)
            }
        }
        return true
    }

    suspend fun signOut() {
        client?.auth?.signOut()
    }

    /**
     * Deletes the signed-in account with the `delete_my_account()` database function
     * (supabase/schema.sql): security definer, deletes only `auth.uid()`, executable by
     * `authenticated` alone; the sync snapshot and traffic reports go with it by cascade.
     * There is no `delete-account` Edge Function in the project (it answered 404), and an
     * Android sign-in has no Apple token to revoke, so the RPC is the whole job. Throws, leaving
     * the person signed in, if the server did not confirm the deletion.
     */
    open suspend fun deleteAccount() {
        val client = client ?: throw SyncNotConfigured()
        if (client.auth.currentSessionOrNull() == null) throw IllegalStateException("Sign in again to delete your account")
        client.postgrest.rpc("delete_my_account")
        runCatching { client.auth.signOut() }
    }

    // MARK: - Sync

    open suspend fun pull(accountId: String): SyncSnapshot {
        val client = client ?: throw SyncNotConfigured()
        val rows = client.from("sync_snapshots")
            .select(Columns.list("user_id", "favorites", "recents", "updated_at")) { filter { eq("user_id", accountId) }; limit(1) }
            .decodeList<SyncRow>()
        val row = rows.firstOrNull() ?: return SyncSnapshot.empty
        return SyncSnapshot(row.favorites, row.recents, row.updatedAt)
    }

    open suspend fun push(snapshot: SyncSnapshot, accountId: String) {
        val client = client ?: throw SyncNotConfigured()
        client.from("sync_snapshots").upsert(
            SyncRow(userId = accountId, favorites = snapshot.favorites, recents = snapshot.recents, updatedAt = snapshot.updatedAt),
        ) { onConflict = "user_id" }
    }

    // MARK: - Traffic reports

    /**
     * A report as the map reads it. Who filed it is not asked for: the app never needs another
     * person's account id, so it does not fetch one (the server can withhold the column
     * altogether). Whether a report is this person's own is known from the ids it filed.
     */
    @Serializable
    data class TrafficReportRow(
        val id: String? = null,
        val kind: String,
        val latitude: Double,
        val longitude: Double,
        @SerialName("created_at") val createdAt: String,
    )

    @Serializable
    private data class NewTrafficReport(
        @SerialName("user_id") val userId: String,
        val kind: String,
        val latitude: Double,
        val longitude: Double,
        @SerialName("created_at") val createdAt: String,
    )

    @Serializable
    private data class IdRow(val id: String)

    open suspend fun trafficReports(minLat: Double, maxLat: Double, minLng: Double, maxLng: Double, sinceIso: String): List<TrafficReportRow> {
        val client = client ?: throw SyncNotConfigured()
        return client.from("traffic_reports").select(Columns.list(*REPORT_COLUMNS)) {
            filter {
                gte("latitude", minLat); lte("latitude", maxLat)
                gte("longitude", minLng); lte("longitude", maxLng)
                gte("created_at", sinceIso)
            }
            order("created_at", Order.DESCENDING)
            limit(200)
        }.decodeList()
    }

    /** Files a report as the signed-in person and returns its id (null if the server did not say). */
    open suspend fun postTrafficReport(kind: String, latitude: Double, longitude: Double, createdAtIso: String): String? {
        val client = client ?: throw SyncNotConfigured()
        val userId = client.auth.currentUserOrNull()?.id ?: throw IllegalStateException("Sign in to report")
        return client.from("traffic_reports")
            .insert(NewTrafficReport(userId = userId, kind = kind, latitude = latitude, longitude = longitude, createdAt = createdAtIso)) {
                select(Columns.list("id"))
            }
            .decodeSingleOrNull<IdRow>()?.id
    }

    open suspend fun deleteTrafficReport(id: String) {
        val client = client ?: throw SyncNotConfigured()
        client.from("traffic_reports").delete { filter { eq("id", id) } }
    }

    open suspend fun flagTrafficReport(id: String) {
        val client = client ?: throw SyncNotConfigured()
        val userId = client.auth.currentUserOrNull()?.id ?: return
        client.from("traffic_report_flags").upsert(buildJsonObject { put("report_id", id); put("flagged_by", userId) }) { ignoreDuplicates = true }
    }

    @Serializable
    private data class SyncRow(
        @SerialName("user_id") val userId: String,
        val favorites: List<FavoritePlace> = emptyList(),
        val recents: List<RecentSearch> = emptyList(),
        @SerialName("updated_at") val updatedAt: String,
    )

    @Suppress("unused")
    private fun JsonObject.noop() = Unit

    companion object {
        /** The columns the map reads; never `user_id`. */
        val REPORT_COLUMNS = arrayOf("id", "kind", "latitude", "longitude", "created_at")

        /**
         * What names one sign-in. Supabase puts the session's own id in every access token it
         * issues for it (the `session_id` claim), refreshed tokens included. A token without
         * one falls back to when the user last signed in, which a refresh does not move either.
         */
        fun sessionKey(accessToken: String, lastSignInAt: String?): String {
            val claim = runCatching {
                val payload = accessToken.split('.').getOrNull(1) ?: return@runCatching null
                val text = String(java.util.Base64.getUrlDecoder().decode(payload), Charsets.UTF_8)
                ((Json.parseToJsonElement(text) as? JsonObject)?.get("session_id") as? kotlinx.serialization.json.JsonPrimitive)
                    ?.takeIf { it.isString }?.content?.takeIf { it.isNotBlank() }
            }.getOrNull()
            return claim?.let { "session:$it" } ?: "signed-in:${lastSignInAt.orEmpty()}"
        }

        /** Accepts a bare host, a full URL, or the mangled forms a config file can produce. */
        fun projectUrl(raw: String): String? {
            var host = raw.trim()
            for (prefix in listOf("https://", "http://", "https:", "http:")) {
                if (host.startsWith(prefix)) { host = host.removePrefix(prefix); break }
            }
            host = host.trim('/')
            if (host.isEmpty() || !host.contains('.') || host.contains(' ') || host.contains('$')) return null
            return "https://$host"
        }
    }
}
