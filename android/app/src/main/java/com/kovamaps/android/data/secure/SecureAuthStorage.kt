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
 * A session the SDK saved in plain text by an earlier build is moved in on the first load and
 * the plain copy deleted, so updating the app does not sign anyone out. supabase-kt 3.0 keeps it
 * in multiplatform-settings' default file (`<package>_preferences`) under
 * `sb-<project url, '/' and '.' as '-'>-session` (older versions used `session`); any key of
 * either shape is taken, and the PKCE verifier keys next to it are removed. The plain copy is
 * deleted only once the sealed copy is on disk, or when nothing can be sealed on this phone at
 * all (no Keystore), so a session is never kept in the clear.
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
        store.put(KEY, null, durable = true)
        legacy?.let { old -> legacyKeys(old).takeIf { it.isNotEmpty() }?.let { keys -> old.edit().apply { keys.forEach(::remove) }.commit() } }
    }

    private fun migrateLegacy() {
        val old = legacy ?: return
        val keys = legacyKeys(old)
        if (keys.isEmpty()) return
        val sessions = keys.filter { isSessionKey(it) }.mapNotNull { old.getString(it, null) }
        val moved = when {
            store.get(KEY) != null -> true
            sessions.isEmpty() -> true
            // The newest-shaped key first: that is what supabase-kt 3.0 wrote.
            else -> store.put(KEY, sessions.first(), durable = true) || !store.canSeal()
        }
        if (moved) old.edit().apply { keys.forEach(::remove) }.commit()
    }

    companion object {
        const val KEY = "auth.session"
        /** multiplatform-settings' default file. */
        fun legacyFile(packageName: String) = "${packageName}_preferences"
        const val LEGACY_SESSION_KEY = "session"
        const val LEGACY_VERIFIER_KEY = "supabase_code_verifier"

        fun isSessionKey(key: String) = key == LEGACY_SESSION_KEY || (key.startsWith("sb-") && key.endsWith("-session"))
        fun isVerifierKey(key: String) = key == LEGACY_VERIFIER_KEY || (key.startsWith("sb-") && key.endsWith("-supabase_code_verifier"))

        /** The SDK's plain-text keys in [prefs], project-scoped ones (sorted first) and the old unscoped ones. */
        fun legacyKeys(prefs: SharedPreferences): List<String> =
            prefs.all.keys.filter { isSessionKey(it) || isVerifierKey(it) }.sortedBy { if (it.startsWith("sb-")) 0 else 1 }

        /** supabase-kt 3.0's own key for [supabaseUrl] as the client holds it. */
        fun sdkSessionKey(supabaseUrl: String) = "sb-" + supabaseUrl.removeSuffix("/").replace('/', '-').replace('.', '-') + "-session"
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
