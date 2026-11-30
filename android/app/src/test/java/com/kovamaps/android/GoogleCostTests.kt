package com.kovamaps.android

import com.kovamaps.android.car.TypingSearch
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.net.GoogleCallGate
import com.kovamaps.android.data.net.GoogleCallRefused
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.net.PhotoCacheHeaders
import com.kovamaps.android.data.places.PlacePhotos
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.remote.RemoteConfig.GoogleSpend
import com.kovamaps.android.ui.map.MapViewModel
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.nio.file.Files

/**
 * What keeps Google Places cheap on Android: Pro field masks for lists, searches cached on disk,
 * photos at two sizes through Kova's photo cache, and the car's search waiting for a pause.
 * Nothing here reaches the network: every reply is a stub.
 */
class GoogleCostTests {
    /** Answers every request from [reply] and keeps what was asked. */
    private class StubFetcher(var reply: (String) -> String = { """{"places":[]}""" }) : HttpFetcher {
        val calls = ArrayList<Triple<String, Map<String, String>, String?>>()
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String {
            calls += Triple(url, headers, null); return reply(url)
        }
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
            calls += Triple(url, headers, body); return reply(url)
        }
    }

    private val here = LatLng(40.7484, -73.9857)
    private val twoPlaces = """{"places":[
        {"id":"A","displayName":{"text":"Alpha"},"photos":[{"name":"places/A/photos/p1"}],"location":{"latitude":40.75,"longitude":-73.98}},
        {"id":"B","displayName":{"text":"Beta"},"location":{"latitude":40.74,"longitude":-73.99}}]}"""

    // MARK: Field masks

    @Test fun listsAndShelvesAskForProFieldsOnly() = runTest {
        val http = StubFetcher()
        val places = PlacesService(http, "key")
        places.searchNearby(listOf("cafe"), here)
        places.searchText("pizza", here)
        val enterprise = listOf("rating", "userRatingCount", "priceLevel", "currentOpeningHours")
        for ((url, headers, _) in http.calls) {
            val mask = headers.getValue("X-Goog-FieldMask")
            for (field in enterprise) assertFalse("$url asks for $field", field in mask)
            assertTrue(mask.split(',').containsAll(listOf("places.id", "places.displayName", "places.photos", "places.location")))
        }
        assertEquals(PlacesService.PRO_LIST_FIELDS, http.calls[0].second["X-Goog-FieldMask"])
        // Only an explicit ask (the assistant) gets the Enterprise mask, and it is cached apart.
        places.searchText("pizza", here, fields = PlacesService.ListFields.ENTERPRISE)
        assertEquals(3, http.calls.size)
        assertEquals(PlacesService.ENTERPRISE_LIST_FIELDS, http.calls[2].second["X-Goog-FieldMask"])
        assertTrue("places.rating" in PlacesService.ENTERPRISE_LIST_FIELDS)
    }

    @Test fun aShelfIsPlacesWithAPhotoInGooglesOrder() {
        fun p(id: String, photo: Boolean) = Place(id = id, photos = if (photo) listOf(Place.Photo("places/$id/photos/x")) else null)
        assertEquals(listOf("c", "a", "d"), MapViewModel.shelf(listOf(p("c", true), p("b", false), p("a", true), p("d", true), p("a", true)))!!.map { it.id })
        assertNull(MapViewModel.shelf(listOf(p("a", true), p("b", true), p("c", false))))
    }

    // MARK: The search cache

    @Test fun searchesAreKeptOnDiskAcrossRestartsUntilTheyExpire() = runTest {
        val dir = Files.createTempDirectory("places").toFile()
        val http = StubFetcher { twoPlaces }
        var clock = 1_000_000_000_000L
        fun service() = PlacesService(http, "key", dir, now = { clock })
        assertEquals(listOf("A", "B"), service().searchNearby(listOf("cafe"), here).map { it.id })
        assertEquals(1, http.calls.size)
        // A cold start in the same area (a few hundred metres away) costs nothing.
        val restarted = service()
        assertEquals(listOf("A", "B"), restarted.searchNearby(listOf("cafe"), LatLng(40.7486, -73.9859)).map { it.id })
        assertEquals("places/A/photos/p1", restarted.searchNearby(listOf("cafe"), here).first().photos!!.first().name)
        assertEquals(1, http.calls.size)
        // A text search lives shorter than a shelf.
        service().searchText("pizza", here)
        clock += PlacesService.TEXT_TTL + 1
        service().searchText("pizza", here)
        service().searchNearby(listOf("cafe"), here)
        assertEquals(3, http.calls.size)
        clock += PlacesService.NEARBY_TTL
        service().searchNearby(listOf("cafe"), here)
        assertEquals(4, http.calls.size)
        dir.deleteRecursively()
    }

    @Test fun twoScreensAskingForTheSameSearchPayOnce() = runTest {
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val http = object : HttpFetcher {
            var calls = 0
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = error("unused")
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                calls++; gate.await(); return twoPlaces
            }
        }
        val places = PlacesService(http, "key")
        val a = async { places.searchNearby(listOf("cafe"), here) }
        val b = async { places.searchNearby(listOf("cafe"), here) }
        testScheduler.runCurrent()
        gate.complete(Unit)
        assertEquals(a.await(), b.await())
        assertEquals(1, http.calls)
    }

    @Test fun aLookupAroundOnePinIsNotAnsweredForAnotherPinNearby() = runTest {
        val http = StubFetcher { twoPlaces }
        val places = PlacesService(http, "key")
        // 330 m apart: one ~1 km cell for an area search, two cells for a 250 m lookup.
        val a = LatLng(40.7480, -73.9860)
        val b = LatLng(40.7480, -73.9899)
        places.searchText("Joe's", a, radiusMeters = 250.0, maxResults = 1)
        places.searchText("Joe's", b, radiusMeters = 250.0, maxResults = 1)
        assertEquals(2, http.calls.size)
        places.searchNearby(listOf("cafe"), a)
        places.searchNearby(listOf("cafe"), b)
        assertEquals(3, http.calls.size)
    }

    @Test fun aPlacePickedFromAutocompleteEndsItsSession() = runTest {
        val http = StubFetcher { """{"id":"A","displayName":{"text":"Alpha"}}""" }
        val places = PlacesService(http, "key")
        places.details("A", sessionToken = "tok 1")
        assertEquals("https://places.googleapis.com/v1/places/A?sessionToken=tok+1", http.calls.single().first)
        places.details("B")
        assertEquals("https://places.googleapis.com/v1/places/B", http.calls.last().first)
    }

    @Test fun aFailedSearchIsNotCached() = runTest {
        val dir = Files.createTempDirectory("places").toFile()
        val http = StubFetcher { throw IOException("offline") }
        val places = PlacesService(http, "key", dir)
        assertTrue(runCatching { places.searchText("pizza", here) }.exceptionOrNull() is IOException)
        http.reply = { twoPlaces }
        assertEquals(2, places.searchText("pizza", here).size)
        assertEquals(2, http.calls.size)
        dir.deleteRecursively()
    }

    // MARK: Photos

    private val photos = PlacePhotos("https://abc.supabase.co", "anon", "mapskey", cacheAllowed = { true })

    @Test fun photosAreAskedForAtTwoSizes() {
        assertEquals(listOf(400, 400, 400, 800, 800, 800), listOf(120, 200, 400, 401, 660, 1600).map(PlacePhotos::bucket))
        val places = PlacesService(StubFetcher(), "mapskey")
        assertEquals("https://places.googleapis.com/v1/places/A/photos/p1/media?maxWidthPx=800&key=mapskey", places.photoUrl("places/A/photos/p1", 660))
        assertEquals("https://places.googleapis.com/v1/places/A/photos/p1/media?maxWidthPx=400&key=mapskey", places.photoUrl("places/A/photos/p1", 200))
    }

    @Test fun aLeadPhotoComesFromKovasCacheAndOthersFromGoogle() {
        val places = PlacesService(StubFetcher(), "mapskey", photos = photos)
        val place = Place(id = "A", photos = listOf(Place.Photo("places/A/photos/p1"), Place.Photo("places/A/photos/p2")))
        val lead = places.photoUrl(place, place.photos!![0], 480)!!.toHttpUrl()
        assertTrue(PlacePhotos.isCachedPhoto(lead))
        assertEquals("A", lead.queryParameter("place"))
        assertEquals("800", lead.queryParameter("w"))
        assertEquals("places/A/photos/p1", lead.queryParameter(PlacePhotos.FALLBACK_PARAM))
        assertEquals("https://places.googleapis.com/v1/places/A/photos/p2/media?maxWidthPx=800&key=mapskey", places.photoUrl(place, place.photos!![1], 660))
        // A directory row has only the place id; a place with no photo has nothing to show.
        assertEquals("https://abc.supabase.co/functions/v1/google/places/photo-cached?place=ChIJ9&w=400", places.leadPhotoUrl("ChIJ9", 200))
        assertNull(places.leadPhotoUrl(Place(id = "A"), 400))
        // Tower's switch off, or no Supabase project: straight from Google.
        val off = PlacesService(StubFetcher(), "mapskey", photos = PlacePhotos("https://abc.supabase.co", "anon", "mapskey", cacheAllowed = { false }))
        assertEquals("https://places.googleapis.com/v1/places/A/photos/p1/media?maxWidthPx=400&key=mapskey", off.leadPhotoUrl(place, 300))
        assertNull(off.leadPhotoUrl("ChIJ9", 200))
        val noProject = PlacesService(StubFetcher(), "mapskey", photos = PlacePhotos(null, "", "mapskey", cacheAllowed = { true }))
        assertFalse(PlacePhotos.isCachedPhoto(noProject.leadPhotoUrl(place, 300)!!.toHttpUrl()))
        assertEquals("ChIJx", PlacePhotos.placeIdOf("places/ChIJx/photos/AbC"))
        assertNull(PlacePhotos.placeIdOf("photos/AbC"))
    }

    /** The app's interceptors in their real order, the network answered by [answer]. */
    private fun client(placePhotos: PlacePhotos, gate: GoogleCallGate, sent: MutableList<Request>, answer: (Request) -> Response) = OkHttpClient.Builder()
        .addInterceptor(placePhotos.interceptor)
        .addInterceptor(gate.interceptor)
        .addInterceptor(Interceptor { chain -> sent += chain.request(); answer(chain.request()) })
        .build()

    private fun reply(request: Request, code: Int, type: String = "image/jpeg", headers: Map<String, String> = emptyMap()) =
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(code).message("")
            .apply { headers.forEach { (k, v) -> header(k, v) } }
            .body("x".toResponseBody(type.toMediaType())).build()

    private class MemoryStore : GoogleCallGate.Store {
        override var day = ""
        override var count = 0
        override var dataCount = 0
        override var autocompleteCount = 0
        override var cachedPhotoCount = 0
        override var pausedUntil = 0L
    }

    @Test fun kovasCacheIsAskedWithTheAnonKeyAndNotCountedAgainstThePhotoBudget() {
        val store = MemoryStore()
        val gate = GoogleCallGate(store, GoogleCallGate.Environment(), { GoogleSpend(dailyPhotoBudget = 1, photoCache = true) })
        val sent = ArrayList<Request>()
        val c = client(photos, gate, sent) { reply(it, 200) }
        val url = photos.lead("A", "places/A/photos/p1", 400)!!
        repeat(3) { c.newCall(Request.Builder().url(url).build()).execute().close() }
        assertEquals(3, sent.size)
        val first = sent[0]
        assertEquals("anon", first.header("apikey"))
        assertEquals("Bearer anon", first.header("Authorization"))
        // The fallback's photo name never leaves the phone.
        assertNull(first.url.queryParameter(PlacePhotos.FALLBACK_PARAM))
        assertEquals("A", first.url.queryParameter("place"))
        assertEquals(0, store.count)
    }

    @Test fun whenKovasCacheFailsTheSamePhotoComesFromGoogleUnderTheBudget() {
        val store = MemoryStore()
        val gate = GoogleCallGate(store, GoogleCallGate.Environment(), { GoogleSpend(dailyPhotoBudget = 50, photoCache = true) })
        var clock = 0L
        val placePhotos = PlacePhotos("https://abc.supabase.co", "anon", "mapskey", cacheAllowed = { true }, now = { clock })
        val sent = ArrayList<Request>()
        var cacheCode = 500
        val c = client(placePhotos, gate, sent) { r -> if (PlacePhotos.isCachedPhoto(r.url)) reply(r, cacheCode, if (cacheCode == 200) "image/jpeg" else "application/json") else reply(r, 200) }
        fun get(id: String) = c.newCall(Request.Builder().url(placePhotos.lead(id, "places/$id/photos/p", 800)!!).build()).execute().use { it.code }
        assertEquals(200, get("A"))
        assertEquals(listOf("abc.supabase.co", "places.googleapis.com"), sent.map { it.url.host })
        assertEquals("/v1/places/A/photos/p/media", sent[1].url.encodedPath)
        assertEquals("800", sent[1].url.queryParameter("maxWidthPx"))
        assertEquals(1, store.count)
        // After three outages in a row the cache is skipped for a while: straight to Google.
        get("B"); get("C")
        sent.clear()
        get("D")
        assertEquals(listOf("places.googleapis.com"), sent.map { it.url.host })
        clock += PlacePhotos.SKIP_MS
        cacheCode = 200
        sent.clear()
        get("E")
        assertEquals(listOf("abc.supabase.co"), sent.map { it.url.host })
        // The cache's own answers (no photos, its daily cap, its kill switch) are respected, not
        // gone around, and are no outage: the cache keeps being asked.
        for (answer in listOf(404, 429, 503)) {
            cacheCode = answer
            repeat(4) { sent.clear(); assertEquals(answer, get("N$answer$it")); assertEquals(listOf("abc.supabase.co"), sent.map { it.url.host }) }
        }
        // A cache that isn't working (a rejected key, a 200 that is not an image) falls back and
        // counts as an outage, so it is skipped after three rather than asked twice for every photo.
        for (broken in listOf<(Request) -> Response>({ reply(it, 401, "application/json") }, { reply(it, 200, "text/html") })) {
            clock += PlacePhotos.SKIP_MS
            val c2 = client(placePhotos, gate, sent) { r -> if (PlacePhotos.isCachedPhoto(r.url)) broken(r) else reply(r, 200) }
            repeat(3) {
                sent.clear()
                c2.newCall(Request.Builder().url(placePhotos.lead("H$it", "places/H$it/photos/p", 400)!!).build()).execute().close()
                assertEquals(listOf("abc.supabase.co", "places.googleapis.com"), sent.map { it.url.host })
            }
            sent.clear()
            c2.newCall(Request.Builder().url(placePhotos.lead("H9", "places/H9/photos/p", 400)!!).build()).execute().close()
            assertEquals(listOf("places.googleapis.com"), sent.map { it.url.host })
        }
        clock += PlacePhotos.SKIP_MS
        // Without a photo name (a directory row) there is no fallback: the row keeps its icon.
        cacheCode = 500
        assertThrows(IOException::class.java) { c.newCall(Request.Builder().url(placePhotos.lead("G", null, 400)!!).build()).execute() }
    }

    @Test fun switchingTheCacheOffStopsAddressesAlreadyOnScreen() {
        var allowed = true
        val placePhotos = PlacePhotos("https://abc.supabase.co", "anon", "mapskey", cacheAllowed = { allowed })
        val url = placePhotos.lead("A", "places/A/photos/p", 400)!!
        allowed = false
        val sent = ArrayList<Request>()
        val c = client(placePhotos, GoogleCallGate(MemoryStore(), GoogleCallGate.Environment()), sent) { reply(it, 200) }
        c.newCall(Request.Builder().url(url).build()).execute().close()
        assertEquals(listOf("places.googleapis.com"), sent.map { it.url.host })
        // Without a photo name there is nothing to ask instead.
        assertThrows(IOException::class.java) { c.newCall(Request.Builder().url("https://abc.supabase.co/functions/v1/google/places/photo-cached?place=B&w=400").build()).execute() }
    }

    @Test fun theCachesOwnAnswersEndAnOutageStreak() {
        var clock = 0L
        val placePhotos = PlacePhotos("https://abc.supabase.co", "anon", "mapskey", cacheAllowed = { true }, now = { clock })
        val sent = ArrayList<Request>()
        val codes = ArrayDeque(listOf(500, 404, 500, 429, 500, 503))
        val c = client(placePhotos, GoogleCallGate(MemoryStore(), GoogleCallGate.Environment(), { GoogleSpend(photoCache = true) }), sent) { r ->
            if (PlacePhotos.isCachedPhoto(r.url)) reply(r, codes.removeFirst(), "application/json") else reply(r, 200)
        }
        repeat(6) { c.newCall(Request.Builder().url(placePhotos.lead("P$it", "places/P$it/photos/p", 400)!!).build()).execute().close() }
        // Never three outages in a row, so the cache was asked every time.
        assertEquals(6, sent.count { it.url.host == "abc.supabase.co" })
    }

    @Test fun aSavedPlaceIsNotShownFromACopyOlderThanThirtyDays() = runTest {
        val dir = Files.createTempDirectory("places").toFile()
        val http = StubFetcher { """{"id":"A","displayName":{"text":"Alpha"},"location":{"latitude":40.75,"longitude":-73.98}}""" }
        val places = PlacesService(http, "key", dir)
        places.details("A")
        val at = LatLng(40.75, -73.98)
        assertEquals("A", places.cachedMatch("Alpha", at)?.id)
        java.io.File(dir, "place-A.json").setLastModified(System.currentTimeMillis() - 31L * 24 * 3_600_000L)
        assertNull(places.cachedMatch("Alpha", at))
        dir.deleteRecursively()
    }

    @Test fun aDebugBuildAsksNeitherKovasCacheNorGoogle() {
        val gate = GoogleCallGate(MemoryStore(), GoogleCallGate.Environment(isDebugBuild = true))
        val sent = ArrayList<Request>()
        val c = client(photos, gate, sent) { reply(it, 200) }
        assertThrows(GoogleCallRefused::class.java) { c.newCall(Request.Builder().url(photos.lead("A", "places/A/photos/p1", 400)!!).build()).execute() }
        assertThrows(GoogleCallRefused::class.java) { c.newCall(Request.Builder().url("https://places.googleapis.com/v1/places:searchNearby").build()).execute() }
        assertTrue(sent.isEmpty())
    }

    @Test fun googlePhotosAreKeptOnThePhoneForABoundedTimeAndNothingElseIsTouched() {
        val noCache = mapOf("Cache-Control" to "private, max-age=0", "Pragma" to "no-cache", "Expires" to "0")
        // Google's photo answers with a redirect; the image comes from wherever it pointed.
        val image = Request.Builder().url("https://lh3.googleusercontent.com/places/AbC=s400").build()
        val direct = photos.direct("places/A/photos/p1", 400)!!
        val kept = "public, max-age=${PhotoCacheHeaders.MAX_AGE_SECONDS}"
        val h = PhotoCacheHeaders.rewrite(direct.toHttpUrl(), image.url, reply(image, 200, headers = noCache)).headers
        assertEquals(kept, h["Cache-Control"])
        assertNull(h["Pragma"]); assertNull(h["Expires"])
        val lead = photos.lead("A", "places/A/photos/p1", 400)!!.toHttpUrl()
        // Asked of Kova's cache, answered by Google after a fallback: bought from Google, so kept like one.
        assertEquals(kept, PhotoCacheHeaders.rewrite(lead, image.url, reply(image, 200, headers = noCache)).headers["Cache-Control"])
        assertEquals(kept, PhotoCacheHeaders.rewrite(lead, direct.toHttpUrl(), reply(image, 200, headers = noCache)).headers["Cache-Control"])
        // Kova's photo cache (or its signed Storage link) says how long its photo may be kept; that is left as it is.
        val served = mapOf("Cache-Control" to "public, max-age=3600")
        assertEquals("public, max-age=3600", PhotoCacheHeaders.rewrite(lead, lead, reply(image, 200, headers = served)).headers["Cache-Control"])
        assertEquals("public, max-age=3600", PhotoCacheHeaders.rewrite(lead, "https://abc.supabase.co/storage/v1/object/sign/photos/A.jpg".toHttpUrl(), reply(image, 200, headers = served)).headers["Cache-Control"])
        val other = Request.Builder().url("https://tiles.kovamaps.com/lanes/v1/manifest.json").build()
        assertEquals("private, max-age=0", PhotoCacheHeaders.rewrite(other.url, other.url, reply(other, 200, headers = noCache)).headers["Cache-Control"])
        // An error page or a non-image is never kept.
        val photo = photos.direct("places/A/photos/p1", 400)!!.toHttpUrl()
        assertEquals("private, max-age=0", PhotoCacheHeaders.rewrite(photo, image.url, reply(image, 200, "application/json", noCache)).headers["Cache-Control"])
        assertEquals("private, max-age=0", PhotoCacheHeaders.rewrite(photo, image.url, reply(image, 403, headers = noCache)).headers["Cache-Control"])
    }

    @Test fun aRedirectToGoogleIsCountedAndADirectCallOnlyOnce() {
        val store = MemoryStore()
        val gate = GoogleCallGate(store, GoogleCallGate.Environment(), { GoogleSpend(dailyPhotoBudget = 1) })
        val server = okhttp3.mockwebserver.MockWebServer()
        val toGoogle = okhttp3.mockwebserver.MockResponse().setResponseCode(302)
            .setHeader("Location", "http://places.googleapis.com/v1/places/ChIJ1/photos/AbC/media?maxWidthPx=400")
        server.enqueue(toGoogle)
        server.enqueue(okhttp3.mockwebserver.MockResponse().setHeader("Content-Type", "image/jpeg").setBody("img"))
        server.enqueue(toGoogle)
        server.start()
        try {
            val client = OkHttpClient.Builder().proxy(server.toProxyAddress())
                .addInterceptor(gate.interceptor).addNetworkInterceptor(gate.networkGuard).build()
            fun get() = client.newCall(Request.Builder().url("http://images.kova.test/photo.jpg").build()).execute().use { it.code }
            // The redirected photo is bought, and counted, once.
            assertEquals(200, get())
            assertEquals(1, store.count)
            assertEquals(2, server.requestCount)
            // The day's one photo is spent: the next redirect to Google stops at the guard.
            assertThrows(GoogleCallRefused::class.java) { get() }
            assertEquals(3, server.requestCount)
            assertEquals(1, store.count)
            // A Places request the app asked for directly is counted once by the gate, not again per hop.
            store.count = 0
            store.dataCount = 0
            server.enqueue(okhttp3.mockwebserver.MockResponse().setBody("{}"))
            client.newCall(Request.Builder().url("http://places.googleapis.com/v1/places/ChIJ1").build()).execute().close()
            assertEquals(1, store.dataCount)
        } finally {
            server.shutdown()
        }
    }

    @Test fun aCacheThatRedirectsToAGooglePhotoIsCountedButAFallbackOnlyOnce() {
        val store = MemoryStore()
        val gate = GoogleCallGate(store, GoogleCallGate.Environment(), { GoogleSpend(dailyPhotoBudget = 5, photoCache = true) })
        val server = okhttp3.mockwebserver.MockWebServer()
        server.start()
        try {
            // Plain http through the local proxy, so "Google" here is this server.
            val placePhotos = PlacePhotos(server.url("/").toString().trimEnd('/'), "anon", "mapskey", cacheAllowed = { true }, googleBase = "http://places.googleapis.com")
            val client = OkHttpClient.Builder().proxy(server.toProxyAddress())
                .addInterceptor(placePhotos.interceptor).addInterceptor(gate.interceptor).addNetworkInterceptor(gate.networkGuard).build()
            // The cache answers with a redirect to a Google photo: that photo is bought, so it is counted.
            server.enqueue(okhttp3.mockwebserver.MockResponse().setResponseCode(302)
                .setHeader("Location", "http://places.googleapis.com/v1/places/A/photos/p/media?maxWidthPx=400"))
            server.enqueue(okhttp3.mockwebserver.MockResponse().setHeader("Content-Type", "image/jpeg").setBody("img"))
            client.newCall(Request.Builder().url(placePhotos.lead("A", "places/A/photos/p", 400)!!).build()).execute().close()
            assertEquals(1, store.count)
            assertEquals(1, store.cachedPhotoCount)
            // The cache fails and the app falls back to Google: counted once (by the app gate), not again on the wire.
            server.enqueue(okhttp3.mockwebserver.MockResponse().setResponseCode(500))
            server.enqueue(okhttp3.mockwebserver.MockResponse().setHeader("Content-Type", "image/jpeg").setBody("img"))
            client.newCall(Request.Builder().url(placePhotos.lead("B", "places/B/photos/p", 400)!!).build()).execute().close()
            assertEquals(2, store.count)
            assertEquals(4, server.requestCount)
            // The fallback's marker never leaves the phone.
            repeat(3) { server.takeRequest() }
            assertNull(server.takeRequest().getHeader(GoogleCallGate.FALLBACK_HEADER))
        } finally {
            server.shutdown()
        }
    }

    @Test fun aRetriedRequestIsCountedLikeAnyOther() {
        val store = MemoryStore()
        val gate = GoogleCallGate(store, GoogleCallGate.Environment())
        val server = okhttp3.mockwebserver.MockWebServer()
        // A first call leaves a pooled connection; the second call's request lands on it and the
        // server drops it, which OkHttp answers by retrying on a fresh connection.
        server.enqueue(okhttp3.mockwebserver.MockResponse().setBody("{}"))
        server.enqueue(okhttp3.mockwebserver.MockResponse().setSocketPolicy(okhttp3.mockwebserver.SocketPolicy.DISCONNECT_AFTER_REQUEST))
        server.enqueue(okhttp3.mockwebserver.MockResponse().setBody("{}"))
        server.start()
        try {
            val client = OkHttpClient.Builder().proxy(server.toProxyAddress())
                .addInterceptor(gate.interceptor).addNetworkInterceptor(gate.networkGuard).build()
            fun get() = client.newCall(Request.Builder().url("http://places.googleapis.com/v1/places/ChIJ1").build()).execute().use { it.code }
            assertEquals(200, get())
            assertEquals(200, get())
            // Three requests reached "Google" (the retry among them) and all three were counted.
            assertEquals(3, server.requestCount)
            assertEquals(3, store.dataCount)
        } finally {
            server.shutdown()
        }
    }

    @Test fun whenTheCachesStorageLinkFailsThePhotoComesFromGoogle() {
        val store = MemoryStore()
        val gate = GoogleCallGate(store, GoogleCallGate.Environment(), { GoogleSpend(photoCache = true) })
        val server = okhttp3.mockwebserver.MockWebServer()
        server.start()
        try {
            val placePhotos = PlacePhotos(server.url("/").toString().trimEnd('/'), "anon", "mapskey", cacheAllowed = { true }, googleBase = "http://places.googleapis.com")
            val client = OkHttpClient.Builder().proxy(server.toProxyAddress())
                .addInterceptor(placePhotos.interceptor).addInterceptor(gate.interceptor).addNetworkInterceptor(gate.networkGuard).build()
            server.enqueue(okhttp3.mockwebserver.MockResponse().setResponseCode(302).setHeader("Location", server.url("/storage/v1/object/sign/A.jpg")))
            server.enqueue(okhttp3.mockwebserver.MockResponse().setResponseCode(404))
            server.enqueue(okhttp3.mockwebserver.MockResponse().setHeader("Content-Type", "image/jpeg").setBody("img"))
            val code = client.newCall(Request.Builder().url(placePhotos.lead("A", "places/A/photos/p", 400)!!).build()).execute().use { it.code }
            assertEquals(200, code)
            assertEquals(3, server.requestCount)
            assertEquals(1, store.count)
        } finally {
            server.shutdown()
        }
    }

    @Test fun theCacheSwitchedOffByTowerIsRefusedAtTheGateAndGoogleDecides() {
        val store = MemoryStore()
        var spend = GoogleSpend(photoCache = true)
        val gate = GoogleCallGate(store, GoogleCallGate.Environment(), { spend })
        val sent = ArrayList<Request>()
        // The screen built the address while the cache was on; Tower turned it off since.
        val placePhotos = PlacePhotos("https://abc.supabase.co", "anon", "mapskey", cacheAllowed = { true })
        val url = placePhotos.lead("A", "places/A/photos/p", 400)!!
        spend = GoogleSpend(photoCache = false)
        val c = client(placePhotos, gate, sent) { reply(it, 200) }
        c.newCall(Request.Builder().url(url).build()).execute().close()
        assertEquals(listOf("places.googleapis.com"), sent.map { it.url.host })
        assertEquals(1, store.count)
    }

    @Test fun aGzippedQuotaReplyIsReadAsOne() {
        val body = """{"error":{"code":403,"status":"RESOURCE_EXHAUSTED"}}"""
        val zipped = okio.Buffer().also { b -> okio.GzipSink(b).use { it.write(okio.Buffer().writeUtf8(body), body.length.toLong()) } }
        val request = Request.Builder().url("https://places.googleapis.com/v1/places/A/photos/p/media").build()
        val response = Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(403).message("")
            .header("Content-Encoding", "gzip").body(zipped.readByteString().toResponseBody("application/json".toMediaType())).build()
        assertTrue(GoogleCallGate.isQuotaError(403) { GoogleCallGate.rawBodyText(response) })
    }

    @Test fun theSearchBoxAsksAutocompleteOnlyAboutTyping() {
        val guard = com.kovamaps.android.ui.map.AutocompleteGuard()
        val typed = guard.begin("cof")!!
        assertNull(guard.begin("c"))
        // A picked suggestion (or a submitted search) is put in the box by the app: never asked about,
        // and a reply to what was typed before is dropped.
        guard.setByApp("Coffee House")
        assertNull(guard.begin("Coffee House"))
        assertFalse(guard.isCurrent(typed))
        // Typing the same words back asks again, and its reply counts.
        guard.setByUser()
        val again = guard.begin("Coffee House")!!
        assertTrue(guard.isCurrent(again))
        // The same typed words again while their suggestions show (typed away and back within the
        // debounce): not asked twice, and the list is left alone.
        guard.setByUser()
        assertEquals(com.kovamaps.android.ui.map.AutocompleteGuard.SHOWING, guard.begin("Coffee House"))
        // A failed question may be asked again; so may anything after the box was cleared.
        // Only the question that failed is forgotten: an older token leaves a newer one alone.
        guard.failed("Coffee House", again - 1)
        assertEquals(com.kovamaps.android.ui.map.AutocompleteGuard.SHOWING, guard.begin("Coffee House"))
        guard.failed("Coffee House", again)
        assertTrue(guard.begin("Coffee House")!! >= 0)
        assertNull(guard.begin(""))
        assertTrue(guard.begin("Coffee House")!! >= 0)
    }

    @Test fun aSpendIsCheckedAndCountedAgainstOneDay() {
        // The clock moves on with every reading, so midnight falls in the middle of a check: the
        // check and the count still read one snapshot of the day, saved together.
        val zone = java.time.ZoneId.of("America/New_York")
        val midnight = java.time.ZonedDateTime.of(2026, 11, 28, 0, 0, 0, 0, zone).toInstant().toEpochMilli()
        var clock = midnight - 1
        val store = MemoryStore().apply { day = "2026-11-27"; dataCount = 4; count = 7 }
        val gate = GoogleCallGate(store, GoogleCallGate.Environment(), { GoogleSpend(dailyBudget = 5) }, { clock.also { clock += 1 } }, { zone })
        assertEquals(GoogleCallGate.Answer.ALLOWED, gate.spend(GoogleCallGate.Kind.DATA))
        // Counted on the day it was checked against, with that day's other counts kept beside it.
        assertEquals("2026-11-27", store.day)
        assertEquals(5, store.dataCount)
        assertEquals(7, store.count)
        // The next one is tomorrow's first.
        assertEquals(GoogleCallGate.Answer.ALLOWED, gate.spend(GoogleCallGate.Kind.DATA))
        assertEquals("2026-11-28", store.day)
        assertEquals(1, store.dataCount)
        assertEquals(0, store.count)
    }

    @Test fun refusedAttemptsAlsoKeepTowersSwitchesFresh() {
        var used = 0
        var spend = GoogleSpend(enabled = false)
        val gate = GoogleCallGate(MemoryStore(), GoogleCallGate.Environment(), { spend }, onUse = { used++ })
        // Switched off: still asks Tower, so turning it back on reaches the running app.
        assertEquals(GoogleCallGate.Answer.SWITCHED_OFF, gate.spend(GoogleCallGate.Kind.DATA))
        assertEquals(1, used)
        spend = GoogleSpend()
        assertEquals(GoogleCallGate.Answer.ALLOWED, gate.spend(GoogleCallGate.Kind.DATA))
        assertEquals(2, used)
        // A debug build never asks on Google's account.
        val off = GoogleCallGate(MemoryStore(), GoogleCallGate.Environment(isDebugBuild = true), onUse = { used++ })
        off.spend(GoogleCallGate.Kind.DATA)
        assertEquals(2, used)
    }

    @Test fun theFallbackMarkerNeverReachesTheImageCdnAndACdn429IsNoPlacesQuota() {
        val store = MemoryStore()
        val gate = GoogleCallGate(store, GoogleCallGate.Environment(), { GoogleSpend(photoCache = true) })
        val server = okhttp3.mockwebserver.MockWebServer()
        server.start()
        try {
            val placePhotos = PlacePhotos(server.url("/").toString().trimEnd('/'), "anon", "mapskey", cacheAllowed = { true }, googleBase = "http://places.googleapis.com")
            val client = OkHttpClient.Builder().proxy(server.toProxyAddress())
                .addInterceptor(placePhotos.interceptor).addInterceptor(gate.interceptor).addNetworkInterceptor(gate.networkGuard).build()
            val toCdn = okhttp3.mockwebserver.MockResponse().setResponseCode(302).setHeader("Location", "http://lh3.googleusercontent.com/places/AbC=s400")
            // Cache down, Google's photo redirects to its image CDN, which serves it.
            server.enqueue(okhttp3.mockwebserver.MockResponse().setResponseCode(500))
            server.enqueue(toCdn)
            server.enqueue(okhttp3.mockwebserver.MockResponse().setHeader("Content-Type", "image/jpeg").setBody("img"))
            assertEquals(200, client.newCall(Request.Builder().url(placePhotos.lead("A", "places/A/photos/p", 400)!!).build()).execute().use { it.code })
            repeat(3) { val r = server.takeRequest(); assertNull(r.requestUrl.toString(), r.getHeader(GoogleCallGate.FALLBACK_HEADER)) }
            // A direct photo whose CDN answers 429: that is the CDN, not a Places quota.
            server.enqueue(toCdn)
            server.enqueue(okhttp3.mockwebserver.MockResponse().setResponseCode(429))
            client.newCall(Request.Builder().url("http://places.googleapis.com/v1/places/B/photos/p/media?maxWidthPx=400").build()).execute().close()
            assertEquals(0L, store.pausedUntil)
        } finally {
            server.shutdown()
        }
    }

    @Test fun eachRequestLetThroughKeepsTowersSwitchesFresh() {
        var used = 0
        val gate = GoogleCallGate(MemoryStore(), GoogleCallGate.Environment(), { GoogleSpend(dailyBudget = 1) }, onUse = { used++ })
        assertEquals(GoogleCallGate.Answer.ALLOWED, gate.spend(GoogleCallGate.Kind.DATA))
        assertEquals(GoogleCallGate.Answer.BUDGET_SPENT, gate.spend(GoogleCallGate.Kind.DATA))
        // Over budget still asks Tower: a raised budget reaches the running app.
        assertEquals(2, used)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun autocompleteLetsARequestForTheSameTextFinishAndCancelsOneForOtherText() = runTest {
        val scope = TestScope(StandardTestDispatcher(testScheduler))
        val asked = ArrayList<String>()
        var shown: List<String> = emptyList()
        val guard = com.kovamaps.android.ui.map.AutocompleteGuard()
        val box = kotlinx.coroutines.flow.MutableStateFlow("")
        val runner = com.kovamaps.android.ui.map.AutocompleteRunner<String>(scope, guard,
            fetch = { text -> asked += text; kotlinx.coroutines.delay(1_000); listOf("$text!") },
            publish = { shown = it })
        val watching = runner.start(box)
        fun type(text: String) { guard.setByUser(); box.value = text }
        type("Coffee"); scope.advanceTimeBy(230)
        assertEquals(listOf("Coffee"), asked)
        // Typed away and back within the pause while that request is on its way (it takes a second):
        // the debounced "Coffee" arrives with the request still running, which is left to finish.
        type("Coffees"); scope.advanceTimeBy(100); type("Coffee"); scope.advanceTimeBy(230)
        assertTrue(shown.isEmpty())
        scope.advanceTimeBy(1_000)
        assertEquals(listOf("Coffee"), asked)
        assertEquals(listOf("Coffee!"), shown)
        // Other text cancels it and asks for that instead.
        type("Tea"); scope.advanceTimeBy(230)
        type("Teas"); scope.advanceTimeBy(230)
        scope.advanceTimeBy(1_100)
        assertEquals(listOf("Coffee", "Tea", "Teas"), asked)
        assertEquals(listOf("Teas!"), shown)
        // A search submitted meanwhile: the request for what was typed is dropped, the app's own
        // text is not asked about, and the list is cleared.
        type("Cake"); scope.advanceTimeBy(230)
        guard.setByApp("Cake shop"); box.value = "Cake shop"
        scope.advanceTimeBy(1_000)
        assertEquals(listOf("Coffee", "Tea", "Teas", "Cake"), asked)
        assertTrue(shown.isEmpty())
        // A reply that lands after the app answered the box is dropped too.
        type("Pie"); scope.advanceTimeBy(230)
        guard.setByApp("Pie")
        scope.advanceTimeBy(1_100)
        assertTrue(shown.isEmpty())
        // Pressing Enter while "Pies" is on its way, then retyping it: the request already paid for
        // is kept and its reply shown, not cancelled and asked again.
        type("Pies"); scope.advanceTimeBy(230)
        guard.setByApp("Pies")
        type("Pie"); scope.advanceTimeBy(50); type("Pies"); scope.advanceTimeBy(230)
        scope.advanceTimeBy(1_100)
        assertEquals(1, asked.count { it == "Pies" })
        assertEquals(listOf("Pies!"), shown)
        // And it stands: typed away and back afterwards, still asked only once.
        type("Pie"); scope.advanceTimeBy(50); type("Pies"); scope.advanceTimeBy(1_500)
        assertEquals(1, asked.count { it == "Pies" })
        assertEquals(listOf("Pies!"), shown)
        // Clearing the box drops a reply on its way.
        type("Jam"); scope.advanceTimeBy(230)
        guard.dropPending()
        scope.advanceTimeBy(1_100)
        assertEquals(listOf("Pies!"), shown)
        // Cleared while on its way, then the same words typed back: that request is kept and shown.
        type("Toast"); scope.advanceTimeBy(230)
        guard.dropPending()
        type("Toas"); scope.advanceTimeBy(50); type("Toast"); scope.advanceTimeBy(230)
        scope.advanceTimeBy(1_100)
        assertEquals(1, asked.count { it == "Toast" })
        assertEquals(listOf("Toast!"), shown)
        // Enter pressed, the reply lands (and is dropped), then the same words are typed back: the
        // reply that already came is shown, not bought again.
        type("Soup"); scope.advanceTimeBy(230)
        guard.setByApp("Soup")
        scope.advanceTimeBy(1_100)
        assertEquals(listOf("Toast!"), shown)
        type("Sou"); scope.advanceTimeBy(50); type("Soup"); scope.advanceTimeBy(230)
        assertEquals(1, asked.count { it == "Soup" })
        assertEquals(listOf("Soup!"), shown)
        // On its way, then the app puts the same words in the box itself (a recent search tapped):
        // the request is cancelled and the list cleared, and nothing more is asked.
        type("Stew"); scope.advanceTimeBy(230)
        type("Stewx"); scope.advanceTimeBy(50)
        guard.setByApp("Stew"); box.value = "Stew"
        scope.advanceTimeBy(1_500)
        assertEquals(1, asked.count { it == "Stew" })
        assertEquals(0, asked.count { it == "Stewx" })
        assertTrue(shown.isEmpty())
        watching.cancel()
    }

    // MARK: The car's search box

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun theCarSearchesWhenTypingPausesNotOnEveryKey() = runTest {
        val scope = TestScope(StandardTestDispatcher(testScheduler))
        val searched = ArrayList<String>()
        val typing = TypingSearch(scope) { searched += it; true }
        for (text in listOf("c", "co", "cof", "coff", "coffe", "coffee")) { typing.typed(text); scope.advanceTimeBy(150) }
        scope.advanceUntilIdle()
        assertEquals(listOf("coffee"), searched)
        // The same text again (a trailing space, a re-sent callback) is not searched again.
        typing.typed("coffee "); scope.advanceUntilIdle()
        assertEquals(listOf("coffee"), searched)
        // Too short: nothing.
        typing.typed("ab"); scope.advanceUntilIdle()
        assertEquals(listOf("coffee"), searched)
        // Search on the keyboard goes at once and cancels a search still waiting.
        typing.typed("pizza place")
        scope.advanceTimeBy(100)
        typing.submitted("pizza")
        scope.runCurrent()
        assertEquals(listOf("coffee", "pizza"), searched)
        scope.advanceUntilIdle()
        assertEquals(listOf("coffee", "pizza"), searched)
        // Submitting what is still in its pause searches at once, and only once.
        typing.typed("tacos"); typing.submitted("tacos"); scope.runCurrent()
        assertEquals(listOf("coffee", "pizza", "tacos"), searched)
        scope.advanceUntilIdle()
        assertEquals(listOf("coffee", "pizza", "tacos"), searched)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun aFailedCarSearchIsRetriedBySearchOrNewTextNeverByAReplay() = runTest {
        val scope = TestScope(StandardTestDispatcher(testScheduler))
        val searched = ArrayList<String>()
        var online = false
        val typing = TypingSearch(scope) { searched += it; online }
        typing.typed("coffee"); scope.advanceUntilIdle()
        // The host replaying the same text as it rebuilds the screen: no new search, however often.
        repeat(3) { typing.typed("coffee "); scope.advanceUntilIdle() }
        assertEquals(listOf("coffee"), searched)
        // Search on the keyboard retries it.
        online = true
        typing.submitted("coffee"); scope.advanceUntilIdle()
        assertEquals(listOf("coffee", "coffee"), searched)
        // Then it stands: the same text again is not searched again.
        typing.typed("coffee"); scope.advanceUntilIdle()
        assertEquals(listOf("coffee", "coffee"), searched)
        // A failure on other text is retried once the driver types something new and back.
        online = false
        typing.typed("tea"); scope.advanceUntilIdle()
        typing.typed("teas"); scope.advanceUntilIdle()
        online = true
        typing.typed("tea"); scope.advanceUntilIdle()
        assertEquals(listOf("coffee", "coffee", "tea", "teas", "tea"), searched)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun clearingTheCarSearchBoxStopsTheSpinner() = runTest {
        val scope = TestScope(StandardTestDispatcher(testScheduler))
        var idle = 0
        val searched = ArrayList<String>()
        val typing = TypingSearch(scope, onIdle = { idle++ }) { searched += it; kotlinx.coroutines.delay(5_000); true }
        typing.typed("coffee")
        scope.advanceTimeBy(TypingSearch.PAUSE_MS + 100)
        assertEquals(listOf("coffee"), searched)
        // Still searching when the driver clears the box: the search stops and the screen hears of it.
        typing.typed("co")
        assertEquals(1, idle)
        // Nothing waiting: clearing again says nothing.
        typing.typed("")
        assertEquals(1, idle)
        scope.advanceUntilIdle()
        assertEquals(listOf("coffee"), searched)
    }
}
