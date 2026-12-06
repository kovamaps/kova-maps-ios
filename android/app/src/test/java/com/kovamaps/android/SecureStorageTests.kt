package com.kovamaps.android

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.remote.SecureRemoteStorage
import com.kovamaps.android.data.secure.KeystoreBox
import com.kovamaps.android.data.secure.SecretBox
import com.kovamaps.android.data.secure.SecureCodeVerifierCache
import com.kovamaps.android.data.secure.SecureSessionManager
import com.kovamaps.android.data.secure.SecureStore
import com.kovamaps.android.data.sync.AuthCallback
import io.github.jan.supabase.auth.user.UserSession
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** The session, the PKCE verifier and Tower's state are sealed at rest; sign-in callbacks match exactly. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class SecureStorageTests {
    private val context: Context = ApplicationProvider.getApplicationContext()

    /** The same AES-GCM construction as [KeystoreBox], with a software key (Robolectric has no Keystore). */
    private class SoftwareBox(private val key: SecretKey = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()) : SecretBox {
        override fun seal(plain: ByteArray, label: String): ByteArray {
            val c = Cipher.getInstance("AES/GCM/NoPadding"); c.init(Cipher.ENCRYPT_MODE, key); c.updateAAD(label.toByteArray())
            return c.iv + c.doFinal(plain)
        }
        override fun open(sealed: ByteArray, label: String): ByteArray {
            val c = Cipher.getInstance("AES/GCM/NoPadding"); c.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, sealed, 0, 12)); c.updateAAD(label.toByteArray())
            return c.doFinal(sealed, 12, sealed.size - 12)
        }
    }

    private class BrokenBox : SecretBox {
        override fun seal(plain: ByteArray, label: String): ByteArray = throw java.security.KeyStoreException("no keystore")
        override fun open(sealed: ByteArray, label: String): ByteArray = throw java.security.KeyStoreException("no keystore")
    }

    private fun prefs(name: String) = context.getSharedPreferences(name, Context.MODE_PRIVATE).also { it.edit().clear().commit() }

    @Test fun valuesAreNotStoredInTheClear() {
        val file = prefs("secure-a")
        val store = SecureStore(file, SoftwareBox())
        assertTrue(store.put("auth.session", "refresh-token-SECRET"))
        val raw = file.all.values.joinToString()
        assertFalse("plain text on disk: $raw", raw.contains("SECRET"))
        assertEquals("refresh-token-SECRET", store.get("auth.session"))
    }

    /** A fresh store over the same file and key reads what the first wrote. */
    @Test fun aNewStoreWithTheSameKeyReadsItBack() {
        val file = prefs("secure-b")
        val box = SoftwareBox()
        SecureStore(file, box).put("k", "v")
        assertEquals("v", SecureStore(file, box).get("k"))
    }

    @Test fun aValueMovedToAnotherKeyDoesNotOpen() {
        val file = prefs("secure-c")
        val box = SoftwareBox()
        SecureStore(file, box).put("a", "secret")
        file.edit().putString("b", file.getString("a", null)).commit()
        assertNull(SecureStore(file, box).get("b"))
        assertFalse("an unreadable value is removed", file.contains("b"))
    }

    @Test fun aLostKeyReadsAsMissing() {
        val file = prefs("secure-d")
        SecureStore(file, SoftwareBox()).put("k", "v")
        assertNull(SecureStore(file, SoftwareBox()).get("k"))
    }

    /** No Keystore: nothing is written down in the clear, but the value holds until the app closes. */
    @Test fun withoutAKeystoreNothingIsPersisted() {
        val file = prefs("secure-e")
        val store = SecureStore(file, BrokenBox())
        assertFalse(store.put("remote.installId", "abc"))
        assertTrue(file.all.isEmpty())
        assertEquals("abc", store.get("remote.installId"))
        assertNull(SecureStore(file, BrokenBox()).get("remote.installId"))
    }

    @Test fun removingAKeyRemovesItFromDiskAndMemory() {
        val file = prefs("secure-f")
        val store = SecureStore(file, SoftwareBox())
        store.put("k", "v")
        store.put("k", null)
        assertNull(store.get("k"))
        assertFalse(file.contains("k"))
    }

    @Test fun towerStateMovesOutOfThePlainFile() {
        val legacy = prefs("kova_remote_test")
        legacy.edit().putString("installId", "0e1c2b3a-0000-4000-8000-000000000001").putString("config.v1", "[]").commit()
        val file = prefs("secure-g")
        val storage = SecureRemoteStorage(SecureStore(file, SoftwareBox()), legacy)
        assertEquals("0e1c2b3a-0000-4000-8000-000000000001", storage.get("installId"))
        assertEquals("[]", storage.get("config.v1"))
        assertTrue("the plain copy is emptied", legacy.all.isEmpty())
        assertFalse(file.all.values.joinToString().contains("0e1c2b3a"))
    }

    @Test fun anEarlierBuildsSessionIsMovedInAndThePlainCopyDeleted() = runTest {
        val legacy = prefs("legacy-session")
        val session = UserSession(accessToken = "header.payload.sig", refreshToken = "refresh-SECRET", expiresIn = 3600, tokenType = "bearer", user = null)
        val json = kotlinx.serialization.json.Json { encodeDefaults = true }
        // Where supabase-kt 3.0.3 wrote it: sb-<client url, '/' and '.' as '-'>-session.
        val sdkKey = SecureSessionManager.sdkSessionKey("https://project.supabase.co")
        assertEquals("sb-https:--project-supabase-co-session", sdkKey)
        legacy.edit().putString(sdkKey, json.encodeToString(UserSession.serializer(), session))
            .putString("sb-https:--project-supabase-co-supabase_code_verifier", "verifier")
            .putString(SecureSessionManager.LEGACY_SESSION_KEY, "older-unscoped").putString("unrelated", "kept").commit()
        val file = prefs("secure-h")
        val store = SecureStore(file, SoftwareBox())
        val manager = SecureSessionManager(store, legacy)
        val loaded = manager.loadSession()
        assertEquals("refresh-SECRET", loaded?.refreshToken)
        assertFalse(legacy.contains(sdkKey))
        assertFalse(legacy.contains("sb-https:--project-supabase-co-supabase_code_verifier"))
        assertFalse(legacy.contains(SecureSessionManager.LEGACY_SESSION_KEY))
        assertTrue("other keys in the shared file are left alone", legacy.contains("unrelated"))
        assertFalse(file.all.values.joinToString().contains("refresh-SECRET"))
        manager.deleteSession()
        assertNull(manager.loadSession())
    }

    @Test fun withoutAKeystoreTheOldSessionLastsThisRunButLeavesThePlainFile() = runTest {
        val legacy = prefs("legacy-session-2")
        val session = UserSession(accessToken = "a.b.c", refreshToken = "refresh-SECRET", expiresIn = 3600, tokenType = "bearer", user = null)
        legacy.edit().putString(SecureSessionManager.sdkSessionKey("https://p.supabase.co"), kotlinx.serialization.json.Json { encodeDefaults = true }.encodeToString(UserSession.serializer(), session)).commit()
        val manager = SecureSessionManager(SecureStore(prefs("secure-j"), BrokenBox()), legacy)
        assertEquals("refresh-SECRET", manager.loadSession()?.refreshToken)
        assertTrue("never kept in the clear", legacy.all.isEmpty())
    }

    @Test fun aFailedDiskWriteKeepsThePlainCopyForNextTime() = runTest {
        val legacy = prefs("legacy-session-3")
        val session = UserSession(accessToken = "a.b.c", refreshToken = "r", expiresIn = 3600, tokenType = "bearer", user = null)
        val key = SecureSessionManager.sdkSessionKey("https://p.supabase.co")
        legacy.edit().putString(key, kotlinx.serialization.json.Json { encodeDefaults = true }.encodeToString(UserSession.serializer(), session)).commit()
        // A disk that refuses every commit.
        val failing = object : android.content.SharedPreferences by prefs("secure-k") {
            override fun edit(): android.content.SharedPreferences.Editor = object : android.content.SharedPreferences.Editor {
                override fun putString(key: String?, value: String?) = this
                override fun putStringSet(key: String?, values: MutableSet<String>?) = this
                override fun putInt(key: String?, value: Int) = this
                override fun putLong(key: String?, value: Long) = this
                override fun putFloat(key: String?, value: Float) = this
                override fun putBoolean(key: String?, value: Boolean) = this
                override fun remove(key: String?) = this
                override fun clear() = this
                override fun commit(): Boolean = false
                override fun apply() = Unit
            }
        }
        val manager = SecureSessionManager(SecureStore(failing, SoftwareBox()), legacy)
        repeat(2) {
            assertTrue(runCatching { manager.loadSession() }.exceptionOrNull() is java.io.IOException)
            assertTrue("not deleted before the sealed copy is safe", legacy.contains(key))
        }
        assertFalse("failed durable deletion must be reported", manager.clearDurably())
    }

    @Test fun theVerifierIsSealedAndSpentOnDelete() = runTest {
        val file = prefs("secure-i")
        val cache = SecureCodeVerifierCache(SecureStore(file, SoftwareBox()))
        cache.saveCodeVerifier("pkce-verifier-SECRET")
        assertFalse(file.all.values.joinToString().contains("SECRET"))
        assertEquals("pkce-verifier-SECRET", cache.loadCodeVerifier())
        cache.deleteCodeVerifier()
        assertNull(cache.loadCodeVerifier())
    }

    // MARK: - Traffic reports

    @Test fun reportsAreReadWithoutAnyonesAccountId() {
        assertFalse(com.kovamaps.android.data.sync.SupabaseBackend.REPORT_COLUMNS.contains("user_id"))
        val row = kotlinx.serialization.json.Json { ignoreUnknownKeys = true }.decodeFromString(
            com.kovamaps.android.data.sync.SupabaseBackend.TrafficReportRow.serializer(),
            """{"id":"r-1","user_id":"someone-else","kind":"Hazard","latitude":40.7,"longitude":-74.0,"created_at":"2026-11-22T12:00:00Z"}""",
        )
        assertFalse("the row type has nowhere to keep it", row.toString().contains("someone-else"))
    }

    @Test fun filedReportsAreSealedPerAccountAndExpire() {
        val file = prefs("secure-reports")
        var now = 1_000_000_000L
        val box = SoftwareBox()
        val filed = com.kovamaps.android.data.reports.FiledReports.Sealed(SecureStore(file, box)) { now }
        filed.add("user-1", "r-1")
        filed.add("user-2", "r-2")
        assertEquals(setOf("r-1"), filed.ids("user-1"))
        assertFalse(file.all.values.joinToString().contains("r-1"))
        assertEquals("kept across launches", setOf("r-1"), com.kovamaps.android.data.reports.FiledReports.Sealed(SecureStore(file, box)) { now }.ids("user-1"))
        filed.remove("user-1", "r-1")
        assertTrue(filed.ids("user-1").isEmpty())
        now += 25 * 3_600_000L
        assertTrue("a day later it is forgotten", filed.ids("user-2").isEmpty())
    }

    // MARK: - Release build and account deletion

    @Test fun releaseBuildsStripVerboseDebugAndInfoLogs() {
        val rules = java.io.File("proguard-rules.pro").readText()
        val block = rules.substringAfter("-assumenosideeffects class android.util.Log {", "").substringBefore("}")
        for (level in listOf("v", "d", "i")) assertTrue("Log.$level stripped", block.contains("public static int $level(...);"))
        assertFalse("warnings and errors stay", block.contains(" e(") || block.contains(" w("))
        val gradle = java.io.File("build.gradle.kts").readText()
        assertTrue(gradle.contains("isMinifyEnabled = true"))
        assertFalse("no HTTP body logging in the app", gradle.contains("okhttp.logging"))
    }

    @Test fun deletingAnAccountWithoutABackendFailsLoudly() = runTest {
        val backend = com.kovamaps.android.data.sync.SupabaseBackend(com.kovamaps.android.data.AppConfig("", ""))
        try {
            backend.deleteAccount(com.kovamaps.android.data.sync.AuthSession(com.kovamaps.android.data.sync.Account("user-1", null, null, null), "k"))
            org.junit.Assert.fail("expected an error")
        } catch (e: com.kovamaps.android.data.sync.SyncNotConfigured) {
            // The sheet shows it and the person stays signed in.
        }
    }

    // MARK: - Sign-in callbacks

    @Test fun bothCallbacksAreAcceptedWithACode() {
        val code = "0b5d1c9e-3a1f-4a7e-9a55-6f7b1d2c3e4f"
        assertEquals(AuthCallback.Result.Code(code), AuthCallback.parse("com.kovamaps.android://login-callback?code=$code"))
        assertEquals(AuthCallback.Result.Code(code), AuthCallback.parse("https://app.kovamaps.com/auth/android?code=$code"))
        assertEquals(AuthCallback.Result.Code(code), AuthCallback.parse("https://APP.kovamaps.com/auth/android?code=$code"))
    }

    @Test fun onlyTheExactCallbackAddressesMatch() {
        val code = "code=0b5d1c9e-3a1f-4a7e-9a55-6f7b1d2c3e4f"
        listOf(
            "https://app.kovamaps.com/auth/android/extra?$code",
            "https://app.kovamaps.com/auth/androidx?$code",
            "https://app.kovamaps.com/auth/?$code",
            "https://app.kovamaps.com/?$code",
            "https://app.kovamaps.com:8443/auth/android?$code",
            "https://evil@app.kovamaps.com/auth/android?$code",
            "https://app.kovamaps.com.evil.com/auth/android?$code",
            "https://evil.com/auth/android?$code",
            "http://app.kovamaps.com/auth/android?$code",
            "https://app.kovamaps.com/auth/android?$code#access_token=x",
            "com.kovamaps.android://other?$code",
            "com.kovamaps.android://login-callback/extra?$code",
            "com.kovamaps.android://login-callback/?$code",
            "kova://login-callback?$code",
            "geo:0,0?q=x",
        ).forEach { assertNull(it, AuthCallback.parse(it)) }
    }

    @Test fun aCallbackWithoutAUsableCodeIsAFailureNotASession() {
        assertTrue(AuthCallback.parse("com.kovamaps.android://login-callback") is AuthCallback.Result.Failed)
        assertTrue(AuthCallback.parse("com.kovamaps.android://login-callback?code=short") is AuthCallback.Result.Failed)
        assertTrue(AuthCallback.parse("com.kovamaps.android://login-callback?code=aaaaaaaaaa&code=bbbbbbbbbb") is AuthCallback.Result.Failed)
        assertNull("not a well-formed link at all", AuthCallback.parse("com.kovamaps.android://login-callback?code=<script>"))
        val denied = AuthCallback.parse("https://app.kovamaps.com/auth/android?error=access_denied&error_description=User+cancelled")
        assertEquals("fixed wording: nothing the link carries is shown", AuthCallback.Result.Failed(AuthCallback.CANCELLED), denied)
    }

    @Test fun redirectFallsBackToTheCustomSchemeWhenTheAppLinkIsUnverified() {
        assertEquals(AuthCallback.CUSTOM_SCHEME_URL, AuthCallback.redirectUrl(context))
        assertNotEquals(AuthCallback.CUSTOM_SCHEME_URL, AuthCallback.APP_LINK_URL)
    }

    @Test fun theKeystoreBoxNamesItsKey() {
        assertEquals("kova.secure.v1", KeystoreBox.DEFAULT_ALIAS)
    }
}
