package com.kovamaps.android

import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.net.GoogleCallGate
import com.kovamaps.android.data.net.GoogleCallGate.Answer
import com.kovamaps.android.data.net.GoogleCallRefused
import com.kovamaps.android.data.remote.ClientCheckIn
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteConfig.GoogleSpend
import com.kovamaps.android.ui.place.CARD_PHOTO_COUNT
import com.kovamaps.android.ui.place.cardPhotos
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
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.ZoneId

/** Every Google Places request is billed: where it may go at all, the per-device daily limits, Tower's switch, and what the place card asks for. */
class GoogleCallGateTests {
    private class MemoryStore : GoogleCallGate.Store {
        override var day = ""
        override var count = 0
        override var dataCount = 0
        override var autocompleteCount = 0
        override var cachedPhotoCount = 0
        override var pausedUntil = 0L
    }

    private val store = MemoryStore()
    private var spend = GoogleSpend()
    // Noon in New York on 2026-11-27.
    private var clock = java.time.ZonedDateTime.of(2026, 11, 27, 12, 0, 0, 0, ZoneId.of("America/New_York")).toInstant().toEpochMilli()
    /** A release build on a phone: the only place Google may be called. */
    private var environment = GoogleCallGate.Environment()
    private fun gate(store: GoogleCallGate.Store = this.store) = GoogleCallGate(store, environment, { spend }, { clock }, { ZoneId.of("America/New_York") })

    private val photo = "https://places.googleapis.com/v1/places/ChIJ1/photos/AbC/media?maxWidthPx=660&key=k"

    // MARK: The budget

    @Test fun aPhoneBuysOnlySoManyPhotosInADay() {
        spend = GoogleSpend(dailyPhotoBudget = 3)
        val gate = gate()
        assertEquals(listOf(Answer.ALLOWED, Answer.ALLOWED, Answer.ALLOWED, Answer.BUDGET_SPENT, Answer.BUDGET_SPENT), List(5) { gate.spend() })
        assertEquals(3, gate.usedToday)
        // Asking is free: only a photo that goes out is counted.
        assertEquals(Answer.BUDGET_SPENT, gate.check())
        assertEquals(3, gate.usedToday)
        assertEquals(300, GoogleSpend().dailyPhotoBudget)
        assertEquals(300, GoogleSpend().dailyBudget)
    }

    @Test fun theCountSurvivesARestartAndStartsAgainAtLocalMidnight() {
        spend = GoogleSpend(dailyPhotoBudget = 2)
        gate().spend()
        gate().spend()
        // A new process over the same stored count.
        assertEquals(Answer.BUDGET_SPENT, gate().spend())
        assertEquals("2026-11-27", store.day)
        // 23:59 the same local day is still spent; a minute later it is tomorrow.
        clock += (12 * 60 - 1) * 60_000L
        assertEquals(Answer.BUDGET_SPENT, gate().check())
        clock += 60_000L
        assertEquals(0, gate().usedToday)
        assertEquals(Answer.ALLOWED, gate().spend())
        assertEquals("2026-11-28", store.day)
        assertEquals(1, store.count)
    }

    @Test fun towersSwitchStopsPhotosAndARaisedBudgetLetsThemBackAtOnce() {
        spend = GoogleSpend(enabled = false)
        val gate = gate()
        assertEquals(Answer.SWITCHED_OFF, gate.spend())
        assertEquals(0, gate.usedToday)
        spend = GoogleSpend(dailyPhotoBudget = 1)
        assertEquals(Answer.ALLOWED, gate.spend())
        assertEquals(Answer.BUDGET_SPENT, gate.spend())
        spend = GoogleSpend(dailyPhotoBudget = 5)
        assertEquals(Answer.ALLOWED, gate.spend())
    }

    @Test fun googlesQuotaPauseLeavesKovasPhotoCacheAlone() {
        spend = GoogleSpend(photoCache = true)
        val gate = gate()
        gate.reportQuotaExceeded()
        assertEquals(Answer.QUOTA_PAUSED, gate.check(GoogleCallGate.Kind.DATA))
        assertEquals(Answer.QUOTA_PAUSED, gate.check(GoogleCallGate.Kind.AUTOCOMPLETE))
        assertEquals(Answer.ALLOWED, gate.spend(GoogleCallGate.Kind.CACHED_PHOTO))
    }

    @Test fun aQuotaErrorFromGoogleStopsPhotosForAnHour() {
        val gate = gate()
        gate.reportQuotaExceeded()
        assertEquals(Answer.QUOTA_PAUSED, gate.spend())
        assertEquals(0, gate.usedToday)
        // Remembered across a restart too.
        assertEquals(Answer.QUOTA_PAUSED, gate().check())
        clock += GoogleCallGate.QUOTA_PAUSE_MS
        assertEquals(Answer.ALLOWED, gate.spend())
    }

    // MARK: Where Google may be called at all

    @Test fun debugBuildsEmulatorsAndTestsAreOffUnlessTurnedOnOnPurpose() {
        for (env in listOf(
            GoogleCallGate.Environment(isDebugBuild = true),
            GoogleCallGate.Environment(isEmulator = true),
            GoogleCallGate.Environment(isRunningTests = true),
            // A test run stays off even in a build made with KOVA_ENABLE_GOOGLE.
            GoogleCallGate.Environment(isRunningTests = true, isDebugBuild = true, forceEnabled = true),
        )) {
            environment = env
            val gate = gate()
            for (kind in GoogleCallGate.Kind.entries) assertEquals("$env $kind", Answer.OFF_IN_THIS_BUILD, gate.spend(kind))
            assertEquals(0, gate.usedToday + gate.dataUsedToday)
        }
        for (env in listOf(
            GoogleCallGate.Environment(),
            GoogleCallGate.Environment(isDebugBuild = true, forceEnabled = true),
            GoogleCallGate.Environment(isEmulator = true, forceEnabled = true),
        )) {
            environment = env
            assertEquals(env.toString(), Answer.ALLOWED, gate().check(GoogleCallGate.Kind.DATA))
        }
    }

    @Test fun emulatorsAreToldApartFromPhones() {
        val E = GoogleCallGate.Environment
        assertTrue(E.isEmulator("google/sdk_gphone64_arm64/emu64a:15/AE3A.240806.005/1:userdebug/dev-keys", "sdk_gphone64_arm64", "ranchu", "sdk_gphone64_arm64", "Google"))
        assertTrue(E.isEmulator("generic/sdk/generic:8.1.0/OSM1/1:eng/test-keys", "Android SDK built for x86", "goldfish", "sdk", "unknown"))
        assertTrue(E.isEmulator("robolectric", "robolectric", "robolectric", "robolectric", "robolectric"))
        assertTrue(E.isEmulator("x", "Custom Phone", "vbox86", "vbox86p", "Genymotion"))
        assertFalse(E.isEmulator("google/husky/husky:15/AP4A.250105.002/1:user/release-keys", "Pixel 8 Pro", "husky", "husky", "Google"))
        assertFalse(E.isEmulator("samsung/dm3qxxx/dm3q:14/UP1A.231005.007/S918BXXU3BWK1:user/release-keys", "SM-S918B", "qcom", "dm3qxxx", "samsung"))
    }

    @Test fun searchesAndPlaceCardsHaveTheirOwnDailyBudget() {
        spend = GoogleSpend(dailyBudget = 2, dailyPhotoBudget = 1, photoCache = true)
        val gate = gate()
        assertEquals(Answer.ALLOWED, gate.spend(GoogleCallGate.Kind.DATA))
        assertEquals(Answer.ALLOWED, gate.spend(GoogleCallGate.Kind.DATA))
        assertEquals(Answer.BUDGET_SPENT, gate.spend(GoogleCallGate.Kind.DATA))
        // Photos are counted apart, autocomplete at twice the data budget, Kova's photo cache at three times the photo one.
        assertEquals(Answer.ALLOWED, gate.spend(GoogleCallGate.Kind.PHOTO))
        repeat(3) { assertEquals(Answer.ALLOWED, gate.spend(GoogleCallGate.Kind.CACHED_PHOTO)) }
        assertEquals(Answer.BUDGET_SPENT, gate.spend(GoogleCallGate.Kind.CACHED_PHOTO))
        repeat(4) { assertEquals(Answer.ALLOWED, gate.spend(GoogleCallGate.Kind.AUTOCOMPLETE)) }
        assertEquals(Answer.BUDGET_SPENT, gate.spend(GoogleCallGate.Kind.AUTOCOMPLETE))
        assertEquals(4, gate.autocompleteUsedToday)
        assertEquals(2, gate.dataUsedToday)
        assertEquals(1, gate.usedToday)
        // Both start again at local midnight.
        clock += 12 * 3_600_000L
        assertEquals(Answer.ALLOWED, gate().spend(GoogleCallGate.Kind.DATA))
        assertEquals(1, store.dataCount)
        assertEquals(0, store.count)
        assertEquals(0, store.autocompleteCount)
        // Tower's switch stops every kind, cached photos included.
        spend = GoogleSpend(enabled = false)
        for (kind in GoogleCallGate.Kind.entries) assertEquals(Answer.SWITCHED_OFF, gate().spend(kind))
    }

    @Test fun eachRequestIsCountedForWhatItCosts() {
        fun kind(url: String) = GoogleCallGate.kindOf(url.toHttpUrl())
        assertEquals(GoogleCallGate.Kind.PHOTO, kind(photo))
        assertEquals(GoogleCallGate.Kind.DATA, kind("https://places.googleapis.com/v1/places:searchNearby"))
        assertEquals(GoogleCallGate.Kind.DATA, kind("https://places.googleapis.com/v1/places:searchText"))
        assertEquals(GoogleCallGate.Kind.DATA, kind("https://places.googleapis.com/v1/places/ChIJ1"))
        assertEquals(GoogleCallGate.Kind.AUTOCOMPLETE, kind("https://places.googleapis.com/v1/places:autocomplete"))
        assertEquals(GoogleCallGate.Kind.CACHED_PHOTO, kind("https://abc.supabase.co/functions/v1/google/places/photo-cached?place=ChIJ1&w=400"))
        for (other in listOf(
            "https://routes.googleapis.com/directions/v2:computeRoutes",
            "https://lh3.googleusercontent.com/places/AbC=s660",
            "https://tiles.kovamaps.com/lanes/v1/manifest.json",
            "https://abc.supabase.co/functions/v1/google/places/photo?name=x",
        )) assertEquals(other, null, kind(other))
    }

    // MARK: On the HTTP client

    @Test fun onlyAPlacesPhotoIsAPhoto() {
        assertTrue(GoogleCallGate.isPhoto(photo.toHttpUrl()))
        for (other in listOf(
            "https://places.googleapis.com/v1/places/ChIJ1",
            "https://places.googleapis.com/v1/places:searchNearby",
            "https://routes.googleapis.com/directions/v2:computeRoutes",
            "https://lh3.googleusercontent.com/places/AbC=s660",
            "https://webcams.nyctmc.org/api/cameras/1/image/media",
            "https://tiles.kovamaps.com/lanes/v1/manifest.json",
        )) assertFalse(other, GoogleCallGate.isPhoto(other.toHttpUrl()))
    }

    /** The app's client with the gate on it, and the network answered in place. */
    private fun client(gate: GoogleCallGate, sent: MutableList<String>, status: () -> Int = { 200 }) = OkHttpClient.Builder()
        .addInterceptor(gate.interceptor)
        .addInterceptor(Interceptor { chain ->
            sent += chain.request().url.toString()
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(status()).message("")
                .body("".toResponseBody("image/jpeg".toMediaType())).build()
        })
        .build()

    @Test fun aPhotoOverTheBudgetNeverLeavesThePhoneAndEverythingElsePasses() {
        spend = GoogleSpend(dailyPhotoBudget = 2)
        val sent = ArrayList<String>()
        val client = client(gate(), sent)
        fun get(url: String) = client.newCall(Request.Builder().url(url).build()).execute().use { it.code }
        assertEquals(200, get(photo))
        assertEquals(200, get(photo.replace("AbC", "DeF")))
        assertThrows(GoogleCallRefused::class.java) { get(photo.replace("AbC", "GhI")) }
        assertEquals(2, sent.size)
        // A place card's details is a data call: counted on its own budget, not refused by the photo one.
        assertEquals(200, get("https://places.googleapis.com/v1/places/ChIJ1"))
        assertEquals(1, store.dataCount)
        // A route is not Google Places: never counted, never refused.
        assertEquals(200, get("https://routes.googleapis.com/directions/v2:computeRoutes"))
        assertEquals(2, store.count)
        assertEquals(4, sent.size)
    }

    @Test fun kovasPhotoCacheIsRefusedWhileTowerHasItOff() {
        assertEquals(Answer.SWITCHED_OFF, gate().spend(GoogleCallGate.Kind.CACHED_PHOTO))
        spend = GoogleSpend(photoCache = true)
        assertEquals(Answer.ALLOWED, gate().spend(GoogleCallGate.Kind.CACHED_PHOTO))
    }

    @Test fun a429OnAPhotoPausesTheRest() {
        spend = GoogleSpend(photoCache = true)
        val sent = ArrayList<String>()
        var status = 429
        val client = client(gate(), sent) { status }
        fun get(url: String) = client.newCall(Request.Builder().url(url).build()).execute().use { it.code }
        assertEquals(429, get(photo))
        status = 200
        assertThrows(GoogleCallRefused::class.java) { get(photo) }
        assertEquals(1, sent.size)
        // A 429 on a search is the same Places quota: everything pauses.
        store.pausedUntil = 0
        status = 429
        get("https://places.googleapis.com/v1/places/ChIJ1")
        assertTrue(store.pausedUntil > 0)
        status = 200
        assertThrows(GoogleCallRefused::class.java) { get("https://places.googleapis.com/v1/places:searchNearby") }
        // Google's documented photo-quota 403 pauses too; a key problem (any other 403) does not.
        store.pausedUntil = 0
        status = 403
        var body = """{"error":{"code":403,"status":"PERMISSION_DENIED","message":"Requests from this Android client application are blocked."}}"""
        val c403 = OkHttpClient.Builder().addInterceptor(gate().interceptor).addInterceptor(Interceptor { chain ->
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(status).message("")
                .body(body.toResponseBody("application/json".toMediaType())).build()
        }).build()
        c403.newCall(Request.Builder().url(photo).build()).execute().close()
        assertEquals(0L, store.pausedUntil)
        body = """{"error":{"code":403,"status":"RESOURCE_EXHAUSTED","message":"Quota exceeded"}}"""
        c403.newCall(Request.Builder().url(photo).build()).execute().close()
        assertTrue(store.pausedUntil > 0)
        // A 429 from anything else (a route, Kova's photo cache) is not a Places quota.
        store.pausedUntil = 0
        status = 429
        get("https://routes.googleapis.com/directions/v2:computeRoutes")
        get("https://abc.supabase.co/functions/v1/google/places/photo-cached?place=ChIJ1&w=400")
        assertEquals(0L, store.pausedUntil)
    }

    // MARK: Tower's row

    @Test fun towersGoogleRowSetsTheSwitchAndTheBudget() {
        val read = RemoteConfig.parse("""[{"key":"google","value":{"enabled":false,"daily_budget":40,"daily_photo_budget":90}}]""")!!
        assertEquals(GoogleSpend(enabled = false, dailyPhotoBudget = 90, dailyBudget = 40), read.googleSpend)
        // No row, or an empty one: photos on, the default budget.
        assertEquals(GoogleSpend(), RemoteConfig.parse("[]")!!.googleSpend)
        assertEquals(GoogleSpend(), RemoteConfig.parse("""[{"key":"google","value":{}}]""")!!.googleSpend)
        assertEquals(GoogleSpend(), RemoteConfig.NORMAL.googleSpend)
        assertTrue("google" in ClientCheckIn.configKeys)
    }

    @Test fun aBrokenGoogleRowKeepsTheLastGoodOne() {
        val good = RemoteConfig(googleSpend = GoogleSpend(enabled = true, dailyPhotoBudget = 120))
        for (bad in listOf(
            """{"enabled":"no"}""", """{"daily_photo_budget":0}""", """{"daily_photo_budget":-5}""",
            """{"daily_photo_budget":"lots"}""", """{"daily_photo_budget":1.5}""", """{"daily_photo_budget":"90"}""",
            """{"daily_budget":0}""", """{"daily_budget":"300"}""",
        )) {
            val reply = RemoteConfig.parseReply("""[{"key":"google","value":$bad}]""", good)!!
            assertEquals(bad, good.googleSpend, reply.config.googleSpend)
            assertEquals(bad, 0, reply.parsedKeys)
            // With nothing to fall back on a typo can neither switch photos off nor lift the limit.
            assertEquals(bad, GoogleSpend(), RemoteConfig.parse("""[{"key":"google","value":$bad}]""")!!.googleSpend)
        }
        assertEquals(good.googleSpend, RemoteConfig.parseReply("""[{"key":"google","value":"off"}]""", good)!!.config.googleSpend)
        // An explicit off is obeyed even when a budget beside it is broken: the budgets stay as they were.
        for (bad in listOf("""{"enabled":false,"daily_budget":0}""", """{"enabled":false,"daily_photo_budget":"lots"}""", """{"enabled":false,"photo_cache":"yes"}""")) {
            assertEquals(bad, good.googleSpend.copy(enabled = false), RemoteConfig.parseReply("""[{"key":"google","value":$bad}]""", good)!!.config.googleSpend)
        }
    }

    @Test fun kovasPhotoCacheIsOffUntilTowerTurnsItOn() {
        assertFalse(GoogleSpend().photoCache)
        assertFalse(RemoteConfig.parse("""[{"key":"google","value":{"enabled":true}}]""")!!.googleSpend.photoCache)
        assertTrue(RemoteConfig.parse("""[{"key":"google","value":{"photo_cache":true}}]""")!!.googleSpend.photoCache)
        val on = RemoteConfig(googleSpend = GoogleSpend(photoCache = true))
        assertEquals(on, RemoteConfig.parse(RemoteConfig.encode(on)))
        // Its explicit off wins over a broken budget beside it, as Google's own switch does.
        val off = RemoteConfig.parseReply("""[{"key":"google","value":{"photo_cache":false,"daily_budget":0}}]""", on)!!.config.googleSpend
        assertEquals(on.googleSpend.copy(photoCache = false), off)
    }

    @Test fun theStoredCopyKeepsTheGoogleRow() {
        val config = RemoteConfig(googleSpend = GoogleSpend(enabled = false, dailyPhotoBudget = 90, dailyBudget = 25))
        assertEquals(config, RemoteConfig.parse(RemoteConfig.encode(config)))
        // At its default the row is left out, as every other key is.
        assertFalse("google" in RemoteConfig.encode(RemoteConfig()))
    }

    // MARK: The place card

    @Test fun thePlaceCardShowsItsFirstTenPhotosEachOnce() {
        fun place(names: List<String>?) = Place(id = "p", photos = names?.map { Place.Photo(it) })
        val many = List(14) { "places/p/photos/$it" }
        assertEquals(10, CARD_PHOTO_COUNT)
        assertEquals(many.take(10), cardPhotos(place(many)).map { it.name })
        assertEquals(listOf("a", "b"), cardPhotos(place(listOf("a", "b", "a"))).map { it.name })
        assertTrue(cardPhotos(place(null)).isEmpty())
        assertTrue(cardPhotos(place(emptyList())).isEmpty())
    }
}
