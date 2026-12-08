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
import io.ktor.client.plugins.HttpResponseValidator
import io.ktor.client.statement.bodyAsText
import io.ktor.client.statement.request
import io.ktor.http.HttpMethod
import io.ktor.http.encodedPath
import io.ktor.http.isSuccess
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.withContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

class SyncNotConfigured : Exception("Accounts are off: SUPABASE_URL / SUPABASE_ANON_KEY are not set."), com.kovamaps.android.data.net.ShownToPerson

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
    private val config: AppConfig,
    /** Sealed storage for the session and PKCE verifier. Without it nothing is written down: a sign-in lasts until the app closes. */
    secure: SecureStore? = null,
    /** The SDK's old plain-text settings file, to move an earlier build's session out of. */
    legacyPrefs: android.content.SharedPreferences? = null,
    /** Which way back from the browser this install can use right now. */
    private val redirectUrl: () -> String = { AuthCallback.CUSTOM_SCHEME_URL },
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    /** Tests only: answers the SDK's requests instead of the network. */
    httpEngine: io.ktor.client.engine.HttpClientEngine? = null,
) {
    /** Where the session is kept; read and cleared by this class itself, not only through the SDK. */
    private val sessions: io.github.jan.supabase.auth.SessionManager =
        if (secure != null) SecureSessionManager(secure, legacyPrefs) else MemorySessionManager()

    // If the SDK can't start (no session storage, a bad config), accounts switch off instead of the app crashing.
    @OptIn(io.github.jan.supabase.annotations.SupabaseInternal::class)

    val client: SupabaseClient? = projectUrl(config.supabaseUrl)?.takeIf { config.supabaseAnonKey.isNotBlank() }?.let { url -> runCatching {
        createSupabaseClient(url, config.supabaseAnonKey) {
            if (!com.kovamaps.android.BuildConfig.DEBUG) defaultLogLevel = io.github.jan.supabase.logging.LogLevel.NONE
            httpEngine?.let { this.httpEngine = it }
            defaultSerializer = io.github.jan.supabase.serializer.KotlinXSerializer(Json {
                ignoreUnknownKeys = true
                explicitNulls = false
                encodeDefaults = true
            })
            install(Auth) {
                flowType = FlowType.PKCE
                scheme = AuthCallback.SCHEME
                host = AuthCallback.HOST
                // The kept session is put back by [restoreSession], when the sync coordinator
                // says so, never by the SDK on its own at start: a sign-out or deletion cut
                // short last time is finished first, and an expired session is refreshed here
                // under [authLock] rather than by a retry loop of the SDK's that nothing here
                // could stop.
                autoLoadFromStorage = false
                alwaysAutoRefresh = false
                sessionManager = sessions
                codeVerifierCache = if (secure != null) SecureCodeVerifierCache(secure) else MemoryCodeVerifierCache()
            }
            // Postgrest's SDK exception drops SQLSTATE. Read the original response for sync writes.
            httpConfig {
                HttpResponseValidator {
                    validateResponse { response ->
                        val write = currentCoroutineContext()[SyncWriteRefusal]
                        val request = response.request
                        if (write != null && !response.status.isSuccess() &&
                            request.url.encodedPath == "/rest/v1/sync_snapshots" &&
                            (request.method == HttpMethod.Post || request.method == HttpMethod.Patch)
                        ) {
                            val body = response.bodyAsText()
                            val refusal = runCatching { syncErrorJson.decodeFromString<SyncErrorBody>(body) }.getOrNull()
                            write.error = when (refusal?.code) {
                                "40001", "23505" -> SyncConflict()
                                "23514" -> checkViolation(refusal.details)
                                else -> null
                            }
                        }
                    }
                }
            }
            install(Postgrest)
            install(Functions)
        }
    }.onFailure { android.util.Log.w("Kova", "Supabase disabled: ${it.javaClass.simpleName}") }.getOrNull() }

    open val isConfigured: Boolean get() = client != null

    open val sessionStatus: Flow<SessionStatus> get() = client?.auth?.sessionStatus ?: emptyFlow()

    open fun currentAccount(): Account? = currentSession()?.account

    /**
     * The session as the SDK holds it at this moment, not as its status flow last reported it:
     * the flow is heard a little later, on whoever collects it.
     */
    open fun currentSession(): AuthSession? = client?.auth?.currentSessionOrNull()?.let(::describe)

    private fun describe(session: io.github.jan.supabase.auth.user.UserSession): AuthSession? {
        val user = session.user ?: return null
        return AuthSession(user.toAccount(), sessionKey(session.accessToken, user.lastSignInAt?.toString()))
    }

    /**
     * Held for every change of session this app makes itself: finishing a sign-in, saving a
     * refreshed token, signing out, deleting. A refresh that comes back after someone else has
     * signed in is then checked against the session it was made for, and dropped, instead of
     * putting the earlier account back.
     */
    private val authLock = kotlinx.coroutines.sync.Mutex()

    /**
     * The account the session kept on this phone belongs to, read from storage, whether or not
     * it could be refreshed yet. What an offline launch may show the lists of.
     */
    open suspend fun storedAccountId(): String? =
        authLock.withLock { sessions.loadSession()?.user?.id }

    /** How [restoreSession] went. */
    sealed interface Restore {
        /** No session is kept (or it was refused for good and removed). */
        data object None : Restore
        /** The kept session is the SDK's again; its status says so. */
        data object Restored : Restore
        /** A session is kept for [account] but could not be refreshed (offline): nothing is the SDK's yet. */
        data class Offline(val account: Account) : Restore
    }

    /**
     * Puts the session kept on this phone back in the SDK. A session for an account in
     * [refused] (one whose removal is under way) is deleted instead. A session still valid is
     * imported as it is; an expired one is refreshed first, here, and imported only once that
     * worked. A refresh the server refuses removes the session; one that could not reach the
     * server leaves it kept and answers [Restore.Offline], for the caller to try again
     * ([expect]: only if the session kept is still that account's).
     */
    open suspend fun restoreSession(refused: Set<String> = emptySet(), expect: String? = null): Restore {
        val auth = client?.auth ?: return Restore.None
        return authLock.withLock {
            // Already the SDK's (signed in meanwhile): nothing to put back.
            if (auth.currentSessionOrNull() != null) return@withLock Restore.Restored
            val kept = sessions.loadSession() ?: return@withLock Restore.None
            val user = kept.user ?: run { deleteKept(); return@withLock Restore.None }
            if (user.id in refused) { deleteKept(); return@withLock Restore.None }
            if (expect != null && user.id != expect) return@withLock Restore.None
            val stillValid = kept.expiresAt > kotlinx.datetime.Clock.System.now() + RESTORE_MARGIN
            val session = if (stillValid) kept else try {
                auth.refreshSession(kept.refreshToken).let { if (it.user == null) it.copy(user = user) else it }
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: io.github.jan.supabase.exceptions.RestException) {
                if (!isRefreshRejected(e)) return@withLock Restore.Offline(user.toAccount())
                deleteKept()
                return@withLock Restore.None
            } catch (e: Exception) {
                return@withLock Restore.Offline(user.toAccount())
            }
            auth.importSession(session, autoRefresh = false, source = io.github.jan.supabase.auth.status.SessionSource.Storage)
            scheduleRefresh(session)
            Restore.Restored
        }
    }

    /** Only a successful disk write lets the coordinator retire a removal marker. */
    private suspend fun deleteKept() {
        val manager = sessions
        if (manager is SecureSessionManager) {
            if (!manager.clearDurably()) throw CredentialsKept()
        } else {
            manager.deleteSession()
        }
    }

    private fun isRefreshRejected(e: io.github.jan.supabase.exceptions.RestException): Boolean =
        e.statusCode in setOf(400, 401, 403)

    private var scheduledRefresh: Job? = null

    /** Scheduled and proxy-triggered refreshes go through the same guarded import. */
    private fun scheduleRefresh(session: io.github.jan.supabase.auth.user.UserSession) {
        scheduledRefresh?.cancel()
        scheduledRefresh = scope.launch {
            val refreshIn = (session.expiresAt - kotlinx.datetime.Clock.System.now() - RESTORE_MARGIN).inWholeMilliseconds
            delay(refreshIn.coerceAtLeast(1_000))
            var backoff = 5_000L
            while (accessToken() == session.accessToken) {
                if (refreshAccessToken(session.accessToken) != null) break
                delay(backoff)
                backoff = (backoff * 2).coerceAtMost(60_000)
            }
        }
    }

    /** The session could not be removed from this phone's storage. */
    class CredentialsKept : java.io.IOException("The session could not be removed from this phone. Try again."), com.kovamaps.android.data.net.ShownToPerson

    /** The signed-in user's bearer token for plain REST calls, or null when signed out. */
    open fun accessToken(): String? = client?.auth?.currentAccessTokenOrNull()

    /**
     * After a server refused [rejected]: a refreshed token for the same sign-in, or null (signed
     * out, someone else's session is held now, or the refresh failed). Never another session's
     * token: a request made for one account is not retried as the next.
     */
    open suspend fun refreshAccessToken(rejected: String): String? {
        val auth = client?.auth ?: return null
        // One refresh at a time: several calls refused together share it rather than each
        // spending the same refresh token.
        return refreshLock.withLock {
            val now = auth.currentSessionOrNull() ?: return@withLock null
            // Already refreshed by someone else: that token, only if it is the same sign-in.
            if (now.accessToken != rejected) return@withLock now.accessToken.takeIf { sameSignIn(it, rejected) }
            // Fetched without being saved, then saved only if the session it was made for is
            // still the one held: someone may have signed in while it was on its way.
            val fresh = try {
                auth.refreshSession(now.refreshToken)
            } catch (e: CancellationException) {
                throw e
            } catch (e: io.github.jan.supabase.exceptions.RestException) {
                if (isRefreshRejected(e)) authLock.withLock {
                    if (auth.currentSessionOrNull()?.refreshToken == now.refreshToken) auth.clearSession()
                }
                return@withLock null
            } catch (_: Exception) {
                return@withLock null
            }
            authLock.withLock {
                val still = auth.currentSessionOrNull()
                if (still?.refreshToken != now.refreshToken) return@withLock null
                val updated = if (fresh.user == null) fresh.copy(user = now.user) else fresh
                if (updated.user?.id != now.user?.id) return@withLock null
                auth.importSession(updated, autoRefresh = false)
                scheduleRefresh(updated)
                updated.accessToken
            }
        }
    }

    private val refreshLock = kotlinx.coroutines.sync.Mutex()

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
        authLock.withLock { client.auth.signInWith(Google, redirectUrl = redirectUrl()) }
    }

    /**
     * Finishes a sign-in from the link the browser came back with. Only the two exact callback
     * addresses are accepted ([AuthCallback.parse]); anything else is not ours and is left alone.
     * Returns whether the link was a sign-in callback at all.
     */
    open suspend fun completeSignIn(link: String): Boolean {
        val callback = AuthCallback.parse(link) ?: return false
        val client = client ?: return true
        authLock.withLock {
            // A callback queued behind sign-out must recheck the verifier inside the lock.
            if (client.auth.codeVerifierCache.loadCodeVerifier() == null) return@withLock
            when (callback) {
                is AuthCallback.Result.Code -> {
                    val session = client.auth.exchangeCodeForSession(callback.code, saveSession = false)
                    client.auth.importSession(session, autoRefresh = false)
                    scheduleRefresh(session)
                }
                is AuthCallback.Result.Failed -> throw IllegalStateException(callback.message)
            }
        }
        return true
    }

    /**
     * Signs out on this phone whatever the server says. The logout call is made (briefly) so the
     * refresh token is revoked when the server can be reached; the session and any waiting PKCE
     * verifier are then removed locally even if it failed, and the automatic refresh is stopped
     * first so a refresh in the air cannot save the session back.
     */
    open suspend fun signOut() {
        val auth = client?.auth ?: return
        authLock.withLock { signOutHeld(auth) }
    }

    private suspend fun signOutHeld(auth: Auth) {
        scheduledRefresh?.cancel()
        try {
            if (auth.currentSessionOrNull() != null) {
                kotlinx.coroutines.withTimeoutOrNull(SIGN_OUT_CALL_MILLIS) { runCatching { auth.signOut(io.github.jan.supabase.auth.SignOutScope.LOCAL) } }
            }
        } finally {
            kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) {
                runCatching { auth.clearSession() }
                runCatching { auth.codeVerifierCache.deleteCodeVerifier() }
                // Gone from storage too, whether or not the SDK held it (an offline launch
                // keeps it only on disk); throws if it is still there, so the caller keeps its
                // note that this account must leave and tries again.
                deleteKept()
            }
        }
    }

    /**
     * Deletes the signed-in account with the `delete_my_account()` database function
     * (supabase/schema.sql): security definer, deletes only `auth.uid()`, executable by
     * `authenticated` alone; the sync snapshot and traffic reports go with it by cascade.
     * There is no `delete-account` Edge Function in the project (it answered 404), and an
     * Android sign-in has no Apple token to revoke, so the RPC is the whole job. Throws, leaving
     * the person signed in, if the server did not confirm the deletion.
     */
    open suspend fun deleteAccount(confirmed: AuthSession) {
        val client = client ?: throw SyncNotConfigured()
        val base = projectUrl(config.supabaseUrl) ?: throw SyncNotConfigured()
        authLock.withLock {
            // One reading of the session, and the call made with that reading's own token: the
            // token cannot be another session's, whatever the SDK does meanwhile.
            val held = client.auth.currentSessionOrNull() ?: throw IllegalStateException("Sign in again to delete your account")
            if (describe(held) != confirmed) throw StaleSession()
            callDeleteMyAccount(base, held.accessToken)
            // The account is gone on the server; its session only has to leave the phone.
            scheduledRefresh?.cancel()
            client.auth.clearSession()
            deleteKept()
        }
    }

    class DeletionRefused(code: Int) : IllegalStateException("The server refused the account deletion ($code)."), com.kovamaps.android.data.net.ShownToPerson

    /** The session is no longer the one a confirmation was given for. */
    class StaleSession : IllegalStateException("You're signed in to a different session now. Nothing was deleted."), com.kovamaps.android.data.net.ShownToPerson

    /** `POST /rest/v1/rpc/delete_my_account` with exactly [bearer]; throws unless the server says it did it. */
    private suspend fun callDeleteMyAccount(base: String, bearer: String) = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
        val connection = java.net.URL("$base/rest/v1/rpc/delete_my_account").openConnection() as java.net.HttpURLConnection
        try {
            connection.requestMethod = "POST"
            connection.instanceFollowRedirects = false
            connection.connectTimeout = 15_000
            connection.readTimeout = 30_000
            connection.doOutput = true
            connection.setRequestProperty("apikey", config.supabaseAnonKey)
            connection.setRequestProperty("Authorization", "Bearer $bearer")
            connection.setRequestProperty("Content-Type", "application/json")
            connection.outputStream.use { it.write("{}".toByteArray()) }
            val code = connection.responseCode
            if (code in 400..499 && code != 408) throw DeletionRefused(code)
            if (code !in 200..299) throw java.io.IOException("The server did not confirm the deletion")
        } finally {
            connection.disconnect()
        }
    }

    // MARK: - Sync

    open suspend fun pull(accountId: String): SyncSnapshot {
        val client = client ?: throw SyncNotConfigured()
        val rows = client.from("sync_snapshots")
            .select(Columns.list("user_id", "favorites", "recents", "updated_at", "version")) {
                filter { eq("user_id", accountId) }
                limit(1)
            }.decodeList<SyncRow>()
        val row = rows.firstOrNull() ?: return SyncSnapshot.empty
        return SyncSnapshot(row.favorites, row.recents, row.updatedAt, version = requireNotNull(row.version))
    }

    /**
     * Writes [snapshot] only over the copy it was merged against, [pulled]: the row whose
     * database-issued `version` the pull saw,
     * or no row at all when the pull found none. Anything else on the server now (another device
     * wrote meanwhile) is a [SyncConflict], never overwritten.
     */
    open suspend fun push(snapshot: SyncSnapshot, accountId: String, pulled: SyncSnapshot) {
        val client = client ?: throw SyncNotConfigured()
        val version = pulled.version
        val refusal = SyncWriteRefusal()
        try {
            withContext(refusal) {
                if (version == null) {
                    // Insert only: a row that appeared since the pull fails on the key (23505).
                    client.from("sync_snapshots").insert(
                        SyncRow(userId = accountId, favorites = snapshot.favorites, recents = snapshot.recents, updatedAt = snapshot.updatedAt),
                    ) { select(Columns.list("user_id")) }
                } else {
                    val written = client.from("sync_snapshots").update(
                        SyncUpdate(favorites = snapshot.favorites, recents = snapshot.recents, updatedAt = snapshot.updatedAt),
                    ) {
                        select(Columns.list("user_id"))
                        filter {
                            eq("user_id", accountId)
                            eq("version", version)
                        }
                    }.decodeList<UserIdRow>()
                    if (written.isEmpty()) throw SyncConflict()
                }
            }
        } catch (e: io.github.jan.supabase.exceptions.RestException) {
            throw refusal.error ?: syncRefusal(e) ?: e
        }
    }

    /** The server kept a newer copy than the one this push was merged against (SQLSTATE 40001). */
    class SyncConflict : java.io.IOException("Your places changed on another device. Syncing again."), com.kovamaps.android.data.net.ShownToPerson

    /** The push was stamped more than 5 minutes ahead of the server's clock (SQLSTATE 23514). */
    class ClockAhead(val serverTime: String) : IllegalStateException(
        "Your phone's clock is ahead of the real time, so your places can't sync. Set the date and time to automatic.",
    ), com.kovamaps.android.data.net.ShownToPerson

    class SnapshotRejected : IllegalStateException(
        "The server rejected these places. The saved data may be too large.",
    ), com.kovamaps.android.data.net.ShownToPerson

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
    private data class SyncUpdate(
        val favorites: List<FavoritePlace>,
        val recents: List<com.kovamaps.android.data.model.RecentSearch>,
        @SerialName("updated_at") val updatedAt: String,
    )

    @Serializable
    private data class UserIdRow(@SerialName("user_id") val userId: String)

    @OptIn(kotlinx.serialization.ExperimentalSerializationApi::class)
    @Serializable
    private data class SyncRow(
        @SerialName("user_id") val userId: String,
        val favorites: List<FavoritePlace> = emptyList(),
        val recents: List<RecentSearch> = emptyList(),
        @SerialName("updated_at") val updatedAt: String,
        /** Read only: the database issues it. Never sent. */
        @kotlinx.serialization.EncodeDefault(kotlinx.serialization.EncodeDefault.Mode.NEVER) val version: Long? = null,
    )

    @Suppress("unused")
    private fun JsonObject.noop() = Unit

    companion object {
        /** How long signing out waits on the server's logout before going ahead locally. */
        const val SIGN_OUT_CALL_MILLIS = 5_000L
        /** A kept session this close to expiring is refreshed before it is put back. */
        val RESTORE_MARGIN = kotlin.time.Duration.parse("30s")

        /** A claim of a JWT access token, or null. */
        private fun claim(token: String, name: String): String? = runCatching {
            val payload = token.split('.').getOrNull(1) ?: return@runCatching null
            val text = String(java.util.Base64.getUrlDecoder().decode(payload), Charsets.UTF_8)
            ((Json.parseToJsonElement(text) as? JsonObject)?.get(name) as? kotlinx.serialization.json.JsonPrimitive)
                ?.takeIf { it.isString }?.content?.takeIf { it.isNotBlank() }
        }.getOrNull()

        /** A subject alone cannot distinguish repeated sign-ins. */
        fun sameSignIn(a: String, b: String): Boolean {
            val session = claim(a, "session_id") ?: return false
            val user = claim(a, "sub") ?: return false
            return session == claim(b, "session_id") && user == claim(b, "sub")
        }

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

/**
 * The `sync_snapshots` trigger's refusals, by SQLSTATE where the SDK passes it on and by the
 * trigger's own wording where it does not (supabase-kt 3.0 keeps the message, not the code).
 */
internal fun syncRefusal(e: io.github.jan.supabase.exceptions.RestException): Exception? {
    val text = listOfNotNull(e.error, e.description, e.message).joinToString(" ")
    return when {
        "40001" in text || "stale snapshot" in text -> SupabaseBackend.SyncConflict()
        // The insert of a first copy lost to another device's: same as a conflict.
        "23505" in text || "duplicate key" in text -> SupabaseBackend.SyncConflict()
        "23514" in text || "updated_at is in the future" in text -> checkViolation(e.description)
        else -> null
    }
}


private class SyncWriteRefusal : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<SyncWriteRefusal>
    var error: Exception? = null
}

private val syncErrorJson = Json { ignoreUnknownKeys = true }

@Serializable
private data class SyncErrorBody(val code: String? = null, val details: String? = null)

private fun checkViolation(details: String?): Exception {
    val time = details?.let { Regex("""server_time=(\S+)""").find(it)?.groupValues?.get(1) }
    return if (SyncSnapshot.retryStamp(time, SyncSnapshot.empty.updatedAt) != null) {
        SupabaseBackend.ClockAhead(checkNotNull(time))
    } else SupabaseBackend.SnapshotRejected()
}
