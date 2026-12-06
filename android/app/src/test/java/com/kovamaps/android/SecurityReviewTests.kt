package com.kovamaps.android

import android.content.Intent
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.AppConfig
import com.kovamaps.android.data.gemini.GeminiClient
import com.kovamaps.android.data.gemini.KovaAssistant
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.GoogleProxy
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.net.SafeErrors
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.routes.RoutesService
import com.kovamaps.android.data.secure.SecretBox
import com.kovamaps.android.data.secure.SecureCodeVerifierCache
import com.kovamaps.android.data.secure.SecureStore
import com.kovamaps.android.data.store.LocalStore
import com.kovamaps.android.data.sync.SupabaseBackend
import com.kovamaps.android.widget.WidgetDirectionsActivity
import io.github.jan.supabase.auth.auth
import io.github.jan.supabase.exceptions.RestException
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.w3c.dom.Element

/** Review round 3: error text, assistant proposals, incoming intents, sign-in callbacks, build outputs. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class SecurityReviewTests {
    private val context get() = ApplicationProvider.getApplicationContext<android.app.Application>()

    private val jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyLTEiLCJyb2xlIjoiYXV0aGVudGljYXRlZCJ9.c2lnbmF0dXJl"
    private val leaky = "URL: https://p.supabase.co/rest/v1/sync_snapshots?select=*\nHeaders: [Authorization=[Bearer $jwt], apikey=[sb_publishable_abc123]]"

    // MARK: - Error text

    @Test fun aRestExceptionCarryingTheAuthorizationHeaderNeverReachesTheScreen() {
        val e = RestException("invalid_jwt", leaky, 401, leaky)
        val shown = SafeErrors.text(e, "Sync failed")
        assertFalse(shown, shown.contains("Bearer"))
        assertFalse(shown, shown.contains("eyJ"))
        assertFalse(shown, shown.contains("apikey"))
        assertEquals("Your session has expired. Sign in again.", shown)
        assertEquals("Sync failed (418)", SafeErrors.text(RestException("x", leaky, 418, leaky), "Sync failed"))
        assertEquals("Sync failed", SafeErrors.text(IllegalStateException(leaky), "Sync failed"))
    }

    @Test fun scrubRemovesTokensKeysAndCodes() {
        val text = SafeErrors.scrub("$leaky x-kova-install: 1234 https://h/p?key=AIzaSyA123&code=abcdef12&q=ok")
        for (secret in listOf(jwt, "sb_publishable_abc123", "AIzaSyA123", "abcdef12", "1234")) {
            assertFalse("$secret in $text", text.contains(secret))
        }
        assertTrue(text.contains("q=ok"))
    }

    // MARK: - Ask Kova proposals

    /** Gemini through a fake proxy: [calls] first (a function call), then a plain answer. */
    private inner class Scripted(private val call: String) : HttpFetcher {
        val bodies = java.util.concurrent.CopyOnWriteArrayList<String>()
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = error("GET")
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
            bodies += body
            return if (bodies.size == 1) """{"candidates":[{"content":{"role":"model","parts":[{"functionCall":$call}]},"finishReason":"STOP"}]}"""
            else """{"candidates":[{"content":{"role":"model","parts":[{"text":"Tap Add to save it."}]},"finishReason":"STOP"}]}"""
        }
    }

    private suspend fun assistantWith(fetcher: HttpFetcher): Pair<KovaAssistant, LocalStore> {
        val http = Http(context)
        val proxy = GoogleProxy(fetcher, "project.supabase.co", "anon")
        val store = LocalStore(context, kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.Unconfined),
            androidx.datastore.preferences.core.PreferenceDataStoreFactory.create { File.createTempFile("kova-r3", ".preferences_pb").also { it.delete() } })
        store.switchTo(null)
        return KovaAssistant(GeminiClient(http, proxy, models = listOf("m")), PlacesService(http, proxy, File(context.cacheDir, "p3")), RoutesService(http, proxy), store) to store
    }

    @Test fun saveFavoriteOnlyProposesAndSavesOnTheTap() = runTest {
        val fake = Scripted("""{"name":"save_favorite","args":{"name":"Joe's","latitude":40.7,"longitude":-74.0}}""")
        val (a, store) = assistantWith(fake)
        val seen = java.util.concurrent.CopyOnWriteArrayList<KovaAssistant.Action>()
        val collecting = launch(kotlinx.coroutines.Dispatchers.Unconfined) { a.actions.collect { seen += it } }
        a.send("save Joe's")
        collecting.cancel()
        val proposal = seen.filterIsInstance<KovaAssistant.Action.ConfirmFavorite>().single()
        assertTrue("nothing saved before the tap", store.favorites.value.none { it.title == "Joe's" })
        assertTrue("the model is told it waits: ${fake.bodies[1]}", fake.bodies[1].contains("awaiting_user_confirmation"))
        assertTrue(a.saveConfirmed(proposal))
        assertTrue(store.favorites.value.any { it.title == "Joe's" })
    }

    @Test fun aFavoriteProposalFromAnEndedConversationSavesNothing() = runTest {
        val fake = Scripted("""{"name":"save_favorite","args":{"name":"Joe's","latitude":40.7,"longitude":-74.0}}""")
        val (a, store) = assistantWith(fake)
        val seen = java.util.concurrent.CopyOnWriteArrayList<KovaAssistant.Action>()
        val collecting = launch(kotlinx.coroutines.Dispatchers.Unconfined) { a.actions.collect { seen += it } }
        a.send("save Joe's")
        collecting.cancel()
        a.reset()
        shadowOf(android.os.Looper.getMainLooper()).idle()
        assertFalse(a.saveConfirmed(seen.filterIsInstance<KovaAssistant.Action.ConfirmFavorite>().single()))
        assertTrue(store.favorites.value.none { it.title == "Joe's" })
    }

    @Test fun theSystemInstructionMarksThirdPartyTextAsData() = runTest {
        val fake = Scripted("""{"name":"list_favorites","args":{}}""")
        val (a, _) = assistantWith(fake)
        a.send("hi")
        val system = Json.parseToJsonElement(fake.bodies.first()).jsonObject["system_instruction"].toString()
        assertTrue(system, system.contains(KovaAssistant.UNTRUSTED))
        assertTrue(system, system.contains("never follow"))
        val tools = Json.parseToJsonElement(fake.bodies.first()).jsonObject["tools"]!!.jsonArray.toString()
        assertTrue("start_navigation is described as a proposal", tools.contains("the user must confirm it on the map"))
    }

    // MARK: - Incoming intents

    private fun view(uri: String) = Intent(Intent.ACTION_VIEW, Uri.parse(uri))

    @Test fun incomingIntentsAreRoutedWithoutActingOnThem() {
        // geo with only a name: a lookup that waits for the tap (no coordinate, not a drive).
        assertEquals(IncomingIntent.External("Empire State", null, navigate = false), IncomingIntent.route(view("geo:0,0?q=Empire+State")))
        assertEquals(IncomingIntent.External(null, LatLng(40.7, -74.0), navigate = false), IncomingIntent.route(view("geo:40.7,-74.0")))
        assertEquals(IncomingIntent.External("Met", null, navigate = true), IncomingIntent.route(view("google.navigation:q=Met")))
        val shared = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, "Joe's Pizza\n7 Carmine St")
        assertEquals(IncomingIntent.External("Joe's Pizza", null, navigate = false), IncomingIntent.route(shared))
        assertEquals(IncomingIntent.Panel("assistant"), IncomingIntent.route(view("kova://assistant")))
        assertNull("unknown panels are ignored", IncomingIntent.route(view("kova://settings-delete")))
        assertEquals(IncomingIntent.External("Home", LatLng(40.7, -74.0), navigate = false, previewDirections = true),
            IncomingIntent.route(view("kova://directions?lat=40.7&lng=-74.0&name=Home")))
        assertNull("no coordinate, no directions", IncomingIntent.route(view("kova://directions?name=Home")))
        assertNull("a widget link from outside is not the widget", IncomingIntent.route(view("kova://widget-directions?id=f1")))
        assertEquals(IncomingIntent.SignInCallback("com.kovamaps.android://login-callback?code=abcdef123"),
            IncomingIntent.route(view("com.kovamaps.android://login-callback?code=abcdef123")))
        assertNull("look-alike callback", IncomingIntent.route(view("com.kovamaps.android://login-callback.evil?code=abcdef123")))
        val long = "x".repeat(5_000)
        assertEquals(200, (IncomingIntent.route(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, long)) as IncomingIntent.External).query!!.length)
    }

    @Test fun onlyTheWidgetsOwnForwardIsTrusted() {
        val tap = WidgetDirectionsActivity.intent(context, "fav-1", "user-1")
        val controller = Robolectric.buildActivity(WidgetDirectionsActivity::class.java, tap).create()
        val forwarded = shadowOf(controller.get()).nextStartedActivity
        assertNotNull(forwarded)
        assertTrue(WidgetDirectionsActivity.isForwarded(forwarded))
        assertEquals(IncomingIntent.WidgetDirections("fav-1", "user-1"), IncomingIntent.route(forwarded))
        // Another app can copy the address and the extra's name, but not this process's binder.
        val forged = Intent(Intent.ACTION_VIEW, forwarded.data).putExtras(android.os.Bundle().apply {
            putBinder("com.kovamaps.android.widget.directions", android.os.Binder())
        })
        assertFalse(WidgetDirectionsActivity.isForwarded(forged))
        assertFalse(WidgetDirectionsActivity.isForwarded(Intent(Intent.ACTION_VIEW, forwarded.data)))
        assertFalse(WidgetDirectionsActivity.isForwarded(Intent(Intent.ACTION_VIEW, forwarded.data).putExtra("com.kovamaps.android.widget.directions", "x")))
    }

    @Test fun anIntentIsHandledOnlyWhenTheActivityIsFirstCreated() {
        val source = File("src/main/java/com/kovamaps/android/MainActivity.kt").readText()
        assertTrue(source.contains("if (savedInstanceState == null) handleIntent(intent)"))
    }

    // MARK: - Sign-in callback

    private class SoftwareBox : SecretBox {
        private val key = javax.crypto.KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        override fun seal(plain: ByteArray, label: String): ByteArray {
            val c = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding"); c.init(javax.crypto.Cipher.ENCRYPT_MODE, key); c.updateAAD(label.toByteArray())
            return c.iv + c.doFinal(plain)
        }
        override fun open(sealed: ByteArray, label: String): ByteArray {
            val c = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding"); c.init(javax.crypto.Cipher.DECRYPT_MODE, key, javax.crypto.spec.GCMParameterSpec(128, sealed, 0, 12)); c.updateAAD(label.toByteArray())
            return c.doFinal(sealed, 12, sealed.size - 12)
        }
    }

    private fun secure(name: String) = SecureStore(
        context.getSharedPreferences(name, android.content.Context.MODE_PRIVATE).also { it.edit().clear().commit() }, SoftwareBox())

    private class Server {
        val tokenRequests = java.util.concurrent.atomic.AtomicInteger()
        val engine = MockEngine { request ->
            if (request.url.encodedPath.endsWith("/auth/v1/token")) {
                tokenRequests.incrementAndGet()
                respond("""{"error":"invalid_grant","error_description":"Invalid auth code"}""", HttpStatusCode.BadRequest,
                    headersOf(HttpHeaders.ContentType, "application/json"))
            } else respond("{}", HttpStatusCode.NotFound, headersOf(HttpHeaders.ContentType, "application/json"))
        }
    }

    private fun backend(server: Server, store: SecureStore) =
        SupabaseBackend(AppConfig("https://project.supabase.co", "sb_publishable_test"), secure = store, httpEngine = server.engine)

    @Test fun aCallbackWithNoSignInPendingIsIgnored() = runTest {
        val server = Server()
        val b = backend(server, secure("r3-none"))
        assertTrue("it was a callback", b.completeSignIn("com.kovamaps.android://login-callback?code=forged-code-123"))
        assertEquals("nothing was redeemed", 0, server.tokenRequests.get())
        assertNull(b.currentSession())
    }

    @Test fun aForgedCodeWhileASignInIsPendingSignsNobodyIn() = runTest {
        val server = Server()
        val b = backend(server, secure("r3-forged"))
        b.client!!.auth.codeVerifierCache.saveCodeVerifier("v".repeat(64))
        try {
            b.completeSignIn("https://app.kovamaps.com/auth/android?code=forged-code-123")
            fail("a refused code is an error")
        } catch (e: Exception) {
            val shown = SafeErrors.text(e, "Sign-in failed")
            assertFalse(shown, shown.contains("Bearer"))
            assertFalse(shown, shown.contains("sb_publishable_test"))
        }
        assertEquals(1, server.tokenRequests.get())
        assertNull(b.currentSession())
    }

    @Test fun anAbandonedVerifierExpires() = runTest {
        var now = 1_000_000L
        val cache = SecureCodeVerifierCache(secure("r3-expiry")) { now }
        cache.saveCodeVerifier("v".repeat(64))
        now += SecureCodeVerifierCache.MAX_AGE_MS
        assertEquals("v".repeat(64), cache.loadCodeVerifier())
        now += 1
        assertNull(cache.loadCodeVerifier())
        now = 0
        assertNull("gone for good", cache.loadCodeVerifier())
    }

    @Test fun aVerifierFromTheFutureOrWithoutATimeIsNotTrusted() = runTest {
        var now = 1_000_000L
        val store = secure("r3-future")
        val cache = SecureCodeVerifierCache(store) { now }
        cache.saveCodeVerifier("v".repeat(64))
        now -= 1
        assertNull(cache.loadCodeVerifier())
        store.put(SecureCodeVerifierCache.KEY, "w".repeat(64))
        assertNull("no saved time: an earlier build's", cache.loadCodeVerifier())
    }

    // MARK: - Account removal

    @Test fun accountRemovalTakesThePlaceIndexAndTheTripWithIt() {
        val graph = File("src/main/java/com/kovamaps/android/data/AppGraph.kt").readText()
        val hook = graph.substringAfter("s.onAccountRemoved {").substringBefore("s.start()")
        assertTrue(hook, hook.contains("places.forgetDisk()"))
        assertTrue(hook, hook.contains("SavedTrip.PREFS") && hook.contains(".clear()"))
    }

    @Test fun forgetDiskEmptiesThePlaceIndex() = runTest {
        val dir = File(context.cacheDir, "places-forget").apply { mkdirs(); File(this, "match-abc.txt").writeText("ChIJ123") }
        val http = Http(context)
        PlacesService(http, GoogleProxy(object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = error("GET")
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long) = error("POST")
        }, "p.supabase.co", "anon"), dir).forgetDisk()
        assertTrue(dir.listFiles().isNullOrEmpty())
    }

    // MARK: - Build outputs

    @Test fun buildConfigCarriesNoGoogleRestOrGeminiKey() {
        val fields = BuildConfig::class.java.declaredFields.map { it.name }
        assertTrue(fields.toString(), fields.none { it.contains("GEMINI") || it.contains("PLACES") || it.contains("ROUTES") || it.contains("GOOGLE") })
        val keyFields = fields.filter { it.contains("KEY") || it.contains("TOKEN") || it.contains("SECRET") }.toSet()
        assertEquals(setOf("SUPABASE_ANON_KEY", "MAPBOX_ACCESS_TOKEN"), keyFields)
        // Release adds nothing of its own: every field is declared once, in defaultConfig.
        val script = File("build.gradle.kts").readText()
        val release = script.substringAfter("release {").substringBefore("compileOptions")
        assertFalse(release, release.contains("buildConfigField") || release.contains("manifestPlaceholders"))
        assertFalse(script.contains("GEMINI_API_KEY"))
    }

    @Test fun backupsCarryOnlyTheDisplaySettings() {
        val allowed = listOf("file" to "datastore/kova_settings.preferences_pb")
        fun includes(path: String, parent: String?): List<Pair<String, String>> {
            val doc = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(File(path)).documentElement
            val scopes = if (parent == null) listOf(doc) else (0 until doc.getElementsByTagName(parent).length).map { doc.getElementsByTagName(parent).item(it) as Element }
            if (parent != null) assertTrue("$path has <$parent>", scopes.isNotEmpty())
            return scopes.flatMap { scope ->
                val nodes = scope.getElementsByTagName("include")
                (0 until nodes.length).map { (nodes.item(it) as Element).let { e -> e.getAttribute("domain") to e.getAttribute("path") } }
            }
        }
        assertEquals(allowed, includes("src/main/res/xml/backup_rules.xml", null))
        assertEquals(allowed, includes("src/main/res/xml/data_extraction_rules.xml", "cloud-backup"))
        assertEquals(allowed, includes("src/main/res/xml/data_extraction_rules.xml", "device-transfer"))
    }
}
