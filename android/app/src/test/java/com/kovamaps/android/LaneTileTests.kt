package com.kovamaps.android

import com.kovamaps.android.data.lanes.LaneGuidanceService
import com.kovamaps.android.data.lanes.LaneTiles
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Kova's published lane tiles: which tile a junction is in, what a manifest and a tile must look like, and when to fall back to Overpass. */
class LaneTileTests {
    private val timesSquare = LatLng(40.7580, -73.9855)
    private val generation = "g20261125T042530Z-7c6906"
    private var clock = 1_800_000_000_000L // 2027-01-15

    private fun manifest(generation: String = this.generation, freshUntil: String = "2027-03-01T00:00:00Z", format: Int = 2, populated: Boolean = true): String {
        val (x, y) = LaneTiles.tile(timesSquare)!!
        return """{"format":$format,"generation":"$generation","built":"2026-11-25T04:25:30Z","fresh_until":"$freshUntil",
            "tile_count":1,"sources":[{"name":"new-york"}],
            "covered":{"$y":[[${x - 3},${x + 3}]],"${y + 1}":[[0,5],[$x,$x]]},
            "populated":{"$y":[${if (populated) "[$x,$x]" else ""}]}}"""
    }

    private fun tile(x: Int = LaneTiles.tile(timesSquare)!!.first, y: Int = LaneTiles.tile(timesSquare)!!.second) =
        """{"x":$x,"y":$y,"w":[
            {"t":{"turn:lanes":"left|through|through;right","oneway":"yes","highway":"primary"},"g":[-739855000,407560000,0,10000,0,10000]},
            {"t":{"turn:lanes:forward":"through|right"},"g":[-739900000,407580000,45000,0]}]}"""

    private class FakeHttp(var handler: (String) -> String) : HttpFetcher {
        val urls = ArrayList<String>()
        val timeouts = ArrayList<Long>()
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String { urls += url; timeouts += timeoutMs; return handler(url) }
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String = error("tiles are plain files")
        val manifests get() = urls.count { it.endsWith("manifest.json") }
        val tiles get() = urls.count { !it.endsWith("manifest.json") }
    }

    private fun tiles(http: FakeHttp) = LaneTiles(http, "https://tiles.example/", now = { clock })

    @Test fun aJunctionsTileIsTheUsualWebMercatorOneAtZoom14() {
        assertEquals(4824 to 6157, LaneTiles.tile(LatLng(40.7580, -73.9855)))
        assertEquals(0 to 0, LaneTiles.tile(LatLng(89.0, -180.0)))
        assertEquals(16383 to 16383, LaneTiles.tile(LatLng(-89.0, 180.0)))
        assertNull(LaneTiles.tile(LatLng(Double.NaN, 0.0)))
        assertNull(LaneTiles.tile(LatLng(91.0, 0.0)))
    }

    @Test fun aManifestIsReadOnlyInTheFormatThisBuildKnows() {
        val (x, y) = LaneTiles.tile(timesSquare)!!
        val read = LaneTiles.parseManifest(manifest())!!
        assertEquals(generation, read.generation)
        assertEquals(java.time.Instant.parse("2027-03-01T00:00:00Z").toEpochMilli(), read.freshUntilMs)
        assertTrue(read.contains(x, y))
        // Covered with no file: a real "no tagged way here", but not something to download.
        assertFalse(read.contains(x + 1, y))
        assertFalse(read.contains(x, y + 1))
        assertFalse(read.contains(x + 9, y))
        assertNull(LaneTiles.parseManifest(manifest(format = 3)))
        assertNull(LaneTiles.parseManifest(manifest(generation = "latest")))
        assertNull(LaneTiles.parseManifest(manifest(generation = "../../etc")))
        assertNull(LaneTiles.parseManifest(manifest(freshUntil = "soon")))
        assertNull(LaneTiles.parseManifest("""{"format":2,"generation":"$generation","fresh_until":"2027-03-01T00:00:00Z","covered":{"1":[[1]]},"populated":{}}"""))
        assertNull(LaneTiles.parseManifest("<html>Sign in to the airport Wi-Fi</html>"))
    }

    @Test fun aTilesWaysAreStepsInTenMillionthsOfADegree() {
        val (x, y) = LaneTiles.tile(timesSquare)!!
        val ways = LaneTiles.parseTile(tile(), x, y)!!
        assertEquals(2, ways.size)
        assertEquals("left|through|through;right", ways[0].tags["turn:lanes"])
        assertEquals(listOf(LatLng(40.756, -73.9855), LatLng(40.757, -73.9855), LatLng(40.758, -73.9855)), ways[0].geometry)
        assertEquals(LatLng(40.758, -73.9855), ways[1].geometry.last())
        // The road north into the junction, read the way an Overpass answer is.
        assertEquals("left|through|through;right", LaneGuidanceService.approachLanes(ways, timesSquare, 0.0))
        // Another tile's file, a page that is not a tile, a way cut short or off the planet: no answer at all.
        assertNull(LaneTiles.parseTile(tile(x = x + 1), x, y))
        assertNull(LaneTiles.parseTile("<html></html>", x, y))
        assertNull(LaneTiles.parseTile("""{"x":$x,"y":$y,"w":[{"t":{},"g":[1,2,3]}]}""", x, y))
        assertNull(LaneTiles.parseTile("""{"x":$x,"y":$y,"w":[{"t":{},"g":[1,2]}]}""", x, y))
        assertNull(LaneTiles.parseTile("""{"x":$x,"y":$y,"w":[{"t":{},"g":[-739855000,407560000,0,999999999]}]}""", x, y))
        assertNull(LaneTiles.parseTile("""{"x":$x,"y":$y,"w":[{"t":{"oneway":true},"g":[-739855000,407560000,0,10]}]}""", x, y))
        assertEquals(0, LaneTiles.parseTile("""{"x":$x,"y":$y,"w":[]}""", x, y)!!.size)
    }

    @Test fun aTileIsFetchedOnceUnderItsGenerationAndTheManifestOnceAnHour() = runBlocking {
        val (x, y) = LaneTiles.tile(timesSquare)!!
        val http = FakeHttp { url -> if (url.endsWith("manifest.json")) manifest() else tile() }
        val tiles = tiles(http)
        assertEquals(2, tiles.ways(timesSquare)!!.size)
        assertEquals(listOf("https://tiles.example/lanes/v1/manifest.json", "https://tiles.example/lanes/v1/$generation/14/$x/$y.json"), http.urls)
        assertTrue(http.timeouts.all { it == LaneTiles.REQUEST_MS })
        // The same square again, a block away: memory.
        assertNotNull(tiles.ways(LatLng(40.7585, -73.9850)))
        assertEquals(2, http.urls.size)
        // A square the build does not cover, or covers with nothing in it: Overpass's to answer, and no download.
        assertNull(tiles.ways(LatLng(40.7580, -73.80)))
        assertNull(tiles.ways(LatLng(40.7580, -73.9855 + 360.0 / 16384)))
        assertEquals(2, http.urls.size)
        // An hour on the manifest is read again; the tile, unchanged in its generation, is not.
        clock += LaneTiles.REVALIDATE_MS + 1
        assertNotNull(tiles.ways(timesSquare))
        assertEquals(2, http.manifests)
        assertEquals(1, http.tiles)
    }

    @Test fun aNewGenerationDropsTheTilesOfTheOld() = runBlocking {
        var live = generation
        val http = FakeHttp { url -> if (url.endsWith("manifest.json")) manifest(generation = live) else tile() }
        val tiles = tiles(http)
        assertNotNull(tiles.ways(timesSquare))
        live = "g20261201T000000Z-abcdef"
        clock += LaneTiles.REVALIDATE_MS + 1
        assertNotNull(tiles.ways(timesSquare))
        assertEquals(2, http.tiles)
        assertTrue(http.urls.last().contains("/$live/14/"))
    }

    @Test fun aTileThatFailsIsAskedForOnceMoreUnderAFreshManifestAndThenLeftToOverpass() = runBlocking {
        var failing = true
        val http = FakeHttp { url ->
            when {
                url.endsWith("manifest.json") -> manifest()
                failing -> throw HttpException(404, "")
                else -> tile()
            }
        }
        val tiles = tiles(http)
        assertNull(tiles.ways(timesSquare))
        assertEquals(2, http.manifests)
        assertEquals(2, http.tiles)
        // Never remembered as "no lanes": the next junction asks again and gets them.
        failing = false
        assertEquals(2, tiles.ways(timesSquare)!!.size)
    }

    @Test fun aManifestPastItsDateOrThatCannotBeFetchedIsNoCoverage() = runBlocking {
        // Past fresh_until: every tile is "not covered".
        val stale = FakeHttp { url -> if (url.endsWith("manifest.json")) manifest(freshUntil = "2027-01-01T00:00:00Z") else tile() }
        assertNull(tiles(stale).ways(timesSquare))
        assertEquals(0, stale.tiles)

        // Unreachable: nothing, and not asked for again on every junction.
        var up = false
        val http = FakeHttp { url -> if (!up) throw java.io.IOException("offline") else if (url.endsWith("manifest.json")) manifest() else tile() }
        val tiles = tiles(http)
        assertNull(tiles.ways(timesSquare))
        assertNull(tiles.ways(timesSquare))
        assertEquals(1, http.manifests)
        up = true
        clock += LaneTiles.RETRY_MS
        assertNotNull(tiles.ways(timesSquare))

        // The copy held stands through an outage for a day, then no longer.
        up = false
        clock += 2 * LaneTiles.REVALIDATE_MS
        assertNotNull("tile in memory, manifest still within its day", tiles.ways(timesSquare))
        clock += LaneTiles.MAX_AGE_MS
        assertNull(tiles.ways(timesSquare))
    }
}
