package com.kovamaps.android

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.transit.MtaBuses
import com.kovamaps.android.data.transit.MtaRail
import com.kovamaps.android.data.transit.MtaTransit
import com.kovamaps.android.data.transit.MtaTransitStore
import com.kovamaps.android.data.transit.RegionalTransit
import com.kovamaps.android.data.transit.TransitColors
import com.kovamaps.android.data.transit.TransitDirectory
import com.kovamaps.android.data.transit.TransitDotKind
import com.kovamaps.android.data.transit.TransitNetwork
import com.kovamaps.android.data.transit.TransitOverlayVisibility
import com.kovamaps.android.data.transit.TransitPlanner
import com.kovamaps.android.data.transit.TransitPolyline
import com.kovamaps.android.data.transit.TransitRegion
import com.kovamaps.android.data.transit.TransitRepository
import com.kovamaps.android.data.transit.TransitScene
import com.kovamaps.android.data.transit.TransitStop
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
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
    private val orlando = LatLng(28.5383, -81.3792)

    companion object {
        /** The real files the app ships, read from the source tree. Parsed once for the class. */
        private fun asset(name: String): String =
            listOf(File("src/main/assets/transit/$name"), File("app/src/main/assets/transit/$name"))
                .first { it.exists() }.readText()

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
          "latitude":28.5399,"longitude":-81.3806,"mode":"rail","routes":["SunRail"],"id":991,"updated_at":"2026-11-11"},
         {"agency":"sunrail","agency_name":"SunRail","stop_id":"7","name":"Church Street again",
          "latitude":28.5399,"longitude":-81.3806,"mode":"rail","routes":["SunRail"]},
         {"agency":"lynx","agency_name":"LYNX","stop_id":"12","name":"Orange Av","latitude":28.54,"longitude":-81.379,"mode":"bus","routes":null},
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
        assertEquals(LatLng(28.5399, -81.3806), stops[0].coordinate)
        assertTrue(stops[1].isBus)
        assertEquals(emptyList<String>(), stops[1].routes)
        assertEquals(emptyList<TransitStop>(), TransitNetwork.parseStops("[]"))
    }

    @Test fun decodesLinesWithLongitudeFirst() {
        val lines = TransitNetwork.parseLines(linesReply)
        assertEquals(listOf("sunrail:SR:0", "hart:TECO:0"), lines.map { it.key })
        assertEquals(2, lines[0].coordinates.size)
        assertEquals(28.54, lines[0].coordinates[0].latitude, 0.0)
        assertEquals(-81.38, lines[0].coordinates[0].longitude, 0.0)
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
            lines = listOf(TransitPolyline("sunrail:SR:0", TransitColors.forMode("rail"), listOf(orlando, LatLng(28.6, -81.37)))),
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
        var stops = stopsReply
        var lines = linesReply
        var allowed = true
        var clock = 1_000_000_000_000L
        val cacheDir: File by lazy { temp.newFolder() }

        fun directory(configured: Boolean = true) = TransitDirectory(
            baseUrl = if (configured) "https://example.supabase.co" else null,
            anonKey = "anon-key",
            fetch = { url, requestHeaders ->
                urls.add(URLDecoder.decode(url, "UTF-8"))
                headers.add(requestHeaders)
                if (!online) throw IOException("no signal")
                if ("/transit_lines?" in url) lines else stops
            },
            cacheDir = cacheDir,
            // Unconfined, so a load finishes inside the call that started it.
            scope = CoroutineScope(Dispatchers.Unconfined),
            allowed = { allowed },
            now = { clock },
            io = Dispatchers.Unconfined,
        )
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
        directory.cameraChanged(LatLng(28.9, -81.1), 20_000.0, enabled = true)
        directory.cameraChanged(orlando, 300_000.0, enabled = true)
        assertTrue(directory.state.value.stations.isEmpty() && directory.state.value.lines.isEmpty())
        directory.cameraChanged(orlando, 250_000.0, enabled = true)
        assertEquals(2, directory.state.value.stations.size)
        assertEquals(2, db.urls.size)
    }

    @Test fun busStopsAreAskedForOnlyAtStreetZoomInSmallSquares() {
        val db = FakeDatabase()
        val directory = db.directory()
        directory.cameraChanged(orlando, 1_801.0, enabled = true)
        assertTrue(db.urls.none { "mode=eq.bus" in it })

        directory.cameraChanged(orlando, 1_800.0, enabled = true)
        val busUrl = db.urls.single { "mode=eq.bus" in it }
        for (part in listOf("latitude=gte.28.52", "latitude=lt.28.54", "longitude=gte.-81.38", "longitude=lt.-81.36", "limit=1000")) {
            assertTrue(part, "&$part" in busUrl)
        }
        assertEquals(2, directory.state.value.busStops.size)

        directory.cameraChanged(orlando, 5_000.0, enabled = true)
        assertTrue(directory.state.value.busStops.isEmpty())
        assertEquals(2, directory.state.value.stations.size)
        directory.cameraChanged(orlando, 900.0, enabled = true)
        assertEquals(2, directory.state.value.busStops.size)
        assertEquals(1, db.urls.count { "mode=eq.bus" in it })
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

        // Switched off after something was drawn: it goes, and stays gone until the switch is back.
        db.allowed = true
        directory.cameraChanged(orlando, 1_000.0, enabled = true)
        assertEquals(2, directory.state.value.stations.size)
        val asked = db.urls.size
        db.allowed = false
        directory.cameraChanged(LatLng(27.95, -82.45), 1_000.0, enabled = true)
        assertEquals(RegionalTransit.EMPTY, directory.state.value)
        assertEquals(asked, db.urls.size)
    }

    @Test fun aFailedSquareLeavesWhatIsDrawnAndIsRetriedAfterHalfAMinute() {
        val db = FakeDatabase()
        val directory = db.directory()
        directory.cameraChanged(orlando, 20_000.0, enabled = true)
        val drawn = directory.state.value
        assertEquals(2, drawn.stations.size)

        // Tampa, with no signal: Orlando stays on the map and nothing throws.
        val tampa = LatLng(27.95, -82.45)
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
        db.stops = """[{"agency":"hart","stop_id":"s1","name":"Dick Greco Plaza","latitude":27.94,"longitude":-82.45,"mode":"tram"}]"""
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
        assertEquals(RegionalTransit.EMPTY, directory.state.value)
        assertEquals(listOf("v1-lines-1.0_28_-82.json"), db.cacheDir.listFiles()!!.map { it.name })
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
        repeat(26) { directory.cameraChanged(LatLng(28.01 + it * 0.02, -81.5), 1_000.0, enabled = true) }
        assertEquals(26, db.urls.count { "mode=eq.bus" in it })
        // The newest are still held; the first was let go and is read again (from disk, so still no request).
        directory.cameraChanged(LatLng(28.01 + 25 * 0.02, -81.5), 1_000.0, enabled = true)
        directory.cameraChanged(LatLng(28.01, -81.5), 1_000.0, enabled = true)
        assertEquals(26, db.urls.count { "mode=eq.bus" in it })
        assertEquals(2, directory.state.value.busStops.size)
    }

    @Test fun theRepositoryDrawsNothingAndOpensNothingWhileSwitchedOff() {
        val db = FakeDatabase()
        var opened = 0
        var allowed = false
        val repository = TransitRepository(
            MtaTransitStore({ opened++; throw IOException("not in this test") }, CoroutineScope(Dispatchers.Unconfined)),
            db.directory(),
            allowed = { allowed },
        )
        assertSame(TransitScene.EMPTY, repository.scene(timesSquare, 1_000.0, visible = true))
        assertSame(TransitScene.EMPTY, repository.scene(orlando, 1_000.0, visible = true))
        allowed = true
        assertSame(TransitScene.EMPTY, repository.scene(orlando, 1_000.0, visible = false))
        assertEquals(0, opened)
        assertTrue(db.urls.isEmpty())

        val scene = repository.scene(orlando, 1_000.0, visible = true)
        assertEquals(2, scene.regionalLines.size)
        assertEquals(2, scene.stations.size)
        assertEquals(2, scene.busStops.size)
        assertEquals(0, opened)
        assertNotNull(scene.stations.first { it.key == "station:sunrail:7" })
    }
}
