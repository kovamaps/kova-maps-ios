package com.kovamaps.android

import com.kovamaps.android.data.indoor.GoogleIndoorPlaces
import com.kovamaps.android.data.indoor.IndoorCamera
import com.kovamaps.android.data.indoor.IndoorCell
import com.kovamaps.android.data.indoor.IndoorCellNetwork
import com.kovamaps.android.data.indoor.IndoorCellStore
import com.kovamaps.android.data.indoor.IndoorFeature
import com.kovamaps.android.data.indoor.IndoorLevel
import com.kovamaps.android.data.indoor.IndoorNames
import com.kovamaps.android.data.indoor.IndoorParsing
import com.kovamaps.android.data.indoor.IndoorPlanner
import com.kovamaps.android.data.indoor.IndoorPoi
import com.kovamaps.android.data.indoor.KnownVenue
import com.kovamaps.android.data.indoor.OverpassIndoorResponse
import com.kovamaps.android.data.indoor.StatedFloor
import com.kovamaps.android.data.indoor.VenueArrival
import com.kovamaps.android.data.indoor.VenueDirectory
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.ui.indoor.IndoorFloors
import com.kovamaps.android.ui.indoor.IndoorState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.util.concurrent.Executors
import kotlin.math.cos

private typealias K = IndoorFeature.Kind

/** Indoor maps: the rules in docs/INDOOR.md, mirroring the iOS tests. Plain JVM, no device. */
class IndoorTests {
    private val assets = File("src/main/assets/indoor")

    private fun cellText(name: String): String = File(assets, "$name.json").readText()
    private fun features(json: String): List<IndoorFeature> = OverpassIndoorResponse.decode(json).features

    // region Cells

    @Test fun cellKeysFollowTheContract() {
        val jfk = IndoorCell.of(LatLng(40.6442, -73.7826))
        assertEquals(IndoorCell(6774, -12298), jfk)
        assertEquals("indoor_6774_-12298", jfk.fileName)
        assertEquals("https://kovamaps.com/indoor/indoor_6774_-12298.json", IndoorCellStore.publishedUrl(jfk))
        // Floors toward minus infinity, so the cells either side of the equator and Greenwich differ.
        assertEquals(IndoorCell(-1, -1), IndoorCell.of(LatLng(-0.0001, -0.0001)))
        assertEquals(IndoorCell(0, 0), IndoorCell.of(LatLng(0.0001, 0.0001)))
        assertEquals(0.006, IndoorCell.SIZE, 0.0)
        val neighbours = jfk.neighbours
        assertEquals(8, neighbours.toSet().size)
        assertFalse(jfk in neighbours)
        assertTrue(neighbours.all { kotlin.math.abs(it.row - jfk.row) <= 1 && kotlin.math.abs(it.column - jfk.column) <= 1 })
    }

    @Test fun overpassQueryCoversTheWidenedCell() {
        val query = IndoorCellStore.overpassQuery(IndoorCell(1000, -2000))
        assertTrue(query.startsWith("[out:json][timeout:25];("))
        assertTrue(query.endsWith(");out tags geom;"))
        val box = Regex("""way\[indoor]\(([^)]+)\)""").find(query)!!.groupValues[1].split(",").map { it.toDouble() }
        assertEquals(5.998, box[0], 1e-9); assertEquals(-12.002, box[1], 1e-9)
        assertEquals(6.008, box[2], 1e-9); assertEquals(-11.992, box[3], 1e-9)
        for (part in listOf("way[level][shop]", "way[level][amenity]", "way[highway=steps][level]", "way[aeroway=gate]", "node[shop][level]",
            "node[amenity][level]", "node[aeroway=gate]", "way[aeroway=terminal]", "rel[aeroway=terminal]", "way[building=train_station]",
            "rel[building=train_station]", "way[building=transportation]", "rel[building=transportation]")) {
            assertTrue(part, query.contains("$part("))
        }
    }

    @Test fun everyBundledCellIsNamedForItsCellAndParses() {
        val files = assets.listFiles { f -> f.extension == "json" }!!
        assertEquals(126, files.size)
        for (file in files) {
            assertTrue(file.name, Regex("""indoor_-?\d+_-?\d+\.json""").matches(file.name))
            assertNotNull(file.name, OverpassIndoorResponse.featuresOrNull(file.readText()))
        }
    }

    private class FakeNetwork(var published: String? = null, var overpass: String? = null) : IndoorCellNetwork {
        val publishedCalls = ArrayList<IndoorCell>()
        val overpassCalls = ArrayList<String>()
        override suspend fun published(cell: IndoorCell): String? { publishedCalls.add(cell); return published }
        override suspend fun overpass(query: String, endpoint: String): String? { overpassCalls.add(endpoint); return overpass }
    }

    private val oneRoom = """{"elements":[{"type":"way","id":1,"tags":{"indoor":"room","level":"1"},
        "geometry":[{"lat":40.1,"lon":-73.1},{"lat":40.1,"lon":-73.0},{"lat":40.2,"lon":-73.0},{"lat":40.1,"lon":-73.1}]}]}"""
    private val twoRooms = oneRoom.replace("]}]}", "]},{\"type\":\"way\",\"id\":2,\"tags\":{\"indoor\":\"room\",\"level\":\"2\"},\"geometry\":[{\"lat\":40.1,\"lon\":-73.1},{\"lat\":40.1,\"lon\":-73.0},{\"lat\":40.2,\"lon\":-73.0},{\"lat\":40.1,\"lon\":-73.1}]}]}")

    @Test fun cellsLoadFromDiskThenBundleThenCdnThenOverpass() = runBlocking {
        val dir = Files.createTempDirectory("indoor").toFile()
        val cell = IndoorCell(1, 2)
        var clock = 1_000_000_000_000L
        // Bundled beats the network.
        val network = FakeNetwork(published = twoRooms)
        var store = IndoorCellStore(dir, { name -> if (name == "indoor_1_2") oneRoom else null }, network, now = { clock })
        assertTrue(store.load(cell))
        assertEquals(1, store.cachedFeatures(listOf(cell)).size)
        assertTrue(network.publishedCalls.isEmpty())
        // Memory: a second load asks nothing.
        assertTrue(store.load(cell))

        // Nothing bundled: the CDN answers, and the answer is kept on disk.
        store = IndoorCellStore(dir, { null }, network, now = { clock })
        assertTrue(store.load(cell))
        assertEquals(2, store.cachedFeatures(listOf(cell)).size)
        assertEquals(listOf(cell), network.publishedCalls)
        assertTrue(network.overpassCalls.isEmpty())
        assertTrue(File(dir, "IndoorMaps/1_2.json").isFile)

        // A fresh disk copy beats the bundle and needs no network.
        val offline = FakeNetwork()
        store = IndoorCellStore(dir, { oneRoom }, offline, now = { clock })
        assertTrue(store.load(cell))
        assertEquals(2, store.cachedFeatures(listOf(cell)).size)
        assertTrue(offline.publishedCalls.isEmpty())

        // After 14 days the disk copy no longer counts: bundled again.
        clock += IndoorCellStore.MAX_CACHE_AGE_MS + 1
        store = IndoorCellStore(dir, { oneRoom }, offline, now = { clock })
        assertTrue(store.load(cell))
        assertEquals(1, store.cachedFeatures(listOf(cell)).size)

        // No CDN file: Overpass is the last resort, first server that answers.
        val last = FakeNetwork(published = null, overpass = oneRoom)
        store = IndoorCellStore(Files.createTempDirectory("indoor").toFile(), { null }, last, now = { clock })
        assertTrue(store.load(IndoorCell(5, 5)))
        assertEquals(listOf(IndoorCellStore.OVERPASS_ENDPOINTS[0]), last.overpassCalls)
    }

    @Test fun failedLoadsAreRetriedAndNeighboursNeverUseTheNetwork() = runBlocking {
        val dir = Files.createTempDirectory("indoor").toFile()
        val network = FakeNetwork()
        val store = IndoorCellStore(dir, { name -> if (name == "indoor_0_1") oneRoom else null }, network)
        val cell = IndoorCell(0, 0)
        assertFalse(store.load(cell))
        assertFalse(store.hasLoaded(cell))
        assertEquals(3, network.overpassCalls.size)      // every server was tried
        // A failure isn't cached: the next attempt asks again, and can succeed.
        network.published = "not json"
        network.overpass = oneRoom
        assertTrue(store.load(cell))
        assertEquals(2, network.publishedCalls.size)

        val calls = network.publishedCalls.size + network.overpassCalls.size
        for (neighbour in cell.neighbours) store.loadStoredOnly(neighbour)
        assertEquals(calls, network.publishedCalls.size + network.overpassCalls.size)
        assertTrue(store.hasLoaded(IndoorCell(0, 1)))    // bundled
        assertFalse(store.hasLoaded(IndoorCell(1, 1)))   // not stored anywhere, so not loaded
    }

    @Test fun nothingNewLoadsWhileSwitchedOffButLoadedPlansStay() = runBlocking {
        var allowed = true
        val network = FakeNetwork(published = oneRoom)
        val store = IndoorCellStore(Files.createTempDirectory("indoor").toFile(), { oneRoom }, network, allowed = { allowed })
        assertTrue(store.load(IndoorCell(1, 1)))
        allowed = false
        assertTrue(store.load(IndoorCell(1, 1)))                           // already loaded: stays
        assertEquals(1, store.cachedFeatures(listOf(IndoorCell(1, 1))).size)
        assertFalse(store.load(IndoorCell(2, 2)))                          // bundled or not, nothing new
        store.loadStoredOnly(IndoorCell(3, 3))
        assertFalse(store.hasLoaded(IndoorCell(3, 3)))
        assertTrue(network.publishedCalls.isEmpty() && network.overpassCalls.isEmpty())
        allowed = true
        assertTrue(store.load(IndoorCell(2, 2)))
    }

    // endregion

    // region Levels

    @Test fun levelParsing() {
        assertEquals(listOf(1.0), IndoorParsing.levels("1"))
        assertEquals(listOf(-1.0), IndoorParsing.levels("-1"))
        assertEquals(listOf(0.0, 1.0), IndoorParsing.levels("0;1"))
        assertEquals(listOf(0.0, 1.0, 2.0), IndoorParsing.levels("0,1,2"))     // Saks at Brickell City Centre
        assertEquals(listOf(0.0, 1.0), IndoorParsing.levels("0,1"))
        assertEquals(listOf(0.5), IndoorParsing.levels("0,5"))                 // still a half floor
        assertEquals(listOf(1.0, 2.0, 3.0), IndoorParsing.levels("1-3"))
        assertEquals(listOf(-1.0, 0.0, 1.0), IndoorParsing.levels("-1-1"))
        assertEquals(listOf(-2.0, -1.0), IndoorParsing.levels("-2--1"))
        assertEquals(listOf(0.5), IndoorParsing.levels("0.5"))
        assertEquals(listOf(0.0, 1.0), IndoorParsing.levels(" 0 ; 1 "))
        assertEquals(emptyList<Double>(), IndoorParsing.levels(null))
        assertEquals(emptyList<Double>(), IndoorParsing.levels("garbage"))
        assertEquals(listOf(2.5, 3.0), IndoorParsing.levels("2,5;3"))
        assertEquals(emptyList<Double>(), IndoorParsing.levels("nan;inf"))
        assertEquals(emptyList<Double>(), IndoorParsing.levels("NaN;Infinity;1e400"))
        assertEquals(emptyList<Double>(), IndoorParsing.levels("3-1"))         // a range runs upward
        assertEquals(emptyList<Double>(), IndoorParsing.levels("0-500"))       // not a 500-storey building
        // Minus zero is the ground floor, not a floor of its own.
        assertEquals(listOf(0.0), IndoorParsing.levels("-0;0"))
        assertTrue(IndoorParsing.levels("-0").contains(0.0))
    }

    @Test fun levelLabels() {
        assertEquals("B2", IndoorLevel(-2.0).label)
        assertEquals("0", IndoorLevel(0.0).label)
        assertEquals("3", IndoorLevel(3.0).label)
        assertEquals("0.5", IndoorLevel(0.5).label)
        assertEquals("B0.5", IndoorLevel(-0.5).label)
        assertEquals("B0.6", IndoorLevel(-0.6).label)
    }

    @Test fun floorButtonListsHighestFirstAndNamesBasements() {
        val control = IndoorFloors.own(listOf(-1.0, 0.0, 1.0, 2.0).map(::IndoorLevel), selected = 0.0)
        assertEquals(listOf("2", "1", "0", "B1"), control.options.map { it.label })
        assertEquals("0", control.options.first { it.key == control.selectedKey }.label)
        assertNull(IndoorFloors.own(listOf(IndoorLevel(1.0)), null).selectedKey)
        // Google's levels keep the building's own signage; a bare negative number reads as ours do.
        assertEquals("L2", IndoorFloors.googleLabel("L2", "Level 2"))
        assertEquals("B1", IndoorFloors.googleLabel("-1", "Basement"))
        assertEquals("3", IndoorFloors.googleLabel(" 3 ", null))
        assertEquals("Mez", IndoorFloors.googleLabel("", "Mezzanine"))
        assertEquals("–", IndoorFloors.googleLabel(null, null))
    }

    // endregion

    // region Elements

    @Test fun overpassFeaturesAreBuiltAndFiltered() {
        val found = features(
            """
            {"elements":[
              {"type":"way","id":1,"tags":{"indoor":"room","level":"1","name":"Gate 4"},
               "geometry":[{"lat":40.1,"lon":-73.1},{"lat":40.1,"lon":-73.0},{"lat":40.2,"lon":-73.0},{"lat":40.1,"lon":-73.1}]},
              {"type":"way","id":2,"tags":{"indoor":"wall","level":"1;2"},
               "geometry":[{"lat":40.1,"lon":-73.1},{"lat":40.2,"lon":-73.1}]},
              {"type":"way","id":3,"tags":{"indoor":"room"},
               "geometry":[{"lat":40.1,"lon":-73.1},{"lat":40.1,"lon":-73.0}]},
              {"type":"way","id":4,"tags":{"shop":"clothes","level":"2","name":"Store"},
               "geometry":[{"lat":40.1,"lon":-73.1},{"lat":40.1,"lon":-73.0},{"lat":40.2,"lon":-73.0},{"lat":40.1,"lon":-73.1}]}
            ]}
            """,
        )
        // An open ring tagged as a room can't be filled, so it's dropped.
        assertEquals(listOf(1L, 2L, 4L), found.map { it.id })
        assertEquals(IndoorFeature.Kind.ROOM, found[0].kind)
        assertTrue(found[0].isArea)
        assertEquals(IndoorFeature.Kind.WALL, found[1].kind)
        assertEquals(listOf(1.0, 2.0), found[1].levels)
        assertFalse(found[1].isArea)
        assertEquals(IndoorFeature.Kind.SHOP, found[2].kind)
        assertEquals("Store", found[2].name)
        assertEquals("clothes", found[2].subtype)
    }

    @Test fun everyKindOfElementIsRecognised() {
        val ring = """[{"lat":1,"lon":1},{"lat":1,"lon":2},{"lat":2,"lon":2},{"lat":1,"lon":1}]"""
        val line = """[{"lat":1,"lon":1},{"lat":1,"lon":2}]"""
        fun way(id: Int, tags: String, geometry: String = ring) = """{"type":"way","id":$id,"tags":{$tags},"geometry":$geometry}"""
        val found = features(
            """{"version":0.6,"elements":[
            ${way(1, """"indoor":"room","level":"0"""")},
            ${way(2, """"indoor":"corridor","level":"0"""")},
            ${way(3, """"indoor":"area","level":"0"""")},
            ${way(4, """"indoor":"yes","level":"0"""")},
            ${way(5, """"indoor":"wall","level":"0"""", line)},
            ${way(6, """"highway":"steps","level":"0;1"""", line)},
            ${way(7, """"highway":"elevator","level":"0-2"""")},
            ${way(8, """"aeroway":"gate","ref":"B20"""", line)},
            ${way(9, """"shop":"books","level":"1","name":"Hudson News"""")},
            ${way(10, """"amenity":"cafe","level":"1"""")},
            ${way(11, """"amenity":"cafe"""")},
            ${way(12, """"shop":"books","level":"1"""", line)},
            ${way(13, """"aeroway":"terminal","name":"Terminal 4"""")},
            ${way(14, """"building":"train_station"""")},
            ${way(15, """"building":"transportation"""")},
            ${way(16, """"building":"train_station","indoor":"room","level":"0"""")},
            ${way(17, """"aeroway":"terminal"""", line)},
            ${way(18, """"building":"retail"""")},
            {"type":"node","id":20,"lat":1.5,"lon":1.5,"tags":{"shop":"gift","level":"2","name":"Gifts"}},
            {"type":"node","id":21,"lat":1.5,"lon":1.5,"tags":{"amenity":"toilets","level":"-1"}},
            {"type":"node","id":22,"lat":1.5,"lon":1.5,"tags":{"aeroway":"gate","ref":"A7"}},
            {"type":"node","id":23,"lat":1.5,"lon":1.5,"tags":{"shop":"gift"}},
            {"type":"node","id":24,"lat":1.5,"lon":1.5,"tags":{"name":"Bench","level":"1"}},
            {"type":"node","id":25,"tags":{"shop":"gift","level":"1"}},
            {"type":"way","id":26,"geometry":$ring}
            ]}""",
        ).associateBy { it.id }
        assertEquals(
            mapOf(1L to K.ROOM, 2L to K.CORRIDOR, 3L to K.AREA, 4L to K.ROOM, 5L to K.WALL, 6L to K.STAIRS, 7L to K.STAIRS, 8L to K.GATE,
                9L to K.SHOP, 10L to K.AMENITY, 13L to K.FOOTPRINT, 14L to K.FOOTPRINT, 15L to K.FOOTPRINT, 16L to K.ROOM,
                20L to K.SHOP, 21L to K.AMENITY, 22L to K.GATE),
            found.mapValues { it.value.kind },
        )
        // Walls and steps are stroked, never filled, even when closed.
        assertFalse(found[5]!!.isArea); assertFalse(found[6]!!.isArea); assertFalse(found[7]!!.isArea)
        assertEquals(listOf(0.0, 1.0, 2.0), found[7]!!.levels)
        assertTrue(found[1]!!.isArea && found[9]!!.isArea && found[13]!!.isArea)
        // Only an airport terminal marks its footprint as one.
        assertTrue(found[13]!!.isTerminal)
        assertFalse(found[14]!!.isTerminal)
        // Points: a gate keeps its place with no floor and takes its ref as a name.
        assertEquals("A7", found[22]!!.name)
        assertEquals(emptyList<Double>(), found[22]!!.levels)
        assertEquals(listOf(-1.0), found[21]!!.levels)
        assertEquals("toilets", found[21]!!.subtype)
        assertEquals(LatLng(1.5, 1.5), found[20]!!.centroid)
    }

    @Test fun featureWithoutALevelRemainsUnassigned() {
        val found = features("""{"elements":[{"type":"way","id":9,"tags":{"indoor":"corridor"},
            "geometry":[{"lat":1,"lon":1},{"lat":1,"lon":2},{"lat":2,"lon":2},{"lat":1,"lon":1}]}]}""")
        assertEquals(emptyList<Double>(), found.first().levels)
    }

    @Test fun repeatOnAddsFloorsRatherThanReplacingThem() {
        val found = features("""{"elements":[{"type":"way","id":1,"tags":{"indoor":"wall","level":"1","repeat_on":"2;3"},
            "geometry":[{"lat":40,"lon":-74},{"lat":40.001,"lon":-74}]}]}""")
        assertEquals(listOf(1.0, 2.0, 3.0), found.first().levels)
    }

    @Test fun splitOutlineIsStitchedIntoOneRing() {
        val a = OverpassIndoorResponse.Point(0.0, 0.0); val b = OverpassIndoorResponse.Point(0.0, 1.0)
        val c = OverpassIndoorResponse.Point(1.0, 1.0); val d = OverpassIndoorResponse.Point(1.0, 0.0)
        // Second segment runs backwards, as relation members often do.
        val rings = OverpassIndoorResponse.stitch(listOf(listOf(a, b, c), listOf(a, d, c)))
        assertEquals(1, rings.size)
        assertEquals(5, rings.first().size)
        assertEquals(rings.first().first(), rings.first().last())
        // Two separate buildings in one relation stay two rings.
        val e = OverpassIndoorResponse.Point(5.0, 5.0); val f = OverpassIndoorResponse.Point(5.0, 6.0); val g = OverpassIndoorResponse.Point(6.0, 6.0)
        assertEquals(2, OverpassIndoorResponse.stitch(listOf(listOf(a, b, c), listOf(e, f, g, e), listOf(c, d, a))).size)
    }

    @Test fun openOutlineIsDropped() {
        assertTrue(OverpassIndoorResponse.stitch(listOf(listOf(OverpassIndoorResponse.Point(0.0, 0.0), OverpassIndoorResponse.Point(0.0, 1.0)))).isEmpty())
    }

    @Test fun terminalRelationBecomesAFootprint() {
        val found = features("""{"elements":[{"type":"relation","id":7,"tags":{"type":"multipolygon","aeroway":"terminal","name":"Terminal 4"},
          "members":[{"type":"way","role":"outer","geometry":[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1}]},
                     {"type":"way","role":"inner","geometry":[{"lat":0.2,"lon":0.2},{"lat":0.2,"lon":0.4},{"lat":0.4,"lon":0.4},{"lat":0.2,"lon":0.2}]},
                     {"type":"way","role":"outer","geometry":[{"lat":1,"lon":1},{"lat":1,"lon":0},{"lat":0,"lon":0}]}]},
          {"type":"relation","id":8,"tags":{"type":"multipolygon","building":"retail"},
          "members":[{"type":"way","role":"outer","geometry":[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1},{"lat":0,"lon":0}]}]}]}""")
        assertEquals(1, found.size)
        assertEquals(IndoorFeature.Kind.FOOTPRINT, found.first().kind)
        assertEquals("Terminal 4", found.first().name)
        assertEquals(700L, found.first().id)
        assertEquals(5, found.first().coordinates.size)
        assertTrue(found.first().isTerminal)
    }

    /** Real bundled cells, read from the source tree: Jacksonville's terminal outline is split across four ways. */
    @Test fun realCellStitchesItsRelationsIntoClosedRings() {
        val response = OverpassIndoorResponse.decode(cellText("indoor_5081_-13614"))
        val relation = response.elements.first { it.type == "relation" && it.id == 6867482L }
        val outers = relation.members.orEmpty().count { (it.role ?: "outer") == "outer" && it.geometry != null }
        assertEquals(4, outers)
        val footprints = response.features.filter { it.kind == IndoorFeature.Kind.FOOTPRINT && it.id / 100 == relation.id }
        assertTrue("the four ways join into fewer, closed rings", footprints.isNotEmpty() && footprints.size < outers)
        for (footprint in response.features.filter { it.kind == IndoorFeature.Kind.FOOTPRINT }) {
            assertTrue(footprint.coordinates.size >= 4)
            assertEquals(footprint.coordinates.first(), footprint.coordinates.last())
            assertTrue(footprint.isArea && footprint.isTerminal)
        }
        // Every kind the plan draws turns up in a real terminal.
        val kinds = features(cellText("indoor_6774_-12298")).map { it.kind }.toSet()
        assertTrue(kinds.toString(), kinds.containsAll(listOf(IndoorFeature.Kind.FOOTPRINT, IndoorFeature.Kind.ROOM, IndoorFeature.Kind.GATE, IndoorFeature.Kind.SHOP)))
    }

    // endregion

    // region Venue selection

    @Test fun areaOfRoughly100mSquare() {
        val lat = 40.7; val lon = -74.0
        val dLat = 100 / 111_320.0; val dLon = 100 / (111_320.0 * cos(Math.toRadians(lat)))
        val ring = listOf(LatLng(lat, lon), LatLng(lat, lon + dLon), LatLng(lat + dLat, lon + dLon), LatLng(lat + dLat, lon))
        assertEquals(10_000.0, IndoorPlanner.area(ring), 50.0)
        assertTrue(IndoorPlanner.contains(ring, LatLng(lat + dLat / 2, lon + dLon / 2)))
        assertFalse(IndoorPlanner.contains(ring, LatLng(lat - dLat, lon)))
        assertEquals(50.0, IndoorPlanner.boundaryDistance(ring, LatLng(lat + dLat / 2, lon - dLon / 2)), 1.0)
    }

    @Test fun shortNames() {
        assertEquals("Oculus", IndoorNames.shortName("World Trade Center Transportation Hub - Oculus"))
        assertEquals("Terminal 4", IndoorNames.shortName("John F. Kennedy International Airport Terminal 4"))
        assertEquals("Grand Central Terminal", IndoorNames.shortName("Grand Central Terminal"))
        assertEquals("Fort Lauderdale-Hollyw…", IndoorNames.shortName("Fort Lauderdale-Hollywood International"))
    }

    private fun building(id: Long, longitude: Double): List<IndoorFeature> {
        val ring = listOf(LatLng(40.0, longitude), LatLng(40.0, longitude + 0.001), LatLng(40.001, longitude + 0.001), LatLng(40.001, longitude), LatLng(40.0, longitude))
        return listOf(IndoorFeature(id, IndoorFeature.Kind.FOOTPRINT, "Building $id", emptyList(), ring, true)) +
            (1..8).map { offset ->
                IndoorFeature(id + offset, IndoorFeature.Kind.SHOP, "Shop $offset", listOf(id.toDouble()), listOf(LatLng(40.0005, longitude + 0.0005)), false)
            }
    }

    @Test fun nearbyBuildingsDoNotShareFloorsOrShops() {
        val venue = IndoorPlanner.selectVenue(building(10, -74.0) + building(30, -73.998), LatLng(40.0005, -73.9995), 600.0)!!
        assertEquals(10L, venue.footprint.id)
        assertEquals(setOf(10.0), venue.contents.flatMap { it.levels }.toSet())
        assertEquals(8, venue.contents.size)
    }

    @Test fun theBuildingUnderTheCameraWinsAndTiesGoToTheSmaller() {
        val small = building(10, -74.0)
        // A bigger outline around the same shops, as a campus-wide station outline would be.
        val bigRing = listOf(LatLng(39.999, -74.001), LatLng(39.999, -73.998), LatLng(40.002, -73.998), LatLng(40.002, -74.001), LatLng(39.999, -74.001))
        val big = IndoorFeature(99, IndoorFeature.Kind.FOOTPRINT, "Big", emptyList(), bigRing, true)
        assertEquals(10L, IndoorPlanner.selectVenue(listOf(big) + small, LatLng(40.0005, -73.9995), 220.0)!!.footprint.id)
        // Outside the small one but inside the big one: the big one contains the camera.
        assertEquals(99L, IndoorPlanner.selectVenue(listOf(big) + small, LatLng(40.0015, -73.9985), 220.0)!!.footprint.id)
        // Seven mapped things are not enough to call it a venue.
        assertNull(IndoorPlanner.selectVenue(small.dropLast(1), LatLng(40.0005, -73.9995), 220.0))
    }

    @Test fun venueRadiusFollowsTheCamera() {
        assertEquals(220.0, IndoorPlanner.venueRadius(100.0), 0.0)
        assertEquals(450.0, IndoorPlanner.venueRadius(1_000.0), 1e-9)
        assertEquals(600.0, IndoorPlanner.venueRadius(1_400.0), 0.0)
    }

    @Test fun defaultFloorUsesMappedPlacesWhenThereAreNoRoomPolygons() {
        assertEquals(10.0, IndoorPlanner.defaultLevel(building(10, -74.0))!!, 0.0)
        assertNull(IndoorPlanner.defaultLevel(emptyList()))
    }

    @Test fun defaultFloorCountsAreasDoubleAndPrefersTheGround() {
        val ring = listOf(LatLng(0.0, 0.0), LatLng(0.0, 1.0), LatLng(1.0, 1.0), LatLng(0.0, 0.0))
        fun room(id: Long, level: Double) = IndoorFeature(id, IndoorFeature.Kind.ROOM, null, listOf(level), ring, true)
        fun gate(id: Long, level: Double) = IndoorFeature(id, IndoorFeature.Kind.GATE, "G$id", listOf(level), listOf(LatLng(0.5, 0.5)), false)
        // Two rooms (4) beat three gates (3).
        assertEquals(2.0, IndoorPlanner.defaultLevel(listOf(room(1, 2.0), room(2, 2.0), gate(3, 1.0), gate(4, 1.0), gate(5, 1.0)))!!, 0.0)
        // A tie goes to the floor nearest the ground.
        assertEquals(1.0, IndoorPlanner.defaultLevel(listOf(room(1, 3.0), room(2, 1.0)))!!, 0.0)
        assertEquals(0.0, IndoorPlanner.defaultLevel(listOf(room(1, -1.0), room(2, 0.0), room(3, 1.0)))!!, 0.0)
    }

    @Test fun cameraOutsideCoverageDoesNotEnterIndoorMode() {
        assertNull(IndoorPlanner.selectVenue(building(10, -74.0), LatLng(40.01, -74.0), 100.0))
    }

    @Test fun terminal4AndGrandCentralUseTheirOwnOutlines() {
        for ((file, at, name) in listOf(
            Triple("indoor_6774_-12298", LatLng(40.6442, -73.7826), "Terminal 4"),
            Triple("indoor_6792_-12330", LatLng(40.7527, -73.9772), "Grand Central Terminal"),
            Triple("indoor_6785_-12336", LatLng(40.7114, -74.0112), "World Trade Center Transportation Hub - Oculus"),
        )) {
            val venue = IndoorPlanner.selectVenue(features(cellText(file)), at, 220.0)
            assertNotNull("Missing venue: $name", venue)
            assertEquals(name, venue!!.footprint.name)
            assertTrue(venue.contents.all { IndoorPlanner.contains(venue.footprint.coordinates, it.centroid) })
            assertNotNull(IndoorPlanner.defaultLevel(venue.contents))
        }
    }

    // endregion

    // region Labels and places

    private fun shop(name: String, lat: Double, lon: Double) = IndoorPoi(name, name, IndoorPoi.Category.SHOP, 1.0, LatLng(lat, lon))

    @Test fun closeUpEveryShopIsNamed() {
        // Three shops 30 m apart: all fit at a close zoom.
        val shops = (0 until 3).map { shop("S$it", 40.6400, -73.7800 + it * 0.00036) }
        assertEquals(3, IndoorPlanner.declutter(shops, 120.0).badges.size)
    }

    @Test fun zoomedOutNeighboursShareOneLabel() {
        val shops = (0 until 3).map { shop("S$it", 40.6400, -73.7800 + it * 0.00012) }
        val result = IndoorPlanner.declutter(shops, 1_200.0)
        assertEquals(1, result.badges.size)
        assertEquals(2, result.dots.size)
    }

    @Test fun gatesAlwaysShowAndServicesWaitUntilClose() {
        val here = LatLng(40.64, -73.78)
        val pois = listOf(
            IndoorPoi("g1", "B20", IndoorPoi.Category.GATE, 1.0, here), IndoorPoi("g2", "B21", IndoorPoi.Category.GATE, 1.0, here),
            IndoorPoi("r", "Restroom", IndoorPoi.Category.RESTROOM, 1.0, here), IndoorPoi("i", "Information", IndoorPoi.Category.INFO, 1.0, here),
            IndoorPoi("a", "ATM", IndoorPoi.Category.SERVICE, 1.0, here), shop("Shop", 40.64, -73.78), shop("Upstairs", 40.64, -73.78).copy(level = 2.0),
        )
        val far = IndoorPlanner.visiblePlaces(pois, 1.0, 600.0)
        assertEquals(setOf("B20", "B21", "Shop"), far.map { it.name }.toSet())
        assertEquals(setOf("B20", "B21", "Shop"), IndoorPlanner.declutter(far, 600.0).badges.map { it.name }.toSet())
        val close = IndoorPlanner.visiblePlaces(pois, 1.0, 300.0)
        assertEquals(6, close.size)
        // A restroom is never a named badge from this far; it's a dot.
        assertTrue(IndoorPlanner.declutter(close, 300.0).dots.any { it.name == "Restroom" })
        assertFalse(IndoorPoi("e", "Escalator", IndoorPoi.Category.TRANSIT, 1.0, here).isProminent)
    }

    @Test fun placesTakeTheirFloorFromATwinARoomANeighbourOrTheMainFloor() {
        val base = LatLng(40.0, -74.0)
        fun at(metresEast: Double, metresNorth: Double = 0.0) =
            LatLng(base.latitude + metresNorth / 111_320, base.longitude + metresEast / (111_320 * cos(Math.toRadians(40.0))))
        fun ring(center: LatLng, half: Double) = IndoorPlanner.square(center, half)
        val mapped = listOf(
            IndoorFeature(1, IndoorFeature.Kind.SHOP, "Hudson News", listOf(2.0), listOf(at(0.0)), false, "books"),
            IndoorFeature(2, IndoorFeature.Kind.ROOM, null, listOf(3.0), ring(at(200.0), 10.0), true),
            IndoorFeature(3, IndoorFeature.Kind.ROOM, null, listOf(4.0), ring(at(200.0), 40.0), true),
            IndoorFeature(4, IndoorFeature.Kind.AMENITY, "Cafe Uno", listOf(0.0, 1.0), listOf(at(400.0)), false, "cafe"),
            IndoorFeature(5, IndoorFeature.Kind.WALL, "Not a place", listOf(1.0), listOf(at(0.0), at(5.0)), false),
            IndoorFeature(6, IndoorFeature.Kind.SHOP, "", listOf(1.0), listOf(at(1.0)), false),
        )
        fun google(name: String, where: LatLng, stated: Int? = null) =
            IndoorPoi("google:$name", name, IndoorPoi.Category.SHOP, null, where, statedFloor = stated, placeId = name)
        val merged = IndoorPlanner.mergePlaces(
            mapped,
            listOf(
                google("HUDSON NEWS!", at(30.0)),            // same name within 60 m: the twin's floor
                google("Stated", at(200.0), stated = 2),     // its address says Level 2; the venue counts from 0
                google("In a room", at(203.0)),              // smallest room around it
                google("Next door", at(415.0)),              // nearest mapped place within 25 m
                google("Nowhere", at(900.0)),                // the venue's main floor
            ),
            mainLevel = 7.0,
        ).associateBy { it.name }
        assertEquals(listOf(2.0), merged["HUDSON NEWS!"]!!.floors)
        assertEquals("books", merged["HUDSON NEWS!"]!!.hint)
        assertNull("the OpenStreetMap twin is dropped", merged["Hudson News"])
        assertEquals(listOf(1.0), merged["Stated"]!!.floors)
        assertEquals(listOf(3.0), merged["In a room"]!!.floors)
        assertEquals(listOf(0.0, 1.0), merged["Next door"]!!.floors)
        assertEquals(listOf(7.0), merged["Nowhere"]!!.floors)
        assertEquals(listOf(0.0, 1.0), merged["Cafe Uno"]!!.floors)
        assertEquals(IndoorPoi.Category.FOOD, merged["Cafe Uno"]!!.category)
        assertEquals(6, merged.size)
        // With no main floor and nothing nearby, the floor stays unknown.
        assertTrue(IndoorPlanner.mergePlaces(mapped, listOf(google("Nowhere", at(900.0))), null).first().floors.isEmpty())
        assertTrue(IndoorPlanner.sameName("Shake Shack", "shake-shack"))
        assertFalse(IndoorPlanner.sameName("!!", "??"))
    }

    @Test fun googlePlacesSortIntoTheDirectorysCategories() {
        fun place(name: String, primary: String?, types: List<String>, address: String? = null) =
            GoogleIndoorPlaces.poi(Place("id-$name", Place.LocalizedText(name), primaryType = primary, types = types, formattedAddress = address, location = LatLng(1.0, 2.0)))!!
        assertEquals(IndoorPoi.Category.FOOD, place("Shake Shack", "hamburger_restaurant", listOf("hamburger_restaurant", "restaurant", "food")).category)
        assertEquals(IndoorPoi.Category.FOOD, place("Books & Coffee", "cafe", listOf("book_store", "cafe", "store")).category)
        assertEquals(IndoorPoi.Category.SHOP, place("Hudson News", "book_store", listOf("book_store", "store")).category)
        assertEquals(IndoorPoi.Category.ATTRACTION, place("AMC", "movie_theater", listOf("movie_theater")).category)
        assertEquals(IndoorPoi.Category.SERVICE, place("Chase ATM", "atm", listOf("atm", "finance")).category)
        assertEquals(IndoorPoi.Category.SERVICE, place("EV", null, listOf("electric_vehicle_charging_station")).category)
        assertEquals(IndoorPoi.Category.RESTROOM, IndoorPoi.category(emptyList(), "Restroom"))
        val stated = place("Zara", "clothing_store", listOf("clothing_store"), "11401 NW 12th St, Level 2, Miami, FL 33172")
        assertEquals(2, stated.statedFloor)
        assertEquals("id-Zara", stated.placeId)
        assertNull(GoogleIndoorPlaces.poi(Place("x", Place.LocalizedText("No pin"))))
    }

    @Test fun statedFloors() {
        assertEquals(2, StatedFloor.floor("11401 NW 12th St, Level 2, Miami, FL 33172"))
        assertEquals(3, StatedFloor.floor("701 S Miami Ave, 3rd Floor, Miami, FL"))
        assertEquals(2, StatedFloor.floor("2223 N Westshore Blvd Fl 2, Tampa, FL"))
        assertEquals(2, StatedFloor.floor("Upper Level, 19501 Biscayne Blvd"))
        assertEquals(1, StatedFloor.floor("Ground Floor, 1 Penn Plaza, New York"))
        // A suite or street number is not a floor.
        assertNull(StatedFloor.floor("8001 S Orange Blossom Trl, Ste 1420, Orlando, FL 32809"))
        assertNull(StatedFloor.floor("2 Florida Ave, Orlando"))
        assertNull(StatedFloor.floor("451 Flagler St, Miami, FL 33130"))
        assertNull(StatedFloor.floor(null))
        // A venue mapped from 0 calls the second storey 1; one mapped from 1 calls it 2.
        assertEquals(1.0, StatedFloor.level(2, listOf(0.0, 1.0)), 0.0)
        assertEquals(2.0, StatedFloor.level(2, listOf(1.0, 2.0)), 0.0)
        assertEquals(2.0, StatedFloor.level(2, emptyList()), 0.0)
        assertNull(StatedFloor.label(emptyList(), true))
        assertEquals("Level 1", StatedFloor.label(listOf(0.0), true))
        assertEquals("Level 1, 2", StatedFloor.label(listOf(0.0, 1.0), true))
        assertEquals("Level 2", StatedFloor.label(listOf(2.0), false))
        assertEquals("Level B1", StatedFloor.label(listOf(-1.0), true))
        assertEquals("Level 1.5", StatedFloor.label(listOf(0.5), true))
        assertTrue(StatedFloor.countsFromZero(listOf(listOf(1.0), listOf(0.0, 1.0), emptyList())))
        assertFalse(StatedFloor.countsFromZero(listOf(listOf(1.0), listOf(2.0), emptyList())))
    }

    @Test fun venueSearchAreaStaysBetweenAPlazaAndAPark() {
        fun halfSide(radius: Double): Double {
            val (center, boundary) = IndoorPlanner.venueSearchArea(KnownVenue("V", "V", LatLng(28.0, -81.0), radius))
            assertEquals(28.0, center.latitude, 0.0)
            return (boundary.maxOf { it.latitude } - boundary.minOf { it.latitude }) / 2 * 111_320
        }
        assertEquals(291.0, halfSide(291.0), 1.0)
        assertEquals(150.0, halfSide(60.0), 1.0)
        assertEquals(800.0, halfSide(2_500.0), 1.0)
    }

    // endregion

    // region Venue directory

    @Test fun airportIsReadFromAStructureName() {
        val center = LatLng(28.4148, -81.3135)
        val venue = KnownVenue.airport(fromStructureName = "MCO Terminal C", center = center)!!
        assertEquals("MCO", venue.shortName)
        assertEquals("MCO Airport", venue.name)
        assertEquals(2_500.0, venue.radius, 0.0)
        assertTrue(venue.isAirport)
        assertNull(KnownVenue.airport(fromStructureName = "Parking", center = center))
        assertNull(KnownVenue.airport(fromStructureName = "Terminal 4", center = center))
        assertNull(KnownVenue.airport(fromStructureName = "Mco Terminal", center = center))
        // Android finds airports from OpenStreetMap terminal names, which rarely carry the code.
        val found = KnownVenue.foundAirport(terminalName = "John F. Kennedy International Airport Terminal 4", center = center)
        assertEquals("Terminal 4", found.shortName)
        assertTrue(found.isAirport && found.usesBuiltInPlan)
        assertEquals("Airport terminal", KnownVenue.foundAirport(terminalName = null, center = center).name)
        assertEquals("ATL", KnownVenue.foundAirport(terminalName = "ATL Concourse D", center = center).shortName)
    }

    @Test fun onlyAirportsTheBaseMapDrawsInsideKeepOurPlanOff() {
        val center = LatLng(26.0721, -80.144)
        val fll = KnownVenue("Fort Lauderdale", "FLL", center, 900.0, KnownVenue.Kind.AIRPORT)
        assertTrue(fll.usesBuiltInPlan)                                    // not told either way: as before
        assertFalse(fll.copy(hasBuiltInPlan = false).usesBuiltInPlan)      // listed as OpenStreetMap only: ours draws
        assertTrue(fll.copy(hasBuiltInPlan = true).usesBuiltInPlan)
        assertFalse(KnownVenue("Mall", "Mall", center, 200.0, KnownVenue.Kind.MALL, hasBuiltInPlan = true).usesBuiltInPlan)
    }

    @Test fun smallestVenueWinsWhereTheyOverlap() {
        val big = KnownVenue("Big", "Big", LatLng(40.7, -74.0), 1_000.0, KnownVenue.Kind.MALL)
        val small = KnownVenue("Small", "Small", LatLng(40.7005, -74.0), 100.0, KnownVenue.Kind.STATION)
        assertEquals("Small", KnownVenue.at(LatLng(40.7005, -74.0), listOf(big, small))?.shortName)
        assertEquals("Big", KnownVenue.at(LatLng(40.705, -74.0), listOf(big, small))?.shortName)
        assertNull(KnownVenue.at(LatLng(41.0, -74.0), listOf(big, small)))
        assertEquals(19, KnownVenue.bundled.size)
        assertEquals("JFK", KnownVenue.at(LatLng(40.6442, -73.7826), KnownVenue.bundled)?.shortName)
        // The Oculus sits beside Brookfield Place; each point belongs to the nearer, smaller venue.
        assertEquals("Westfield WTC", KnownVenue.at(LatLng(40.7116, -74.0110), KnownVenue.bundled)?.shortName)
        assertEquals(1_400.0, KnownVenue.MAX_CAMERA_DISTANCE, 0.0)
    }

    private val rows = """[
        {"short_name":"JFK","name":"JFK Airport","latitude":40.6413,"longitude":-73.7781,"radius_m":2200,"kind":"airport","sources":["mapbox","osm"]},
        {"short_name":"FLL","name":"Fort Lauderdale-Hollywood International Airport","latitude":26.0721,"longitude":-80.144,"radius_m":900.5,"kind":"airport","sources":["osm"]},
        {"short_name":"Aventura","name":"Aventura Mall","latitude":25.9565,"longitude":-80.1429,"radius_m":350,"kind":"mall"},
        {"short_name":"Odd","name":"Odd","latitude":10,"longitude":10,"radius_m":50,"kind":"theme_park","sources":[],"extra":true},
        {"short_name":"Bad","name":"Bad","latitude":95,"longitude":10,"radius_m":50,"kind":"mall"},
        {"short_name":"Zero","name":"Zero","latitude":10,"longitude":10,"radius_m":0,"kind":"mall"}
    ]"""

    @Test fun venueRowsAreReadAndMergedOverTheBundledList() {
        val remote = VenueDirectory.parseRows(rows)!!
        assertEquals(listOf("JFK", "FLL", "Aventura", "Odd"), remote.map { it.shortName })    // impossible rows are dropped
        assertEquals(true, remote[0].hasBuiltInPlan)
        assertEquals(false, remote[1].hasBuiltInPlan)
        assertNull(remote[2].hasBuiltInPlan)
        assertEquals(false, remote[3].hasBuiltInPlan)
        assertEquals(KnownVenue.Kind.OTHER, remote[3].kind)
        assertEquals(900.5, remote[1].radius, 0.0)
        assertFalse(remote[1].usesBuiltInPlan)          // FLL draws our own plan
        assertTrue(remote[0].usesBuiltInPlan)

        val merged = VenueDirectory.merge(KnownVenue.bundled, remote)
        assertEquals(19 + 3, merged.size)
        // The remote row replaces the bundled one with the same short name; the rest of the bundle stays.
        assertEquals("JFK Airport", merged.single { it.shortName == "JFK" }.name)
        assertEquals(2_200.0, merged.single { it.shortName == "JFK" }.radius, 0.0)
        assertEquals("LaGuardia Airport", merged.single { it.shortName == "LGA" }.name)
        assertNull(VenueDirectory.parseRows("{\"message\":\"JWT expired\"}"))
        assertNull(VenueDirectory.parseRows("[{\"short_name\":\"X\"}]"))
        assertEquals(
            "https://abc.supabase.co/rest/v1/venues?select=short_name,name,latitude,longitude,radius_m,kind,sources&enabled=eq.true",
            VenueDirectory.url("https://abc.supabase.co/"),
        )
    }

    @Test fun venueTableIsFetchedOncePerLaunchAndTheLastCopyIsUsedFirst() = runBlocking {
        val file = File(Files.createTempDirectory("venues").toFile(), "venues.json")
        var fetches = 0
        var allowed = false
        var fail = false
        fun directory() = VenueDirectory(file, { fetches += 1; if (fail) throw java.io.IOException("offline") else rows }, { allowed })
        val first = directory()
        assertEquals(KnownVenue.bundled, first.venues.value)
        first.refreshIfNeeded()
        assertEquals(0, fetches)                                    // switched off: nothing is fetched
        assertEquals(19, first.venues.value.size)
        allowed = true
        first.refreshIfNeeded()
        first.refreshIfNeeded()
        assertEquals(1, fetches)                                    // once per launch
        assertEquals(22, first.venues.value.size)
        assertTrue(file.isFile)

        // Next launch, offline: the stored copy still gives the Florida venues.
        fail = true
        val second = directory()
        second.refreshIfNeeded()
        assertEquals(2, fetches)
        assertEquals(22, second.venues.value.size)
        assertEquals("FLL", KnownVenue.at(LatLng(26.0721, -80.144), second.venues.value)?.shortName)
        // No Supabase at all: the bundled list alone.
        val bare = VenueDirectory(null, null)
        bare.refreshIfNeeded()
        assertEquals(19, bare.venues.value.size)
    }

    // endregion

    // region Arrival

    private val mco = KnownVenue("Orlando International Airport", "MCO", LatLng(28.4265, -81.3085), 2_000.0, KnownVenue.Kind.AIRPORT)

    @Test fun opensTheVenueOncePerVisit() {
        val arrival = VenueArrival()
        assertEquals(mco, arrival.venueToPresent(20.0, mco, cameraIsFree = true))
        assertNull(arrival.venueToPresent(20.0, mco, cameraIsFree = true))
        // Leaving and coming back is a new visit.
        assertNull(arrival.venueToPresent(20.0, null, cameraIsFree = true))
        assertEquals(mco, arrival.venueToPresent(20.0, mco, cameraIsFree = true))
    }

    @Test fun waitsForAFreeCameraAndAGoodFix() {
        val arrival = VenueArrival()
        assertNull(arrival.venueToPresent(20.0, mco, cameraIsFree = false))
        assertNull(arrival.venueToPresent(900.0, mco, cameraIsFree = true))
        assertNull(arrival.venueToPresent(-1.0, mco, cameraIsFree = true))
        assertNull(arrival.venueToPresent(Double.NaN, mco, cameraIsFree = true))
        // Still owed once the camera frees up.
        assertEquals(mco, arrival.venueToPresent(250.0, mco, cameraIsFree = true))
    }

    @Test fun aVagueFixDoesNotEndTheVisit() {
        val arrival = VenueArrival()
        assertNotNull(arrival.venueToPresent(20.0, mco, cameraIsFree = true))
        assertNull(arrival.venueToPresent(2_000.0, null, cameraIsFree = true))
        assertNull(arrival.venueToPresent(20.0, mco, cameraIsFree = true))
    }

    @Test fun findsListedVenuesAndNearbyFoundTerminals() {
        val here = LatLng(33.6407, -84.4277)
        val atl = KnownVenue("ATL Airport", "ATL", LatLng(33.6410, -84.4280), 2_500.0, KnownVenue.Kind.AIRPORT)
        assertEquals(atl, VenueArrival.venue(here, listOf(mco), atl))
        assertNull(VenueArrival.venue(LatLng(33.66, -84.43), listOf(mco), atl))     // within its radius, but not within reach
        assertEquals(mco, VenueArrival.venue(mco.center, listOf(mco), atl))
        assertNull(VenueArrival.venue(here, listOf(mco), null))
        assertEquals(420.0, VenueArrival.CAMERA_DISTANCE, 0.0)
        assertEquals(250.0, VenueArrival.MAXIMUM_ACCURACY, 0.0)
        assertEquals(600.0, VenueArrival.STRUCTURE_REACH, 0.0)
    }

    // endregion

    // region Camera

    @Test fun cameraDistanceConvertsToGoogleZoomAndBack() {
        // 760 dp of map at New York's latitude.
        assertEquals(18.9, IndoorCamera.zoom(220.0, 40.75).toDouble(), 0.1)
        assertEquals(18.0, IndoorCamera.zoom(420.0, 40.75).toDouble(), 0.1)
        assertEquals(16.2, IndoorCamera.zoom(1_400.0, 40.75).toDouble(), 0.1)
        for (distance in listOf(160.0, 220.0, 420.0, 1_400.0)) {
            assertEquals(distance, IndoorCamera.distance(IndoorCamera.zoom(distance, 28.4, 640.0), 28.4, 640.0), distance * 0.001)
        }
        // A taller map shows the same ground at a closer zoom; the equator needs a closer zoom still.
        assertTrue(IndoorCamera.zoom(420.0, 40.75, 900.0) > IndoorCamera.zoom(420.0, 40.75, 600.0))
        assertTrue(IndoorCamera.zoom(420.0, 0.0) > IndoorCamera.zoom(420.0, 40.75))
        assertEquals(0, IndoorCamera.zoomStep(100.0))
        assertEquals(100.0, IndoorCamera.steppedDistance(0), 0.0)
        assertTrue(IndoorCamera.steppedDistance(IndoorCamera.zoomStep(300.0)) < IndoorPlanner.SERVICES_DISTANCE)
    }

    // endregion

    // region The state holder, over the real bundled cells

    private class Harness(search: (suspend (LatLng, Double) -> List<IndoorPoi>)? = null, venues: String? = null, allowed: () -> Boolean = { true }) {
        private val executor = Executors.newSingleThreadExecutor()
        val main = executor.asCoroutineDispatcher()
        val scope = CoroutineScope(SupervisorJob() + main)
        val network = FakeNetwork()
        private val assets = File("src/main/assets/indoor")
        val store = IndoorCellStore(Files.createTempDirectory("indoor").toFile(), { name -> File(assets, "$name.json").takeIf { it.isFile }?.readText() }, network, allowed)
        val directory = VenueDirectory(null, venues?.let { text -> { text } }, allowed)
        val state: IndoorState = runBlocking(main) { IndoorState(scope, store, directory, search, allowed) }

        fun <T> read(block: IndoorState.() -> T): T = runBlocking(main) { state.block() }
        fun look(at: LatLng, zoom: Float) = runBlocking(main) { state.cameraChanged(at, zoom) }
        fun await(what: String, condition: IndoorState.() -> Boolean) = runBlocking {
            try {
                withTimeout(20_000) { while (!withContext(main) { state.condition() }) delay(20) }
            } catch (e: kotlinx.coroutines.TimeoutCancellationException) {
                throw AssertionError("Timed out waiting for: $what")
            }
        }
        fun close() { scope.cancel(); executor.shutdown() }
    }

    private val grandCentral = LatLng(40.7527, -73.9772)
    private val terminal4 = LatLng(40.6442, -73.7826)

    @Test fun aStationDrawsOurOwnPlanWithOneFloorButton() {
        val h = Harness()
        try {
            h.look(grandCentral, 18f)
            h.await("the Grand Central plan") { isShowing }
            h.read {
                assertTrue(drawsOwnFloorPlan)
                assertFalse("Google's plan is switched off under ours", googleIndoorEnabled)
                assertTrue(flattenBuildings)
                assertEquals("Grand Central", browseTitle)
                assertEquals("Grand Central Terminal", directoryTitle)
                val control = floorControl!!
                assertTrue(control.options.size > 1)
                val values = control.options.map { it.key.toDouble() }
                assertEquals(values.sortedDescending(), values)
                assertEquals(selectedLevel.toString(), control.selectedKey)
                assertTrue(visibleFeatures.any { it.kind == IndoorFeature.Kind.FOOTPRINT })
                assertTrue(visibleFeatures.all { it.kind == IndoorFeature.Kind.FOOTPRINT || it.levels.contains(selectedLevel!!) })
                assertTrue(pois.isNotEmpty())
            }
            // Picking a floor from the button, then a directory row on another floor.
            val other = h.read { floorControl!!.options.first { it.key != floorControl!!.selectedKey }.key }
            h.read { selectFloor(other) }
            assertEquals(other.toDouble(), h.read { selectedLevel }!!, 0.0)
            val poi = h.read { pois.first { it.floors.isNotEmpty() && !it.floors.contains(selectedLevel!!) } }
            val flight = h.read { select(poi) }
            assertEquals(poi.coordinate, flight.target)
            assertEquals(IndoorCamera.zoom(220.0, poi.coordinate.latitude), flight.zoom, 0.001f)
            assertTrue(h.read { poi.floors.contains(selectedLevel!!) })
            // A pan inside the building keeps the chosen floor.
            val chosen = h.read { selectedLevel }
            h.look(LatLng(grandCentral.latitude + 0.0001, grandCentral.longitude), 18.2f)
            Thread.sleep(300)
            assertEquals(chosen, h.read { selectedLevel })
            // Past 1,400 m the plan and the venue both go.
            h.look(grandCentral, 14f)
            h.read {
                assertFalse(isShowing); assertNull(browseTitle); assertNull(floorControl)
                assertFalse(flattenBuildings); assertTrue(googleIndoorEnabled)
            }
            assertTrue("bundled cells never touch the network", h.network.publishedCalls.isEmpty() && h.network.overpassCalls.isEmpty())
        } finally { h.close() }
    }

    @Test fun aListedAirportLeavesThePlanToGoogle() {
        // A searched place somewhere inside the terminal; anything outside its outline is not the venue's.
        val inside = IndoorPlanner.selectVenue(features(cellText("indoor_6774_-12298")), terminal4, 220.0)!!.contents.first().centroid
        val h = Harness(search = { center, _ ->
            listOf(
                IndoorPoi("google:1", "Shake Shack", IndoorPoi.Category.FOOD, null, inside, placeId = "1"),
                IndoorPoi("google:2", "Across the road", IndoorPoi.Category.FOOD, null, LatLng(center.latitude + 0.02, center.longitude), placeId = "2"),
            )
        })
        try {
            h.look(terminal4, 18f)
            h.await("Terminal 4 and its places") { isShowing && pois.any { it.id == "google:1" } }
            h.read {
                assertFalse("JFK is drawn by the base map, so our plan stays off", drawsOwnFloorPlan)
                assertTrue(googleIndoorEnabled)
                assertEquals("JFK", browseTitle)
                assertEquals("John F. Kennedy International Airport", directoryTitle)
                assertNull("no Google building in a unit test, so no floor button", floorControl)
                assertFalse(flattenBuildings)
                assertTrue(pois.any { it.category == IndoorPoi.Category.GATE })
                // The searched place lands on a floor of the terminal.
                assertTrue(pois.first { it.id == "google:1" }.floors.isNotEmpty())
                assertFalse(pois.any { it.id == "google:2" })
            }
        } finally { h.close() }
    }

    @Test fun anAirportListedAsOpenStreetMapOnlyDrawsOurPlan() {
        // The same terminal, but the venue table says its only source is OpenStreetMap.
        val row = """[{"short_name":"JFK","name":"JFK","latitude":40.6440,"longitude":-73.7830,"radius_m":1500,"kind":"airport","sources":["osm"]}]"""
        val h = Harness(venues = row)
        try {
            h.look(terminal4, 18f)
            h.await("our plan at an osm-only airport") { drawsOwnFloorPlan }
            h.read {
                assertFalse(googleIndoorEnabled)
                assertNotNull(floorControl)
                assertTrue(visibleLabels.badges.isNotEmpty())
            }
        } finally { h.close() }
    }

    @Test fun nothingIsDrawnWhileSwitchedOff() {
        val h = Harness(allowed = { false })
        try {
            h.look(grandCentral, 18f)
            Thread.sleep(500)
            h.read { assertFalse(isShowing); assertNull(floorControl) }
            // The bundled venue list still names the place.
            assertEquals("Grand Central", h.read { browseTitle })
        } finally { h.close() }
    }

    @Test fun arrivalFliesInOncePerVisitAtFloorPlanZoom() {
        val h = Harness()
        try {
            assertNull(h.read { locationChanged(grandCentral, 20.0, cameraIsFree = false) })
            val flight = h.read { locationChanged(grandCentral, 20.0, cameraIsFree = true) }!!
            assertEquals(grandCentral, flight.target)
            assertEquals(IndoorCamera.zoom(420.0, grandCentral.latitude), flight.zoom, 0.001f)
            assertNull(h.read { locationChanged(grandCentral, 20.0, cameraIsFree = true) })
            assertNull(h.read { locationChanged(LatLng(41.5, -73.0), 20.0, cameraIsFree = true) })
            assertNotNull(h.read { locationChanged(grandCentral, 20.0, cameraIsFree = true) })
        } finally { h.close() }
    }

    // endregion
}
