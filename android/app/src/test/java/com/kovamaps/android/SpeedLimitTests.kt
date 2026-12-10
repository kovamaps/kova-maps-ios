package com.kovamaps.android

import com.kovamaps.android.data.cache.DiskCache
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.geo.ServiceRegion
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.speed.SpeedLimitService
import com.kovamaps.android.data.speed.SpeedLimitService.Fix
import com.kovamaps.android.data.speed.SpeedLimitService.LiveRoad
import com.kovamaps.android.data.speed.SpeedLimitService.RoadSegment
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.builtins.serializer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import kotlin.math.cos

/** Ports of the iOS speed limit tests: expiry with a stepped clock, the route table, parsing, and the Mapbox cache. */
class SpeedLimitTests {
    @get:Rule val folder = TemporaryFolder()

    private val t0 = 1_000_000_000L
    private var clock = t0

    /** Answers for the network, counting requests. */
    private class FakeHttp(var handler: (String) -> Pair<Int, String> = { 503 to "" }) : HttpFetcher {
        var count = 0
        val urls = ArrayList<String>()
        private fun answer(url: String): String {
            count++; urls += url
            val (status, body) = handler(url)
            if (status !in 200..299) throw HttpException(status, body)
            return body
        }
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = answer(url)
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long) = answer(url)
    }

    private fun service(
        http: HttpFetcher = FakeHttp(),
        token: String = "",
        matchingCache: DiskCache<String>? = null,
        scope: CoroutineScope = CoroutineScope(Dispatchers.Unconfined),
        supabase: String? = null,
    ) = SpeedLimitService(scope, http, folder.root, token, supabase, "anon", now = { clock }, monotonicNow = { clock }, matchingCache = matchingCache)

    private fun fix(metresNorth: Double, seconds: Double, speed: Double) =
        Fix(LatLng(28.4 + metresNorth / 111_320, -81.3), 5.0, speed, t0 + (seconds * 1000).toLong())

    /** Drives north at [speed] m/s for [seconds], one fix a second, from [start] metres. */
    private fun SpeedLimitService.drive(start: Double, seconds: Int, speed: Double, startTime: Double) {
        for (i in 0..seconds) {
            clock = t0 + ((startTime + i) * 1000).toLong()
            expireIfUnconfirmed(fix(start + i * speed, startTime + i, speed))
        }
    }

    // MARK: Expiry

    @Test fun stoppedNeverExpires() {
        val s = service()
        s.setLimitForTesting(40)
        for (i in 0..120) {
            clock = t0 + i * 1000L
            // Jitter of 3 m back and forth, speed reported 0.
            s.expireIfUnconfirmed(fix(if (i % 2 == 0) 0.0 else 3.0, i.toDouble(), 0.0))
        }
        assertEquals(40, s.speedLimitKph.value)
    }

    @Test fun highwayNotClearedBefore25Seconds() {
        val s = service()
        s.setLimitForTesting(100)
        s.drive(0.0, 20, 36.0, 0.0) // 720 m in 20 s
        assertEquals(100, s.speedLimitKph.value)
    }

    @Test fun clearedAfter400mAnd25s() {
        val s = service()
        s.setLimitForTesting(100)
        s.drive(0.0, 30, 36.0, 0.0)
        assertNull(s.speedLimitKph.value)
    }

    @Test fun outOfOrderFixChangesNothing() {
        val s = service()
        s.setLimitForTesting(60)
        clock = t0 + 10_000
        s.expireIfUnconfirmed(fix(0.0, 10.0, 20.0))
        // An older fix 500 m away arrives late.
        s.expireIfUnconfirmed(fix(500.0, 9.0, 20.0))
        assertEquals(60, s.speedLimitKph.value)
    }

    @Test fun olderFixIsRejectedAndTheSameFixIsTakenAgain() {
        val s = service()
        clock = t0 + 10_000
        assertTrue(s.expireIfUnconfirmed(fix(0.0, 10.0, 20.0)))
        assertTrue(s.expireIfUnconfirmed(fix(0.0, 10.0, 20.0)))
        assertFalse(s.expireIfUnconfirmed(fix(300.0, 9.0, 20.0)))
    }

    @Test fun staleAndFutureFixesAreRejected() {
        val s = service()
        clock = t0 + 300_000
        assertFalse(s.expireIfUnconfirmed(fix(0.0, 0.0, 20.0)))
        clock = t0
        assertFalse(s.expireIfUnconfirmed(fix(0.0, 60.0, 20.0)))
    }

    @Test fun poorOrUnknownAccuracyIsRejected() {
        val s = service()
        assertFalse(s.expireIfUnconfirmed(Fix(LatLng(28.4, -81.3), 150.0, 10.0, t0)))
        assertFalse(s.expireIfUnconfirmed(Fix(LatLng(28.4, -81.3), -1.0, 10.0, t0)))
    }

    @Test fun jumpDoesNotClearTheSign() {
        val s = service()
        s.setLimitForTesting(60)
        clock = t0
        s.expireIfUnconfirmed(fix(0.0, 0.0, 20.0))
        clock = t0 + 1000
        s.expireIfUnconfirmed(fix(2_000.0, 1.0, 20.0))
        assertEquals(60, s.speedLimitKph.value)
    }

    @Test fun secondJumpInCooldownStillOwesALookup() {
        val s = service()
        s.setLimitForTesting(60)
        clock = t0
        s.expireIfUnconfirmed(fix(0.0, 0.0, 0.0))
        clock = t0 + 1000
        s.expireIfUnconfirmed(fix(120.0, 1.0, 0.0)) // jump, re-ask now
        clock = t0 + 2000
        s.expireIfUnconfirmed(fix(0.0, 2.0, 0.0)) // jump back, in cooldown
        assertTrue(s.jumpReaskPendingForTesting)
        clock = t0 + 13_000
        s.expireIfUnconfirmed(fix(0.0, 13.0, 0.0)) // cooldown over: paid
        assertFalse(s.jumpReaskPendingForTesting)
        // The sign stayed up throughout: a jump is not a reason to clear it.
        assertEquals(60, s.speedLimitKph.value)
    }

    @Test fun clockFaultRecoveryLetsTheSignExpireOnTime() {
        val s = service()
        // A fix stamped 10 minutes ahead is taken while the clock says so, then the clock steps back.
        clock = t0 + 600_000
        s.expireIfUnconfirmed(fix(0.0, 600.0, 30.0))
        s.setLimitForTesting(50)
        clock = t0
        assertTrue(s.expireIfUnconfirmed(fix(0.0, 0.0, 30.0)))
        s.drive(0.0, 30, 30.0, 1.0)
        assertNull(s.speedLimitKph.value)
    }

    @Test fun resetClearsJumpDebtAndTheSign() {
        val s = service()
        s.setLimitForTesting(60)
        clock = t0
        s.expireIfUnconfirmed(fix(0.0, 0.0, 0.0))
        clock = t0 + 1000
        s.expireIfUnconfirmed(fix(150.0, 1.0, 0.0))
        clock = t0 + 2000
        s.expireIfUnconfirmed(fix(0.0, 2.0, 0.0))
        s.reset()
        assertFalse(s.jumpReaskPendingForTesting)
        assertNull(s.speedLimitKph.value)
    }

    @Test fun switchedOffShowsAndFetchesNothing() {
        val http = FakeHttp { 200 to "[]" }
        val s = SpeedLimitService(CoroutineScope(Dispatchers.Unconfined), http, folder.root, "pk.test", "https://x.supabase.co", "anon", allowed = { false }, now = { clock }, monotonicNow = { clock })
        s.setLimitForTesting(50)
        assertNull(s.display(usesMiles = true))
        assertNull(s.refreshIfNeeded(fix(0.0, 0.0, 10.0)))
        s.prefetch(listOf(LatLng(28.4, -81.3), LatLng(28.41, -81.3)), 5_000.0)
        assertEquals(0, http.count)
    }

    @Test fun displayConvertsToTheChosenUnits() {
        val s = service()
        s.setLimitForTesting(40)
        assertEquals(25 to "mph", s.display(usesMiles = true))
        assertEquals(40 to "km/h", s.display(usesMiles = false))
    }

    // MARK: The route table

    private fun northSouthLine(metresEast: Double): List<LatLng> {
        val lon = -81.3 + metresEast / (111_320 * cos(Math.toRadians(28.4)))
        return listOf(LatLng(28.399, lon), LatLng(28.401, lon))
    }

    @Test fun authoritativeHighwayBesideDoesNotOverrideFrontageRoad() {
        val s = service()
        s.setTableForTesting(listOf(RoadSegment(northSouthLine(0.0), 40, false), RoadSegment(northSouthLine(20.0), 100, true)))
        assertEquals(40, s.localLimit(LatLng(28.4, -81.3)))
    }

    @Test fun authoritativeWinsForTheSameRoad() {
        val s = service()
        s.setTableForTesting(listOf(RoadSegment(northSouthLine(1.0), 40, false), RoadSegment(northSouthLine(4.0), 45, true)))
        assertEquals(45, s.localLimit(LatLng(28.4, -81.3)))
    }

    @Test fun roadBeyond25MetresIsNotThisRoad() {
        val s = service()
        s.setTableForTesting(listOf(RoadSegment(northSouthLine(32.0), 100, true)))
        assertNull(s.localLimit(LatLng(28.4, -81.3)))
    }

    @Test fun tableConfirmsTheSignOnAFix() {
        val s = service()
        s.setTableForTesting(listOf(RoadSegment(northSouthLine(2.0), 56, false, tier = 1)))
        clock = t0
        s.confirmFromTable(fix(0.0, 0.0, 15.0))
        assertEquals(56, s.speedLimitKph.value)
    }

    @Test fun liveLookupTakesTheRoadUnderTheCar() {
        val at = LatLng(28.4, -81.3)
        fun way(east: Double, rank: Int, kph: Int) = LiveRoad(kotlin.math.abs(east), rank, kph, northSouthLine(east))
        // Residential road under the car, motorway 20 m away.
        assertEquals(40, SpeedLimitService.pickLiveRoad(listOf(way(1.0, 1, 40), way(20.0, 6, 105)), at)?.kph)
        // One road drawn twice, 2 m apart: the bigger road's tag.
        assertEquals(105, SpeedLimitService.pickLiveRoad(listOf(way(1.0, 1, 40), way(3.0, 6, 105)), at)?.kph)
    }

    // MARK: Sampling and geometry

    @Test fun samplesAlongTheRouteAtRoughlyTheRequestedSpacing() {
        val line = (0 until 20).map { LatLng(40.700 + it * 0.001, -73.950) }
        val samples = SpeedLimitService.sample(line, 200.0, 100_000.0)
        assertEquals(40.700, samples.first().latitude, 0.0)
        assertTrue(samples.size in 9..12)
    }

    @Test fun stopsSamplingAtTheWindowLength() {
        val line = (0 until 400).map { LatLng(40.700 + it * 0.001, -73.950) }
        val covered = Geo.distance(LatLng(40.700, -73.950), SpeedLimitService.sample(line, 200.0, 5_000.0).last())
        assertTrue(covered > 4_500 && covered < 5_500)
    }

    @Test fun handlesAnEmptyOrSinglePointRoute() {
        assertTrue(SpeedLimitService.sample(emptyList(), 200.0, 1_000.0).isEmpty())
        assertEquals(1, SpeedLimitService.sample(listOf(LatLng(40.7, -73.95)), 200.0, 1_000.0).size)
    }

    @Test fun measuresToTheRoadNotItsEndpoints() {
        val road = listOf(LatLng(40.700, -73.950), LatLng(40.740, -73.950))
        assertTrue(Geo.distanceToLine(LatLng(40.720, -73.9501), road) < 20)
        assertTrue(Geo.distanceToLine(LatLng(40.720, -73.960), road) > 500)
    }

    // MARK: Regions and tiles

    @Test fun nycSourceOnlyAppliesInsideNYC() {
        assertTrue(ServiceRegion.isWithinNYC(LatLng(40.7052, -73.9385)))
        for (place in listOf(LatLng(34.0522, -118.2437), LatLng(41.8781, -87.6298), LatLng(31.0, -100.0), LatLng(42.3601, -71.0589))) {
            assertFalse(ServiceRegion.isWithinNYC(place))
        }
    }

    @Test fun tilesAskTheRightSources() {
        assertEquals("2854,-8138", SpeedLimitService.tile(LatLng(28.5421, -81.3790)))
        assertTrue(SpeedLimitService.tileTouchesFlorida("2854,-8138")) // downtown Orlando
        assertTrue(SpeedLimitService.tileTouchesFlorida("2576,-8020")) // Miami
        assertFalse(SpeedLimitService.tileTouchesFlorida("4070,-7395")) // Brooklyn
        assertFalse(SpeedLimitService.tileTouchesFlorida("3374,-8439")) // Atlanta
        for (tile in listOf("2854,-8138", "4265,-7375", "4070,-7395", "3374,-8439", "3405,-11824", "6121,-14990", "2130,-15786")) {
            assertTrue(tile, SpeedLimitService.tileHasKovaLimits(tile))
        }
        assertFalse(SpeedLimitService.tileHasKovaLimits("5150,-12")) // London
        assertFalse(SpeedLimitService.tileHasKovaLimits("1943,-9913")) // Mexico City
        assertTrue(SpeedLimitService.tileTouchesNYC("4070,-7395"))
        assertFalse(SpeedLimitService.tileTouchesNYC("2854,-8138"))
        assertNull(SpeedLimitService.bounds("nonsense"))
    }

    // MARK: Parsing

    @Test fun parsesStoredRows() {
        val parsed = SpeedLimitService.parseKovaRows(
            """[{"mph":40,"path":[[-81.3790,28.5530],[-81.3790,28.5560]]},
               {"mph":30,"path":[[-81.3800,28.5421]]},
               {"mph":0,"path":[[-81.38,28.54],[-81.38,28.55]]}]""",
        )!!
        assertEquals(3, parsed.rows) // counted before filtering, for the cap check
        assertEquals(1, parsed.segments.size) // a one-point path and a zero limit are dropped
        assertEquals(64, parsed.segments[0].kph) // 40 mph
        assertEquals(28.5560, parsed.segments[0].coordinates[1].latitude, 1e-9)
        assertEquals(2, parsed.segments[0].tier) // the road owner's record beats OSM
        assertNull(SpeedLimitService.parseKovaRows("""{"message":"nope"}"""))
    }

    @Test fun countyStreetRowsAreNotAuthoritative() {
        val parsed = SpeedLimitService.parseKovaRows(
            """[{"mph":40,"path":[[-81.3790,28.5530],[-81.3790,28.5560]],"authoritative":true},
               {"mph":25,"path":[[-81.3800,28.5421],[-81.3800,28.5431]],"authoritative":false}]""",
        )!!
        assertEquals(listOf(true, false), parsed.segments.map { it.isAuthoritative })
        assertEquals(listOf(2, 0), parsed.segments.map { it.tier })
        assertEquals(40, parsed.segments[1].kph) // 25 mph
    }

    @Test fun mapboxUrlBuiltOnlyWithTokenAndEnoughPoints() {
        val points = listOf(LatLng(34.05, -118.24), LatLng(34.06, -118.25))
        val url = SpeedLimitService.mapboxMatchingUrl(points, "pk.test")!!
        assertTrue(url.contains("annotations=maxspeed"))
        assertTrue(url.contains("-118.240000,34.050000;-118.250000,34.060000"))
        assertNull(SpeedLimitService.mapboxMatchingUrl(points, ""))
        assertNull(SpeedLimitService.mapboxMatchingUrl(points, "\$(MAPBOX_ACCESS_TOKEN)"))
        assertNull(SpeedLimitService.mapboxMatchingUrl(points.take(1), "pk.test"))
    }

    @Test fun mapboxUrlCapsAtHundredCoordinates() {
        val points = (0 until 250).map { LatLng(31.0 + it * 0.001, -100.0) }
        val path = SpeedLimitService.mapboxMatchingUrl(points, "pk.test")!!.substringAfter("/driving/").substringBefore("?")
        assertEquals(100, path.split(";").size)
    }

    @Test fun parsesMphAndKphAndSkipsUnknown() {
        val segments = SpeedLimitService.parseMapboxMatching(
            """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-118.0,34.0],[-118.001,34.0],[-118.002,34.0],[-118.003,34.0]]},
               "legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"},{"unknown":true},{"speed":50,"unit":"km/h"}]}}]}]}""",
        )
        assertEquals(listOf(56, 50), segments.map { it.kph })
        assertEquals(-118.0, segments.first().coordinates.first().longitude, 0.0)
        assertEquals(listOf(1, 1), segments.map { it.tier })
    }

    @Test fun misalignedAnnotationsAreDropped() {
        assertTrue(
            SpeedLimitService.parseMapboxMatching(
                """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-118.0,34.0],[-118.001,34.0],[-118.002,34.0]]},
                   "legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}""",
            ).isEmpty(),
        )
    }

    @Test fun garbageAndErrorRepliesYieldNothing() {
        assertTrue(SpeedLimitService.parseMapboxMatching("""{"message":"Not Authorized"}""").isEmpty())
        assertTrue(SpeedLimitService.parseMapboxMatching("nope").isEmpty())
    }

    @Test fun parsesTheMaxspeedFormsOsmUses() {
        assertEquals(40, SpeedLimitService.parseMaxspeed("25 mph"))
        assertEquals(50, SpeedLimitService.parseMaxspeed("50"))
        // Presets carry no number, so there's nothing honest to show.
        assertNull(SpeedLimitService.parseMaxspeed("US:urban"))
        assertNull(SpeedLimitService.parseMaxspeed("none"))
        assertNull(SpeedLimitService.parseMaxspeed("30 knots"))
    }

    // MARK: The Mapbox match cache

    private val road = listOf(LatLng(34.0, -118.0), LatLng(34.0, -118.001))
    private val matchReply = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-118,34],[-118.001,34]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}"""

    /** Matched, in good order, every stretch unknown: Mapbox's own "no limit here". */
    private val noLimitsReply = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-118,34],[-118.001,34]]},"legs":[{"annotation":{"maxspeed":[{"unknown":true}]}}]}]}"""

    private fun cache(ttlMs: Long, retentionMs: Long = ttlMs) =
        DiskCache(folder.newFolder(), String.serializer(), ttlMs, retentionMs, now = { clock })

    @Test fun matchSurvivesRelaunchWithPriorityAndNoSecondRequest() = runBlocking {
        val http = FakeHttp { 200 to matchReply }
        val directory = folder.newFolder()
        val first = service(http, "pk.test", DiskCache(directory, String.serializer(), 3_600_000, now = { clock })).mapboxSegments(road)
        val restored = service(http, "pk.test", DiskCache(directory, String.serializer(), 3_600_000, now = { clock })).mapboxSegments(road)
        assertEquals(1, http.count)
        assertEquals(listOf(56), first.map { it.kph })
        assertEquals(listOf(56), restored.map { it.kph })
        assertEquals(1, restored.first().tier)
        assertEquals(-118.001, restored.first().coordinates.last().longitude, 0.0)
    }

    @Test fun expiredMatchFallsBackOnFailureButRefreshesWhenAvailable() = runBlocking {
        val http = FakeHttp()
        val cache = cache(ttlMs = 0, retentionMs = 3_600_000)
        cache.store(matchReply, SpeedLimitService.mapboxMatchingCacheKey(road))
        clock += 1000
        http.handler = { 503 to "" }
        assertEquals(listOf(56), service(http, "pk.test", cache).mapboxSegments(road).map { it.kph })
        http.handler = { 200 to noLimitsReply }
        // A successful no-data reply must not revive old limits.
        assertTrue(service(http, "pk.test", cache).mapboxSegments(road).isEmpty())
        assertEquals(2, http.count)
    }

    @Test fun failedAndMalformedRepliesDoNotPoisonTheCache() = runBlocking {
        val http = FakeHttp()
        val cache = cache(ttlMs = 3_600_000)
        for (status in listOf(503, 200)) {
            http.handler = { status to "bad response" }
            assertTrue(service(http, "pk.test", cache).mapboxSegments(road).isEmpty())
            assertNull(cache.value(SpeedLimitService.mapboxMatchingCacheKey(road)))
        }
        http.handler = { 200 to matchReply }
        assertEquals(listOf(56), service(http, "pk.test", cache).mapboxSegments(road).map { it.kph })
        assertEquals(3, http.count)
    }

    @Test fun traceKeySeparatesDirectionAndNearbyRoadsAndMatchesTheRequestCap() {
        val key = SpeedLimitService.mapboxMatchingCacheKey(road)
        assertNotEquals(key, SpeedLimitService.mapboxMatchingCacheKey(road.reversed()))
        assertNotEquals(key, SpeedLimitService.mapboxMatchingCacheKey(road.map { LatLng(it.latitude + 0.001, it.longitude) }))
        val hundred = (0 until 100).map { LatLng(34 + it * 0.001, -118.0) }
        assertEquals(SpeedLimitService.mapboxMatchingCacheKey(hundred), SpeedLimitService.mapboxMatchingCacheKey(hundred + road))
        assertFalse(key.contains("pk.test"))
    }

    // MARK: End to end, with the network answered locally

    private val orlando = LatLng(28.5421, -81.3790)

    @Test fun liveLookupPrefersTheOwnersRecordAndNeverAsksNycOutsideTheCity() = runBlocking {
        val http = FakeHttp { url ->
            when {
                url.contains("speed_limits_in_box") -> 200 to """[{"mph":25,"path":[[-81.3790,28.5411],[-81.3790,28.5431]],"authoritative":false},{"mph":45,"path":[[-81.37903,28.5411],[-81.37903,28.5431]],"authoritative":true}]"""
                else -> 200 to """{"elements":[]}"""
            }
        }
        val s = service(http, supabase = "https://x.supabase.co")
        clock = t0
        s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
        assertEquals(72, s.speedLimitKph.value) // 45 mph, the state's record, not the county's 25
        assertTrue(http.urls.none { it.contains("cityofnewyork") })
        assertEquals(1, http.count) // found in our database: OSM is not asked
    }

    @Test fun aFailedLookupLeavesTheSignAndANoDataAnswerClearsIt() = runBlocking {
        val http = FakeHttp { 503 to "" }
        val s = service(http, supabase = "https://x.supabase.co")
        s.setLimitForTesting(50)
        clock = t0
        s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
        assertEquals(50, s.speedLimitKph.value)
        // 100 m and 11 s on, the sources answer: nothing posted here.
        http.handler = { url -> if (url.contains("speed_limits_in_box")) 200 to "[]" else 200 to """{"elements":[]}""" }
        clock = t0 + 11_000
        s.refreshIfNeeded(Fix(LatLng(orlando.latitude + 0.0009, orlando.longitude), 5.0, 12.0, clock))?.join()
        assertNull(s.speedLimitKph.value)
    }

    @Test fun lookupsAreThrottledByTimeAndDistance() = runBlocking {
        val http = FakeHttp { url -> if (url.contains("speed_limits_in_box")) 200 to "[]" else 200 to """{"elements":[]}""" }
        val s = service(http, supabase = "https://x.supabase.co")
        clock = t0
        s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
        val after = http.count
        clock = t0 + 3_000 // too soon
        assertNull(s.refreshIfNeeded(Fix(LatLng(orlando.latitude + 0.0009, orlando.longitude), 5.0, 12.0, clock)))
        clock = t0 + 12_000 // long enough, but only 20 m on from the last lookup
        assertNull(s.refreshIfNeeded(Fix(LatLng(orlando.latitude + 0.0002, orlando.longitude), 5.0, 1.5, clock)))
        assertEquals(after, http.count)
    }

    @Test fun prefetchBuildsTheTableCachesWholeTilesAndAsksNothingTheSecondTime() = runBlocking {
        val scope = CoroutineScope(Dispatchers.Unconfined)
        val http = FakeHttp { url ->
            when {
                url.contains("speed_limits_in_box") -> 200 to """[{"mph":30,"path":[[-81.3790,28.5411],[-81.3790,28.5431]]}]"""
                url.contains("mapbox") -> 200 to """{"matchings":[]}"""
                else -> 200 to """{"elements":[]}"""
            }
        }
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        val first = service(http, "pk.test", scope = scope, supabase = "https://x.supabase.co")
        first.prefetch(route, 5_000.0)
        scope.coroutineContext[kotlinx.coroutines.Job]?.children?.toList()?.joinAll()
        clock = t0
        first.confirmFromTable(Fix(orlando, 5.0, 12.0, t0))
        assertEquals(48, first.speedLimitKph.value) // 30 mph
        val asked = http.count
        assertTrue(asked >= 2) // our database and OpenStreetMap, plus Mapbox
        // A second drive: both tile sources come from disk; only the (uncached, empty) match is asked again.
        val second = service(http, "pk.test", scope = scope, supabase = "https://x.supabase.co")
        second.prefetch(route, 5_000.0)
        scope.coroutineContext[kotlinx.coroutines.Job]?.children?.toList()?.joinAll()
        assertEquals(1, http.count - asked)
        second.confirmFromTable(Fix(orlando, 5.0, 12.0, t0))
        assertEquals(48, second.speedLimitKph.value)
    }

    @Test fun aReplySittingOnTheCapIsUsedButNotCached() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        val row = """{"mph":30,"path":[[-81.3790,28.5411],[-81.3790,28.5431]]}"""
        val capped = "[" + List(SpeedLimitService.KOVA_ROW_CAP) { row }.joinToString(",") + "]"
        val http = FakeHttp { url -> if (url.contains("speed_limits_in_box")) 200 to capped else 200 to """{"elements":[],"matchings":[]}""" }
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        repeat(2) {
            val s = service(http, scope = scope, supabase = "https://x.supabase.co")
            s.prefetch(route, 5_000.0)
            scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
            clock = t0
            s.confirmFromTable(Fix(orlando, 5.0, 12.0, t0))
            assertEquals(48, s.speedLimitKph.value)
        }
        // Asked both times: a prefix was never written down as the whole tile.
        assertEquals(2, http.urls.count { it.contains("speed_limits_in_box") })
    }

    // MARK: Review round 1

    @Test fun aStreamOfUnusableFixesStillExpiresTheSignAfter45Seconds() {
        val s = service()
        clock = t0
        s.setLimitForTesting(24) // 15 mph
        // A tunnel: every fix is 150 m vague. Nothing can confirm the limit, so it comes down.
        for (i in 1..40) {
            clock = t0 + i * 1000L
            assertFalse(s.expireIfUnconfirmed(Fix(LatLng(28.4 + i * 0.0003, -81.3), 150.0, 30.0, clock)))
        }
        assertEquals(24, s.speedLimitKph.value)
        for (i in 41..50) {
            clock = t0 + i * 1000L
            s.expireIfUnconfirmed(Fix(LatLng(28.4 + i * 0.0003, -81.3), 150.0, 30.0, clock))
        }
        assertNull(s.speedLimitKph.value)
    }

    @Test fun repeatedOldTimestampsExpireTheSignToo() {
        val s = service()
        clock = t0
        s.setLimitForTesting(24)
        for (i in 1..50) {
            clock = t0 + i * 1000L
            s.expireIfUnconfirmed(Fix(LatLng(28.4, -81.3), 5.0, 30.0, t0 - 60_000)) // stamped a minute ago, every time
        }
        assertNull(s.speedLimitKph.value)
    }

    @Test fun aFixUpTo100MetresVagueIsTaken() {
        val s = service()
        clock = t0
        assertTrue(s.expireIfUnconfirmed(Fix(LatLng(28.4, -81.3), 60.0, 20.0, t0)))
    }

    @Test fun anOverpassErrorReplyIsNoAnswer() = runBlocking {
        assertNull(SpeedLimitService.overpassElements("""{"elements":[],"remark":"runtime error: Query timed out in \"query\" at line 1 after 41 seconds."}"""))
        assertEquals(0, SpeedLimitService.overpassElements("""{"elements":[]}""")!!.size)
        // Live: the sign is not cleared by it.
        val http = FakeHttp { url -> if (url.contains("speed_limits_in_box")) 503 to "" else 200 to """{"elements":[],"remark":"runtime error: out of memory"}""" }
        val s = service(http, supabase = "https://x.supabase.co")
        s.setLimitForTesting(50)
        clock = t0
        s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
        assertEquals(50, s.speedLimitKph.value)
        // Prefetch: the tile is not written down, so the next trip asks OpenStreetMap again.
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        val before = http.urls.count { it.contains("interpreter") }
        repeat(2) {
            service(http, scope = scope).prefetch(route, 5_000.0)
            scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        }
        assertEquals(2 * com.kovamaps.android.data.net.Overpass.ENDPOINTS.size, http.urls.count { it.contains("interpreter") } - before) // every server, both trips
    }

    @Test fun aRoadIsFiledUnderEveryTileItCrosses() {
        // Two points 0.04 degrees apart: the tiles between them hold none of its points.
        val tiles = SpeedLimitService.tilesCrossed(listOf(LatLng(28.505, -81.305), LatLng(28.545, -81.305)))
        assertEquals(setOf("2850,-8131", "2851,-8131", "2852,-8131", "2853,-8131", "2854,-8131"), tiles)
    }

    @Test fun theTablesAnswerDoesNotDependOnLoadOrder() {
        // Lines 1, 6 and 11 m from the car, each a better source than the last. Only the first
        // two are the same road; the third is another road, however good its data.
        val roads = listOf(RoadSegment(northSouthLine(1.0), 30, false, tier = 0), RoadSegment(northSouthLine(6.0), 40, false, tier = 1), RoadSegment(northSouthLine(11.0), 90, true))
        for (order in listOf(roads, roads.reversed(), listOf(roads[1], roads[2], roads[0]))) {
            val s = service()
            s.setTableForTesting(order)
            assertEquals(40, s.localLimit(LatLng(28.4, -81.3)))
        }
    }

    @Test fun sparseAndShortRoutesAreSampledAlongTheirLength() {
        // One 2 km segment: samples every 200 m along it, and its end.
        val long = SpeedLimitService.sample(listOf(LatLng(40.700, -73.95), LatLng(40.718, -73.95)), 200.0, 15_000.0)
        assertTrue(long.size in 10..12)
        assertEquals(40.718, long.last().latitude, 1e-9)
        // A 120 m route still has two points to match.
        val short = SpeedLimitService.sample(listOf(LatLng(40.700, -73.95), LatLng(40.7011, -73.95)), 200.0, 15_000.0)
        assertEquals(2, short.size)
    }

    @Test fun aConfirmedNoDataReplyForgetsTheOldMatch() = runBlocking {
        val http = FakeHttp()
        val cache = cache(ttlMs = 0, retentionMs = 3_600_000)
        cache.store(matchReply, SpeedLimitService.mapboxMatchingCacheKey(road))
        clock += 1000
        http.handler = { 200 to noLimitsReply }
        assertTrue(service(http, "pk.test", cache).mapboxSegments(road).isEmpty())
        // A later failure must not bring the withdrawn limit back.
        http.handler = { 503 to "" }
        assertTrue(service(http, "pk.test", cache).mapboxSegments(road).isEmpty())
    }

    @Test fun aNewRouteVoidsALookupAskedFromTheOldOne() = runBlocking {
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val http = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String { gate.await(); return "[]" }
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                gate.await()
                return """[{"mph":15,"path":[[-81.3790,28.5411],[-81.3790,28.5431]]}]"""
            }
        }
        val s = service(http, supabase = "https://x.supabase.co")
        clock = t0
        val lookup = s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))
        s.invalidatePrefetch() // the route changed while the lookup was out
        gate.complete(Unit)
        lookup?.join()
        assertNull(s.speedLimitKph.value)
    }

    @Test fun theLastStretchIsFetchedOnceNotOnEveryFix() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        val http = FakeHttp { url -> if (url.contains("speed_limits_in_box")) 200 to "[]" else 200 to """{"elements":[],"matchings":[]}""" }
        val s = service(http, "pk.test", scope = scope, supabase = "https://x.supabase.co")
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        s.prefetch(route, 1_500.0)
        scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val asked = http.count
        repeat(20) { s.prefetch(route, 1_400.0 - it * 10) }
        scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        assertEquals(asked, http.count)
    }

    @Test fun aCappedBatchIsAskedAgainTileByTile() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        val row = """{"mph":30,"path":[[-81.3790,28.5411],[-81.3790,28.5431]]}"""
        val capped = "[" + List(SpeedLimitService.KOVA_ROW_CAP) { row }.joinToString(",") + "]"
        var kovaCalls = 0
        val http = FakeHttp { url ->
            if (url.contains("speed_limits_in_box")) { kovaCalls++; 200 to if (kovaCalls == 1) capped else "[$row]" } else 200 to """{"elements":[],"matchings":[]}"""
        }
        // A route across two tiles: one request for both sits on the cap, so each is asked alone.
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5530, -81.3790))
        val s = service(http, scope = scope, supabase = "https://x.supabase.co")
        s.prefetch(route, 5_000.0)
        scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        assertEquals(3, kovaCalls)
        // Both tiles were whole on their own, so the next trip asks our database nothing.
        service(http, scope = scope, supabase = "https://x.supabase.co").prefetch(route, 5_000.0)
        scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        assertEquals(3, kovaCalls)
    }

    @Test fun faultyRowsAreNeitherJoinedNorPromoted() {
        val parsed = SpeedLimitService.parseKovaRows(
            """[{"mph":40,"path":[[-81.379,28.553],["x",28.554],[-81.379,28.556]]},
               {"mph":25,"path":[[-81.38,28.5421],[-81.38,28.5431]],"authoritative":"yes"}]""",
        )!!
        assertEquals(1, parsed.segments.size) // the path with an unreadable point is dropped, not joined across it
        assertFalse(parsed.segments[0].isAuthoritative) // a malformed flag does not make the row the top source
    }

    @Test fun twoCachesOnOneFolderDoNotLoseEachOthersWrites() = runBlocking {
        val directory = folder.newFolder()
        val a = DiskCache(directory, String.serializer(), 3_600_000, now = { clock })
        val b = DiskCache(directory, String.serializer(), 3_600_000, now = { clock })
        val jobs = (1..200).map { i -> kotlinx.coroutines.GlobalScope.launch(Dispatchers.IO) { (if (i % 2 == 0) a else b).store("value", "key") } }
        jobs.joinAll()
        assertEquals("value", a.value("key"))
        assertEquals("value", b.value("key"))
        assertTrue(directory.listFiles()!!.none { it.name.endsWith(".tmp") })
        b.remove("key")
        assertNull(a.value("key", allowingStale = true))
    }

    // MARK: Review round 2

    @Test fun aFixNotMatchedToTheRouteIsOnlyGivenARoadItIsOn() {
        // Only the planned motorway is in the table; the car is on a frontage road 20 m from it.
        val s = service()
        s.setTableForTesting(listOf(RoadSegment(northSouthLine(20.0), 105, false, tier = 1)))
        clock = t0
        s.refreshIfNeeded(Fix(LatLng(28.4, -81.3), 5.0, 12.0, t0), matchedToRoute = false) // goes to a live lookup instead (which fails here)
        assertNull(s.speedLimitKph.value)
        // Matched to the route, the same line 20 m off is the road being driven (a wide highway's centre line).
        val matched = service()
        matched.setTableForTesting(listOf(RoadSegment(northSouthLine(20.0), 105, false, tier = 1)))
        matched.refreshIfNeeded(Fix(LatLng(28.4, -81.3), 5.0, 12.0, t0), matchedToRoute = true)
        assertEquals(105, matched.speedLimitKph.value)
    }

    @Test fun aStretchWhoseSourcesFailedIsAskedForAgainAfterAMinuteNotOnEveryFix() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        val http = FakeHttp { 503 to "" }
        val s = service(http, "pk.test", scope = scope, supabase = "https://x.supabase.co")
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        clock = t0
        s.prefetch(route, 1_500.0); settle() // a short trip that starts with no signal
        val failed = http.count
        repeat(10) { s.prefetch(route, 1_400.0) }; settle()
        assertEquals(failed, http.count) // not hammered
        // The network is back a minute later: the stretch is asked for again and the sign can come up.
        http.handler = { url -> if (url.contains("speed_limits_in_box")) 200 to """[{"mph":30,"path":[[-81.3790,28.5411],[-81.3790,28.5431]]}]""" else 200 to """{"elements":[],"matchings":[]}""" }
        val matchesAsked = http.urls.count { it.contains("mapbox") }
        clock = t0 + 61_000
        s.prefetch(route, 1_300.0); settle()
        assertTrue(http.count > failed)
        // Only the tiles that failed are asked for again: Mapbox is not billed for a fresh match.
        assertEquals(matchesAsked, http.urls.count { it.contains("mapbox") })
        s.confirmFromTable(Fix(orlando, 5.0, 12.0, clock))
        assertEquals(48, s.speedLimitKph.value)
    }

    @Test fun tilesThatKeepFailingAreRetriedAfterAMinuteAndThenEveryFive() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        val http = FakeHttp { url -> if (url.contains("interpreter")) 503 to "" else if (url.contains("speed_limits_in_box")) 200 to "[]" else 200 to """{"matchings":[]}""" }
        val s = service(http, "pk.test", scope = scope, supabase = "https://x.supabase.co")
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        fun overpass() = http.urls.count { it.contains("interpreter") }
        clock = t0
        s.prefetch(route, 20_000.0); settle()
        val servers = com.kovamaps.android.data.net.Overpass.ENDPOINTS.size
        assertEquals(servers, overpass()) // every server, once
        clock = t0 + 61_000; s.prefetch(route, 19_900.0); settle()
        assertEquals(2 * servers, overpass())
        clock = t0 + 122_000; s.prefetch(route, 19_800.0); settle() // a minute later again: too soon now
        assertEquals(2 * servers, overpass())
        clock = t0 + 61_000 + 301_000; s.prefetch(route, 19_700.0); settle()
        assertEquals(3 * servers, overpass())
        // Our database answered whole the first time and is never asked again.
        assertEquals(1, http.urls.count { it.contains("speed_limits_in_box") })
    }

    @Test fun aFailedDatabaseBatchIsNotAskedAgainTileByTile() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        val http = FakeHttp { url -> if (url.contains("speed_limits_in_box")) 503 to "" else 200 to """{"elements":[],"matchings":[]}""" }
        service(http, scope = scope, supabase = "https://x.supabase.co").prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5530, -81.3790)), 5_000.0)
        scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        assertEquals(1, http.urls.count { it.contains("speed_limits_in_box") })
    }

    @Test fun aReplyWithUnreadableRowsIsUsedButNotWrittenDownAsTheWholeTile() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        val rows = """[{"mph":30,"path":[[-81.3790,28.5411],[-81.3790,28.5431]]},{"mph":40,"path":[[-81.38,28.5411],[999,28.5431]]}]"""
        val http = FakeHttp { url -> if (url.contains("speed_limits_in_box")) 200 to rows else 200 to """{"elements":[],"matchings":[]}""" }
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        repeat(2) {
            service(http, scope = scope, supabase = "https://x.supabase.co").prefetch(route, 5_000.0)
            scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        }
        assertEquals(2, http.urls.count { it.contains("speed_limits_in_box") })
        val parsed = SpeedLimitService.parseKovaRows(rows)!!
        assertEquals(1, parsed.faulty) // a longitude of 999 is not a place
        assertFalse(SpeedLimitService.parseKovaRows("""[{"mph":30,"path":[[-81.379,28.5411],[-81.379,28.5431]],"authoritative":null}]""")!!.segments[0].isAuthoritative)
    }

    @Test fun onlyAPlainEmptyAnswerForgetsAKeptMatch() = runBlocking {
        val http = FakeHttp()
        val unmatched = listOf(
            """{"code":"Ok","matchings":[]}""", // matched nothing
            """{"matchings":[]}""",
            """{"code":"NoMatch","matchings":[]}""", """{"code":"NoSegment","message":"Could not find a matching segment"}""",
            noLimitsReply.replace("\"Ok\"", "\"NoMatch\""), noLimitsReply.replace("\"code\":\"Ok\",", ""), noLimitsReply.replace("\"Ok\"", "7"),
        )
        for (reply in listOf("""{"matchings":[{}]}""", """{"code":"Ok"}""", "nope") + unmatched) {
            assertFalse(reply, SpeedLimitService.mapboxAnsweredNoLimits(reply))
            val cache = cache(ttlMs = 0, retentionMs = 3_600_000)
            cache.store(matchReply, SpeedLimitService.mapboxMatchingCacheKey(road))
            clock += 1000
            http.handler = { 200 to reply }
            // Not an answer: the kept match is used now and is still there afterwards.
            assertEquals(reply, listOf(56), service(http, "pk.test", cache).mapboxSegments(road).map { it.kph })
            assertEquals(matchReply, cache.value(SpeedLimitService.mapboxMatchingCacheKey(road), allowingStale = true))
        }
    }

    @Test fun aMatchWithNoKnownLimitsIsAnAnswerAndTheWithdrawnLimitDoesNotComeBack() = runBlocking {
        // Mapbox matched the road and says every stretch is unknown: how a withdrawn limit looks.
        val unknown = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-118,34],[-118.001,34]]},"legs":[{"annotation":{"maxspeed":[{"unknown":true}]}}]}]}"""
        assertTrue(SpeedLimitService.mapboxAnsweredNoLimits(unknown))
        assertFalse(SpeedLimitService.mapboxAnsweredNoLimits("""{"code":"Ok","matchings":[]}""")) // nothing matched: nothing said
        assertFalse(SpeedLimitService.mapboxAnsweredNoLimits("""{"matchings":[{}]}"""))
        assertFalse(SpeedLimitService.mapboxAnsweredNoLimits("""{"code":"NoMatch"}"""))
        assertFalse(SpeedLimitService.mapboxAnsweredNoLimits(matchReply)) // it has a limit
        val http = FakeHttp { 200 to unknown }
        val cache = cache(ttlMs = 0, retentionMs = 3_600_000)
        cache.store(matchReply, SpeedLimitService.mapboxMatchingCacheKey(road))
        clock += 1000
        assertTrue(service(http, "pk.test", cache).mapboxSegments(road).isEmpty())
        assertNull(cache.value(SpeedLimitService.mapboxMatchingCacheKey(road), allowingStale = true))
    }

    @Test fun removingOnlyTheEntryThatWasRead() = runBlocking {
        val cache = cache(ttlMs = 3_600_000)
        cache.store("old", "key")
        val read = cache.cached("key")!!
        clock += 5
        cache.store("new", "key") // another trip refreshed it meanwhile
        cache.remove("key", onlyIfId = read.id)
        assertEquals("new", cache.value("key"))
        cache.remove("key", onlyIfId = cache.cached("key")!!.id)
        assertNull(cache.value("key"))
    }

    @Test fun aRoadThatOnlyClipsATilesCornerIsFiledUnderIt() {
        // From just inside one tile to just inside the one diagonally across, clipping the corner of a third.
        val tiles = SpeedLimitService.tilesCrossed(listOf(LatLng(28.5099, -81.3092), LatLng(28.5103, -81.3099)))
        assertTrue(tiles.containsAll(listOf("2850,-8131", "2851,-8131")))
        assertEquals(3, SpeedLimitService.tilesCrossed(listOf(LatLng(28.5098, -81.3105), LatLng(28.5104, -81.3097))).size)
    }

    @Test fun theWindowEndsExactlyWhereItsCoverageDoes() {
        val line = listOf(LatLng(40.700, -73.95), LatLng(41.000, -73.95)) // 33 km in one stretch
        val window = SpeedLimitService.window(line, 15_000.0)
        assertEquals(15_000.0, Geo.distance(window.first(), window.last()), 30.0)
        val samples = SpeedLimitService.sample(line, 200.0, 15_000.0)
        assertEquals(15_000.0, Geo.distance(samples.first(), samples.last()), 30.0)
        assertTrue(samples.size <= SpeedLimitService.MAPBOX_MAX_COORDINATES)
    }

    @Test fun anyOverpassRemarkIsNoAnswer() {
        assertNull(SpeedLimitService.overpassElements("""{"elements":[],"remark":"query deadline exceeded"}"""))
    }

    // MARK: Review round 4

    @Test fun aRetryReplacesAKeptCopyWithTheNewLimitAndTheTableDoesNotGrow() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        fun osm(maxspeed: String) = """{"elements":[{"tags":{"maxspeed":"$maxspeed","highway":"primary"},"geometry":[{"lat":28.5411,"lon":-81.3790},{"lat":28.5431,"lon":-81.3790}]}]}"""
        val http = FakeHttp { url -> if (url.contains("interpreter")) 200 to osm("30 mph") else 200 to """{"matchings":[]}""" }
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        // A first drive writes the road down at 30 mph.
        clock = t0
        service(http, scope = scope).prefetch(route, 20_000.0); settle()
        // Two months on the copy has expired, and OpenStreetMap is down: the kept copy is used.
        clock = t0 + 60L * 24 * 3600 * 1000
        http.handler = { url -> if (url.contains("interpreter")) 503 to "" else 200 to """{"matchings":[]}""" }
        val s = service(http, scope = scope)
        s.prefetch(route, 20_000.0); settle()
        s.confirmFromTable(Fix(orlando, 5.0, 12.0, clock))
        assertEquals(48, s.speedLimitKph.value)
        assertEquals(1, s.tableSizeForTesting)
        // A minute later it answers, and the sign has been re-posted at 45 mph.
        http.handler = { url -> if (url.contains("interpreter")) 200 to osm("45 mph") else 200 to """{"matchings":[]}""" }
        clock += 61_000
        s.prefetch(route, 19_900.0); settle()
        s.confirmFromTable(Fix(LatLng(orlando.latitude + 0.0002, orlando.longitude), 5.0, 12.0, clock))
        assertEquals(72, s.speedLimitKph.value) // the new limit, not the kept one
        assertEquals(1, s.tableSizeForTesting) // replaced, not added to
    }

    @Test fun aTileThatFillsTheCapOnItsOwnIsAskedOnceMoreAndThenLeftAlone() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val way = """{"tags":{"maxspeed":"25 mph"},"geometry":[{"lat":28.5411,"lon":-81.3790},{"lat":28.5431,"lon":-81.3790}]}"""
        val capped = """{"elements":[""" + List(SpeedLimitService.OVERPASS_ELEMENT_CAP) { way }.joinToString(",") + "]}"
        val http = FakeHttp { url -> if (url.contains("interpreter")) 200 to capped else 200 to """{"matchings":[]}""" }
        // Two tiles: the batch is capped, so each is asked alone, once.
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5530, -81.3790))
        val s = service(http, scope = scope)
        clock = t0
        s.prefetch(route, 20_000.0); settle()
        fun overpass() = http.urls.count { it.contains("interpreter") }
        assertEquals(3, overpass())
        val size = s.tableSizeForTesting
        // No retry, a minute or an hour later: a capped tile is as answered as it will be.
        for (later in listOf(61_000L, 400_000L, 3_600_000L)) { clock = t0 + later; s.prefetch(route, 19_900.0); settle() }
        assertEquals(3, overpass())
        assertEquals(size, s.tableSizeForTesting)
    }

    // MARK: Review round 5

    @Test fun aWindowThatFetchedNothingIsAskedAgainAKilometreOnAndKeepsTheLastWindowsMatches() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val match = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-81.3790,28.5411],[-81.3790,28.5431]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}"""
        val http = FakeHttp { url -> if (url.contains("mapbox")) 200 to match else if (url.contains("speed_limits_in_box")) 200 to "[]" else 200 to """{"elements":[]}""" }
        val s = service(http, "pk.test", scope = scope, supabase = "https://x.supabase.co")
        val first = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        clock = t0
        s.prefetch(first, 40_000.0); settle() // a road only Mapbox knows
        s.confirmFromTable(Fix(orlando, 5.0, 12.0, clock))
        assertEquals(56, s.speedLimitKph.value)
        // The next window starts in a dead zone: nothing answers.
        http.handler = { 503 to "" }
        val next = listOf(LatLng(28.5430, -81.3790), LatLng(28.5600, -81.3790))
        s.prefetch(next, 26_000.0); settle()
        assertEquals(1, s.tableSizeForTesting) // the last window's match is still there
        val asked = http.urls.count { it.contains("mapbox") }
        // A minute on, the retry of the failed tiles does not drop it either.
        clock = t0 + 61_000
        s.prefetch(next, 25_500.0); settle()
        assertEquals(1, s.tableSizeForTesting)
        assertEquals(asked, http.urls.count { it.contains("mapbox") })
        // A kilometre on (not fifteen), the whole stretch, Mapbox included, is asked for again.
        s.prefetch(next, 24_900.0); settle()
        assertEquals(asked + 1, http.urls.count { it.contains("mapbox") })
    }

    @Test fun aRetryForAFailedTileDoesNotAskACappedTileAgain() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val row = """{"mph":30,"path":[[-81.3790,28.5411],[-81.3790,28.5431]]}"""
        val cappedRows = "[" + List(SpeedLimitService.KOVA_ROW_CAP) { row }.joinToString(",") + "]"
        val asked = ArrayList<String>()
        // Our database: the tile at 28.54 always fills the cap; the tile at 28.55 fails. OpenStreetMap is fine.
        val http = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = """{"matchings":[]}"""
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                if (!url.contains("speed_limits_in_box")) return """{"elements":[]}"""
                val south = Regex("\"p_south\":([0-9.]+)").find(body)!!.groupValues[1].toDouble()
                val north = Regex("\"p_north\":([0-9.]+)").find(body)!!.groupValues[1].toDouble()
                val both = north - south > 0.02
                asked += if (both) "both" else if (south < 28.545) "capped" else "failing"
                return if (both || south < 28.545) cappedRows else throw HttpException(503, "")
            }
        }
        val s = service(http, scope = scope, supabase = "https://x.supabase.co")
        clock = t0
        s.prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5530, -81.3790)), 20_000.0); settle()
        assertEquals(listOf("both", "capped", "failing"), asked)
        val size = s.tableSizeForTesting
        clock = t0 + 61_000
        s.prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5530, -81.3790)), 19_900.0); settle()
        // Only the tile that failed is asked for again; what the capped one gave is reused.
        assertEquals(listOf("both", "capped", "failing", "failing"), asked)
        assertEquals(size, s.tableSizeForTesting)
    }

    // MARK: Review round 6

    private val metresEast = 1 / (111_320 * cos(Math.toRadians(28.5421)))
    private fun northSouthAt(east: Double) = "[[${orlando.longitude + east * metresEast},28.5411],[${orlando.longitude + east * metresEast},28.5431]]"

    @Test fun aFixNotMatchedToTheRouteIsNotGivenTheHighwayBesideItByALiveLookup() = runBlocking {
        // The state's highway runs 20 m east of the car, which is on a frontage road nobody has a limit for.
        val http = FakeHttp { url ->
            if (url.contains("speed_limits_in_box")) 200 to """[{"mph":65,"path":${northSouthAt(20.0)},"authoritative":true}]"""
            else 200 to """{"elements":[{"tags":{"maxspeed":"65 mph","highway":"motorway"},"geometry":[{"lat":28.5411,"lon":${orlando.longitude + 20 * metresEast}},{"lat":28.5431,"lon":${orlando.longitude + 20 * metresEast}}]}]}"""
        }
        val unmatched = service(http, supabase = "https://x.supabase.co")
        clock = t0
        unmatched.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0), matchedToRoute = false)?.join()
        assertNull(unmatched.speedLimitKph.value)
        // The same fix matched to the route (the route runs along that highway) keeps the 40 m reach, as on iOS.
        val matched = service(http, supabase = "https://x.supabase.co")
        matched.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0), matchedToRoute = true)?.join()
        assertEquals(105, matched.speedLimitKph.value)
    }

    @Test fun anUnmatchedFixTakesTheNearestLineAndTheOwnersRecordOnlyForTheSameRoad() {
        fun road(east: Double, kph: Int, authoritative: Boolean) =
            RoadSegment(listOf(LatLng(28.5411, orlando.longitude + east * metresEast), LatLng(28.5431, orlando.longitude + east * metresEast)), kph, authoritative)
        val frontage = road(3.0, 40, false)
        val highway = road(11.0, 105, true)
        // Both inside 12 m, 8 m apart: two roads, and the car is on the nearer one.
        assertEquals(40, SpeedLimitService.pickKovaRoad(listOf(highway, frontage), orlando, matchedToRoute = false)!!.kph)
        // Matched to the route, the owner's record wins out to 40 m (the rule kept from iOS).
        assertEquals(105, SpeedLimitService.pickKovaRoad(listOf(highway, frontage), orlando, matchedToRoute = true)!!.kph)
        assertEquals(105, SpeedLimitService.pickKovaRoad(listOf(road(35.0, 105, true), frontage), orlando, matchedToRoute = true)!!.kph)
        // One road drawn twice (4 m apart): the owner's record, though the estimate is a little nearer.
        assertEquals(72, SpeedLimitService.pickKovaRoad(listOf(road(2.0, 64, false), road(6.0, 72, true)), orlando, matchedToRoute = false)!!.kph)
        // Nothing within 12 m: no road for an unmatched fix, where a matched one reaches it.
        assertNull(SpeedLimitService.pickKovaRoad(listOf(road(20.0, 105, true)), orlando, matchedToRoute = false))
        assertEquals(105, SpeedLimitService.pickKovaRoad(listOf(road(20.0, 105, true)), orlando, matchedToRoute = true)!!.kph)
    }

    @Test fun emptyOrMalformedLimitEntriesAreNotMapboxSayingNoLimits() = runBlocking {
        fun reply(entries: String, coordinates: String = "[[-118,34],[-118.001,34]]") =
            """{"code":"Ok","matchings":[{"geometry":{"coordinates":$coordinates},"legs":[{"annotation":{"maxspeed":[$entries]}}]}]}"""
        val notAnswers = listOf(
            reply("{}"), // the count lines up, the entry says nothing
            reply("""{"unknown":"yes"}"""), reply("""{"unknown":false}"""), reply("""{"speed":35}"""), reply("""{"speed":"35","unit":"mph"}"""),
            reply("""{"speed":35,"unit":"furlongs"}"""), reply("""{"speed":0,"unit":"mph"}"""), reply("7"),
            reply("""{"unknown":true}""", "[[-118,34],[999,34]]"), reply("""{"unknown":true}""", "[[-118,34],\"x\"]"),
            // The marks are JSON booleans, and coordinates are numbers: text in their place is not understood.
            reply("""{"unknown":"true"}"""), reply("""{"none":"true"}"""), reply("""{"unknown":true,"none":"false"}"""),
            reply("""{"unknown":"true","speed":35,"unit":"mph"}"""), reply("""{"unknown":true}""", "[[\"-118\",\"34\"],[-118.001,34]]"),
        )
        for (text in notAnswers) {
            assertFalse(text, SpeedLimitService.mapboxAnsweredNoLimits(text))
            assertFalse(text, SpeedLimitService.mapboxWellFormed(text))
            // Fetched as a refresh, it neither erases the kept match nor replaces it.
            val cache = cache(ttlMs = 0, retentionMs = 3_600_000)
            cache.store(matchReply, SpeedLimitService.mapboxMatchingCacheKey(road))
            clock += 1000
            assertEquals(text, listOf(56), service(FakeHttp { 200 to text }, "pk.test", cache).mapboxSegments(road).map { it.kph })
            assertEquals(matchReply, cache.value(SpeedLimitService.mapboxMatchingCacheKey(road), allowingStale = true))
        }
        assertTrue(SpeedLimitService.mapboxAnsweredNoLimits(reply("""{"none":true}""")))
        assertTrue(SpeedLimitService.mapboxWellFormed(reply("""{"speed":50,"unit":"km/h"}""")))
    }

    @Test fun aMatchWithMalformedStretchesBesideGoodOnesIsUsedButNotWrittenDown() = runBlocking {
        val three = listOf(LatLng(34.0, -118.0), LatLng(34.0, -118.001), LatLng(34.0, -118.002))
        val mixed = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-118,34],[-118.001,34],[-118.002,34]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"},{}]}}]}]}"""
        val http = FakeHttp { 200 to mixed }
        val cache = cache(ttlMs = 3_600_000)
        assertEquals(listOf(56), service(http, "pk.test", cache).mapboxSegments(three).map { it.kph }) // the good stretch is used
        assertNull(cache.value(SpeedLimitService.mapboxMatchingCacheKey(three), allowingStale = true)) // but is not a month's answer
        assertEquals(listOf(56), service(http, "pk.test", cache).mapboxSegments(three).map { it.kph })
        assertEquals(2, http.count)
        // The same reply with every entry in order is written down, and the next trip asks nothing.
        http.handler = { 200 to mixed.replace(",{}]", """,{"unknown":true}]""") }
        repeat(2) { assertEquals(listOf(56), service(http, "pk.test", cache).mapboxSegments(three).map { it.kph }) }
        assertEquals(3, http.count)
    }

    @Test fun anOpenStreetMapReplyWithAnUnreadableWayIsUsedButNotWrittenDownAsTheWholeTile() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val good = """{"tags":{"maxspeed":"30 mph"},"geometry":[{"lat":28.5411,"lon":-81.3790},{"lat":28.5431,"lon":-81.3790}]}"""
        val other = """{"tags":{"maxspeed":"45 mph"},"geometry":[{"lat":28.5411,"lon":-81.3760},{"lat":28.5431,"lon":-81.3760}]}"""
        val http = FakeHttp { url -> if (url.contains("interpreter")) 200 to """{"elements":[$good,$other]}""" else 200 to """{"matchings":[]}""" }
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        fun overpass() = http.urls.count { it.contains("interpreter") }
        // A first drive writes the whole tile down: two roads.
        clock = t0
        service(http, scope = scope).prefetch(route, 20_000.0); settle()
        assertEquals(1, overpass())
        // Two months on it is asked again, and the second road comes back with a line that cannot be read.
        clock = t0 + 60L * 24 * 3600 * 1000
        val broken = """{"tags":{"maxspeed":"45 mph"},"geometry":[{"lat":28.5411,"lon":-81.3760},{"lat":"x","lon":-81.3760}]}"""
        http.handler = { url -> if (url.contains("interpreter")) 200 to """{"elements":[$good,$broken]}""" else 200 to """{"matchings":[]}""" }
        val s = service(http, scope = scope)
        s.prefetch(route, 20_000.0); settle()
        // The older whole copy still answers for the road the reply garbled.
        assertEquals(72, s.localLimit(LatLng(28.5421, -81.3760)))
        // And it was not replaced on disk: with the server down, the next trip still has both roads.
        http.handler = { url -> if (url.contains("interpreter")) 503 to "" else 200 to """{"matchings":[]}""" }
        val later = service(http, scope = scope)
        later.prefetch(route, 20_000.0); settle()
        assertEquals(72, later.localLimit(LatLng(28.5421, -81.3760)))
        assertEquals(48, later.localLimit(LatLng(28.5421, -81.3790)))

        val ways = SpeedLimitService.parseOverpassWays("""{"elements":[$good,$broken,7,{"tags":{"highway":"primary"}},{"tags":{"maxspeed":"signals"}},{"tags":{"maxspeed":"30"},"geometry":[{"lat":28.5,"lon":-81.3}]},{"tags":{"maxspeed":"30"},"geometry":[{"lat":28.5,"lon":-81.3},{"lat":128.5,"lon":-81.3}]}]}""")!!
        assertEquals(7, ways.rows)
        assertEquals(1, ways.segments.size)
        assertEquals(5, ways.faulty) // all but the good way and the one whose tag has no number
        assertEquals(0, SpeedLimitService.parseOverpassWays("""{"elements":[$good,$other]}""")!!.faulty)
    }

    @Test fun aCityReplyWithAnUnreadableStreetIsUsedButNotWrittenDownAsTheWholeTile() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        fun feature(mph: String, geometry: String) = """{"properties":{"postvz_sl":"$mph"},"geometry":$geometry}"""
        val good = feature("25", """{"type":"LineString","coordinates":[[-73.9500,40.7001],[-73.9500,40.7015]]}""")
        val broken = feature("30", """{"type":"LineString","coordinates":[[-73.9510,40.7001],[-73.9510,"x"]]}""")
        var features = "$good,$broken"
        val http = FakeHttp { url -> if (url.contains("cityofnewyork")) 200 to """{"features":[$features]}""" else 200 to """{"elements":[],"matchings":[]}""" }
        val route = listOf(LatLng(40.7002, -73.9500), LatLng(40.7014, -73.9500))
        fun city() = http.urls.count { it.contains("cityofnewyork") }
        clock = t0
        val first = service(http, scope = scope)
        first.prefetch(route, 20_000.0); settle()
        assertEquals(40, first.localLimit(LatLng(40.7008, -73.9500))) // used for this trip
        service(http, scope = scope).prefetch(route, 20_000.0); settle()
        assertEquals(2, city()) // not written down: asked again
        // In good order it is written down, and the trip after asks nothing.
        features = good
        service(http, scope = scope).prefetch(route, 20_000.0); settle()
        service(http, scope = scope).prefetch(route, 20_000.0); settle()
        assertEquals(3, city())

        val parsed = SpeedLimitService.parseNycFeatures("""{"features":[$good,$broken,3,
            ${feature("25", """{"type":"MultiLineString","coordinates":[[[-73.95,40.70],[-73.95,40.71]],[[-73.96,40.70]]]}""")},
            ${feature("25", """{"type":"Polygon","coordinates":[]}""")},${feature("25", "null")},${feature("0", "null")},{"properties":{},"geometry":null}]}""")!!
        assertEquals(8, parsed.rows)
        assertEquals(2, parsed.segments.size) // the good street, and the readable half of the multi-line
        assertEquals(7, parsed.faulty) // a street whose line is unreadable is a fault, posted or not: it cannot be placed
        assertNull(SpeedLimitService.parseNycFeatures("""{"message":"nope"}"""))
    }

    @Test fun aRowWithABadFlagOrAOnePointPathMakesTheBatchIncomplete() = runBlocking {
        val good = """{"mph":30,"path":[[-81.3790,28.5411],[-81.3790,28.5431]]}"""
        assertEquals(0, SpeedLimitService.parseKovaRows("[$good]")!!.faulty)
        for (bad in listOf(
            """{"mph":25,"path":[[-81.38,28.5421],[-81.38,28.5431]],"authoritative":"yes"}""",
            """{"mph":25,"path":[[-81.38,28.5421],[-81.38,28.5431]],"authoritative":null}""",
            """{"mph":25,"path":[[-81.38,28.5421],[-81.38,28.5431]],"authoritative":1}""",
            """{"mph":25,"path":[[-81.38,28.5421]]}""",
            """{"mph":25,"path":[]}""",
        )) {
            assertEquals(bad, 1, SpeedLimitService.parseKovaRows("[$good,$bad]")!!.faulty)
            // Used, not written down: the same stretch is asked for again by the next trip.
            val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
            val http = FakeHttp { url -> if (url.contains("speed_limits_in_box")) 200 to "[$good,$bad]" else 200 to """{"elements":[],"matchings":[]}""" }
            repeat(2) {
                service(http, scope = scope, supabase = "https://x.supabase.co").prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790)), 5_000.0)
                scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
            }
            assertEquals(bad, 2, http.urls.count { it.contains("speed_limits_in_box") })
            folder.root.listFiles()?.forEach { it.deleteRecursively() }
        }
    }

    @Test fun aRetryKeepsTheKeptCopyOfATileThatFilledTheCap() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        fun way(lat: Double, lon: Double, maxspeed: String) = """{"tags":{"maxspeed":"$maxspeed"},"geometry":[{"lat":$lat,"lon":$lon},{"lat":${lat + 0.002},"lon":$lon}]}"""
        // What the cap cuts off: 4,000 ways of another street, none of them the road being driven.
        val capped = """{"elements":[""" + List(SpeedLimitService.OVERPASS_ELEMENT_CAP) { way(28.5411, -81.3705, "25 mph") }.joinToString(",") + "]}"
        var later = false
        val http = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = """{"matchings":[]}"""
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                val query = java.net.URLDecoder.decode(body, "UTF-8")
                val souths = Regex("way\\(([0-9.]+),").findAll(query).map { it.groupValues[1].toDouble() }.toList()
                // The first drive: both tiles answer whole, a road in each.
                if (!later) return """{"elements":[${way(28.5411, -81.3790, "30 mph")},${way(28.5511, -81.3790, "40 mph")}]}"""
                // Two months on: the southern tile fills the cap, alone or with the other; the northern one fails.
                return if (souths.size > 1 || souths.single() < 28.545) capped else throw HttpException(503, "")
            }
        }
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5530, -81.3790))
        clock = t0
        service(http, scope = scope).prefetch(route, 20_000.0); settle()
        clock = t0 + 60L * 24 * 3600 * 1000
        later = true
        val s = service(http, scope = scope)
        s.prefetch(route, 20_000.0); settle()
        val south = LatLng(28.5421, -81.3790)
        val north = LatLng(28.5521, -81.3790)
        // Neither tile could be written down, so both kept copies stand in beside the partial reply.
        assertEquals(48, s.localLimit(south))
        assertEquals(64, s.localLimit(north))
        val size = s.tableSizeForTesting
        // A minute on the failed tile is asked for again (and fails again). The capped tile is not
        // read again, and its kept copy must not drop out of the rebuilt table.
        clock += 61_000
        s.prefetch(route, 19_900.0); settle()
        assertEquals(48, s.localLimit(south))
        assertEquals(64, s.localLimit(north))
        assertEquals(size, s.tableSizeForTesting)
    }

    @Test fun aRetryThatFillsAWindowThatHadFetchedNothingBooksTheWholeWindow() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val http = FakeHttp { 503 to "" }
        val s = service(http, "pk.test", scope = scope)
        val route = listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790))
        fun mapbox() = http.urls.count { it.contains("mapbox") }
        // The trip starts with no signal: nothing answers, Mapbox included.
        clock = t0
        s.prefetch(route, 40_000.0); settle()
        assertEquals(1, mapbox())
        assertEquals(0, s.tableSizeForTesting)
        // A minute and half a kilometre on, OpenStreetMap answers the retry.
        http.handler = { url ->
            if (url.contains("interpreter")) 200 to """{"elements":[{"tags":{"maxspeed":"30 mph"},"geometry":[{"lat":28.5411,"lon":-81.3790},{"lat":28.5431,"lon":-81.3790}]}]}"""
            else 200 to """{"matchings":[]}"""
        }
        clock = t0 + 61_000
        s.prefetch(route, 39_500.0); settle()
        assertEquals(1, s.tableSizeForTesting)
        assertEquals(1, mapbox()) // a retry never asks Mapbox
        // Past the kilometre at which an empty window is asked for whole again: it is no longer
        // empty, so nothing is asked, and Mapbox is not billed a second match for the same road.
        val asked = http.count
        s.prefetch(route, 38_900.0); settle()
        s.prefetch(route, 30_000.0); settle()
        assertEquals(1, mapbox())
        assertEquals(asked, http.count)
        // The next window is pulled where a full one would be, two kilometres before its end.
        s.prefetch(route, 26_900.0); settle()
        assertEquals(2, mapbox())
    }

    @Test fun twoWritesInTheSameMillisecondAreToldApartAndAVoidedClaimWritesNothing() = runBlocking {
        val cache = cache(ttlMs = 3_600_000)
        cache.store("old", "key")
        val read = cache.cached("key")!!
        val replacement = cache.store("new", "key") // the clock has not moved
        assertEquals(read.storedAt, cache.cached("key")!!.storedAt)
        assertNotEquals(read.id, replacement)
        cache.remove("key", onlyIfId = read.id)
        assertEquals("new", cache.value("key")) // the replacement is not the entry that was read
        cache.remove("key", onlyIfId = replacement)
        assertNull(cache.value("key"))

        // A writer that lost its claim while its write was on the way leaves the disk alone.
        val claim = DiskCache.Claim()
        assertEquals(cache.cached("held")?.id, null)
        val written = cache.store("mine", "held", claim)
        assertEquals(written, cache.cached("held")!!.id)
        claim.void()
        assertNull(cache.store("late", "held", claim))
        assertEquals("mine", cache.value("held"))
        assertNull(cache.store("late", "never", claim))
        assertNull(cache.value("never"))
        assertEquals(0, folder.root.walkTopDown().count { it.name.endsWith(".tmp") })
    }

    @Test fun anOverpassRemarkOfAnyKindIsNoAnswer() {
        assertNull(SpeedLimitService.overpassElements("""{"elements":[],"remark":""}"""))
        assertNull(SpeedLimitService.overpassElements("""{"elements":[],"remark":7}"""))
        assertNull(SpeedLimitService.overpassElements("""{"elements":[],"remark":null}"""))
        assertNull(SpeedLimitService.overpassElements("""{"elements":[],"remark":{"text":"timed out"}}"""))
        assertEquals(0, SpeedLimitService.overpassElements("""{"elements":[]}""")!!.size)
    }

    // MARK: Review round 7

    @Test fun aMatchedLookupStillOutIsVoidedWhenTheCarLeavesTheRoute() = runBlocking {
        // The state's highway runs 20 m east of the car. Matched to the route, a live lookup takes it.
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        var database = 0
        val http = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String = "[]"
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                if (!url.contains("speed_limits_in_box")) return """{"elements":[]}"""
                database++
                gate.await()
                return """[{"mph":65,"path":${northSouthAt(20.0)},"authoritative":true}]"""
            }
        }
        val s = service(http, supabase = "https://x.supabase.co")
        s.setLimitForTesting(40)
        clock = t0
        val matched = s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))!!
        // A second later the car is no longer on the route's line: an accepted fix, not matched.
        clock = t0 + 1_000
        val unmatched = s.refreshIfNeeded(Fix(LatLng(orlando.latitude + 0.0001, orlando.longitude), 5.0, 12.0, clock), matchedToRoute = false)
        assertTrue(matched.isCancelled)
        // The fix in hand asks for itself, at once, by the unmatched rule.
        assertTrue(unmatched != null)
        assertEquals(2, database)
        gate.complete(Unit)
        joinAll(matched, unmatched!!)
        // The highway 20 m away is not this road's limit, and the old lookup's 65 never landed.
        assertNull(s.speedLimitKph.value)
    }

    @Test fun anUnmatchedLookupIsNotVoidedByAnotherUnmatchedFix() = runBlocking {
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val http = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String = "[]"
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                gate.await()
                return if (url.contains("speed_limits_in_box")) """[{"mph":30,"path":${northSouthAt(2.0)},"authoritative":true}]""" else """{"elements":[]}"""
            }
        }
        val s = service(http, supabase = "https://x.supabase.co")
        clock = t0
        val first = s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0), matchedToRoute = false)!!
        clock = t0 + 1_000
        assertNull(s.refreshIfNeeded(Fix(LatLng(orlando.latitude + 0.0001, orlando.longitude), 5.0, 12.0, clock), matchedToRoute = false))
        gate.complete(Unit)
        first.join()
        assertEquals(48, s.speedLimitKph.value)
    }

    private val brooklyn = LatLng(40.7008, -73.9500)
    private val brooklynMetresEast = 1 / (111_320 * cos(Math.toRadians(40.7008)))
    private fun cityRow(limit: String, east: Double) =
        """{"postvz_sl":$limit,"the_geom":{"type":"MultiLineString","coordinates":[[[${brooklyn.longitude + east * brooklynMetresEast},40.7001],[${brooklyn.longitude + east * brooklynMetresEast},40.7015]]]}}"""

    /** A north-south centreline [east] metres east of the fix (west when negative), as the parser hands it on. */
    private fun street(east: Double, kph: Int?): SpeedLimitService.NycStreet {
        val lon = brooklyn.longitude + east * brooklynMetresEast
        return SpeedLimitService.NycStreet(kotlin.math.abs(east), kph, listOf(listOf(LatLng(40.7001, lon), LatLng(40.7015, lon))))
    }

    @Test fun theCitysLiveAnswerIsTheStreetUnderTheCarNotTheLowestLimitNearby() = runBlocking {
        assertTrue(ServiceRegion.isWithinNYC(brooklyn))
        // The car's street, 3 m away, is posted 30. The service road 15 m away is posted 15.
        var rows = "[${cityRow("\"15\"", 15.0)},${cityRow("\"30\"", 3.0)}]"
        val http = FakeHttp { url -> if (url.contains("cityofnewyork")) 200 to rows else 503 to "" }
        val s = service(http)
        clock = t0
        s.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))?.join()
        assertEquals(48, s.speedLimitKph.value) // 30 mph: the nearest street, not the lowest number in the circle
        // The lines are asked for, or there would be nothing to measure to.
        val asked = java.net.URLDecoder.decode(http.urls.first { it.contains("cityofnewyork") }, "UTF-8")
        assertTrue(asked, asked.contains("\$select=postvz_sl,the_geom"))

        // Two segments of the same street, overlapping: the lower limit is the safe one.
        assertEquals(24, SpeedLimitService.pickNycRoad(listOf(street(3.0, 48), street(5.0, 24), street(15.0, 16)), brooklyn, matchedToRoute = true)!!.kph)

        // Not matched to the route, only a street the fix is practically on (12 m) is its street.
        rows = "[${cityRow("\"15\"", 15.0)}]"
        val unmatched = service(http)
        unmatched.setLimitForTesting(50)
        unmatched.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0), matchedToRoute = false)?.join()
        assertNull(unmatched.speedLimitKph.value) // the city answered: nothing posted on this street
        val matched = service(http)
        matched.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))?.join()
        assertEquals(24, matched.speedLimitKph.value)
    }

    @Test fun aCityReplyWhoseLimitsCannotBeReadDoesNotClearTheSign() = runBlocking {
        val line = """{"type":"LineString","coordinates":[[-73.9500,40.7001],[-73.9500,40.7015]]}"""
        val malformed = listOf(
            """[{"postvz_sl":{"mph":25},"the_geom":$line}]""", // an object where the number goes
            """[{"postvz_sl":"twenty-five","the_geom":$line}]""",
            """[{"postvz_sl":[25],"the_geom":$line}]""",
            """[7]""",
            """[{"postvz_sl":"25","the_geom":"somewhere"}]""", // a limit with no line to place it by
            """{"message":"nope"}""",
        )
        for (reply in malformed) {
            val s = service(FakeHttp { url -> if (url.contains("cityofnewyork")) 200 to reply else 503 to "" })
            s.setLimitForTesting(50)
            clock = t0
            s.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))?.join()
            assertEquals(reply, 50, s.speedLimitKph.value)
        }
        // A street with no posted limit, said in good order, is an answer and does clear it.
        for (reply in listOf("[]", """[{"the_geom":$line}]""", """[{"postvz_sl":null,"the_geom":$line}]""", """[{"postvz_sl":"0","the_geom":$line}]""")) {
            val s = service(FakeHttp { url -> if (url.contains("cityofnewyork")) 200 to reply else 503 to "" })
            s.setLimitForTesting(50)
            s.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))?.join()
            assertNull(reply, s.speedLimitKph.value)
        }
        // Good rows beside a bad one still give the street its limit.
        val rows = SpeedLimitService.parseNycRows("""[{"postvz_sl":25,"the_geom":$line},{"postvz_sl":{},"the_geom":$line}]""", brooklyn)!!
        assertEquals(listOf(40), rows.roads.map { it.kph })
        assertEquals(1, rows.faulty)
    }

    // MARK: Review round 8

    /** A fix [metres] north of [orlando], stamped by both clocks. */
    private fun stamped(metres: Double, wallMs: Long, elapsedMs: Long?) =
        Fix(LatLng(orlando.latitude + metres / 111_320, orlando.longitude), 5.0, 12.0, wallMs, elapsedMs)

    @Test fun aFixIsJudgedByItsMonotonicStampWhenItHasOneAndTheWallClockOnlyWhenItHasNot() {
        var wall = t0
        var mono = 500_000L
        val s = SpeedLimitService(CoroutineScope(Dispatchers.Unconfined), FakeHttp(), folder.root, "", null, "anon", now = { wall }, monotonicNow = { mono })
        // The device clock is an hour behind the fixes' own wall stamps; by the monotonic clock they are a second old.
        assertTrue(s.expireIfUnconfirmed(stamped(0.0, wall + 3_600_000, mono - 1_000)))
        // Ordering too: the wall stamp runs backwards, the monotonic one forwards.
        mono += 1_000
        assertTrue(s.expireIfUnconfirmed(stamped(12.0, wall + 3_000_000, mono - 1_000)))
        // Older by the monotonic clock is older, whatever its wall stamp says.
        assertFalse(s.expireIfUnconfirmed(stamped(24.0, wall + 3_700_000, mono - 5_000)))
        // Fresh by the wall clock, 30 s old by the monotonic one: stale.
        assertFalse(s.expireIfUnconfirmed(stamped(24.0, wall, mono - 30_000)))
        // And well in the future by the monotonic clock is not taken either.
        assertFalse(s.expireIfUnconfirmed(stamped(24.0, wall, mono + 20_000)))
        // A fix with no monotonic stamp is judged by the wall clock, against the last fix's wall stamp.
        val unstamped = SpeedLimitService(CoroutineScope(Dispatchers.Unconfined), FakeHttp(), folder.root, "", null, "anon", now = { wall }, monotonicNow = { mono })
        assertFalse(unstamped.expireIfUnconfirmed(stamped(0.0, wall - 3_600_000, null)))
        assertTrue(unstamped.expireIfUnconfirmed(stamped(0.0, wall - 1_000, mono - 1_000)))
        wall += 1_000; mono += 1_000
        assertTrue(unstamped.expireIfUnconfirmed(stamped(12.0, wall - 500, null)))
        assertFalse(unstamped.expireIfUnconfirmed(stamped(24.0, wall - 3_000, null)))
    }

    @Test fun theSignsOwnClockIsTheMonotonicOneSoAWallClockSetBackMidTripChangesNothing() {
        var wall = t0
        var mono = 500_000L
        val s = SpeedLimitService(CoroutineScope(Dispatchers.Unconfined), FakeHttp(), folder.root, "", null, "anon", now = { wall }, monotonicNow = { mono })
        s.setLimitForTesting(100)
        // Thirty seconds of motorway, with the device clock set back a day in the middle of it.
        for (i in 0..30) {
            if (i == 10) wall -= 24 * 3_600_000L
            mono += 1_000; wall += 1_000
            s.expireIfUnconfirmed(stamped(i * 36.0, wall, mono))
        }
        assertNull(s.speedLimitKph.value) // unconfirmed for over 400 m and 25 s: down on time
    }

    @Test fun theCitysLiveLookupAsksForStreetsCrossingASmallBoxAndFindsTheStreetUnderTheFix() = runBlocking {
        // Ridge Boulevard, mid-block. `within_circle(the_geom, lat, lon, 20)` answered `[]` here;
        // this is the city's reply to the box query, saved from the live endpoint.
        val ridge = LatLng(40.63511296, -74.02924656)
        val saved = """[{"postvz_sl":"25","the_geom":{"type":"MultiLineString","coordinates":[[[-74.02913542083873,40.63538098737866],[-74.02935769808063,40.63484493199372]]]}}]"""
        assertTrue(ServiceRegion.isWithinNYC(ridge))
        val where = SpeedLimitService.nycLiveWhere(ridge)
        // About 45 m a side, longitude first, closed.
        assertEquals("intersects(the_geom, 'POLYGON((-74.029510 40.634913, -74.028983 40.634913, -74.028983 40.635313, -74.029510 40.635313, -74.029510 40.634913))')", where)
        val http = FakeHttp { url -> if (url.contains("cityofnewyork")) 200 to saved else 503 to "" }
        for (matched in listOf(true, false)) {
            val s = service(http)
            clock = t0
            s.refreshIfNeeded(Fix(ridge, 5.0, 8.0, t0), matchedToRoute = matched)?.join()
            assertEquals(40, s.speedLimitKph.value) // 25 mph
        }
        val asked = java.net.URLDecoder.decode(http.urls.first { it.contains("cityofnewyork") }, "UTF-8")
        assertTrue(asked, asked.contains("\$where=$where"))
        assertFalse(asked, asked.contains("within_circle"))
        assertTrue(asked, asked.contains("\$limit=${SpeedLimitService.NYC_LIVE_ROW_CAP}"))
        val street = SpeedLimitService.parseNycRows(saved, ridge)!!
        assertEquals(1, street.rows)
        assertTrue(street.roads.single().distance < 1.0) // the fix is on the line

        // The box reaches further than a street may be: the distance to the line still decides.
        var rows = "[${cityRow("\"15\"", 21.0)}]"
        val far = FakeHttp { url -> if (url.contains("cityofnewyork")) 200 to rows else 503 to "" }
        val beyond = service(far)
        beyond.setLimitForTesting(50)
        beyond.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))?.join()
        assertNull(beyond.speedLimitKph.value) // 21 m off is the next street over: nothing posted on this one

        // A reply sitting on the row limit was cut short: not an answer, in either direction.
        rows = "[" + (1..SpeedLimitService.NYC_LIVE_ROW_CAP).joinToString(",") { cityRow("\"15\"", 30.0 + it) } + "]"
        val full = service(far)
        full.setLimitForTesting(50)
        full.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))?.join()
        assertEquals(50, full.speedLimitKph.value)
        rows = "[" + (1..SpeedLimitService.NYC_LIVE_ROW_CAP).joinToString(",") { cityRow("\"15\"", 3.0) } + "]"
        val fullAndNear = service(far)
        fullAndNear.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))?.join()
        assertNull(fullAndNear.speedLimitKph.value)
    }

    @Test fun centrelinesOnOppositeSidesOfTheFixAreTwoStreetsThoughTheirDistancesAreClose() {
        // 1 m west and 6 m east: 7 m apart. The nearest is the car's street, not the lower limit.
        assertEquals(48, SpeedLimitService.pickNycRoad(listOf(street(-1.0, 48), street(6.0, 24)), brooklyn, matchedToRoute = true)!!.kph)
        assertEquals(48, SpeedLimitService.pickNycRoad(listOf(street(6.0, 24), street(-1.0, 48)), brooklyn, matchedToRoute = false)!!.kph)
        // On the same side they are 5 m apart: one street drawn twice, and the lower limit is the safe one.
        assertEquals(24, SpeedLimitService.pickNycRoad(listOf(street(1.0, 48), street(6.0, 24)), brooklyn, matchedToRoute = true)!!.kph)
        // The table and our own database judge "the same road" the same way.
        fun line(east: Double) = listOf(LatLng(40.7001, brooklyn.longitude + east * brooklynMetresEast), LatLng(40.7015, brooklyn.longitude + east * brooklynMetresEast))
        val s = service()
        s.setTableForTesting(listOf(RoadSegment(line(-1.0), 40, false), RoadSegment(line(6.0), 105, true)))
        assertEquals(40, s.localLimit(brooklyn))
        s.setTableForTesting(listOf(RoadSegment(line(1.0), 40, false), RoadSegment(line(6.0), 105, true)))
        assertEquals(105, s.localLimit(brooklyn))
        assertEquals(40, SpeedLimitService.pickKovaRoad(listOf(RoadSegment(line(-1.0), 40, false), RoadSegment(line(6.0), 105, true)), brooklyn, matchedToRoute = false)!!.kph)
        assertEquals(105, SpeedLimitService.pickKovaRoad(listOf(RoadSegment(line(1.0), 40, false), RoadSegment(line(6.0), 105, true)), brooklyn, matchedToRoute = false)!!.kph)
    }

    @Test fun theCarsOwnStreetWithNothingPostedIsNotGivenACrossStreetsLimit() = runBlocking {
        // The car's street, 2 m away, has no posted limit; a street 15 m away is posted 25.
        for (unposted in listOf("null", "\"0\"")) {
            val rows = "[${cityRow("\"25\"", 15.0)},${cityRow(unposted, 2.0)}]"
            val parsed = SpeedLimitService.parseNycRows(rows, brooklyn)!!
            assertEquals(listOf(40, null), parsed.roads.map { it.kph })
            assertEquals(0, parsed.faulty)
            val picked = SpeedLimitService.pickNycRoad(parsed.roads, brooklyn, matchedToRoute = true)!!
            assertNull(picked.kph)
            assertEquals(2.0, picked.distance, 0.5)
            // Through the service: the city says nothing is posted here, so the old number comes down.
            val s = service(FakeHttp { url -> if (url.contains("cityofnewyork")) 200 to rows else 503 to "" })
            s.setLimitForTesting(50)
            clock = t0
            s.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))?.join()
            assertNull(unposted, s.speedLimitKph.value)
        }
        // The other way about, the posted street under the car is the answer.
        assertEquals(40, SpeedLimitService.pickNycRoad(listOf(street(2.0, 40), street(15.0, null)), brooklyn, matchedToRoute = true)!!.kph)
        // One street drawn as two segments, one of them posted: that is its limit.
        assertEquals(40, SpeedLimitService.pickNycRoad(listOf(street(2.0, null), street(4.0, 40)), brooklyn, matchedToRoute = true)!!.kph)
        // An unposted street that cannot be placed is a fault, and no street at all.
        val unplaced = SpeedLimitService.parseNycRows("""[{"postvz_sl":null,"the_geom":"somewhere"}]""", brooklyn)!!
        assertTrue(unplaced.roads.isEmpty())
        assertEquals(1, unplaced.faulty)
    }

    @Test fun aTraceMapboxDidNotMatchWithdrawsNothing() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val match = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-81.3790,28.5411],[-81.3790,28.5431]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}"""
        for (reply in listOf("""{"code":"Ok","matchings":[]}""", """{"code":"NoMatch","matchings":[]}""", """{"code":"NoSegment"}""")) {
            var mapbox = 200 to match
            val http = FakeHttp { url -> if (url.contains("mapbox")) mapbox else if (url.contains("speed_limits_in_box")) 200 to "[]" else 200 to """{"elements":[]}""" }
            val s = service(http, "pk.test", scope = scope, supabase = "https://x.supabase.co")
            clock = t0
            s.prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790)), 40_000.0); settle()
            assertEquals(56, s.localLimit(orlando))
            mapbox = 200 to reply
            s.prefetch(listOf(LatLng(28.5416, -81.3790), LatLng(28.5600, -81.3790)), 26_000.0); settle()
            assertEquals(reply, 56, s.localLimit(orlando)) // nothing was matched, so nothing was said about this road
        }
    }

    @Test fun aWithdrawnMapboxLimitLeavesTheTableAtOnceAndTilesStillLoadingDoNotPutItBack() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        val match = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-81.3790,28.5411],[-81.3790,28.5431]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}"""
        val withdrawn = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-81.3790,28.5411],[-81.3790,28.5600]]},"legs":[{"annotation":{"maxspeed":[{"unknown":true}]}}]}]}"""
        val mapbox = java.util.concurrent.atomic.AtomicReference(match)
        val database = java.util.concurrent.atomic.AtomicReference("[]")
        val held = java.util.concurrent.atomic.AtomicBoolean(false)
        val waiting = java.util.concurrent.atomic.AtomicInteger()
        val databaseGate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val overpassGate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val http = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String = mapbox.get()
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                val gate = if (url.contains("speed_limits_in_box")) databaseGate else overpassGate
                if (held.get()) { waiting.incrementAndGet(); gate.await() }
                return if (gate === databaseGate) database.get() else """{"elements":[]}"""
            }
        }
        // The disk is read on other threads, so what follows is waited for, not assumed.
        suspend fun until(what: () -> Boolean) = kotlinx.coroutines.withTimeout(10_000) { while (!what()) kotlinx.coroutines.delay(5) }
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val s = service(http, "pk.test", scope = scope, supabase = "https://x.supabase.co")
        clock = t0
        s.prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790)), 40_000.0); settle()
        assertEquals(56, s.localLimit(orlando)) // a road only Mapbox knows
        assertEquals(1, s.tableSizeForTesting)

        // The next window: Mapbox answers at once that the limit is gone; the tiles are still out.
        mapbox.set(withdrawn)
        held.set(true)
        // Another street in the window, 200 m east, for the database to answer with later.
        database.set("""[{"mph":30,"path":[[-81.3770,28.5411],[-81.3770,28.5431]]}]""")
        s.prefetch(listOf(LatLng(28.5416, -81.3790), LatLng(28.5600, -81.3790)), 26_000.0)
        until { waiting.get() == 2 && s.tableSizeForTesting == 0 }
        assertNull(s.localLimit(orlando)) // gone already, with every tile still loading
        // A tile batch answers: its roads go up, and the withdrawn number does not come back with them.
        databaseGate.complete(Unit)
        until { s.tableSizeForTesting > 0 }
        assertEquals(1, s.tableSizeForTesting)
        assertEquals(48, s.localLimit(LatLng(28.5421, -81.3770)))
        assertNull(s.localLimit(orlando))
        overpassGate.complete(Unit)
        settle()
        assertEquals(1, s.tableSizeForTesting)
        assertNull(s.localLimit(orlando))
    }

    @Test fun anOverpassTagThatIsNotTextOrAWayOfOnePointIsAFaultNotAnAnswer() = runBlocking {
        val line = """[{"lat":28.5411,"lon":-81.3790},{"lat":28.5431,"lon":-81.3790}]"""
        val faults = listOf(
            """{"elements":[{"type":"way","tags":{"maxspeed":null,"highway":"residential"},"geometry":$line}]}""",
            """{"elements":[{"type":"way","tags":{"maxspeed":30},"geometry":$line}]}""", // OSM tags are text
            """{"elements":[{"type":"way","tags":{"maxspeed":true},"geometry":$line}]}""",
            """{"elements":[{"type":"way","tags":{"maxspeed":["30 mph"]},"geometry":$line}]}""",
            """{"elements":[{"type":"way","tags":{"maxspeed":"30 mph"},"geometry":[{"lat":28.5421,"lon":-81.3790}]}]}""", // a point is not a road
            """{"elements":[{"type":"way","tags":{"maxspeed":"30 mph"},"geometry":[]}]}""",
        )
        for (reply in faults) {
            // Live: the sign is not cleared on such a reply, and a one-point way is not the road.
            val s = service(FakeHttp { 200 to reply })
            s.setLimitForTesting(50)
            clock = t0
            s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
            assertEquals(reply, 50, s.speedLimitKph.value)
            // By the tile: counted as a fault, so the tile is not written down as whole.
            val parsed = SpeedLimitService.parseOverpassWays(reply)!!
            assertTrue(reply, parsed.segments.isEmpty())
            assertEquals(reply, 1, parsed.faulty)
        }
        // A good way beside them is still the road.
        val good = """{"type":"way","tags":{"maxspeed":"30 mph","highway":"residential"},"geometry":$line}"""
        val s = service(FakeHttp { 200 to """{"elements":[{"type":"way","tags":{"maxspeed":null},"geometry":$line},$good]}""" })
        s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
        assertEquals(48, s.speedLimitKph.value)
    }

    @Test fun aCityTileWithALimitThatIsNotANumberIsNotTheWholeTile() {
        val line = """{"type":"LineString","coordinates":[[-73.9500,40.7001],[-73.9500,40.7015]]}"""
        fun feature(limit: String) = """{"properties":{"postvz_sl":$limit},"geometry":$line}"""
        val parsed = SpeedLimitService.parseNycFeatures(
            """{"features":[${feature("\"25\"")},${feature("30")},${feature("{\"mph\":25}")},${feature("\"fast\"")},${feature("[25]")},${feature("true")},${feature("null")},${feature("\"0\"")},{"properties":{},"geometry":$line},{"geometry":$line}]}""",
        )!!
        // A street with no limit posted (null, zero, the field left out) is kept as a road with none.
        assertEquals(listOf(40, 48, null, null, null), parsed.segments.map { it.kph })
        assertTrue(parsed.segments.all { it.isAuthoritative })
        // The object, the word, the list and the flag are faults, and so is a street with no properties at all; no limit posted is not.
        assertEquals(5, parsed.faulty)
    }

    @Test fun anOverpassReplyWhoseWaysCannotBeReadDoesNotClearTheSign() = runBlocking {
        val way = """{"type":"way","tags":{"maxspeed":"30 mph","highway":"residential"},"geometry":[{"lat":28.5411,"lon":-81.3790},{"lat":28.5431,"lon":-81.3790}]}"""
        val malformed = listOf(
            """{"elements":[{}]}""",
            """{"elements":[3]}""",
            """{"elements":[{"type":"way","tags":{"highway":"residential"}}]}""", // no maxspeed, though only ways with one were asked for
            """{"elements":[{"type":"way","tags":{"maxspeed":"30 mph"},"geometry":[{"lat":"x","lon":-81.3790}]}]}""",
            // Coordinates are numbers: text that reads as one is not a point.
            """{"elements":[{"type":"way","tags":{"maxspeed":"30 mph"},"geometry":[{"lat":"28.5411","lon":"-81.3790"},{"lat":"28.5431","lon":"-81.3790"}]}]}""",
            """{"elements":[{"type":"way","tags":{"maxspeed":"30 mph"}}]}""",
        )
        for (reply in malformed) {
            val s = service(FakeHttp { 200 to reply })
            s.setLimitForTesting(50)
            clock = t0
            s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
            assertEquals(reply, 50, s.speedLimitKph.value)
        }
        // In good order: no tagged way, or a tag we do not use, is "nothing posted here".
        for (reply in listOf("""{"elements":[]}""", """{"elements":[{"type":"way","tags":{"maxspeed":"signals"},"geometry":[{"lat":28.5411,"lon":-81.3790},{"lat":28.5431,"lon":-81.3790}]}]}""")) {
            val s = service(FakeHttp { 200 to reply })
            s.setLimitForTesting(50)
            s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
            assertNull(reply, s.speedLimitKph.value)
        }
        // A good way beside an unreadable one is still the road.
        val s = service(FakeHttp { 200 to """{"elements":[{},$way]}""" })
        s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
        assertEquals(48, s.speedLimitKph.value)
    }

    @Test fun aWindowMapboxAnswersWithNoLimitsDoesNotCarryTheLastWindowsMatches() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val match = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-81.3790,28.5411],[-81.3790,28.5431]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}"""
        // Matched, in good order, every stretch unknown: how a withdrawn limit looks.
        val withdrawn = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-81.3790,28.5411],[-81.3790,28.5600]]},"legs":[{"annotation":{"maxspeed":[{"unknown":true}]}}]}]}"""
        var mapbox = 200 to match
        val http = FakeHttp { url -> if (url.contains("mapbox")) mapbox else if (url.contains("speed_limits_in_box")) 200 to "[]" else 200 to """{"elements":[]}""" }
        val s = service(http, "pk.test", scope = scope, supabase = "https://x.supabase.co")
        clock = t0
        s.prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790)), 40_000.0); settle() // a road only Mapbox knows
        assertEquals(56, s.localLimit(orlando))
        // The next window, over the same road: Mapbox matches it and has no limit for it any more.
        mapbox = 200 to withdrawn
        val next = listOf(LatLng(28.5416, -81.3790), LatLng(28.5600, -81.3790))
        s.prefetch(next, 26_000.0); settle()
        assertEquals(0, s.tableSizeForTesting)
        assertNull(s.localLimit(orlando))
        // And a retry of the window does not bring it back from the window's own copy.
        assertTrue(SpeedLimitService.mapboxAnsweredNoLimits(withdrawn))

        // A match that merely failed keeps them, as before: that is a dead zone, not a withdrawal.
        val other = service(http, "pk.test", scope = scope, supabase = "https://x.supabase.co")
        mapbox = 200 to match
        other.prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790)), 40_000.0); settle()
        mapbox = 200 to """{"matchings":[{}]}""" // malformed: not an answer
        other.prefetch(next, 26_000.0); settle()
        assertEquals(56, other.localLimit(orlando))
    }

    @Test fun theSignShowsThePostedNumberInTheLocalSignsUnitsWhateverTheDisplayUnits() {
        val mph65 = 29.0576f // metres a second
        // In the United States with metric units: the rectangle says 65, as the roadside one does,
        // and the rider's own speed stays in km/h with its label.
        val metricInUs = com.kovamaps.android.ui.map.Speedometer.of(mph65, limitKph = 105, usesMiles = false, usSign = true)
        assertEquals(65, metricInUs.limit)
        assertEquals("miles per hour", metricInUs.limitUnitWords)
        assertEquals(105, metricInUs.speed)
        assertEquals("km/h", metricInUs.unit)
        assertEquals("kilometres per hour", metricInUs.speedUnitWords)
        assertFalse(metricInUs.over) // at the limit, in either units
        assertTrue(com.kovamaps.android.ui.map.Speedometer.of(31.3f, 105, usesMiles = false, usSign = true).over) // 113 km/h against a posted 65 mph
        // Abroad with miles: the ring says 100, and the rider's speed stays in mph.
        val milesAbroad = com.kovamaps.android.ui.map.Speedometer.of(mph65, limitKph = 100, usesMiles = true, usSign = false)
        assertEquals(100, milesAbroad.limit)
        assertEquals("kilometres per hour", milesAbroad.limitUnitWords)
        assertEquals(65, milesAbroad.speed)
        assertEquals("mph", milesAbroad.unit)
        assertTrue(milesAbroad.over) // 65 mph is over 100 km/h (62 mph), though 65 is not over 100
        assertFalse(com.kovamaps.android.ui.map.Speedometer.of(26.8f, 100, usesMiles = true, usSign = false).over) // 60 mph
        // Units that agree with the sign are as they were.
        assertEquals(65, com.kovamaps.android.ui.map.Speedometer.of(mph65, 105, usesMiles = true, usSign = true).limit)
        assertNull(com.kovamaps.android.ui.map.Speedometer.of(null, null, usesMiles = true, usSign = true).limit)
        // The car's sign follows the same rule.
        val s = service()
        assertEquals(65 to "mph", com.kovamaps.android.car.signLimit(s, 105, usSign = true))
        assertEquals(105 to "km/h", com.kovamaps.android.car.signLimit(s, 105, usSign = false))
        assertNull(com.kovamaps.android.car.signLimit(s, null, usSign = true))
    }

    // MARK: Review round 9

    /** A line through [brooklyn]'s block: north-south [east] metres east of the fix, or east-west [north] metres north of it. */
    private fun northSouth(east: Double, reversed: Boolean = false): List<LatLng> {
        val lon = brooklyn.longitude + east * brooklynMetresEast
        return listOf(LatLng(40.7001, lon), LatLng(40.7015, lon)).let { if (reversed) it.reversed() else it }
    }
    private fun eastWest(north: Double): List<LatLng> {
        val lat = brooklyn.latitude + north / 111_320
        return listOf(LatLng(lat, brooklyn.longitude - 0.001), LatLng(lat, brooklyn.longitude + 0.001))
    }

    @Test fun aRoadCrossingTheCarsOwnIsAnotherRoadHoweverNearItsLinePasses() {
        // The pieces: the same road only within 6 m and running the same way, or the opposite way.
        assertFalse(SpeedLimitService.sameRoad(brooklyn, northSouth(1.0), eastWest(3.0)))
        assertTrue(SpeedLimitService.sameRoad(brooklyn, northSouth(1.0), northSouth(4.0)))
        assertTrue(SpeedLimitService.sameRoad(brooklyn, northSouth(1.0), northSouth(4.0, reversed = true)))
        assertFalse(SpeedLimitService.sameRoad(brooklyn, northSouth(-1.0), northSouth(6.0)))
        // 20 degrees off is the same road bending; 45 is a road leaving it.
        fun slanted(degrees: Double) = listOf(brooklyn, LatLng(brooklyn.latitude + 0.0005 * cos(Math.toRadians(degrees)), brooklyn.longitude + 0.0005 * kotlin.math.sin(Math.toRadians(degrees)) / cos(Math.toRadians(40.7008))))
        assertTrue(SpeedLimitService.sameRoad(brooklyn, northSouth(1.0), slanted(20.0)))
        assertFalse(SpeedLimitService.sameRoad(brooklyn, northSouth(1.0), slanted(45.0)))
        // A doubled point has no direction of its own: the stretch beside it gives it.
        assertTrue(SpeedLimitService.sameRoad(brooklyn, northSouth(1.0), listOf(northSouth(4.0)[0], northSouth(4.0)[0], northSouth(4.0)[1])))

        // The car is 1 m from its own street; the cross street's line passes 3 m from it.
        // The city: the car's street is posted 30, the cross street 15. Not the lower of the two.
        fun street(line: List<LatLng>, kph: Int?) = SpeedLimitService.NycStreet(Geo.distanceToLine(brooklyn, line), kph, listOf(line))
        for (matched in listOf(true, false)) {
            assertEquals(48, SpeedLimitService.pickNycRoad(listOf(street(eastWest(3.0), 24), street(northSouth(1.0), 48)), brooklyn, matched)!!.kph)
            assertEquals(48, SpeedLimitService.pickNycRoad(listOf(street(northSouth(6.0), 24), street(northSouth(-1.0), 48)), brooklyn, matched)!!.kph)
            // One street drawn once each way, 3 m apart: the lower limit, as before.
            assertEquals(24, SpeedLimitService.pickNycRoad(listOf(street(northSouth(4.0, reversed = true), 24), street(northSouth(1.0), 48)), brooklyn, matched)!!.kph)
        }
        // The route table: the owner's record on the cross street does not outrank the car's own street.
        val s = service()
        for (within in listOf(SpeedLimitService.TABLE_MATCH_METRES, SpeedLimitService.UNMATCHED_TABLE_METRES)) {
            s.setTableForTesting(listOf(RoadSegment(eastWest(3.0), 105, true), RoadSegment(northSouth(1.0), 40, false)))
            assertEquals(40, s.localLimit(brooklyn, within))
            s.setTableForTesting(listOf(RoadSegment(northSouth(6.0), 105, true), RoadSegment(northSouth(-1.0), 40, false)))
            assertEquals(40, s.localLimit(brooklyn, within))
            s.setTableForTesting(listOf(RoadSegment(northSouth(4.0, reversed = true), 105, true), RoadSegment(northSouth(1.0), 40, false)))
            assertEquals(105, s.localLimit(brooklyn, within))
        }
        // Our database, for a fix not matched to the route.
        assertEquals(40, SpeedLimitService.pickKovaRoad(listOf(RoadSegment(eastWest(3.0), 105, true), RoadSegment(northSouth(1.0), 40, false)), brooklyn, matchedToRoute = false)!!.kph)
        assertEquals(40, SpeedLimitService.pickKovaRoad(listOf(RoadSegment(northSouth(6.0), 105, true), RoadSegment(northSouth(-1.0), 40, false)), brooklyn, matchedToRoute = false)!!.kph)
        assertEquals(105, SpeedLimitService.pickKovaRoad(listOf(RoadSegment(northSouth(4.0, reversed = true), 105, true), RoadSegment(northSouth(1.0), 40, false)), brooklyn, matchedToRoute = false)!!.kph)
        // OpenStreetMap's live ways.
        fun way(line: List<LatLng>, rank: Int, kph: Int) = LiveRoad(Geo.distanceToLine(brooklyn, line), rank, kph, line)
        assertEquals(40, SpeedLimitService.pickLiveRoad(listOf(way(eastWest(3.0), 6, 105), way(northSouth(1.0), 1, 40)), brooklyn)!!.kph)
        assertEquals(40, SpeedLimitService.pickLiveRoad(listOf(way(northSouth(6.0), 6, 105), way(northSouth(-1.0), 1, 40)), brooklyn)!!.kph)
        assertEquals(105, SpeedLimitService.pickLiveRoad(listOf(way(northSouth(4.0, reversed = true), 6, 105), way(northSouth(1.0), 1, 40)), brooklyn)!!.kph)
    }

    private fun osmWay(east: Double, maxspeed: String, highway: String, about: LatLng = orlando): String {
        val lon = about.longitude + east / (111_320 * cos(Math.toRadians(about.latitude)))
        return """{"type":"way","tags":{"maxspeed":"$maxspeed","highway":"$highway"},"geometry":[{"lat":${about.latitude - 0.001},"lon":$lon},{"lat":${about.latitude + 0.001},"lon":$lon}]}"""
    }

    @Test fun aLiveLookupDoesNotPreferABiggerRoadOnTheOtherSideOfTheCar() = runBlocking {
        // A local street 1 m west of the fix, a motorway 6 m east of it: 7 m apart, two roads.
        var ways = "${osmWay(6.0, "65 mph", "motorway")},${osmWay(-1.0, "25 mph", "residential")}"
        val http = FakeHttp { 200 to """{"elements":[$ways]}""" }
        for (matched in listOf(true, false)) {
            val s = service(http)
            clock = t0
            s.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0), matchedToRoute = matched)?.join()
            assertEquals(40, s.speedLimitKph.value)
        }
        // On the same side, 5 m apart, they are one road drawn twice: the bigger road's tag.
        ways = "${osmWay(6.0, "65 mph", "motorway")},${osmWay(1.0, "25 mph", "residential")}"
        val same = service(http)
        same.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
        assertEquals(105, same.speedLimitKph.value)
        // A cross street through the fix is not the car's road either.
        ways = """${osmWay(-1.0, "25 mph", "residential")},{"type":"way","tags":{"maxspeed":"65 mph","highway":"motorway"},"geometry":[{"lat":${orlando.latitude + 0.00002},"lon":-81.3800},{"lat":${orlando.latitude + 0.00002},"lon":-81.3780}]}"""
        val crossing = service(http)
        crossing.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
        assertEquals(40, crossing.speedLimitKph.value)

        // A reply as long as the limit asked for was cut short: no answer, in either direction.
        ways = (1..SpeedLimitService.OVERPASS_LIVE_CAP).joinToString(",") { osmWay(1.0, "25 mph", "residential") }
        val full = service(http)
        full.setLimitForTesting(50)
        full.refreshIfNeeded(Fix(orlando, 5.0, 12.0, t0))?.join()
        assertEquals(50, full.speedLimitKph.value)
        ways = (1..SpeedLimitService.OVERPASS_LIVE_CAP).joinToString(",") { osmWay(1.0, "signals", "residential") }
        full.refreshIfNeeded(Fix(LatLng(orlando.latitude + 0.001, orlando.longitude), 5.0, 12.0, t0 + 11_000).also { clock = t0 + 11_000 })?.join()
        assertEquals(50, full.speedLimitKph.value)
        val asked = java.net.URLDecoder.decode(http.urls.last(), "UTF-8")
        assertTrue(asked, asked.contains("interpreter"))
    }

    @Test fun anUnpostedCityStreetIsNotAnsweredForByThePostedStreetBesideIt() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        fun feature(limit: String, east: Double) =
            """{"properties":{"postvz_sl":$limit},"geometry":{"type":"LineString","coordinates":[[${brooklyn.longitude + east * brooklynMetresEast},40.7001],[${brooklyn.longitude + east * brooklynMetresEast},40.7015]]}}"""
        val beside = LatLng(brooklyn.latitude, brooklyn.longitude + 15 * brooklynMetresEast)
        val route = listOf(LatLng(40.7002, -73.9500), LatLng(40.7014, -73.9500))

        // The route table. The car's street, 2 m away, has nothing posted; the street 15 m away is posted 25.
        for (unposted in listOf("null", "\"0\"")) {
            var overpass = """{"elements":[],"matchings":[]}"""
            val http = FakeHttp { url ->
                if (url.contains("cityofnewyork") && url.contains(".geojson")) 200 to """{"features":[${feature("\"25\"", 15.0)},${feature(unposted, 2.0)}]}"""
                else if (url.contains("cityofnewyork")) 200 to "[${cityRow("\"25\"", 15.0)},${cityRow(unposted, 2.0)}]"
                else 200 to overpass
            }
            val directory = folder.newFolder()
            fun tiles() = DiskCache(directory, kotlinx.serialization.builtins.ListSerializer(SpeedLimitService.CachedSegment.serializer()), 3_600_000, now = { clock })
            fun table() = SpeedLimitService(scope, http, folder.root, "", null, "anon", now = { clock }, monotonicNow = { clock }, segmentCache = tiles())
            clock = t0
            val s = table()
            s.prefetch(route, 20_000.0); settle()
            assertEquals(2, s.tableSizeForTesting) // both streets are in the table
            assertNull(unposted, s.localLimit(brooklyn)) // the nearer one is the car's, and has no limit
            assertNull(unposted, s.localLimit(brooklyn, SpeedLimitService.UNMATCHED_TABLE_METRES))
            assertEquals(40, s.localLimit(beside)) // on the posted street, its limit
            // Nor does a fix there confirm the neighbour's number, or put it up.
            s.confirmFromTable(Fix(brooklyn, 5.0, 8.0, t0))
            assertNull(s.speedLimitKph.value)
            // Written down and read back, the street is still there with nothing posted.
            val again = table()
            again.prefetch(route, 20_000.0); settle()
            assertEquals(1, http.urls.count { it.contains(".geojson") })
            assertEquals(2, again.tableSizeForTesting)
            assertNull(again.localLimit(brooklyn))
            assertEquals(40, again.localLimit(beside))

            // With the table saying nothing, the live lookup decides. OpenStreetMap answers, in
            // good order, with the neighbour's limit (15 m off): the city's answer stands.
            overpass = """{"elements":[${osmWay(15.0, "25 mph", "residential", brooklyn)}]}"""
            again.setLimitForTesting(50)
            val lookup = again.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))
            assertTrue(lookup != null)
            lookup?.join()
            assertNull(unposted, again.speedLimitKph.value)
            assertTrue(http.urls.last().contains("interpreter")) // OpenStreetMap was asked, and not believed about another road

            // The same with no table at all, matched to the route or not.
            for (matched in listOf(true, false)) {
                val live = service(http)
                live.setLimitForTesting(50)
                live.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0), matchedToRoute = matched)?.join()
                assertNull(live.speedLimitKph.value)
            }
            // A road the city leaves unposted because it is the state's (the FDR): OpenStreetMap's
            // way is the car's own road, 3 m from the fix, and its limit is shown.
            overpass = """{"elements":[${osmWay(15.0, "25 mph", "residential", brooklyn)},${osmWay(3.0, "40 mph", "trunk", brooklyn)}]}"""
            val fdr = service(http)
            fdr.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))?.join()
            assertEquals(64, fdr.speedLimitKph.value)
            // With OpenStreetMap out of reach, the city's word still takes the old number down.
            val alone = service(FakeHttp { url -> if (url.contains("cityofnewyork")) 200 to "[${cityRow("\"25\"", 15.0)},${cityRow(unposted, 2.0)}]" else 503 to "" })
            alone.setLimitForTesting(50)
            alone.refreshIfNeeded(Fix(brooklyn, 5.0, 8.0, t0))?.join()
            assertNull(alone.speedLimitKph.value)
        }

        // In the table the same holds: another source's line of the car's own road gives its limit,
        // the posted street beside it never does.
        val s = service()
        s.setTableForTesting(listOf(RoadSegment(northSouth(2.0), null, true), RoadSegment(northSouth(4.0), 64, false), RoadSegment(northSouth(15.0), 40, true)))
        assertEquals(64, s.localLimit(brooklyn))
        s.setTableForTesting(listOf(RoadSegment(northSouth(2.0), null, true), RoadSegment(eastWest(3.0), 64, false), RoadSegment(northSouth(15.0), 40, true)))
        assertNull(s.localLimit(brooklyn))
        // One street drawn as two pieces, one of them posted: that is its limit.
        s.setTableForTesting(listOf(RoadSegment(northSouth(2.0), null, true), RoadSegment(northSouth(4.0), 40, true)))
        assertEquals(40, s.localLimit(brooklyn))
    }

    @Test fun aWithdrawnLimitComesOffTheSignAtOnceAndTheSameSpotMayAskAgain() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        val match = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-81.3790,28.5411],[-81.3790,28.5431]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}"""
        val withdrawn = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-81.3790,28.5411],[-81.3790,28.5600]]},"legs":[{"annotation":{"maxspeed":[{"unknown":true}]}}]}]}"""
        val mapbox = java.util.concurrent.atomic.AtomicReference(match)
        val held = java.util.concurrent.atomic.AtomicBoolean(false)
        val waiting = java.util.concurrent.atomic.AtomicInteger()
        val live = java.util.concurrent.atomic.AtomicInteger()
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val http = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String = mapbox.get()
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                // A live lookup asks about a circle; the tiles ask about boxes, and wait.
                if (body.contains("around")) live.incrementAndGet()
                else if (held.get()) { waiting.incrementAndGet(); gate.await() }
                return """{"elements":[]}"""
            }
        }
        suspend fun until(what: () -> Boolean) = kotlinx.coroutines.withTimeout(10_000) { while (!what()) kotlinx.coroutines.delay(5) }
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val s = service(http, "pk.test", scope = scope)
        clock = t0
        s.prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790)), 40_000.0); settle()
        // The car stands on a road only Mapbox has a limit for, and the sign shows it.
        assertNull(s.refreshIfNeeded(Fix(orlando, 5.0, 0.0, t0)))
        assertEquals(56, s.speedLimitKph.value)
        assertEquals(0, live.get())

        // The next window: Mapbox says the limit is gone, while the tiles are still out.
        mapbox.set(withdrawn)
        held.set(true)
        s.prefetch(listOf(LatLng(28.5416, -81.3790), LatLng(28.5600, -81.3790)), 26_000.0)
        until { waiting.get() == 1 && s.tableSizeForTesting == 0 }
        // The sign goes with it, though the car has not moved a metre.
        until { s.speedLimitKph.value == null }
        // And the very next fix, from the same spot a second later, asks the live sources.
        clock = t0 + 1_000
        val lookup = s.refreshIfNeeded(Fix(orlando, 5.0, 0.0, clock))
        assertTrue(lookup != null)
        lookup?.join()
        assertEquals(1, live.get())
        assertNull(s.speedLimitKph.value)
        gate.complete(Unit)
        settle()
        assertNull(s.speedLimitKph.value)

        // Where the table still knows the road from another source, the sign changes to that.
        val other = service(http, "pk.test", scope = scope)
        mapbox.set(match)
        held.set(false)
        clock = t0
        other.prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5430, -81.3790)), 40_000.0); settle()
        assertNull(other.refreshIfNeeded(Fix(orlando, 5.0, 0.0, t0)))
        assertEquals(56, other.speedLimitKph.value)
        // The table as that window left it, with OpenStreetMap's line of the same road beside Mapbox's.
        other.setTableForTesting(SpeedLimitService.parseMapboxMatching(match) + RoadSegment(listOf(LatLng(28.5411, -81.3790), LatLng(28.5431, -81.3790)), 40, false))
        assertEquals(56, other.localLimit(orlando))
        mapbox.set(withdrawn)
        other.prefetch(listOf(LatLng(28.5416, -81.3790), LatLng(28.5600, -81.3790)), 26_000.0)
        until { other.speedLimitKph.value == 40 }
        settle()
    }

    @Test fun mapboxLimitsAreOnlyTakenFromAReplyThatSaysOk() = runBlocking {
        val limits = """"matchings":[{"geometry":{"coordinates":[[-118,34],[-118.001,34]]},"legs":[{"annotation":{"maxspeed":[{"speed":45,"unit":"mph"}]}}]}]}"""
        val notOk = listOf("""{"code":"NoMatch",$limits""", """{"code":"InvalidInput","message":"x",$limits""", """{$limits""", """{"code":7,$limits""", """{"code":null,$limits""")
        for (text in notOk) {
            val reply = SpeedLimitService.decodeMapboxMatching(text)
            assertTrue(text, reply.segments.isEmpty())
            assertFalse(text, reply.cacheable)
            assertFalse(text, reply.answeredNoLimits)
            assertTrue(text, SpeedLimitService.parseMapboxMatching(text).isEmpty())
            // Fetched fresh: nothing is published and nothing is written down.
            val empty = cache(ttlMs = 3_600_000)
            assertTrue(text, service(FakeHttp { 200 to text }, "pk.test", empty).mapboxSegments(road).isEmpty())
            assertNull(text, empty.value(SpeedLimitService.mapboxMatchingCacheKey(road), allowingStale = true))
            // Fetched as a refresh: the kept match stands, and is neither replaced nor erased.
            val kept = cache(ttlMs = 0, retentionMs = 3_600_000)
            kept.store(matchReply, SpeedLimitService.mapboxMatchingCacheKey(road))
            clock += 1000
            val match = service(FakeHttp { 200 to text }, "pk.test", kept).mapboxMatch(road)
            assertEquals(text, listOf(56), match.segments.map { it.kph })
            assertFalse(text, match.confirmedNoLimits)
            assertEquals(matchReply, kept.value(SpeedLimitService.mapboxMatchingCacheKey(road), allowingStale = true))
        }
        // One reading gives all three: the limits, whether it is kept, and whether it withdraws.
        val ok = SpeedLimitService.decodeMapboxMatching("""{"code":"Ok",$limits""")
        assertEquals(listOf(72), ok.segments.map { it.kph })
        assertTrue(ok.wellFormed && ok.cacheable && !ok.answeredNoLimits)
        val none = SpeedLimitService.decodeMapboxMatching(noLimitsReply)
        assertTrue(none.segments.isEmpty() && none.wellFormed && !none.cacheable && none.answeredNoLimits)
        // A mark written as text makes the reply one we do not understand: its good stretch is
        // used for this trip, and it neither withdraws nor is written down.
        val three = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-118,34],[-118.001,34],[-118.002,34]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"},{"unknown":"true"}]}}]}]}"""
        val mixed = SpeedLimitService.decodeMapboxMatching(three)
        assertEquals(listOf(56), mixed.segments.map { it.kph })
        assertTrue(!mixed.wellFormed && !mixed.cacheable && !mixed.answeredNoLimits)
        assertTrue(SpeedLimitService.decodeMapboxMatching(three.replace("\"true\"", "true")).cacheable)
    }

    @Test fun aMapboxWithdrawalElsewhereLeavesALiveSignAndAsksNothingMore() = runBlocking {
        val scope = CoroutineScope(kotlinx.coroutines.Job() + Dispatchers.Unconfined)
        // Mapbox's limit is on a road 2 km north of the car, not under it.
        val match = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-81.3790,28.5600],[-81.3790,28.5620]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}"""
        val withdrawn = """{"code":"Ok","matchings":[{"geometry":{"coordinates":[[-81.3790,28.5600],[-81.3790,28.5800]]},"legs":[{"annotation":{"maxspeed":[{"unknown":true}]}}]}]}"""
        val mapbox = java.util.concurrent.atomic.AtomicReference(match)
        val liveWay = """{"elements":[{"type":"way","tags":{"maxspeed":"25 mph","highway":"residential"},"geometry":[{"lat":28.5400,"lon":-81.3790},{"lat":28.5420,"lon":-81.3790}]}]}"""
        val liveAsks = java.util.concurrent.atomic.AtomicInteger()
        val http = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String = mapbox.get()
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String =
                if (body.contains("around")) { liveAsks.incrementAndGet(); liveWay } else """{"elements":[]}"""
        }
        suspend fun settle() = scope.coroutineContext[kotlinx.coroutines.Job]!!.children.toList().joinAll()
        val s = service(http, "pk.test", scope = scope)
        clock = t0
        s.prefetch(listOf(LatLng(28.5412, -81.3790), LatLng(28.5620, -81.3790)), 40_000.0); settle()
        assertNull(s.localLimit(orlando))
        s.refreshIfNeeded(Fix(orlando, 5.0, 0.0, t0))?.join()
        assertEquals(40, s.speedLimitKph.value)
        mapbox.set(withdrawn)
        s.prefetch(listOf(LatLng(28.5416, -81.3790), LatLng(28.5800, -81.3790)), 26_000.0); settle()
        // The sign came from the live lookup, not from Mapbox: it stays, and nothing more is asked.
        assertEquals(40, s.speedLimitKph.value)
        val asked = liveAsks.get()
        clock = t0 + 1_000
        s.refreshIfNeeded(Fix(orlando, 5.0, 0.0, clock))?.join()
        assertEquals(asked, liveAsks.get())
    }
}
