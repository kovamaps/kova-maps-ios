package com.kovamaps.android

import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.net.GooglePhotoGate
import com.kovamaps.android.data.net.GooglePhotoGate.Answer
import com.kovamaps.android.data.net.GooglePhotoRefused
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

/** Place photos are billed one by one: the per-device daily limit, Tower's switch, and what the place card asks for. */
class GooglePhotoGateTests {
    private class MemoryStore : GooglePhotoGate.Store {
        override var day = ""
        override var count = 0
        override var pausedUntil = 0L
    }

    private val store = MemoryStore()
    private var spend = GoogleSpend()
    // Noon in New York on 2026-11-27.
    private var clock = java.time.ZonedDateTime.of(2026, 11, 27, 12, 0, 0, 0, ZoneId.of("America/New_York")).toInstant().toEpochMilli()
    private fun gate(store: GooglePhotoGate.Store = this.store) = GooglePhotoGate(store, { spend }, { clock }, { ZoneId.of("America/New_York") })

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
        assertEquals(800, GoogleSpend().dailyPhotoBudget)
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

    @Test fun aQuotaErrorFromGoogleStopsPhotosForAnHour() {
        val gate = gate()
        gate.reportQuotaExceeded()
        assertEquals(Answer.QUOTA_PAUSED, gate.spend())
        assertEquals(0, gate.usedToday)
        // Remembered across a restart too.
        assertEquals(Answer.QUOTA_PAUSED, gate().check())
        clock += GooglePhotoGate.QUOTA_PAUSE_MS
        assertEquals(Answer.ALLOWED, gate.spend())
    }

    // MARK: On the HTTP client

    @Test fun onlyAPlacesPhotoIsAPhoto() {
        assertTrue(GooglePhotoGate.isPhoto(photo.toHttpUrl()))
        for (other in listOf(
            "https://places.googleapis.com/v1/places/ChIJ1",
            "https://places.googleapis.com/v1/places:searchNearby",
            "https://routes.googleapis.com/directions/v2:computeRoutes",
            "https://lh3.googleusercontent.com/places/AbC=s660",
            "https://webcams.nyctmc.org/api/cameras/1/image/media",
            "https://tiles.kovamaps.com/lanes/v1/manifest.json",
        )) assertFalse(other, GooglePhotoGate.isPhoto(other.toHttpUrl()))
    }

    /** The app's client with the gate on it, and the network answered in place. */
    private fun client(gate: GooglePhotoGate, sent: MutableList<String>, status: () -> Int = { 200 }) = OkHttpClient.Builder()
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
        assertThrows(GooglePhotoRefused::class.java) { get(photo.replace("AbC", "GhI")) }
        assertEquals(2, sent.size)
        // A place card's details, a search and a route are not photos: never counted, never refused.
        assertEquals(200, get("https://places.googleapis.com/v1/places/ChIJ1"))
        assertEquals(200, get("https://routes.googleapis.com/directions/v2:computeRoutes"))
        assertEquals(2, store.count)
        assertEquals(4, sent.size)
    }

    @Test fun a429OnAPhotoPausesTheRest() {
        val sent = ArrayList<String>()
        var status = 429
        val client = client(gate(), sent) { status }
        fun get(url: String) = client.newCall(Request.Builder().url(url).build()).execute().use { it.code }
        assertEquals(429, get(photo))
        status = 200
        assertThrows(GooglePhotoRefused::class.java) { get(photo) }
        assertEquals(1, sent.size)
        // A 429 on something else is not about photos.
        store.pausedUntil = 0
        status = 429
        get("https://places.googleapis.com/v1/places/ChIJ1")
        assertEquals(0L, store.pausedUntil)
    }

    // MARK: Tower's row

    @Test fun towersGoogleRowSetsTheSwitchAndTheBudget() {
        val read = RemoteConfig.parse("""[{"key":"google","value":{"enabled":false,"daily_budget":40,"daily_photo_budget":90}}]""")!!
        assertEquals(GoogleSpend(enabled = false, dailyPhotoBudget = 90), read.googleSpend)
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
        )) {
            val reply = RemoteConfig.parseReply("""[{"key":"google","value":$bad}]""", good)!!
            assertEquals(bad, good.googleSpend, reply.config.googleSpend)
            assertEquals(bad, 0, reply.parsedKeys)
            // With nothing to fall back on a typo can neither switch photos off nor lift the limit.
            assertEquals(bad, GoogleSpend(), RemoteConfig.parse("""[{"key":"google","value":$bad}]""")!!.googleSpend)
        }
        assertEquals(good.googleSpend, RemoteConfig.parseReply("""[{"key":"google","value":"off"}]""", good)!!.config.googleSpend)
    }

    @Test fun theStoredCopyKeepsTheGoogleRow() {
        val config = RemoteConfig(googleSpend = GoogleSpend(enabled = false, dailyPhotoBudget = 90))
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
