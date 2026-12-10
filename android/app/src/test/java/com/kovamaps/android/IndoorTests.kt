package com.kovamaps.android

import com.kovamaps.android.data.geo.Geo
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
import com.kovamaps.android.ui.indoor.GoogleIndoorSource
import com.kovamaps.android.ui.indoor.GoogleLevel
import com.kovamaps.android.ui.indoor.IndoorControlRules
import com.kovamaps.android.ui.indoor.IndoorShapeCache
import com.kovamaps.android.ui.map.PlaceLookupGuard
import com.kovamaps.android.ui.map.Sheet
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableSharedFlow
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
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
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
        // R2 first, then the site's older copy: the order iOS asks in.
        assertEquals(
            listOf("https://tiles.kovamaps.com/indoor/v1/indoor_6774_-12298.json", "https://kovamaps.com/indoor/indoor_6774_-12298.json"),
            IndoorCellStore.publishedUrls(jfk),
        )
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
        assertTrue(query.endsWith(");out body geom;"))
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

    /** [published] is what R2 answers, [site] what the older copy on kovamaps.com does. */
    private class FakeNetwork(
        @Volatile var published: String? = null,
        @Volatile var overpass: String? = null,
        @Volatile var site: String? = null,
    ) : IndoorCellNetwork {
        /** The cells asked of R2, the first source: one entry per load that reached the network. */
        val publishedCalls = java.util.concurrent.CopyOnWriteArrayList<IndoorCell>()
        /** Every published file asked for, R2's and the site's. */
        val publishedUrls = java.util.concurrent.CopyOnWriteArrayList<String>()
        val overpassCalls = java.util.concurrent.CopyOnWriteArrayList<String>()
        /** When set, each published-file request waits on it: a load in flight. */
        @Volatile var gate: CompletableDeferred<Unit>? = null
        /** Runs after a published-file request has answered and before the caller sees the answer. */
        @Volatile var afterPublished: (() -> Unit)? = null
        val calls: Int get() = publishedUrls.size + overpassCalls.size
        override suspend fun published(url: String): String? {
            publishedUrls.add(url)
            val r2 = url.startsWith(IndoorCellStore.R2_BASE_URL)
            if (r2) {
                val (row, column) = Regex("""indoor_(-?\d+)_(-?\d+)\.json$""").find(url)!!.destructured
                publishedCalls.add(IndoorCell(row.toInt(), column.toInt()))
            }
            gate?.await()
            afterPublished?.invoke()
            return if (r2) published else site
        }
        override suspend fun overpass(query: String, endpoint: String): String? { overpassCalls.add(endpoint); return overpass }
    }

    private suspend fun IndoorCellStore.load(cell: IndoorCell): Boolean = fetch(cell) == IndoorCellStore.Fetch.LOADED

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

        // Nothing bundled: R2 answers, and the answer is kept on disk.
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

        // No published file: Overpass is the last resort, first server that answers.
        val last = FakeNetwork(published = null, overpass = oneRoom)
        store = IndoorCellStore(Files.createTempDirectory("indoor").toFile(), { null }, last, now = { clock })
        assertTrue(store.load(IndoorCell(5, 5)))
        assertEquals(listOf(IndoorCellStore.OVERPASS_ENDPOINTS[0]), last.overpassCalls)
    }

    @Test fun publishedCellsComeFromR2ThenTheSiteThenOverpass() = runBlocking {
        val dir = Files.createTempDirectory("indoor").toFile()
        val cell = IndoorCell(7907, -20384)
        val r2 = "https://tiles.kovamaps.com/indoor/v1/indoor_7907_-20384.json"
        val site = "https://kovamaps.com/indoor/indoor_7907_-20384.json"
        // R2 has it: nobody else is asked, and it is saved.
        var network = FakeNetwork(published = twoRooms, overpass = oneRoom, site = oneRoom)
        assertTrue(IndoorCellStore(dir, { null }, network).load(cell))
        assertEquals(listOf(r2), network.publishedUrls.toList())
        assertTrue(network.overpassCalls.isEmpty())
        assertTrue(File(dir, "IndoorMaps/7907_-20384.json").isFile)
        // Not on R2 (a 404 is no answer): the site's copy.
        network = FakeNetwork(published = null, overpass = twoRooms, site = oneRoom)
        var store = IndoorCellStore(null, { null }, network)
        assertTrue(store.load(cell))
        assertEquals(listOf(r2, site), network.publishedUrls.toList())
        assertEquals(1, store.cachedFeatures(listOf(cell)).size)
        assertTrue(network.overpassCalls.isEmpty())
        // R2 answers 200 with something that is not a whole cell: the site's copy all the same.
        for (broken in listOf("<!doctype html>", "{}", """{"elements":[],"remark":"runtime error: Query timed out"}""")) {
            network = FakeNetwork(published = broken, site = oneRoom)
            assertTrue(broken, IndoorCellStore(null, { null }, network).load(cell))
            assertEquals(listOf(r2, site), network.publishedUrls.toList())
        }
        // On neither: Overpass, first server that answers.
        network = FakeNetwork(overpass = twoRooms)
        store = IndoorCellStore(null, { null }, network)
        assertTrue(store.load(cell))
        assertEquals(listOf(r2, site), network.publishedUrls.toList())
        assertEquals(listOf(IndoorCellStore.OVERPASS_ENDPOINTS[0]), network.overpassCalls.toList())
        assertEquals(2, store.cachedFeatures(listOf(cell)).size)
        // A cell R2 has as built-and-empty is an answer: kept, and Overpass is not asked about it.
        network = FakeNetwork(published = """{"version":0.6,"generator":"Scripts/fetch_indoor_venues.py","landside":true,"elements":[]}""", overpass = oneRoom)
        store = IndoorCellStore(dir, { null }, network)
        val empty = IndoorCell(3547, -26309)
        assertTrue(store.load(empty))
        assertTrue(store.cachedFeatures(listOf(empty)).isEmpty())
        assertEquals(1, network.calls)
        assertTrue(IndoorCellStore(dir, { null }, null).loadStored(empty))
    }

    @Test fun aSwitchFlippedBetweenR2AndTheSiteSendsNothingFurther() = runBlocking {
        var allowed = true
        val network = FakeNetwork(site = oneRoom, overpass = oneRoom)
        network.afterPublished = { allowed = false }
        val store = IndoorCellStore(null, { null }, network, allowed = { allowed })
        assertEquals(IndoorCellStore.Fetch.OFF, store.fetch(IndoorCell(4, 4)))
        assertEquals(1, network.calls)
    }

    @Test fun aNewBuildMarksSavedCellsExpiredOnceAndKeepsThemToDraw() = runBlocking {
        val dir = Files.createTempDirectory("indoor").toFile()
        val cell = IndoorCell(1, 2)
        val other = IndoorCell(3, 4)
        val clock = 1_000_000_000_000L
        // Build 7 downloads two cells; opened again by build 7 they are fresh.
        val first = IndoorCellStore(dir, { null }, FakeNetwork(published = oneRoom), now = { clock }, build = "7")
        assertTrue(first.load(cell)); assertTrue(first.load(other))
        var store = IndoorCellStore(dir, { null }, FakeNetwork(), now = { clock }, build = "7")
        assertFalse(store.hasExpiredCopy(cell))
        assertTrue(store.loadStored(cell) && store.isFresh(cell))

        // Build 8, offline: both are expired copies, and still drawn.
        val offline = FakeNetwork()
        store = IndoorCellStore(dir, { null }, offline, now = { clock }, build = "8")
        assertTrue(store.hasExpiredCopy(cell)); assertTrue(store.hasExpiredCopy(other))
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        assertEquals(1, store.cachedFeatures(listOf(cell)).size)
        assertFalse(store.isFresh(cell))
        // Build 8, online: the cell under the map is replaced from R2; the other waits its turn.
        val online = FakeNetwork(published = twoRooms)
        store = IndoorCellStore(dir, { null }, online, now = { clock }, build = "8")
        assertTrue(store.load(cell))
        assertEquals(listOf(cell), online.publishedCalls.toList())
        assertEquals(2, store.cachedFeatures(listOf(cell)).size)
        // Only once per build: the refreshed copy is fresh on the next launch, the other still expired.
        store = IndoorCellStore(dir, { null }, FakeNetwork(), now = { clock }, build = "8")
        assertFalse(store.hasExpiredCopy(cell))
        assertTrue(store.hasExpiredCopy(other))
        assertTrue(store.loadStored(cell) && store.isFresh(cell))
        // The bundle takes over from an expired copy, as it does after 14 days.
        store = IndoorCellStore(dir, { twoRooms }, FakeNetwork(), now = { clock }, build = "8")
        assertTrue(store.load(other))
        assertEquals(2, store.cachedFeatures(listOf(other)).size)
        // With no build given, nothing is touched.
        val plain = Files.createTempDirectory("indoor").toFile()
        assertTrue(IndoorCellStore(plain, { null }, FakeNetwork(published = oneRoom), now = { clock }, build = "1").load(cell))
        assertFalse(IndoorCellStore(plain, { null }, null, now = { clock }).hasExpiredCopy(cell))
        assertFalse(IndoorCellStore(plain, { null }, null, now = { clock }, build = "1").hasExpiredCopy(cell))
    }

    @Test fun anExpiredDiskCopyIsDrawnWhenTheNetworkFailsAndReplacedOnceItAnswers() = runBlocking {
        val dir = Files.createTempDirectory("indoor").toFile()
        val cell = IndoorCell(1, 2)
        var clock = 1_000_000_000_000L
        // Downloaded once, then not opened again for more than 14 days.
        assertTrue(IndoorCellStore(dir, { null }, FakeNetwork(published = oneRoom), now = { clock }).load(cell))
        clock += IndoorCellStore.MAX_CACHE_AGE_MS + 1

        // No signal: every source is asked and fails, and the old plan is in memory all the same.
        val network = FakeNetwork()
        val store = IndoorCellStore(dir, { null }, network, now = { clock })
        assertTrue(store.hasExpiredCopy(cell))
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        assertEquals(2 + IndoorCellStore.OVERPASS_ENDPOINTS.size, network.calls)
        assertTrue(store.hasLoaded(cell))
        assertFalse("an expired copy is still due a refresh", store.isFresh(cell))
        assertEquals(1, store.cachedFeatures(listOf(cell)).size)
        // The failure starts the usual pause; nothing is asked during it.
        assertEquals(IndoorCellStore.Fetch.COOLING, store.fetch(cell))
        assertEquals(2 + IndoorCellStore.OVERPASS_ENDPOINTS.size, network.calls)

        // Online again once the pause is over: the new plan replaces the old one.
        network.published = twoRooms
        clock += 3_000
        assertEquals(IndoorCellStore.Fetch.LOADED, store.fetch(cell))
        assertTrue(store.isFresh(cell))
        assertEquals(2, store.cachedFeatures(listOf(cell)).size)
        val asked = network.calls
        assertEquals(IndoorCellStore.Fetch.LOADED, store.fetch(cell))
        assertEquals(asked, network.calls)
        // And it is the fresh copy on disk for the next launch.
        val next = IndoorCellStore(dir, { null }, FakeNetwork(), now = { clock })
        assertFalse(next.hasExpiredCopy(cell))
        assertTrue(next.load(cell))
        assertEquals(2, next.cachedFeatures(listOf(cell)).size)
    }

    @Test fun anExpiredDiskCopyLoadsWithoutTheNetworkForNeighboursAndWithTheSwitchOff() = runBlocking {
        val dir = Files.createTempDirectory("indoor").toFile()
        val cell = IndoorCell(1, 2)
        var clock = 1_000_000_000_000L
        assertTrue(IndoorCellStore(dir, { null }, FakeNetwork(published = twoRooms), now = { clock }).load(cell))
        clock += IndoorCellStore.MAX_CACHE_AGE_MS + 1

        // Switched off: nothing is asked, it is not a failure, and the old plan is drawn.
        val network = FakeNetwork(published = oneRoom)
        val off = IndoorCellStore(dir, { null }, network, allowed = { false }, now = { clock })
        assertEquals(IndoorCellStore.Fetch.OFF, off.fetch(cell))
        assertEquals(0, network.calls)
        assertEquals(2, off.cachedFeatures(listOf(cell)).size)
        assertEquals(0L, off.retryDelay(cell))
        // A neighbour is only ever read from storage: its old copy counts there too.
        val stored = IndoorCellStore(dir, { null }, null, now = { clock })
        assertTrue(stored.loadStored(cell))
        assertFalse(stored.isFresh(cell))
        assertFalse(stored.loadStored(IndoorCell(7, 7)))
        // A bundled copy is preferred to an expired download, and is not refreshed.
        val bundled = IndoorCellStore(dir, { oneRoom }, network, now = { clock })
        assertEquals(IndoorCellStore.Fetch.LOADED, bundled.fetch(cell))
        assertEquals(1, bundled.cachedFeatures(listOf(cell)).size)
        assertTrue(bundled.isFresh(cell))
        assertEquals(0, network.calls)
        // A stale cell pushed out of memory takes its mark with it and loads as stale again.
        val small = IndoorCellStore(dir, { name -> if (name == "indoor_9_9") oneRoom else null }, null, now = { clock }, maxCellsInMemory = 1)
        assertTrue(small.loadStored(cell))
        assertTrue(small.loadStored(IndoorCell(9, 9)))
        assertFalse(small.hasLoaded(cell))
        assertTrue(small.loadStored(cell))
        assertFalse(small.isFresh(cell))
    }

    @Test fun failedLoadsAreRetriedAndNeighboursNeverUseTheNetwork() = runBlocking {
        val dir = Files.createTempDirectory("indoor").toFile()
        val network = FakeNetwork()
        var clock = 1_000_000_000_000L
        val store = IndoorCellStore(dir, { name -> if (name == "indoor_0_1") oneRoom else null }, network, now = { clock })
        val cell = IndoorCell(0, 0)
        assertFalse(store.load(cell))
        assertFalse(store.hasLoaded(cell))
        assertEquals(IndoorCellStore.OVERPASS_ENDPOINTS.size, network.overpassCalls.size) // every server was tried
        // A failure isn't cached: once its short pause is over the next attempt asks again, and can succeed.
        network.published = "not json"
        network.overpass = oneRoom
        clock += store.retryDelay(cell)
        assertTrue(store.load(cell))
        assertEquals(2, network.publishedCalls.size)

        val calls = network.publishedCalls.size + network.overpassCalls.size
        for (neighbour in cell.neighbours) store.loadStored(neighbour)
        assertEquals(calls, network.publishedCalls.size + network.overpassCalls.size)
        assertTrue(store.hasLoaded(IndoorCell(0, 1)))    // bundled
        assertFalse(store.hasLoaded(IndoorCell(1, 1)))   // not stored anywhere, so not loaded
    }

    @Test fun switchedOffKeepsBundledAndDiskCellsAndSendsNothing() = runBlocking {
        var allowed = true
        val dir = Files.createTempDirectory("indoor").toFile()
        val network = FakeNetwork(published = twoRooms)
        // Cell 9,9 is downloaded while the switch is on, so it is on disk afterwards.
        assertTrue(IndoorCellStore(dir, { null }, network, allowed = { allowed }).load(IndoorCell(9, 9)))
        assertEquals(1, network.calls)

        allowed = false
        val store = IndoorCellStore(dir, { name -> if (name == "indoor_1_1" || name == "indoor_3_3") oneRoom else null }, network, allowed = { allowed })
        assertTrue("bundled", store.load(IndoorCell(1, 1)))
        assertTrue("on disk", store.load(IndoorCell(9, 9)))
        assertEquals(2, store.cachedFeatures(listOf(IndoorCell(9, 9))).size)
        assertTrue("bundled neighbour", store.loadStored(IndoorCell(3, 3)))
        // Stored nowhere: that would need the network, so it is refused, and it is not a failure.
        assertEquals(IndoorCellStore.Fetch.OFF, store.fetch(IndoorCell(2, 2)))
        assertEquals(0L, store.retryDelay(IndoorCell(2, 2)))
        assertEquals("nothing was sent while off", 1, network.calls)

        allowed = true
        assertEquals(IndoorCellStore.Fetch.LOADED, store.fetch(IndoorCell(2, 2)))
        assertEquals(listOf(IndoorCell(9, 9), IndoorCell(2, 2)), network.publishedCalls.toList())
    }

    @Test fun aSwitchFlippedBetweenTheCdnAndOverpassSendsNothingFurther() = runBlocking {
        var allowed = true
        val network = FakeNetwork(published = null, overpass = oneRoom)
        network.afterPublished = { allowed = false }
        val store = IndoorCellStore(Files.createTempDirectory("indoor").toFile(), { null }, network, allowed = { allowed })
        val cell = IndoorCell(4, 4)
        assertEquals(IndoorCellStore.Fetch.OFF, store.fetch(cell))
        assertEquals(1, network.publishedCalls.size)
        assertTrue("no Overpass server is asked once the switch is off", network.overpassCalls.isEmpty())
        assertFalse(store.hasLoaded(cell))
        assertEquals("being switched off is not a failure of the cell", 0L, store.retryDelay(cell))
        // Flipped between two Overpass servers: the first was asked, the second is not.
        network.afterPublished = null
        allowed = true
        val flaky = object : IndoorCellNetwork {
            val asked = ArrayList<String>()
            override suspend fun published(url: String): String? = null
            override suspend fun overpass(query: String, endpoint: String): String? { asked.add(endpoint); allowed = false; return null }
        }
        val second = IndoorCellStore(null, { null }, flaky, allowed = { allowed })
        assertEquals(IndoorCellStore.Fetch.OFF, second.fetch(cell))
        assertEquals(listOf(IndoorCellStore.OVERPASS_ENDPOINTS[0]), flaky.asked)
    }

    @Test fun jsonThatIsNotACellIsAFailureAndIsNotCached() = runBlocking {
        assertNull(OverpassIndoorResponse.featuresOrNull("{}"))
        assertNull(OverpassIndoorResponse.featuresOrNull("""{"error":"Not found"}"""))
        assertNull(OverpassIndoorResponse.featuresOrNull("""{"elements":null}"""))
        assertNull(OverpassIndoorResponse.featuresOrNull("[]"))
        // Overpass reports a timed-out query with HTTP 200 and an empty list: not the whole cell.
        assertNull(OverpassIndoorResponse.featuresOrNull("""{"elements":[],"remark":"runtime error: Query timed out in \"query\" at line 1"}"""))
        assertEquals(emptyList<IndoorFeature>(), OverpassIndoorResponse.featuresOrNull("""{"version":0.6,"elements":[]}"""))

        val dir = Files.createTempDirectory("indoor").toFile()
        var clock = 1_000_000_000_000L
        val network = FakeNetwork(published = "{}", overpass = """{"error":"rate limited"}""")
        val store = IndoorCellStore(dir, { null }, network, now = { clock })
        val cell = IndoorCell(7, 7)
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        assertFalse(store.hasLoaded(cell))
        assertFalse("nothing is written for a reply that is not a cell", File(dir, "IndoorMaps/7_7.json").exists())
        assertEquals(IndoorCellStore.OVERPASS_ENDPOINTS.size, network.overpassCalls.size)
        // A real, empty cell is a success and is kept.
        network.published = """{"elements":[]}"""
        clock += store.retryDelay(cell)
        assertEquals(IndoorCellStore.Fetch.LOADED, store.fetch(cell))
        assertTrue(store.cachedFeatures(listOf(cell)).isEmpty())
        assertTrue(File(dir, "IndoorMaps/7_7.json").isFile)
    }

    @Test fun aFailedCellIsLeftAloneUntilItsPauseIsOver() = runBlocking {
        var clock = 1_000_000_000_000L
        val network = FakeNetwork()
        val store = IndoorCellStore(null, { null }, network, now = { clock })
        val cell = IndoorCell(8, 8)
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        val attempt = 2 + IndoorCellStore.OVERPASS_ENDPOINTS.size       // R2, the site's copy and every Overpass server
        assertEquals(attempt, network.calls)
        assertEquals(3_000L, store.retryDelay(cell))
        // Asked again at once (a pan away and back): nobody is contacted.
        assertEquals(IndoorCellStore.Fetch.COOLING, store.fetch(cell))
        assertEquals(attempt, network.calls)
        clock += 3_000
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        assertEquals(6_000L, store.retryDelay(cell))
        clock += 6_000
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        assertEquals(3 * attempt, network.calls)
        // Three failures in a row: minutes now, doubling, never more than half an hour.
        assertEquals(300_000L, store.retryDelay(cell))
        clock += 299_000
        assertEquals(IndoorCellStore.Fetch.COOLING, store.fetch(cell))
        assertEquals(3 * attempt, network.calls)
        assertEquals(600_000L, IndoorCellStore.pauseAfter(4))
        assertEquals(1_800_000L, IndoorCellStore.pauseAfter(9))
        // Another cell is not held back by this one, and a success clears the pause.
        network.published = oneRoom
        assertEquals(IndoorCellStore.Fetch.LOADED, store.fetch(IndoorCell(8, 9)))
        clock += 1_000
        assertEquals(IndoorCellStore.Fetch.LOADED, store.fetch(cell))
        assertEquals(0L, store.retryDelay(cell))
    }

    @Test fun theFirstFailureAfterAnHourOfQuietStartsThePausesAgain() = runBlocking {
        var clock = 1_000_000_000_000L
        val network = FakeNetwork()
        val store = IndoorCellStore(null, { null }, network, now = { clock })
        val cell = IndoorCell(8, 8)
        // Three failures in a row: the pause is five minutes.
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        clock += 3_000
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        clock += 6_000
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        assertEquals(300_000L, store.retryDelay(cell))
        // Just short of an hour after that pause ended, with nobody asking in between, the
        // count still stands: the next failure is the fourth.
        clock += 300_000 + IndoorCellStore.FAILURE_MEMORY_MS - 1
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        assertEquals(600_000L, store.retryDelay(cell))
        // A full hour of quiet after this one's pause, and no other cell has failed meanwhile
        // to tidy the history: the next failure is a first failure, with the shortest pause.
        clock += 600_000 + IndoorCellStore.FAILURE_MEMORY_MS
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(cell))
        assertEquals("the expired count is not carried on", 3_000L, store.retryDelay(cell))
        assertEquals(1, store.heldCounts().second)
    }

    @Test fun decodedCellsAreCappedLeastRecentlyUsedFirst() = runBlocking {
        val network = FakeNetwork(published = oneRoom)
        val store = IndoorCellStore(null, { null }, network)
        val cap = IndoorCellStore.MAX_CELLS_IN_MEMORY
        for (i in 0 until cap) assertTrue(store.load(IndoorCell(i, 0)))
        assertEquals(cap, store.heldCounts().first)
        // The first cell is looked at again (the map is over it), then one more cell arrives.
        assertEquals(1, store.cachedFeatures(listOf(IndoorCell(0, 0))).size)
        assertTrue(store.load(IndoorCell(cap, 0)))
        assertEquals("never more than the cap", cap, store.heldCounts().first)
        assertTrue("the one just used is kept", store.hasLoaded(IndoorCell(0, 0)))
        assertFalse("the one used longest ago went", store.hasLoaded(IndoorCell(1, 0)))
        // A long drive: the count stays put, and the cells behind are simply loaded again when wanted.
        for (i in cap + 1 until cap + 60) assertTrue(store.load(IndoorCell(i, 0)))
        assertEquals(cap, store.heldCounts().first)
        val asked = network.publishedCalls.size
        assertTrue(store.load(IndoorCell(1, 0)))
        assertEquals(asked + 1, network.publishedCalls.size)
    }

    @Test fun failureHistoryIsCappedAndForgetsWhatIsLongOver() = runBlocking {
        var clock = 1_000_000_000_000L
        val network = FakeNetwork()
        val store = IndoorCellStore(null, { null }, network, now = { clock })
        val cap = IndoorCellStore.MAX_FAILURES_REMEMBERED
        for (i in 0 until cap + 20) {
            assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(IndoorCell(i, 5)))
            clock += 10
        }
        assertEquals("the oldest failures go first", cap, store.heldCounts().second)
        assertEquals(0L, store.retryDelay(IndoorCell(0, 5)))
        assertTrue(store.retryDelay(IndoorCell(cap + 19, 5)) > 0)

        // A cell that keeps failing still climbs the ladder: its count is not dropped the moment its pause ends.
        val stubborn = IndoorCell(cap + 19, 5)
        clock += 3_000
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(stubborn))
        assertEquals(6_000L, store.retryDelay(stubborn))

        // An hour after the pauses ended nothing of them is kept: the next failure finds an empty history.
        clock += 6_000 + IndoorCellStore.FAILURE_MEMORY_MS
        assertEquals(IndoorCellStore.Fetch.FAILED, store.fetch(IndoorCell(500, 5)))
        assertEquals(1, store.heldCounts().second)
        assertEquals("and the stubborn cell starts afresh", IndoorCellStore.Fetch.FAILED, store.fetch(stubborn))
        assertEquals(3_000L, store.retryDelay(stubborn))
    }

    @Test fun onlyCellsAVenueReachesAreWorthTheNetwork() {
        val venue = KnownVenue("V", "V", LatLng(40.003, -74.003), 200.0)
        val home = IndoorCell.of(venue.center)
        assertEquals(0.0, home.distance(venue.center), 0.0)
        assertTrue(IndoorPlanner.venueReaches(home, listOf(venue)))
        // 800 m of reach: the radius plus the 600 m a building may sit from the camera centre.
        assertTrue(IndoorPlanner.venueReaches(IndoorCell(home.row + 1, home.column), listOf(venue)))
        assertFalse(IndoorPlanner.venueReaches(IndoorCell(home.row + 3, home.column), listOf(venue)))
        assertFalse(IndoorPlanner.venueReaches(home, emptyList()))
        assertEquals(556.0, IndoorCell(home.row + 1, home.column).distance(venue.center), 1.0)
        assertEquals(600.0, IndoorPlanner.venueRadius(KnownVenue.MAX_CAMERA_DISTANCE), 0.0)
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
        assertEquals(7L, found.first().id)
        assertEquals(IndoorFeature.Key(IndoorFeature.Type.RELATION, 7, 0), found.first().key)
        assertEquals(5, found.first().coordinates.size)
        assertTrue(found.first().isTerminal)
    }

    /** Real bundled cells, read from the source tree: Jacksonville's terminal outline is split across four ways. */
    @Test fun realCellStitchesItsRelationsIntoClosedRings() {
        val response = OverpassIndoorResponse.decode(cellText("indoor_5081_-13614"))
        val relation = response.elements.first { it.type == "relation" && it.id == 6867482L }
        val outers = relation.members.orEmpty().count { (it.role ?: "outer") == "outer" && it.geometry != null }
        assertEquals(4, outers)
        val footprints = response.features.filter { it.kind == IndoorFeature.Kind.FOOTPRINT && it.type == IndoorFeature.Type.RELATION && it.id == relation.id }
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
        // The list iOS build 83 ships: every venue once, by name and by the button's short name.
        assertEquals(151, KnownVenue.bundled.size)
        assertEquals(151, KnownVenue.bundled.map { it.shortName }.toSet().size)
        assertEquals(151, KnownVenue.bundled.map { it.name }.toSet().size)
        assertTrue(KnownVenue.bundled.all { it.radius in 50.0..2_500.0 && it.center.latitude in 18.0..72.0 && it.center.longitude in -170.0..-60.0 })
        for (code in listOf("ATL", "LAX", "ORD", "DEN", "SEA", "BOS", "SFO", "PHL", "CLT")) {
            assertEquals(code, KnownVenue.Kind.AIRPORT, KnownVenue.bundled.single { it.shortName == code }.kind)
        }
        // iOS's notes on Mapbox's plans are not carried over: every bundled airport shows Google's plan where there is one.
        assertTrue(KnownVenue.bundled.filter { it.isAirport }.all { it.hasBuiltInPlan == null && it.usesBuiltInPlan })
        assertTrue(KnownVenue.bundled.count { it.isAirport } >= 50)
        assertEquals("Mall of America", KnownVenue.at(LatLng(44.8549, -93.2422), KnownVenue.bundled)?.shortName)
        assertEquals(1_500.0, KnownVenue.bundled.single { it.shortName == "LGA" }.radius, 0.0)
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
        assertEquals(KnownVenue.bundled.size + 3, merged.size)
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
        assertEquals(KnownVenue.bundled.size, first.venues.value.size)
        allowed = true
        first.refreshIfNeeded()
        first.refreshIfNeeded()
        assertEquals(1, fetches)                                    // once per launch
        assertEquals(KnownVenue.bundled.size + 3, first.venues.value.size)
        assertTrue(file.isFile)

        // Next launch, offline: the stored copy still gives the Florida venues.
        fail = true
        val second = directory()
        second.refreshIfNeeded()
        assertEquals(2, fetches)
        assertEquals(KnownVenue.bundled.size + 3, second.venues.value.size)
        assertEquals("FLL", KnownVenue.at(LatLng(26.0721, -80.144), second.venues.value)?.shortName)
        // No Supabase at all: the bundled list alone.
        val bare = VenueDirectory(null, null)
        bare.refreshIfNeeded()
        assertEquals(KnownVenue.bundled.size, bare.venues.value.size)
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

    private class FakeGoogle(@Volatile var building: List<GoogleLevel> = emptyList(), @Volatile var active: Int = 0) : GoogleIndoorSource {
        val activated = java.util.concurrent.CopyOnWriteArrayList<Int>()
        override fun levels(): List<GoogleLevel> = building
        override fun activeIndex(): Int? = if (building.isEmpty()) null else active
        override fun activate(index: Int) {
            attempts += 1
            if (failing) error("the level would not activate")
            activated.add(index); active = index
        }
        /** While true an activation throws, as the map's does when the level is not there to take it. */
        @Volatile var failing = false
        @Volatile var attempts = 0
        /** The map's own centre, when it is ahead of the last camera report; null leaves that report to stand. */
        @Volatile var camera: LatLng? = null
        override fun cameraCenter(): LatLng? = camera
    }

    private class Harness(
        search: (suspend (LatLng, Double) -> List<IndoorPoi>)? = null,
        venues: String? = null,
        val allowed: () -> Boolean = { true },
        googleWaitMs: Long = 300,
        /** How long the camera must rest before the network is asked. Short, so tests that wait for it are quick. */
        settleMs: Long = 60,
    ) {
        private val executor = Executors.newSingleThreadExecutor()
        val main = executor.asCoroutineDispatcher()
        val scope = CoroutineScope(SupervisorJob() + main)
        val network = FakeNetwork()
        val switch = MutableSharedFlow<Unit>(extraBufferCapacity = 8)
        @Volatile var venueFetches = 0
        private val assets = File("src/main/assets/indoor")
        val store = IndoorCellStore(Files.createTempDirectory("indoor").toFile(), { name -> File(assets, "$name.json").takeIf { it.isFile }?.readText() }, network, allowed)
        val directory = VenueDirectory(null, venues?.let { text -> { venueFetches += 1; text } }, allowed)
        val state: IndoorState = runBlocking(main) {
            IndoorState(scope, store, directory, search, allowed, switchChanges = switch, settleMs = settleMs, googleWaitMs = googleWaitMs)
        }

        fun <T> read(block: IndoorState.() -> T): T = runBlocking(main) { state.block() }
        fun look(at: LatLng, zoom: Float, heightDp: Double = IndoorCamera.DEFAULT_MAP_HEIGHT_DP) = runBlocking(main) { state.cameraChanged(at, zoom, heightDp) }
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

    @Test fun bundledPlansStillDrawWhileSwitchedOffAndNothingIsSent() {
        val h = Harness(venues = "[]", allowed = { false })
        try {
            h.look(grandCentral, 18f)
            h.await("the bundled Grand Central plan, with the switch off") { drawsOwnFloorPlan }
            assertEquals("Grand Central", h.read { browseTitle })
            assertNotNull(h.read { floorControl })
            // Into the cell to the south, which is bundled nowhere: that would take the network.
            h.look(LatLng(40.7515, -73.9772), 18f)
            Thread.sleep(400)
            assertEquals(0, h.network.calls)
            assertEquals("the venue table is not fetched either", 0, h.venueFetches)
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

    // region Review findings: identity, transitions, the switch, Google's floors, arrival

    private fun row(short: String, at: LatLng, radius: Int, kind: String = "mall", sources: String? = null) =
        """{"short_name":"$short","name":"$short Full","latitude":${at.latitude},"longitude":${at.longitude},"radius_m":$radius,"kind":"$kind"${sources?.let { ",\"sources\":$it" } ?: ""}}"""

    /** Somewhere with no bundled cell and no bundled venue anywhere near. */
    private val nowhereA = LatLng(10.003, 10.003)
    private val nowhereB = LatLng(10.003, 10.0075)      // about 490 m east of A, in the next cell

    @Test fun oneBadVenueRowIsSkippedAndTheRestAreKept() {
        val text = """[
            ${row("Good", nowhereA, 200)},
            {"short_name":"NullKind","name":"x","latitude":1,"longitude":1,"radius_m":50,"kind":null},
            {"short_name":"NoRadius","name":"x","latitude":1,"longitude":1,"kind":"mall"},
            {"short_name":"TextRadius","name":"x","latitude":1,"longitude":1,"radius_m":"wide","kind":"mall"},
            "not a row",
            ${row("AlsoGood", nowhereB, 150, "station", "[\"osm\"]")}
        ]"""
        assertEquals(listOf("Good", "AlsoGood"), VenueDirectory.parseRows(text)!!.map { it.shortName })
        assertEquals(emptyList<KnownVenue>(), VenueDirectory.parseRows("[]"))
        // Not one readable row: that is not the table, and must not replace the stored copy.
        assertNull(VenueDirectory.parseRows("""[{"id":1},{"id":2}]"""))
    }

    @Test fun aNodeAndAWayWithTheSameNumberAreTwoFeatures() {
        val ring = """[{"lat":1,"lon":1},{"lat":1,"lon":2},{"lat":2,"lon":2},{"lat":1,"lon":1}]"""
        val found = features(
            """{"elements":[
            {"type":"way","id":5,"tags":{"shop":"books","level":"1","name":"Way Five"},"geometry":$ring},
            {"type":"node","id":5,"lat":1.5,"lon":1.5,"tags":{"shop":"gift","level":"1","name":"Node Five"}},
            {"type":"way","id":700,"tags":{"indoor":"room","level":"1"},"geometry":$ring},
            {"type":"relation","id":7,"tags":{"aeroway":"terminal"},"members":[
              {"role":"outer","geometry":$ring},
              {"role":"outer","geometry":[{"lat":5,"lon":5},{"lat":5,"lon":6},{"lat":6,"lon":6},{"lat":5,"lon":5}]}]}
            ]}""",
        )
        assertEquals(5, found.size)
        assertEquals("every feature has its own identity", 5, found.map { it.key }.toSet().size)
        assertEquals(setOf("way/5", "node/5", "way/700", "relation/7", "relation/7/1"), found.map { it.key.toString() }.toSet())
        // Both places reach the directory, under different ids.
        assertEquals(setOf("osm:way/5", "osm:node/5"), IndoorPlanner.osmPlaces(found).map { it.id }.toSet())
    }

    @Test fun aShapeIsRebuiltWhenItsGeometryChangesUnderTheSameIdentity() {
        var built = 0
        val cache = IndoorShapeCache<String> { built += 1; "shape $built of ${it.key}" }
        val ring = listOf(LatLng(0.0, 0.0), LatLng(0.0, 1.0), LatLng(1.0, 1.0), LatLng(0.0, 0.0))
        val room = IndoorFeature(1, K.ROOM, null, listOf(0.0), ring, true)
        val first = cache.shape(room)
        assertEquals(first, cache.shape(room))
        assertEquals("an equal copy from a re-read cell reuses the shape", first, cache.shape(room.copy(coordinates = ring.toList())))
        assertEquals(1, built)
        val moved = room.copy(coordinates = ring.map { LatLng(it.latitude + 0.5, it.longitude) })
        assertFalse(first == cache.shape(moved))
        assertEquals(2, built)
        // The same number as a node is another feature, with its own shape.
        cache.shape(IndoorFeature(1, K.SHOP, "N", listOf(0.0), listOf(LatLng(0.0, 0.0)), false, type = IndoorFeature.Type.NODE))
        assertEquals(3, built)
        assertEquals(2, cache.size)
    }

    @Test fun aLatePlaceReplyDoesNotBringItsCardBack() {
        val guard = PlaceLookupGuard()
        val shop = Place("shop", Place.LocalizedText("Shop"), location = LatLng(1.0, 2.0))
        val other = Place("other", Place.LocalizedText("Other"), location = LatLng(1.0, 2.0))
        val card = Sheet.PlaceDetail(shop, loading = true)
        val token = guard.begin()
        assertTrue(guard.accepts(token, "shop", Sheet.Search, card))
        assertFalse("the card was closed", guard.accepts(token, "shop", Sheet.Search, Sheet.Search))
        assertFalse("another place is showing", guard.accepts(token, "shop", Sheet.Search, Sheet.PlaceDetail(other)))
        assertFalse("directions are open", guard.accepts(token, "shop", Sheet.Search,
            Sheet.Directions(shop, com.kovamaps.android.data.model.TravelMode.DRIVE, emptyList(), null, loading = true)))
        assertFalse("a trip has started", guard.accepts(token, "shop", Sheet.Search, Sheet.Navigating))
        // The same place opened again: only the newest lookup may answer.
        val newer = guard.begin()
        assertFalse(guard.accepts(token, "shop", Sheet.Search, card))
        assertTrue(guard.accepts(newer, "shop", Sheet.Search, card))
        // A lookup that showed no card needs the sheet exactly as it was.
        val quiet = guard.begin()
        assertTrue(guard.accepts(quiet, null, Sheet.Search, Sheet.Search))
        assertFalse(guard.accepts(quiet, null, Sheet.Search, card))
    }

    @Test fun markersAreChosenNearestTheCameraWithinTheCap() {
        val center = LatLng(40.0, -74.0)
        val pois = (0 until 50).map { shop("S$it", 40.0, -74.0 + (49 - it) * 0.0001) }      // S49 is at the camera, S0 furthest
        val chosen = IndoorPlanner.nearestPlaces(pois, center, 10)
        assertEquals((40..49).map { "S$it" }, chosen.map { it.name })                      // nearest ten, in their original order
        assertEquals(pois, IndoorPlanner.nearestPlaces(pois, center, 50))
        assertEquals(10, IndoorPlanner.nearestPlaces(pois, null, 10).size)
        val ring = listOf(LatLng(40.0, -74.01), LatLng(40.0, -73.99), LatLng(40.01, -73.99), LatLng(40.0, -74.01))
        val shapes = listOf(IndoorFeature(1, K.FOOTPRINT, null, emptyList(), ring, true)) +
            (0 until 30).map { IndoorFeature(100L + it, K.SHOP, null, listOf(0.0), listOf(LatLng(40.0, -74.0 + it * 0.0001)), false) }
        val kept = IndoorPlanner.nearestFeatures(shapes, center, 6)
        assertEquals(6, kept.size)
        assertTrue("the outline is never dropped", kept.any { it.kind == K.FOOTPRINT })
        assertEquals(setOf(100L, 101L, 102L, 103L, 104L), kept.filter { it.kind != K.FOOTPRINT }.map { it.id }.toSet())
    }

    @Test fun aBuildingBelongsToTheListedVenueThatReachesIt() {
        val outline = building(10, -74.0).first()
        val inside = KnownVenue("Inside", "Inside", LatLng(40.0005, -73.9995), 50.0)
        val beside = KnownVenue("Beside", "Beside", LatLng(40.0005, -73.9985), 80.0)       // about 43 m east of the east wall
        val far = KnownVenue("Far", "Far", LatLng(40.0005, -73.99), 80.0)
        assertEquals(inside, IndoorPlanner.owner(outline, listOf(far, beside, inside)))
        assertEquals(beside, IndoorPlanner.owner(outline, listOf(far, beside)))
        assertNull(IndoorPlanner.owner(outline, listOf(far)))
        // Ruled out, the building is not chosen even when it is the only one under the camera.
        assertNull(IndoorPlanner.selectVenue(building(10, -74.0), LatLng(40.0005, -73.9995), 220.0) { false })
    }

    @Test fun googleFloorsAreMatchedByNumberOnly() {
        assertEquals(2, IndoorFloors.googleNumber(" 2 "))
        assertEquals(-1, IndoorFloors.googleNumber("-1"))
        assertEquals(-2, IndoorFloors.googleNumber("B2"))
        for (sign in listOf("G", "M", "L2", "UL", "B", "", null)) assertNull("$sign", IndoorFloors.googleNumber(sign))
        val names = listOf("B1", "1", "2", "3", "M")
        // The venue's own floors 1 to 3 all have a Google floor of the same number: same numbering.
        assertEquals(2, IndoorFloors.googleIndex(listOf(2.0), listOf(1.0, 2.0, 3.0), names))
        assertEquals(0, IndoorFloors.googleIndex(listOf(-1.0), listOf(-1.0, 1.0), names))
        // Our plan counts from 0 and the signs from 1: floor 0 has no twin, so nothing is switched.
        assertNull(IndoorFloors.googleIndex(listOf(1.0), listOf(0.0, 1.0, 2.0), names))
        assertNull("no such floor", IndoorFloors.googleIndex(listOf(7.0), listOf(1.0), names))
        assertNull("a half floor", IndoorFloors.googleIndex(listOf(1.5), listOf(1.0), names))
        assertNull("two levels with the same number", IndoorFloors.googleIndex(listOf(2.0), listOf(2.0), listOf("1", "2", "2")))
        assertEquals("the first floor of the place that can be matched", 1, IndoorFloors.googleIndex(listOf(0.5, 1.0), emptyList(), names))
    }

    @Test fun ordinaryStreetsSendNothingHoweverTheMapIsPanned() {
        val h = Harness()
        try {
            // Paris, under 1,400 m: no listed venue within reach, nothing bundled, no Google building.
            for (step in 0 until 8) {
                h.look(LatLng(48.8566 + step * 0.004, 2.3522 + step * 0.004), 17.5f)
                Thread.sleep(90)
            }
            Thread.sleep(400)
            assertEquals(0, h.network.calls)
            h.read { assertNull(browseTitle); assertFalse(isShowing) }
        } finally { h.close() }
    }

    @Test fun theNetworkWaitsForTheCameraToSettleAndAFailedCellIsNotAskedAgainOnAPanBack() {
        // A settle time far longer than a step of the pan: at the default 60 ms, a 20 ms sleep
        // that overran on a busy machine let a position settle and ask the network.
        val h = Harness(venues = "[${row("A", nowhereA, 200)}]", settleMs = 600)
        try {
            h.await("the venue table") { h.directory.venues.value.any { it.shortName == "A" } }
            // A pan across the venue, each position shorter-lived than the settle time: nothing is asked.
            for (step in 0 until 6) {
                h.look(LatLng(nowhereA.latitude, nowhereA.longitude - 0.0005 + step * 0.0001), 18f)
                Thread.sleep(20)
            }
            assertEquals(0, h.network.calls)
            h.look(nowhereA, 18f)
            h.await("one whole attempt after settling") { h.network.calls == 2 + IndoorCellStore.OVERPASS_ENDPOINTS.size }
            assertEquals("Browse shows for a listed venue with no plan", "A", h.read { browseTitle })
            // Away and straight back, inside the cell's pause: the sequence does not start again.
            h.look(LatLng(nowhereA.latitude + 0.02, nowhereA.longitude), 18f)
            h.look(nowhereA, 18f)
            // Longer than the settle time, so a sequence that was going to start has started.
            Thread.sleep(1_200)
            assertEquals(2 + IndoorCellStore.OVERPASS_ENDPOINTS.size, h.network.calls)
        } finally { h.close() }
    }

    @Test fun cameraMovesWhileALoadIsInFlightEndOnTheNewestVenue() {
        val h = Harness(venues = "[${row("A", nowhereA, 200)}]")
        try {
            h.await("the venue table") { h.directory.venues.value.any { it.shortName == "A" } }
            val gate = CompletableDeferred<Unit>()
            h.network.gate = gate
            h.network.published = twoRooms
            h.look(nowhereA, 18f)
            h.await("the load for A's cell to be in flight") { h.network.publishedCalls.size == 1 }
            // Off to Grand Central and back and off again, faster than anything can settle.
            h.look(grandCentral, 18f); h.look(nowhereA, 18f); h.look(grandCentral, 18f)
            h.await("Grand Central") { drawsOwnFloorPlan && browseTitle == "Grand Central" }
            val shown = h.read { snapshot }
            gate.complete(Unit)
            Thread.sleep(400)
            assertEquals("the reply for the cell that was left changes nothing", shown, h.read { snapshot })
            assertEquals("one request in all, and it went no further than R2", 1, h.network.calls)
            // Each transition leaves a whole venue, never parts of two.
            h.look(nowhereA, 18f)
            h.await("A") { browseTitle == "A" }
            h.read { assertFalse(isShowing); assertTrue(features.isEmpty()); assertNull(floorControl); assertTrue(pois.isEmpty()) }
        } finally { h.close() }
    }

    @Test fun storedNeighboursDrawAtOnceWhileTheCentreCellIsStillOnTheNetwork() {
        val h = Harness()
        try {
            val gate = CompletableDeferred<Unit>()
            h.network.gate = gate
            h.network.published = """{"elements":[]}"""
            // Just south of Grand Central: the centre cell is bundled nowhere, the terminal's cell is its neighbour.
            val south = LatLng(40.7515, -73.9772)
            assertEquals(IndoorCell(6791, -12330), IndoorCell.of(south))
            h.look(south, 18f)
            h.await("the plan from the bundled neighbour") { drawsOwnFloorPlan }
            h.await("the centre cell's request") { h.network.publishedCalls.size == 1 }
            assertFalse("the centre cell is still loading", runBlocking { h.store.hasLoaded(IndoorCell(6791, -12330)) })
            assertTrue(h.read { drawsOwnFloorPlan })
            gate.complete(Unit)
            h.await("the centre cell") { runBlocking { h.store.hasLoaded(IndoorCell(6791, -12330)) } }
            assertEquals("Grand Central", h.read { browseTitle })
        } finally { h.close() }
    }

    @Test fun theSwitchComingBackOnIsNoticedByAMapThatIsStandingStill() {
        var allowed = false
        var searches = 0
        val h = Harness(search = { _, _ -> searches += 1; emptyList() }, venues = "[${row("A", nowhereA, 200)}]", allowed = { allowed })
        try {
            // "A" is only in the table, which is not fetched while off: the map knows no venue here.
            h.look(nowhereA, 18f)
            Thread.sleep(400)
            assertEquals(0, h.venueFetches)
            assertEquals(0, h.network.calls)
            assertNull(h.read { browseTitle })
            // Back on. The camera does not move; only the switch flow ticks.
            allowed = true
            h.switch.tryEmit(Unit)
            h.await("the venue table, then Browse") { browseTitle == "A" }
            assertEquals(1, h.venueFetches)
            h.await("the skipped centre cell is asked for") { h.network.publishedCalls.size == 1 }
            h.await("and the place search") { searches == 1 }
            // Further ticks ask for nothing that is already had or cooling.
            h.switch.tryEmit(Unit); h.switch.tryEmit(Unit)
            Thread.sleep(300)
            assertEquals(1, h.venueFetches)
            assertEquals(1, searches)
            assertEquals(1, h.network.publishedCalls.size)
        } finally { h.close() }
    }

    @Test fun placesAndTheDirectoryBelongToOneVenueAtATime() {
        val bGate = CompletableDeferred<Unit>()
        val asked = java.util.concurrent.CopyOnWriteArrayList<LatLng>()
        fun place(name: String, at: LatLng) = IndoorPoi("google:$name", name, IndoorPoi.Category.SHOP, null, at, placeId = name)
        val h = Harness(
            search = { center, _ ->
                asked.add(center)
                if (center == nowhereB) { bGate.await(); listOf(place("B shop", nowhereB)) } else listOf(place("A shop", nowhereA))
            },
            venues = "[${row("A", nowhereA, 150)},${row("B", nowhereB, 150)}]",
        )
        try {
            h.network.published = """{"elements":[]}"""
            h.look(nowhereA, 18f)
            h.await("A and its places") { browseTitle == "A" && pois.any { it.name == "A shop" } }
            val a = h.read { identityKey }!!
            assertTrue(IndoorControlRules.showsDirectory(a, h.read { identityKey }, mapIsFree = true))
            // Over to B, whose search has not answered yet.
            h.look(nowhereB, 18f)
            h.await("B") { browseTitle == "B" }
            h.read {
                assertEquals("B Full", directoryTitle)
                assertTrue("none of A's places are listed under B", pois.isEmpty())
                assertFalse("two venues without outlines are still two venues", identityKey == a)
            }
            assertFalse("the directory opened for A closes", IndoorControlRules.showsDirectory(a, h.read { identityKey }, mapIsFree = true))
            assertFalse(IndoorControlRules.showsDirectory(a, a, mapIsFree = false))
            assertFalse(IndoorControlRules.showsDirectory(null, a, mapIsFree = true))
            h.await("B's own search is made") { asked.contains(nowhereB) }
            // Back to A before B answers: B's late reply must not land in A's list.
            h.look(nowhereA, 18f)
            h.await("A again") { browseTitle == "A" && pois.any { it.name == "A shop" } }
            bGate.complete(Unit)
            Thread.sleep(300)
            h.read { assertEquals(listOf("A shop"), pois.map { it.name }); assertEquals(a, identityKey) }
            assertEquals("A's places were kept for the session, not searched twice", 1, asked.count { it == nowhereA })
            // Leaving both: no title, no list.
            h.look(LatLng(10.05, 10.05), 18f)
            h.await("no venue") { browseTitle == null }
            h.read { assertNull(identityKey); assertTrue(pois.isEmpty()); assertEquals("Directory", directoryTitle) }
        } finally { h.close() }
    }

    @Test fun anotherVenuesBuildingIsNotShownUnderThisVenuesTitle() {
        // A small listed venue beside Grand Central, outside the terminal's outline but well within reach of it.
        val all = features(cellText("indoor_6792_-12330"))
        val terminal = IndoorPlanner.selectVenue(all, grandCentral, 220.0)!!.footprint
        // West of every outline the terminal has: it is mapped both as the head house and as a
        // far larger multipolygon that takes in the train shed to the north and east.
        val outlines = all.filter { it.kind == K.FOOTPRINT && (IndoorPlanner.contains(it.coordinates, grandCentral) || IndoorPlanner.boundaryDistance(it.coordinates, grandCentral) < 150) }
        val west = outlines.minOf { o -> o.coordinates.minOf { it.longitude } }
        val beside = LatLng(terminal.centroid.latitude, west - 0.0006)
        assertTrue(outlines.none { IndoorPlanner.contains(it.coordinates, beside) })
        assertTrue(IndoorPlanner.boundaryDistance(terminal.coordinates, beside) < 200)
        assertEquals(IndoorCell.of(grandCentral), IndoorCell.of(beside))
        val h = Harness(venues = "[${row("Kiosk", beside, 40)}]")
        try {
            h.await("the venue table") { h.directory.venues.value.any { it.shortName == "Kiosk" } }
            h.look(beside, 18f)
            h.await("the kiosk") { browseTitle == "Kiosk" }
            Thread.sleep(200)
            h.read {
                assertEquals("Kiosk", browseTitle)
                assertFalse("Grand Central's floors do not sit under the kiosk's title", isShowing)
                assertNull(floorControl)
                assertTrue(features.isEmpty())
            }
            // Over the terminal itself the terminal is the venue, title and floors together.
            h.look(grandCentral, 18f)
            h.await("Grand Central") { drawsOwnFloorPlan }
            h.read { assertEquals("Grand Central", browseTitle); assertEquals(terminal.key, snapshot.identity!!.footprint) }
        } finally { h.close() }
    }

    private fun insideTerminal4(): LatLng =
        IndoorPlanner.selectVenue(features(cellText("indoor_6774_-12298")), terminal4, 220.0)!!.contents.first().centroid

    @Test fun anAirportGoogleHasNoBuildingForFallsBackToOurPlan() {
        val h = Harness(googleWaitMs = 250)
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            // Too far out for Google to bring any building into focus: its silence means nothing yet.
            h.look(spot, 16.6f)
            h.await("Terminal 4") { isShowing }
            Thread.sleep(600)
            h.read { assertFalse(drawsOwnFloorPlan); assertTrue(googleIndoorEnabled) }
            // Close in and settled, and still no building from Google: ours stands in.
            h.look(spot, 18f)
            h.await("our own plan at JFK") { drawsOwnFloorPlan }
            h.read {
                assertEquals("JFK", browseTitle)
                assertTrue("Google stays on under our plan, so a building that was only slow is noticed", googleIndoorEnabled)
                assertNotNull(floorControl)
                assertTrue(flattenBuildings)
            }
            // It holds for the session: a pan away and back does not wait again.
            h.look(grandCentral, 18f)
            h.await("Grand Central") { browseTitle == "Grand Central" }
            h.look(spot, 18f)
            h.await("Terminal 4 again, ours at once") { drawsOwnFloorPlan && browseTitle == "JFK" }
        } finally { h.close() }
    }

    @Test fun anAirportGoogleDrawsKeepsGooglesPlanAndItsFloors() {
        val h = Harness(googleWaitMs = 150)
        val google = FakeGoogle(listOf(GoogleLevel("3", "Level 3"), GoogleLevel("2", "Level 2"), GoogleLevel("1", "Level 1")), active = 2)
        try {
            h.read { attachSource(google) }
            h.look(insideTerminal4(), 18f)
            h.await("Terminal 4") { isShowing }
            Thread.sleep(500)
            h.read {
                assertFalse("Google has a building, so there is no fallback", drawsOwnFloorPlan)
                assertEquals(listOf("3", "2", "1"), floorControl!!.options.map { it.label })
                assertEquals("2", floorControl!!.selectedKey)
            }
            // A floor chosen by hand…
            h.read { selectFloor("0") }
            assertEquals(listOf(0), google.activated.toList())
            // …is put back when the building comes into focus again at Google's default floor.
            google.building = emptyList()
            h.read { refreshGoogleBuilding() }
            h.read { assertNull(floorControl) }
            google.building = listOf(GoogleLevel("3", "Level 3"), GoogleLevel("2", "Level 2"), GoogleLevel("1", "Level 1"))
            google.active = 2
            h.read { refreshGoogleBuilding() }
            h.await("the remembered floor") { floorControl?.selectedKey == "0" }
            assertEquals(listOf(0, 0), google.activated.toList())
        } finally { h.close() }
    }

    /** Picks a directory row with a whole floor at [spot] and checks that a Google building numbered to match is switched to exactly that floor. */
    private fun assertDirectoryRowSwitchesGooglesFloor(spot: LatLng, what: String, footprint: IndoorFeature.Key? = null, title: String? = null) {
        val h = Harness()
        val google = FakeGoogle(listOf(GoogleLevel("G", "Ground"), GoogleLevel("M", "Mezzanine")), active = 0)
        try {
            h.read { attachSource(google) }
            h.look(spot, 18f)
            h.await(what) { pois.any { p -> p.floors.isNotEmpty() && p.floors.all { it == kotlin.math.floor(it) } } }
            val poi = h.read { pois.first { p -> p.floors.isNotEmpty() && p.floors.all { it == kotlin.math.floor(it) } } }
            if (footprint != null) assertEquals("$what: the building chosen", footprint, h.read { snapshot.identity?.footprint })
            if (title != null) assertEquals("$what: Browse", title, h.read { browseTitle })
            // Signs with no numbers: nothing to match, so Google's floor is left alone.
            val flight = h.read { select(poi) }
            assertEquals(poi.coordinate, flight.target)
            assertTrue(google.activated.isEmpty())
            // The flight brings a building into focus numbered like the venue: every whole floor
            // of what is mapped inside it (the rule refuses to switch if one of ours has no twin
            // among Google's, and the venue's rooms can be on floors no listed place is on), plus
            // one floor above them all, which is the one showing.
            val inside = h.read { IndoorFloors.contentLevels(features) + pois.flatMap { it.floors } }.filter { it == kotlin.math.floor(it) }.map { it.toInt() }
            val top = inside.max() + 1
            val numbered = (inside + top).distinct().sortedDescending()
            h.look(flight.target, flight.zoom)
            google.building = numbered.map { GoogleLevel(it.toString(), "Level $it") }
            google.active = numbered.indexOf(top)
            h.read { googleBuildingFocused() }
            assertEquals("$what: exactly one switch", 1, google.activated.size)
            assertTrue("$what: to the row's floor", numbered[google.activated.single()].toDouble() in poi.floors)
            // Given once: the building coming into focus again at its own default is left alone.
            google.active = numbered.indexOf(top)
            h.read { googleBuildingFocused() }
            Thread.sleep(500)
            assertEquals("$what: the pick is used up", 1, google.activated.size)
        } finally { h.close() }
    }

    @Test fun aDirectoryRowSwitchesGooglesFloorWhenTheNumbersAgree() =
        assertDirectoryRowSwitchesGooglesFloor(insideTerminal4(), "Terminal 4", title = "JFK")

    /** A row with whole floors, the floors Google would number the building with, and the top one it would open on. */
    private class Numbered(val poi: IndoorPoi, val levels: List<GoogleLevel>, val top: Int, val numbers: List<Int>)

    private fun numberedLikeTheVenue(h: Harness, pick: (List<IndoorPoi>) -> IndoorPoi): Numbered {
        h.await("places with floors") { pois.any { p -> p.floors.isNotEmpty() && p.floors.all { it == kotlin.math.floor(it) } } }
        val poi = pick(h.read { pois.filter { p -> p.floors.isNotEmpty() && p.floors.all { it == kotlin.math.floor(it) } } })
        val inside = h.read { IndoorFloors.contentLevels(features) + pois.flatMap { it.floors } }.filter { it == kotlin.math.floor(it) }.map { it.toInt() }
        val top = inside.max() + 1
        val numbers = (inside + top).distinct().sortedDescending()
        return Numbered(poi, numbers.map { GoogleLevel(it.toString(), "Level $it") }, numbers.indexOf(top), numbers)
    }

    @Test fun aDirectoryPickNeverChangesTheFloorOfTheBuildingTheCameraIsStillOver() {
        val h = Harness()
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            // The row furthest from where the camera is: another part of the airport.
            val n = numberedLikeTheVenue(h) { rows -> rows.maxBy { Geo.distance(spot, it.coordinate) } }
            val far = Geo.distance(spot, n.poi.coordinate)
            assertTrue("the row is somewhere else ($far m)", far > 2 * IndoorState.PENDING_FLOOR_REACH)
            // The building in focus here is numbered just like the venue, so the row's floor could be matched to it.
            google.building = n.levels
            google.active = n.top
            h.read { googleBuildingFocused() }
            val flight = h.read { select(n.poi) }
            assertTrue("the building the camera is over is not the row's: its floor stays", google.activated.isEmpty())

            // The person pans the other way before the flight gets anywhere: the pick is over.
            val away = LatLng(spot.latitude + (spot.latitude - flight.target.latitude) / far * 150, spot.longitude + (spot.longitude - flight.target.longitude) / far * 150)
            h.look(away, 18f)
            h.read { googleBuildingFocused() }
            // Even going to the place by hand afterwards switches nothing.
            h.look(flight.target, flight.zoom)
            h.read { googleBuildingFocused() }
            Thread.sleep(600)
            assertTrue("a pick that was panned away from is not applied later", google.activated.isEmpty())

            // Picked again from here, where the camera now is, the floor is the row's at once.
            h.await("the venue again") { pois.contains(n.poi) }
            h.read { select(n.poi) }
            assertEquals(1, google.activated.size)
            assertTrue(n.numbers[google.activated.single()].toDouble() in n.poi.floors)
        } finally { h.close() }
    }

    @Test fun aPickIsGivenWhenTheFlightArrivesWithTheSameBuildingStillInFocus() {
        val h = Harness()
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            val n = numberedLikeTheVenue(h) { rows -> rows.maxBy { Geo.distance(spot, it.coordinate) } }
            google.building = n.levels
            google.active = n.top
            h.read { googleBuildingFocused() }
            val flight = h.read { select(n.poi) }
            assertTrue(google.activated.isEmpty())
            // The terminal is one Google building: no focus event comes, only the camera arriving.
            val halfway = LatLng((spot.latitude + flight.target.latitude) / 2, (spot.longitude + flight.target.longitude) / 2)
            h.look(halfway, flight.zoom)
            h.look(flight.target, flight.zoom)
            h.await("the row's floor, once the camera is at the row") { google.activated.size == 1 }
            assertTrue(n.numbers[google.activated.single()].toDouble() in n.poi.floors)
            Thread.sleep(500)
            assertEquals(1, google.activated.size)
        } finally { h.close() }
    }

    @Test fun twoBuildingsWithTheSameFloorLabelsInOneVenueKeepTheirOwnFloors() {
        // An airport in the list with nothing of ours mapped: both terminals are the same venue
        // to us, and Google numbers both 3, 2, 1.
        val h = Harness(venues = "[${row("AAA", nowhereA, 1500, kind = "airport")}]")
        val floors = listOf(GoogleLevel("3", "Level 3"), GoogleLevel("2", "Level 2"), GoogleLevel("1", "Level 1"))
        val google = FakeGoogle(floors, active = 2)
        try {
            h.read { attachSource(google) }
            h.look(nowhereA, 18f)
            h.await("the airport") { knownVenue?.shortName == "AAA" && floorControl != null }
            val venue = h.read { identityKey }
            // Terminal A: the top floor, chosen by hand.
            h.read { selectFloor("0") }
            assertEquals(listOf(0), google.activated.toList())

            // Terminal B, 490 m east, comes into focus on its own default floor.
            h.look(nowhereB, 18f)
            google.active = 2
            h.read { googleBuildingFocused() }
            Thread.sleep(500)
            assertEquals("still one venue to us", venue, h.read { identityKey })
            assertEquals("the other terminal's floor was never chosen: it is left alone", listOf(0), google.activated.toList())
            assertEquals("2", h.read { floorControl!!.selectedKey })
            // Its own choice is its own.
            h.read { selectFloor("1") }
            assertEquals(listOf(0, 1), google.activated.toList())

            // Back at terminal A, a little way from where it first gained focus: its floor is put back.
            h.look(LatLng(nowhereA.latitude + 0.0003, nowhereA.longitude), 18f)
            google.active = 2
            h.read { googleBuildingFocused() }
            h.await("terminal A's floor") { floorControl?.selectedKey == "0" }
            assertEquals(listOf(0, 1, 0), google.activated.toList())
            // And terminal B's when the map goes back there.
            h.look(nowhereB, 18f)
            google.active = 2
            h.read { googleBuildingFocused() }
            h.await("terminal B's floor") { floorControl?.selectedKey == "1" }
            assertEquals(listOf(0, 1, 0, 1), google.activated.toList())
        } finally { h.close() }
    }

    @Test fun aPickThatRunsOutUnusedLetsTheRememberedFloorBePutBack() {
        val h = Harness()
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            val n = numberedLikeTheVenue(h) { rows -> rows.minBy { Geo.distance(spot, it.coordinate) } }
            // Google's signs here carry no numbers, so no row's floor can be matched to them.
            val signs = listOf(GoogleLevel("UL", "Upper"), GoogleLevel("G", "Ground"), GoogleLevel("LL", "Lower"))
            google.building = signs
            google.active = 1
            h.read { googleBuildingFocused() }
            h.read { selectFloor("0") }
            assertEquals(listOf(0), google.activated.toList())

            // The building loses focus and regains it at Google's default, with a pick pending
            // that cannot be given. The remembered floor waits for the pick, then is put back.
            val flight = h.read { select(n.poi) }
            h.look(flight.target, flight.zoom)
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            google.building = signs
            google.active = 1
            h.read { googleBuildingFocused() }
            Thread.sleep(400)
            assertEquals("the pick comes first while it is live", listOf(0), google.activated.toList())
            h.await("the remembered floor, once the pick has run out") { google.activated.size == 2 }
            assertEquals(listOf(0, 0), google.activated.toList())
        } finally { h.close() }
    }

    @Test fun aSlowGoogleBuildingTakesThePlanBackFromOurs() {
        val h = Harness(googleWaitMs = 250)
        val google = FakeGoogle()
        val floors = listOf(GoogleLevel("3", "Level 3"), GoogleLevel("2", "Level 2"), GoogleLevel("1", "Level 1"))
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            // Google says nothing in time: ours stands in.
            h.await("our own plan at JFK") { drawsOwnFloorPlan }
            assertTrue(h.read { googleIndoorEnabled })
            // Its building arrives late. The plan is Google's again, and so are the floors.
            google.building = floors
            google.active = 2
            h.read { googleBuildingFocused() }
            h.read {
                assertFalse("Google has a building after all", drawsOwnFloorPlan)
                assertFalse(snapshot.ownPlanFallback)
                assertTrue(googleIndoorEnabled)
                assertEquals(listOf("3", "2", "1"), floorControl!!.options.map { it.label })
            }
            // The session no longer remembers the airport as one Google does not draw: on the
            // way back it is Google's again, with no plan of ours flashing up first.
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            h.look(grandCentral, 18f)
            h.await("Grand Central") { browseTitle == "Grand Central" }
            google.building = floors
            h.look(spot, 18f)
            h.read { googleBuildingFocused() }
            h.await("Terminal 4 again") { browseTitle == "JFK" && isShowing }
            Thread.sleep(600)
            h.read { assertFalse(drawsOwnFloorPlan); assertNotNull(floorControl) }

            // A building in focus next door, with the camera off the terminal's outline, proves nothing about the terminal.
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            h.await("ours again, after the wait") { drawsOwnFloorPlan }
            val outside = LatLng(spot.latitude + 0.02, spot.longitude)
            h.read { assertTrue(snapshot.ownPlanFallback) }
            h.look(outside, 18f)
            google.building = floors
            h.read { googleBuildingFocused() }
            Thread.sleep(300)
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            h.look(spot, 16.6f)
            h.await("Terminal 4, still marked") { browseTitle == "JFK" && isShowing }
            assertTrue("the mark stands until Google shows a building over the terminal itself", h.read { drawsOwnFloorPlan })
        } finally { h.close() }
    }

    private val threeFloors = listOf(GoogleLevel("3", "Level 3"), GoogleLevel("2", "Level 2"), GoogleLevel("1", "Level 1"))

    /** The outline of the building on screen, and a point [metres] beyond one of its corners that no mapped outline holds or comes near. */
    private fun justOutside(h: Harness, metres: Double): Pair<IndoorFeature, LatLng> {
        val outline = h.read { features.first { it.kind == IndoorFeature.Kind.FOOTPRINT } }
        val outlines = features(cellText("indoor_6774_-12298")).filter { it.kind == IndoorFeature.Kind.FOOTPRINT && it.coordinates.size >= 4 }
        val middle = outline.centroid
        val point = outline.coordinates.firstNotNullOf { corner ->
            val away = Geo.distance(middle, corner)
            val scale = (away + metres) / away
            LatLng(middle.latitude + (corner.latitude - middle.latitude) * scale, middle.longitude + (corner.longitude - middle.longitude) * scale)
                // Clear of every outline by more than the margin within which a point still counts as a building's.
                .takeIf { p -> outlines.none { IndoorPlanner.contains(it.coordinates, p) || IndoorPlanner.boundaryDistance(it.coordinates, p) <= IndoorState.GOOGLE_FOCUS_SLACK + 5 } }
        }
        return outline to point
    }

    @Test fun aPickIsNotGivenToTheBuildingBeingLeftHoweverLongItsFocusLingers() {
        val h = Harness()
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            h.look(insideTerminal4(), 18f)
            h.await("Terminal 4") { isShowing }
            // The camera sits just off the terminal, over a neighbouring building Google maps
            // inside. The directory is still the terminal's.
            val (outline, off) = justOutside(h, 70.0)
            h.look(off, 18f)
            h.await("the terminal's directory, from beside it") { snapshot.identity?.footprint == outline.key && pois.isNotEmpty() }
            val n = numberedLikeTheVenue(h) { rows ->
                rows.filter { IndoorPlanner.contains(outline.coordinates, it.coordinate) }.maxBy { Geo.distance(off, it.coordinate) }
            }
            assertTrue(Geo.distance(off, n.poi.coordinate) > 2 * IndoorState.PENDING_FLOOR_REACH)
            // The neighbour is numbered just like the terminal, so the row's floor could be matched to it.
            google.building = n.levels
            google.active = n.top
            h.read { googleBuildingFocused() }

            val flight = h.read { select(n.poi) }
            assertTrue(google.activated.isEmpty())
            // The flight lands on the row. Google has not moved its focus yet: the levels in hand
            // are still the neighbour's, from before the pick. They are not the row's building.
            h.look(flight.target, flight.zoom)
            Thread.sleep(700)
            assertTrue("the building being left keeps its floor, however long the wait", google.activated.isEmpty())
            // A level event for that same building (not a change of focus) proves nothing either.
            h.read { refreshGoogleBuilding() }
            assertTrue(google.activated.isEmpty())
            // Google's focus arrives at the row: this is the row's building, and it takes the floor, once.
            h.read { googleBuildingFocused() }
            assertEquals(1, google.activated.size)
            assertTrue(n.numbers[google.activated.single()].toDouble() in n.poi.floors)
            google.active = n.top
            h.read { googleBuildingFocused() }
            Thread.sleep(400)
            assertEquals("used up", 1, google.activated.size)
        } finally { h.close() }
    }

    @Test fun aFocusEventIsPlacedByTheMapsOwnCentreNotTheLastCameraReport() {
        val h = Harness()
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            h.look(insideTerminal4(), 18f)
            h.await("Terminal 4") { isShowing }
            val (outline, off) = justOutside(h, 70.0)
            h.look(off, 18f)
            h.await("the terminal's directory, from beside it") { snapshot.identity?.footprint == outline.key && pois.isNotEmpty() }
            val n = numberedLikeTheVenue(h) { rows ->
                rows.filter { IndoorPlanner.contains(outline.coordinates, it.coordinate) }.maxBy { Geo.distance(off, it.coordinate) }
            }
            google.building = n.levels
            google.active = n.top
            h.read { googleBuildingFocused() }
            val flight = h.read { select(n.poi) }
            // The map is already at the row when Google's focus event comes, though the last
            // camera report the state was given is still from beside the terminal.
            google.camera = flight.target
            h.read { googleBuildingFocused() }
            assertEquals("the event is placed where the map is", 1, google.activated.size)
            assertTrue(n.numbers[google.activated.single()].toDouble() in n.poi.floors)

            // The other way round: a failed activation leaves the pick owed, and the next event gives it.
            google.camera = null
            h.look(off, 18f)
            google.active = n.top
            h.read { googleBuildingFocused() }
            h.await("the directory again") { pois.contains(n.poi) }
            val again = h.read { select(n.poi) }
            google.failing = true
            google.camera = again.target
            h.read { googleBuildingFocused() }
            assertEquals("it was tried", 1, google.activated.size)
            assertTrue(google.attempts >= 2)
            google.failing = false
            h.read { googleBuildingFocused() }
            assertEquals("and given once it could be", 2, google.activated.size)
        } finally { h.close() }
    }

    @Test fun aBuildingStillInFocusFromSomewhereElseDoesNotTakeThePlanBack() {
        val h = Harness(googleWaitMs = 250)
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            h.await("our own plan at JFK") { drawsOwnFloorPlan }
            h.read { assertTrue(snapshot.ownPlanFallback) }
            // Elsewhere, Google brings a building into focus.
            h.look(LatLng(spot.latitude + 0.02, spot.longitude), 18f)
            google.building = threeFloors
            google.active = 2
            h.read { googleBuildingFocused() }
            // The camera comes back over the terminal before Google lets go of that building:
            // no focus event, only the levels still held from over there.
            h.look(spot, 18f)
            h.await("Terminal 4 again") { browseTitle == "JFK" && isShowing }
            Thread.sleep(500)
            h.read {
                assertTrue("levels from another place say nothing about this terminal", snapshot.ownPlanFallback)
                assertTrue(drawsOwnFloorPlan)
            }
            // Nor does a level event for that same building.
            h.read { refreshGoogleBuilding() }
            h.look(spot, 18f)
            Thread.sleep(300)
            assertTrue(h.read { snapshot.ownPlanFallback })
            // A focus event with the camera over the terminal is Google's word on the terminal.
            h.read { googleBuildingFocused() }
            h.read {
                assertFalse(snapshot.ownPlanFallback)
                assertFalse(drawsOwnFloorPlan)
                assertEquals(listOf("3", "2", "1"), floorControl!!.options.map { it.label })
            }
        } finally { h.close() }
    }

    @Test fun aBuildingHeldFromSomewhereElseDoesNotStopOurPlanStandingIn() {
        val h = Harness(googleWaitMs = 250)
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            // Somewhere else first, where Google brings a building into focus.
            h.look(LatLng(spot.latitude + 0.02, spot.longitude), 18f)
            google.building = threeFloors
            google.active = 2
            h.read { googleBuildingFocused() }
            // The camera comes over the terminal with no focus event: the levels held are
            // still that other building's. Nothing has marked this terminal before. Google has
            // shown no building here, so after the wait our plan stands in all the same.
            h.look(spot, 18f)
            h.await("Terminal 4") { browseTitle == "JFK" && isShowing }
            h.await("our own plan, though levels from elsewhere are still held") { drawsOwnFloorPlan }
            h.read {
                assertTrue(snapshot.ownPlanFallback)
                assertTrue("Google stays on under it", googleIndoorEnabled)
            }
            // Google's word on the terminal itself hands the plan back, and with a building in
            // focus here the wait does not start again.
            h.read { googleBuildingFocused() }
            h.read { assertFalse(snapshot.ownPlanFallback); assertFalse(drawsOwnFloorPlan) }
            Thread.sleep(700)
            h.read { assertFalse(snapshot.ownPlanFallback); assertFalse(drawsOwnFloorPlan) }
        } finally { h.close() }
    }

    /** A point outside every mapped outline whose distance to the outline around [inside] falls in [metres]. */
    private fun offTheOutline(h: Harness, inside: LatLng, metres: ClosedFloatingPointRange<Double>): LatLng {
        val outlines = h.read { features.filter { it.kind == IndoorFeature.Kind.FOOTPRINT && it.coordinates.size >= 4 } }
        val outline = outlines.first { IndoorPlanner.contains(it.coordinates, inside) }
        val middle = outline.centroid
        for (corner in outline.coordinates) {
            val away = Geo.distance(middle, corner)
            var beyond = 1.0
            while (beyond <= 150.0) {
                val scale = (away + beyond) / away
                val p = LatLng(middle.latitude + (corner.latitude - middle.latitude) * scale, middle.longitude + (corner.longitude - middle.longitude) * scale)
                if (outlines.none { IndoorPlanner.contains(it.coordinates, p) } && IndoorPlanner.boundaryDistance(outline.coordinates, p) in metres) return p
                beyond += 1.0
            }
        }
        throw AssertionError("no point $metres m off the outline")
    }

    @Test fun aFocusPointAFewMetresOutsideTheOutlineIsStillTheTerminals() {
        val h = Harness(googleWaitMs = 250)
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            h.await("our own plan at JFK") { drawsOwnFloorPlan }
            val far = offTheOutline(h, spot, 50.0..90.0)
            val near = offTheOutline(h, spot, 4.0..11.0)
            // The map itself is ahead of the last camera report: the building gains focus with
            // its middle 60 m off the outline. That is the building next door.
            google.camera = far
            google.building = threeFloors
            google.active = 2
            h.read { googleBuildingFocused() }
            h.read { assertTrue(snapshot.ownPlanFallback) }
            // Eight metres off it is the terminal: the two maps do not trace one wall alike.
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            google.camera = near
            google.building = threeFloors
            h.read { googleBuildingFocused() }
            h.read { assertFalse(snapshot.ownPlanFallback); assertFalse(drawsOwnFloorPlan) }
            // And it is not then taken for "nothing here": our plan does not come back.
            Thread.sleep(700)
            h.read { assertFalse(snapshot.ownPlanFallback) }
        } finally { h.close() }
    }

    @Test fun aPickIsNotCountedAsGivenByAFloorGoogleHasSinceLeft() {
        val h = Harness()
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            // A row on one floor only, so there is one level of Google's it can be matched to.
            val n = numberedLikeTheVenue(h) { rows -> rows.filter { it.floors.size == 1 }.minBy { Geo.distance(spot, it.coordinate) } }
            val wanted = n.numbers.indexOf(n.poi.floors.single().toInt())
            assertTrue(wanted >= 0 && wanted != n.top)
            // The camera is at the row, and the building in focus there is showing the row's floor.
            h.look(n.poi.coordinate, 18f)
            google.building = n.levels
            google.active = wanted
            h.read { googleBuildingFocused() }
            assertEquals(wanted.toString(), h.read { floorControl!!.selectedKey })
            // Google moves to another floor; its level event has not reached us yet.
            google.active = n.top
            val flight = h.read { select(n.poi) }
            h.look(flight.target, flight.zoom)
            h.await("the row's floor, asked of the map as it is") { google.activated.size == 1 }
            assertEquals(listOf(wanted), google.activated.toList())
            assertEquals(wanted, google.active)
            assertEquals(wanted.toString(), h.read { floorControl!!.selectedKey })

            // The other way round: the map is already on the row's floor though the last event
            // said otherwise. Nothing is switched, and the pick is still used up.
            h.read { selectFloor(n.top.toString()) }
            assertEquals(listOf(wanted, n.top), google.activated.toList())
            google.active = wanted
            h.read { select(n.poi) }
            h.look(flight.target, flight.zoom)
            Thread.sleep(500)
            assertEquals(listOf(wanted, n.top), google.activated.toList())
            assertEquals(wanted.toString(), h.read { floorControl!!.selectedKey })
        } finally { h.close() }
    }

    @Test fun aBuildingThatArrivesLateWithTheCameraStillGetsItsRememberedFloorBack() {
        val h = Harness(googleWaitMs = 250)
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            google.building = threeFloors
            google.active = 2
            h.read { googleBuildingFocused() }
            h.await("Terminal 4, on Google's plan") { browseTitle == "JFK" && isShowing && floorControl != null }
            // A floor chosen by hand in Google's building.
            h.read { selectFloor("0") }
            assertEquals(listOf(0), google.activated.toList())
            // Google drops the building; after the wait our plan stands in.
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            h.await("our own plan at JFK") { drawsOwnFloorPlan }
            // It comes back late, on its default floor. The camera has not moved and does not.
            google.building = threeFloors
            google.active = 2
            h.read { googleBuildingFocused() }
            h.read { assertFalse(drawsOwnFloorPlan) }
            h.await("the remembered floor, put back after the handover") { google.activated.size == 2 }
            assertEquals(listOf(0, 0), google.activated.toList())
            Thread.sleep(500)
            assertEquals("once", listOf(0, 0), google.activated.toList())
            assertEquals("0", h.read { floorControl!!.selectedKey })
        } finally { h.close() }
    }

    @Test fun aHandoverBroughtAboutByTheCameraStillPutsTheRememberedFloorBack() {
        val h = Harness(googleWaitMs = 250)
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            google.building = threeFloors
            google.active = 2
            h.read { googleBuildingFocused() }
            h.await("Terminal 4, on Google's plan") { browseTitle == "JFK" && isShowing && floorControl != null }
            h.read { selectFloor("0") }
            assertEquals(listOf(0), google.activated.toList())
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            h.await("our own plan at JFK") { drawsOwnFloorPlan }

            // The last camera report has the middle of the map just off the terminal's outline.
            val (_, off) = justOutside(h, 30.0)
            h.look(off, 18f)
            h.await("still the airport, still ours") { browseTitle == "JFK" && snapshot.ownPlanFallback }
            // The map itself is already back over the terminal when Google's building gains
            // focus, on its default floor. By the last report the camera is not over the
            // outline, so the plan is not handed back yet; the wait for the remembered floor
            // ends while ours still stands in, and changes nothing.
            google.camera = spot
            google.building = threeFloors
            google.active = 2
            h.read { googleBuildingFocused() }
            Thread.sleep(400)
            h.read { assertTrue(snapshot.ownPlanFallback) }
            assertEquals(listOf(0), google.activated.toList())
            // The camera report catches up. That hands the plan back, with no focus event to
            // go with it, and the floor chosen by hand is still put back.
            h.look(spot, 18f)
            h.read { assertFalse(snapshot.ownPlanFallback) }
            h.await("the remembered floor, after a handover no focus event announced") { google.activated.size == 2 }
            assertEquals(listOf(0, 0), google.activated.toList())
        } finally { h.close() }
    }

    @Test fun aPickOwedWhenThePlanIsHandedBackIsGivenBeforeAnyRememberedFloor() {
        val h = Harness(googleWaitMs = 700)
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            val n = numberedLikeTheVenue(h) { rows -> rows.filter { it.floors.size == 1 }.minBy { Geo.distance(spot, it.coordinate) } }
            val wanted = n.numbers.indexOf(n.poi.floors.single().toInt())
            h.look(n.poi.coordinate, 18f)
            google.building = n.levels
            google.active = n.top
            h.read { googleBuildingFocused() }
            // The top floor, chosen by hand: remembered for this building.
            val other = n.levels.indices.first { it != wanted && it != n.top }
            h.read { selectFloor(other.toString()) }
            assertEquals(listOf(other), google.activated.toList())
            // Google drops the building. A row is picked while it is silent, before ours stands in.
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            h.read { assertFalse(drawsOwnFloorPlan) }
            val flight = h.read { select(n.poi) }
            h.look(flight.target, flight.zoom)
            h.await("our own plan at JFK") { drawsOwnFloorPlan }
            // The building arrives late on its default floor. The pick has its floor at once;
            // the floor remembered from before is not then put back over it.
            google.building = n.levels
            google.active = n.top
            h.read { googleBuildingFocused() }
            h.read { assertFalse(drawsOwnFloorPlan) }
            assertEquals(listOf(other, wanted), google.activated.toList())
            Thread.sleep(700)
            assertEquals(listOf(other, wanted), google.activated.toList())
        } finally { h.close() }
    }

    @Test fun twoBuildingsWithTheSameFloorLabelsSixtyMetresApartDoNotShareAChosenFloor() {
        // Nothing of ours mapped: no outline says whose a focus point is, so only distance does.
        val h = Harness(venues = "[${row("AAA", nowhereA, 1500, kind = "airport")}]")
        val google = FakeGoogle(threeFloors, active = 2)
        val next = LatLng(nowhereA.latitude + 60.0 / 111_320.0, nowhereA.longitude)
        try {
            h.read { attachSource(google) }
            h.look(nowhereA, 18f)
            h.await("the airport") { knownVenue?.shortName == "AAA" && floorControl != null }
            h.read { googleBuildingFocused() }
            h.read { selectFloor("0") }
            assertEquals(listOf(0), google.activated.toList())

            // The building next door, 60 m on, with the very same floor labels, at its own default.
            h.look(next, 18f)
            google.active = 2
            h.read { googleBuildingFocused() }
            Thread.sleep(500)
            assertEquals("it could be another building: its floor is left alone", listOf(0), google.activated.toList())
            assertEquals("2", h.read { floorControl!!.selectedKey })
            // Its own choice is kept beside the first, not over it.
            h.read { selectFloor("1") }
            assertEquals(listOf(0, 1), google.activated.toList())

            h.look(nowhereA, 18f)
            google.active = 2
            h.read { googleBuildingFocused() }
            h.await("the first building's floor") { floorControl?.selectedKey == "0" }
            h.look(next, 18f)
            google.active = 2
            h.read { googleBuildingFocused() }
            h.await("the second building's floor") { floorControl?.selectedKey == "1" }
            assertEquals(listOf(0, 1, 0, 1), google.activated.toList())
        } finally { h.close() }
    }

    @Test fun oneMappedOutlineMakesTwoFocusPointsEightyMetresApartOneBuilding() {
        val h = Harness()
        val google = FakeGoogle(threeFloors, active = 2)
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            h.await("Terminal 4") { isShowing }
            h.read { googleBuildingFocused() }
            val outline = h.read { features.first { it.kind == IndoorFeature.Kind.FOOTPRINT } }
            assertTrue(IndoorPlanner.contains(outline.coordinates, spot))
            val identity = h.read { identityKey }
            h.read { selectFloor("0") }
            assertEquals(listOf(0), google.activated.toList())
            // Further along the same terminal: beyond what distance alone would vouch for, inside the same outline.
            val along = h.read { features }.map { it.centroid }.first {
                IndoorPlanner.contains(outline.coordinates, it) &&
                    Geo.distance(spot, it) in (IndoorState.GOOGLE_BUILDING_NEAR + 10)..(IndoorState.GOOGLE_BUILDING_REACH - 10)
            }
            h.look(along, 18f)
            google.active = 2
            h.read { googleBuildingFocused() }
            h.await("the terminal's chosen floor") { floorControl?.selectedKey == "0" }
            assertEquals(identity, h.read { identityKey })
            assertEquals(listOf(0, 0), google.activated.toList())
        } finally { h.close() }
    }

    @Test fun aFloorChosenOnOurStandInPlanEndsAPickStillOwed() {
        val h = Harness(googleWaitMs = 250)
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            // Too far out for the stand-in to start: the plan is still meant to be Google's.
            h.look(spot, 16.6f)
            h.await("Terminal 4") { isShowing }
            val outline = h.read { features.first { it.kind == IndoorFeature.Kind.FOOTPRINT } }
            val n = numberedLikeTheVenue(h) { rows ->
                rows.filter { IndoorPlanner.contains(outline.coordinates, it.coordinate) }.minBy { Geo.distance(spot, it.coordinate) }
            }
            assertFalse(h.read { drawsOwnFloorPlan })
            val flight = h.read { select(n.poi) }
            // Close in at the row, Google stays silent, and our plan stands in. The pick is still owed.
            h.look(flight.target, 18f)
            h.await("our own plan standing in") { drawsOwnFloorPlan }
            // A floor chosen by hand on our plan: that is the last word.
            val chosen = h.read { levels.first { it.value != selectedLevel } }
            h.read { selectFloor(chosen.value.toString()) }
            assertEquals(chosen.value, h.read { selectedLevel })
            // Google's building turns up after all, numbered to match the row. The pick is over.
            google.building = n.levels
            google.active = n.top
            h.read { googleBuildingFocused() }
            h.read { assertFalse("the plan is Google's again", drawsOwnFloorPlan) }
            // The camera is still at the row, and reports so: the moment an owed pick would be given.
            h.look(flight.target, 18f)
            Thread.sleep(700)
            assertTrue("the hand-chosen floor ended the pick", google.activated.isEmpty())
            assertEquals(0, google.attempts)
        } finally { h.close() }
    }

    @Test fun aRememberedFloorIsCheckedAgainstTheFloorTheMapIsShowingNotTheLastLevelEvent() {
        val h = Harness()
        val google = FakeGoogle(threeFloors, active = 2)
        try {
            h.read { attachSource(google) }
            h.look(insideTerminal4(), 18f)
            h.await("Terminal 4") { isShowing }
            h.read { googleBuildingFocused() }
            h.read { selectFloor("0") }
            assertEquals(listOf(0), google.activated.toList())

            // The building loses focus and regains it still on the chosen floor. Then Google
            // goes back to its default, and the level event for that has not reached us when
            // the wait ends: what we last heard is "floor 0", the floor to be put back.
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            google.building = threeFloors
            google.active = 0
            h.read {
                googleBuildingFocused()
                assertEquals("0", floorControl!!.selectedKey)
                google.active = 2
            }
            // Taken at its word the building was marked dealt with and left on Google's default.
            h.await("the remembered floor, put back over the one actually showing") { google.activated.size == 2 }
            assertEquals(listOf(0, 0), google.activated.toList())
            assertEquals(0, google.active)
            assertEquals("0", h.read { floorControl!!.selectedKey })
            // The late event arrives. The building is dealt with: nothing more is asked of it.
            h.read { refreshGoogleBuilding() }
            Thread.sleep(400)
            assertEquals(listOf(0, 0), google.activated.toList())

            // The other way round: the last event said the default, and the map is already on
            // the remembered floor. Nothing is switched, and the button says what is showing.
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            google.building = threeFloors
            google.active = 2
            h.read {
                googleBuildingFocused()
                assertEquals("2", floorControl!!.selectedKey)
                google.active = 0
            }
            h.await("the floor the map is showing") { floorControl?.selectedKey == "0" }
            Thread.sleep(300)
            assertEquals("no switch was needed", listOf(0, 0), google.activated.toList())
        } finally { h.close() }
    }

    @Test fun aFocusPointJustOffTheOutlineIsTheTerminalsForPicksAndRememberedFloorsToo() {
        val h = Harness()
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            val spot = insideTerminal4()
            h.look(spot, 18f)
            h.await("Terminal 4") { isShowing }
            val outline = h.read { features.first { it.kind == IndoorFeature.Kind.FOOTPRINT && IndoorPlanner.contains(it.coordinates, spot) } }
            val edge = offTheOutline(h, spot, 4.0..11.0)
            // A row inside the terminal, further from that focus point than distance alone vouches for.
            val n = numberedLikeTheVenue(h) { rows ->
                rows.filter { it.floors.size == 1 && IndoorPlanner.contains(outline.coordinates, it.coordinate) }
                    .first { Geo.distance(edge, it.coordinate) in (IndoorState.PENDING_FLOOR_REACH + 10)..(IndoorState.GOOGLE_BUILDING_REACH - 10) }
            }
            val wanted = n.numbers.indexOf(n.poi.floors.single().toInt())
            assertTrue(wanted >= 0 && wanted != n.top)
            assertTrue(Geo.distance(edge, n.poi.coordinate) > IndoorState.PENDING_FLOOR_REACH)

            // Google's building gains focus with the middle of the map a few metres outside
            // our outline: accepted as this terminal's, so the plan is Google's.
            google.camera = edge
            google.building = n.levels
            google.active = n.top
            h.read { googleBuildingFocused() }
            h.read { assertFalse(drawsOwnFloorPlan); assertFalse(snapshot.ownPlanFallback) }
            google.camera = null

            // The pick: one terminal, one Google building, no focus event on the way.
            val flight = h.read { select(n.poi) }
            h.look(flight.target, flight.zoom)
            h.await("the row's floor, given to the building whose focus point is just off the outline") { google.activated.size == 1 }
            assertEquals(listOf(wanted), google.activated.toList())

            // A floor chosen by hand there is remembered for the same building, and put back
            // when it regains focus from the row's side of the terminal.
            val chosen = (n.numbers.indices).first { it != wanted && it != n.top }
            h.read { selectFloor(chosen.toString()) }
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            google.building = n.levels
            google.active = n.top
            h.read { googleBuildingFocused() }
            h.await("the chosen floor, back") { google.activated.lastOrNull() == chosen && google.activated.size == 3 }
            // And the other way: chosen with the focus point inside, back with it just off the outline.
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            google.camera = edge
            google.building = n.levels
            google.active = n.top
            h.read { googleBuildingFocused() }
            h.await("the chosen floor, back at the edge") { google.activated.size == 4 }
            assertEquals(listOf(wanted, chosen, chosen, chosen), google.activated.toList())
        } finally { h.close() }
    }

    @Test fun aPointBesideTwoOutlinesIsNeithersAndOneInsideAnOutlineIsThatOnes() {
        // Two terminals side by side, 20 m of apron between them.
        fun metres(north: Double, east: Double) = LatLng(40.0 + north / 111_320.0, -74.0 + east / (111_320.0 * Math.cos(Math.toRadians(40.0))))
        fun terminal(id: Long, west: Double, east: Double) = IndoorFeature(
            id, IndoorFeature.Kind.FOOTPRINT, "T$id", listOf(0.0),
            listOf(metres(0.0, west), metres(0.0, east), metres(100.0, east), metres(100.0, west), metres(0.0, west)), isArea = true, isTerminal = true,
        )
        val a = terminal(1, 0.0, 100.0)
        val b = terminal(2, 120.0, 220.0)
        val both = listOf(a, b)
        assertEquals(a.key, IndoorState.outlineOf(both, metres(50.0, 50.0)))
        // A few metres outside A's far wall, with nothing else near: A's.
        assertEquals(a.key, IndoorState.outlineOf(both, metres(50.0, -8.0)))
        assertNull("beyond the margin it is no building's", IndoorState.outlineOf(both, metres(50.0, -25.0)))
        // Between the two, within the margin of both: it cannot be told whose, so neither's.
        assertNull(IndoorState.outlineOf(both, metres(50.0, 110.0)))
        // Just inside B, though within the margin of... nothing of A's reaches 20 m: B's.
        assertEquals(b.key, IndoorState.outlineOf(both, metres(50.0, 121.0)))
        // Nearer A's wall than the margin and further than it from B's: A's alone.
        assertEquals(a.key, IndoorState.outlineOf(both, metres(50.0, 103.0)))
        // Inside one outline wins over being beside another, however close the other's wall.
        val touching = listOf(a, terminal(3, 102.0, 200.0))
        assertEquals(a.key, IndoorState.outlineOf(touching, metres(50.0, 99.0)))
        assertEquals(touching[1].key, IndoorState.outlineOf(touching, metres(50.0, 103.0)))
        assertNull(IndoorState.outlineOf(touching, metres(50.0, 101.0)))
        // The same outline loaded twice (two cells carry it) is still one outline.
        assertEquals(a.key, IndoorState.outlineOf(listOf(a, a), metres(50.0, -8.0)))
    }

    @Test fun aRememberedFloorThatWouldNotActivateIsTriedAgain() {
        val h = Harness()
        val google = FakeGoogle(threeFloors, active = 2)
        try {
            h.read { attachSource(google) }
            h.look(insideTerminal4(), 18f)
            h.await("Terminal 4") { isShowing }
            h.read { googleBuildingFocused() }
            h.read { selectFloor("0") }
            assertEquals(listOf(0), google.activated.toList())
            // The building loses focus and regains it at Google's default, and this time the level will not take.
            google.building = emptyList()
            h.read { googleBuildingFocused() }
            google.failing = true
            google.building = threeFloors
            google.active = 2
            h.read { googleBuildingFocused() }
            h.await("the first try") { google.attempts >= 2 }
            Thread.sleep(200)
            assertEquals("2", h.read { floorControl!!.selectedKey })
            assertEquals(listOf(0), google.activated.toList())
            // The building is not marked as dealt with: the next event tries again, and it takes.
            google.failing = false
            h.read { refreshGoogleBuilding() }
            h.await("the remembered floor, at the second try") { floorControl?.selectedKey == "0" }
            assertEquals(listOf(0, 0), google.activated.toList())
            // Dealt with now: nothing more is asked of it.
            val attempts = google.attempts
            h.read { refreshGoogleBuilding() }
            Thread.sleep(500)
            assertEquals(attempts, google.attempts)
        } finally { h.close() }
    }

    @Test fun theMapHeightThatShowsIsTheOneTheCameraMathsUses() {
        // What shows above the sheet, kept between a floor and the screen.
        assertEquals(520f, IndoorCamera.viewportHeightDp(520f, 800f), 0f)
        assertEquals(800f, IndoorCamera.viewportHeightDp(900f, 800f), 0f)
        assertEquals(IndoorCamera.MINIMUM_VIEWPORT_HEIGHT_DP, IndoorCamera.viewportHeightDp(40f, 800f), 0f)
        assertEquals(800f, IndoorCamera.viewportHeightDp(Float.NaN, 800f), 0f)
        assertEquals(200f, IndoorCamera.viewportHeightDp(40f, 200f), 0f)

        val h = Harness()
        try {
            val spot = insideTerminal4()
            // A zoom at which a 760 dp map is 1,500 m away, past where floor plans show…
            val zoom = IndoorCamera.zoom(1_500.0, spot.latitude)
            h.look(spot, zoom)
            Thread.sleep(400)
            assertFalse(h.read { isShowing })
            // …and 400 dp of map, with the sheet up, is 790 m away: the same zoom is close enough.
            val short = 400.0
            assertEquals(789.5, IndoorCamera.distance(zoom, spot.latitude, short), 1.0)
            h.look(spot, zoom, short)
            h.await("Terminal 4 on the shorter map") { isShowing }
            assertEquals(IndoorCamera.zoomStep(IndoorCamera.distance(zoom, spot.latitude, short)), h.read { zoomStep })

            // Flights are framed for the same height: 220 m of ground in the map that shows.
            h.await("a place") { pois.isNotEmpty() }
            val poi = h.read { pois.first() }
            val flight = h.read { select(poi) }
            assertEquals(IndoorCamera.zoom(IndoorState.DIRECTORY_DISTANCE, poi.coordinate.latitude, short), flight.zoom, 0.001f)
            assertEquals(220.0, IndoorCamera.distance(flight.zoom, poi.coordinate.latitude, short), 1.0)
            assertTrue("not the zoom a full-height map would get", IndoorCamera.zoom(IndoorState.DIRECTORY_DISTANCE, poi.coordinate.latitude) - flight.zoom > 0.9f)
            // Arrival too.
            val arrival = h.read { locationChanged(spot, 10.0, cameraIsFree = true) }!!
            assertEquals(IndoorCamera.zoom(VenueArrival.CAMERA_DISTANCE, spot.latitude, short), arrival.zoom, 0.001f)
        } finally { h.close() }
    }

    @Test fun anOutlinesOwnFloorDoesNotVetoTheMatch() {
        // A relation outline carries floor 0 for want of a tag. Google numbers this terminal 1 to 3:
        // only the floors of what is inside are asked of Google's levels.
        val ring = listOf(LatLng(0.0, 0.0), LatLng(0.0, 1.0), LatLng(1.0, 1.0), LatLng(0.0, 0.0))
        val outline = IndoorFeature(1, K.FOOTPRINT, "Terminal 5", listOf(0.0), ring, true, type = IndoorFeature.Type.RELATION)
        val gate = IndoorFeature(2, K.GATE, "Gate 12", listOf(2.0), listOf(LatLng(0.5, 0.5)), false)
        val shop = IndoorFeature(3, K.SHOP, "News", listOf(1.0), ring, true)
        val mapped = listOf(outline, gate, shop)
        assertEquals(listOf(2.0, 1.0), IndoorFloors.contentLevels(mapped))
        val names = listOf("3", "2", "1")
        assertEquals(1, IndoorFloors.googleIndex(listOf(2.0), IndoorFloors.contentLevels(mapped), names))
        // With the outline's 0 counted, nothing would ever match here.
        assertNull(IndoorFloors.googleIndex(listOf(2.0), mapped.flatMap { it.levels }.distinct(), names))
    }

    @Test fun theBundledJfkCellYieldsItsRelationTerminals() {
        val footprints = features(cellText("indoor_6774_-12298")).filter { it.kind == K.FOOTPRINT }
        val relations = footprints.filter { it.key.type == IndoorFeature.Type.RELATION }.mapNotNull { it.name }.toSet()
        assertTrue("got $relations", relations.containsAll(listOf("Terminal 5", "Terminal 7", "Terminal 8")))
        assertTrue(footprints.filter { it.key.type == IndoorFeature.Type.RELATION }.all { it.coordinates.size >= 4 })
    }

    @Test fun everyBundledTerminalOrStationRelationYieldsAnOutline() {
        var checked = 0
        for (file in assets.listFiles { f -> f.extension == "json" }!!) {
            val text = file.readText()
            val relations = kotlinx.serialization.json.Json.parseToJsonElement(text).jsonObject["elements"]!!.jsonArray
                .map { it.jsonObject }.filter { it["type"]?.jsonPrimitive?.content == "relation" }
            if (relations.isEmpty()) continue
            val outlined = features(text).filter { it.kind == K.FOOTPRINT && it.key.type == IndoorFeature.Type.RELATION }
            for (relation in relations) {
                val id = relation["id"]!!.jsonPrimitive.content.toLong()
                val tags = relation["tags"]?.jsonObject
                val building = tags?.get("aeroway")?.jsonPrimitive?.content == "terminal" ||
                    tags?.get("building")?.jsonPrimitive?.content in setOf("train_station", "transportation")
                if (!building || tags?.containsKey("indoor") == true) continue
                checked++
                val rings = outlined.filter { it.key.id == id }
                assertTrue("${file.name} relation $id (${tags?.get("name")}) has no outline", rings.isNotEmpty())
                assertTrue("${file.name} relation $id", rings.all { it.coordinates.size >= 4 })
            }
        }
        // Counted once per cell a relation appears in: 50 occurrences of 18 relations in the bundled cells.
        assertTrue("checked $checked", checked >= 50)
    }

    @Test fun aTerminalMappedAsARelationIsChosenTitledAndSwitchesGooglesFloor() {
        // Newark's Terminal C is a multipolygon relation and the only outline over its places,
        // so here the relation itself is the building chosen. (At JFK's Terminal 8 the same
        // building is also mapped as a plain way, which wins the tie.)
        // The terminal straddles two cells; the app loads both, and so does this.
        val all = (features(cellText("indoor_6781_-12363")) + features(cellText("indoor_6782_-12363"))).distinctBy { it.key }
        val terminal = all.first { it.kind == K.FOOTPRINT && it.key.type == IndoorFeature.Type.RELATION && it.key.id == 13760610L && it.key.ring == 0 }
        val place = all.first { f ->
            f.kind != K.FOOTPRINT && f.name != null && f.levels.isNotEmpty() && f.levels.all { it == kotlin.math.floor(it) } && IndoorPlanner.contains(terminal.coordinates, f.centroid)
        }
        assertDirectoryRowSwitchesGooglesFloor(place.centroid, "Newark Terminal C", footprint = terminal.key, title = "EWR")
    }

    @Test fun pennStationsOutlineFragmentsDoNotStandInForTheStation() {
        // Penn Station is a `site` relation of three buildings, none holding the 8 features a
        // venue needs: the station stays a listed venue with the places around it, and no one
        // fragment's floor plan is drawn as if it were the whole station.
        val penn = LatLng(40.7506, -73.9935)
        val all = features(cellText(IndoorCell.of(penn).fileName))
        val rings = all.filter { it.kind == K.FOOTPRINT && it.key.type == IndoorFeature.Type.RELATION && it.key.id == 3568744L }
        assertEquals(3, rings.size)
        val h = Harness()
        try {
            h.look(penn, 18f)
            h.await("Penn Station") { browseTitle == "Penn Station" }
            Thread.sleep(300)
            h.read {
                assertTrue("no fragment is the building", snapshot.identity?.footprint?.let { it.id != 3568744L } ?: true)
            }
        } finally { h.close() }
    }

    @Test fun aDirectoryPickUsesUpAnArrivalStillOwed() {
        val h = Harness()
        try {
            fun north(metres: Double) = LatLng(grandCentral.latitude + metres / 111_320, grandCentral.longitude)
            // Inside the venue with the map busy (a place card open): the arrival is owed, not flown.
            assertNull(h.read { locationChanged(grandCentral, 20.0, cameraIsFree = false) })
            h.look(grandCentral, 18.4f)
            h.await("Grand Central") { pois.isNotEmpty() }
            val poi = h.read { pois.first() }
            assertEquals(poi.coordinate, h.read { select(poi) }.target)
            // The map is free again and a fix arrives: the owed arrival must not fly it back to the person.
            assertNull(h.read { locationChanged(north(5.0), 20.0, cameraIsFree = true) })
            assertNull(h.read { locationChanged(north(40.0), 20.0, cameraIsFree = true) })
        } finally { h.close() }
    }

    @Test fun pickingAPlaceFromTheDirectoryStopsFollowUntilRecentre() {
        val h = Harness()
        try {
            fun north(metres: Double) = LatLng(grandCentral.latitude + metres / 111_320, grandCentral.longitude)
            assertNotNull(h.read { locationChanged(grandCentral, 20.0, cameraIsFree = true) })
            h.look(grandCentral, 18.4f)
            assertNotNull("following", h.read { locationChanged(north(12.0), 20.0, cameraIsFree = true) })
            h.await("Grand Central") { pois.isNotEmpty() }
            val poi = h.read { pois.first() }
            assertEquals(poi.coordinate, h.read { select(poi) }.target)
            // The next fix, 20 m on, must not fly the map back to the person.
            assertNull(h.read { locationChanged(north(32.0), 20.0, cameraIsFree = true) })
            assertNull(h.read { locationChanged(north(60.0), 20.0, cameraIsFree = true) })
            // The recenter button brings follow back.
            assertNotNull(h.read { recenter() })
            assertNotNull(h.read { locationChanged(north(80.0), 20.0, cameraIsFree = true) })
        } finally { h.close() }
    }

    @Test fun anUnlistedTerminalIsFoundWhenGoogleFocusesItAndHandedToGooglesPlan() {
        // Jacksonville's terminal: bundled, but in no bundled venue list.
        val all = features(cellText("indoor_5081_-13614"))
        val terminal = all.first { it.kind == K.FOOTPRINT && it.isTerminal && it.type == IndoorFeature.Type.WAY }
        val spot = terminal.coordinates.take(terminal.coordinates.size - 1).let { ring ->
            // A point just inside the outline: the middle of the first edge, nudged toward the centroid.
            val c = terminal.centroid
            sequenceOf(c, LatLng((ring[0].latitude + c.latitude) / 2, (ring[0].longitude + c.longitude) / 2))
                .firstOrNull { IndoorPlanner.contains(terminal.coordinates, it) } ?: c
        }
        assertNull(KnownVenue.at(spot, KnownVenue.bundled))
        val h = Harness()
        val google = FakeGoogle()
        try {
            h.read { attachSource(google) }
            h.look(spot, 18f)
            Thread.sleep(400)
            val ownFirst = h.read { drawsOwnFloorPlan }
            h.read {
                assertNull("no airport is known here yet", knownVenue)
                // Google must stay on over an unlisted terminal, or its building could never announce itself.
                assertTrue(googleIndoorEnabled)
            }
            google.building = listOf(GoogleLevel("2", "Level 2"), GoogleLevel("1", "Level 1"))
            h.read { refreshGoogleBuilding() }
            h.await("the airport, found") { knownVenue?.isAirport == true }
            h.read {
                assertTrue(knownVenue!!.usesBuiltInPlan)
                assertEquals(KnownVenue.FOUND_AIRPORT_RADIUS, knownVenue!!.radius, 0.0)
                assertNotNull(browseTitle)
                assertFalse("our plan (shown first: $ownFirst) gives way to Google's", drawsOwnFloorPlan)
                assertTrue(googleIndoorEnabled)
                assertEquals(listOf("2", "1"), floorControl!!.options.map { it.label })
            }
            // Remembered for the session, and it counts for arrival within 600 m.
            google.building = emptyList()
            h.read { refreshGoogleBuilding() }
            assertTrue(h.read { knownVenue?.isAirport == true })
            assertNotNull(h.read { locationChanged(terminal.centroid, 20.0, cameraIsFree = true) })
            assertEquals(0, h.network.calls)
        } finally { h.close() }
    }

    @Test fun arrivalTurnsFollowOnUntilTheMapIsMovedByHand() {
        val h = Harness()
        try {
            fun north(metres: Double) = LatLng(grandCentral.latitude + metres / 111_320, grandCentral.longitude)
            assertFalse(h.read { arrivalInFlight })
            assertNull("no venue yet, so the recenter button is the ordinary one", h.read { recenter() })
            val arrived = h.read { locationChanged(grandCentral, 20.0, cameraIsFree = true) }!!
            assertEquals(IndoorCamera.zoom(420.0, grandCentral.latitude), arrived.zoom, 0.001f)
            assertTrue("the first-fix recenter gives way to this flight", h.read { arrivalInFlight })
            // The map is where the flight left it; the person walks.
            h.look(grandCentral, 18.4f)
            assertNull("a metre is not worth a camera move", h.read { locationChanged(north(1.0), 20.0, cameraIsFree = true) })
            val followed = h.read { locationChanged(north(12.0), 20.0, cameraIsFree = true) }!!
            assertEquals(north(12.0), followed.target)
            assertEquals("follow keeps the zoom the map is at", 18.4f, followed.zoom, 0.0f)
            // A place card or directions: follow waits, and carries on afterwards.
            assertNull(h.read { locationChanged(north(30.0), 20.0, cameraIsFree = false) })
            assertEquals(north(40.0), h.read { locationChanged(north(40.0), 20.0, cameraIsFree = true) }!!.target)
            // A vague fix moves nothing and ends nothing.
            assertNull(h.read { locationChanged(north(60.0), 900.0, cameraIsFree = true) })
            assertNotNull(h.read { locationChanged(north(60.0), 20.0, cameraIsFree = true) })
            // The person drags the map: follow is over, also once the camera is free again.
            assertNull(h.read { locationChanged(north(80.0), 20.0, cameraIsFree = false, movedByHand = true) })
            assertNull(h.read { locationChanged(north(100.0), 20.0, cameraIsFree = true) })
            // The recenter button brings it back, at floor-plan zoom.
            val back = h.read { recenter() }!!
            assertEquals(north(100.0), back.target)
            assertEquals(IndoorCamera.zoom(420.0, back.target.latitude), back.zoom, 0.001f)
            assertNotNull(h.read { locationChanged(north(120.0), 20.0, cameraIsFree = true) })
            // Walking out ends it; there is nothing to recenter into.
            assertNull(h.read { locationChanged(LatLng(41.5, -73.0), 20.0, cameraIsFree = true) })
            assertNull(h.read { recenter() })
        } finally { h.close() }
    }

    // endregion

    @Test fun aTimedOutRemarkWithoutTheWordErrorIsNotACell() {
        val reply = kotlinx.serialization.json.Json { ignoreUnknownKeys = true }
            .decodeFromString(com.kovamaps.android.data.indoor.OverpassIndoorResponse.serializer(), """{"elements":[],"remark":"Query timed out"}""")
        org.junit.Assert.assertTrue(reply.isIncomplete)
    }
}
