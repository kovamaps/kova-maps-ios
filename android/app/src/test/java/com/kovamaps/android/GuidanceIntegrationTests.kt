package com.kovamaps.android

import android.location.Location
import com.kovamaps.android.data.location.ageMs
import com.kovamaps.android.data.location.isFresh
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.cache.DiskCache
import com.kovamaps.android.data.geo.Polyline
import com.kovamaps.android.data.lanes.LaneGuidanceService
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.navigation.DriveGuidance
import com.kovamaps.android.data.navigation.NavigationEngine
import com.kovamaps.android.data.navigation.NavigationService
import com.kovamaps.android.data.navigation.SavedTrip
import kotlinx.coroutines.launch
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.routes.RoutesService
import com.kovamaps.android.data.speed.SpeedLimitService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.serializer
import java.io.File
import org.junit.Assert.assertFalse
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
        RoutesService(Http(ApplicationProvider.getApplicationContext()), com.kovamaps.android.data.net.GoogleProxy(NoHttp, "", "")).parse(reply(), TravelMode.DRIVE).single()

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
        // The first fix starts the road table's prefetch. With the disk read on its usual IO
        // threads that prefetch ended on one of them, some time later, and replaced the table a
        // test had set in the meantime. Here the disk is read in place and the network fails at
        // once, so the prefetch has run to its end before the first `onFix` returns.
        val inPlace = Dispatchers.Unconfined
        val speed = SpeedLimitService(
            scope, http, folder.root, "", null, "anon", parseDispatcher = inPlace,
            segmentCache = DiskCache(File(folder.root, "speed-limits"), ListSerializer(SpeedLimitService.CachedSegment.serializer()), 3_600_000, io = inPlace),
            matchingCache = DiskCache(File(folder.root, "mapbox-speed-limits"), String.serializer(), 3_600_000, io = inPlace),
        )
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
        val arrived = engine.update(east.last(), 90.0, 5.0, 0L)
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
        assertTrue(engine.update(east.last(), 90.0, 5.0, 0L).arrived)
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
        engine.update(withStop.coordinates[10], 0.0, 5.0, 0L) // reached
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
        assertTrue(!engine.update(east.last(), 90.0, accuracyMeters = 80.0, fixAgeMs = 0L).arrived)
        assertTrue(engine.update(east.last(), 90.0, accuracyMeters = 10.0, fixAgeMs = 0L).arrived)
    }

    // MARK: Review round 6

    @Test fun aNewRouteVoidsTheLaneLookupStillOutSoItsAnswerIsNotWrittenDown() {
        val route = route()
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val asked = java.util.concurrent.atomic.AtomicInteger()
        val reply = """{"code":"Ok","matchings":[{"legs":[{"steps":[{"intersections":[{"location":[-81.3080,28.4400],"lanes":[{"valid":false,"indications":["straight"]},{"valid":true,"indications":["right"]}]}]}]}]}]}"""
        val gated = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String {
                if (!url.contains("steps=true")) throw HttpException(503, "")
                asked.incrementAndGet(); gate.await(); return reply
            }
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String = throw HttpException(503, "")
        }
        fun stored() = java.io.File(folder.root, "lane-guidance-mapbox-v4").listFiles { f -> f.name.endsWith(".json") }.orEmpty().size
        fun waitFor(what: () -> Boolean) { repeat(250) { if (what()) return; Thread.sleep(20) } }
        val guidance = DriveGuidance(scope, SpeedLimitService(scope, gated, folder.root, "", null, "anon"), LaneGuidanceService(scope, gated, folder.root, "pk.test"))
        guidance.onFix(fix(north[5]), TravelMode.DRIVE, route, NavigationEngine(route).update(north[5], 0.0))
        waitFor { asked.get() == 1 }
        assertEquals(1, asked.get())
        // A reroute lands while Mapbox is still thinking about the old route's corner.
        guidance.routeReplaced(route.copy(id = "replacement"))
        gate.complete(Unit)
        Thread.sleep(300)
        assertEquals(0, stored())
        assertNull(guidance.lanes.value)

        // The same lookup left alone is written down: the check above is not passing by accident.
        val other = DriveGuidance(scope, SpeedLimitService(scope, gated, folder.root, "", null, "anon"), LaneGuidanceService(scope, gated, folder.root, "pk.test"))
        other.onFix(fix(north[5]), TravelMode.DRIVE, route, NavigationEngine(route).update(north[5], 0.0))
        waitFor { stored() == 1 }
        assertEquals(1, stored())
    }

    @Test fun aSavedTripIsReadInOneGoAndAnOldOneIsNotResumed() {
        val prefs = ApplicationProvider.getApplicationContext<android.app.Application>().getSharedPreferences("saved-trip-test", 0)
        val now = 1_700_000_000_000L
        val stops = listOf(LatLng(28.5, -81.3), LatLng(28.6, -81.4))
        prefs.edit().putString("name", "Work").putString("address", "1 Main St").putFloat("lat", 28.7f).putFloat("lng", -81.5f)
            .putString("mode", "DRIVE").putString("stops", SavedTrip.encodeStops(stops)).putLong("at", now - 60_000).commit()
        val storage = SavedTrip.Storage(prefs, testPlacesBox)
        val saved = storage.snapshot(now)!!
        assertEquals(setOf("sealed_trip"), prefs.all.keys)
        assertTrue(prefs.getString("sealed_trip", "")!!.startsWith("aesgcm:v1:"))
        assertEquals(saved, SavedTrip.Storage(prefs, testPlacesBox).snapshot(now))
        // Another trip starts and writes its own stops: the snapshot still holds the first trip's, with its destination.
        storage.save(saved.copy(name = "Gym", stops = listOf(LatLng(1.0, 2.0))))
        assertEquals("Gym", storage.snapshot(now)?.name)
        assertEquals("Work", saved.name)
        assertEquals(stops, saved.stops)
        assertEquals(28.7, saved.destination.latitude, 1e-5)
        assertEquals("DRIVE", saved.mode)
        // Over three hours old, stamped in the future, or not there at all: nothing to resume.
        assertNull(storage.snapshot(now + 4 * 3_600_000L))
        assertNull(storage.snapshot(now - 3_600_000L))
        prefs.edit().clear().commit()
        assertNull(storage.snapshot(now))
    }

    @Test fun aSavedTripThatCannotBeReadIsClearedNotKept() {
        val prefs = ApplicationProvider.getApplicationContext<android.app.Application>().getSharedPreferences("unreadable-trip", 0)
        prefs.edit().putString("sealed_trip", "aesgcm:v1:invalid").commit()
        val storage = SavedTrip.Storage(prefs, testPlacesBox)
        try {
            storage.snapshot(System.currentTimeMillis())
            org.junit.Assert.fail("the caller is told")
        } catch (_: IllegalArgumentException) {}
        assertTrue("cleared, not tried again on every launch", prefs.all.isEmpty())
        assertNull(storage.snapshot(System.currentTimeMillis()))
    }

    @Test fun aPlaintextTripThatCannotBeSealedIsRemoved() {
        val prefs = ApplicationProvider.getApplicationContext<android.app.Application>().getSharedPreferences("plaintext-trip", 0)
        prefs.edit().putString("name", "Work").putString("address", "1 Main St").putFloat("lat", 28.7f).putFloat("lng", -81.5f)
            .putString("mode", "DRIVE").putString(SavedTrip.OWNER, "guest").putLong("at", System.currentTimeMillis() - 60_000).commit()
        val noKeystore = object : com.kovamaps.android.data.secure.SecretBox by testPlacesBox {
            override fun seal(plain: ByteArray, label: String): ByteArray = throw java.security.KeyStoreException("unavailable")
        }
        try {
            SavedTrip.Storage(prefs, noKeystore).snapshot(System.currentTimeMillis())
            org.junit.Assert.fail("the caller is told")
        } catch (_: java.security.KeyStoreException) {}
        assertTrue("no plaintext destination is left behind", prefs.all.isEmpty())
    }

    @Test fun updatingStopsWithNoSavedRecordReportsFailure() {
        val prefs = ApplicationProvider.getApplicationContext<android.app.Application>().getSharedPreferences("no-trip-record", 0)
        prefs.edit().clear().commit()
        val storage = SavedTrip.Storage(prefs, testPlacesBox)
        val stop = LatLng(1.0, 2.0)
        assertFalse("nothing to update: the trip will not resume", storage.saveStops(listOf(stop), System.currentTimeMillis()))
        val now = System.currentTimeMillis()
        assertTrue(storage.save(SavedTrip.Snapshot("Work", null, stop, "DRIVE", listOf(stop), "guest", now)))
        assertTrue(storage.saveStops(emptyList(), now))
        assertEquals(emptyList<LatLng>(), storage.snapshot(now)?.stops)
        // Expired since: no record left to update.
        assertFalse(storage.saveStops(emptyList(), now + SavedTrip.RESUME_WITHIN_MS + 1))
    }

    @Test fun aFailedStopWriteDropsTheOldTripRatherThanResumingStaleStops() {
        val prefs = ApplicationProvider.getApplicationContext<android.app.Application>().getSharedPreferences("failed-trip-write", 0)
        val now = System.currentTimeMillis()
        val box = object : com.kovamaps.android.data.secure.SecretBox by testPlacesBox {
            var blocked = false
            override fun seal(plain: ByteArray, label: String): ByteArray {
                if (blocked) throw java.security.KeyStoreException("unavailable")
                return testPlacesBox.seal(plain, label)
            }
        }
        val storage = SavedTrip.Storage(prefs, box)
        val stop = LatLng(1.0, 2.0)
        val trip = SavedTrip.Snapshot("Work", null, stop, "DRIVE", listOf(stop), "guest", now)
        assertTrue(storage.save(trip))
        box.blocked = true
        assertFalse(storage.saveStops(emptyList(), now))
        assertTrue(prefs.all.isEmpty())
        assertNull(SavedTrip.Storage(prefs, testPlacesBox).snapshot(now))
    }

    @Test fun endInTheNotificationAsksTheTripToEndAndNoLateTickPutsItBack() {
        val app = ApplicationProvider.getApplicationContext<android.app.Application>()
        val started = org.robolectric.Shadows.shadowOf(app)
        fun drain() { while (started.nextStartedService != null) Unit }
        NavigationService.update(app, "Navigating", "Head north", starting = true)
        assertNotNull(started.nextStartedService)
        app.getSharedPreferences(SavedTrip.PREFS, 0).edit().putString("name", "Work").putLong("at", System.currentTimeMillis()).commit()
        var asked = 0
        val listening = scope.launch { NavigationService.endRequests.collect { asked++ } }
        // The driver presses End in the shade.
        val end = android.content.Intent(app, NavigationService::class.java).setAction(NavigationService.ACTION_END)
        org.robolectric.Robolectric.buildService(NavigationService::class.java, end).create().startCommand(0, 1)
        assertEquals(1, asked) // whoever runs the trip is told, and ends it its own way
        assertTrue(NavigationService.endRequested)
        assertEquals(0L, app.getSharedPreferences(SavedTrip.PREFS, 0).getLong("at", 0L)) // not resumed at the next launch
        // A tick already on its way does not bring the notification back.
        drain()
        NavigationService.update(app, "Navigating", "Turn right")
        assertNull(started.nextStartedService)
        // The next trip's start does.
        NavigationService.update(app, "Navigating", "Head north", starting = true)
        assertNotNull(started.nextStartedService)
        assertTrue(!NavigationService.endRequested)
        listening.cancel()
    }

    // MARK: Review round 8

    @Test fun aFixWithASkewedWallClockStillConfirmsTheLimitAndVoidsALookupFromTheRoute() {
        val route = route()
        val engine = NavigationEngine(route)
        // The clock the fixes are stamped with, and a device clock that is an hour ahead of the fixes' own wall time.
        var mono = 90_000L
        val wall = 1_700_000_000_000L
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val asked = java.util.concurrent.atomic.AtomicInteger()
        // OpenStreetMap knows the route's street, posted 30 mph, and answers when let.
        val way = """{"elements":[{"type":"way","tags":{"maxspeed":"30 mph","highway":"residential"},"geometry":[{"lat":28.4380,"lon":-81.3080},{"lat":28.4400,"lon":-81.3080}]}]}"""
        val osm = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String = throw HttpException(503, "")
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
                // Live speed lookups only (`maxspeed` in a circle about the fix); the road table's
                // tile queries and the lane lookup wait at the same gate.
                if (body.contains("around") && body.contains("maxspeed")) asked.incrementAndGet()
                gate.await(); return way
            }
        }
        // A network that never answers: the road table's own prefetch stays out, so it cannot
        // finish on another thread and replace the table the test sets.
        val never = kotlinx.coroutines.CompletableDeferred<Unit>()
        val silent = object : HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String { never.await(); return "" }
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String { never.await(); return "" }
        }
        fun speed(http: HttpFetcher) = SpeedLimitService(scope, http, folder.root, "", null, "anon", now = { wall }, monotonicNow = { mono })
        fun stamped(at: LatLng, ageMs: Long = 0) = Location("test").apply {
            latitude = at.latitude; longitude = at.longitude; accuracy = 5f; speed = 12f
            time = wall - 3_600_000 // an hour stale by the device clock, every time
            elapsedRealtimeNanos = (mono - ageMs) * 1_000_000
        }
        fun aside(i: Int) = LatLng(north[i].latitude, north[i].longitude + 30 / (111_320 * Math.cos(Math.toRadians(28.44))))

        // From a `Location` to a confirmed limit: judged by the wall clock, no fix would ever be taken.
        val table = speed(silent)
        val confirming = DriveGuidance(scope, table, LaneGuidanceService(scope, silent, folder.root, ""))
        confirming.onFix(stamped(north[2]), TravelMode.DRIVE, route, engine.update(north[2], 0.0))
        onRoadTable(table, 100)
        mono += 1_000
        confirming.onFix(stamped(north[3]), TravelMode.DRIVE, route, engine.update(north[3], 0.0))
        assertEquals(100, confirming.speedLimitKph.value)
        // A fix that is old by the monotonic clock is not taken, though here its wall stamp is "now".
        val old = speed(silent)
        val stale = DriveGuidance(scope, old, LaneGuidanceService(scope, silent, folder.root, ""))
        onRoadTable(old, 100)
        stale.onFix(stamped(north[3], ageMs = 30_000).apply { time = wall }, TravelMode.DRIVE, route, NavigationEngine(route).update(north[3], 0.0))
        assertNull(stale.speedLimitKph.value)

        // From a `Location` to a lookup, and to that lookup being voided when the car leaves the route.
        val live = speed(osm)
        val guidance = DriveGuidance(scope, live, LaneGuidanceService(scope, osm, folder.root, ""))
        val driving = NavigationEngine(route)
        guidance.onFix(stamped(north[2]), TravelMode.DRIVE, route, driving.update(north[2], 0.0))
        assertEquals(1, asked.get()) // the fix was taken, and asked about the road it is on (matched to the route)
        // A second later the car is on a frontage road 30 m east: the lookup out was asked for the
        // route's street and must not answer for this one. The fix asks afresh, inside the 10 s gap.
        mono += 1_000
        val progress = driving.update(aside(3), 0.0)
        assertTrue(!progress.offRoute)
        guidance.onFix(stamped(aside(3)), TravelMode.DRIVE, route, progress)
        assertEquals(2, asked.get())
        gate.complete(Unit)
        // Neither lookup puts the route street's 30 mph up: the first was voided, and the second
        // was asked for a fix off the route, 30 m from that street.
        assertNull(guidance.speedLimitKph.value)

        // The same first lookup left alone does answer: the check above is not passing by accident.
        val alone = DriveGuidance(scope, speed(osm), LaneGuidanceService(scope, osm, folder.root, ""))
        alone.onFix(stamped(north[2]), TravelMode.DRIVE, route, NavigationEngine(route).update(north[2], 0.0))
        assertEquals(48, alone.speedLimitKph.value)
    }

    @Test fun aFixsAgeComesFromItsMonotonicStampNotTheDeviceClock() {
        val now = 50_000_000_000L
        // The device clock is an hour wrong; the fix was taken 2 s ago by the monotonic clock.
        val fix = Location("test").apply { time = System.currentTimeMillis() - 3_600_000; elapsedRealtimeNanos = now - 2_000_000_000L }
        assertEquals(2_000L, fix.ageMs(now))
        assertTrue(fix.isFresh(now))
        // No monotonic stamp: the wall clock is all there is.
        val old = Location("test").apply { time = 1_000L; elapsedRealtimeNanos = 0 }
        assertEquals(9_000L, old.ageMs(now, 10_000L))
    }
}
