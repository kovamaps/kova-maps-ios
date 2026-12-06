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
        } catch (e: IllegalStateException) {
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
}
