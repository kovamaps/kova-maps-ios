package com.kovamaps.android

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.transit.MtaBusStop
import com.kovamaps.android.data.transit.MtaBuses
import com.kovamaps.android.data.transit.MtaRail
import com.kovamaps.android.data.transit.MtaTransit
import com.kovamaps.android.data.transit.MtaTransitStore
import com.kovamaps.android.data.transit.RegionalTransit
import com.kovamaps.android.data.transit.TransitColors
import com.kovamaps.android.data.transit.TransitDirectory
import com.kovamaps.android.data.transit.TransitDot
import com.kovamaps.android.data.transit.TransitDotKind
import com.kovamaps.android.data.transit.TransitNetwork
import com.kovamaps.android.data.transit.TransitOverlayVisibility
import com.kovamaps.android.data.transit.TransitPlanner
import com.kovamaps.android.data.transit.TransitPolyline
import com.kovamaps.android.data.transit.TransitRegion
import com.kovamaps.android.data.transit.TransitRepository
import com.kovamaps.android.data.transit.TransitScene
import com.kovamaps.android.data.transit.TransitStop
import com.kovamaps.android.ui.map.TransitMarkerIcons
import com.kovamaps.android.ui.map.TransitOverlayState
import com.kovamaps.android.ui.map.TransitView
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.net.URLDecoder

class TransitTests {
    @get:Rule val temp = TemporaryFolder()

    private val timesSquare = LatLng(40.7580, -73.9855)
    private val harlem = LatLng(40.8177, -73.9478)
    // Both sit in the middle of their bus square and well inside their rail square, so at the
    // zooms these tests use what is drawn reaches no neighbouring square.
    private val orlando = LatLng(28.53, -81.37)
    private val tampa = LatLng(27.55, -82.45)
    private val tampaStops = """[{"agency":"hart","stop_id":"s1","name":"Dick Greco Plaza","latitude":27.94,"longitude":-82.45,"mode":"tram"}]"""

    companion object {
        /** The real files the app ships, read from the source tree. Parsed once for the class. */
        private fun assetFile(name: String): File =
            listOf(File("src/main/assets/transit/$name"), File("app/src/main/assets/transit/$name")).first { it.exists() }

        private fun asset(name: String): String = assetFile(name).readText()

        val rail: MtaRail by lazy { MtaTransit.parseRail(asset("MTASubwayLines.json"), asset("MTASubwayStops.json")) }
        val buses: MtaBuses by lazy { MtaBuses(MtaTransit.parseBusStops(asset("MTABusStops.json"))) }
    }

    // MARK: The bundled MTA files

    @Test fun subwayLinesFileGivesEveryServiceItsColourAndTrack() {
        assertEquals(29, rail.lines.size)
        assertEquals(MtaTransit.SUBWAY_ROUTES, rail.lines.map { it.id }.toSet())
        assertEquals(0xFF0062CF.toInt(), rail.officialColor("a"))
        assertEquals(0xFFF6BC26.toInt(), rail.officialColor("Q"))
        assertNull(rail.officialColor("M15"))
        for (line in rail.lines) {
            assertTrue(line.id, line.coordinates.size > 2)
            assertEquals(line.coordinates.size, line.drawn.size)
            // Latitude comes first in this file. Read the other way round nothing lands in New York.
            assertTrue(line.id, line.coordinates.all { TransitRegion.drawsSubwayLines(it) })
        }
    }

    @Test fun trunkServicesDrawSideBySideAndTheTrueTrackIsLeftAlone() {
        val a = rail.lines.first { it.id == "A" }
        val b = rail.lines.first { it.id == "B" }
        fun nearest(points: List<LatLng>) = points.minBy { Geo.distance(harlem, it) }
        // Both still hug Eighth Avenue, but they no longer occupy the same pixels.
        assertTrue(Geo.distance(harlem, nearest(a.drawn)) < 200)
        assertTrue(Geo.distance(harlem, nearest(b.drawn)) < 200)
        val shift = a.coordinates.indices.maxOf { Geo.distance(a.coordinates[it], a.drawn[it]) }
        assertEquals(2.4, shift, 0.1)
        assertEquals(-2.4, MtaTransit.displayOffsetMeters("C"), 0.0)
        assertEquals(2.4, MtaTransit.displayOffsetMeters("D"), 0.0)
        assertEquals(0.0, MtaTransit.displayOffsetMeters("6X"), 0.0)
        val g = rail.lines.first { it.id == "G" }
        assertSame(g.coordinates, g.drawn)
        assertTrue(a.coordinates.minOf { Geo.distance(LatLng(40.7101, -74.0079), it) } < 30)
    }

    @Test fun subwayStationsAreOnePerComplexWithEveryServiceInReadingOrder() {
        val stations = rail.stations
        assertTrue(stations.size > 300)
        assertEquals(stations.size, stations.map { it.id }.toSet().size)
        // GTFS puts A/C on stop "A12" and B/D on "D13" a few metres away; to a rider that is one 145 St.
        val uptown = stations.filter { it.name == "145 St" && "A" in it.lines }
        assertEquals(1, uptown.size)
        assertEquals(listOf("A", "C", "B", "D"), uptown[0].lines)
        // "145 St" also exists on the 1 and the 3, blocks away. Those are not the same station.
        assertEquals(3, stations.count { it.name == "145 St" })
        val served = stations.flatMap { it.lines }.toSet()
        assertFalse("M15" in served)
        assertFalse("B43" in served)
        assertTrue(stations.all { TransitRegion.drawsSubwayLines(it.coordinate) })
    }

    @Test fun busStopsFileIsOneStopPerIdWithReadableNames() {
        val stops = buses.stops
        assertTrue(stops.size > 5_000)
        assertEquals(stops.size, stops.map { it.id }.toSet().size)
        assertEquals("Seaview Av & Pennsylvania Av", stops.first { it.id == "304083" }.name)
        val routes = stops.flatMap { it.routes }.toSet()
        assertFalse("A" in routes)
        assertFalse("J" in routes)
        assertTrue("B82-SBS" in stops.first { it.id == "304083" }.routes)
        // The files are only opened inside this box, so every stop has to be in it.
        assertTrue(stops.all { TransitRegion.drawsSubwayLines(it.coordinate) })
    }

    @Test fun busStopNamesAreTitleCased() {
        assertEquals("Queens Midtown Expy & 43rd St", MtaTransit.busStopDisplayName("QUEENS MIDTOWN EXPY / 43RD ST"))
        assertEquals("Saint Ann's Av & E 141 St", MtaTransit.busStopDisplayName("SAINT ANN'S AV/E 141 ST"))
        assertEquals("Gowanus Exp. & 78 St (N.B.)", MtaTransit.busStopDisplayName("Gowanus Exp./78 St (N.B.)"))
    }

    @Test fun gridFindsTheSameStationsAsALinearScan() {
        val expected = rail.stations.filter { Geo.distance(harlem, it.coordinate) <= 2_000 }.map { it.id }.toSet()
        assertTrue(expected.isNotEmpty())
        assertEquals(expected, rail.stationIndex.within(2_000.0, harlem).map { it.id }.toSet())
        val nearbyBuses = buses.stops.filter { Geo.distance(harlem, it.coordinate) <= 600 }.map { it.id }.toSet()
        assertEquals(nearbyBuses, buses.index.within(600.0, harlem).map { it.id }.toSet())
    }

    @Test fun roundelsStackWhereLinesShareACorridorAndNeverRepeatALine() {
        assertTrue(rail.bullets.any { it.lines.size > 1 })
        assertTrue(rail.bullets.all { it.lines.toSet().size == it.lines.size })
        assertEquals(rail.bullets.size, rail.bullets.map { it.id }.toSet().size)
        assertTrue(rail.bullets.flatMap { it.lines }.toSet().size >= rail.lines.size - 2)
        assertEquals("6", MtaTransit.bulletLabel("6X"))
        assertEquals("SI", MtaTransit.bulletLabel("SI"))
    }

    // MARK: Supabase rows

    private val stopsReply = """
        [{"agency":"sunrail","agency_name":"SunRail","stop_id":"7","name":"Church Street",
          "latitude":28.5316,"longitude":-81.3714,"mode":"rail","routes":["SunRail"],"id":991,"updated_at":"2026-11-11"},
         {"agency":"sunrail","agency_name":"SunRail","stop_id":"7","name":"Church Street again",
          "latitude":28.5316,"longitude":-81.3714,"mode":"rail","routes":["SunRail"]},
         {"agency":"lynx","agency_name":"LYNX","stop_id":"12","name":"Orange Av","latitude":28.5317,"longitude":-81.3698,"mode":"bus","routes":null},
         {"agency":"broken","stop_id":"1","name":"No position"}]
    """.trimIndent()

    private val linesReply = """
        [{"agency":"sunrail","line_id":"SR:0","name":"SunRail","color":null,"mode":"rail",
          "path":[[-81.38,28.54],[-81.37,28.60],[5]]},
         {"agency":"hart","line_id":"TECO:0","name":"Streetcar","color":"FF6600","mode":"tram","path":[[-82.45,27.95],[-82.44,27.96]]},
         {"agency":"hart","line_id":"stub:0","name":"One point","color":null,"mode":"tram","path":[[-82.45,27.95]]}]
    """.trimIndent()

    @Test fun decodesStopsAsTheDatabaseSendsThem() {
        val stops = TransitNetwork.parseStops(stopsReply)
        // The repeat of (sunrail, 7) and the row with no position are dropped; the rest survive.
        assertEquals(listOf("sunrail:7", "lynx:12"), stops.map { it.key })
        assertEquals("Church Street", stops[0].name)
        assertEquals("SunRail", stops[0].agencyName)
        assertFalse(stops[0].isBus)
        assertEquals(LatLng(28.5316, -81.3714), stops[0].coordinate)
        assertTrue(stops[1].isBus)
        assertEquals(emptyList<String>(), stops[1].routes)
        assertEquals(emptyList<TransitStop>(), TransitNetwork.parseStops("[]"))
    }

    @Test fun decodesLinesWithLongitudeFirst() {
        val lines = TransitNetwork.parseLines(linesReply)
        assertEquals(listOf("sunrail:SR:0", "hart:TECO:0"), lines.map { it.key })
        assertEquals(2, lines[0].runs.single().size)
        assertEquals(28.54, lines[0].runs.single()[0].latitude, 0.0)
        assertEquals(-81.38, lines[0].runs.single()[0].longitude, 0.0)
        assertNull(lines[0].color)
    }

    @Test fun aReplyThatIsNotAListIsAnError() {
        assertTrue(runCatching { TransitNetwork.parseStops("""{"message":"JWT expired"}""") }.isFailure)
        assertTrue(runCatching { TransitNetwork.parseLines("<html>") }.isFailure)
    }

    // MARK: Squares and queries

    @Test fun cellsTileTheMapAndNegativeLongitudesRoundDown() {
        val railCell = TransitNetwork.Cell.of(orlando, TransitNetwork.RAIL_CELL_SIZE)
        assertEquals(TransitNetwork.Cell(28, -82, 1.0), railCell)
        assertEquals(28.0, railCell.south, 0.0)
        assertEquals(-82.0, railCell.west, 0.0)
        assertEquals(29.0, railCell.north, 0.0)
        assertEquals(-81.0, railCell.east, 0.0)
        val bus = TransitNetwork.Cell.of(orlando, TransitNetwork.BUS_CELL_SIZE)
        assertTrue(bus.south <= orlando.latitude && bus.north > orlando.latitude)
        assertTrue(bus.west <= orlando.longitude && bus.east > orlando.longitude)
        assertEquals(0.02, bus.north - bus.south, 1e-9)
        // One square's north is exactly the next one's south, and neither carries float dust.
        assertEquals(bus.north, bus.copy(row = bus.row + 1).south, 0.0)
        assertEquals("28.52", bus.south.toString())
        assertEquals("-81.38", bus.west.toString())
        assertFalse(railCell.fileKey == bus.fileKey)
    }

    @Test fun queriesAskForOneSquareAndTheRightKind() {
        val cell = TransitNetwork.Cell.of(LatLng(28.5, -81.4), 1.0)
        val railQuery = TransitNetwork.stopsQuery(cell, buses = false)
        assertTrue(("mode" to "neq.bus") in railQuery)
        assertTrue(("latitude" to "gte.28.0") in railQuery)
        assertTrue(("latitude" to "lt.29.0") in railQuery)
        assertTrue(("longitude" to "gte.-82.0") in railQuery)
        assertTrue(("longitude" to "lt.-81.0") in railQuery)
        assertTrue(("limit" to "1000") in railQuery)
        assertTrue(("select" to "agency,agency_name,stop_id,name,latitude,longitude,mode,routes") in railQuery)
        assertTrue(("mode" to "eq.bus") in TransitNetwork.stopsQuery(cell, buses = true))
        val lines = TransitNetwork.linesQuery(cell)
        assertTrue(("south" to "lte.29.0") in lines)
        assertTrue(("north" to "gte.28.0") in lines)
        assertTrue(("west" to "lte.-81.0") in lines)
        assertTrue(("east" to "gte.-82.0") in lines)
        assertTrue(("limit" to "200") in lines)
        assertTrue(("select" to "agency,line_id,name,color,mode,path") in lines)
    }

    @Test fun nearestKeepsTheClosestFewInReachClosestFirst() {
        fun stop(id: String, lat: Double) = TransitStop("a", "A", id, id, lat, -81.0, "bus")
        val center = LatLng(28.0, -81.0)
        val picked = TransitNetwork.nearest(listOf(stop("far", 28.5), stop("mid", 28.004), stop("near", 28.001)), center, 1_000.0, 5) { it.coordinate }
        assertEquals(listOf("near", "mid"), picked.map { it.stopId })
        assertEquals(1, TransitNetwork.nearest(listOf(stop("a", 28.001), stop("b", 28.002)), center, 1_000.0, 1) { it.coordinate }.size)
    }

    // MARK: Zoom, thresholds, caps

    @Test fun zoomConvertsToTheCameraDistanceIosMeasuresIn() {
        // iOS: world * height / (512 * 2^mapboxZoom * 2 * tan(pi/8)), and Mapbox zoom is Google's minus one.
        fun ios(mapboxZoom: Double, latitude: Double, height: Double) =
            40_075_016.686 * Math.cos(Math.toRadians(latitude)) * height / (512 * Math.pow(2.0, mapboxZoom) * 2 * Math.tan(Math.PI / 8))
        assertEquals(ios(11.0, 40.758, 800.0), TransitNetwork.cameraDistance(12.0, 40.758, 800.0), 1e-6)
        assertEquals(27_950.0, TransitNetwork.cameraDistance(12.0, 40.758, 800.0), 100.0)
        // One zoom level in halves the distance; a taller map sees further at the same zoom.
        assertEquals(TransitNetwork.cameraDistance(12.0, 40.0, 800.0) / 2, TransitNetwork.cameraDistance(13.0, 40.0, 800.0), 1e-6)
        assertTrue(TransitNetwork.cameraDistance(12.0, 40.0, 900.0) > TransitNetwork.cameraDistance(12.0, 40.0, 800.0))
        assertTrue(TransitNetwork.cameraDistance(12.0, 89.9, 800.0) > 0)
        // Where each layer comes in on an 800-dp map over New York.
        assertTrue(TransitNetwork.cameraDistance(11.4, 40.758, 800.0) < TransitNetwork.SUBWAY_LINE_MAX_CAMERA_DISTANCE)
        assertTrue(TransitNetwork.cameraDistance(13.5, 40.758, 800.0) > TransitNetwork.SUBWAY_STATION_MAX_CAMERA_DISTANCE)
        assertTrue(TransitNetwork.cameraDistance(13.7, 40.758, 800.0) < TransitNetwork.SUBWAY_STATION_MAX_CAMERA_DISTANCE)
        assertTrue(TransitNetwork.cameraDistance(16.0, 40.758, 800.0) < TransitNetwork.BUS_STOP_MAX_CAMERA_DISTANCE)
    }

    @Test fun lineWidthFollowsTheCamera() {
        assertEquals(5.5f, TransitNetwork.lineWidthDp(2_999.0))
        assertEquals(4.5f, TransitNetwork.lineWidthDp(3_000.0))
        assertEquals(3.5f, TransitNetwork.lineWidthDp(9_000.0))
        assertEquals(2.5f, TransitNetwork.lineWidthDp(22_000.0))
        assertEquals(14, TransitNetwork.busStopLimit(850.0))
        assertEquals(20, TransitNetwork.busStopLimit(849.0))
    }

    @Test fun newYorkComesInLayerByLayerAsTheCameraDrops() {
        fun at(distance: Double) = TransitPlanner.scene(timesSquare, distance, rail, buses, RegionalTransit.EMPTY)

        assertTrue(at(45_000.0).isEmpty)

        val city = at(44_999.0)
        assertEquals(29, city.subwayLines.size)
        assertSame(rail.polylines, city.subwayLines)
        assertTrue(city.bullets.isEmpty() && city.stations.isEmpty() && city.busStops.isEmpty())
        assertEquals(2.5f, city.lineWidthDp)

        assertTrue(at(22_000.0).bullets.isEmpty())
        val borough = at(21_999.0)
        assertEquals(40, borough.bullets.size)
        assertTrue(borough.bullets.all { it.kind == TransitDotKind.BULLETS && it.badges.isNotEmpty() })
        assertTrue(borough.stations.isEmpty())

        assertTrue(at(9_000.0).stations.isEmpty())
        val neighbourhood = at(8_999.0)
        assertEquals(18, neighbourhood.stations.size)
        assertTrue(neighbourhood.stations.all { it.showsName && it.kind == TransitDotKind.SUBWAY_STATION })
        val distances = neighbourhood.stations.map { Geo.distance(timesSquare, it.position) }
        assertEquals(distances.sorted(), distances)
        assertTrue(distances.last() <= 8_999.0 * 0.65)
        // The closest station of all is drawn first.
        assertEquals(rail.stations.minBy { Geo.distance(timesSquare, it.coordinate) }.name, neighbourhood.stations.first().name)
        assertTrue(neighbourhood.busStops.isEmpty())

        assertTrue(at(1_800.0).busStops.isEmpty())
        val street = at(1_799.0)
        assertEquals(14, street.busStops.size)
        assertTrue(street.busStops.none { it.showsName })
        assertTrue(street.busStops.all { Geo.distance(timesSquare, it.position) <= 1_799.0 * 0.7 })
        assertTrue(street.busStops.all { it.badges.size <= 2 })
        assertEquals(5.5f, street.lineWidthDp)

        assertTrue(at(850.0).busStops.none { it.showsName })
        val corner = at(849.0)
        assertEquals(20, corner.busStops.size)
        assertTrue(corner.busStops.all { it.showsName })
        val busDistances = corner.busStops.map { Geo.distance(timesSquare, it.position) }
        assertEquals(busDistances.sorted(), busDistances)
        // At 849 m the reach is 594 m; at the very closest zooms it never shrinks below 450 m.
        assertTrue(busDistances.last() <= 849.0 * 0.7)
        assertTrue(at(100.0).busStops.all { Geo.distance(timesSquare, it.position) <= 450.0 })

        val keys = (corner.stations + corner.busStops + corner.bullets).map { it.key }
        assertEquals(keys.size, keys.toSet().size)
    }

    @Test fun stationBadgesAreTheLinesOwnColoursWithBlackLettersOnYellow() {
        val platform = rail.stations.first { it.name == "Times Sq-42 St" }.coordinate
        val timesSq = TransitPlanner.scene(platform, 3_000.0, rail, null, RegionalTransit.EMPTY).stations.first()
        val q = timesSq.badges.first { it.text == "Q" }
        assertEquals(0xFFF6BC26.toInt(), q.color)
        assertTrue(q.darkText)
        val one = timesSq.badges.first { it.text == "1" }
        assertEquals(0xFFD82233.toInt(), one.color)
        assertFalse(one.darkText)
        // "7" and "7X" are one bullet to a rider.
        assertEquals(1, timesSq.badges.count { it.text == "7" })
        assertTrue(timesSq.description.startsWith("Times Sq-42 St station"))
        for (line in listOf("N", "Q", "R", "W")) assertTrue(line, TransitColors.usesDarkText(rail.officialColor(line)!!))
        for (line in listOf("A", "B", "1", "4", "7", "G", "J", "L", "SI")) assertFalse(line, TransitColors.usesDarkText(rail.officialColor(line)!!))
    }

    @Test fun nothingOfNewYorkDrawsBeforeItsFilesAreLoadedOrFarFromIt() {
        assertTrue(TransitPlanner.scene(timesSquare, 500.0, null, null, RegionalTransit.EMPTY).isEmpty)
        assertTrue(TransitPlanner.scene(orlando, 500.0, rail, buses, RegionalTransit.EMPTY).isEmpty)
        assertTrue(TransitPlanner.wantsMtaRail(timesSquare, 44_000.0))
        assertFalse(TransitPlanner.wantsMtaRail(timesSquare, 45_000.0))
        assertFalse(TransitPlanner.wantsMtaRail(orlando, 1_000.0))
        assertTrue(TransitPlanner.wantsMtaBuses(timesSquare, 1_799.0))
        assertFalse(TransitPlanner.wantsMtaBuses(timesSquare, 1_800.0))
    }

    private fun regional(): RegionalTransit {
        // Forty stations and forty bus stops marching north from Orlando, 100 m apart.
        fun stop(i: Int, mode: String) = TransitStop("lynx", "LYNX", "$mode$i", "Stop $i", orlando.latitude + i * 0.0009, orlando.longitude, mode, listOf("1", "2", "3"))
        return RegionalTransit(
            stations = (39 downTo 0).map { stop(it, "rail") },
            busStops = (39 downTo 0).map { stop(it, "bus") },
            lines = listOf(TransitPolyline("sunrail:SR:0", TransitColors.forMode("rail"), listOf(listOf(orlando, LatLng(28.6, -81.37))))),
        )
    }

    @Test fun elsewhereStationsNamesAndBusStopsFollowTheContract() {
        val data = regional()
        fun at(distance: Double) = TransitPlanner.scene(orlando, distance, null, null, data)

        assertSame(data.lines, at(250_000.0).regionalLines)
        assertTrue(at(250_001.0).regionalLines.isEmpty())
        assertTrue(at(60_001.0).stations.isEmpty())

        val region = at(60_000.0)
        assertEquals(24, region.stations.size)
        assertEquals((0 until 24).map { "station:lynx:rail$it" }, region.stations.map { it.key })
        assertTrue(region.stations.none { it.showsName })
        assertTrue(at(30_000.0).stations.none { it.showsName })
        assertTrue(at(29_999.0).stations.all { it.showsName })
        assertEquals("rail", region.stations[0].mode)
        assertEquals("Stop 0 station, LYNX, 1, 2, 3", region.stations[0].description)
        // Zoomed right in, stations within 1.5 km still show.
        assertEquals(15, at(500.0).stations.size)

        assertTrue(at(1_800.0).busStops.isEmpty())
        val street = at(1_799.0)
        assertEquals((0 until 13).map { "bus:lynx:bus$it" }, street.busStops.map { it.key })
        assertTrue(street.busStops.none { it.showsName })
        assertEquals(listOf("1", "2"), street.busStops[0].badges.map { it.text })
        val corner = at(849.0)
        assertEquals(6, corner.busStops.size)
        assertTrue(corner.busStops.all { it.showsName })
        assertEquals(5, at(100.0).busStops.size)
    }

    @Test fun anUnchangedSceneKeepsItsObjects() {
        val data = regional()
        val first = TransitPlanner.reuse(TransitScene.EMPTY, TransitPlanner.scene(orlando, 20_000.0, null, null, data))
        val nudged = LatLng(orlando.latitude + 0.00001, orlando.longitude)
        val second = TransitPlanner.reuse(first, TransitPlanner.scene(nudged, 20_000.0, null, null, data))
        assertSame(first, second)
        val closer = TransitPlanner.reuse(first, TransitPlanner.scene(orlando, 1_000.0, null, null, data))
        assertSame(first.regionalLines, closer.regionalLines)
        assertFalse(first.busStops == closer.busStops)
    }

    // MARK: The New York box, colours, visibility

    @Test fun theNewYorkBoxDecidesWhoseDataIsUsed() {
        assertTrue(TransitRegion.isWithinNYC(timesSquare))
        assertTrue(TransitRegion.isWithinNYC(LatLng(40.47, -74.28)))
        assertTrue(TransitRegion.isWithinNYC(LatLng(40.93, -73.68)))
        assertFalse(TransitRegion.isWithinNYC(LatLng(40.94, -73.9)))
        assertFalse(TransitRegion.isWithinNYC(LatLng(40.7, -73.67)))
        assertFalse(TransitRegion.isWithinNYC(orlando))
        assertFalse(TransitRegion.isWithinNYC(LatLng(34.05, -118.24)))
        // Newark: outside the five boroughs (so the database is asked) but still close enough to draw the subway.
        val newark = LatLng(40.7357, -74.30)
        assertFalse(TransitRegion.isWithinNYC(newark))
        assertTrue(TransitRegion.drawsSubwayLines(newark))
        assertFalse(TransitRegion.drawsSubwayLines(LatLng(41.11, -73.9)))
    }

    @Test fun linesUseTheAgencysColourElseAColourByMode() {
        assertEquals(0xFFFF6600.toInt(), TransitColors.line("FF6600", "tram"))
        assertEquals(0xFFFF6600.toInt(), TransitColors.line("#ff6600", "tram"))
        assertEquals(TransitColors.forMode("tram"), TransitColors.line(null, "tram"))
        assertEquals(TransitColors.forMode("ferry"), TransitColors.line("", "ferry"))
        assertEquals(TransitColors.forMode("metro"), TransitColors.line("purple", "metro"))
        assertEquals(TransitColors.forMode("rail"), TransitColors.line("12345", "rail"))
        assertEquals(TransitColors.forMode("rail"), TransitColors.forMode("monorail"))
        assertEquals(4, listOf("rail", "metro", "tram", "ferry").map { TransitColors.forMode(it) }.toSet().size)
        assertNull(TransitColors.parse("GGGGGG"))
    }

    @Test fun darkLinesAreLiftedOnTheDarkMapAndTheRestLeftAlone() {
        val statenIsland = 0xFF08179C.toInt()
        val black = 0xFF000000.toInt()
        assertTrue(TransitColors.luminance(TransitColors.legible(statenIsland, darkMap = true)) > 0.15)
        assertTrue(TransitColors.luminance(TransitColors.legible(black, darkMap = true)) > 0.15)
        assertEquals(statenIsland, TransitColors.legible(statenIsland, darkMap = false))
        assertTrue(TransitColors.luminance(TransitColors.legible(0xFFFFFFFF.toInt(), darkMap = false)) < 0.6)
        // Every other subway colour is the MTA's own on both maps.
        for (line in rail.lines.filter { it.id != "SI" }) {
            assertEquals(line.id, line.color, TransitColors.legible(line.color, darkMap = true))
            assertEquals(line.id, line.color, TransitColors.legible(line.color, darkMap = false))
        }
    }

    @Test fun theNetworkShowsOnlyWhileBrowsingTheTransitMap() {
        assertTrue(TransitOverlayVisibility(modeShowsTransit = true).drawsSystemwideTransit)
        assertFalse(TransitOverlayVisibility(modeShowsTransit = false).drawsSystemwideTransit)
        assertFalse(TransitOverlayVisibility(true, hasDirections = true).drawsSystemwideTransit)
        assertFalse(TransitOverlayVisibility(true, isNavigating = true).drawsSystemwideTransit)
        assertFalse(TransitOverlayVisibility(true, hasSelectedPlace = true).drawsSystemwideTransit)
        assertFalse(TransitOverlayVisibility(true, isBrowsingCategory = true).drawsSystemwideTransit)
    }

    // MARK: The loader

    /** A stand-in for Supabase that answers from memory and records what it was asked. */
    private inner class FakeDatabase {
        val urls = ArrayList<String>()
        val headers = ArrayList<Map<String, String>>()
        var online = true
        /** False fails only the `transit_lines` table. */
        var linesOnline = true
        var stops = stopsReply
        var lines = linesReply
        /** Answers a decoded URL itself, or null to fall back to [stops] and [lines]. */
        var answer: ((String) -> String?)? = null
        /** While set and incomplete, a request stays in flight. */
        var hold: CompletableDeferred<Unit>? = null
        /** A request that ignores cancellation while held, like a socket that has already been written to. */
        var uncancellable = false
        var inFlight = 0
        var mostInFlight = 0
        var allowed = true
        var clock = 1_000_000_000_000L
        /** Added to [clock]; a virtual-time test points it at its scheduler. */
        var elapsed: () -> Long = { 0L }
        val cacheDir: File by lazy { temp.newFolder() }

        /** By default unconfined, so a load finishes inside the call that started it. */
        fun directory(
            configured: Boolean = true,
            scope: CoroutineScope = CoroutineScope(Dispatchers.Unconfined),
            io: CoroutineDispatcher = Dispatchers.Unconfined,
        ) = TransitDirectory(
            baseUrl = if (configured) "https://example.supabase.co" else null,
            anonKey = "anon-key",
            fetch = { url, requestHeaders ->
                val decoded = URLDecoder.decode(url, "UTF-8")
                urls.add(decoded)
                headers.add(requestHeaders)
                inFlight++
                mostInFlight = maxOf(mostInFlight, inFlight)
                try {
                    hold?.let { held -> if (uncancellable) withContext(NonCancellable) { held.await() } else held.await() }
                    val isLines = "/transit_lines?" in url
                    if (!online || (isLines && !linesOnline)) throw IOException("no signal")
                    answer?.invoke(decoded) ?: if (isLines) lines else stops
                } finally {
                    inFlight--
                }
            },
            cacheDir = cacheDir,
            scope = scope,
            allowed = { allowed },
            now = { clock + elapsed() },
            io = io,
        )

        /** On the test's virtual clock: nothing runs until the test lets it, and timers cost no real time. */
        fun directory(test: TestScope): TransitDirectory {
            clock = System.currentTimeMillis()
            elapsed = { test.testScheduler.currentTime }
            return directory(scope = test.backgroundScope, io = StandardTestDispatcher(test.testScheduler))
        }
    }

    /** Lets [ms] of virtual time go by, running everything due up to and including its end. */
    private fun TestScope.pass(ms: Long) {
        advanceTimeBy(ms)
        runCurrent()
    }

    @Test fun aRegionIsAskedForOnceWithTheAnonKeyAndNoSignIn() {
        val db = FakeDatabase()
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)

        assertEquals(2, db.urls.size)
        val stopsUrl = db.urls.first { "/rest/v1/transit_stops?" in it }
        assertTrue(stopsUrl.startsWith("https://example.supabase.co/rest/v1/transit_stops?select=agency,agency_name,stop_id,name,latitude,longitude,mode,routes"))
        for (part in listOf("mode=neq.bus", "latitude=gte.28.0", "latitude=lt.29.0", "longitude=gte.-82.0", "longitude=lt.-81.0", "limit=1000")) {
            assertTrue(part, "&$part" in stopsUrl)
        }
        val linesUrl = db.urls.first { "/rest/v1/transit_lines?" in it }
        for (part in listOf("south=lte.29.0", "north=gte.28.0", "west=lte.-81.0", "east=gte.-82.0", "limit=200")) {
            assertTrue(part, "&$part" in linesUrl)
        }
        assertEquals(mapOf("apikey" to "anon-key", "Authorization" to "Bearer anon-key"), db.headers[0])

        assertEquals(listOf("sunrail:7", "lynx:12"), directory.state.value.stations.map { it.key })
        assertEquals(listOf("sunrail:SR:0", "hart:TECO:0"), directory.state.value.lines.map { it.key })
        assertEquals(TransitColors.forMode("rail"), directory.state.value.lines[0].color)
        assertEquals(0xFFFF6600.toInt(), directory.state.value.lines[1].color)
        assertTrue(directory.state.value.busStops.isEmpty())

        // Panning around inside the square, or coming back to it, asks for nothing more.
        directory.cameraChanged(LatLng(28.6, -81.5), 20_000.0, enabled = true)
        directory.cameraChanged(orlando, 300_000.0, enabled = true)
        assertTrue(directory.state.value.stations.isEmpty() && directory.state.value.lines.isEmpty())
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(2, directory.state.value.stations.size)
        assertEquals(2, db.urls.size)
    }

    @Test fun busStopsAreAskedForOnlyAtStreetZoomInSmallSquares() {
        val db = FakeDatabase()
        val directory = db.directory()
        directory.cameraChanged(orlando, 1_801.0, enabled = true)
        assertTrue(db.urls.none { "mode=eq.bus" in it })

        directory.cameraChanged(orlando, 1_800.0, enabled = true)
        // From this high the stops drawn reach past the square's edges, so its neighbours are
        // asked for too; the square under the camera goes first.
        val busUrl = db.urls.first { "mode=eq.bus" in it }
        val asked = db.urls.count { "mode=eq.bus" in it }
        assertTrue(asked > 1)
        for (part in listOf("latitude=gte.28.52", "latitude=lt.28.54", "longitude=gte.-81.38", "longitude=lt.-81.36", "limit=1000")) {
            assertTrue(part, "&$part" in busUrl)
        }
        assertEquals(2, directory.state.value.busStops.size)

        directory.cameraChanged(orlando, 5_000.0, enabled = true)
        assertTrue(directory.state.value.busStops.isEmpty())
        assertEquals(2, directory.state.value.stations.size)
        directory.cameraChanged(orlando, 900.0, enabled = true)
        assertEquals(2, directory.state.value.busStops.size)
        assertEquals(asked, db.urls.count { "mode=eq.bus" in it })
    }

    @Test fun nothingIsFetchedInNewYorkWhenHiddenWhenSwitchedOffOrUnconfigured() {
        val db = FakeDatabase()
        val directory = db.directory()
        directory.cameraChanged(timesSquare, 1_000.0, enabled = true)
        directory.cameraChanged(orlando, 1_000.0, enabled = false)
        db.allowed = false
        directory.cameraChanged(orlando, 1_000.0, enabled = true)
        db.directory(configured = false).cameraChanged(orlando, 1_000.0, enabled = true)
        assertTrue(db.urls.isEmpty())
        assertEquals(RegionalTransit.EMPTY, directory.state.value)
    }

    @Test fun theSwitchStopsRequestsButWhatIsHeldOrOnDiskKeepsDrawing() {
        val db = FakeDatabase()
        val directory = db.directory()
        directory.cameraChanged(orlando, 1_000.0, enabled = true)
        val drawn = directory.state.value
        assertEquals(2, drawn.stations.size)
        assertEquals(2, drawn.busStops.size)
        assertEquals(3, db.urls.size)

        // Switched off (a maintenance window, say): Orlando is in memory and stays on the map.
        db.allowed = false
        directory.cameraChanged(orlando, 1_000.0, enabled = true)
        assertSame(drawn, directory.state.value)
        // Somewhere never seen: nothing is sent for it, however often the camera reports.
        repeat(3) { directory.cameraChanged(tampa, 1_000.0, enabled = true) }
        directory.cameraChanged(orlando, 1_000.0, enabled = true)
        assertEquals(drawn, directory.state.value)
        assertEquals(3, db.urls.size)

        // A new launch with the switch still off draws Orlando from disk, even from an old copy.
        db.clock = System.currentTimeMillis() + 8L * 24 * 3600 * 1000
        val nextLaunch = db.directory()
        nextLaunch.cameraChanged(orlando, 1_000.0, enabled = true)
        assertEquals(drawn, nextLaunch.state.value)
        assertEquals(3, db.urls.size)

        // Back on: being off was not a failure, so there is no half-minute wait. The old copy is
        // refreshed and the square never seen is asked for at once.
        db.allowed = true
        nextLaunch.cameraChanged(orlando, 1_000.0, enabled = true)
        assertEquals(6, db.urls.size)
        nextLaunch.cameraChanged(tampa, 1_000.0, enabled = true)
        assertEquals(9, db.urls.size)
    }

    @Test fun aFailedSquareLeavesWhatIsDrawnAndIsRetriedAfterHalfAMinute() {
        val db = FakeDatabase()
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        val drawn = directory.state.value
        assertEquals(2, drawn.stations.size)

        // Tampa, with no signal: Orlando stays on the map and nothing throws.
        db.online = false
        directory.cameraChanged(tampa, 20_000.0, enabled = true)
        assertSame(drawn, directory.state.value)
        val attempts = db.urls.size
        assertEquals(4, attempts)

        // Every camera change in the next half minute leaves the failed square alone.
        db.clock += 29_000
        directory.cameraChanged(tampa, 20_000.0, enabled = true)
        assertEquals(attempts, db.urls.size)

        db.online = true
        db.stops = tampaStops
        db.clock += 2_000
        directory.cameraChanged(tampa, 20_000.0, enabled = true)
        assertEquals(listOf("hart:s1"), directory.state.value.stations.map { it.key })
    }

    @Test fun aSquareOnDiskIsFreeForAWeekAndStillDrawsWithNoSignalAfterThat() {
        val db = FakeDatabase()
        db.directory().cameraChanged(orlando, 1_000.0, enabled = true)
        assertEquals(3, db.urls.size)
        assertEquals(3, db.cacheDir.listFiles()!!.size)

        // A new launch within the week: drawn from disk, nothing asked.
        db.clock = System.currentTimeMillis() + 6L * 24 * 3600 * 1000
        val nextLaunch = db.directory()
        nextLaunch.cameraChanged(orlando, 1_000.0, enabled = true)
        assertEquals(3, db.urls.size)
        assertEquals(2, nextLaunch.state.value.stations.size)
        assertEquals(2, nextLaunch.state.value.lines.size)
        assertEquals(2, nextLaunch.state.value.busStops.size)

        // After a week it asks again; with no signal the old copy is still shown.
        db.clock = System.currentTimeMillis() + 8L * 24 * 3600 * 1000
        db.online = false
        val offline = db.directory()
        offline.cameraChanged(orlando, 1_000.0, enabled = true)
        assertEquals(6, db.urls.size)
        assertEquals(2, offline.state.value.stations.size)
        assertEquals(2, offline.state.value.busStops.size)

        // Two months on the copies are too old to show and are cleared out.
        db.clock = System.currentTimeMillis() + 61L * 24 * 3600 * 1000
        val muchLater = db.directory()
        muchLater.cameraChanged(orlando, 1_000.0, enabled = true)
        assertEquals(RegionalTransit.EMPTY, muchLater.state.value)
        assertEquals(0, db.cacheDir.listFiles()!!.size)
    }

    @Test fun anUnreadableReplyIsNeverCached() {
        val db = FakeDatabase()
        db.stops = """{"message":"Invalid API key"}"""
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        // The lines came back readable and are drawn; the stops did not and are not held anywhere.
        assertTrue(directory.state.value.stations.isEmpty())
        assertEquals(2, directory.state.value.lines.size)
        assertEquals(listOf("v2-lines-1.0_28_-82.json"), db.cacheDir.listFiles()!!.map { it.name })
    }

    @Test fun aLineCrossingTwoSquaresIsOneObjectByAgencyAndLineId() {
        val db = FakeDatabase()
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        val first = directory.state.value.lines
        directory.cameraChanged(LatLng(29.2, -81.3), 20_000.0, enabled = true)
        val second = directory.state.value.lines
        assertEquals(4, db.urls.size)
        assertEquals(first.map { it.key }, second.map { it.key })
        assertSame(first[0], second[0])
    }

    @Test fun onlyTwentyFourBusSquaresAreHeld() {
        val db = FakeDatabase()
        val directory = db.directory()
        repeat(26) { directory.cameraChanged(LatLng(28.01 + it * 0.02, -81.51), 1_000.0, enabled = true) }
        assertEquals(26, db.urls.count { "mode=eq.bus" in it })
        // The newest are still held; the first was let go and is read again (from disk, so still no request).
        directory.cameraChanged(LatLng(28.01 + 25 * 0.02, -81.51), 1_000.0, enabled = true)
        directory.cameraChanged(LatLng(28.01, -81.51), 1_000.0, enabled = true)
        assertEquals(26, db.urls.count { "mode=eq.bus" in it })
        assertEquals(2, directory.state.value.busStops.size)
    }

    @Test fun onlyTwelveRailSquaresAreHeldAndTheirLinesGoWithThem() {
        val db = FakeDatabase()
        val directory = db.directory()
        fun square(i: Int) = LatLng(28.5 + i, -81.4)
        repeat(14) { directory.cameraChanged(square(it), 20_000.0, enabled = true) }
        assertEquals(28, db.urls.size)
        // With the disk copies gone, only what is in memory can answer without a request.
        db.cacheDir.listFiles()!!.forEach { it.delete() }
        directory.cameraChanged(square(13), 20_000.0, enabled = true)
        directory.cameraChanged(square(2), 20_000.0, enabled = true)
        assertEquals(2, directory.state.value.stations.size)
        assertEquals(28, db.urls.size)
        directory.cameraChanged(square(0), 20_000.0, enabled = true)
        assertEquals(30, db.urls.size)
    }

    // MARK: Squares across an edge, and squares too big for one reply

    @Test fun coveringNamesEverySquareTheDrawRadiusReachesTheOneUnderTheCameraFirst() {
        val size = TransitNetwork.BUS_CELL_SIZE
        val centre = TransitNetwork.Cell.of(orlando, size)
        // The middle of a square, reaching no edge: that square alone.
        assertEquals(listOf(centre), TransitNetwork.Cell.covering(orlando, 700.0, size, 24))
        // 600 m short of the north and east edges with a 700 m reach: both neighbours, but not
        // the square across the corner, whose nearest point is 850 m off.
        val nearCorner = LatLng(28.53461, -81.366135)
        val reached = TransitNetwork.Cell.covering(nearCorner, 700.0, size, 24)
        assertEquals(centre, reached.first())
        assertEquals(setOf(centre, centre.copy(row = centre.row + 1), centre.copy(column = centre.column + 1)), reached.toSet())
        assertEquals(3, reached.size)
        // Washington, just west of 77 degrees west: the rail square to the east is in reach.
        assertEquals(
            listOf(TransitNetwork.Cell(38, -78, 1.0), TransitNetwork.Cell(38, -77, 1.0)),
            TransitNetwork.Cell.covering(LatLng(38.91, -77.0005), 1_500.0, 1.0, 12),
        )
        // Never more than the cap, and the nearest are the ones kept.
        val capped = TransitNetwork.Cell.covering(orlando, 20_000.0, size, 24)
        assertEquals(24, capped.size)
        assertEquals(centre, capped.first())
        assertTrue(capped.all { it.distance(orlando) < 6_000.0 })
        // The radii are the ones the scene draws within.
        assertEquals(1_500.0, TransitNetwork.stationRadius(1_000.0), 0.0)
        assertEquals(16_000.0, TransitNetwork.stationRadius(20_000.0), 0.0)
        assertEquals(450.0, TransitNetwork.busStopRadius(500.0), 0.0)
        assertEquals(700.0, TransitNetwork.busStopRadius(1_000.0), 1e-9)
    }

    private fun washingtonRow(id: String, longitude: Double, mode: String) =
        """[{"agency":"wmata","agency_name":"Metro","stop_id":"$id","name":"$id","latitude":38.91,"longitude":$longitude,"mode":"$mode"}]"""

    /** Washington straddles 77 degrees west, an edge of both grids; each side has its own stops. */
    private fun washington() = FakeDatabase().apply {
        answer = { url ->
            val east = "longitude=gte.-77.0&" in url
            when {
                "/transit_lines?" in url -> null
                "mode=eq.bus" in url -> if (east) washingtonRow("bus-east", -76.999, "bus") else washingtonRow("bus-west", -77.001, "bus")
                else -> if (east) washingtonRow("rail-east", -76.998, "metro") else washingtonRow("rail-west", -77.002, "metro")
            }
        }
    }

    @Test fun stopsJustAcrossASquaresEdgeAreLoadedAndDrawnWithTheSquareUnderTheCamera() {
        val db = washington()
        val directory = db.directory()
        // 43 m west of the edge, at street zoom: stations draw within 1.5 km and bus stops within 700 m.
        val west = LatLng(38.91, -77.0005)
        directory.cameraChanged(west, 1_000.0, enabled = true)
        // Two squares of each kind, each asked for once.
        assertEquals(6, db.urls.size)
        assertEquals(6, db.urls.toSet().size)
        assertEquals(listOf("wmata:rail-west", "wmata:rail-east"), directory.state.value.stations.map { it.key })
        assertEquals(listOf("wmata:bus-west", "wmata:bus-east"), directory.state.value.busStops.map { it.key })
        // Both squares answered with the same two lines: each is on the map once.
        assertEquals(listOf("sunrail:SR:0", "hart:TECO:0"), directory.state.value.lines.map { it.key })
        val scene = TransitPlanner.scene(west, 1_000.0, null, null, directory.state.value)
        assertEquals(setOf("station:wmata:rail-west", "station:wmata:rail-east"), scene.stations.map { it.key }.toSet())
        assertEquals(setOf("bus:wmata:bus-west", "bus:wmata:bus-east"), scene.busStops.map { it.key }.toSet())

        // Across the edge: the same squares, now held, are put together again with nothing asked.
        directory.cameraChanged(LatLng(38.91, -76.9995), 1_000.0, enabled = true)
        assertEquals(6, db.urls.size)
        assertEquals(listOf("wmata:rail-east", "wmata:rail-west"), directory.state.value.stations.map { it.key })
        assertEquals(listOf("wmata:bus-east", "wmata:bus-west"), directory.state.value.busStops.map { it.key })
        // Deep in the eastern bus square the western one is out of reach and off the map.
        directory.cameraChanged(LatLng(38.91, -76.99), 1_000.0, enabled = true)
        assertEquals(listOf("wmata:bus-east"), directory.state.value.busStops.map { it.key })
        assertEquals(6, db.urls.size)
    }

    @Test fun theSwitchStopsEveryNeighbouringSquaresRequestAndTheirDiskCopiesStillMerge() {
        val db = washington()
        val west = LatLng(38.91, -77.0005)
        db.allowed = false
        val off = db.directory()
        repeat(3) { off.cameraChanged(west, 1_000.0, enabled = true) }
        assertTrue(db.urls.isEmpty())
        assertEquals(RegionalTransit.EMPTY, off.state.value)

        db.allowed = true
        db.directory().cameraChanged(west, 1_000.0, enabled = true)
        assertEquals(6, db.urls.size)
        // Switched off on the next launch: both sides of the edge are drawn from disk.
        db.allowed = false
        val nextLaunch = db.directory()
        nextLaunch.cameraChanged(west, 1_000.0, enabled = true)
        assertEquals(6, db.urls.size)
        assertEquals(listOf("wmata:rail-west", "wmata:rail-east"), nextLaunch.state.value.stations.map { it.key })
        assertEquals(listOf("wmata:bus-west", "wmata:bus-east"), nextLaunch.state.value.busStops.map { it.key })
    }

    @Test fun oneNeighbourFailingDoesNotWithholdTheOtherAndOnlyItIsRetried() = runTest {
        val db = washington()
        val inner = db.answer!!
        var eastDown = true
        db.answer = { url -> if (eastDown && "longitude=gte.-77.0&" in url && "mode=eq.bus" in url) throw IOException("no signal") else inner(url) }
        val directory = db.directory(this)
        directory.cameraChanged(LatLng(38.91, -77.0005), 1_000.0, enabled = true)
        runCurrent()
        assertEquals(listOf("wmata:bus-west"), directory.state.value.busStops.map { it.key })
        assertEquals(6, db.urls.size)
        // Half a minute on, with the map standing still, the square that failed is asked for again; no other is.
        eastDown = false
        pass(TransitDirectory.RETRY_AFTER_MS)
        assertEquals(7, db.urls.size)
        assertTrue("mode=eq.bus" in db.urls.last() && "longitude=gte.-77.0&" in db.urls.last())
        assertEquals(listOf("wmata:bus-west", "wmata:bus-east"), directory.state.value.busStops.map { it.key })
    }

    @Test fun queriesAreOrderedByTheRowsLastingIdentity() {
        val cell = TransitNetwork.Cell.of(orlando, 1.0)
        assertTrue(("order" to "agency.asc,stop_id.asc") in TransitNetwork.stopsQuery(cell, buses = false))
        assertTrue(("order" to "agency.asc,stop_id.asc") in TransitNetwork.stopsQuery(cell, buses = true))
        assertTrue(("order" to "agency.asc,line_id.asc") in TransitNetwork.linesQuery(cell))
    }

    /** [count] stations numbered from [from], as one reply. */
    private fun stationsPage(from: Int, count: Int) = (from until from + count).joinToString(",", "[", "]") {
        """{"agency":"big","stop_id":"$it","name":"S$it","latitude":28.53,"longitude":-81.37,"mode":"tram"}"""
    }

    private fun offsetOf(url: String) = Regex("offset=(\\d+)").find(url)?.groupValues?.get(1)?.toInt() ?: 0

    @Test fun aFullReplyIsNotTakenForTheWholeSquareTheNextPageIsReadUntilAShortOne() {
        val db = FakeDatabase()
        db.clock = System.currentTimeMillis()
        // 2,003 stations in the square: two full pages and a short one.
        db.answer = { url ->
            if ("mode=neq.bus" in url) offsetOf(url).let { stationsPage(it, minOf(TransitNetwork.STOPS_LIMIT, 2_003 - it)) } else null
        }
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        val asked = db.urls.filter { "mode=neq.bus" in it }
        assertEquals(listOf(0, 1_000, 2_000), asked.map(::offsetOf))
        assertTrue(asked.all { "order=agency.asc,stop_id.asc" in it && "limit=1000" in it })
        assertFalse("offset=" in asked[0])
        assertEquals(2_003, directory.state.value.stations.size)
        assertEquals((0 until 2_003).map { "big:$it" }, directory.state.value.stations.map { it.key })
        // The lines fitted in one reply and were asked for once.
        assertEquals(1, db.urls.count { "/transit_lines?" in it })

        // All of it is on disk as one reply: the next launch draws every station and asks for nothing.
        val nextLaunch = db.directory()
        nextLaunch.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(2_003, nextLaunch.state.value.stations.size)
        assertEquals(4, db.urls.size)
        // Read in full, it is kept for the week like any other square.
        db.clock += 6L * 24 * 3600 * 1000
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(4, db.urls.size)
    }

    @Test fun aSquareExactlyOnePageLongIsCompleteOnceTheNextPageComesBackEmpty() {
        val db = FakeDatabase()
        db.clock = System.currentTimeMillis()
        db.answer = { url -> if ("mode=neq.bus" in url) stationsPage(offsetOf(url), if (offsetOf(url) == 0) 1_000 else 0) else null }
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(listOf(0, 1_000), db.urls.filter { "mode=neq.bus" in it }.map(::offsetOf))
        assertEquals(1_000, directory.state.value.stations.size)
        db.clock += 2L * 3600 * 1000
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(3, db.urls.size)
    }

    @Test fun aSquareStillCutOffAfterTheLastPageIsAskedForAgainWithinHoursNotKeptAWeek() {
        val db = FakeDatabase()
        db.clock = System.currentTimeMillis()
        // More stations than are ever read: every page comes back full.
        db.answer = { url -> if ("mode=neq.bus" in url) stationsPage(offsetOf(url), TransitNetwork.STOPS_LIMIT) else null }
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        fun stationRequests() = db.urls.count { "mode=neq.bus" in it }
        assertEquals(TransitNetwork.MAX_PAGES, stationRequests())
        assertEquals(5_000, directory.state.value.stations.size)

        // What was read is drawn, and for the next hour nothing more is asked.
        db.clock += 30L * 60 * 1000
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(TransitNetwork.MAX_PAGES, stationRequests())
        // A launch inside that hour draws the copy on disk without asking.
        val soon = db.directory()
        soon.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(5_000, soon.state.value.stations.size)
        assertEquals(TransitNetwork.MAX_PAGES, stationRequests())

        // Past the hour it is not taken for the whole square: asked for again, in memory and from disk.
        db.clock += 31L * 60 * 1000
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(2 * TransitNetwork.MAX_PAGES, stationRequests())
        db.clock += 61L * 60 * 1000
        db.online = false
        val later = db.directory()
        later.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(2 * TransitNetwork.MAX_PAGES + 1, stationRequests())
        // No signal: the cut-off copy is still better than an empty map.
        assertEquals(5_000, later.state.value.stations.size)
        // The lines were whole all along and were asked for once.
        assertEquals(1, db.urls.count { "/transit_lines?" in it })
    }

    // MARK: When requests are made

    @Test fun aFlingAsksForNothingAndASquareIsAskedForOnceTheCameraStaysInIt() = runTest {
        val db = FakeDatabase()
        val directory = db.directory(this)
        // 40 bus squares in 800 ms, all inside one rail square.
        repeat(40) {
            directory.cameraChanged(LatLng(28.01 + it * 0.02, -81.51), 1_000.0, enabled = true, settled = false)
            pass(20)
        }
        assertTrue(db.urls.none { "mode=eq.bus" in it })
        // The rail square was under the camera the whole time: asked for once, after 300 ms.
        assertEquals(2, db.urls.size)

        val rest = LatLng(28.01 + 39 * 0.02, -81.51)
        directory.cameraChanged(rest, 1_000.0, enabled = true, settled = false)
        pass(250)
        assertTrue(db.urls.none { "mode=eq.bus" in it })
        pass(60)
        assertEquals(1, db.urls.count { "mode=eq.bus" in it })
        assertEquals(2, directory.state.value.busStops.size)

        // A camera that has come to rest is served at once.
        directory.cameraChanged(LatLng(28.03, -81.51), 1_000.0, enabled = true, settled = true)
        runCurrent()
        assertEquals(2, db.urls.count { "mode=eq.bus" in it })
        assertEquals(4, db.urls.size)
    }

    @Test fun aReplyForASquareTheCameraLeftIsNeverShownAndAQueuedLoadNeverStarts() = runTest {
        val db = FakeDatabase()
        db.answer = { url -> tampaStops.takeIf { "latitude=gte.27.0" in url } }
        val directory = db.directory(this)
        val orlandoReply = CompletableDeferred<Unit>()
        db.hold = orlandoReply
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        runCurrent()
        assertEquals(2, db.inFlight)

        // On to Tampa while Orlando is still in flight. Orlando answers first, and late.
        val tampaReply = CompletableDeferred<Unit>()
        db.hold = tampaReply
        directory.cameraChanged(tampa, 20_000.0, enabled = true)
        runCurrent()
        orlandoReply.complete(Unit)
        runCurrent()
        assertEquals(RegionalTransit.EMPTY, directory.state.value)
        assertEquals(2, db.inFlight)
        tampaReply.complete(Unit)
        runCurrent()
        assertEquals(listOf("hart:s1"), directory.state.value.stations.map { it.key })
        assertEquals(4, db.urls.size)

        // A glance at Orlando and straight back, before its load got to run: nothing is sent.
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        directory.cameraChanged(tampa, 20_000.0, enabled = true)
        runCurrent()
        assertEquals(4, db.urls.size)
        assertEquals(listOf("hart:s1"), directory.state.value.stations.map { it.key })
    }

    @Test fun noMoreThanThreeRequestsAreEverInFlight() = runTest {
        val db = FakeDatabase()
        db.hold = CompletableDeferred()
        db.uncancellable = true
        val directory = db.directory(this)
        // Five squares in a row, each wanting two requests, none of which can be taken back.
        repeat(5) {
            directory.cameraChanged(LatLng(28.5 + it, -81.4), 20_000.0, enabled = true)
            runCurrent()
        }
        assertEquals(3, db.urls.size)
        assertEquals(3, db.inFlight)
        db.hold!!.complete(Unit)
        runCurrent()
        // The three that went out are finished with; only the square still wanted was asked for after them.
        assertEquals(5, db.urls.size)
        assertEquals(3, db.mostInFlight)
        assertTrue(db.urls.takeLast(2).all { "gte.32.0" in it })
        assertEquals(2, directory.state.value.stations.size)
    }

    @Test fun hidingTheOverlayCancelsWhatWasLoadingAndWhatWasWaitingToRetry() = runTest {
        val db = FakeDatabase()
        val directory = db.directory(this)
        val reply = CompletableDeferred<Unit>()
        db.hold = reply
        directory.cameraChanged(orlando, 1_000.0, enabled = true)
        runCurrent()
        assertEquals(3, db.inFlight)
        directory.cameraChanged(orlando, 1_000.0, enabled = false)
        runCurrent()
        assertEquals(0, db.inFlight)
        reply.complete(Unit)
        runCurrent()
        assertEquals(RegionalTransit.EMPTY, directory.state.value)

        // Shown and hidden again before the load got to run: its GET is never sent.
        db.hold = null
        directory.cameraChanged(orlando, 1_000.0, enabled = true)
        directory.cameraChanged(orlando, 1_000.0, enabled = false)
        runCurrent()
        assertEquals(3, db.urls.size)

        // A failed square waiting out its half minute is not retried once the overlay is gone.
        db.online = false
        directory.cameraChanged(orlando, 1_000.0, enabled = true)
        runCurrent()
        assertEquals(6, db.urls.size)
        directory.release()
        db.online = true
        pass(120_000)
        assertEquals(6, db.urls.size)
        assertEquals(RegionalTransit.EMPTY, directory.state.value)
    }

    @Test fun aFailedSquareIsRetriedWhenItsHalfMinuteEndsWithTheMapStandingStill() = runTest {
        val db = FakeDatabase()
        db.online = false
        val directory = db.directory(this)
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        runCurrent()
        assertEquals(2, db.urls.size)
        pass(29_000)
        assertEquals(2, db.urls.size)
        // Still no signal at the first retry; the one after that gets through. No camera change in between.
        pass(1_100)
        assertEquals(4, db.urls.size)
        assertEquals(RegionalTransit.EMPTY, directory.state.value)
        db.online = true
        pass(30_100)
        assertEquals(6, db.urls.size)
        assertEquals(2, directory.state.value.stations.size)
        assertEquals(2, directory.state.value.lines.size)
        // Loaded: the retrying stops.
        pass(120_000)
        assertEquals(6, db.urls.size)
    }

    @Test fun stationsAndLinesLoadIndependentlySoOneFailingDoesNotWithholdTheOther() = runTest {
        val db = FakeDatabase()
        db.linesOnline = false
        val directory = db.directory(this)
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        runCurrent()
        assertEquals(2, directory.state.value.stations.size)
        assertTrue(directory.state.value.lines.isEmpty())
        assertEquals(2, db.urls.size)

        // Only the half that failed is asked for again.
        db.linesOnline = true
        pass(30_100)
        assertEquals(3, db.urls.size)
        assertTrue("/transit_lines?" in db.urls.last())
        assertEquals(2, directory.state.value.lines.size)
        assertEquals(2, directory.state.value.stations.size)
    }

    @Test fun anOldCopyIsShownThenReplacedByTheNewGeometryOnceTheNetworkIsBack() = runTest {
        val db = FakeDatabase()
        db.directory(this).cameraChanged(orlando, 20_000.0, enabled = true)
        runCurrent()
        assertEquals(2, db.urls.size)

        // Eight days later, a new launch with no signal: the copy on disk is past its week.
        db.cacheDir.listFiles()!!.forEach { it.setLastModified(db.clock - 8L * 24 * 3600 * 1000) }
        db.online = false
        val directory = db.directory(this)
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        runCurrent()
        assertEquals(4, db.urls.size)
        val old = directory.state.value.lines.first { it.key == "sunrail:SR:0" }
        assertEquals(TransitColors.forMode("rail"), old.color)
        assertEquals(LatLng(28.5316, -81.3714), directory.state.value.stations.first { it.key == "sunrail:7" }.coordinate)

        // The agency has since recoloured and extended the line and moved the station.
        db.online = true
        db.lines = """[{"agency":"sunrail","line_id":"SR:0","name":"SunRail","color":"00AA00","mode":"rail",
            "path":[[-81.38,28.54],[-81.37,28.60],[-81.36,28.70]]}]"""
        db.stops = """[{"agency":"sunrail","agency_name":"SunRail","stop_id":"7","name":"Church Street",
            "latitude":28.5410,"longitude":-81.3806,"mode":"rail","routes":["SunRail"]}]"""
        pass(30_100)
        assertEquals(6, db.urls.size)
        val fresh = directory.state.value.lines.single()
        assertEquals("sunrail:SR:0", fresh.key)
        assertEquals(0xFF00AA00.toInt(), fresh.color)
        assertEquals(3, fresh.runs.single().size)
        assertEquals(LatLng(28.5410, -81.3806), directory.state.value.stations.single().coordinate)

        // Fresh now: nothing more is asked, and the next square over draws the same new line object.
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        pass(120_000)
        assertEquals(6, db.urls.size)
        directory.cameraChanged(LatLng(29.2, -81.3), 20_000.0, enabled = true)
        runCurrent()
        assertSame(fresh, directory.state.value.lines.single())
    }

    @Test fun aLineHeldByAnotherSquareIsReplacedThereTooWhenItChanges() {
        val db = FakeDatabase()
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        val first = directory.state.value.lines.first { it.key == "hart:TECO:0" }
        db.lines = """[{"agency":"hart","line_id":"TECO:0","name":"Streetcar","color":"0000FF","mode":"tram","path":[[-82.45,27.95],[-82.44,27.96]]}]"""
        directory.cameraChanged(LatLng(29.2, -81.3), 20_000.0, enabled = true)
        val changed = directory.state.value.lines.single()
        assertEquals(0xFF0000FF.toInt(), changed.color)
        // Back in the first square (still in memory, nothing asked): its copy of the line is the new one.
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(4, db.urls.size)
        assertSame(changed, directory.state.value.lines.first { it.key == "hart:TECO:0" })
        assertFalse(first == changed)
    }

    @Test fun anOlderCopyOnDiskNeverRollsBackALineRefreshedSince() {
        val db = FakeDatabase()
        db.clock = System.currentTimeMillis()
        val north = LatLng(29.2, -81.3)
        // Both squares are loaded once and their replies are on disk.
        db.directory().let {
            it.cameraChanged(orlando, 20_000.0, enabled = true)
            it.cameraChanged(north, 20_000.0, enabled = true)
        }
        val day = 24L * 3600 * 1000
        val files = db.cacheDir.listFiles()!!.filter { it.name.startsWith("v2-lines-") }
        assertEquals(2, files.size)
        // Orlando's copy is past its week; the square to the north has three days left on its own.
        files.first { "_28_" in it.name }.setLastModified(db.clock - 8 * day)
        files.first { "_29_" in it.name }.setLastModified(db.clock - 3 * day)

        // A new launch. The agency has recoloured the streetcar since, and Orlando is asked for again.
        db.lines = """[{"agency":"hart","line_id":"TECO:0","name":"Streetcar","color":"0000FF","mode":"tram","path":[[-82.45,27.95],[-82.44,27.96],[-82.43,27.97]]}]"""
        val directory = db.directory()
        val asked = db.urls.size
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals("only the stale lines square went to the network", asked + 1, db.urls.size)
        val refreshed = directory.state.value.lines.single { it.key == "hart:TECO:0" }
        assertEquals(0xFF0000FF.toInt(), refreshed.color)

        // The northern square comes from its three-day-old copy, which still has the old colour
        // and the old path. It must not undo the line Orlando has just been given.
        directory.cameraChanged(north, 20_000.0, enabled = true)
        assertEquals("drawn from disk, nothing asked", asked + 1, db.urls.size)
        assertSame(refreshed, directory.state.value.lines.first { it.key == "hart:TECO:0" })
        // A line only the old copy has is still drawn from it.
        assertTrue(directory.state.value.lines.any { it.key == "sunrail:SR:0" })
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertSame(refreshed, directory.state.value.lines.single())
        assertEquals(3, directory.state.value.lines.single().runs.single().size)
    }

    @Test fun aReplyWithRowsButNoneUsableIsAFailureNotAnEmptySquare() {
        // The parsers: a real empty list is an answer, rows that all fail to read are not.
        assertTrue(TransitNetwork.parseStops("[]").isEmpty())
        assertTrue(TransitNetwork.parseLines("[]").isEmpty())
        val brokenStops = """[{"agency":"lynx","name":"No id or position"},{"stop":7},"row"]"""
        val brokenLines = """[{"agency":"hart","line_id":"stub:0","path":[[-82.45,27.95]]},{"agency":"hart","line_id":"none:0"},{"line":1}]"""
        assertTrue(runCatching { TransitNetwork.parseStops(brokenStops) }.exceptionOrNull() is TransitNetwork.UnusableReply)
        assertTrue("lines with fewer than two points cannot be drawn", runCatching { TransitNetwork.parseLines(brokenLines) }.exceptionOrNull() is TransitNetwork.UnusableReply)
        // One good row among bad ones is still a square.
        assertEquals(2, TransitNetwork.parseStops(stopsReply).size)

        val db = FakeDatabase()
        db.clock = System.currentTimeMillis()
        db.stops = brokenStops
        db.lines = brokenLines
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(RegionalTransit.EMPTY, directory.state.value)
        assertEquals("nothing unreadable is kept as a square", 0, db.cacheDir.listFiles()!!.size)
        // It is a failed square: left alone for half a minute, then asked for again.
        val attempts = db.urls.size
        assertEquals(2, attempts)
        db.clock += 29_000
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(attempts, db.urls.size)
        db.stops = stopsReply
        db.lines = linesReply
        db.clock += 2_000
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(attempts + 2, db.urls.size)
        assertEquals(2, directory.state.value.stations.size)
        assertEquals(2, directory.state.value.lines.size)

        // With a good copy on disk past its week, a broken reply leaves that copy shown and untouched.
        val day = 24L * 3600 * 1000
        val copies = db.cacheDir.listFiles()!!.associate { it.name to it.readText() }
        assertEquals(2, copies.size)
        db.cacheDir.listFiles()!!.forEach { it.setLastModified(db.clock - 8 * day) }
        db.stops = brokenStops
        db.lines = brokenLines
        val nextLaunch = db.directory()
        nextLaunch.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(attempts + 4, db.urls.size)
        assertEquals(2, nextLaunch.state.value.stations.size)
        assertEquals(2, nextLaunch.state.value.lines.size)
        assertEquals(copies, db.cacheDir.listFiles()!!.associate { it.name to it.readText() })
        nextLaunch.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals("and the square is cooling down, not asked for on every frame", attempts + 4, db.urls.size)
    }

    @Test fun aRealEmptyReplyIsKeptAsAnEmptySquare() {
        val db = FakeDatabase()
        db.clock = System.currentTimeMillis()
        db.stops = "[]"
        db.lines = " [ ] "
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(RegionalTransit.EMPTY, directory.state.value)
        assertEquals(2, db.cacheDir.listFiles()!!.size)
        // Nothing here, and that is known: no retry, this launch or the next.
        db.clock += 60_000
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        db.directory().cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(2, db.urls.size)
    }

    @Test fun aPositionThatIsNotOnEarthIsNotAStopOrAPointOfALine() {
        assertTrue(TransitNetwork.isUsable(90.0, -180.0))
        assertTrue(TransitNetwork.isUsable(-90.0, 180.0))
        for ((lat, lng) in listOf(90.0001 to 0.0, -91.0 to 0.0, 0.0 to 180.5, 0.0 to -200.0, 2854.0 to -81.38, Double.NaN to 0.0, 0.0 to Double.POSITIVE_INFINITY)) {
            assertFalse("$lat, $lng", TransitNetwork.isUsable(lat, lng))
        }
        fun stop(id: String, lat: String, lng: String) = """{"agency":"lynx","stop_id":"$id","name":"Stop $id","latitude":$lat,"longitude":$lng,"mode":"bus"}"""
        // Rows off the Earth are skipped like any other malformed row; the good one is still a square.
        val mixed = "[${stop("1", "2854.0", "-81.38")},${stop("2", "28.54", "-81.38")},${stop("3", "28.54", "-181.0")},${stop("4", "-90.5", "10")},${stop("5", "1e999", "10")}]"
        assertEquals(listOf("lynx:2"), TransitNetwork.parseStops(mixed).map { it.key })
        // Rows, and not one of them a place: a broken reply, not an empty square.
        val offEarth = "[${stop("1", "2854.0", "-81.38")},${stop("3", "28.54", "-181.0")}]"
        assertTrue(runCatching { TransitNetwork.parseStops(offEarth) }.exceptionOrNull() is TransitNetwork.UnusableReply)

        fun line(id: String, path: String) = """{"agency":"hart","line_id":"$id","name":"L","mode":"tram","path":$path}"""
        // A bad point at an end is dropped from its line; a line left without two good points
        // in a row cannot be drawn.
        val lines = TransitNetwork.parseLines("[${line("a", "[[-82.45,279.5],[-82.45,27.95],[-82.43,27.97],[-182.44,27.96]]")},${line("b", "[[-82.45,27.95],[27.95,-182.45]]")}]")
        assertEquals(listOf("hart:a"), lines.map { it.key })
        assertEquals(listOf(listOf(LatLng(27.95, -82.45), LatLng(27.97, -82.43))), lines.single().runs)
        // A bad point in the middle cuts the line there. The points either side of it are never
        // joined: here each is left alone, so nothing of the line can be drawn.
        val holed = "[${line("a", "[[-82.45,27.95],[-82.45,279.5],[-182.44,27.96],[-82.43,27.97]]")}]"
        assertTrue(runCatching { TransitNetwork.parseLines(holed) }.exceptionOrNull() is TransitNetwork.UnusableReply)
        // With enough left either side it is two stretches; a pair that is not a pair cuts it too.
        val twoRuns = TransitNetwork.parseLines("[${line("a", "[[-82.45,27.95],[-82.44,27.96],[-82.43],[-82.42,27.98],[-82.41,27.99],[-82.40,28.00],[-82.39,95.0],[-82.38,28.02]]")}]")
        assertEquals(
            listOf(
                listOf(LatLng(27.95, -82.45), LatLng(27.96, -82.44)),
                listOf(LatLng(27.98, -82.42), LatLng(27.99, -82.41), LatLng(28.00, -82.40)),
            ),
            twoRuns.single().runs,
        )
        // Latitude and longitude the wrong way round, for every point: nothing to draw.
        val swapped = "[${line("a", "[[27.95,-182.45],[27.96,-182.44]]")},${line("b", "[[27.95,95.0],[27.96,96.0]]")}]"
        assertTrue(runCatching { TransitNetwork.parseLines(swapped) }.exceptionOrNull() is TransitNetwork.UnusableReply)

        // A good copy on disk, past its week. The database now answers with rows that are all
        // off the Earth: the copy stays on screen and on disk, and the square cools down.
        val db = FakeDatabase()
        db.clock = System.currentTimeMillis()
        db.directory().cameraChanged(orlando, 20_000.0, enabled = true)
        val copies = db.cacheDir.listFiles()!!.associate { it.name to it.readText() }
        assertEquals(2, copies.size)
        db.cacheDir.listFiles()!!.forEach { it.setLastModified(db.clock - 8L * 24 * 3600 * 1000) }
        db.stops = offEarth.replace("\"mode\":\"bus\"", "\"mode\":\"rail\"")
        db.lines = swapped
        val nextLaunch = db.directory()
        nextLaunch.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals("it did ask", 4, db.urls.size)
        assertEquals(2, nextLaunch.state.value.stations.size)
        assertEquals(2, nextLaunch.state.value.lines.size)
        assertEquals("the good copy is not overwritten", copies, db.cacheDir.listFiles()!!.associate { it.name to it.readText() })
        nextLaunch.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals("a failed square, cooling down", 4, db.urls.size)

        // And with nothing on disk it is no square at all: nothing drawn, nothing kept.
        val fresh = FakeDatabase()
        fresh.stops = db.stops
        fresh.lines = swapped
        val first = fresh.directory()
        first.cameraChanged(orlando, 20_000.0, enabled = true)
        assertEquals(RegionalTransit.EMPTY, first.state.value)
        assertEquals(0, fresh.cacheDir.listFiles()!!.size)
    }

    // MARK: Where New York's data meets the database's

    private fun north(metres: Double, east: Double = 0.0) =
        LatLng(timesSquare.latitude + metres / 111_320.0, timesSquare.longitude + east / (111_320.0 * Math.cos(Math.toRadians(timesSquare.latitude))))

    private fun regionalBus(id: String, name: String, position: LatLng) =
        TransitStop("njt", "NJ Transit", id, name, position.latitude, position.longitude, "bus", listOf("1"))

    @Test fun aStopBothSourcesCarryIsCountedOnceBeforeTheCapSoANearerStopKeepsItsPlace() {
        // 1,000 m up: 14 bus stops at most, within 700 m.
        val limit = TransitNetwork.busStopLimit(1_000.0)
        assertEquals(14, limit)
        // New York's file has one stop here, 120 m out. The database has its own row for it,
        // 25 m nearer the middle of the map, thirteen stops nearer still, and one more at 100 m.
        val mta = MtaBuses(listOf(MtaBusStop("A", "Main St/1 Av", north(120.0), listOf("M1"))))
        val regional = RegionalTransit(
            busStops = (1..13).map { regionalBus("u$it", "Stop $it", north(it * 7.0)) } +
                regionalBus("dupA", "MAIN ST/1 AV", north(95.0)) +
                regionalBus("near", "Elm St", north(100.0)),
        )
        val scene = TransitPlanner.scene(timesSquare, 1_000.0, null, mta, regional)
        // A is one stop, as near as the nearer of its two records (95 m), which is nearer than
        // "Elm St". Struck out for having a twin while the twin was left out by the cap, A
        // would not be on the map at all. It is drawn once, as New York's record.
        assertEquals((1..13).map { "bus:njt:u$it" } + "mtabus:A", scene.busStops.map { it.key })
        assertEquals(limit, scene.busStops.size)
        assertTrue("the repeat is not drawn beside A", scene.busStops.none { it.key == "bus:njt:dupA" })

        // A stop nearer than both of A's records keeps its place. Cut to 14 before the repeat
        // was found, the database's list would have ended on its copy of A instead.
        val nearer = regional.copy(busStops = regional.busStops.dropLast(1) + regionalBus("near", "Elm St", north(93.0)))
        val crowded = TransitPlanner.scene(timesSquare, 1_000.0, null, mta, nearer)
        assertEquals((1..13).map { "bus:njt:u$it" } + "bus:njt:near", crowded.busStops.map { it.key })
        assertTrue(crowded.busStops.none { it.key == "bus:njt:dupA" || it.key == "mtabus:A" })

        // With room for all, A is drawn once, as New York's record.
        val roomy = TransitPlanner.scene(timesSquare, 1_000.0, null, mta, regional.copy(busStops = regional.busStops.drop(5)))
        assertEquals(10, roomy.busStops.size)
        assertEquals("mtabus:A", roomy.busStops.last().key)
        assertTrue(roomy.busStops.none { it.key == "bus:njt:dupA" })

        // The stations go through the same merge: a row for a station New York already draws adds nothing.
        fun station(id: String, name: String, position: LatLng) = TransitStop("njt", "NJ Transit", id, name, position.latitude, position.longitude, "rail")
        val nearestSubway = rail.stations.minBy { Geo.distance(timesSquare, it.coordinate) }
        val alone = TransitPlanner.scene(timesSquare, 800.0, rail, null, RegionalTransit.EMPTY).stations
        val withRepeat = TransitPlanner.scene(
            timesSquare, 800.0, rail, null,
            RegionalTransit(stations = listOf(station("dup", nearestSubway.name, nearestSubway.coordinate))),
        ).stations
        assertEquals("a row for a station New York already draws changes nothing", alone, withRepeat)
    }

    private fun candidate(key: String, name: String, metresNorth: Double) = north(metresNorth).let { position ->
        TransitPlanner.Candidate(key, name, position, Geo.distance(timesSquare, position)) {
            TransitDot(key, TransitDotKind.REGIONAL_STATION, position, name, showsName = true)
        }
    }

    @Test fun aSharedStationWhoseNearerRecordIsInsideTheCapIsDrawnOnceNotStruckOutTwice() {
        // Subway: two stations, both within the subway's own cap of two. The second, "Shared",
        // is 120 m out. The database has its own row for it at 100 m, and two more stations
        // at 50 m and 110 m. Three markers in all.
        val subway = listOf(candidate("subway:s1", "First", 10.0), candidate("subway:s2", "Shared", 120.0))
        val regional = listOf(candidate("station:r1", "Other", 50.0), candidate("station:twin", "SHARED", 100.0), candidate("station:r2", "Farther", 110.0))
        val three = TransitPlanner.unique(subway, regional, limit = 3, firstLimit = 2)
        // The database's row was struck out as a repeat, and the subway's record then fell
        // outside the shared cap behind "Farther": the station was on the map as neither.
        assertEquals(listOf("subway:s1", "station:r1", "subway:s2"), three.map { it.key })
        assertEquals("one marker for the pair", 1, three.count { it.name.equals("Shared", ignoreCase = true) })

        // With room for both neighbours it is still one marker, and the list is nearest first.
        val four = TransitPlanner.unique(subway, regional, limit = 4, firstLimit = 2)
        assertEquals(listOf("subway:s1", "station:r1", "station:r2", "subway:s2"), four.map { it.key })
        // The cap still holds when both records are past it.
        val two = TransitPlanner.unique(subway, regional, limit = 2, firstLimit = 2)
        assertEquals(listOf("subway:s1", "station:r1"), two.map { it.key })

        // Through the planner, with the real caps: 23 regional stations nearer than everything
        // else fill all but one place; the pair's regional record is nearer than the 24th.
        val shared = com.kovamaps.android.data.transit.SubwayStation("s", "Shared", north(300.0), listOf("1"))
        fun station(id: String, name: String, metres: Double) = north(metres).let { TransitStop("njt", "NJ Transit", id, name, it.latitude, it.longitude, "rail") }
        val scene = TransitPlanner.scene(
            timesSquare, 800.0, MtaRail(emptyList(), listOf(shared), emptyList()), null,
            RegionalTransit(stations = (1..23).map { station("f$it", "Filler $it", it * 10.0) } + station("twin", "SHARED", 280.0) + station("far", "Farther", 290.0)),
        )
        assertEquals(TransitNetwork.MAX_STATIONS_DRAWN, scene.stations.size)
        assertEquals(listOf("subway:s"), scene.stations.filter { it.name.equals("Shared", ignoreCase = true) }.map { it.key })
        assertTrue(scene.stations.none { it.key == "station:njt:far" })
    }

    @Test fun aSubwayStopLeftOutByItsOwnCapCannotClaimATwinFromOneThatIsKept() {
        // Two subway records called "Hub" 25 m apart; the subway's cap keeps only the nearer.
        // The database's "Hub" sits between them, 18 m from the kept one and 7 m from the other.
        val subway = listOf(candidate("subway:kept", "Hub", 100.0), candidate("subway:left-out", "Hub", 125.0))
        val regional = listOf(candidate("station:hub", "HUB", 118.0))
        // Paired with the nearer record, the one left out, the database's row was drawn as an
        // ordinary station right beside the kept one: two markers for one station.
        assertEquals(listOf("subway:kept"), TransitPlanner.unique(subway, regional, limit = 5, firstLimit = 1).map { it.key })
        // A left-out record's own twin, with no kept record near, is still an ordinary station.
        val apart = listOf(candidate("subway:kept", "Hub", 100.0), candidate("subway:left-out", "Depot", 200.0))
        assertEquals(
            listOf("subway:kept", "station:depot"),
            TransitPlanner.unique(apart, listOf(candidate("station:depot", "DEPOT", 205.0)), limit = 5, firstLimit = 1).map { it.key },
        )
        // The same holds for two records with one marker key.
        assertEquals(
            listOf("k"),
            TransitPlanner.unique(listOf(candidate("k", "A", 10.0), candidate("k2", "B", 20.0)), listOf(candidate("k", "C", 15.0)), limit = 5, firstLimit = 1).map { it.key },
        )
    }

    @Test fun aMalformedPointCostsTheLineThatPointAndNotTheWholeLine() {
        fun line(id: String, path: String) = """{"agency":"hart","line_id":"$id","name":"L","mode":"tram","path":$path}"""
        // Among good points: a null, a pair with a word for a number, a bare word, an object, a
        // bare number, a pair holding a null, and a pair of numbers written as text.
        val messy = """[[-82.45,27.95],[-82.44,27.96],null,[-82.43,27.97],[-82.42,27.98],[-82.41,"x"],"oops",[-82.40,28.00],[-82.39,28.01],
            {"lng":-82.38},7,[-82.37,28.03],[-82.36,28.04],[null,28.05],["-82.35","28.06"],[-82.34,28.07]]"""
        val lines = TransitNetwork.parseLines("[${line("messy", messy)},${line("clean", "[[-82.45,27.95],[-82.44,27.96]]")}]")
        assertEquals("the line with bad points is still there", listOf("hart:messy", "hart:clean"), lines.map { it.key })
        // Each bad element ends a stretch; the points either side of it are never joined.
        assertEquals(
            listOf(
                listOf(LatLng(27.95, -82.45), LatLng(27.96, -82.44)),
                listOf(LatLng(27.97, -82.43), LatLng(27.98, -82.42)),
                listOf(LatLng(28.00, -82.40), LatLng(28.01, -82.39)),
                listOf(LatLng(28.03, -82.37), LatLng(28.04, -82.36)),
            ),
            lines.first().runs,
        )
        // Extra numbers after the first two (an elevation) do not make a point malformed.
        assertEquals(listOf(listOf(LatLng(27.95, -82.45), LatLng(27.96, -82.44))), TransitNetwork.parseLines("[${line("z", "[[-82.45,27.95,3.0],[-82.44,27.96,4.5]]")}]").single().runs)
        // Nothing but malformed points is still a line that cannot be drawn.
        assertTrue(runCatching { TransitNetwork.parseLines("[${line("bad", """[null,"a",[1],[-82.45,27.95]]""")}]") }.exceptionOrNull() is TransitNetwork.UnusableReply)
        // And the line survives the cache: written out and read back, the stretches are the same.
        val json = kotlinx.serialization.json.Json { ignoreUnknownKeys = true }
        val again = json.decodeFromString(com.kovamaps.android.data.transit.TransitLine.serializer(), json.encodeToString(com.kovamaps.android.data.transit.TransitLine.serializer(), lines.first()))
        assertEquals(lines.first().runs, again.runs)
    }

    @Test fun oneStopStandsForOneRepeatSoTwoPlatformsNearItAreNotBothTakenForIt() {
        // New York's file: one stop called "Bus Terminal". The database: two platforms of that
        // name, 10 m and 20 m from it. The nearer is the same stop; the farther is another platform.
        val mta = MtaBuses(listOf(MtaBusStop("T", "Bus Terminal", north(50.0), listOf("M1"))))
        val regional = RegionalTransit(
            busStops = listOf(
                regionalBus("p2", "Bus Terminal", north(50.0, 20.0)),
                regionalBus("p1", "BUS TERMINAL", north(50.0, 10.0)),
            ),
        )
        val scene = TransitPlanner.scene(timesSquare, 800.0, null, mta, regional)
        assertEquals(setOf("mtabus:T", "bus:njt:p2"), scene.busStops.map { it.key }.toSet())

        // Two of New York's stops, two of the database's, in a row 12 m apart: each of ours
        // pairs with one of theirs, the closest pairs first, and none is left over or lost.
        val pairs = TransitPlanner.scene(
            timesSquare, 800.0, null,
            MtaBuses(listOf(MtaBusStop("a", "Gate", north(60.0, 0.0), emptyList()), MtaBusStop("b", "Gate", north(60.0, 24.0), emptyList()))),
            RegionalTransit(busStops = listOf(regionalBus("x", "Gate", north(60.0, 12.0)), regionalBus("y", "Gate", north(60.0, 30.0)))),
        )
        // b-y are 6 m apart and pair first; a then takes x, 12 m away, though x is also within reach of b.
        assertEquals(setOf("mtabus:a", "mtabus:b"), pairs.busStops.map { it.key }.toSet())

        // Three platforms round one stop: one is the stop, two are drawn.
        val three = TransitPlanner.scene(
            timesSquare, 800.0, null, mta,
            RegionalTransit(busStops = (1..3).map { regionalBus("p$it", "Bus Terminal", north(50.0, it * 8.0)) }),
        )
        assertEquals(setOf("mtabus:T", "bus:njt:p2", "bus:njt:p3"), three.busStops.map { it.key }.toSet())
    }

    @Test fun onlyAStopBothSourcesCarryIsDrawnOnceAndTheFirstSourcesRecordWins() {
        val center = timesSquare
        fun at(metresNorth: Double, metresEast: Double = 0.0) =
            LatLng(center.latitude + metresNorth / 111_320.0, center.longitude + metresEast / (111_320.0 * Math.cos(Math.toRadians(center.latitude))))
        fun dot(key: String, name: String, position: LatLng) = TransitDot(key, TransitDotKind.BUS_STOP, position, name, showsName = true)

        // One feed's own stops: the two sides of one street share a name 20 m apart, and so do
        // two unnamed stops. Neither pair is a repeat.
        val mta = listOf(
            dot("mtabus:1", "W 42 St/7 Av", at(100.0)),
            dot("mtabus:2", "W 42 St/7 Av", at(100.0, 20.0)),
            dot("mtabus:3", "Broadway/W 44 St", at(300.0)),
            dot("mtabus:4", "", at(400.0)),
            dot("mtabus:5", "", at(400.0, 10.0)),
        )
        val regional = listOf(
            // The database's own row for mtabus:3, a little nearer the middle of the map.
            dot("bus:njt:9", "BROADWAY/W 44 ST", at(285.0)),
            // The same name as an MTA stop, but a block away: another stop.
            dot("bus:njt:10", "W 42 St/7 Av", at(100.0, 200.0)),
            // Two of the database's own, same name, 15 m apart.
            dot("bus:njt:11", "Port Authority", at(50.0)),
            dot("bus:njt:12", "Port Authority", at(50.0, 15.0)),
            dot("bus:njt:13", "", at(400.0, 5.0)),
        )
        val all = TransitPlanner.merged(mta, regional, center, 20)
        assertEquals(
            "every stop but the one both feeds carry",
            setOf("mtabus:1", "mtabus:2", "mtabus:3", "mtabus:4", "mtabus:5", "bus:njt:10", "bus:njt:11", "bus:njt:12", "bus:njt:13"),
            all.map { it.key }.toSet(),
        )
        assertEquals(9, all.size)
        val distances = all.map { Geo.distance(center, it.position) }
        assertEquals("nearest first", distances.sorted(), distances)
        // The shared stop is the first source's record, though the second's copy sat nearer.
        assertTrue(all.none { it.key == "bus:njt:9" })
        assertEquals("Broadway/W 44 St", all.single { it.key == "mtabus:3" }.name)

        // The cap is filled nearest-first from what is left after the repeat is gone.
        val capped = TransitPlanner.merged(mta, regional, center, 5)
        assertEquals(listOf("bus:njt:11", "bus:njt:12", "mtabus:1", "mtabus:2", "bus:njt:10"), capped.map { it.key })
        // A repeat that would have been inside the cap does not cost a place in it.
        val four = TransitPlanner.merged(mta.drop(2), regional.take(1) + regional.drop(4), center, 3)
        assertEquals(listOf("mtabus:3", "mtabus:4", "bus:njt:13"), four.map { it.key })
        // The same key in both is the same stop, whatever it is called.
        val sameKey = TransitPlanner.merged(listOf(dot("k", "Ours", at(500.0))), listOf(dot("k", "Theirs", at(10.0))), center, 5)
        assertEquals(listOf("Ours"), sameKey.map { it.name })
    }

    @Test fun aLineWithABadPointInItsMiddleIsDrawnAsTwoStretchesWithNoSegmentAcrossTheGap() = runTest {
        val db = FakeDatabase()
        // Six points up SunRail's line; the third is not a place on Earth.
        db.lines = """[{"agency":"sunrail","line_id":"SR:0","name":"SunRail","mode":"rail",
            "path":[[-81.38,28.54],[-81.38,28.55],[-81.38,2856.0],[-81.38,28.57],[-81.38,28.58],[-81.38,28.59]]}]"""
        val directory = db.directory(this)
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        runCurrent()
        val scene = TransitPlanner.scene(orlando, 20_000.0, null, null, directory.state.value)
        val line = scene.regionalLines.single()
        assertEquals("sunrail:SR:0", line.key)
        assertEquals(
            listOf(
                listOf(LatLng(28.54, -81.38), LatLng(28.55, -81.38)),
                listOf(LatLng(28.57, -81.38), LatLng(28.58, -81.38), LatLng(28.59, -81.38)),
            ),
            line.runs,
        )
        // Every segment drawn joins two points that were neighbours in the path: none spans
        // the 2.2 km the bad point left open.
        val segments = line.runs.flatMap { it.zipWithNext() }
        assertEquals(3, segments.size)
        assertTrue(segments.all { (a, b) -> Geo.distance(a, b) < 1_200.0 })
        assertTrue(segments.none { (a, b) -> a == LatLng(28.55, -81.38) && b == LatLng(28.57, -81.38) })
    }

    @Test fun aStationBothSourcesCarryIsStillDrawnWhenTheSubwaysOwnCapLeavesItsSubwayRecordOut() {
        val cap = TransitNetwork.MAX_SUBWAY_STATIONS_DRAWN
        // One more subway station than New York's own cap allows, marching north 30 m apart...
        val stations = (1..cap + 1).map { com.kovamaps.android.data.transit.SubwayStation("s$it", "Station $it", north(it * 30.0), listOf("1")) }
        val crowded = MtaRail(emptyList(), stations, emptyList())
        fun twin(i: Int) = TransitStop("njt", "NJ Transit", "twin$i", "STATION $i", north(i * 30.0 + 5.0).latitude, north(i * 30.0 + 5.0).longitude, "rail")
        // ...and the database's own rows for the nearest of them and for the one past the cap.
        val regional = RegionalTransit(stations = listOf(twin(1), twin(cap + 1)))
        val scene = TransitPlanner.scene(timesSquare, 800.0, crowded, null, regional)

        assertEquals((1..cap).map { "subway:s$it" }, scene.stations.filter { it.kind == TransitDotKind.SUBWAY_STATION }.map { it.key })
        // The farthest station's subway record lost its place to the cap. Its other record
        // must not go with it: the station is on the map, once.
        assertEquals(listOf("station:njt:twin${cap + 1}"), scene.stations.filter { it.kind == TransitDotKind.REGIONAL_STATION }.map { it.key })
        assertEquals(1, scene.stations.count { it.name.equals("Station ${cap + 1}", ignoreCase = true) })
        // A station whose subway record is drawn is still drawn once, as that record.
        assertEquals(1, scene.stations.count { it.name.equals("Station 1", ignoreCase = true) })
        assertEquals(cap + 1, scene.stations.size)
        val distances = scene.stations.map { Geo.distance(timesSquare, it.position) }
        assertEquals(distances.sorted(), distances)

        // The shared cap still holds: with it full of nearer stops the twin gets no place either.
        val fillers = (1..TransitNetwork.MAX_STATIONS_DRAWN).map { TransitStop("njt", "NJ Transit", "f$it", "Filler $it", north(it * 2.0, 40.0).latitude, north(it * 2.0, 40.0).longitude, "rail") }
        val full = TransitPlanner.scene(timesSquare, 800.0, crowded, null, RegionalTransit(stations = fillers + twin(cap + 1)))
        assertEquals(TransitNetwork.MAX_STATIONS_DRAWN, full.stations.size)
        assertTrue(full.stations.none { it.key == "station:njt:twin${cap + 1}" })
    }

    @Test fun nearNewYorksEdgeTheTwoSourcesShareOneCapNearestFirstWithNoStopTwice() {
        val nearestSubway = rail.stations.minBy { Geo.distance(timesSquare, it.coordinate) }
        fun stop(i: Int, mode: String) = TransitStop("njt", "NJ Transit", "$mode$i", "Stop $i", timesSquare.latitude + i * 0.0003, timesSquare.longitude, mode, listOf("1"))
        val both = RegionalTransit(
            // 30 stations and 30 bus stops marching north from the middle of the map, 33 m apart,
            // and the database's own row for the subway station nearest it.
            stations = (0 until 30).map { stop(it, "rail") } +
                TransitStop("njt", "NJ Transit", "dup", nearestSubway.name.uppercase(), nearestSubway.coordinate.latitude, nearestSubway.coordinate.longitude, "rail"),
            busStops = (0 until 30).map { stop(it, "bus") },
        )
        val scene = TransitPlanner.scene(timesSquare, 800.0, rail, buses, both)

        assertEquals(TransitNetwork.MAX_STATIONS_DRAWN, scene.stations.size)
        assertTrue(scene.stations.any { it.kind == TransitDotKind.SUBWAY_STATION })
        assertTrue(scene.stations.any { it.kind == TransitDotKind.REGIONAL_STATION })
        val stationDistances = scene.stations.map { Geo.distance(timesSquare, it.position) }
        assertEquals(stationDistances.sorted(), stationDistances)
        assertEquals(scene.stations.size, scene.stations.map { it.key }.toSet().size)
        // The station both sources carry is drawn once, as the subway station it is.
        assertEquals(1, scene.stations.count { it.name.equals(nearestSubway.name, ignoreCase = true) && Geo.distance(it.position, nearestSubway.coordinate) < 30 })
        assertTrue(scene.stations.none { it.key == "station:njt:dup" })

        assertEquals(TransitNetwork.busStopLimit(800.0), scene.busStops.size)
        assertTrue(scene.busStops.any { it.key.startsWith("mtabus:") })
        assertTrue(scene.busStops.any { it.key.startsWith("bus:") })
        val busDistances = scene.busStops.map { Geo.distance(timesSquare, it.position) }
        assertEquals(busDistances.sorted(), busDistances)

        // One source on its own is handed through untouched.
        val dots = scene.stations
        assertSame(dots, TransitPlanner.merged(dots, emptyList(), timesSquare, 24))
        assertSame(dots, TransitPlanner.merged(emptyList(), dots, timesSquare, 24))
        assertEquals(dots.take(5), TransitPlanner.merged(dots, dots, timesSquare, 5))
    }

    @Test fun roundelsSayWhichTrainsTheyAre() {
        val bullets = TransitPlanner.scene(timesSquare, 10_000.0, rail, null, RegionalTransit.EMPTY).bullets
        assertTrue(bullets.isNotEmpty())
        for (dot in bullets) {
            val lines = dot.badges.joinToString(", ") { it.text }
            assertEquals(lines + if (dot.badges.size == 1) " train" else " trains", dot.description)
        }
    }

    @Test fun markerTextFollowsTheFontScaleUpToOneAndAHalf() {
        assertEquals(1f, TransitMarkerIcons.textScale(1f))
        assertEquals(1.3f, TransitMarkerIcons.textScale(1.3f))
        assertEquals(1.5f, TransitMarkerIcons.textScale(2f))
        // Smaller system text does not shrink markers below their designed size.
        assertEquals(1f, TransitMarkerIcons.textScale(0.85f))
        assertEquals(1f, TransitMarkerIcons.textScale(Float.NaN))
    }

    // MARK: The repository and the overlay's state

    @Test fun switchedOffTheRepositoryStillDrawsNewYorkAndWhatIsCachedButSendsNothing() {
        val db = FakeDatabase()
        db.directory().cameraChanged(orlando, 1_000.0, enabled = true)
        assertEquals(3, db.urls.size)

        // A new launch, switched off from the start.
        db.allowed = false
        val store = MtaTransitStore({ assetFile(it.removePrefix("transit/")).inputStream() }, CoroutineScope(Dispatchers.Unconfined))
        val repository = TransitRepository(store, db.directory())
        assertSame(TransitScene.EMPTY, repository.scene(orlando, 1_000.0, visible = false))

        // New York ships inside the app: it needs no request, so the switch does not touch it.
        repository.scene(timesSquare, 1_000.0, visible = true)
        runBlocking { withTimeout(30_000) { store.rail.first { it != null }; store.buses.first { it != null } } }
        val newYork = repository.scene(timesSquare, 1_000.0, visible = true)
        assertEquals(29, newYork.subwayLines.size)
        assertTrue(newYork.stations.isNotEmpty() && newYork.busStops.isNotEmpty() && newYork.bullets.isNotEmpty())

        // Orlando was looked at before: drawn from disk.
        val cached = repository.scene(orlando, 1_000.0, visible = true)
        assertEquals(2, cached.regionalLines.size)
        assertEquals(2, cached.stations.size)
        assertEquals(2, cached.busStops.size)
        assertNotNull(cached.stations.first { it.key == "station:sunrail:7" })
        // Tampa never was: empty, and not asked for.
        repository.scene(tampa, 1_000.0, visible = true)
        assertEquals(3, db.urls.size)
    }

    /** A repository and the overlay's state over [db], following [views], all on the test's clock. */
    private inner class Overlay(test: TestScope, val db: FakeDatabase, start: TransitView) {
        val switch = MutableSharedFlow<Unit>(extraBufferCapacity = 8)
        val directory = db.directory(test)
        val repository = TransitRepository(MtaTransitStore({ throw IOException("not in this test") }, test.backgroundScope), directory, switch)
        val state = TransitOverlayState(repository, StandardTestDispatcher(test.testScheduler))
        val views = MutableStateFlow(start)
        val following = test.backgroundScope.launch { state.follow(views) }
    }

    @Test fun theOverlayFillsInWhenALoadFinishesAndKeepsItsSceneAcrossPans() = runTest {
        val db = FakeDatabase()
        val reply = CompletableDeferred<Unit>()
        db.hold = reply
        // Zoom 12 on an 800-dp map over Orlando is 32 km up: lines and stations, no bus stops.
        val overlay = Overlay(this, db, TransitView(orlando, 12f, 800f, visible = true))
        runCurrent()
        assertEquals(2, db.inFlight)
        assertTrue(overlay.state.scene.isEmpty)

        // The reply lands with the map standing still: no new view, and the scene fills in.
        reply.complete(Unit)
        runCurrent()
        val filled = overlay.state.scene
        assertEquals(2, filled.stations.size)
        assertEquals(2, filled.regionalLines.size)

        // A pan that brings nothing in or out hands the map the very same scene.
        overlay.views.value = overlay.views.value.copy(center = LatLng(orlando.latitude + 0.00001, orlando.longitude), settled = false)
        runCurrent()
        assertSame(filled, overlay.state.scene)
        overlay.views.value = overlay.views.value.copy(settled = true)
        runCurrent()
        assertSame(filled, overlay.state.scene)
        // One that changes only the markers keeps the lines' list.
        overlay.views.value = overlay.views.value.copy(zoom = 10.5f)
        runCurrent()
        assertTrue(overlay.state.scene.stations.isEmpty())
        assertSame(filled.regionalLines, overlay.state.scene.regionalLines)
        // From that high the reach of what is drawn crosses into the square to the east, which
        // is asked for; it carries the same lines, so the list on the map is the one it had.
        assertEquals(4, db.urls.size)

        // Hidden: emptied at once.
        overlay.views.value = overlay.views.value.copy(visible = false)
        runCurrent()
        assertTrue(overlay.state.scene.isEmpty)
    }

    @Test fun aSwitchChangeIsActedOnWithTheMapStandingStill() = runTest {
        val db = FakeDatabase()
        db.allowed = false
        val overlay = Overlay(this, db, TransitView(orlando, 12f, 800f, visible = true))
        runCurrent()
        pass(60_000)
        assertTrue(db.urls.isEmpty())
        assertTrue(overlay.state.scene.isEmpty)

        // Turned on in Tower. The camera does not move; the overlay asks and draws.
        db.allowed = true
        overlay.switch.tryEmit(Unit)
        runCurrent()
        assertEquals(2, db.urls.size)
        val drawn = overlay.state.scene
        assertEquals(2, drawn.stations.size)

        // Turned off again: what is drawn stays, exactly as it was, and nothing is sent.
        db.allowed = false
        overlay.switch.tryEmit(Unit)
        runCurrent()
        assertSame(drawn, overlay.state.scene)
        assertEquals(2, db.urls.size)
    }

    @Test fun disposingTheScreenCancelsItsLoadsAndNothingRunsAfterwards() = runTest {
        val db = FakeDatabase()
        val reply = CompletableDeferred<Unit>()
        db.hold = reply
        val overlay = Overlay(this, db, TransitView(orlando, 12f, 800f, visible = true))
        runCurrent()
        assertEquals(2, db.inFlight)

        overlay.following.cancel()
        runCurrent()
        assertEquals(0, db.inFlight)
        reply.complete(Unit)
        pass(120_000)
        assertEquals(RegionalTransit.EMPTY, overlay.directory.state.value)
        assertEquals(2, db.urls.size)
    }
}
