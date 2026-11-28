package com.kovamaps.android

import com.kovamaps.android.data.cache.DiskCache
import com.kovamaps.android.data.cameras.CameraAlertCenter
import com.kovamaps.android.data.cameras.CameraSource
import com.kovamaps.android.data.cameras.CameraType
import com.kovamaps.android.data.cameras.RadarGeometry
import com.kovamaps.android.data.cameras.SpeedCamera
import com.kovamaps.android.data.cameras.SpeedCameraAlert
import com.kovamaps.android.data.cameras.SpeedCameraAlertEvaluator
import com.kovamaps.android.data.cameras.SpeedCameraService
import com.kovamaps.android.data.cameras.TrafficSignal
import com.kovamaps.android.data.cameras.TrafficSignalService
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.net.Overpass
import com.kovamaps.android.data.remote.RemoteConfig
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.builtins.ListSerializer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** Tolls, traffic webcams and camera warnings: what the data turns into, who is warned, and by which voice. */
class CameraTests {
    @get:Rule val folder = TemporaryFolder()

    private fun parse(json: String) = SpeedCameraService.parseOverpass(json)!!

    private val verrazzano = """
        {"elements":[
          {"type":"node","id":1934649422,"lat":40.6020839,"lon":-74.0635744,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":5037335662,"lat":40.602423,"lon":-74.062665,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":5621353068,"lat":40.6021539,"lon":-74.0627483,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":5995466184,"lat":40.6023608,"lon":-74.0626905,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":10566120938,"lat":40.6018819,"lon":-74.0636528,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":10566120939,"lat":40.60179,"lon":-74.0636543,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":10566120940,"lat":40.6017327,"lon":-74.0637003,"tags":{"highway":"toll_gantry","name":"Verrazzano"}},
          {"type":"node","id":3,"lat":40.63,"lon":-74.06,"tags":{"highway":"toll_gantry"}}
        ]}"""

    // MARK: Parsing and merging

    @Test fun aTollGantryIsACoverAllZoneWithNoLimit() {
        // The road's maxspeed and a direction on the gantry node: the gantry enforces neither.
        val gantry = parse("""{"elements":[{"type":"node","id":7,"lat":40.6066,"lon":-74.0447,
            "tags":{"highway":"toll_gantry","name":"Verrazzano-Narrows Bridge","maxspeed":"50 mph","direction":"90"}}]}""").single()
        assertEquals(CameraType.TOLL_GANTRY, gantry.type)
        assertTrue(gantry.isOmnidirectional)
        assertNull(gantry.maxSpeedKph)
        assertNull(gantry.formattedLimit(usesMiles = true))
        assertEquals("Verrazzano-Narrows Bridge", gantry.name)
    }

    @Test fun oneGantryMappedPerLaneIsOneToll() {
        // The real Verrazzano gantry nodes, plus one 3 km away that must stay separate.
        val cameras = parse(verrazzano)
        assertEquals(2, cameras.size)
        val merged = cameras.single { it.coordinate.latitude < 40.61 }
        // The lowest id stands for the group, so it is the same toll at every fetch, and takes the name a sibling had.
        assertEquals(SpeedCamera.osmNodeId(1934649422), merged.id)
        assertEquals("Verrazzano", merged.name)
    }

    @Test fun mergingKeepsKindsApartAndLeavesSpeedCamerasAlone() {
        val here = LatLng(40.7, -73.9)
        fun camera(id: String, type: CameraType, metres: Double) =
            SpeedCamera(id, RadarGeometry.destination(here, 90.0, metres), 0.0, 360.0, type.defaultRangeMeters, type)
        val merged = SpeedCameraService.mergingTollLanes(listOf(
            camera("a", CameraType.TOLL_GANTRY, 0.0), camera("b", CameraType.TOLL_GANTRY, 140.0), camera("c", CameraType.TOLL_GANTRY, 160.0),
            camera("d", CameraType.TOLL_BOOTH, 10.0), camera("e", CameraType.FIXED_RADAR, 0.0), camera("f", CameraType.FIXED_RADAR, 5.0),
        ))
        // b joins a (140 m); c is 160 m from a, and a is what stands for the group; a plaza is not a gantry; radars are never merged.
        assertEquals(listOf("a", "c", "d", "e", "f"), merged.map { it.id })
    }

    @Test fun aTollBoothIsANodeOrAWayAndTheTwoStayApart() {
        val cameras = parse("""{"elements":[
            {"type":"node","id":8,"lat":40.80,"lon":-73.92,"tags":{"barrier":"toll_booth"}},
            {"type":"way","id":8,"center":{"lat":40.81,"lon":-73.93},"tags":{"barrier":"toll_booth","name":"Plaza"}}]}""")
        assertEquals(listOf(CameraType.TOLL_BOOTH, CameraType.TOLL_BOOTH), cameras.map { it.type })
        assertEquals(2, cameras.map { it.id }.toSet().size)
        assertEquals("Plaza", cameras.last().name)
        assertEquals(40.81, cameras.last().coordinate.latitude, 1e-9)
    }

    @Test fun theDeviceOfATollEnforcementRelationIsAToll() {
        val cameras = parse("""{"elements":[
            {"type":"relation","id":1,"tags":{"type":"enforcement","enforcement":"toll","maxspeed":"50"},
             "members":[{"type":"node","ref":9,"role":"device"},{"type":"node","ref":10,"role":"from"}]},
            {"type":"node","id":9,"lat":40.7,"lon":-73.9},
            {"type":"node","id":10,"lat":40.71,"lon":-73.9}]}""")
        assertEquals(listOf(CameraType.TOLL_GANTRY), cameras.map { it.type })
        assertNull(cameras.single().maxSpeedKph)
    }

    @Test fun speedAndRedLightCamerasKeepTheirLimitAndDirection() {
        val cameras = parse("""{"elements":[
            {"type":"relation","id":1,"tags":{"type":"enforcement","enforcement":"traffic_signals"},"members":[{"type":"node","ref":2,"role":"device"}]},
            {"type":"node","id":2,"lat":40.7,"lon":-73.9},
            {"type":"node","id":3,"lat":40.72,"lon":-73.9,"tags":{"highway":"speed_camera","maxspeed":"25 mph","direction":"N;180"}},
            {"type":"node","id":4,"lat":40.73,"lon":-73.9,"tags":{"highway":"speed_camera","enforcement":"check"}}]}""")
        assertEquals(listOf(CameraType.RED_LIGHT, CameraType.FIXED_RADAR, CameraType.FIXED_RADAR), cameras.map { it.type })
        assertEquals(listOf(0.0, 180.0), cameras.drop(1).map { it.headingDegrees })
        assertEquals(40, cameras[1].maxSpeedKph)
        assertEquals("25", cameras[1].limitNumber(usesMiles = true))
        assertEquals(CameraType.TOLL_GANTRY, SpeedCameraService.cameraType("toll"))
        assertNull(SpeedCameraService.cameraType("check"))
    }

    @Test fun aReplyThatIsNotOverpassJsonIsNoAnswer() {
        // A busy server says 200 with an HTML page; one out of time says 200 with a remark.
        assertNull(SpeedCameraService.parseOverpass("<html><body>The server is probably too busy</body></html>"))
        assertNull(SpeedCameraService.parseOverpass("""{"elements":[],"remark":"runtime error: Query timed out"}"""))
        assertNull(SpeedCameraService.parseOverpass("""[1,2]"""))
        assertEquals(emptyList<SpeedCamera>(), SpeedCameraService.parseOverpass("""{"elements":[]}"""))
    }

    @Test fun theNycListKeepsOnlyOnlineCamerasWithAnHttpsPicture() {
        val cameras = SpeedCameraService.parseNycTrafficCameras("""
            [{"id":"1b3248f9-f26e-4f36-943f-b7a7731595fb","name":"QBB @ Crescent St","latitude":40.750889,"longitude":-73.940613,
              "isOnline":"true","imageUrl":"https://webcams.nyctmc.org/api/cameras/1b3248f9-f26e-4f36-943f-b7a7731595fb/image"},
             {"id":"8afc5cd6-f735-47e8-bd57-6e6d3b81b442","name":"Offline","latitude":40.71,"longitude":-73.96,"isOnline":"false","imageUrl":"https://webcams.nyctmc.org/x"},
             {"id":"3d1c5cd6-f735-47e8-bd57-6e6d3b81b442","name":"No flag","latitude":40.71,"longitude":-73.96,"imageUrl":"https://webcams.nyctmc.org/x"},
             {"id":"not-a-uuid","name":"Bad","latitude":40.71,"longitude":-73.96,"isOnline":"true","imageUrl":"https://x"},
             {"id":"09afb231-ef10-470f-bf54-0f44fc2dc18f","name":"Plain http","latitude":40.8,"longitude":-73.8,"isOnline":"true","imageUrl":"http://insecure.example/x"},
             {"id":"19afb231-ef10-470f-bf54-0f44fc2dc18f","name":"No picture","latitude":40.8,"longitude":-73.8,"isOnline":"true"},
             {"id":"29afb231-ef10-470f-bf54-0f44fc2dc18f","name":"Nowhere","isOnline":"true","imageUrl":"https://webcams.nyctmc.org/y"}]""")!!
        val camera = cameras.single()
        assertEquals(CameraType.TRAFFIC_CAMERA, camera.type)
        assertEquals("QBB @ Crescent St", camera.name)
        assertEquals("https://webcams.nyctmc.org/api/cameras/1b3248f9-f26e-4f36-943f-b7a7731595fb/image", camera.liveImageUrl)
        assertNull(SpeedCameraService.parseNycTrafficCameras("<html>Bad gateway</html>"))
    }

    @Test fun theLivePictureIsAskedForUnderANewAddressEachTime() {
        assertEquals("https://webcams.nyctmc.org/api/cameras/a/image?t=1700000004", SpeedCameraService.liveFrameUrl("https://webcams.nyctmc.org/api/cameras/a/image", 1_700_000_004))
        assertEquals("https://x.example/i?size=l&t=7", SpeedCameraService.liveFrameUrl("https://x.example/i?size=l", 7))
        assertEquals(4_000L, com.kovamaps.android.ui.map.LIVE_REFRESH_MS)
    }

    @Test fun anAreaHoldsItsThreeByThreeBlock() {
        val key = SpeedCameraService.tileKey(LatLng(40.75, -73.94))
        assertTrue(SpeedCameraService.areaContains(key, LatLng(40.765, -73.925)))
        assertFalse(SpeedCameraService.areaContains(key, LatLng(40.85, -73.94)))
    }

    // MARK: Who is warned, and in what words

    private val here = LatLng(40.75, -73.94)
    /** Heading due north at 20 m/s. */
    private fun fix(at: LatLng = here, time: Long = 0, speed: Double = 20.0) = SpeedCameraAlertEvaluator.Fix(at, 0.0, speed, time)
    private fun camera(type: CameraType, metresAhead: Double = 150.0, id: String = type.name, name: String? = null, kph: Int? = null) =
        SpeedCamera(id, RadarGeometry.destination(here, 0.0, metresAhead), 0.0, 360.0, type.defaultRangeMeters, type, kph, name)

    @Test fun aTrafficCameraNeverAlertsButATollDoes() {
        assertNull(SpeedCameraAlertEvaluator.evaluate(fix(), listOf(camera(CameraType.TRAFFIC_CAMERA))))
        // Not even from inside its zone.
        assertNull(SpeedCameraAlertEvaluator.evaluate(fix(), listOf(camera(CameraType.TRAFFIC_CAMERA, metresAhead = 0.0))))
        val toll = SpeedCameraAlertEvaluator.evaluate(fix(), listOf(camera(CameraType.TRAFFIC_CAMERA), camera(CameraType.TOLL_GANTRY)))!!
        assertEquals(CameraType.TOLL_GANTRY, toll.camera.type)
        assertEquals(SpeedCameraAlert.Level.APPROACHING, toll.level)
        assertFalse(toll.isOverLimit)
        assertEquals("Toll Camera ahead", toll.headline)
        // 150 m to the pole, 60 m of reach: the zone starts 90 m on.
        assertEquals(90.0, toll.distanceMeters, 10.0)
    }

    @Test fun aTollIsWordedAsATollAndNeverAsksForASpeed() {
        val approaching = SpeedCameraAlert(camera(CameraType.TOLL_GANTRY, name = "Verrazzano-Narrows Bridge"), SpeedCameraAlert.Level.APPROACHING, 150.0, false)
        assertEquals("Toll Camera ahead", approaching.title)
        assertEquals("500 ft", approaching.detail(usesMiles = true))
        assertEquals("150 m", approaching.detail(usesMiles = false))
        assertEquals("Toll Camera ahead" to "500 ft", com.kovamaps.android.car.cameraBanner(approaching, usesMiles = true))
        assertEquals("Toll Camera ahead · 500 ft", approaching.warning(usesMiles = true))

        val inside = approaching.copy(level = SpeedCameraAlert.Level.IN_ZONE, distanceMeters = 0.0)
        assertEquals("Passing toll camera", inside.title)
        assertEquals("Verrazzano-Narrows Bridge", inside.detail(usesMiles = true))
        val unnamed = inside.copy(camera = camera(CameraType.TOLL_BOOTH))
        assertEquals("Passing toll camera", unnamed.title)
        assertEquals("Billed by tag or plate", unnamed.detail(usesMiles = true))
        for (alert in listOf(approaching, inside, unnamed)) for (miles in listOf(true, false)) {
            assertFalse(alert.detail(miles).contains("speed", ignoreCase = true))
            assertFalse(alert.carSubtitle(miles).contains("mph") || alert.carSubtitle(miles).contains("km/h"))
        }

        // A speed camera still does, and carries its limit.
        val radar = SpeedCameraAlert(camera(CameraType.FIXED_RADAR, kph = 40), SpeedCameraAlert.Level.IN_ZONE, 0.0, true)
        assertEquals("Hold your speed", radar.detail(usesMiles = true))
        assertEquals("Over the limit in a camera zone", radar.title)
        assertEquals("Now · 25 mph", radar.carSubtitle(usesMiles = true))
        assertEquals("1.2 mi", SpeedCameraAlert.distanceText(1_931.0, usesMiles = true))
    }

    // MARK: One warning, one voice

    /** A voice that says everything it is handed. */
    private fun said(into: MutableList<String>): (String, (Boolean) -> Unit) -> Unit = { text, heard -> into += text; heard(true) }

    private class FakeCameras(vararg cameras: SpeedCamera) : CameraSource {
        override val cameras = MutableStateFlow(cameras.toList())
        val refreshed = ArrayList<LatLng>()
        override fun refresh(around: LatLng) { refreshed += around }
    }

    /** Drives north from [here] a fix a second, [metres] a fix. */
    private fun drive(center: CameraAlertCenter, fixes: Int, metres: Double = 20.0, from: Int = 0, feeds: Int = 1) {
        for (i in from until from + fixes) repeat(feeds) { center.update(fix(RadarGeometry.destination(here, 0.0, i * metres), time = 1_000L * i)) }
    }

    @Test fun aTollIsSpokenOnceOnTheWayInThroughAndOut() {
        val phone = ArrayList<String>()
        val center = CameraAlertCenter(FakeCameras(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0)))
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(phone))
        // 600 m at 20 m a fix: up to the gantry, through its zone and out the far side.
        drive(center, fixes = 30)
        assertEquals(listOf("Toll Camera ahead, 0.2 miles"), phone)
        assertNull("past it, the warning is down", center.current.value)
    }

    @Test fun aWarningThatDropsOutAndComesBackIsNotSaidAgain() {
        val phone = ArrayList<String>()
        var clock = 0L
        val source = FakeCameras(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0))
        val center = CameraAlertCenter(source, now = { clock })
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(phone))
        drive(center, fixes = 5)
        assertNotNull(center.current.value)
        // A bend: for a few fixes the course points away from the gantry.
        for (i in 5 until 8) center.update(SpeedCameraAlertEvaluator.Fix(RadarGeometry.destination(here, 0.0, i * 20.0), 90.0, 20.0, 1_000L * i))
        assertNull(center.current.value)
        drive(center, fixes = 5, from = 8)
        assertNotNull(center.current.value)
        assertEquals(listOf("Toll Camera ahead, 0.2 miles"), phone)
        // The drive home, long after: the same gantry is news again.
        clock = CameraAlertCenter.REANNOUNCE_AFTER_MS
        center.update(fix(time = 99_000))
        assertEquals(listOf("Toll Camera ahead, 0.2 miles", "Toll Camera ahead, 0.2 miles"), phone)
    }

    @Test fun sevenLaneNodesOfOneGantryAreOneSpokenWarning() {
        val phone = ArrayList<String>()
        val gantry = parse(verrazzano).filter { it.coordinate.latitude < 40.61 }
        val center = CameraAlertCenter(FakeCameras(*gantry.toTypedArray()))
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(phone))
        // Along the bridge from 500 m before the gantry to 300 m past it.
        val pole = gantry.single().coordinate
        val start = RadarGeometry.destination(pole, 180.0, 500.0)
        for (i in 0..40) center.update(SpeedCameraAlertEvaluator.Fix(RadarGeometry.destination(start, 0.0, i * 20.0), 0.0, 20.0, 1_000L * i))
        assertEquals(1, phone.size)
        assertTrue(phone.single(), phone.single().startsWith("Toll Camera ahead, "))
    }

    @Test fun phoneAndCarTogetherSpeakOnceAndItIsTheCar() {
        val phone = ArrayList<String>()
        val car = ArrayList<String>()
        val banners = ArrayList<String>()
        val source = FakeCameras(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0))
        val center = CameraAlertCenter(source)
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(phone), onBanner = { banners += "phone" })
        center.attach("car", CameraAlertCenter.Surface.CAR, speak = said(car), onBanner = { banners += "car" })
        // Both screens feed every fix.
        drive(center, fixes = 30, feeds = 2)
        assertEquals(listOf("Toll Camera ahead, 0.2 miles"), car)
        assertEquals(emptyList<String>(), phone)
        // Each screen hears of the camera coming up, and of the car entering its zone, once each.
        assertEquals(listOf("phone", "car", "phone", "car"), banners)
        // The area is asked for by every feed (it is a lookup once held); the judgment is per fix.
        assertEquals(60, source.refreshed.size)
    }

    @Test fun whenTheCarsTripEndsThePhoneCarriesOnWithoutRepeatingIt() {
        val phone = ArrayList<String>()
        val car = ArrayList<String>()
        val center = CameraAlertCenter(FakeCameras(
            camera(CameraType.TOLL_GANTRY, metresAhead = 400.0), camera(CameraType.FIXED_RADAR, metresAhead = 1_600.0, kph = 40),
        ))
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(phone))
        center.attach("car", CameraAlertCenter.Surface.CAR, speak = said(car))
        drive(center, fixes = 10, feeds = 2)
        center.detach("car")
        drive(center, fixes = 90, from = 10)
        assertEquals(listOf("Toll Camera ahead, 0.2 miles"), car)
        // 72 km/h past a 40 km/h camera: its warning, then once that the car is over.
        assertEquals(2, phone.size)
        assertTrue(phone[0], Regex("Fixed Radar ahead, (\\d+ feet|0\\.\\d miles)").matches(phone[0]))
        assertEquals("You're over the limit", phone[1])
        center.detach("phone")
        assertNull("no trip left: the warning comes down", center.current.value)
    }

    @Test fun theSettingOffSaysAndFetchesNothing() {
        val phone = ArrayList<String>()
        val source = FakeCameras(camera(CameraType.TOLL_GANTRY))
        var on = true
        val center = CameraAlertCenter(source, enabled = { on })
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(phone))
        center.update(fix())
        assertNotNull(center.current.value)
        on = false
        center.update(fix(time = 1_000))
        assertNull(center.current.value)
        assertEquals(1, source.refreshed.size)
        assertEquals(1, phone.size)
    }

    // MARK: Overpass mirrors

    private class FakeHttp(private val answer: (String) -> String) : HttpFetcher {
        val asked = ArrayList<String>()
        val bodies = ArrayList<String>()
        val headers = ArrayList<Map<String, String>>()
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String { asked += url; this.headers += headers; return answer(url) }
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
            asked += url; bodies += body; this.headers += headers
            assertEquals("application/x-www-form-urlencoded", contentType)
            return answer(url)
        }
    }

    private val oneToll = """{"elements":[{"type":"node","id":7,"lat":40.6066,"lon":-74.0447,"tags":{"highway":"toll_gantry"}}]}"""

    @Test fun theMirrorsAreTheFourInOrderAndTheUserAgentSaysOnlyTheApp() {
        assertEquals(
            listOf("overpass-api.de", "overpass.kumi.systems", "overpass.private.coffee", "maps.mail.ru"),
            Overpass.ENDPOINTS.map { java.net.URI(it).host },
        )
        assertEquals("KovaMaps-Android/${BuildConfig.VERSION_NAME}", Overpass.USER_AGENT)
        assertTrue(Regex("""KovaMaps-Android/[0-9][0-9A-Za-z.\-]*""").matches(Overpass.USER_AGENT))
        // Indoor plans go through the same servers.
        assertEquals(Overpass.ENDPOINTS, com.kovamaps.android.data.indoor.IndoorCellStore.OVERPASS_ENDPOINTS)
    }

    @Test fun aBusyServerAndANonJson200BothPassTheQuestionOn() = runBlocking {
        val http = FakeHttp { url ->
            when (Overpass.ENDPOINTS.indexOf(url)) {
                0 -> throw HttpException(504, "Gateway Timeout")
                // 200, and not an answer.
                1 -> "<html><body><p>The server is probably too busy to handle your request.</p></body></html>"
                2 -> oneToll
                else -> error("the fourth server is not needed")
            }
        }
        val cameras = Overpass.ask(http, "q") { SpeedCameraService.parseOverpass(it) }
        assertEquals(CameraType.TOLL_GANTRY, cameras!!.single().type)
        assertEquals(Overpass.ENDPOINTS.take(3), http.asked)
        assertTrue(http.headers.all { it["User-Agent"] == Overpass.USER_AGENT })
        assertEquals("data=q", http.bodies.first())
    }

    @Test fun everyServerTurningItDownIsAMissNotAnEmptyMap() = runBlocking {
        val http = FakeHttp { url -> if (url == Overpass.ENDPOINTS[3]) """{"elements":[],"remark":"runtime error"}""" else throw java.io.IOException("unreachable") }
        assertNull(Overpass.ask(http, "q") { SpeedCameraService.parseOverpass(it) })
        assertEquals(Overpass.ENDPOINTS, http.asked)
    }

    private fun service(http: HttpFetcher, tolls: () -> Boolean = { true }, clock: () -> Long = { 1_000_000L }): SpeedCameraService {
        val inPlace = Dispatchers.Unconfined
        fun cache(name: String) = DiskCache(File(folder.root, name), ListSerializer(SpeedCamera.serializer()), 3_600_000, now = clock, io = inPlace)
        return SpeedCameraService(
            CoroutineScope(Job() + inPlace), http, folder.root, tolls, clock, inPlace,
            cache = cache(SpeedCameraService.CACHE_NAME), trafficCache = cache("nyc-traffic-cameras"),
        )
    }

    private val nycList = """[{"id":"1b3248f9-f26e-4f36-943f-b7a7731595fb","name":"Verrazzano cam","latitude":40.6067,"longitude":-74.0448,
        "isOnline":"true","imageUrl":"https://webcams.nyctmc.org/api/cameras/1b3248f9-f26e-4f36-943f-b7a7731595fb/image"},
        {"id":"2b3248f9-f26e-4f36-943f-b7a7731595fb","name":"The Bronx, far off","latitude":40.88,"longitude":-73.9,
        "isOnline":"true","imageUrl":"https://webcams.nyctmc.org/api/cameras/2b3248f9-f26e-4f36-943f-b7a7731595fb/image"}]"""

    @Test fun theServiceFallsThroughTheMirrorsAndShowsTollsAndNearbyWebcams() {
        val http = FakeHttp { url ->
            when {
                url == SpeedCameraService.NYC_TRAFFIC_CAMERAS_URL -> nycList
                url == Overpass.ENDPOINTS[0] -> "<html>rate limited</html>"
                else -> oneToll
            }
        }
        val service = service(http)
        val bridge = LatLng(40.6066, -74.0447)
        service.refresh(bridge)
        // The gantry from the second mirror, and only the webcam in the area fetched.
        assertEquals(setOf(CameraType.TOLL_GANTRY, CameraType.TRAFFIC_CAMERA), service.cameras.value.map { it.type }.toSet())
        assertEquals(listOf("Verrazzano cam"), service.cameras.value.filter { it.type == CameraType.TRAFFIC_CAMERA }.map { it.name })
        assertEquals(listOf(SpeedCameraService.NYC_TRAFFIC_CAMERAS_URL, Overpass.ENDPOINTS[0], Overpass.ENDPOINTS[1]), http.asked)
        val query = java.net.URLDecoder.decode(http.bodies.first().removePrefix("data="), "UTF-8")
        for (clause in listOf("""node["highway"="toll_gantry"]""", """node["barrier"="toll_booth"]""", """way["barrier"="toll_booth"]""", """node(r.r:"device")""", "out body center;")) {
            assertTrue(clause, clause in query)
        }
        // The same tile again, and a second instance over the same folder (the car's): nothing more is asked.
        service.refresh(bridge)
        service(http).refresh(bridge)
        assertEquals(3, http.asked.size)
        assertEquals("the cache is the one that knows about the agencies' lists", "speed-cameras-v3", SpeedCameraService.CACHE_NAME)
    }

    @Test fun aFailedAreaIsNotAskedForAgainOnEveryFix() {
        var clock = 1_000_000L
        val http = FakeHttp { throw HttpException(429, "") }
        val service = service(http, clock = { clock })
        val somewhere = LatLng(48.85, 2.35)
        repeat(5) { service.refresh(somewhere) }
        assertEquals(Overpass.ENDPOINTS, http.asked)
        clock += SpeedCameraService.RETRY_AFTER_MS
        service.refresh(somewhere)
        assertEquals(Overpass.ENDPOINTS + Overpass.ENDPOINTS, http.asked)
        assertEquals(emptyList<SpeedCamera>(), service.cameras.value)
    }

    // MARK: Tower's switch

    @Test fun towersSwitchIsToll_traffic_camerasAndDefaultsOn() {
        val feature = RemoteConfig.Feature.TOLL_TRAFFIC_CAMERAS
        assertEquals("toll_traffic_cameras", feature.key)
        assertTrue("a missing key is on", RemoteConfig().allows(feature))
        assertFalse(RemoteConfig(disabledFeatures = setOf("toll_traffic_cameras")).allows(feature))
        // It asks OpenStreetMap and NYC DOT, not our servers: maintenance leaves the driver's warnings alone.
        assertTrue(RemoteConfig(globalMaintenance = RemoteConfig.Maintenance(enabled = true)).allows(feature))
    }

    @Test fun withTheSwitchOffTollsAndWebcamsAreNeitherAskedForNorShown() {
        var allowed = false
        val mixed = """{"elements":[
            {"type":"node","id":7,"lat":40.6066,"lon":-74.0447,"tags":{"highway":"toll_gantry"}},
            {"type":"relation","id":1,"tags":{"type":"enforcement","enforcement":"toll"},"members":[{"type":"node","ref":9,"role":"device"}]},
            {"type":"node","id":9,"lat":40.607,"lon":-74.04},
            {"type":"node","id":3,"lat":40.61,"lon":-74.04,"tags":{"highway":"speed_camera","maxspeed":"50 mph"}}]}"""
        val http = FakeHttp { url -> if (url == SpeedCameraService.NYC_TRAFFIC_CAMERAS_URL) nycList else mixed }
        val service = service(http, tolls = { allowed })
        val bridge = LatLng(40.6066, -74.0447)
        service.refresh(bridge)
        assertEquals(listOf(Overpass.ENDPOINTS[0]), http.asked)
        val query = java.net.URLDecoder.decode(http.bodies.single().removePrefix("data="), "UTF-8")
        assertFalse("toll" in query)
        assertTrue("""node["highway"="speed_camera"]""" in query)
        assertEquals(listOf(CameraType.FIXED_RADAR), service.cameras.value.map { it.type })

        // Switched on: the area is asked again with tolls in the question, and NYC DOT is asked.
        allowed = true
        service.refresh(bridge)
        assertEquals(setOf(CameraType.FIXED_RADAR, CameraType.TOLL_GANTRY, CameraType.TRAFFIC_CAMERA), service.cameras.value.map { it.type }.toSet())
        assertEquals(3, http.asked.size)

        // And off again: they leave the map at the next fix, with nothing further asked.
        allowed = false
        service.refresh(bridge)
        assertEquals(listOf(CameraType.FIXED_RADAR), service.cameras.value.map { it.type })
        assertEquals(3, http.asked.size)
    }

    // MARK: Lights and stop signs

    @Test fun lightsAndStopSignsAreReadAndOnlyThoseOnTheRouteNearTheCarAreKept() {
        assertNull(TrafficSignalService.parseOverpass("<html>busy</html>"))
        val all = TrafficSignalService.parseOverpass("""{"elements":[
            {"type":"node","id":1,"lat":40.7510,"lon":-73.94,"tags":{"highway":"traffic_signals"}},
            {"type":"node","id":2,"lat":40.7530,"lon":-73.94005,"tags":{"highway":"stop"}},
            {"type":"node","id":3,"lat":40.7520,"lon":-73.9390,"tags":{"highway":"traffic_signals"}},
            {"type":"node","id":4,"lat":40.7800,"lon":-73.94,"tags":{"highway":"traffic_signals"}},
            {"type":"node","id":1,"lat":40.7510,"lon":-73.94,"tags":{"highway":"traffic_signals"}}]}""")!!
        assertEquals(listOf(TrafficSignal.Kind.LIGHT, TrafficSignal.Kind.STOP), all.take(2).map { it.kind })
        // Due north along -73.94 for 5 km.
        val route = (0..50).map { LatLng(40.75 + it * 0.0009, -73.94) }
        val line = TrafficSignalService.routeAhead(route, segmentIndex = 0)
        assertTrue("the stretch judged is the one markers are shown on", line.size in 15..25)
        // 3 is a block east of the route; 4 is on it and 3 km ahead; 1 came twice.
        assertEquals(listOf(1L, 2L), TrafficSignalService.pick(all, here, line).map { it.id })
    }

    // MARK: Review fixes

    @Test fun everyTollIsATollCameraAheadWithItsDistanceSpokenAndShown() {
        for (type in listOf(CameraType.TOLL_GANTRY, CameraType.TOLL_BOOTH)) {
            val alert = SpeedCameraAlert(camera(type), SpeedCameraAlert.Level.APPROACHING, 150.0, false)
            assertEquals("Toll Camera ahead", alert.title)
            assertEquals("Toll Camera ahead · 500 ft", alert.warning(usesMiles = true))
            assertEquals("Toll Camera ahead · 150 m", alert.warning(usesMiles = false))
            assertEquals("Toll Camera ahead, 500 feet", alert.spokenWarning(usesMiles = true))
            assertEquals("Toll Camera ahead, 150 meters", alert.spokenWarning(usesMiles = false))
            assertEquals("Toll Camera ahead" to "500 ft", com.kovamaps.android.car.cameraBanner(alert, usesMiles = true))
        }
        // The marker still tells a plaza from a gantry.
        assertEquals("Toll Plaza", CameraType.TOLL_BOOTH.title)
        // iOS's units: feet to the nearest 50 under 1,000 ft, then miles to a decimal; metres to the nearest 10, then kilometres.
        assertEquals("950 feet", SpeedCameraAlert.spokenDistance(290.0, usesMiles = true))
        assertEquals("0.2 miles", SpeedCameraAlert.spokenDistance(320.0, usesMiles = true))
        assertEquals("1 mile", SpeedCameraAlert.spokenDistance(1_609.0, usesMiles = true))
        assertEquals("1.2 kilometers", SpeedCameraAlert.spokenDistance(1_200.0, usesMiles = false))
        // The voice is handed the distance in the driver's units.
        val spoken = ArrayList<String>()
        val center = CameraAlertCenter(FakeCameras(camera(CameraType.TOLL_BOOTH, metresAhead = 400.0)), usesMiles = { false })
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(spoken))
        center.update(fix())
        assertEquals(listOf("Toll Camera ahead, 330 meters"), spoken)
    }

    @Test fun aGantryMappedAsAWayAcrossTheLanesIsAToll() {
        assertTrue("""way["highway"="toll_gantry"]""" in SpeedCameraService.query(40.0, -74.1, 40.1, -74.0))
        assertFalse("toll" in SpeedCameraService.query(40.0, -74.1, 40.1, -74.0, tolls = false))
        val cameras = parse("""{"elements":[
            {"type":"way","id":77,"center":{"lat":40.70,"lon":-74.00},"nodes":[1,2],"tags":{"highway":"toll_gantry","name":"Turnpike"}},
            {"type":"way","id":78,"center":{"lat":40.80,"lon":-74.00},"tags":{"highway":"motorway"}},
            {"type":"way","id":79,"tags":{"highway":"toll_gantry"}}]}""")
        val gantry = cameras.single()
        assertEquals(CameraType.TOLL_GANTRY, gantry.type)
        assertEquals(SpeedCamera.osmWayId(77), gantry.id)
        assertEquals(LatLng(40.70, -74.00), gantry.coordinate)
        assertEquals("Turnpike", gantry.name)
        assertTrue(gantry.isOmnidirectional)
        // The way and a lane node of the same gantry are still one toll.
        assertEquals(1, parse("""{"elements":[
            {"type":"node","id":5,"lat":40.7001,"lon":-74.00,"tags":{"highway":"toll_gantry"}},
            {"type":"way","id":77,"center":{"lat":40.70,"lon":-74.00},"tags":{"highway":"toll_gantry"}}]}""").size)
    }

    @Test fun oneGantryHeldByTwoOverlappingAreasIsOneTollWithOneIdWhicheverCameLast() {
        // Two lane nodes 60 m apart, either side of a tile edge: each area's reply holds one of them.
        val edge = 2030 * SpeedCameraService.TILE_DEGREES
        fun lane(id: Long, lat: Double) = """{"elements":[{"type":"node","id":$id,"lat":$lat,"lon":-74.05,"tags":{"highway":"toll_gantry"}}]}"""
        val south = LatLng(edge - 0.01, -74.05)
        val north = LatLng(edge + 0.01, -74.05)
        var reply = ""
        val service = service(FakeHttp { reply })
        reply = lane(900, edge + 0.0003); service.refresh(north)
        assertEquals(listOf("osm:n900:0"), service.cameras.value.map { it.id })
        reply = lane(50, edge - 0.0003); service.refresh(south)
        assertEquals("the two lanes are one toll, under the lower id", listOf("osm:n50:0"), service.cameras.value.map { it.id })
        // Back and forth across the edge: the areas swap places, the toll's id does not move.
        service.refresh(north)
        assertEquals(listOf("osm:n50:0"), service.cameras.value.map { it.id })
        service.refresh(south)
        assertEquals(listOf("osm:n50:0"), service.cameras.value.map { it.id })
    }

    @Test fun theCarGetsABannerOnEnteringTheZoneAndATollIsNeverNow() {
        val banners = ArrayList<Pair<String, String>>()
        val source = FakeCameras(camera(CameraType.TOLL_BOOTH, metresAhead = 400.0))
        val center = CameraAlertCenter(source)
        center.attach("car", CameraAlertCenter.Surface.CAR, speak = said(ArrayList()), onBanner = { banners += com.kovamaps.android.car.cameraBanner(it, usesMiles = true) })
        drive(center, fixes = 30)
        assertEquals(listOf("Toll Camera ahead" to "0.2 mi", "Passing toll camera" to "Billed by tag or plate"), banners)

        // A named toll shows its name in the zone.
        banners.clear(); center.clear()
        source.cameras.value = listOf(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0, name = "Verrazzano-Narrows Bridge"))
        drive(center, fixes = 30)
        assertEquals("Passing toll camera" to "Verrazzano-Narrows Bridge", banners.last())

        // The trip's first fix is already under an unnamed gantry: one banner, and not "Now".
        banners.clear(); center.clear()
        source.cameras.value = listOf(camera(CameraType.TOLL_GANTRY, metresAhead = 0.0))
        drive(center, fixes = 2, metres = 5.0)
        assertEquals(listOf("Passing toll camera" to "Billed by tag or plate"), banners)
        for (type in listOf(CameraType.TOLL_GANTRY, CameraType.TOLL_BOOTH)) for (miles in listOf(true, false)) {
            assertEquals("Billed by tag or plate", SpeedCameraAlert(camera(type), SpeedCameraAlert.Level.IN_ZONE, 0.0, false).carSubtitle(miles))
        }
        // A speed camera's zone banner is still "Now" and its limit.
        assertEquals("Now · 25 mph", SpeedCameraAlert(camera(CameraType.FIXED_RADAR, kph = 40), SpeedCameraAlert.Level.IN_ZONE, 0.0, false).carSubtitle(true))
    }

    /** A voice whose queue can be swept: each thing handed to it waits to be told what became of it. */
    private class QueuedVoice {
        val texts = ArrayList<String>()
        val waiting = ArrayList<(Boolean) -> Unit>()
        val speak: (String, (Boolean) -> Unit) -> Unit = { text, heard -> texts += text; waiting += heard }
        fun settle(heard: Boolean) { val all = waiting.toList(); waiting.clear(); all.forEach { it(heard) } }
    }

    @Test fun aWarningSweptFromTheQueueIsSaidAgainAndOneNeverSaidIsNotHeldAnnounced() {
        val voice = QueuedVoice()
        val center = CameraAlertCenter(FakeCameras(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0)))
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = voice.speak)
        drive(center, fixes = 3)
        assertEquals("queued once, and not again while its fate is unknown", 1, voice.texts.size)
        // "Arrived at stop 1" flushed the queue before the warning began.
        voice.settle(heard = false)
        drive(center, fixes = 1, from = 3)
        assertEquals(2, voice.texts.size)
        assertTrue("said again with the distance of the moment", voice.texts[1] != voice.texts[0] && voice.texts[1].startsWith("Toll Camera ahead, "))
        // This time it is heard: that is the end of it.
        voice.settle(heard = true)
        drive(center, fixes = 26, from = 4)
        assertEquals(2, voice.texts.size)

        // A voice that never gets it out is asked a few times, not at every fix.
        val mute = QueuedVoice()
        val source = FakeCameras(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0))
        val second = CameraAlertCenter(source)
        second.attach("phone", CameraAlertCenter.Surface.PHONE, speak = { text, heard -> mute.texts += text; heard(false) })
        drive(second, fixes = 10)
        assertEquals(CameraAlertCenter.MAX_ATTEMPTS, mute.texts.size)

        // Swept away and then passed unheard: not announced, so it is said when it comes up again.
        val third = CameraAlertCenter(source)
        val lost = QueuedVoice()
        third.attach("phone", CameraAlertCenter.Surface.PHONE, speak = lost.speak)
        drive(third, fixes = 2)
        lost.settle(heard = false)
        // A bend takes the gantry out of the warning before it could be said again.
        third.update(SpeedCameraAlertEvaluator.Fix(RadarGeometry.destination(here, 0.0, 40.0), 90.0, 20.0, 2_000))
        assertNull(third.current.value)
        drive(third, fixes = 1, from = 3)
        assertEquals(2, lost.texts.size)
        // A report that comes in after the trip is over is not acted on.
        third.clear()
        lost.settle(heard = false)
        drive(third, fixes = 1, from = 4)
        assertEquals(3, lost.texts.size)
    }

    @Test fun theVoiceReportsEachUtteranceOnceStartedIsHeardFlushedIsNot() {
        val posted = ArrayList<() -> Unit>()
        val outcomes = com.kovamaps.android.data.navigation.UtteranceOutcomes { posted += it }
        val results = ArrayList<Pair<String, Boolean>>()
        for (id in listOf("a", "b", "c", "d", "e")) outcomes.expect(id) { results += id to it }
        outcomes.started("a"); outcomes.done("a")
        // Flushed before it began (QUEUE_FLUSH by the next prompt), and cut off part-way.
        outcomes.stopped("b", interrupted = false)
        outcomes.stopped("c", interrupted = true)
        outcomes.failed("d")
        outcomes.started("unknown"); outcomes.done(null)
        assertEquals("answers wait for the main thread", emptyList<Pair<String, Boolean>>(), results)
        posted.toList().forEach { it() }; posted.clear()
        assertEquals(listOf("a" to true, "b" to false, "c" to true, "d" to false), results)
        // The engine shut down with one still queued.
        outcomes.abandonAll()
        posted.toList().forEach { it() }
        assertEquals("e" to false, results.last())
        assertEquals(5, results.size)
    }

    private fun signals(http: HttpFetcher, cap: Int, clock: () -> Long = { 1_000_000L }): TrafficSignalService {
        val inPlace = Dispatchers.Unconfined
        return TrafficSignalService(
            CoroutineScope(Job() + inPlace), http, folder.root, clock, inPlace,
            DiskCache(File(folder.root, TrafficSignalService.CACHE_NAME), ListSerializer(TrafficSignal.serializer()), 3_600_000, now = clock, io = inPlace),
            elementCap = cap,
        )
    }

    private fun lights(vararg ids: Long) = """{"elements":[${ids.joinToString(",") { """{"type":"node","id":$it,"lat":${40.75 + it * 0.0009},"lon":-73.94,"tags":{"highway":"traffic_signals"}}""" }}]}"""
    private val northward = (0..50).map { LatLng(40.75 + it * 0.0009, -73.94) }

    @Test fun aReplyAtTheCapIsSplitAndNeverKeptAsTheWholeBlock() {
        assertTrue(TrafficSignalService.parseReply(lights(1, 2), cap = 2)!!.capped)
        assertFalse(TrafficSignalService.parseReply(lights(1, 2), cap = 3)!!.capped)
        assertNull(TrafficSignalService.parseReply("<html>busy</html>"))

        // The block's own reply sits on the cap; its quarters each come back under it.
        var asked = 0
        val http = FakeHttp { asked++; if (asked == 1) lights(1, 2) else lights(asked.toLong()) }
        val service = signals(http, cap = 2)
        service.onFix(here, northward, 0)
        assertEquals("the block, then its four quarters", 5, asked)
        assertTrue("out body 2;" in java.net.URLDecoder.decode(http.bodies.first(), "UTF-8"))
        assertEquals(5, http.bodies.toSet().size)
        assertEquals("what the quarters hold", listOf(2L, 3L, 4L, 5L), service.nearby.value.map { it.id })
        // Whole now, so it is kept: a second instance asks nothing.
        signals(http, cap = 2).onFix(here, northward, 0)
        assertEquals(5, asked)
    }

    @Test fun aBlockStillAtTheCapAfterSplittingIsShownButNotCached() {
        // Every question comes back full: 1 + 4 + 16 questions, then it gives up splitting.
        var asked = 0
        val http = FakeHttp { asked++; lights(1, 2) }
        val service = signals(http, cap = 2)
        service.onFix(here, northward, 0)
        assertEquals(21, asked)
        assertEquals(listOf(1L, 2L), service.nearby.value.map { it.id })
        // Not filed as the block's lights for a month: the next run asks again.
        signals(http, cap = 2).onFix(here, northward, 0)
        assertEquals(42, asked)
        // And a quarter nobody answers fails the block rather than leaving a hole in it.
        var calls = 0
        val holed = signals(FakeHttp { calls++; if (calls == 1) lights(1, 2) else throw HttpException(504, "") }, cap = 2)
        holed.onFix(LatLng(10.0, 10.0), northward, 0)
        assertEquals(emptyList<TrafficSignal>(), holed.nearby.value)
    }

    @Test fun answersFiledBeforeTheCapWasNoticedAreDroppedNotRead() = runBlocking {
        // The first version kept a reply cut off at the cap as the block's lights for a month.
        val inPlace = Dispatchers.Unconfined
        val old = File(folder.root, TrafficSignalService.LEGACY_CACHE_NAME)
        assertTrue(TrafficSignalService.CACHE_NAME != TrafficSignalService.LEGACY_CACHE_NAME)
        DiskCache(old, ListSerializer(TrafficSignal.serializer()), 3_600_000, now = { 1_000_000L }, io = inPlace)
            .store(TrafficSignalService.parseOverpass(lights(1))!!, TrafficSignalService.tileKey(here))
        assertTrue(old.exists())
        var asked = 0
        val service = signals(FakeHttp { asked++; lights(1, 2, 3) }, cap = 10)
        service.onFix(here, northward, 0)
        assertEquals("the clipped answer is not taken for the block's", 1, asked)
        assertEquals(listOf(1L, 2L, 3L), service.nearby.value.map { it.id })
        assertFalse("and is off the disk", old.exists())
    }

    @Test fun aGantryAnnouncedUnderOneLaneIsNotSaidAgainUnderAnother() {
        // Lane 900 is announced; then a second area brings lane 50 of the same gantry, 100 m
        // on, and the merged toll takes the lower id.
        val phone = ArrayList<String>()
        val banners = ArrayList<String>()
        val source = FakeCameras(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0, id = "osm:900"))
        val center = CameraAlertCenter(source)
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(phone), onBanner = { banners += it.title })
        drive(center, fixes = 3)
        assertEquals(1, phone.size)
        source.cameras.value = listOf(camera(CameraType.TOLL_GANTRY, metresAhead = 500.0, id = "osm:50"))
        drive(center, fixes = 30, from = 3)
        assertEquals("one gantry, one warning", 1, phone.size)
        assertEquals("one approach banner, one zone banner", 2, banners.size)

        // A plaza at the same spot is another kind of toll, and one further on another toll.
        val other = ArrayList<String>()
        val second = CameraAlertCenter(source)
        second.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(other))
        source.cameras.value = listOf(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0, id = "osm:900"))
        drive(second, fixes = 2)
        source.cameras.value = listOf(camera(CameraType.TOLL_BOOTH, metresAhead = 400.0, id = "osm:901"))
        drive(second, fixes = 1, from = 2)
        source.cameras.value = listOf(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0 + 2 * SpeedCameraService.TOLL_MERGE_METERS, id = "osm:902"))
        drive(second, fixes = 1, from = 15)
        assertEquals(3, other.size)
    }

    @Test fun aTollBesideAnAnnouncedGantryThatDidNotAbsorbItIsStillWarned() {
        // Lane 900 is announced at 400 m. Then lane 50 of the same gantry arrives 125 m before
        // it, and with it another toll, 700, 125 m beyond: 900 is merged into 50, and 700,
        // 250 m from 50, stays a toll of its own.
        val phone = ArrayList<String>()
        val announcedLane = camera(CameraType.TOLL_GANTRY, metresAhead = 400.0, id = "osm:900")
        val source = FakeCameras(announcedLane)
        val center = CameraAlertCenter(source)
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(phone))
        drive(center, fixes = 3)
        assertEquals(1, phone.size)

        val lowerLane = camera(CameraType.TOLL_GANTRY, metresAhead = 275.0, id = "osm:50")
        val otherToll = camera(CameraType.TOLL_GANTRY, metresAhead = 525.0, id = "osm:700")
        val merged = SpeedCameraService.mergingTollLanes(listOf(lowerLane, otherToll, announcedLane))
        assertEquals("the service keeps both", listOf("osm:50", "osm:700"), merged.map { it.id })
        // Whatever order they are published in.
        source.cameras.value = merged.reversed()
        drive(center, fixes = 12, from = 3)
        assertEquals("the gantry already announced is not said again", 1, phone.size)
        drive(center, fixes = 40, from = 15)
        assertEquals("the toll beyond it is its own warning", 2, phone.size)
    }

    @Test fun aTollThatCouldNotHaveAbsorbedADroppedAnnouncedOneIsStillWarned() {
        // Lane 50 is announced, then its area is dropped and another toll, 700, turns up 100 m
        // on. 700 sorts after 50, so the merge could never have folded 50 into it: its own warning.
        val phone = ArrayList<String>()
        val announced = camera(CameraType.TOLL_GANTRY, metresAhead = 400.0, id = "osm:50")
        val source = FakeCameras(announced)
        val center = CameraAlertCenter(source)
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(phone))
        drive(center, fixes = 3)
        assertEquals(1, phone.size)
        source.cameras.value = listOf(camera(CameraType.TOLL_GANTRY, metresAhead = 500.0, id = "osm:700"))
        drive(center, fixes = 12, from = 3)
        assertEquals(2, phone.size)
    }

    @Test fun aWarningTheVoiceGaveUpOnIsNewsAgainTheNextTimeItComesUp() {
        // Every attempt is swept away: asked three times and then left alone while it is up.
        val voice = QueuedVoice()
        val center = CameraAlertCenter(FakeCameras(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0)))
        center.attach("phone", CameraAlertCenter.Surface.PHONE, speak = { text, heard -> voice.texts += text; heard(false) })
        drive(center, fixes = 10)
        assertEquals(CameraAlertCenter.MAX_ATTEMPTS, voice.texts.size)
        // A bend takes it out of the warning, well inside the ten minutes; back on the road it is said.
        center.update(SpeedCameraAlertEvaluator.Fix(RadarGeometry.destination(here, 0.0, 200.0), 90.0, 20.0, 10_000))
        assertNull(center.current.value)
        drive(center, fixes = 1, from = 11)
        assertEquals(CameraAlertCenter.MAX_ATTEMPTS + 1, voice.texts.size)

        // One that was heard stays said through the same bend.
        val heard = ArrayList<String>()
        val second = CameraAlertCenter(FakeCameras(camera(CameraType.TOLL_GANTRY, metresAhead = 400.0)))
        second.attach("phone", CameraAlertCenter.Surface.PHONE, speak = said(heard))
        drive(second, fixes = 10)
        second.update(SpeedCameraAlertEvaluator.Fix(RadarGeometry.destination(here, 0.0, 200.0), 90.0, 20.0, 10_000))
        drive(second, fixes = 1, from = 11)
        assertEquals(1, heard.size)
    }

    /** A server whose every reply waits to be let go, so a fetch can be caught in flight. */
    private class HeldHttp : HttpFetcher {
        val asked = ArrayList<String>()
        val bodies = ArrayList<String>()
        val replies = ArrayList<kotlinx.coroutines.CompletableDeferred<String>>()
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String = error("not asked")
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
            asked += url; bodies += java.net.URLDecoder.decode(body, "UTF-8")
            return kotlinx.coroutines.CompletableDeferred<String>().also { replies += it }.await()
        }
    }

    @Test fun aFetchInFlightIsLeftToFinishAndTheNewTileIsAskedForAfterIt() {
        val http = HeldHttp()
        val service = service(http)
        // A motorway in the middle of France: a new tile every few fixes, the first server slow.
        val road = (0..5).map { LatLng(47.0 + it * SpeedCameraService.TILE_DEGREES, 2.005) }
        road.forEach { service.refresh(it) }
        assertEquals("one question out, not one per tile", 1, http.asked.size)
        // The slow server times out: that is noted, and the same area goes to the next server.
        http.replies[0].completeExceptionally(java.io.IOException("timeout"))
        assertEquals(Overpass.ENDPOINTS.take(2), http.asked)
        assertEquals("still the first tile's area", http.bodies[0], http.bodies[1])
        http.replies[1].complete(oneToll)
        // Done: now the tile the car has reached is asked for, starting with the server that answered.
        assertEquals(3, http.asked.size)
        assertEquals(Overpass.ENDPOINTS[1], http.asked[2])
        assertTrue(http.bodies[2] != http.bodies[0])
        assertTrue("${(47.0 + 4 * SpeedCameraService.TILE_DEGREES)}".take(5) in http.bodies[2])
        assertEquals("the first area's cameras were published", 1, service.cameras.value.size)
    }

    @Test fun aFailedMirrorIsAskedLastForAWhileThenTakesItsPlaceAgain() = runBlocking {
        var clock = 0L
        val health = Overpass.MirrorHealth(now = { clock })
        val http = FakeHttp { url -> if (url == Overpass.ENDPOINTS[0]) throw java.io.IOException("timeout") else oneToll }
        assertNotNull(Overpass.ask(http, "q", health = health) { SpeedCameraService.parseOverpass(it) })
        assertEquals(Overpass.ENDPOINTS.take(2), http.asked)
        http.asked.clear()
        assertNotNull(Overpass.ask(http, "q", health = health) { SpeedCameraService.parseOverpass(it) })
        assertEquals("straight to the one that answers", listOf(Overpass.ENDPOINTS[1]), http.asked)
        assertEquals(Overpass.ENDPOINTS.drop(1) + Overpass.ENDPOINTS[0], health.ordered(Overpass.ENDPOINTS))
        // A reply that is no answer counts against its server too.
        health.failed(Overpass.ENDPOINTS[2])
        assertEquals(listOf(1, 3, 0, 2).map { Overpass.ENDPOINTS[it] }, health.ordered(Overpass.ENDPOINTS))
        clock += Overpass.MirrorHealth.AVOID_MS
        assertEquals(Overpass.ENDPOINTS, health.ordered(Overpass.ENDPOINTS))
        // Every server down still asks them all, and with no record kept nothing changes.
        http.asked.clear()
        assertNull(Overpass.ask(FakeHttp { throw HttpException(429, "") }, "q", health = health) { SpeedCameraService.parseOverpass(it) })
        assertEquals(Overpass.ENDPOINTS, health.ordered(Overpass.ENDPOINTS))
    }
}
