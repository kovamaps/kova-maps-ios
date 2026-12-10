package com.kovamaps.android

import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.gemini.GeminiClient
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.net.GoogleNotConfigured
import com.kovamaps.android.data.net.GooglePhotoGate
import com.kovamaps.android.data.net.GoogleProxy
import com.kovamaps.android.data.net.GoogleProxyException
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.routes.RoutesService
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.Interceptor
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.Locale

/** No callers may reach this: services that only parse. */
object NoHttp : HttpFetcher {
    override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String = error("no network in this test")
    override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String = error("no network in this test")
}

/** Places, Routes and Gemini leave the app only for Kova's proxy, in the shapes docs/google-proxy.md allows. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class GoogleProxyTests {
    private data class Sent(val url: String, val body: JsonObject, val headers: Map<String, String>)

    private class FakeHttp(var answer: (Sent) -> String = { """{"places":[]}""" }) : HttpFetcher {
        val sent = mutableListOf<Sent>()
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String = fail("GET $url").let { "" }
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
            val s = Sent(url, Json.parseToJsonElement(body).jsonObject, headers)
            sent += s
            return answer(s)
        }
    }

    private val install = "0e1c2b3a-0000-4000-8000-000000000001"
    private val base = "https://project.supabase.co/functions/v1/google"
    private fun proxy(http: HttpFetcher, token: String? = null, refreshed: String? = null) =
        GoogleProxy(http, "project.supabase.co", "anon-key", accessToken = { token }, refreshToken = { refreshed }, installId = { install })

    @Test fun signedOutCallsCarryTheAnonKeyInstallAndPlatform() = runTest {
        val http = FakeHttp()
        proxy(http).post("places/textsearch", buildJsonObject { put("textQuery", "x") })
        val h = http.sent.single().headers
        assertEquals("$base/places/textsearch", http.sent.single().url)
        assertEquals("anon-key", h["apikey"])
        assertEquals("Bearer anon-key", h["Authorization"])
        assertEquals("android", h["x-kova-platform"])
        assertEquals(install, h["x-kova-install"])
    }

    @Test fun signedInCallsCarryTheUsersToken() = runTest {
        val http = FakeHttp()
        proxy(http, token = "user-jwt").post("routes", buildJsonObject { })
        assertEquals("Bearer user-jwt", http.sent.single().headers["Authorization"])
    }

    @Test fun anInstallIdThatIsNotALowerCaseUuidIsLeftOut() {
        val p = GoogleProxy(NoHttp, "project.supabase.co", "anon-key", installId = { "0E1C2B3A-0000-4000-8000-000000000001" })
        assertNull(p.headers(null)["x-kova-install"])
    }

    @Test fun aRefusedTokenIsRefreshedOnceThenTheCallIsMadeSignedOut() = runTest {
        val http = FakeHttp { s -> if (s.headers["Authorization"] != "Bearer anon-key") throw HttpException(401, """{"error":"invalid session"}""") else "{}" }
        proxy(http, token = "old", refreshed = "new").post("places/details", buildJsonObject { })
        assertEquals(listOf("Bearer old", "Bearer new", "Bearer anon-key"), http.sent.map { it.headers["Authorization"] })
    }

    @Test fun aRefreshThatGivesNothingGoesStraightToSignedOut() = runTest {
        val http = FakeHttp { s -> if (s.headers["Authorization"] == "Bearer old") throw HttpException(401, "") else "{}" }
        proxy(http, token = "old", refreshed = null).post("places/details", buildJsonObject { })
        assertEquals(listOf("Bearer old", "Bearer anon-key"), http.sent.map { it.headers["Authorization"] })
    }

    @Test fun aRefusedRequestDoesNotRetryAfterAnAccountChange() = runTest {
        var token = "user-a"
        var refreshes = 0
        val http = FakeHttp {
            token = "user-b"
            throw HttpException(401, "")
        }
        val proxy = GoogleProxy(http, "project.supabase.co", "anon-key",
            accessToken = { token }, refreshToken = { refreshes++; token })
        assertTrue(runCatching { proxy.post("places/details", buildJsonObject {}) }.exceptionOrNull() is GoogleProxyException)
        assertEquals(0, refreshes)
        assertEquals(listOf("Bearer user-a"), http.sent.map { it.headers["Authorization"] })
    }

    @Test fun limitsAndSignInAreToldInWords() = runTest {
        fun failWith(code: Int, body: String): GoogleProxyException {
            val http = FakeHttp { throw HttpException(code, body) }
            return try {
                kotlinx.coroutines.runBlocking { proxy(http).post("routes", buildJsonObject { }) }
                throw AssertionError("expected a failure")
            } catch (e: GoogleProxyException) { e }
        }
        val anon = failWith(429, """{"error":"Too many","limit":"anon"}""")
        assertTrue(anon.message.contains("Sign in for more"))
        assertTrue(anon.isFinalForToday)
        val minute = failWith(429, """{"error":"Too many requests. Try again in a minute."}""")
        assertFalse("a per-minute limit passes", minute.isFinalForToday)
        val signIn = failWith(403, """{"error":"sign in required"}""")
        assertTrue(signIn.signInRequired)
        assertEquals(503, failWith(503, "").code)
    }

    @Test fun noProjectNoCalls() = runTest {
        val p = GoogleProxy(NoHttp, "", "")
        assertFalse(p.isConfigured)
        try { p.post("routes", buildJsonObject { }); fail() } catch (_: GoogleNotConfigured) { }
        assertNull(p.photoUrl("places/abc/photos/def", 400))
    }

    @Test fun photosUseThreeWidthsAndOnlyRealPhotoNames() {
        val p = proxy(NoHttp)
        assertEquals("$base/places/photo?name=places%2FChIJ1%2Fphotos%2FAbC_-1&maxWidth=400", p.photoUrl("places/ChIJ1/photos/AbC_-1", 200))
        assertTrue(p.photoUrl("places/ChIJ1/photos/AbC", 660)!!.endsWith("maxWidth=800"))
        assertTrue(p.photoUrl("places/ChIJ1/photos/AbC", 4000)!!.endsWith("maxWidth=1600"))
        assertNull(p.photoUrl("../../etc", 400))
        assertNull(p.photoUrl("places/x/photos/y?key=1", 400))
        val url = p.photoUrl("places/ChIJ1/photos/AbC", 400)!!.toHttpUrl()
        assertTrue(p.isPhoto(url))
        assertTrue("the photo gate counts proxy photos", GooglePhotoGate.isPhoto(url))
        assertFalse(p.isPhoto("$base/places/details".toHttpUrl()))
        assertFalse(p.isPhoto("https://evil.example/functions/v1/google/places/photo".toHttpUrl()))
    }

    /** One hop through an interceptor; [answer] plays the next step of the chain. */
    private class Hop(private val request: Request, private val answer: (Request) -> Int) : Interceptor.Chain {
        val seen = mutableListOf<Request>()
        override fun request() = request
        override fun proceed(request: Request): Response {
            seen += request
            return Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(answer(request)).message("")
                .body("".toResponseBody(null)).build()
        }
        override fun connection() = null
        override fun call() = error("unused")
        override fun connectTimeoutMillis() = 0
        override fun withConnectTimeout(timeout: Int, unit: java.util.concurrent.TimeUnit) = this
        override fun readTimeoutMillis() = 0
        override fun withReadTimeout(timeout: Int, unit: java.util.concurrent.TimeUnit) = this
        override fun writeTimeoutMillis() = 0
        override fun withWriteTimeout(timeout: Int, unit: java.util.concurrent.TimeUnit) = this
    }

    @Test fun photoRequestsCarryTheHeadersAndFallBackToSignedOutOnARefusedToken() {
        val p = proxy(NoHttp, token = "user-jwt")
        val hop = Hop(Request.Builder().url(p.photoUrl("places/ChIJ1/photos/AbC", 400)!!).build()) { r ->
            if (r.header("Authorization") == "Bearer user-jwt") 401 else 200
        }
        val response = p.interceptor.intercept(hop)
        assertEquals(200, response.code)
        assertEquals(listOf("Bearer user-jwt", "Bearer anon-key"), hop.seen.map { it.header("Authorization") })
        hop.seen.forEach {
            assertEquals("anon-key", it.header("apikey"))
            assertEquals(install, it.header("x-kova-install"))
            assertEquals("android", it.header("x-kova-platform"))
        }
    }

    @Test fun otherRequestsGetNoProxyHeaders() {
        val p = proxy(NoHttp, token = "user-jwt")
        for (url in listOf("https://places.googleapis.com/v1/places/x/photos/y/media", "$base/places/details", "https://project.supabase.co:8443/functions/v1/google/places/photo")) {
            val hop = Hop(Request.Builder().url(url).build()) { 200 }
            p.interceptor.intercept(hop)
            assertNull(url, hop.seen.single().header("apikey"))
            assertNull(url, hop.seen.single().header("Authorization"))
        }
    }

    @Test fun theProxysHeadersDoNotFollowARedirectToAnotherOrigin() {
        val p = proxy(NoHttp, token = "user-jwt")
        // What OkHttp's redirect follow-up keeps (it drops only Authorization): the rest must go too.
        val redirected = Request.Builder().url("https://lh3.googleusercontent.com/places/abc=s400")
            .header("apikey", "anon-key").header("Authorization", "Bearer user-jwt")
            .header("x-kova-install", install).header("x-kova-platform", "android").header("Accept", "image/*").build()
        val hop = Hop(redirected) { 200 }
        p.networkInterceptor.intercept(hop)
        val sent = hop.seen.single()
        for (h in listOf("apikey", "Authorization", "x-kova-install", "x-kova-platform")) assertNull(h, sent.header(h))
        assertEquals("other headers are kept", "image/*", sent.header("Accept"))

        val own = Request.Builder().url(p.photoUrl("places/ChIJ1/photos/AbC", 400)!!).header("apikey", "anon-key").build()
        val ownHop = Hop(own) { 200 }
        p.networkInterceptor.intercept(ownHop)
        assertEquals("the proxy itself still gets them", "anon-key", ownHop.seen.single().header("apikey"))
    }

    @Test fun detailsCloseTheAutocompleteSessionAndKeepOnlyTheIdOnDisk() = runTest {
        val dir = java.nio.file.Files.createTempDirectory("places").toFile()
        // What an earlier build left: a full record and an index named after the place.
        java.io.File(dir, "place-ChIJold.json").writeText("""{"id":"ChIJold","displayName":{"text":"Old"},"nationalPhoneNumber":"555"}""")
        java.io.File(dir, "match-oldcafe-20350-37000.txt").writeText("ChIJold")
        val reply = """{"id":"ChIJ1","displayName":{"text":"Blue Bottle Cafe"},"nationalPhoneNumber":"555-0100","location":{"latitude":40.7,"longitude":-74.0}}"""
        val http = FakeHttp { reply }
        val places = PlacesService(appHttp, proxy(http), dir)

        places.details("ChIJ1", sessionToken = "session_1")
        assertEquals("session_1", http.sent.single().body["sessionToken"]!!.jsonPrimitive.content)
        places.details("ChIJ1", sessionToken = "session_2")
        assertEquals("each request ends its own session", 2, http.sent.size)
        assertEquals("session_2", http.sent.last().body["sessionToken"]!!.jsonPrimitive.content)

        val files = dir.listFiles()!!.map { it.name }
        assertTrue("old full records and name-bearing index are gone: $files", files.none { it.startsWith("place-") || it.startsWith("match-") })
        val onDisk = dir.listFiles()!!.joinToString("") { it.readText() }
        assertEquals("only the place id is written", "ChIJ1", onDisk)
        assertTrue(files.none { it.contains("blue", ignoreCase = true) })
        assertEquals("ChIJ1", places.cachedPlaceId("Blue Bottle Cafe", LatLng(40.7001, -74.0001)))
        assertNull(places.cachedPlaceId("Another Cafe", LatLng(40.7, -74.0)))

        // A new process: nothing of Google's but the id survives.
        val fresh = PlacesService(appHttp, proxy(FakeHttp { reply }), dir)
        assertEquals("ChIJ1", fresh.cachedPlaceId("Blue Bottle Cafe", LatLng(40.7, -74.0)))
    }

    @Test fun oldPhotoCacheIsEmptiedOncePerInstall() {
        val context = ApplicationProvider.getApplicationContext<android.app.Application>()
        val images = java.io.File(context.cacheDir, com.kovamaps.android.KovaApp.IMAGE_CACHE).apply { mkdirs() }
        java.io.File(images, "photo.0").writeText("jpeg")
        com.kovamaps.android.KovaApp.purgeGoogleContentOnce(context)
        assertFalse(java.io.File(images, "photo.0").exists())
        images.mkdirs(); java.io.File(images, "photo.1").writeText("jpeg")
        com.kovamaps.android.KovaApp.purgeGoogleContentOnce(context)
        assertTrue("later caches, kept under Google's headers, are left alone", java.io.File(images, "photo.1").exists())
    }

    @Test fun languageCodesFitTheProxysPattern() {
        assertEquals("en-US", GoogleProxy.languageCode(Locale.US))
        assertEquals("zh-Hans-CN", GoogleProxy.languageCode(Locale.Builder().setLanguage("zh").setScript("Hans").setRegion("CN").build()))
        assertEquals("es-419", GoogleProxy.languageCode(Locale.Builder().setLanguage("es").setRegion("419").build()))
    }

    // MARK: - Services

    private val appHttp by lazy { Http(ApplicationProvider.getApplicationContext()) }

    @Test fun placesGoThroughTheProxyWithAllowedMasksAndNoKey() = runTest {
        val http = FakeHttp { s -> if (s.url.endsWith("/places/details")) """{"id":"ChIJ1","displayName":{"text":"Cafe"}}""" else """{"places":[],"suggestions":[]}""" }
        val places = PlacesService(appHttp, proxy(http))
        places.autocomplete("caf", LatLng(40.7, -74.0), "session_1")
        places.searchText("coffee", LatLng(40.7, -74.0))
        places.searchNearby(listOf("cafe"), LatLng(40.7, -74.0))
        assertEquals("Cafe", places.details("ChIJ1").name)
        assertEquals(listOf("places/autocomplete", "places/textsearch", "places/nearbysearch", "places/details"), http.sent.map { it.url.removePrefix("$base/") })
        val textAllow = setOf("id", "name", "displayName", "primaryTypeDisplayName", "primaryType", "types", "formattedAddress", "shortFormattedAddress",
            "location", "photos", "businessStatus", "rating", "userRatingCount", "priceLevel", "currentOpeningHours", "currentOpeningHours.openNow",
            "currentOpeningHours.periods", "googleMapsUri")
        for (s in http.sent.subList(1, 3)) {
            val mask = s.body["fieldMask"]!!.jsonPrimitive.content.split(',')
            assertTrue("$mask", mask.all { it.startsWith("places.") && it.removePrefix("places.") in textAllow })
        }
        assertEquals("ChIJ1", http.sent[3].body["placeId"]!!.jsonPrimitive.content)
        assertTrue(http.sent.none { it.headers.keys.any { k -> k.equals("X-Goog-Api-Key", ignoreCase = true) } })
        assertEquals(setOf("input", "locationBias", "origin", "sessionToken", "languageCode"), http.sent[0].body.keys)
    }

    @Test fun routesSendTheFieldMaskAndOnlyOneTransitTime() = runTest {
        val http = FakeHttp { """{"routes":[]}""" }
        val routes = RoutesService(appHttp, proxy(http))
        val now = java.time.Instant.parse("2026-12-05T12:00:00Z")
        routes.compute(LatLng(40.7, -74.0), LatLng(40.8, -73.9), TravelMode.TRANSIT, departureTime = now, arrivalTime = now.plusSeconds(3600))
        routes.compute(LatLng(40.7, -74.0), LatLng(40.8, -73.9), TravelMode.DRIVE, avoidTolls = true)
        val transit = http.sent[0].body
        assertEquals("$base/routes", http.sent[0].url)
        assertTrue(transit.containsKey("arrivalTime"))
        assertFalse(transit.containsKey("departureTime"))
        assertTrue(transit["fieldMask"]!!.jsonPrimitive.content.startsWith("routes."))
        val drive = http.sent[1].body
        assertEquals("TRAFFIC_AWARE_OPTIMAL", drive["routingPreference"]!!.jsonPrimitive.content)
        assertTrue(drive.containsKey("routeModifiers"))
        assertFalse(transit.containsKey("routeModifiers"))
    }

    @Test fun geminiNamesItsModelAndStopsWhenSignInIsNeeded() = runTest {
        val http = FakeHttp { throw HttpException(403, """{"error":"sign in required"}""") }
        val gemini = GeminiClient(appHttp, proxy(http))
        try {
            gemini.generate("system", listOf(GeminiClient.Content("user", listOf(GeminiClient.Part.Text("hi")))), emptyList())
            fail("expected sign-in")
        } catch (e: com.kovamaps.android.data.gemini.AssistantUnavailable) {
            assertEquals("Sign in to use Kova Assistant.", e.message)
        }
        assertEquals("no other model is tried", 1, http.sent.size)
        assertEquals("$base/gemini", http.sent.single().url)
        assertEquals(GeminiClient.DEFAULT_MODELS.first(), http.sent.single().body["model"]!!.jsonPrimitive.content)
        assertTrue(http.sent.single().body.containsKey("system_instruction"))
    }

    @Test fun geminiFallsBackToTheNextModelOnABusyAnswer() = runTest {
        var calls = 0
        val http = FakeHttp { calls++; if (calls == 1) throw HttpException(503, "") else """{"candidates":[{"content":{"parts":[{"text":"ok"}]}}]}""" }
        val reply = GeminiClient(appHttp, proxy(http, token = "user")).generate("s", listOf(GeminiClient.Content("user", listOf(GeminiClient.Part.Text("hi")))), emptyList())
        assertEquals("ok", reply.text)
    }

    // MARK: - Share install count

    private class MemoryStorage : com.kovamaps.android.data.remote.RemoteStorage {
        val values = mutableMapOf<String, String>()
        override fun get(key: String): String? = values[key]
        override fun put(key: String, value: String?) { if (value == null) values.remove(key) else values[key] = value }
    }

    private object NoTower : com.kovamaps.android.data.remote.RemoteTransport {
        override val isConfigured = false
        override suspend fun config(): String = error("not in this test")
        override suspend fun messages(after: com.kovamaps.android.data.remote.MessageCursor?, maxAttempts: Int) = error("not in this test")
        override suspend fun report(report: com.kovamaps.android.data.remote.ClientReport) = error("not in this test")
        override fun accountId(): String? = null
        override val accountChanges: kotlinx.coroutines.flow.Flow<String?> = kotlinx.coroutines.flow.emptyFlow()
        override suspend fun markRead(messageId: String, accountId: String) = Unit
    }

    /** The proxy wired to Settings and the install id exactly as AppGraph wires it. */
    private fun kotlinx.coroutines.test.TestScope.wiredProxy(http: HttpFetcher, settings: com.kovamaps.android.data.store.SettingsRepository, storage: MemoryStorage): GoogleProxy {
        val remote by lazy {
            com.kovamaps.android.data.remote.RemoteConfigService(NoTower, storage, backgroundScope, appVersion = "1.0.0", build = "1", osVersion = "Android 15", channel = "test")
        }
        return GoogleProxy(
            http, "project.supabase.co", "anon-key",
            installId = { com.kovamaps.android.data.AppGraph.proxyInstallId(settings.installCountShared) { remote } },
        )
    }

    @Test fun shareInstallCountOffSendsNoInstallHeaderAndMakesNoId() = runTest {
        val settings = com.kovamaps.android.data.store.SettingsRepository(FakeSettingsStore(), backgroundScope)
        settings.loaded()
        settings.update { it.copy(shareInstallCount = false) }.join()
        val storage = MemoryStorage()
        val http = FakeHttp()
        wiredProxy(http, settings, storage).post("places/textsearch", buildJsonObject { put("textQuery", "x") })
        val h = http.sent.single().headers
        assertFalse("no x-kova-install with the switch off", h.containsKey("x-kova-install"))
        assertEquals("the call itself still goes", "android", h["x-kova-platform"])
        assertNull("no install id was made for it", storage.values[com.kovamaps.android.data.remote.RemoteConfigService.KEY_INSTALL_ID])
    }

    @Test fun shareInstallCountNotReadYetCountsAsOff() = runTest {
        val settings = com.kovamaps.android.data.store.SettingsRepository(FakeSettingsStore(never = true), backgroundScope)
        val storage = MemoryStorage()
        val http = FakeHttp()
        wiredProxy(http, settings, storage).post("routes", buildJsonObject { })
        assertNull(http.sent.single().headers["x-kova-install"])
        assertNull(storage.values[com.kovamaps.android.data.remote.RemoteConfigService.KEY_INSTALL_ID])
    }

    @Test fun shareInstallCountOnSendsTheInstallsOwnId() = runTest {
        val settings = com.kovamaps.android.data.store.SettingsRepository(FakeSettingsStore(), backgroundScope)
        assertTrue(settings.loaded().shareInstallCount)
        val storage = MemoryStorage()
        val http = FakeHttp()
        val proxy = wiredProxy(http, settings, storage)
        proxy.post("places/textsearch", buildJsonObject { put("textQuery", "x") })
        val id = storage.values[com.kovamaps.android.data.remote.RemoteConfigService.KEY_INSTALL_ID]
        assertTrue(id != null && com.kovamaps.android.data.remote.RemoteMessage.uuid(id) == id)
        assertEquals(id, http.sent.single().headers["x-kova-install"])

        // Turned off later: the next call carries none, and the id stays as it was on the phone.
        settings.update { it.copy(shareInstallCount = false) }.join()
        proxy.post("places/textsearch", buildJsonObject { put("textQuery", "y") })
        assertNull(http.sent.last().headers["x-kova-install"])
    }
}
