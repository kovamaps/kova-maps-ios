package com.kovamaps.android

import android.location.Location
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.geo.Polyline
import com.kovamaps.android.data.lanes.LaneGuidanceService
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.navigation.DriveGuidance
import com.kovamaps.android.data.navigation.NavigationEngine
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.routes.RoutesService
import com.kovamaps.android.data.speed.SpeedLimitService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** From Google's reply to what the driving screen is told: the route's step indices, and the trip coordinator. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class GuidanceIntegrationTests {
    @get:Rule val folder = TemporaryFolder()

    // North up one street to a corner, then east: two steps that share the corner point.
    private val corner = LatLng(28.4400, -81.3080)
    private val north = (0..10).map { LatLng(28.4380 + it * 0.0002, -81.3080) }
    private val east = (0..10).map { LatLng(28.4400, -81.3080 + it * 0.0002) }

    private fun reply() = """{"routes":[{"distanceMeters":440,"duration":"60s","staticDuration":"60s",
        "polyline":{"encodedPolyline":"${Polyline.encode(north + east.drop(1)).replace("\\", "\\\\")}"},
        "legs":[{"distanceMeters":440,"duration":"60s","steps":[
          {"distanceMeters":220,"staticDuration":"30s","polyline":{"encodedPolyline":"${Polyline.encode(north).replace("\\", "\\\\")}"},"navigationInstruction":{"maneuver":"DEPART","instructions":"Head north"}},
          {"distanceMeters":220,"staticDuration":"30s","polyline":{"encodedPolyline":"${Polyline.encode(east).replace("\\", "\\\\")}"},"navigationInstruction":{"maneuver":"TURN_RIGHT","instructions":"Turn right"}}
        ]}]}]}"""

    private fun route(): Route =
        RoutesService(Http(ApplicationProvider.getApplicationContext()), "key").parse(reply(), TravelMode.DRIVE).single()

    @Test fun aStepStartsAtTheCornerItTurnsAtNotThePointAfter() {
        val route = route()
        val turn = route.steps[1]
        assertEquals("TURN_RIGHT", turn.maneuver)
        // The shared point is stored once, and the step's index is that point.
        assertEquals(21, route.coordinates.size)
        assertEquals(corner.latitude, route.coordinates[turn.startIndex].latitude, 1e-5)
        assertEquals(corner.longitude, route.coordinates[turn.startIndex].longitude, 1e-5)
        // So the lane trace is centred on the junction, and navigation counts down to it.
        assertNotNull(LaneGuidanceService.junctionTrace(route.coordinates, turn.startIndex, route.coordinates[turn.startIndex]))
        val progress = NavigationEngine(route).update(north[5], 0.0)
        assertEquals(111.0, progress.distanceToNextManeuverMeters, 6.0)
    }

    private class FakeHttp : HttpFetcher {
        val urls = ArrayList<String>()
        private fun answer(url: String): String { urls += url; throw HttpException(503, "") }
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = answer(url)
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long) = answer(url)
    }

    private val http = FakeHttp()
    private val scope = CoroutineScope(Job() + Dispatchers.Unconfined)
    private fun guidance(): Pair<DriveGuidance, SpeedLimitService> {
        val speed = SpeedLimitService(scope, http, folder.root, "", null, "anon")
        return DriveGuidance(scope, speed, LaneGuidanceService(scope, http, folder.root, "")) to speed
    }

    // One fix a second, ending now.
    private val started = System.currentTimeMillis() - 8_000
    private var tick = 0
    private fun fix(at: LatLng, accuracy: Float = 5f) = Location("test").apply {
        latitude = at.latitude; longitude = at.longitude; this.accuracy = accuracy; speed = 12f; time = started + 1_000L * tick++
    }

    private fun onRoadTable(speed: SpeedLimitService, kph: Int) =
        speed.setTableForTesting(listOf(SpeedLimitService.RoadSegment(north, kph, true)))

    @Test fun aFixOnTheRouteConfirmsItsLimitAndOneOnAParallelRoadDoesNot() {
        val route = route()
        val engine = NavigationEngine(route)
        val (guidance, speed) = guidance()
        guidance.onFix(fix(north[3]), TravelMode.DRIVE, route, engine.update(north[3], 0.0))
        onRoadTable(speed, 100)
        guidance.onFix(fix(north[4]), TravelMode.DRIVE, route, engine.update(north[4], 0.0))
        assertEquals(100, guidance.speedLimitKph.value)

        // A good fix on a frontage road 30 m east: navigation still follows the route (it allows
        // 45 m), but the route's limit is not the frontage road's, so nothing confirms it there.
        val (other, otherSpeed) = guidance()
        val frontage = LatLng(north[4].latitude, north[4].longitude + 30 / (111_320 * Math.cos(Math.toRadians(28.44))))
        other.onFix(fix(north[3]), TravelMode.DRIVE, route, NavigationEngine(route).update(north[3], 0.0))
        onRoadTable(otherSpeed, 100)
        val progress = NavigationEngine(route).update(frontage, 0.0)
        assertTrue(!progress.offRoute && progress.distanceFromRouteMeters > 25)
        other.onFix(fix(frontage), TravelMode.DRIVE, route, progress)
        assertNull(other.speedLimitKph.value)
        assertNull(other.lanes.value)
    }

    @Test fun theRouteIsBelievedOnlyInsideTheFixesOwnErrorRadius() {
        assertEquals(12.0, DriveGuidance.matchTolerance(5.0), 0.0)
        assertEquals(40.0, DriveGuidance.matchTolerance(40.0), 0.0)
        assertEquals(60.0, DriveGuidance.matchTolerance(200.0), 0.0)
        assertEquals(12.0, DriveGuidance.matchTolerance(-1.0), 0.0)
    }

    @Test fun arrivingOrLeavingTheCarEndsGuidance() {
        val route = route()
        val engine = NavigationEngine(route)
        val (guidance, speed) = guidance()
        guidance.onFix(fix(north[3]), TravelMode.DRIVE, route, engine.update(north[3], 0.0))
        onRoadTable(speed, 50)
        guidance.onFix(fix(north[4]), TravelMode.DRIVE, route, engine.update(north[4], 0.0))
        assertEquals(50, guidance.speedLimitKph.value)
        val arrived = engine.update(east.last(), 90.0)
        assertTrue(arrived.arrived)
        guidance.onFix(fix(east.last()), TravelMode.DRIVE, route, arrived)
        assertNull(guidance.speedLimitKph.value)

        val (walking, walkSpeed) = guidance()
        walking.onFix(fix(north[3]), TravelMode.DRIVE, route, NavigationEngine(route).update(north[3], 0.0))
        walkSpeed.setLimitForTesting(50)
        walking.onFix(fix(north[4]), TravelMode.WALK, route, NavigationEngine(route).update(north[4], 0.0))
        assertNull(walking.speedLimitKph.value)
    }

    @Test fun aNewRouteKeepsTheSignButDropsTheOldRoadTable() {
        val route = route()
        val (guidance, speed) = guidance()
        guidance.onFix(fix(north[3]), TravelMode.DRIVE, route, NavigationEngine(route).update(north[3], 0.0))
        onRoadTable(speed, 50)
        guidance.onFix(fix(north[4]), TravelMode.DRIVE, route, NavigationEngine(route).update(north[4], 0.0))
        assertEquals(50, guidance.speedLimitKph.value)
        val rerouted = route.copy(id = "rerouted")
        guidance.onFix(fix(north[5]), TravelMode.DRIVE, rerouted, NavigationEngine(rerouted).update(north[5], 0.0))
        assertEquals(50, guidance.speedLimitKph.value) // still the limit for the road under the car
        assertNull(speed.localLimit(north[5])) // but the table for the old route is gone
    }

    // MARK: Review round 2

    @Test fun passingNearTheEndOnAnotherRoadIsNotArrivalAndArrivalIsFinal() {
        val route = route()
        val engine = NavigationEngine(route)
        // 300 m beyond the end of the route, in line with its last stretch: it projects onto the end.
        val beyond = LatLng(east.last().latitude, east.last().longitude + 0.003)
        val past = engine.update(beyond, 90.0)
        assertEquals(0.0, past.remainingMeters, 1.0)
        assertTrue(!past.arrived)
        assertTrue(engine.update(east.last(), 90.0).arrived)
        // A stray fix afterwards does not un-arrive the trip.
        assertTrue(engine.update(north[2], 0.0).arrived)
    }

    @Test fun aFrontageRoadInsideTheTablesReachIsStillNotGivenTheRoutesLimit() {
        val route = route()
        val (guidance, speed) = guidance()
        guidance.onFix(fix(north[3]), TravelMode.DRIVE, route, NavigationEngine(route).update(north[3], 0.0))
        onRoadTable(speed, 100)
        // 20 m east of the route: inside the table's 25 m, outside a good fix's 12 m match.
        val frontage = LatLng(north[4].latitude, north[4].longitude + 20 / (111_320 * Math.cos(Math.toRadians(28.44))))
        guidance.onFix(fix(frontage), TravelMode.DRIVE, route, NavigationEngine(route).update(frontage, 0.0))
        assertNull(guidance.speedLimitKph.value)
    }

    @Test fun aRouteInstalledMidTripDropsTheOldTableAtOnceAndItsStripIsNotTheNewRoutes() {
        val route = route()
        val (guidance, speed) = guidance()
        guidance.onFix(fix(north[3]), TravelMode.DRIVE, route, NavigationEngine(route).update(north[3], 0.0))
        onRoadTable(speed, 50)
        val replacement = route.copy(id = "replacement")
        guidance.routeReplaced(replacement) // before any fix on the new route
        assertNull(speed.localLimit(north[4]))
        val strip = DriveGuidance.LaneStrip(route.id, route.steps[1].startIndex, emptyList())
        assertTrue(strip.isFor(route, route.steps[1]))
        assertTrue(!strip.isFor(replacement, replacement.steps[1])) // same index, another route
    }

    @Test fun stopsStillAheadAreKnownForAReroute() {
        val route = route()
        assertTrue(NavigationEngine(route).remainingStops().isEmpty())
        val withStop = route.copy(legs = listOf(route.legs[0].copy(endIndex = 10), route.legs[0].copy(endIndex = 20)))
        val engine = NavigationEngine(withStop)
        assertEquals(listOf(withStop.coordinates[10]), engine.remainingStops())
        engine.update(withStop.coordinates[10], 0.0) // reached
        assertTrue(engine.remainingStops().isEmpty())
    }

    @Test fun theLaneStripStaysUpThroughOneFixOutsideTheToleranceAndComesDownAfterThree() {
        val route = route()
        val engine = NavigationEngine(route)
        // Mapbox has lanes at the corner: the right one of two serves the right turn.
        val lanes = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String =
                if (url.contains("steps=true")) """{"code":"Ok","matchings":[{"legs":[{"steps":[{"intersections":[{"location":[-81.3080,28.4400],"lanes":[{"valid":false,"indications":["straight"]},{"valid":true,"indications":["right"]}]}]}]}]}]}"""
                else throw HttpException(503, "")
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String = throw HttpException(503, "")
        }
        val guidance = DriveGuidance(scope, SpeedLimitService(scope, lanes, folder.root, "", null, "anon"), LaneGuidanceService(scope, lanes, folder.root, "pk.test"))
        fun strip(): DriveGuidance.LaneStrip? {
            // The lookup reads the disk cache on another thread before it asks.
            repeat(100) { guidance.lanes.value?.let { return it }; Thread.sleep(20) }
            return guidance.lanes.value
        }
        guidance.onFix(fix(north[5]), TravelMode.DRIVE, route, engine.update(north[5], 0.0))
        val shown = strip()
        assertNotNull(shown)
        assertEquals(listOf(false, true), shown!!.lanes.map { it.isRecommended })
        assertTrue(shown.isFor(route, route.steps[1]))
        // 15 m east of the line: outside a good fix's 12 m, as in the outer lane of a wide road.
        fun aside(i: Int) = LatLng(north[i].latitude, north[i].longitude + 15 / (111_320 * Math.cos(Math.toRadians(28.44))))
        guidance.onFix(fix(aside(6)), TravelMode.DRIVE, route, engine.update(aside(6), 0.0))
        assertNotNull(guidance.lanes.value) // one such fix: the strip stays
        guidance.onFix(fix(north[6]), TravelMode.DRIVE, route, engine.update(north[6], 0.0))
        assertNotNull(guidance.lanes.value)
        repeat(3) { guidance.onFix(fix(aside(7)), TravelMode.DRIVE, route, engine.update(aside(7), 0.0)) }
        assertNull(guidance.lanes.value) // three in a row: the car has left the route's road
        // Back on the line the strip returns, from what was already fetched.
        guidance.onFix(fix(north[8]), TravelMode.DRIVE, route, engine.update(north[8], 0.0))
        assertNotNull(strip())
    }

    @Test fun aVagueFixAtTheDestinationIsNotArrival() {
        val route = route()
        val engine = NavigationEngine(route)
        assertTrue(!engine.update(east.last(), 90.0, accuracyMeters = 80.0).arrived)
        assertTrue(engine.update(east.last(), 90.0, accuracyMeters = 10.0).arrived)
    }
}
