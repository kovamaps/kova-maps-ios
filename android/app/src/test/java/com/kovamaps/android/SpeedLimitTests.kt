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
    ) = SpeedLimitService(scope, http, folder.root, token, supabase, "anon", now = { clock }, matchingCache = matchingCache)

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
        val s = SpeedLimitService(CoroutineScope(Dispatchers.Unconfined), http, folder.root, "pk.test", "https://x.supabase.co", "anon", allowed = { false }, now = { clock })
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
        // Residential road under the car, motorway 20 m away.
        assertEquals(40, SpeedLimitService.pickLiveRoad(listOf(LiveRoad(1.0, 1, 40), LiveRoad(20.0, 6, 105)))?.kph)
        // At a junction both are under the car: the bigger road.
        assertEquals(105, SpeedLimitService.pickLiveRoad(listOf(LiveRoad(1.0, 1, 40), LiveRoad(3.0, 6, 105)))?.kph)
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
            """{"matchings":[{"geometry":{"coordinates":[[-118.0,34.0],[-118.001,34.0],[-118.002,34.0],[-118.003,34.0]]},
               "legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"},{"unknown":true},{"speed":50,"unit":"km/h"}]}}]}]}""",
        )
        assertEquals(listOf(56, 50), segments.map { it.kph })
        assertEquals(-118.0, segments.first().coordinates.first().longitude, 0.0)
        assertEquals(listOf(1, 1), segments.map { it.tier })
    }

    @Test fun misalignedAnnotationsAreDropped() {
        assertTrue(
            SpeedLimitService.parseMapboxMatching(
                """{"matchings":[{"geometry":{"coordinates":[[-118.0,34.0],[-118.001,34.0],[-118.002,34.0]]},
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
    private val matchReply = """{"matchings":[{"geometry":{"coordinates":[[-118,34],[-118.001,34]]},"legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}"""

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
        http.handler = { 200 to """{"matchings":[]}""" }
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
        assertEquals(4, http.urls.count { it.contains("interpreter") } - before) // two servers, both trips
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
        http.handler = { 200 to """{"matchings":[]}""" }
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
        assertEquals(2, overpass()) // both servers, once
        clock = t0 + 61_000; s.prefetch(route, 19_900.0); settle()
        assertEquals(4, overpass())
        clock = t0 + 122_000; s.prefetch(route, 19_800.0); settle() // a minute later again: too soon now
        assertEquals(4, overpass())
        clock = t0 + 61_000 + 301_000; s.prefetch(route, 19_700.0); settle()
        assertEquals(6, overpass())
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
        for (reply in listOf("""{"matchings":[{}]}""", """{"code":"Ok"}""", "nope")) {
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
        assertTrue(SpeedLimitService.mapboxAnsweredNoLimits("""{"code":"Ok","matchings":[]}"""))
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
        cache.remove("key", onlyIfStoredAt = read.storedAt)
        assertEquals("new", cache.value("key"))
        cache.remove("key", onlyIfStoredAt = cache.cached("key")!!.storedAt)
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
}
