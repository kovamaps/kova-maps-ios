package com.kovamaps.android.data.remote

import android.content.Context
import android.content.SharedPreferences
import com.kovamaps.android.data.secure.SecureStore
import com.kovamaps.android.data.AppConfig
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.sync.SupabaseBackend
import io.github.jan.supabase.auth.status.SessionStatus
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.transform
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * The contract's REST calls against the project's `/rest/v1`. Every request carries the public
 * anon key as `apikey`, and as the bearer token too unless someone is signed in.
 */
class SupabaseRemoteTransport(
    http: () -> HttpFetcher,
    backend: () -> SupabaseBackend,
    config: AppConfig,
) : RemoteTransport {
    // Built on the first request, not at app start.
    private val http by lazy(http)
    private val backend by lazy(backend)
    private val base: String? = SupabaseBackend.projectUrl(config.supabaseUrl)?.let { "$it/rest/v1" }
    private val anonKey = config.supabaseAnonKey

    // A Robolectric run builds the real app with the real keys; it must not check in with Tower.
    private val underTest = android.os.Build.FINGERPRINT == "robolectric"

    override val isConfigured: Boolean get() = base != null && anonKey.isNotBlank() && !underTest

    private fun headers(token: String?, vararg extra: Pair<String, String>): Map<String, String> =
        mapOf("apikey" to anonKey, "Authorization" to "Bearer ${token ?: anonKey}", "Accept" to "application/json") + extra

    /** The signed-in user's token with their id, or nulls: a token nobody can be named for is not used. */
    private fun session(): Pair<String?, String?> {
        val id = backend.currentAccount()?.id ?: return null to null
        val token = backend.accessToken() ?: return null to null
        return token to id
    }

    /**
     * Runs a request as the signed-in user, and once more with the anon key if that session is
     * rejected (an expired token must not cost the app its config). Returns the reply with the
     * id of the account it was finally made as (null for the anon key) and how many requests
     * were sent. With [maxAttempts] below two there is no second request: the rejection is thrown.
     */
    private suspend fun <T> asUserOrAnon(maxAttempts: Int = 2, request: suspend (Map<String, String>) -> T): Attempted<T> {
        val (token, accountId) = session()
        return try {
            Attempted(request(headers(token)), accountId, attempts = 1)
        } catch (e: HttpException) {
            if (token == null || e.code != 401 || maxAttempts < 2) throw e
            Attempted(request(headers(null)), null, attempts = 2)
        }
    }

    private class Attempted<T>(val reply: T, val accountId: String?, val attempts: Int)

    override suspend fun config(): String =
        asUserOrAnon { http.get("$base/app_config?select=key,value", it) }.reply

    override suspend fun messages(after: MessageCursor?, maxAttempts: Int): MessagesReply {
        // Ordered, with the id as a tie-break, so "oldest first" and the paging mean the same rows every time.
        // Later pages ask for the rows after the last one seen, by that same order, not for a
        // count of rows in: a count shifts when an earlier row expires between two requests.
        val page = "order=created_at.asc,id.asc&limit=${RemoteMessage.PAGE_SIZE}" + (after?.let { "&or=${afterFilter(it)}" } ?: "")
        val sent = asUserOrAnon(maxAttempts) { http.get("$base/app_messages?select=id,title,body,level,url,created_at&$page", it) }
        return MessagesReply(sent.reply, sent.accountId, sent.attempts)
    }

    /**
     * `(created_at, id) > (X, Y)` as PostgREST spells it. The values are quoted, since a
     * timestamp holds PostgREST's own separators (`.` and `:`), and percent-encoded, since
     * its `+` would otherwise arrive as a space.
     */
    private fun afterFilter(after: MessageCursor): String {
        val at = quoted(after.createdAt)
        return "(created_at.gt.$at,and(created_at.eq.$at,id.gt.${quoted(after.id)}))"
    }

    private fun quoted(value: String): String =
        "%22" + java.net.URLEncoder.encode(value, "UTF-8").replace("+", "%20") + "%22"

    /**
     * Set once Tower has said it has no `report_client_hour` (PostgREST's PGRST202: the
     * function is missing, its migration not applied). From then until the process ends the
     * check-in goes straight to `report_client`, without the offset.
     */
    @Volatile private var hourFunctionMissing = false

    override suspend fun report(report: ClientReport) {
        fun body(extended: Boolean, offset: Boolean) = buildJsonObject {
            put("install_id", report.installId)
            put("platform", RemoteConfig.PLATFORM)
            put("app_version", report.appVersion)
            report.build?.let { put("build", it) }
            report.osVersion?.let { put("os_version", it) }
            if (extended) {
                put("channel", report.channel)
                put("config_keys", JsonArray(report.configKeys.map(::JsonPrimitive)))
            }
            if (offset) put("utc_offset_minutes", report.utcOffsetMinutes)
        }.toString()
        asUserOrAnon<Unit> { headers ->
            if (!hourFunctionMissing) {
                try {
                    http.post("$base/rpc/report_client_hour", body(extended = true, offset = true), JSON, headers)
                    return@asUserOrAnon
                } catch (e: HttpException) {
                    if (!functionMissing(e)) throw e
                    hourFunctionMissing = true
                }
            }
            try {
                http.post("$base/rpc/report_client", body(extended = true, offset = false), JSON, headers)
            } catch (e: HttpException) {
                // A Tower that only knows the five documented arguments has no such function.
                if (e.code != 404) throw e
                http.post("$base/rpc/report_client", body(extended = false, offset = false), JSON, headers)
            }
        }
    }

    /** PostgREST's "no such function" (404, code PGRST202), as opposed to any other 404. */
    private fun functionMissing(e: HttpException): Boolean =
        e.code == 404 && runCatching {
            (kotlinx.serialization.json.Json.parseToJsonElement(e.body) as? kotlinx.serialization.json.JsonObject)
                ?.get("code")?.let { it as? JsonPrimitive }?.content == "PGRST202"
        }.getOrDefault(false)

    override fun accountId(): String? = backend.currentAccount()?.id

    override val accountChanges: Flow<String?>
        // Deferred: the backend is still only built by the first request, not by asking for this.
        get() = flow {
            emitAll(
                backend.sessionStatus.transform { status ->
                    when (status) {
                        is SessionStatus.Authenticated -> emit(backend.currentAccount()?.id)
                        is SessionStatus.NotAuthenticated -> emit(null)
                        // Still loading, or a refresh that failed: nobody has signed in or out.
                        else -> Unit
                    }
                }.distinctUntilChanged(),
            )
        }

    override suspend fun markRead(messageId: String, accountId: String) {
        // Signed out there is nobody to attribute the read to, and a read is never recorded for
        // anyone but the account the message was fetched for.
        val (token, current) = session()
        if (token == null || current != accountId) return
        val body = buildJsonObject {
            put("message_id", messageId)
            put("user_id", accountId)
        }.toString()
        try {
            http.post("$base/app_message_reads", body, JSON, headers(token, "Prefer" to "return=minimal"))
        } catch (e: HttpException) {
            // Already recorded.
            if (e.code != 409 && !e.body.contains("23505")) throw e
        }
    }

    private companion object {
        const val JSON = "application/json; charset=utf-8"
    }
}

/**
 * Tower state and the install id, sealed by the Keystore ([SecureStore]). Earlier builds kept
 * them in plain `kova_remote` SharedPreferences; what is found there is moved over once and the
 * old file emptied.
 */
class SecureRemoteStorage(private val store: SecureStore, legacy: SharedPreferences?) : RemoteStorage {
    init {
        val old = legacy?.all.orEmpty()
        if (old.isNotEmpty()) {
            old.forEach { (k, v) -> if (v is String && store.get(PREFIX + k) == null) store.put(PREFIX + k, v) }
            legacy?.edit()?.clear()?.apply()
        }
    }

    override fun get(key: String): String? = store.get(PREFIX + key)

    override fun put(key: String, value: String?) {
        store.put(PREFIX + key, value)
    }

    companion object {
        const val LEGACY_FILE = "kova_remote"
        private const val PREFIX = "remote."

        fun of(context: Context): SecureRemoteStorage = SecureRemoteStorage(
            SecureStore.of(context),
            context.applicationContext.getSharedPreferences(LEGACY_FILE, Context.MODE_PRIVATE),
        )
    }
}
