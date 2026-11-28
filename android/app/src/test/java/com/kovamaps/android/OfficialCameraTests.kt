package com.kovamaps.android

import com.kovamaps.android.data.cache.DiskCache
import com.kovamaps.android.data.cameras.CameraType
import com.kovamaps.android.data.cameras.RadarGeometry
import com.kovamaps.android.data.cameras.SpeedCamera
import com.kovamaps.android.data.cameras.SpeedCameraAlert
import com.kovamaps.android.data.cameras.SpeedCameraAlertEvaluator
import com.kovamaps.android.data.cameras.SpeedCameraService
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.net.Overpass
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.double
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** City and state camera lists (Kova's `cameras_in_box`): what a row becomes, and how it joins OpenStreetMap's cameras. */
class OfficialCameraTests {
    @get:Rule val folder = TemporaryFolder()

    private val dc = """
        [{"id":"dc:1","kind":"speed","lat":38.9,"lon":-77.0,"bearing":0,"mph":25,"name":"Wisconsin Ave N/B"},
         {"id":"dc:2","kind":"red_light","lat":38.91,"lon":-77.01,"bearing":null,"mph":null,"name":null},
         {"id":"dc:3","kind":"stop_sign","lat":38.92,"lon":-77.02,"bearing":90,"mph":15,"name":"  "},
         {"id":"dc:4","kind":"bus_lane","lat":38.93,"lon":-77.03,"bearing":350,"mph":null,"name":"H St NW"},
         {"id":"dc:5","kind":"average_speed","lat":38.94,"lon":-77.04,"bearing":-10,"mph":55,"name":null}]"""

    // MARK: Rows

    @Test fun aRowBecomesACameraFacingTheTrafficItEnforces() {
        val cameras = SpeedCameraService.parseOfficial(dc)!!
        assertEquals(
            listOf(CameraType.FIXED_RADAR, CameraType.RED_LIGHT, CameraType.STOP_SIGN, CameraType.BUS_LANE, CameraType.AVERAGE_SPEED),
            cameras.map { it.type },
        )
        val speed = cameras[0]
        // Northbound traffic is enforced, so the camera looks south at it.
        assertEquals(180.0, speed.headingDegrees, 0.0)
        assertEquals(CameraType.FIXED_RADAR.defaultBeamAngle, speed.beamAngle, 0.0)
        assertEquals(40, speed.maxSpeedKph)
        assertEquals("25 mph", speed.formattedLimit(usesMiles = true))
        assertEquals("Wisconsin Ave N/B", speed.name)
        assertEquals("kova:dc:1", speed.id)
        assertEquals(SpeedCamera.officialId("dc:1"), speed.id)
        // No bearing: a disc round the pole, not a cone nobody said it has.
        assertTrue(cameras[1].isOmnidirectional)
        assertNull(cameras[1].maxSpeedKph)
        // 350° of travel is faced from 170°; -10° is the same road.
        assertEquals(170.0, cameras[3].headingDegrees, 1e-9)
        assertEquals(170.0, cameras[4].headingDegrees, 1e-9)
        assertEquals(89, cameras[4].maxSpeedKph)
        assertEquals(cameras.size, cameras.map { it.id }.toSet().size)
    }

    @Test fun aStopSignOrBusLaneCameraHoldsNoSpeedLimit() {
        val cameras = SpeedCameraService.parseOfficial(dc)!!
        val stop = cameras.single { it.type == CameraType.STOP_SIGN }
        // The row's mph is the road's: this camera fines a rolling stop, not a speed.
        assertNull(stop.maxSpeedKph)
        assertNull("a blank name is no name", stop.name)
        assertEquals(270.0, stop.headingDegrees, 0.0)
        assertNull(cameras.single { it.type == CameraType.BUS_LANE }.maxSpeedKph)
        assertFalse(CameraType.STOP_SIGN.enforcesSpeed)
        assertFalse(CameraType.BUS_LANE.enforcesSpeed)
        assertTrue(CameraType.FIXED_RADAR.enforcesSpeed)
        // Both are warned about, and neither is a toll.
        for (type in listOf(CameraType.STOP_SIGN, CameraType.BUS_LANE)) {
            assertTrue(type.alertsDriver)
            assertFalse(type.isToll)
        }
        assertEquals("Stop Sign Camera", CameraType.STOP_SIGN.title)
        assertEquals("Bus Lane Camera", CameraType.BUS_LANE.title)
    }

    @Test fun theWarningForTheNewKindsSaysWhatTheyFine() {
        val here = LatLng(38.92, -77.02)
        val stop = SpeedCamera("kova:s", here, 0.0, 360.0, 40.0, CameraType.STOP_SIGN)
        val bus = SpeedCamera("kova:b", here, 0.0, 360.0, 60.0, CameraType.BUS_LANE)
        val fix = SpeedCameraAlertEvaluator.Fix(RadarGeometry.destination(here, 180.0, 200.0), 0.0, 13.0, 0)
        val ahead = SpeedCameraAlertEvaluator.evaluate(fix, listOf(stop))!!
        assertEquals(SpeedCameraAlert.Level.APPROACHING, ahead.level)
        assertEquals("Stop Sign Camera ahead", ahead.headline)
        val inside = SpeedCameraAlertEvaluator.evaluate(fix.copy(coordinate = here), listOf(stop))!!
        assertEquals("In stop sign camera zone", inside.title)
        assertEquals("Come to a full stop", inside.detail(usesMiles = true))
        assertFalse("fast through it is still not 'over the limit'", inside.isOverLimit)
        val lane = SpeedCameraAlertEvaluator.evaluate(fix.copy(coordinate = here), listOf(bus))!!
        assertEquals("In bus lane camera zone", lane.title)
        assertEquals("Keep out of the bus lane", lane.detail(usesMiles = true))
        // The kinds that were there before keep their line.
        val radar = SpeedCamera("osm:n1:0", here, 0.0, 360.0, 100.0, CameraType.FIXED_RADAR)
        assertEquals("Hold your speed", SpeedCameraAlertEvaluator.evaluate(fix.copy(coordinate = here), listOf(radar))!!.detail(true))
    }

    @Test fun rowsThatCannotBeReadAreLeftOutAndTheRestKept() {
        val cameras = SpeedCameraService.parseOfficial("""
            [{"id":"a","kind":"speed","lat":38.9,"lon":-77.0},
             {"id":"b","kind":"parking","lat":38.9,"lon":-77.0},
             {"id":"c","kind":"speed","lat":"north","lon":-77.0},
             {"id":"d","kind":"speed","lat":138.9,"lon":-77.0},
             {"id":null,"kind":"speed","lat":38.9,"lon":-77.0},
             {"kind":"speed","lat":38.9,"lon":-77.0},
             "not a row",
             {"id":7,"kind":"red_light","lat":38.95,"lon":-77.05,"mph":0,"bearing":"east"},
             {"id":"a","kind":"speed","lat":38.9,"lon":-77.0}]""")!!
        assertEquals(listOf("kova:a", "kova:7"), cameras.map { it.id })
        // A zero limit is no limit, and a bearing that is not a number is no bearing.
        assertNull(cameras[1].maxSpeedKph)
        assertTrue(cameras[1].isOmnidirectional)
        assertEquals(emptyList<SpeedCamera>(), SpeedCameraService.parseOfficial("[]"))
        // Not the table's shape at all: no answer, rather than "no cameras".
        assertNull(SpeedCameraService.parseOfficial("{}"))
        assertNull(SpeedCameraService.parseOfficial("""{"message":"permission denied for function cameras_in_box"}"""))
        assertNull(SpeedCameraService.parseOfficial("<html>502</html>"))
    }

    // MARK: Joining OpenStreetMap's

    private fun camera(id: String, type: CameraType, at: LatLng) = SpeedCamera(id, at, 0.0, 360.0, type.defaultRangeMeters, type)

    @Test fun theSameKindWithinFortyMetresIsOneCameraAndTheAgencysStands() {
        val spot = LatLng(38.9, -77.0)
        val official = SpeedCameraService.parseOfficial(dc)!!
        val same = camera("osm:n1:0", CameraType.FIXED_RADAR, RadarGeometry.destination(spot, 90.0, 30.0))
        val justOutside = camera("osm:n2:0", CameraType.FIXED_RADAR, RadarGeometry.destination(spot, 90.0, 45.0))
        // A red-light camera on the same pole is another camera.
        val otherKind = camera("osm:n3:0", CameraType.RED_LIGHT, RadarGeometry.destination(spot, 90.0, 5.0))
        val toll = camera("osm:n4:0", CameraType.TOLL_GANTRY, spot)
        val merged = SpeedCameraService.addingOfficial(official, listOf(same, justOutside, otherKind, toll))
        assertFalse(merged.any { it.id == same.id })
        assertEquals(listOf(justOutside.id, otherKind.id, toll.id) + official.map { it.id }, merged.map { it.id })
        assertEquals(40.0, SpeedCameraService.OFFICIAL_MATCH_METERS, 0.0)
        // Nothing from the agencies: OpenStreetMap's list as it was.
        assertEquals(listOf(same), SpeedCameraService.addingOfficial(emptyList(), listOf(same)))
        // A copy of the same row held from an older answer is replaced, not doubled.
        val moved = official[0].copy(coordinate = RadarGeometry.destination(spot, 0.0, 500.0))
        assertEquals(1, SpeedCameraService.addingOfficial(official, listOf(moved)).count { it.id == official[0].id })
    }

    // MARK: The service

    private class FakeHttp(private val answer: (String) -> String) : HttpFetcher {
        class Post(val url: String, val body: String, val contentType: String, val headers: Map<String, String>, val timeoutMs: Long)
        val posts = ArrayList<Post>()
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String = answer(url)
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
            posts += Post(url, body, contentType, headers, timeoutMs)
            return answer(url)
        }
        val official get() = posts.filter { it.url.endsWith(SpeedCameraService.OFFICIAL_PATH) }
        val overpass get() = posts.filter { it.url in Overpass.ENDPOINTS }
    }

    private var clock = 1_000_000L
    private val base = "https://kova.example.supabase.co"

    private fun service(http: HttpFetcher, official: SpeedCameraService.OfficialCameras? = SpeedCameraService.OfficialCameras.of("$base/", "anon-key")): SpeedCameraService {
        val inPlace = Dispatchers.Unconfined
        fun cache(name: String) = DiskCache(File(folder.root, name), ListSerializer(SpeedCamera.serializer()), 3_600_000, 30 * 24 * 3_600_000L, now = { clock }, io = inPlace)
        return SpeedCameraService(
            CoroutineScope(Job() + inPlace), http, folder.root, { true }, { clock }, inPlace,
            cache = cache(SpeedCameraService.CACHE_NAME), trafficCache = cache("nyc-traffic-cameras"), official = official,
        )
    }

    private val washington = LatLng(38.9, -77.0)
    private val osmCameras = """{"elements":[
        {"type":"node","id":11,"lat":38.90005,"lon":-77.0,"tags":{"highway":"speed_camera","maxspeed":"30 mph"}},
        {"type":"node","id":12,"lat":38.905,"lon":-77.0,"tags":{"highway":"speed_camera"}},
        {"type":"node","id":13,"lat":38.9,"lon":-77.004,"tags":{"highway":"toll_gantry"}}]}"""

    @Test fun theAgencysCamerasJoinOpenStreetMapsAndTheAreaIsKept() {
        val http = FakeHttp { url -> if (url.endsWith(SpeedCameraService.OFFICIAL_PATH)) dc else osmCameras }
        val service = service(http)
        service.refresh(washington)
        val shown = service.cameras.value
        // OpenStreetMap's camera six metres from DC's own gives way; the one 550 m north and the toll stay.
        assertFalse(shown.any { it.id == SpeedCamera.osmNodeId(11) })
        assertEquals(
            setOf(SpeedCamera.osmNodeId(12), SpeedCamera.osmNodeId(13), "kova:dc:1", "kova:dc:2", "kova:dc:3", "kova:dc:4", "kova:dc:5"),
            shown.map { it.id }.toSet(),
        )
        assertEquals(40, shown.single { it.id == "kova:dc:1" }.maxSpeedKph)

        // Asked once, as the anon role, for the same 3×3 block of tiles Overpass is asked for.
        val call = http.official.single()
        assertEquals("$base/rest/v1/rpc/cameras_in_box", call.url)
        assertEquals("application/json", call.contentType)
        assertEquals("anon-key", call.headers["apikey"])
        assertEquals("Bearer anon-key", call.headers["Authorization"])
        assertEquals(12_000L, call.timeoutMs)
        val box = Json.parseToJsonElement(call.body) as JsonObject
        assertEquals(setOf("p_south", "p_west", "p_north", "p_east"), box.keys)
        fun side(name: String) = box[name]!!.jsonPrimitive.double
        assertEquals(0.06, side("p_north") - side("p_south"), 1e-9)
        assertEquals(0.06, side("p_east") - side("p_west"), 1e-9)
        assertTrue(washington.latitude in side("p_south")..side("p_north") && washington.longitude in side("p_west")..side("p_east"))
        val overpassBox = java.net.URLDecoder.decode(http.overpass.first().body, "UTF-8").substringAfter("(").substringBefore(")").split(',').map { it.toDouble() }
        assertEquals(listOf(side("p_south"), side("p_west"), side("p_north"), side("p_east")), overpassBox)

        // Kept with the merged answer: a second instance over the same folder (the car's) asks nobody.
        val asked = http.posts.size
        val car = service(http)
        car.refresh(washington)
        assertEquals(asked, http.posts.size)
        assertEquals(shown.map { it.id }.toSet(), car.cameras.value.map { it.id }.toSet())
    }

    @Test fun withNoBackendOnlyOpenStreetMapIsAsked() {
        assertNull(SpeedCameraService.OfficialCameras.of(null, "key"))
        assertNull(SpeedCameraService.OfficialCameras.of("https://x.supabase.co", " "))
        val http = FakeHttp { osmCameras }
        val service = service(http, official = null)
        service.refresh(washington)
        assertTrue(http.official.isEmpty())
        assertEquals(setOf(SpeedCamera.osmNodeId(11), SpeedCamera.osmNodeId(12), SpeedCamera.osmNodeId(13)), service.cameras.value.map { it.id }.toSet())
    }

    @Test fun aFailedOrUnreadableAgencyAnswerLeavesOpenStreetMapsStanding() {
        for (reply in listOf<() -> String>({ throw HttpException(500, "boom") }, { """{"message":"no such function"}""" }, { throw java.io.IOException("offline") })) {
            folder.root.listFiles()?.forEach { it.deleteRecursively() }
            val http = FakeHttp { url -> if (url.endsWith(SpeedCameraService.OFFICIAL_PATH)) reply() else osmCameras }
            val service = service(http)
            service.refresh(washington)
            assertEquals(3, service.cameras.value.size)
            assertTrue(service.cameras.value.none { it.id.startsWith("kova:") })
        }
    }

    @Test fun withEveryOverpassServerDownTheAgencysCamerasStillShowAndOpenStreetMapIsAskedAgainLater() {
        var overpassUp = false
        val http = FakeHttp { url ->
            when {
                url.endsWith(SpeedCameraService.OFFICIAL_PATH) -> dc
                overpassUp -> osmCameras
                else -> throw HttpException(504, "busy")
            }
        }
        val service = service(http)
        service.refresh(washington)
        assertEquals(5, service.cameras.value.size)
        assertTrue(service.cameras.value.all { it.id.startsWith("kova:") })
        assertEquals(Overpass.ENDPOINTS.size, http.overpass.size)

        // Not on every fix: the wait after a failure holds.
        overpassUp = true
        clock += 10_000
        service.refresh(washington)
        assertEquals(Overpass.ENDPOINTS.size, http.overpass.size)
        assertEquals(1, http.official.size)

        // An agency list alone is not the whole area, so it was never written down: a second
        // instance over the same folder has to ask for itself.
        val other = service(FakeHttp { throw HttpException(504, "busy") })
        other.refresh(washington)
        assertTrue(other.cameras.value.isEmpty())

        // Once the wait is over the area is asked for whole, and OpenStreetMap's cameras and toll join.
        clock += SpeedCameraService.RETRY_AFTER_MS
        service.refresh(washington)
        assertEquals(Overpass.ENDPOINTS.size + 1, http.overpass.size)
        assertEquals(7, service.cameras.value.size)
        assertTrue(service.cameras.value.any { it.type == CameraType.TOLL_GANTRY })
        // And now it is whole: nothing more is asked.
        clock += 10 * SpeedCameraService.RETRY_AFTER_MS
        service.refresh(washington)
        assertEquals(Overpass.ENDPOINTS.size + 1, http.overpass.size)
        assertEquals(2, http.official.size)
    }

    @Test fun anAreaHeldByTwoOverlappingBlocksShowsEachAgencyCameraOnce() {
        val http = FakeHttp { url -> if (url.endsWith(SpeedCameraService.OFFICIAL_PATH)) dc else """{"elements":[]}""" }
        val service = service(http)
        service.refresh(washington)
        // The next tile east: its block of nine overlaps the first, and the table answers the same rows.
        service.refresh(LatLng(washington.latitude, washington.longitude + SpeedCameraService.TILE_DEGREES))
        assertEquals(2, http.official.size)
        assertEquals(5, service.cameras.value.size)
        assertNotEquals(http.official[0].body, http.official[1].body)
    }

    // MARK: Review of build 83 parity

    @Test fun anAgencyFailureIsNotWrittenDownAsTheWholeAreaAndOnlyTheAgenciesAreAskedAgain() {
        var tableUp = false
        val http = FakeHttp { url ->
            when {
                !url.endsWith(SpeedCameraService.OFFICIAL_PATH) -> osmCameras
                tableUp -> dc
                else -> throw HttpException(500, "boom")
            }
        }
        val service = service(http)
        service.refresh(washington)
        // OpenStreetMap's cameras go up at once.
        assertEquals(setOf(SpeedCamera.osmNodeId(11), SpeedCamera.osmNodeId(12), SpeedCamera.osmNodeId(13)), service.cameras.value.map { it.id }.toSet())
        assertEquals(1, http.overpass.size)

        // But not onto the disk as a fresh, whole area: a second instance has to ask for itself.
        tableUp = true
        val car = service(http)
        car.refresh(washington)
        assertEquals(2, http.overpass.size)
        assertEquals(7, car.cameras.value.size)

        // The first is not asked on every fix, and once its wait is over asks the table alone:
        // OpenStreetMap already answered. (The car's answer is taken off the disk first, so
        // this instance has to finish its own.)
        folder.root.listFiles()?.forEach { it.deleteRecursively() }
        clock += 10_000
        service.refresh(washington)
        assertEquals(2, http.official.size)
        clock += SpeedCameraService.RETRY_AFTER_MS
        service.refresh(washington)
        assertEquals(3, http.official.size)
        assertEquals(2, http.overpass.size)
        assertEquals(car.cameras.value.map { it.id }.toSet(), service.cameras.value.map { it.id }.toSet())
        assertFalse(service.cameras.value.any { it.id == SpeedCamera.osmNodeId(11) })
        // Whole now, and written down: nothing more is asked, here or by a new instance.
        clock += 10 * SpeedCameraService.RETRY_AFTER_MS
        service.refresh(washington)
        service(http).refresh(washington)
        assertEquals(3, http.official.size)
        assertEquals(2, http.overpass.size)
    }

    @Test fun anAgencyCameraJustOutsideOneAreaStillStandsForItsOpenStreetMapTwinThere() {
        // The agency's camera sits 10 m east of a tile line; OpenStreetMap's copy 10 m west of it.
        val line = -76.96
        val east = RadarGeometry.destination(LatLng(38.9, line), 90.0, 10.0)
        val west = RadarGeometry.destination(LatLng(38.9, line), 270.0, 10.0)
        val row = """[{"id":"dc:9","kind":"speed","lat":${east.latitude},"lon":${east.longitude},"bearing":0,"mph":25,"name":null}]"""
        val twin = """{"elements":[{"type":"node","id":21,"lat":${west.latitude},"lon":${west.longitude},"tags":{"highway":"speed_camera"}}]}"""
        // Each source answers only what is inside the box it was asked about.
        fun box(body: String) = (Json.parseToJsonElement(body) as JsonObject).let { it["p_west"]!!.jsonPrimitive.double..it["p_east"]!!.jsonPrimitive.double }
        lateinit var http: FakeHttp
        http = FakeHttp { url ->
            if (url.endsWith(SpeedCameraService.OFFICIAL_PATH)) { if (east.longitude in box(http.official.last().body)) row else "[]" }
            else {
                val asked = java.net.URLDecoder.decode(http.overpass.last().body, "UTF-8").substringAfter("(").substringBefore(")").split(',').map { it.toDouble() }
                if (west.longitude in asked[1]..asked[3]) twin else """{"elements":[]}"""
            }
        }
        val service = service(http)
        // An area whose block ends at the line: it holds OpenStreetMap's copy and no agency camera.
        service.refresh(LatLng(38.9, line - 0.03))
        assertEquals(listOf(SpeedCamera.osmNodeId(21)), service.cameras.value.map { it.id })
        // The next block east holds both sides of the line, and its own answer drops the twin;
        // the first area's copy of it must not come back beside the agency's camera.
        service.refresh(LatLng(38.9, line - 0.01))
        assertEquals(listOf("kova:dc:9"), service.cameras.value.map { it.id })

        // The rule itself: same kind within 40 m, order kept, other kinds and distances untouched.
        val official = SpeedCameraService.parseOfficial(row)!!.single()
        fun osm(id: Long, meters: Double, type: CameraType = CameraType.FIXED_RADAR) =
            SpeedCamera(SpeedCamera.osmNodeId(id), RadarGeometry.destination(official.coordinate, 0.0, meters), 0.0, 360.0, type.defaultRangeMeters, type)
        val near = osm(1, 20.0); val far = osm(2, 60.0); val light = osm(3, 20.0, CameraType.RED_LIGHT)
        assertEquals(listOf(far, official, light), SpeedCameraService.withoutOfficialTwins(listOf(near, far, official, light)))
        assertEquals(listOf(near, far), SpeedCameraService.withoutOfficialTwins(listOf(near, far)))
    }

    @Test fun aPartialAreaThatFailsAgainWaitsAndKeepsTheAgencyCamerasItShows() {
        var tableUp = true
        val http = FakeHttp { url -> if (tableUp && url.endsWith(SpeedCameraService.OFFICIAL_PATH)) dc else throw HttpException(504, "busy") }
        // Last month's copy of the area: OpenStreetMap's cameras from before the agencies' lists.
        clock -= 2 * 3_600_000L
        val old = service(FakeHttp { url -> if (url.endsWith(SpeedCameraService.OFFICIAL_PATH)) "[]" else osmCameras })
        old.refresh(washington)
        assertEquals(3, old.cameras.value.size)
        clock += 2 * 3_600_000L

        val service = service(http)
        service.refresh(washington)
        // The agencies' five over the stale copy (whose camera 11 is DC's own).
        val partial = service.cameras.value.map { it.id }.toSet()
        assertEquals(7, partial.size)
        assertEquals(5, partial.count { it.startsWith("kova:") })

        // Its wait over, it is asked for again and now nobody answers at all.
        tableUp = false
        clock += SpeedCameraService.RETRY_AFTER_MS
        service.refresh(washington)
        val asked = http.posts.size
        assertEquals(2, http.official.size)
        // The agency cameras on show are not swapped for the disk's older copy,
        assertEquals(partial, service.cameras.value.map { it.id }.toSet())
        // and the failure starts a wait: the next fixes ask nobody.
        repeat(5) { clock += 1_000; service.refresh(washington) }
        assertEquals(asked, http.posts.size)
        // Still owed OpenStreetMap, so asked again once that wait is over.
        clock += SpeedCameraService.RETRY_AFTER_MS
        service.refresh(washington)
        assertTrue(http.posts.size > asked)
    }

    @Test fun aStaleCopyShownWhenNobodyAnswersIsAskedForAgainAfterTheWait() {
        // Last week's copy, past its freshness.
        clock -= 8 * 24 * 3_600_000L
        val old = service(FakeHttp { url -> if (url.endsWith(SpeedCameraService.OFFICIAL_PATH)) dc else osmCameras })
        old.refresh(washington)
        clock += 8 * 24 * 3_600_000L

        val http = FakeHttp { throw HttpException(504, "busy") }
        val service = service(http)
        service.refresh(washington)
        assertTrue("the old copy is shown", service.cameras.value.isNotEmpty())
        val asked = http.posts.size + http.official.size
        repeat(3) { clock += 1_000; service.refresh(washington) }
        assertEquals("waits", asked, http.posts.size + http.official.size)
        clock += SpeedCameraService.RETRY_AFTER_MS
        service.refresh(washington)
        assertTrue("asked again once the wait is over", http.posts.size + http.official.size > asked)
    }
}
