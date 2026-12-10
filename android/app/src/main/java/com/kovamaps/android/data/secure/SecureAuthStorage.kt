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
        store.put(KEY, json.encodeToString(UserSession.serializer(), session), durable = true)
    }

    override suspend fun loadSession(): UserSession? {
        migrateLegacy()
        val raw = store.get(KEY) ?: run {
            if (store.isStored(KEY)) throw java.io.IOException("The saved session is temporarily unavailable")
            return null
        }
        return runCatching { json.decodeFromString(UserSession.serializer(), raw) }
            .getOrElse { store.put(KEY, null); null }
    }

    override suspend fun deleteSession() {
        // The SDK must still clear its in-memory session if the disk write fails.
        clearDurably()
    }

    fun clearDurably(): Boolean {
        val sessionCleared = store.put(KEY, null, durable = true)
        val verifierCleared = store.put(SecureCodeVerifierCache.KEY, null, durable = true) &&
            store.put(SecureCodeVerifierCache.SAVED_AT, null, durable = true)
        val legacyCleared = legacy?.let { old ->
            val keys = legacyKeys(old)
            old.edit().apply { keys.forEach(::remove) }.commit()
        } ?: true
        return sessionCleared && verifierCleared && legacyCleared
    }

    private fun migrateLegacy() {
        val old = legacy ?: return
        val keys = legacyKeys(old)
        if (keys.isEmpty()) return
        val sessions = keys.filter { isSessionKey(it) }.mapNotNull { old.getString(it, null) }
        // A previous failed commit may have left the sealed value only in memory.
        val value = if (sessions.isEmpty()) null else store.get(KEY) ?: sessions.first()
        val moved = value == null || store.put(KEY, value, durable = true) || !store.canSeal()
        if (!moved || !old.edit().apply { keys.forEach(::remove) }.commit()) {
            throw java.io.IOException("The previous session could not be moved to secure storage")
        }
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
class SecureCodeVerifierCache(
    private val store: SecureStore,
    private val now: () -> Long = System::currentTimeMillis,
) : CodeVerifierCache {
    override suspend fun saveCodeVerifier(codeVerifier: String) {
        store.put(SAVED_AT, now().toString(), durable = true)
        store.put(KEY, codeVerifier, durable = true)
    }

    /**
     * The verifier while the sign-in it belongs to is fresh ([MAX_AGE_MS]). An abandoned one (the
     * person never came back from the browser) is removed instead of waiting for any code that
     * turns up later; one with no time or a time from the future counts as abandoned.
     */
    override suspend fun loadCodeVerifier(): String? {
        val verifier = store.get(KEY) ?: return null
        val savedAt = store.get(SAVED_AT)?.toLongOrNull()
        val age = savedAt?.let { now() - it }
        if (age == null || age !in 0..MAX_AGE_MS) {
            deleteCodeVerifier()
            return null
        }
        return verifier
    }

    override suspend fun deleteCodeVerifier() {
        store.put(KEY, null)
        store.put(SAVED_AT, null)
    }

    companion object {
        const val KEY = "auth.pkce_verifier"
        const val SAVED_AT = "auth.pkce_verifier_at"
        const val MAX_AGE_MS = 10 * 60_000L
    }
}
