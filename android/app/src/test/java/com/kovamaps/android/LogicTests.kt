package com.kovamaps.android

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.geo.Polyline
import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.RouteStep
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.navigation.NavigationEngine
import com.kovamaps.android.data.sync.SupabaseBackend
import com.kovamaps.android.data.sync.SyncSnapshot
import com.kovamaps.android.data.gemini.GeminiClient
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LogicTests {
    private fun fav(id: String, title: String) = FavoritePlace(id, title, "addr", 1.0, 2.0)

    @Test fun polylineRoundTrips() {
        // Google's documented example.
        val pts = Polyline.decode("_p~iF~ps|U_ulLnnqC_mqNvxq`@")
        assertEquals(3, pts.size)
        assertEquals(38.5, pts[0].latitude, 1e-5)
        assertEquals(-120.2, pts[0].longitude, 1e-5)
        assertEquals("_p~iF~ps|U_ulLnnqC_mqNvxq`@", Polyline.encode(pts))
    }

    @Test fun distanceAndBearing() {
        val a = LatLng(40.0, -74.0)
        val b = LatLng(40.0, -73.0)
        assertEquals(85_000.0, Geo.distance(a, b), 1_500.0)
        assertEquals(90.0, Geo.bearing(a, b), 0.5)
        assertEquals(-20.0, Geo.headingDelta(10.0, 350.0), 1e-9)
    }

    @Test fun mergeKeepsAddsAndHonoursDeletes() {
        val base = SyncSnapshot(listOf(fav("A", "a"), fav("B", "b")), emptyList(), "t")
        // Local deleted B and added C; remote added D.
        val local = SyncSnapshot(listOf(fav("A", "a"), fav("C", "c")), emptyList(), "t")
        val remote = SyncSnapshot(listOf(fav("A", "a"), fav("B", "b"), fav("D", "d")), emptyList(), "t")
        val merged = SyncSnapshot.merged(local, remote, base, "now")
        assertEquals(listOf("A", "C", "D"), merged.favorites.map { it.id })
    }

    @Test fun mergeFirstSyncIsUnion() {
        val local = SyncSnapshot(listOf(fav("A", "a")), emptyList(), "t")
        val remote = SyncSnapshot(listOf(fav("B", "b")), emptyList(), "t")
        val merged = SyncSnapshot.merged(local, remote, SyncSnapshot.empty, "now")
        assertEquals(setOf("A", "B"), merged.favorites.map { it.id }.toSet())
    }

    @Test fun syncJsonMatchesSwiftShape() {
        val json = Json { explicitNulls = false; encodeDefaults = true }
        val text = json.encodeToString(FavoritePlace.serializer(), fav("ABC", "x"))
        assertFalse(text.contains("customTitle"))
        val decoded = Json { ignoreUnknownKeys = true }.decodeFromString(FavoritePlace.serializer(),
            """{"id":"1","title":"t","subtitle":"s","latitude":1,"longitude":2,"emoji":"🏠","colorHex":"#fff"}""")
        assertEquals("🏠", decoded.emoji)
        val id = FavoritePlace.newId()
        assertEquals(id.uppercase(), id)
    }

    @Test fun projectUrlParsing() {
        assertEquals("https://x.supabase.co", SupabaseBackend.projectUrl("x.supabase.co"))
        assertEquals("https://x.supabase.co", SupabaseBackend.projectUrl("https://x.supabase.co/"))
        assertNull(SupabaseBackend.projectUrl("https:"))
        assertNull(SupabaseBackend.projectUrl("YOUR_PROJECT_REF"))
        assertNull(SupabaseBackend.projectUrl(""))
    }

    private fun straightRoute(): Route {
        // ~2 km due east in 21 points, a turn instruction halfway.
        val pts = (0..20).map { LatLng(40.0, -74.0 + it * 0.001) }
        fun step(text: String, start: Int) = RouteStep(text, null, 1000, 120, pts, TravelMode.DRIVE, start)
        return Route("r", TravelMode.DRIVE, pts, 240, 240, 1700, "Main St", listOf(step("Head east", 0), step("Turn left", 10)), emptyList(), emptyList())
    }

    @Test fun navigationProgressesAndFlagsOffRoute() {
        val engine = NavigationEngine(straightRoute())
        val early = engine.update(LatLng(40.0, -74.0 + 0.002), null)
        assertFalse(early.offRoute)
        assertEquals("Turn left", early.nextStep?.instruction)
        assertTrue(early.distanceToNextManeuverMeters in 600.0..760.0)
        val late = engine.update(LatLng(40.0, -74.0 + 0.01985), null, accuracyMeters = 5.0, fixAgeMs = 0L)
        assertTrue(late.arrived)
        val lost = NavigationEngine(straightRoute())
        var p = lost.update(LatLng(40.01, -74.0 + 0.002), null)
        repeat(4) { p = lost.update(LatLng(40.01, -74.0 + 0.002), null) }
        assertTrue(p.offRoute)
    }

    @Test fun geminiReplyParsing() {
        val root = Json.parseToJsonElement("""{"candidates":[{"content":{"parts":[{"text":"hi"},{"functionCall":{"name":"search_places","args":{"query":"ramen"}},"thoughtSignature":"sig123"}]},"finishReason":"STOP"}]}""").jsonObject
        val reply = GeminiClient.parseReply(root)
        assertEquals("hi", reply.text)
        assertEquals("search_places", reply.functionCalls.single().name)
        assertEquals("sig123", reply.functionCalls.single().thoughtSignature)
    }

    @Test fun geoIntentParsing() {
        assertEquals(LatLng(40.7, -74.0), com.kovamaps.android.IncomingIntent.parseLatLng("40.7,-74.0"))
        assertNull(com.kovamaps.android.IncomingIntent.parseLatLng("pizza"))
    }

    @Test fun aSavedTripsStopsSurviveBeingWrittenDown() {
        val stops = listOf(com.kovamaps.android.data.model.LatLng(40.6782, -73.9442), com.kovamaps.android.data.model.LatLng(28.5421, -81.379))
        val text = com.kovamaps.android.data.navigation.SavedTrip.encodeStops(stops)
        org.junit.Assert.assertEquals(stops, com.kovamaps.android.data.navigation.SavedTrip.decodeStops(text))
        org.junit.Assert.assertTrue(com.kovamaps.android.data.navigation.SavedTrip.decodeStops(null).isEmpty())
        org.junit.Assert.assertTrue(com.kovamaps.android.data.navigation.SavedTrip.decodeStops("").isEmpty())
        // Unreadable or impossible entries are dropped, the rest kept.
        org.junit.Assert.assertEquals(listOf(stops[0]), com.kovamaps.android.data.navigation.SavedTrip.decodeStops("40.6782,-73.9442;nonsense;95,10;1,2,3"))
    }
}
