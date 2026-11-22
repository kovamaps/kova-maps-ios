package com.kovamaps.android.data.remote

import android.content.Context
import com.kovamaps.android.data.AppConfig
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.sync.SupabaseBackend
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * The contract's REST calls against the project's `/rest/v1`. Every request carries the public
 * anon key as `apikey`, and as the bearer token too unless someone is signed in.
 */
class SupabaseRemoteTransport(
    http: () -> Http,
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

    /**
     * Runs a request as the signed-in user, and once more with the anon key if that session is
     * rejected (an expired token must not cost the app its config).
     */
    private suspend fun <T> asUserOrAnon(request: suspend (Map<String, String>) -> T): T {
        val token = backend.accessToken()
        return try {
            request(headers(token))
        } catch (e: HttpException) {
            if (token == null || e.code != 401) throw e
            request(headers(null))
        }
    }

    override suspend fun config(): String =
        asUserOrAnon { http.get("$base/app_config?select=key,value", it) }

    override suspend fun messages(): String =
        asUserOrAnon { http.get("$base/app_messages?select=id,title,body,level,url,created_at&limit=20", it) }

    override suspend fun report(report: ClientReport) {
        fun body(extended: Boolean) = buildJsonObject {
            put("install_id", report.installId)
            put("platform", RemoteConfig.PLATFORM)
            put("app_version", report.appVersion)
            report.build?.let { put("build", it) }
            report.osVersion?.let { put("os_version", it) }
            if (extended) {
                put("channel", report.channel)
                put("config_keys", JsonArray(report.configKeys.map(::JsonPrimitive)))
            }
        }.toString()
        asUserOrAnon { headers ->
            try {
                http.postJson("$base/rpc/report_client", body(extended = true), headers)
            } catch (e: HttpException) {
                // A Tower that only knows the five documented arguments has no such function.
                if (e.code != 404) throw e
                http.postJson("$base/rpc/report_client", body(extended = false), headers)
            }
        }
    }

    override suspend fun markRead(messageId: String) {
        // Signed out there is nobody to attribute the read to; the device's own list is all there is.
        val userId = backend.currentAccount()?.id ?: return
        val token = backend.accessToken() ?: return
        val body = buildJsonObject {
            put("message_id", messageId)
            put("user_id", userId)
        }.toString()
        try {
            http.postJson("$base/app_message_reads", body, headers(token, "Prefer" to "return=minimal"))
        } catch (e: HttpException) {
            // Already recorded.
            if (e.code != 409 && !e.body.contains("23505")) throw e
        }
    }
}

class PrefsRemoteStorage(context: Context) : RemoteStorage {
    private val prefs = context.applicationContext.getSharedPreferences("kova_remote", Context.MODE_PRIVATE)

    override fun get(key: String): String? = prefs.getString(key, null)

    override fun put(key: String, value: String?) {
        prefs.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply()
    }
}
