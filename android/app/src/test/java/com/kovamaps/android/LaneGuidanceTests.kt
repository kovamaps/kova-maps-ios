package com.kovamaps.android

import kotlinx.coroutines.asCoroutineDispatcher
import com.kovamaps.android.data.cache.DiskCache
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.lanes.LaneGuidanceService
import com.kovamaps.android.data.lanes.LaneGuidanceService.Indication
import com.kovamaps.android.data.lanes.LaneGuidanceService.OsmWay
import com.kovamaps.android.data.lanes.LaneTiles
import com.kovamaps.android.data.net.Overpass
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Lane guidance is the one piece of navigation UI that can actively send someone into the wrong
 * lane, so the places it can go wrong are pinned down here. Ports of the iOS tests.
 */
class LaneGuidanceTests {
    @get:Rule val folder = TemporaryFolder()
    private val junction = LatLng(28.4400, -81.3080)

    // MARK: OSM's turn:lanes syntax

    @Test fun splitsLanesAndMarksTheOnesServingTheTurn() {
        val lanes = LaneGuidanceService.parse("left|through|through;right", "TURN_RIGHT")
        assertEquals(listOf(false, false, true), lanes.map { it.isRecommended })
        assertEquals(listOf(Indication.THROUGH, Indication.RIGHT), lanes[2].indications)
    }

    @Test fun straightAheadUsesThroughLanesAndAnUnmarkedLaneReadsAsThrough() {
        assertEquals(listOf(false, true, true), LaneGuidanceService.parse("left|through|through;right", null).map { it.isRecommended })
        assertEquals(listOf(false, true, true), LaneGuidanceService.parse("left||", null).map { it.isRecommended })
    }

    @Test fun aPlainLeftLaneAlsoServesASharpLeft() {
        assertEquals(listOf(true, false), LaneGuidanceService.parse("left|through", "TURN_SHARP_LEFT").map { it.isRecommended })
    }

    @Test fun dropsLanesWhenNothingServesTheTurnOrTheCountIsImplausible() {
        assertTrue(LaneGuidanceService.parse("through|through", "TURN_LEFT").isEmpty())
        assertTrue(LaneGuidanceService.parse(List(14) { "through" }.joinToString("|"), null).isEmpty())
    }

    // MARK: Picking the road at the junction

    private fun way(tags: Map<String, String>, from: LatLng, to: LatLng) = OsmWay(tags, listOf(from, to))

    @Test fun ignoresTheCrossStreetAtAJunction() {
        val j = LatLng(40.7000, -73.9500)
        val approach = way(mapOf("turn:lanes" to "left|through", "oneway" to "yes"), LatLng(40.6980, -73.9500), j)
        val cross = way(mapOf("turn:lanes" to "right|right", "oneway" to "yes"), LatLng(40.7000, -73.9520), j)
        assertEquals("left|through", LaneGuidanceService.approachLanes(listOf(cross, approach), j, 0.0))
    }

    @Test fun readsTheLanesForTheDirectionOfTravelAndSkipsATwoWayWithNoHeading() {
        val j = LatLng(40.7000, -73.9500)
        val street = way(
            mapOf("turn:lanes:forward" to "through|right", "turn:lanes:backward" to "left|through"),
            LatLng(40.6980, -73.9500), LatLng(40.7020, -73.9500),
        )
        // The junction is mid-way, so the way's ends are too far to be this junction's approach
        // unless it ends here; use ways that end at the junction for each direction.
        val northbound = way(street.tags, LatLng(40.6980, -73.9500), j)
        val southboundWay = way(street.tags, j, LatLng(40.7020, -73.9500))
        assertEquals("through|right", LaneGuidanceService.approachLanes(listOf(northbound), j, 0.0))
        assertEquals("left|through", LaneGuidanceService.approachLanes(listOf(southboundWay), j, 180.0))
        assertNull(LaneGuidanceService.approachLanes(listOf(northbound), j, null))
    }

    @Test fun aFrontageRoadThatOnlyPassesNearbyDoesNotLendItsLanes() {
        val j = LatLng(40.7000, -73.9500)
        val frontage = way(mapOf("turn:lanes" to "left|through", "oneway" to "yes"), LatLng(40.6980, -73.9502), LatLng(40.7000, -73.9502))
        assertNull(LaneGuidanceService.approachLanes(listOf(frontage), j, 0.0))
    }

    // MARK: Mapbox's intersections

    private fun response(vararg intersections: String) =
        """{"code":"Ok","matchings":[{"legs":[{"steps":[{"intersections":[${intersections.joinToString(",")}]}]}]}]}"""

    @Test fun targetWithoutLanesDoesNotBorrowNeighbour() {
        // The junction itself has no lanes; one ~22 m north does.
        assertNull(
            LaneGuidanceService.mapboxRaw(
                response(
                    """{"location":[-81.3080,28.4400]}""",
                    """{"location":[-81.3080,28.4402],"lanes":[{"valid":true,"indications":["left"]},{"valid":false,"indications":["straight"]}]}""",
                ),
                junction,
            ),
        )
    }

    @Test fun separateJunctionBeforeDoesNotLendLanes() {
        // Junction A ~22 m before B (the turn), lit for going straight at A; B has none.
        assertNull(
            LaneGuidanceService.mapboxRaw(
                response(
                    """{"location":[-81.3080,28.4398],"lanes":[{"valid":true,"indications":["straight"]},{"valid":true,"indications":["straight","right"]}]}""",
                    """{"location":[-81.3080,28.4400]}""",
                ),
                junction,
            ),
        )
    }

    @Test fun entryNodeOfDividedJunctionLendsLanes() {
        // The entry node ~11 m before the junction node: one divided junction.
        assertEquals(
            "mapbox:straight|right*",
            LaneGuidanceService.mapboxRaw(
                response(
                    """{"location":[-81.3080,28.4399],"lanes":[{"valid":false,"indications":["straight"]},{"valid":true,"indications":["right"]}]}""",
                    """{"location":[-81.3080,28.4400]}""",
                ),
                junction,
            ),
        )
    }

    @Test fun inconclusiveRepliesAreNotAnswers() {
        // No lane lit: not "no lanes here", so it must not be cached as an answer.
        assertThrows(LaneGuidanceService.NoAnswerException::class.java) {
            LaneGuidanceService.mapboxRaw(response("""{"location":[-81.3080,28.4400],"lanes":[{"valid":false,"indications":["left"]},{"valid":false,"indications":["straight"]}]}"""), junction)
        }
        // Nothing at the junction; the nearest intersection is ~33 m away with lanes.
        assertThrows(LaneGuidanceService.NoAnswerException::class.java) {
            LaneGuidanceService.mapboxRaw(response("""{"location":[-81.3080,28.4403],"lanes":[{"valid":true,"indications":["left"]},{"valid":false,"indications":["straight"]}]}"""), junction)
        }
        assertThrows(LaneGuidanceService.NoAnswerException::class.java) { LaneGuidanceService.mapboxRaw("""{"code":"NoMatch"}""", junction) }
        assertThrows(LaneGuidanceService.NoAnswerException::class.java) { LaneGuidanceService.mapboxRaw("nope", junction) }
    }

    @Test fun activeLanesPreferredOverValid() {
        val raw = LaneGuidanceService.mapboxRaw(
            response("""{"location":[-81.3080,28.4400],"lanes":[{"valid":true,"active":false,"indications":["straight"]},{"valid":true,"active":true,"indications":["straight","right"]}]}"""),
            junction,
        )!!
        val lanes = LaneGuidanceService.parseMapbox(raw)
        assertEquals(listOf(false, true), lanes.map { it.isRecommended })
        assertEquals(listOf(Indication.THROUGH, Indication.RIGHT), lanes[1].indications)
    }

    // MARK: The trace around the junction

    /** Points from [start] on [bearing], [step] metres apart (roughly). */
    private fun line(start: LatLng, count: Int, bearing: Double, step: Double = 20.0) = (0 until count).map { i ->
        val d = i * step / 111_000
        LatLng(start.latitude + d * cos(Math.toRadians(bearing)), start.longitude + d * sin(Math.toRadians(bearing)) / cos(Math.toRadians(start.latitude)))
    }

    private val approach get() = line(LatLng(28.4370, -81.3080), 17, 0.0)

    @Test fun pivotPicksTheRightPass() {
        // North straight through the junction, round a block, and back through it heading west.
        val northbound = line(LatLng(28.4385, -81.3080), 18, 0.0)
        val east = line(northbound[17], 10, 90.0)
        val southbound = line(east[9], 9, 180.0)
        val west = line(southbound[8], 25, 270.0)
        val route = northbound + east + southbound + west
        val westIndex = (37 until route.size).minByOrNull { Geo.distance(route[it], junction) }!!
        val trace = LaneGuidanceService.junctionTrace(route, westIndex, junction)
        assertNotNull(trace)
        assertEquals(270.0, trace!!.inBearing, 20.0)
    }

    @Test fun forkArmsGetDifferentExitBearingsAndStoreKeys() {
        fun arm(bearing: Double) = LaneGuidanceService.junctionTrace(approach + line(junction, 16, bearing).drop(1), 16, junction)!!
        fun bucket(b: Double) = (b / 10).roundToInt() * 10 % 360
        assertNotEquals(bucket(arm(354.0).outBearing), bucket(arm(6.0).outBearing))
        // Arms leaving at -3 and +3 degrees round to the same bearing buckets; the arm point separates them.
        assertNotEquals(
            LaneGuidanceService.storeKey(junction, 0.0, null, arm(357.0)),
            LaneGuidanceService.storeKey(junction, 0.0, null, arm(3.0)),
        )
    }

    @Test fun invalidPivotGivesNoTrace() {
        // Index 2 is ~300 m from the junction: navigation and the geometry disagree.
        assertNull(LaneGuidanceService.junctionTrace(line(LatLng(28.4370, -81.3080), 40, 0.0), 2, junction))
    }

    @Test fun unlabelledExitKeepsItsLanes() {
        // A gentle exit comes with no turn name; the route bends ~20 degrees right there.
        val trace = LaneGuidanceService.junctionTrace(approach + line(junction, 16, 20.0).drop(1), 16, junction)
        val wanted = LaneGuidanceService.effectiveManeuver(null, trace)
        assertEquals("SLIGHT_RIGHT", wanted)
        // Google's own names for these steps are replaced by the bend too.
        assertEquals("SLIGHT_RIGHT", LaneGuidanceService.effectiveManeuver("RAMP_RIGHT", trace))
        assertEquals("TURN_LEFT", LaneGuidanceService.effectiveManeuver("TURN_LEFT", trace))
        val lanes = LaneGuidanceService.parse(LaneGuidanceService.MAPBOX_PREFIX + "straight|straight|slight right*", wanted)
        assertEquals(listOf(false, false, true), lanes.map { it.isRecommended })
    }

    @Test fun sparseSCurveRampKeepsItsFirstSide() {
        // The ramp leaves right for 40 m, then bends back left; its next vertex is 250 m on.
        val firstLeg = line(junction, 2, 30.0, 40.0)
        val afterBend = line(firstLeg[1], 2, 320.0, 250.0)
        val trace = LaneGuidanceService.junctionTrace(approach + listOf(firstLeg[1], afterBend[1]), 16, junction)
        assertEquals("SLIGHT_RIGHT", LaneGuidanceService.effectiveManeuver(null, trace))
    }

    @Test fun denseUTurnDoesNotReenterTheJunction() {
        // North through the junction, U-turn ~100 m on, back south 15 m to the side; a point every 5 m.
        val north = line(LatLng(junction.latitude - 0.0018, junction.longitude), 61, 0.0, 5.0)
        val across = line(north.last(), 4, 90.0, 5.0)
        val south = line(across.last(), 60, 180.0, 5.0)
        val route = north + across + south
        val pivot = route.indices.minByOrNull { abs(route[it].latitude - junction.latitude) + abs(route[it].longitude - junction.longitude) }!!
        val trace = LaneGuidanceService.junctionTrace(route, pivot, junction)
        assertNotNull(trace)
        assertFalse(trace!!.path.any { it.longitude > junction.longitude + 0.00005 && it.latitude < junction.latitude + 0.0002 })
    }

    // MARK: Which lanes stay lit

    private val mb = LaneGuidanceService.MAPBOX_PREFIX

    @Test fun onlyLanesForThisTurnStayLit() {
        // Lanes borrowed from a node before the junction, lit for going straight.
        assertTrue(LaneGuidanceService.parse(mb + "left|straight*|straight*", "TURN_LEFT").isEmpty())
        assertFalse(LaneGuidanceService.parse(mb + "left|straight*|straight*", "STRAIGHT").isEmpty())
        // Straight lit next to left, for a left turn: the straight lane is not lit here.
        assertEquals(listOf(true, false, false), LaneGuidanceService.parse(mb + "left*|straight*|right", "TURN_LEFT").map { it.isRecommended })
        // A strip lit for the other side is dropped.
        assertTrue(LaneGuidanceService.parse(mb + "left|straight|right*", "TURN_LEFT").isEmpty())
        assertFalse(LaneGuidanceService.parse(mb + "left|straight|right*", "TURN_RIGHT").isEmpty())
        assertFalse(LaneGuidanceService.parse(mb + "straight|straight|slight right*", "RAMP_RIGHT").isEmpty())
    }

    @Test fun keepWithNoSideLightsOnlyLanesThatCarryOn() {
        // No side to go by: a lit slight-left lane might be the other arm.
        assertTrue(LaneGuidanceService.parse(mb + "slight left*|straight|slight right", "KEEP").isEmpty())
        assertFalse(LaneGuidanceService.parse(mb + "straight*|straight*|slight right", "KEEP").isEmpty())
    }

    @Test fun osmIsNotUsedForDerivedTurns() {
        // OSM's lit lanes would rest on the guessed side alone; those steps take Mapbox only.
        assertTrue(LaneGuidanceService.parse("through|through|slight_right", "KEEP").isEmpty())
        assertTrue(LaneGuidanceService.parse("through|through|slight_right", "SLIGHT_RIGHT").isEmpty())
        assertTrue(LaneGuidanceService.parse("through|through|merge_to_left", "SLIGHT_LEFT").isEmpty())
        assertFalse(LaneGuidanceService.parse("left|through|through", "TURN_LEFT").isEmpty())
        assertFalse(LaneGuidanceService.osmCanPaint("KEEP"))
        assertFalse(LaneGuidanceService.osmCanPaint("SLIGHT_RIGHT"))
        assertTrue(LaneGuidanceService.osmCanPaint("TURN_LEFT"))
    }

    // MARK: Fingerprint and request

    @Test fun fingerprintFollowsGeometryNearTheJunctionOnly() {
        val a = line(junction, 21, 0.0)
        val moved = a.toMutableList().also { it[7] = LatLng(it[7].latitude, it[7].longitude + 0.00005) }
        assertNotEquals(LaneGuidanceService.fingerprint(a, 5), LaneGuidanceService.fingerprint(moved, 5))
        assertNotEquals(LaneGuidanceService.fingerprint(a, 5), LaneGuidanceService.fingerprint(a, 6))
        val long = line(junction, 400, 0.0, 10.0).toMutableList() // 4 km
        val before = LaneGuidanceService.fingerprint(long, 50)
        long[350] = LatLng(long[350].latitude, long[350].longitude + 0.001) // 3 km on
        assertEquals(before, LaneGuidanceService.fingerprint(long, 50))
        assertEquals(LaneGuidanceService.fingerprint(emptyList(), null), LaneGuidanceService.fingerprint(emptyList(), null))
    }

    @Test fun urlNeedsATokenAndHasEndpointOnlyWaypoints() {
        val path = line(junction, 5, 0.0)
        assertTrue(LaneGuidanceService.mapboxUrl(path, "pk.test")!!.contains("waypoints=0;4"))
        assertNull(LaneGuidanceService.mapboxUrl(path, ""))
        assertNull(LaneGuidanceService.mapboxUrl(path.take(1), "pk.test"))
    }

    @Test fun arrowsGoUpEarlierAtHighwaySpeed() {
        assertTrue(LaneGuidanceService.isVisible(350.0, 10.0))
        assertFalse(LaneGuidanceService.isVisible(600.0, 10.0))
        assertTrue(LaneGuidanceService.isVisible(600.0, 25.0))
        assertFalse(LaneGuidanceService.isVisible(null))
    }

    // MARK: The service, with the network answered locally

    private class FakeHttp(var handler: (String) -> Pair<Int, String>) : HttpFetcher {
        val urls = ArrayList<String>()
        /** The limit and headers each POST (an Overpass question) was sent with. */
        val postTimeouts = ArrayList<Long>()
        val postHeaders = ArrayList<Map<String, String>>()
        private fun answer(url: String): String {
            urls += url
            val (status, body) = handler(url)
            if (status !in 200..299) throw HttpException(status, body)
            return body
        }
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = answer(url)
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
            postTimeouts += timeoutMs
            postHeaders += headers
            return answer(url)
        }
    }

    private var uptime = 100_000L
    private val leftTurn get() = approach + line(junction, 16, 270.0).drop(1)
    private val lanesReply get() = response("""{"location":[-81.3080,28.4400],"lanes":[{"valid":true,"indications":["left"]},{"valid":false,"indications":["straight"]}]}""")

    private fun service(http: HttpFetcher, cache: DiskCache<LaneGuidanceService.CachedLanes>? = null) =
        LaneGuidanceService(CoroutineScope(Dispatchers.Unconfined), http, folder.root, "pk.test", uptime = { uptime }, cache = cache)

    private fun service(http: HttpFetcher, tiles: LaneTiles) =
        LaneGuidanceService(CoroutineScope(Dispatchers.Unconfined), http, folder.root, "pk.test", uptime = { uptime }, tiles = tiles)

    // MARK: The OpenStreetMap lookup: three servers, eight seconds, our own tiles first

    @Test fun aLaneLookupAsksThreeServersInTurnAndSaysWhoIsAsking() = runBlocking {
        val http = FakeHttp { 503 to "" }
        service(http).approach("trip-1", 900.0)
        val overpass = http.urls.drop(1)
        assertEquals(Overpass.ENDPOINTS.take(3), overpass)
        assertEquals(3, LaneGuidanceService.OVERPASS_SERVERS)
        assertTrue(http.postHeaders.all { it["User-Agent"] == Overpass.USER_AGENT })
        // Never longer than four seconds for one server.
        assertEquals(listOf(4_000L, 4_000L, 4_000L), http.postTimeouts)
    }

    @Test fun aLaneLookupGivesUpAfterEightSecondsInAll() = runBlocking {
        // Each server takes five seconds to fail: the second gets what is left, the third is not asked.
        val http = FakeHttp { url -> if (!url.contains("mapbox")) uptime += 5_000; 503 to "" }
        service(http).approach("trip-1", 900.0)
        assertEquals(Overpass.ENDPOINTS.take(2), http.urls.drop(1))
        assertEquals(listOf(4_000L, 3_000L), http.postTimeouts)
        assertEquals(8_000L, LaneGuidanceService.OVERPASS_BUDGET_MS)
    }

    @Test fun aSlowFirstServerStillLeavesTheSecondItsAnswer() = runBlocking {
        val osm = """{"elements":[{"type":"way","tags":{"turn:lanes":"left|through","oneway":"yes"},"geometry":[{"lat":28.4380,"lon":-81.3080},{"lat":28.4400,"lon":-81.3080}]}]}"""
        val http = FakeHttp { url ->
            when {
                url.contains("mapbox") -> 200 to response("""{"location":[-81.3080,28.4400]}""")
                url == Overpass.ENDPOINTS[0] -> { uptime += 4_000; 504 to "" }
                else -> 200 to osm
            }
        }
        val s = service(http)
        s.approach("trip-1", 900.0)
        assertEquals(listOf(true, false), s.lanes("trip-1", 3)!!.map { it.isRecommended })
        assertEquals(Overpass.ENDPOINTS.take(2), http.urls.drop(1))
    }

    private val tileManifest: String
        get() {
            val (x, y) = LaneTiles.tile(junction)!!
            return """{"format":2,"generation":"g20261125T042530Z-7c6906","fresh_until":"2099-01-01T00:00:00Z",
                "covered":{"$y":[[${x - 2},${x + 2}]]},"populated":{"$y":[[$x,$x]]},"retired":[]}"""
        }

    /** One way up to the junction from 220 m south, as the tile writes it: ten-millionths of a degree, each point a step from the last. */
    private fun tileFile(lanes: String): String {
        val (x, y) = LaneTiles.tile(junction)!!
        return """{"x":$x,"y":$y,"w":[{"t":{"turn:lanes":"$lanes","oneway":"yes","highway":"primary"},"g":[-813080000,284380000,0,20000]}]}"""
    }

    @Test fun aLaneTileAnswersBeforeAnyOverpassServerIsAsked() = runBlocking {
        val http = FakeHttp { url ->
            when {
                url.contains("mapbox") -> 200 to response("""{"location":[-81.3080,28.4400]}""")
                url.endsWith("/lanes/v1/manifest.json") -> 200 to tileManifest
                url.contains("/lanes/v1/g20261125T042530Z-7c6906/14/") -> 200 to tileFile("left|through")
                else -> error("Overpass must not be asked: $url")
            }
        }
        val tiles = LaneTiles(http, now = { 1_000_000L })
        val s = service(http, tiles)
        s.approach("trip-1", 900.0)
        assertEquals(listOf(true, false), s.lanes("trip-1", 3)!!.map { it.isRecommended })
        assertEquals(3, http.urls.size) // Mapbox, the manifest, the tile
        assertTrue(http.postTimeouts.isEmpty())
        // A tile's answer belongs to its generation: it is not written into the junction cache,
        // so the next trip asks again (and reads the tile from memory).
        val again = service(http, tiles)
        again.approach("trip-2", 900.0)
        assertEquals(listOf(true, false), again.lanes("trip-2", 3)!!.map { it.isRecommended })
        assertEquals(4, http.urls.size)
        assertTrue(http.urls.last().contains("mapbox"))
    }

    @Test fun aTileWithNothingForThisTurnLeavesOverpassItsTurn() = runBlocking {
        val osm = """{"elements":[{"type":"way","tags":{"turn:lanes":"left|through","oneway":"yes"},"geometry":[{"lat":28.4380,"lon":-81.3080},{"lat":28.4400,"lon":-81.3080}]}]}"""
        val http = FakeHttp { url ->
            when {
                url.contains("mapbox") -> 200 to response("""{"location":[-81.3080,28.4400]}""")
                url.endsWith("/lanes/v1/manifest.json") -> 200 to tileManifest
                // Paint that serves no left turn: not an answer for this one.
                url.contains("/lanes/v1/") -> 200 to tileFile("through|right")
                else -> 200 to osm
            }
        }
        val s = service(http, LaneTiles(http, now = { 1_000_000L }))
        s.approach("trip-1", 900.0)
        assertEquals(listOf(true, false), s.lanes("trip-1", 3)!!.map { it.isRecommended })
        assertEquals(Overpass.ENDPOINTS[0], http.urls.last())
    }

    private suspend fun LaneGuidanceService.approach(trip: String, distance: Double, route: List<LatLng> = leftTurn, maneuver: String? = "TURN_LEFT") =
        refreshIfNeeded(trip, 3, maneuver, junction, 0.0, distance, route, 16)

    @Test fun lanesLoadOnceForAJunctionAndComeFromDiskOnTheNextDrive() = runBlocking {
        val http = FakeHttp { 200 to lanesReply }
        val first = service(http)
        first.approach("trip-1", 2_000.0)
        assertTrue(http.urls.isEmpty()) // too far out to ask yet
        first.approach("trip-1", 900.0)
        first.approach("trip-1", 880.0)
        assertEquals(1, http.urls.size)
        assertEquals(listOf(true, false), first.lanes("trip-1", 3)!!.map { it.isRecommended })
        assertNull(first.lanes("trip-1", 4)) // not the next junction's
        assertNull(first.lanes("trip-2", 3))
        // A second drive answers from disk with no request.
        val second = service(http)
        second.approach("trip-2", 900.0)
        assertEquals(1, http.urls.size)
        assertEquals(2, second.lanes("trip-2", 3)!!.size)
        // Leaving the range takes the arrows down.
        second.approach("trip-2", 5_000.0)
        assertTrue(second.lanes.value.isEmpty())
    }

    @Test fun aFailureIsNotCachedAndIsRetriedAfterItsWait() = runBlocking {
        val http = FakeHttp { 503 to "" }
        val s = service(http)
        s.approach("trip-1", 900.0)
        assertTrue(s.lanes.value.isEmpty())
        val asked = http.urls.size // Mapbox, then three OpenStreetMap servers for a named turn
        assertEquals(1 + LaneGuidanceService.OVERPASS_SERVERS, asked)
        uptime += 10_000
        s.approach("trip-1", 800.0) // inside the 30 s wait
        assertEquals(asked, http.urls.size)
        http.handler = { 200 to lanesReply }
        uptime += 25_000
        s.approach("trip-1", 500.0)
        assertEquals(asked + 1, http.urls.size)
        assertEquals(2, s.lanes("trip-1", 3)!!.size)
    }

    @Test fun aJunctionWithNoLanesIsRememberedAsSuch() = runBlocking {
        val http = FakeHttp { url -> if (url.contains("mapbox")) 200 to response("""{"location":[-81.3080,28.4400]}""") else 200 to """{"elements":[]}""" }
        service(http).approach("trip-1", 900.0)
        val asked = http.urls.size
        val again = service(http)
        again.approach("trip-2", 900.0)
        assertEquals(asked, http.urls.size)
        assertTrue(again.lanes.value.isEmpty())
    }

    @Test fun osmIsNeverAskedForATurnWorkedOutFromTheGeometry() = runBlocking {
        val http = FakeHttp { 503 to "" }
        val exit = approach + line(junction, 16, 20.0).drop(1)
        service(http).approach("trip-1", 900.0, exit, "RAMP_RIGHT")
        assertEquals(1, http.urls.size)
        assertTrue(http.urls[0].contains("mapbox"))
    }

    @Test fun newGeometryForTheSameStepDropsTheOldArrows() = runBlocking {
        val http = FakeHttp { 200 to lanesReply }
        val s = service(http)
        s.approach("trip-1", 900.0)
        assertEquals(2, s.lanes.value.size)
        // The same step now turns right instead: the left-turn strip must not stay up.
        http.handler = { 503 to "" }
        uptime += 10_000
        s.approach("trip-1", 900.0, approach + line(junction, 16, 90.0).drop(1), "TURN_RIGHT")
        assertTrue(s.lanes.value.isEmpty())
        assertNull(s.lanes("trip-1", 3))
    }

    @Test fun noTraceMeansNoLanesFromAnySource() = runBlocking {
        val http = FakeHttp { 200 to lanesReply }
        val s = service(http)
        // Navigation's index is nowhere near the junction.
        s.refreshIfNeeded("trip-1", 3, "TURN_LEFT", junction, 0.0, 900.0, leftTurn, 2)
        assertTrue(http.urls.isEmpty())
        assertTrue(s.lanes.value.isEmpty())
    }

    // MARK: Review round 1

    @Test fun googlesSideForARampOrForkIsKeptEvenWhenTheRoadBendsTheOtherWay() {
        // An exit lane dropping off a road that curves left: the first 60 m bend left.
        val trace = LaneGuidanceService.junctionTrace(approach + line(junction, 16, 352.0).drop(1), 16, junction)
        assertEquals("SLIGHT_RIGHT", LaneGuidanceService.effectiveManeuver("RAMP_RIGHT", trace))
        assertEquals("SLIGHT_LEFT", LaneGuidanceService.effectiveManeuver("FORK_LEFT", trace))
        // No side named: the geometry decides, as before.
        assertEquals("SLIGHT_LEFT", LaneGuidanceService.effectiveManeuver("MERGE", trace))
        val lanes = LaneGuidanceService.parse(mb + "straight|straight|slight right*", LaneGuidanceService.effectiveManeuver("RAMP_RIGHT", trace))
        assertEquals(listOf(false, false, true), lanes.map { it.isRecommended })
    }

    @Test fun aLitLaneNamesTheMarkingsThatServeTheTurn() {
        val lanes = LaneGuidanceService.parse(mb + "left|straight;right*|right*", "TURN_RIGHT")
        assertEquals(listOf(Indication.RIGHT), lanes[1].serving)
        assertTrue(lanes[0].serving.isEmpty())
        // The phone and the car draw the serving arrow bright and the other dim.
        assertEquals(listOf(Indication.THROUGH to false, Indication.RIGHT to true), com.kovamaps.android.ui.navigation.laneArrows(lanes[1]))
        // With three markings and room for two, the one that serves is never the one dropped.
        val crowded = LaneGuidanceService.parse(mb + "left;straight;right*|left", "TURN_RIGHT")
        assertTrue(com.kovamaps.android.ui.navigation.laneArrows(crowded[0]).any { it.first == Indication.RIGHT && it.second })
        assertEquals(listOf(Indication.RIGHT), LaneGuidanceService.parse("left|through;right", "TURN_RIGHT")[1].serving)
    }

    @Test fun theSpokenDescriptionSaysWhichLanes() {
        fun describe(vararg lit: Boolean) = com.kovamaps.android.ui.navigation.laneDescription(lit.mapIndexed { i, on -> LaneGuidanceService.Lane(i, listOf(Indication.THROUGH), on) })
        assertEquals("Use the right lane of 3", describe(false, false, true))
        assertEquals("Use the left lane of 2", describe(true, false))
        assertEquals("Use the 2 left lanes of 4", describe(true, true, false, false))
        assertEquals("Use lane 2 of 3, counted from the left", describe(false, true, false))
        assertEquals("Use lanes 1 and 3 of 4, counted from the left", describe(true, false, true, false))
        assertEquals("Use any of the 2 lanes", describe(true, true))
    }

    @Test fun anExpiredEntryGoesUpAtOnceAndAFailedRefreshKeepsIt() = runBlocking {
        var clock = 1_000_000_000L
        val cache = DiskCache(folder.newFolder(), LaneGuidanceService.CachedLanes.serializer(), 1_000, 3_600_000, now = { clock })
        val http = FakeHttp { 200 to lanesReply }
        service(http, cache).approach("trip-1", 900.0)
        clock += 5_000 // past fresh, inside kept
        http.handler = { 503 to "" }
        uptime += 60_000
        val s = service(http, cache)
        s.approach("trip-2", 900.0)
        assertEquals(2, s.lanes("trip-2", 3)!!.size) // the kept strip is up although the refresh failed
        // A different arm with the same key never reuses it.
        val other = service(FakeHttp { 503 to "" }, cache)
        other.approach("trip-3", 900.0, approach + line(junction, 16, 262.0).drop(1))
        assertTrue(other.lanes.value.isEmpty())
    }

    @Test fun leavingTheApproachHidesTheStripButAnAnswerAlreadyAskedForIsKept() = runBlocking {
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        var requests = 0
        val http = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String { requests++; gate.await(); return lanesReply }
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String { gate.await(); return "{}" }
        }
        val s = service(http)
        val asking = kotlinx.coroutines.GlobalScope.launch(Dispatchers.Unconfined) { s.approach("trip-1", 900.0) }
        s.approach("trip-1", 5_000.0) // left the range while the request was out
        assertTrue(s.lanes.value.isEmpty())
        gate.complete(Unit)
        asking.join()
        // Paid for, so kept: back on the approach it is there with no second request.
        s.approach("trip-1", 600.0)
        assertEquals(2, s.lanes("trip-1", 3)!!.size)
        assertEquals(1, requests)
        // And it was written down for the next drive.
        val next = service(http)
        next.approach("trip-2", 600.0)
        assertEquals(1, requests)
    }

    // MARK: Review round 2

    @Test fun onANarrowScreenTheArrowThatServesTheTurnIsTheOneDrawn() {
        // Twelve lanes on a 300 dp banner: 24 dp a lane, room for one arrow each.
        val layout = com.kovamaps.android.ui.navigation.laneLayout(300f, 12)
        assertEquals(1, layout.arrowsPerLane)
        assertTrue(layout.iconDp >= 10f && layout.iconDp <= layout.cellDp)
        val lane = LaneGuidanceService.parse(mb + "left|straight;right*", "TURN_RIGHT")[1]
        assertEquals(listOf(Indication.RIGHT to true), com.kovamaps.android.ui.navigation.laneArrows(lane, layout.arrowsPerLane))
        // Three lanes on the same banner: two arrows each, at full size.
        val wide = com.kovamaps.android.ui.navigation.laneLayout(300f, 3)
        assertEquals(2, wide.arrowsPerLane)
        assertEquals(26f, wide.iconDp, 0f)
        // A marking painted twice takes one place, not both.
        val doubled = LaneGuidanceService.Lane(0, listOf(Indication.THROUGH, Indication.THROUGH, Indication.RIGHT), true, listOf(Indication.RIGHT))
        assertEquals(listOf(Indication.THROUGH to false, Indication.RIGHT to true), com.kovamaps.android.ui.navigation.laneArrows(doubled))
    }

    @Test fun anOverpassReplyCutShortIsNotKeptAsNoLanesHere() = runBlocking {
        // Mapbox fails; OpenStreetMap answers 200 with a remark in words the old check did not know.
        val http = FakeHttp { url -> if (url.contains("mapbox")) 503 to "" else 200 to """{"elements":[],"remark":"query deadline exceeded"}""" }
        service(http).approach("trip-1", 900.0)
        val asked = http.urls.size
        uptime += 60_000
        // Not written down: the next drive asks again.
        service(http).approach("trip-2", 900.0)
        assertTrue(http.urls.size > asked)
    }

    // MARK: Review round 6

    @Test fun aNewRouteVoidsTheRequestStillOutAndItsAnswerIsNotWrittenDown() = runBlocking {
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val requests = java.util.concurrent.atomic.AtomicInteger()
        var gated = true
        val http = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String { requests.incrementAndGet(); if (gated) gate.await(); return lanesReply }
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String = "{}"
        }
        val s = service(http)
        val asking = kotlinx.coroutines.GlobalScope.launch(Dispatchers.Unconfined) { s.approach("trip-1", 900.0) }
        // The disk is read on another thread first; wait until Mapbox has actually been asked.
        kotlinx.coroutines.withTimeout(5_000) { while (requests.get() == 0) kotlinx.coroutines.delay(5) }
        // A reroute lands while Mapbox is still answering about the old route's junction.
        s.routeChanged()
        gate.complete(Unit)
        asking.join()
        assertTrue(s.lanes.value.isEmpty())
        assertNull(s.lanes("trip-1", 3))
        assertEquals(1, requests.get())
        // Nothing was written down: the next drive has to ask.
        gated = false
        val next = service(http)
        next.approach("trip-2", 900.0)
        assertEquals(2, requests.get())
        // And the service itself carries on: the new route's junction is asked about and shown.
        uptime += 10_000
        s.approach("trip-1b", 900.0)
        assertEquals(2, s.lanes("trip-1b", 3)!!.size)
    }

    @Test fun anOverpassRemarkOfAnyKindIsNotKeptAsNoLanesHere() = runBlocking {
        for (remark in listOf("\"\"", "7", "null")) {
            val http = FakeHttp { url -> if (url.contains("mapbox")) 503 to "" else 200 to """{"elements":[],"remark":$remark}""" }
            service(http).approach("trip-1", 900.0)
            val asked = http.urls.size
            uptime += 60_000
            // Not written down: the next drive asks again.
            service(http).approach("trip-2", 900.0)
            assertTrue(remark, http.urls.size > asked)
        }
    }

    // MARK: Review round 7

    @Test fun aLanesListWithALaneThatCannotBeReadIsNoAnswerNotAShorterList() = runBlocking {
        val left = """{"valid":true,"indications":["left"]}"""
        val through = """{"valid":false,"indications":["straight"]}"""
        val malformed = listOf(
            "[$left,7,$through]", // dropped, this would be a two-lane road with the arrows over the wrong lanes
            "[$left,null,$through]",
            """[$left,{"valid":false}]""", // a lane with no markings field
            """[$left,{"valid":false,"indications":"straight"}]""",
            """[$left,{"valid":false,"indications":["straight",3]}]""",
            """[{"valid":"yes","indications":["left"]},$through]""",
            "\"left|straight\"",
        )
        for (lanes in malformed) {
            assertThrows(lanes, LaneGuidanceService.NoAnswerException::class.java) {
                LaneGuidanceService.mapboxRaw(response("""{"location":[-81.3080,28.4400],"lanes":$lanes}"""), junction)
            }
        }
        // The entry node of a divided junction, when it is the one that cannot be read, lends nothing either.
        assertThrows(LaneGuidanceService.NoAnswerException::class.java) {
            LaneGuidanceService.mapboxRaw(response("""{"location":[-81.3080,28.43992],"lanes":[$left,7]}""", """{"location":[-81.3080,28.4400]}"""), junction)
        }
        // In good order it reads as before, and a junction with no lanes field (or a null one) is still "no lanes here".
        assertEquals("mapbox:left*|straight", LaneGuidanceService.mapboxRaw(response("""{"location":[-81.3080,28.4400],"lanes":[$left,$through]}"""), junction))
        assertNull(LaneGuidanceService.mapboxRaw(response("""{"location":[-81.3080,28.4400],"lanes":null}"""), junction))

        // Through the service: nothing is shown and nothing is written down, so the next drive asks again.
        val http = FakeHttp { url -> if (url.contains("mapbox")) 200 to response("""{"location":[-81.3080,28.4400],"lanes":[$left,7,$through]}""") else 200 to """{"elements":[]}""" }
        val first = service(http)
        first.approach("trip-1", 900.0)
        assertTrue(first.lanes.value.isEmpty())
        val asked = http.urls.count { it.contains("mapbox") }
        service(http).approach("trip-2", 900.0)
        assertEquals(asked + 1, http.urls.count { it.contains("mapbox") })
    }

    @Test fun aWriteThatLandsAsItsRequestIsCancelledIsStillTakenBack() = runBlocking {
        assertEquals(0, entriesLeftWhenTheRequestLosesItsPlaceAsItsWriteLands("lanes-window") { it.routeChanged() })
    }

    @Test fun aWriteThatLandsAsTheTripEndsIsKept() = runBlocking {
        // The trip ended or arrived (`DriveGuidance.end` resets the service) in the same
        // window. Nothing about the junction changed: the answer is good, and the next drive
        // reads it from disk instead of paying Mapbox for it again.
        assertEquals(1, entriesLeftWhenTheRequestLosesItsPlaceAsItsWriteLands("lanes-trip-end") { it.reset() })
        val http = FakeHttp { 200 to lanesReply }
        val next = service(http, DiskCache(java.io.File(folder.root, "lanes-trip-end"), LaneGuidanceService.CachedLanes.serializer(), 3_600_000))
        next.approach("trip-2", 900.0)
        assertTrue(http.urls.isEmpty())
        assertEquals(2, next.lanes("trip-2", 3)!!.size)
    }

    /** Runs one lookup, calls [overtake] between its write landing on disk and that write's return, and says how many entries are left. */
    private suspend fun entriesLeftWhenTheRequestLosesItsPlaceAsItsWriteLands(name: String, overtake: (LaneGuidanceService) -> Unit): Int {
        // The window: the entry has been renamed into place on the disk thread, and the new
        // route arrives (voiding the claim and cancelling the request) before the write's
        // result is back on the main thread. The request then never sees the id `store` returned.
        val mainThread = java.util.concurrent.Executors.newSingleThreadExecutor()
        val diskThread = java.util.concurrent.Executors.newSingleThreadExecutor()
        val main = mainThread.asCoroutineDispatcher()
        try {
            val directory = folder.newFolder(name)
            fun entries() = directory.listFiles().orEmpty().filter { it.name.endsWith(".json") }
            val armed = java.util.concurrent.atomic.AtomicBoolean(false)
            var landedBeforeTheNewRoute: Boolean? = null
            lateinit var s: LaneGuidanceService
            val disk = object : kotlinx.coroutines.CoroutineDispatcher() {
                override fun dispatch(context: kotlin.coroutines.CoroutineContext, block: Runnable) {
                    diskThread.execute {
                        if (!armed.compareAndSet(true, false)) return@execute block.run()
                        // Queued on the main thread ahead of the write's own return, which is
                        // only queued when the write (the whole of `block`) is done.
                        val renamed = java.util.concurrent.CountDownLatch(1)
                        mainThread.execute {
                            renamed.await(5, java.util.concurrent.TimeUnit.SECONDS)
                            landedBeforeTheNewRoute = entries().isNotEmpty()
                            overtake(s)
                        }
                        block.run()
                        renamed.countDown()
                    }
                }
            }
            val cache = DiskCache(directory, LaneGuidanceService.CachedLanes.serializer(), 3_600_000, io = disk)
            // The answer is in hand: the next thing to reach the disk thread is the write.
            val http = FakeHttp { armed.set(true); 200 to lanesReply }
            s = LaneGuidanceService(CoroutineScope(main), http, folder.root, "pk.test", uptime = { uptime }, cache = cache)
            kotlinx.coroutines.withTimeout(10_000) { kotlinx.coroutines.withContext(main) { s.approach("trip-1", 900.0) } }
            assertEquals(true, landedBeforeTheNewRoute) // the window was really hit: written, then overtaken
            // Taken back (or not) though the request was cancelled on the write's return; either way nothing is shown.
            kotlinx.coroutines.withContext(main) { assertTrue(s.lanes.value.isEmpty()) }
            return entries().size
        } finally {
            mainThread.shutdownNow(); diskThread.shutdownNow()
        }
    }

    // MARK: Review round 8

    @Test fun lanesAtAnIntersectionThatCannotBePlacedMakeTheReplyInconclusive() = runBlocking {
        val lanes = """[{"valid":true,"indications":["left"]},{"valid":false,"indications":["straight"]}]"""
        val here = """{"location":[-81.3080,28.4400]}"""
        val unplaced = listOf("\"somewhere\"", "[-81.3080]", "[-81.3080,28.4400,3]", "[\"-81.3080\",\"28.4400\"]", "[-81.3080,null]", "[-81.3080,128.44]", "null", "{}")
        for (location in unplaced) {
            // They may be this junction's lanes: the junction beside them, with none, is not "no lanes here".
            assertThrows(location, LaneGuidanceService.NoAnswerException::class.java) {
                LaneGuidanceService.mapboxRaw(response(here, """{"location":$location,"lanes":$lanes}"""), junction)
            }
            // With no lanes on it there is nothing to misplace, and it is passed over as before.
            assertNull(location, LaneGuidanceService.mapboxRaw(response(here, """{"location":$location}"""), junction))
            assertNull(location, LaneGuidanceService.mapboxRaw(response(here, """{"location":$location,"lanes":null}"""), junction))
        }
        assertThrows(LaneGuidanceService.NoAnswerException::class.java) { LaneGuidanceService.mapboxRaw(response(here, """{"lanes":$lanes}"""), junction) }

        // Through the service: nothing shown, nothing written down, so the next drive asks again.
        val http = FakeHttp { url -> if (url.contains("mapbox")) 200 to response(here, """{"location":"somewhere","lanes":$lanes}""") else 200 to """{"elements":[]}""" }
        val first = service(http)
        first.approach("trip-1", 900.0)
        assertTrue(first.lanes.value.isEmpty())
        val asked = http.urls.count { it.contains("mapbox") }
        service(http).approach("trip-2", 900.0)
        assertEquals(asked + 1, http.urls.count { it.contains("mapbox") })
    }

    @Test fun anIndicationHoldingACharacterOfTheCacheEncodingIsNotALane() = runBlocking {
        val through = """{"valid":false,"indications":["straight"]}"""
        for (indication in listOf("left|straight", "left;right", "left*", "*", "|")) {
            // Stored, `left|straight` would read back as two lanes and `left*` as a lit one.
            assertThrows(indication, LaneGuidanceService.NoAnswerException::class.java) {
                LaneGuidanceService.mapboxRaw(response("""{"location":[-81.3080,28.4400],"lanes":[{"valid":true,"indications":["$indication"]},$through]}"""), junction)
            }
        }
        // An indication we do not know, in plain letters, is still a lane.
        assertEquals("mapbox:uturn;left*|straight", LaneGuidanceService.mapboxRaw(response("""{"location":[-81.3080,28.4400],"lanes":[{"valid":true,"indications":["uturn","left"]},$through]}"""), junction))
        // Through the service it is neither shown nor kept.
        val http = FakeHttp { url -> if (url.contains("mapbox")) 200 to response("""{"location":[-81.3080,28.4400],"lanes":[{"valid":true,"indications":["left|straight*"]},$through]}""") else 200 to """{"elements":[]}""" }
        val first = service(http)
        first.approach("trip-1", 900.0)
        assertTrue(first.lanes.value.isEmpty())
        val asked = http.urls.count { it.contains("mapbox") }
        service(http).approach("trip-2", 900.0)
        assertEquals(asked + 1, http.urls.count { it.contains("mapbox") })
    }

    @Test fun aClaimRecordsTheWriteThatLandedAndOnlyThat() = runBlocking {
        val cache = DiskCache(folder.newFolder("claims"), LaneGuidanceService.CachedLanes.serializer(), 3_600_000)
        val claim = DiskCache.Claim()
        assertNull(claim.committedId)
        val id = cache.store(LaneGuidanceService.CachedLanes("left|through"), "junction", claim = claim)
        assertNotNull(id)
        assertEquals(id, claim.committedId)
        val voided = DiskCache.Claim().also { it.void() }
        assertNull(cache.store(LaneGuidanceService.CachedLanes(null), "junction", claim = voided))
        assertNull(voided.committedId)
        assertEquals(id, cache.cached("junction")!!.id)
    }

    @Test fun noLanesFromMapboxWithEveryOverpassServerDownIsNotKeptAsNoLanesHere() = runBlocking {
        // Mapbox answers, with no lanes for this junction; no tile covers it; OpenStreetMap is down.
        var osmUp = false
        val osm = """{"elements":[{"type":"way","tags":{"turn:lanes":"left|through","oneway":"yes"},"geometry":[{"lat":28.4380,"lon":-81.3080},{"lat":28.4400,"lon":-81.3080}]}]}"""
        val http = FakeHttp { url ->
            when {
                url.contains("mapbox") -> 200 to response("""{"location":[-81.3080,28.4400]}""")
                osmUp -> 200 to osm
                else -> 503 to ""
            }
        }
        val first = service(http)
        first.approach("trip-1", 900.0)
        assertTrue(first.lanes.value.isEmpty())
        assertEquals(1 + LaneGuidanceService.OVERPASS_SERVERS, http.urls.size)
        // A failure, so it waits before asking again,
        uptime += 10_000
        first.approach("trip-1", 800.0)
        assertEquals(1 + LaneGuidanceService.OVERPASS_SERVERS, http.urls.size)
        // and nothing was written down: the next drive asks, and gets OpenStreetMap's lanes.
        osmUp = true
        uptime += 60_000
        val second = service(http)
        second.approach("trip-2", 900.0)
        assertEquals(listOf(true, false), second.lanes("trip-2", 3)!!.map { it.isRecommended })
    }
}
