package com.kovamaps.android.data.secure

import android.content.SharedPreferences
import io.github.jan.supabase.auth.CodeVerifierCache
import io.github.jan.supabase.auth.SessionManager
import io.github.jan.supabase.auth.user.UserSession
import kotlinx.serialization.json.Json

/**
 * Where Supabase keeps the signed-in session (access and refresh token): sealed by the
 * Keystore through [SecureStore], instead of the SDK's default plain SharedPreferences.
 *
 * A session the SDK saved in plain text by an earlier build (`<package>_preferences`, key
 * `session`) is moved in on the first load and the plain copy deleted, so updating the app
 * does not sign anyone out.
 */
class SecureSessionManager(
    private val store: SecureStore,
    private val legacy: SharedPreferences?,
) : SessionManager {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

    override suspend fun saveSession(session: UserSession) {
        store.put(KEY, json.encodeToString(UserSession.serializer(), session))
    }

    override suspend fun loadSession(): UserSession? {
        migrateLegacy()
        val raw = store.get(KEY) ?: return null
        return runCatching { json.decodeFromString(UserSession.serializer(), raw) }
            .getOrElse { store.put(KEY, null); null }
    }

    override suspend fun deleteSession() {
        store.put(KEY, null)
        legacy?.edit()?.remove(LEGACY_SESSION_KEY)?.apply()
    }

    private fun migrateLegacy() {
        val old = legacy ?: return
        val raw = old.getString(LEGACY_SESSION_KEY, null)
        if (raw != null && store.get(KEY) == null) store.put(KEY, raw)
        if (old.contains(LEGACY_SESSION_KEY) || old.contains(LEGACY_VERIFIER_KEY)) {
            old.edit().remove(LEGACY_SESSION_KEY).remove(LEGACY_VERIFIER_KEY).apply()
        }
    }

    companion object {
        const val KEY = "auth.session"
        /** multiplatform-settings' default file and supabase-kt 3.0's keys in it. */
        fun legacyFile(packageName: String) = "${packageName}_preferences"
        const val LEGACY_SESSION_KEY = "session"
        const val LEGACY_VERIFIER_KEY = "supabase_code_verifier"
    }
}

/**
 * The PKCE code verifier, kept from the moment the browser opens until the code comes back.
 * It has to survive the app being killed while the person is in the browser, so it is stored,
 * and since whoever holds it can redeem an intercepted code, it is stored sealed.
 */
class SecureCodeVerifierCache(private val store: SecureStore) : CodeVerifierCache {
    override suspend fun saveCodeVerifier(codeVerifier: String) {
        store.put(KEY, codeVerifier)
    }

    override suspend fun loadCodeVerifier(): String? = store.get(KEY)

    override suspend fun deleteCodeVerifier() {
        store.put(KEY, null)
    }

    companion object {
        const val KEY = "auth.pkce_verifier"
    }
}
