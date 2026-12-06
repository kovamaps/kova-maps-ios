package com.kovamaps.android

import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.gemini.GeminiClient
import com.kovamaps.android.data.gemini.KovaAssistant
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.net.GoogleProxy
import com.kovamaps.android.data.net.GoogleProxyException
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.reports.FiledReports
import com.kovamaps.android.data.routes.RoutesService
import com.kovamaps.android.data.secure.SecretBox
import com.kovamaps.android.data.secure.SecureStore
import com.kovamaps.android.data.store.LocalStore
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** The assistant's limits and session boundary, the routes fallback, filed reports and sealed values. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class HardeningTests {
    private val context get() = ApplicationProvider.getApplicationContext<android.app.Application>()

    private fun text(role: String, t: String) = GeminiClient.Content(role, listOf(GeminiClient.Part.Text(t)))
    private fun call() = GeminiClient.Content("model", listOf(GeminiClient.Part.FunctionCall("search_places", kotlinx.serialization.json.buildJsonObject { })))
    private fun answer() = GeminiClient.Content("user", listOf(GeminiClient.Part.FunctionResponse("search_places", kotlinx.serialization.json.buildJsonObject { })))

    // MARK: - Gemini window

    @Test fun aLongConversationIsSentAsItsNewestWholeTurnsWithinTheProxysLimits() {
        val history = (1..40).flatMap { listOf(text("user", "question $it"), call(), answer(), text("model", "answer $it")) }
        val sent = GeminiClient.window(history)
        assertTrue("at most ${GeminiClient.MAX_CONTENTS}: ${sent.size}", sent.size <= GeminiClient.MAX_CONTENTS)
        assertEquals("starts at a person's own words", text("user", sent.first().parts.filterIsInstance<GeminiClient.Part.Text>().first().text), sent.first())
        assertEquals("the newest turn is in it", history.last(), sent.last())
        assertTrue(sent.first().parts.single() is GeminiClient.Part.Text)
    }

    @Test fun aLargeConversationIsCutByBytesToo() {
        val big = "x".repeat(30_000)
        val history = (1..5).flatMap { listOf(text("user", "q$it $big"), text("model", "a$it")) }
        val sent = GeminiClient.window(history)
        val bytes = sent.sumOf { it.parts.filterIsInstance<GeminiClient.Part.Text>().sumOf { p -> p.text.length } }
        assertTrue("$bytes", bytes <= GeminiClient.MAX_CONTENT_BYTES)
        assertEquals(history.last(), sent.last())
    }

    @Test fun aShortConversationIsSentWhole() {
        val history = listOf(text("user", "hi"), text("model", "hello"), text("user", "coffee?"))
        assertEquals(history, GeminiClient.window(history))
    }

    /** Answers Gemini through a fake proxy: each request waits on [gate] if set, and fails with [fail] if set. */
    private inner class FakeGemini : HttpFetcher {
        val bodies = java.util.concurrent.CopyOnWriteArrayList<String>()
        @Volatile var gate: CompletableDeferred<Unit>? = null
        @Volatile var fail: HttpException? = null
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = error("GET")
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
            bodies += body
            gate?.await()
            fail?.let { throw it }
            return """{"candidates":[{"content":{"role":"model","parts":[{"text":"Sure."}]},"finishReason":"STOP"}]}"""
        }
    }

    private fun assistant(fake: FakeGemini): KovaAssistant {
        val http = Http(context)
        val proxy = GoogleProxy(fake, "project.supabase.co", "anon")
        val store = LocalStore(context, kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.Unconfined),
            androidx.datastore.preferences.core.PreferenceDataStoreFactory.create { java.io.File.createTempFile("kova-a", ".preferences_pb").also { it.delete() } })
        return KovaAssistant(GeminiClient(http, proxy, models = listOf("m")), PlacesService(http, proxy, java.io.File(context.cacheDir, "p")), RoutesService(http, proxy), store)
    }

    private fun contentsIn(body: String) = Json.parseToJsonElement(body).jsonObject["contents"]!!.jsonArray.size

    @Test fun aFailedTurnIsTakenBackWhole() = runTest {
        val fake = FakeGemini()
        val a = assistant(fake)
        fake.fail = HttpException(400, """{"error":"bad request"}""")
        a.send("first")
        fake.fail = null
        a.send("second")
        assertEquals("the failed turn is not resent", 1, contentsIn(fake.bodies.last()))
    }

    @Test fun aResetEndsTheTurnInTheAirAndKeepsNothingOfIt() = runTest {
        val fake = FakeGemini()
        val a = assistant(fake)
        val gate = CompletableDeferred<Unit>()
        fake.gate = gate
        val turn = launch(kotlinx.coroutines.Dispatchers.Default) { a.send("where do I live?") }
        while (fake.bodies.isEmpty()) Thread.sleep(5)
        // Someone else signs in: the conversation is reset from the coordinator's thread.
        a.reset()
        shadowOf(android.os.Looper.getMainLooper()).idle()
        fake.gate = null
        gate.complete(Unit)
        turn.join()
        shadowOf(android.os.Looper.getMainLooper()).idle()
        assertTrue("nothing of the old turn is shown: ${a.messages.value}", a.messages.value.isEmpty())
        assertFalse(a.busy.value)
        a.send("hello")
        assertEquals("the new conversation starts empty", 1, contentsIn(fake.bodies.last()))
    }

    // MARK: - Routes

    @Test fun aSignedOutDriverOverTheLiveTrafficAllowanceStillGetsARoute() = runTest {
        val bodies = mutableListOf<String>()
        val here = LatLng(40.77, -73.97); val there = LatLng(40.78, -73.96)
        val line = com.kovamaps.android.data.geo.Polyline.encode(listOf(here, there)).replace("\\", "\\\\")
        val fake = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = error("GET")
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                bodies += body
                if (body.contains("TRAFFIC_AWARE_OPTIMAL")) throw HttpException(429, """{"error":"limit","limit":"anonx"}""")
                return """{"routes":[{"distanceMeters":1200,"duration":"300s","staticDuration":"300s","polyline":{"encodedPolyline":"$line"},"legs":[]}]}"""
            }
        }
        val routes = RoutesService(Http(context), GoogleProxy(fake, "project.supabase.co", "anon"))
        assertEquals(1, routes.compute(here, there, TravelMode.DRIVE).size)
        assertEquals(2, bodies.size)
        assertTrue(bodies[1].contains("TRAFFIC_UNAWARE"))
        assertFalse("no live-traffic extras on the fallback", bodies[1].contains("TRAFFIC_ON_POLYLINE"))
        // Any other refusal is not retried.
        bodies.clear()
        val other = RoutesService(Http(context), GoogleProxy(object : HttpFetcher by fake {
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                bodies += body; throw HttpException(429, """{"error":"limit","limit":"user"}""")
            }
        }, "project.supabase.co", "anon"))
        assertTrue(runCatching { other.compute(here, there, TravelMode.DRIVE) }.exceptionOrNull() is GoogleProxyException)
        assertEquals(1, bodies.size)
    }

    @Test fun aSignedOutDriverAvoidingTollsIsToldWhyInsteadOfRetried() = runTest {
        val bodies = mutableListOf<String>()
        val fake = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = error("GET")
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                bodies += body; throw HttpException(429, """{"error":"limit","limit":"anonx"}""")
            }
        }
        val routes = RoutesService(Http(context), GoogleProxy(fake, "project.supabase.co", "anon"))
        val thrown = runCatching { routes.compute(LatLng(40.77, -73.97), LatLng(40.78, -73.96), TravelMode.DRIVE, avoidTolls = true) }.exceptionOrNull()
        assertTrue("$thrown", thrown is GoogleProxyException)
        assertEquals(RoutesService.AVOIDANCE_UNAVAILABLE, thrown!!.message)
        assertEquals("the avoid setting is not dropped for a retry", 1, bodies.size)
    }

    @Test fun placesResponsesAreHeldForMinutesNotHours() {
        assertTrue(PlacesService.IN_USE_MILLIS <= 10 * 60_000L)
        assertTrue(PlacesService.IN_USE_ENTRIES <= 100)
    }

    @Test fun anAssistantActionFromAnEndedConversationIsNotCurrent() = runTest {
        val fake = FakeGemini()
        val a = assistant(fake)
        val seen = java.util.concurrent.CopyOnWriteArrayList<KovaAssistant.Action>()
        val collecting = launch(kotlinx.coroutines.Dispatchers.Unconfined) { a.actions.collect { seen += it } }
        val place = com.kovamaps.android.data.model.Place.bare("Somewhere", null, LatLng(40.7, -74.0))
        // Built for the conversation that was current, then the session changed.
        val current = (0L..1_000L).first { a.isCurrent(it) }
        val old = KovaAssistant.Action.ShowPlace(place, current)
        a.reset()
        assertFalse("ended with the reset", a.isCurrent(old.conversation))
        assertTrue(a.isCurrent(current + 1))
        collecting.cancel()
        assertTrue(seen.isEmpty())
    }

    @Test fun aRouteWithMoreStopsThanTheProxyTakesIsRefusedBeforeItIsSent() = runTest {
        val routes = RoutesService(Http(context), GoogleProxy(object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = error("GET")
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long) = error("sent")
        }, "project.supabase.co", "anon"))
        val stops = List(RoutesService.MAX_STOPS + 1) { LatLng(40.0 + it * 0.01, -74.0) }
        assertTrue(runCatching { routes.compute(LatLng(40.0, -74.0), LatLng(41.0, -74.0), TravelMode.DRIVE, intermediates = stops) }.exceptionOrNull() is IllegalArgumentException)
    }

    // MARK: - Sealed values

    private class SoftwareBox : SecretBox {
        private val key = javax.crypto.KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        @Volatile var failOpen: Throwable? = null
        override fun seal(plain: ByteArray, label: String): ByteArray {
            val c = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding"); c.init(javax.crypto.Cipher.ENCRYPT_MODE, key); c.updateAAD(label.toByteArray())
            return c.iv + c.doFinal(plain)
        }
        override fun open(sealed: ByteArray, label: String): ByteArray {
            failOpen?.let { throw it }
            val c = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding"); c.init(javax.crypto.Cipher.DECRYPT_MODE, key, javax.crypto.spec.GCMParameterSpec(128, sealed, 0, 12)); c.updateAAD(label.toByteArray())
            return c.doFinal(sealed, 12, sealed.size - 12)
        }
    }

    private fun prefs(name: String) = context.getSharedPreferences(name, android.content.Context.MODE_PRIVATE).also { it.edit().clear().commit() }

    @Test fun aPassingKeystoreErrorKeepsTheValueAndALostKeyRemovesIt() {
        val file = prefs("secure-transient")
        val box = SoftwareBox()
        SecureStore(file, box).put("auth.session", "s", durable = true)
        box.failOpen = java.security.ProviderException("keystore busy")
        assertNull(SecureStore(file, box).get("auth.session"))
        assertTrue("kept for the next read", file.contains("auth.session"))
        box.failOpen = null
        assertEquals("s", SecureStore(file, box).get("auth.session"))
        box.failOpen = javax.crypto.AEADBadTagException()
        assertNull(SecureStore(file, box).get("auth.session"))
        assertFalse("can never open: removed", file.contains("auth.session"))
    }

    @Test fun filedReportsAreKeptUnderAHashAndForgottenWithTheAccount() {
        val file = prefs("secure-filed")
        val filed = FiledReports.Sealed(SecureStore(file, SoftwareBox()))
        filed.add("0b8c-account-uuid", "r-1")
        assertEquals(setOf("r-1"), filed.ids("0b8c-account-uuid"))
        assertFalse("the account id is not in a key name: ${file.all.keys}", file.all.keys.any { it.contains("0b8c-account-uuid") })
        filed.forget("0b8c-account-uuid")
        assertTrue(filed.ids("0b8c-account-uuid").isEmpty())
        assertTrue(file.all.isEmpty())
    }
}
