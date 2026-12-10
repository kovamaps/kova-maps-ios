package com.kovamaps.android

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.gemini.KovaAssistant
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.navigation.SavedTrip
import com.kovamaps.android.data.net.GoogleProxy
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.routes.RoutesService
import com.kovamaps.android.ui.map.MapViewModel
import com.kovamaps.android.ui.map.Sheet
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * The map's view model with the real app graph and fake Google services: what the assistant and
 * other apps may make it do, and what a trip does when the account changes.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TripOwnershipTests {
    private val app get() = ApplicationProvider.getApplicationContext<KovaApp>()
    private val here = LatLng(40.7700, -73.9700)
    private val museum = LatLng(40.7794, -73.9632)
    @Volatile private var routeCalls = 0
    /** Text searches for the shared name (the map's own nearby suggestions are not counted). */
    @Volatile private var placeCalls = 0
    @Volatile private var pending: kotlinx.coroutines.CompletableDeferred<Unit>? = null

    private val fakeGoogle = object : HttpFetcher {
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = error("GET")
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
            if (url.contains("/places/")) {
                if (url.endsWith("/places/textsearch") && body.contains("Museum")) placeCalls++
                return """{"places":[{"id":"ChIJmuseum1","displayName":{"text":"Museum"},"location":{"latitude":${museum.latitude},"longitude":${museum.longitude}}}]}"""
            }
            routeCalls++
            pending?.await()
            val line = com.kovamaps.android.data.geo.Polyline.encode(listOf(here, museum)).replace("\\", "\\\\")
            return """{"routes":[{"distanceMeters":1200,"duration":"300s","staticDuration":"300s","polyline":{"encodedPolyline":"$line"},
              "legs":[{"distanceMeters":1200,"duration":"300s","steps":[{"distanceMeters":1200,"staticDuration":"300s",
              "polyline":{"encodedPolyline":"$line"},"navigationInstruction":{"maneuver":"DEPART","instructions":"Head north"}}]}]}]}"""
        }
    }

    @Before fun fakes() {
        app.graph.privatePlacesBox = testPlacesBox
        val proxy = GoogleProxy(fakeGoogle, "project.supabase.co", "anon")
        app.graph.routesOverride = RoutesService(Http(app), proxy)
        app.graph.placesOverride = PlacesService(Http(app), proxy, java.io.File(app.cacheDir, "places-test"))
    }

    @After fun restore() {
        app.graph.routesOverride = null
        app.graph.placesOverride = null
    }

    private fun idle(ms: Long = 10_000, until: () -> Boolean) {
        val deadline = System.currentTimeMillis() + ms
        while (!until() && System.currentTimeMillis() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(10)
        }
    }

    private fun fix() = android.location.Location("test").apply { latitude = here.latitude; longitude = here.longitude; time = System.currentTimeMillis() }

    private fun located(): MapViewModel {
        val vm = MapViewModel(app)
        vm.locationForTest(fix())
        idle { app.graph.store.loaded.value }
        assertTrue("the lists settled", app.graph.store.loaded.value)
        return vm
    }

    private val trip get() = app.getSharedPreferences(SavedTrip.PREFS, Context.MODE_PRIVATE)

    private fun drive(vm: MapViewModel) {
        vm.handleExternal(null, museum, navigate = true, requestedBy = "Test")
        idle { vm.externalNavigation.value != null }
        vm.confirmExternalNavigation(vm.externalNavigation.value!!.id)
        idle { vm.navigation.value != null }
        assertNotNull(vm.navigation.value)
    }

    private fun conversation(vm: MapViewModel): Long = (0L..10_000L).first { vm.assistant.isCurrent(it) }

    private fun route(): com.kovamaps.android.data.model.Route {
        val vm = located()
        vm.directions(Place.bare("Museum", null, museum), TravelMode.DRIVE)
        idle { (vm.sheet.value as? Sheet.Directions)?.selected != null }
        return (vm.sheet.value as Sheet.Directions).selected!!
    }

    @Test fun frozenFavoriteToggleShowsSignOutToast() {
        val vm = located()
        val store = app.graph.store
        val place = Place.bare("Museum", "1 A St", museum)
        runBlocking {
            store.switchTo("user-1")
            assertNotNull(store.freeze("user-1"))
            val toast = async(start = CoroutineStart.UNDISPATCHED) { vm.toast.first() }
            assertFalse(vm.toggleFavorite(place))
            assertFalse(vm.isFavorite(place))
            assertEquals("Can't change favorites while signing out", kotlinx.coroutines.withTimeout(1_000) { toast.await() })
        }
    }

    @Test fun aRefusedToggleKeepsTheHeartOnTheStoredState() {
        val vm = located()
        val store = app.graph.store
        val place = Place.bare("Refused Toggle Gallery", "2 B St", museum)
        runBlocking {
            store.switchTo("user-1")
            assertTrue("saved before sign-out", vm.toggleFavorite(place))
            assertNotNull(store.freeze("user-1"))
            assertTrue("refused: the heart stays filled", vm.toggleFavorite(place))
            assertTrue(vm.isFavorite(place))
        }
    }

    // MARK: - Billed lookups wait for the person

    @Test fun aSharedNameIsNotSearchedUntilTheTap() {
        val vm = located()
        vm.handleExternal("Museum", null, navigate = false)
        idle(ms = 500) { false }
        val request = vm.externalNavigation.value
        assertTrue("shown as a lookup", request?.lookupOnly == true)
        assertEquals("nothing searched before the tap", 0, placeCalls)
        vm.showExternalPlace(request!!.id)
        idle { placeCalls > 0 }
        assertEquals(1, placeCalls)
    }

    // MARK: - Ask Kova proposals

    @Test fun anAssistantDriveFromAnEndedConversationDoesNothing() {
        val r = route()
        val vm = located()
        val proposal = KovaAssistant.Action.StartNavigation(Place.bare("Museum", null, museum), TravelMode.DRIVE, r, conversation(vm))
        vm.handleAssistantAction(proposal)
        assertEquals(proposal, vm.assistantProposal.value)
        assertNull("waits for the tap", vm.navigation.value)
        vm.assistant.reset()
        shadowOf(Looper.getMainLooper()).idle()
        vm.confirmAssistantProposal(proposal)
        idle(ms = 300) { false }
        assertNull(vm.navigation.value)
    }

    @Test fun anAssistantDriveStartsOnlyOnTheTap() {
        val r = route()
        val vm = located()
        val proposal = KovaAssistant.Action.StartNavigation(Place.bare("Museum", null, museum), TravelMode.DRIVE, r, conversation(vm))
        vm.handleAssistantAction(proposal)
        idle(ms = 300) { false }
        assertNull(vm.navigation.value)
        vm.confirmAssistantProposal(proposal)
        assertNotNull(vm.navigation.value)
    }

    @Test fun aPlaceTheAssistantOpensIsNotARecentSearch() {
        val vm = located()
        val before = app.graph.store.recents.value
        vm.handleAssistantAction(KovaAssistant.Action.ShowPlace(Place.bare("Museum", "1000 5th Ave", museum), conversation(vm)))
        idle(ms = 500) { false }
        assertTrue(vm.sheet.value is Sheet.PlaceDetail)
        assertEquals(before, app.graph.store.recents.value)
    }

    // MARK: - Trips belong to the account they began under

    @Test fun signingOutWhileTheRouteIsOnItsWayStartsNothing() {
        val vm = located()
        pending = kotlinx.coroutines.CompletableDeferred()
        vm.handleExternal(null, museum, navigate = true, requestedBy = "Test")
        idle { vm.externalNavigation.value != null }
        vm.confirmExternalNavigation(vm.externalNavigation.value!!.id)
        idle { routeCalls == 1 }
        // Someone else's lists come on screen while the route is still out.
        runBlocking { app.graph.store.switchTo("acct-2") }
        idle { app.graph.store.owner.value == "acct-2" && app.graph.store.loaded.value }
        pending!!.complete(Unit)
        idle(ms = 1_000) { false }
        assertNull(vm.navigation.value)
        assertFalse(vm.sheet.value is Sheet.Directions)
        assertTrue(trip.all.isEmpty())
    }

    @Test fun aKeystoreFailureWarnsThatTheCurrentTripCannotResume() {
        app.graph.privatePlacesBox = object : com.kovamaps.android.data.secure.SecretBox by testPlacesBox {
            override fun seal(plain: ByteArray, label: String): ByteArray {
                if (label == "kova/active_trip") throw java.security.KeyStoreException("unavailable")
                return testPlacesBox.seal(plain, label)
            }
        }
        val vm = located()
        drive(vm)

        assertTrue(vm.tripStorageWarning.value.orEmpty().contains("won't resume"))
        assertTrue(trip.all.isEmpty())
        assertNotNull(vm.navigation.value)
    }

    @Test fun anUnreadableSavedTripSurfacesAStartupWarning() {
        trip.edit().putString("sealed_trip", "aesgcm:v1:invalid").commit()
        val vm = located()

        assertTrue(vm.tripStorageWarning.value.orEmpty().contains("couldn't be opened"))
        assertNull(vm.navigation.value)
        assertTrue("the unreadable record is gone", trip.all.isEmpty())
    }

    @Test fun anAccountChangeEndsTheDriveAndItsSavedTrip() {
        val vm = located()
        drive(vm)
        assertEquals(SavedTrip.ownerKey(null), app.graph.savedTrip.snapshot(System.currentTimeMillis())?.owner)
        assertTrue(trip.all.keys == setOf("sealed_trip"))
        runBlocking { app.graph.store.switchTo("acct-2") }
        idle { vm.navigation.value == null }
        assertNull(vm.navigation.value)
        assertTrue("the saved trip is gone", trip.all.isEmpty())
        assertEquals(Sheet.Search, vm.sheet.value)
    }

    @Test fun theSamePersonSigningInAfreshEndsTheDrive() {
        val vm = located()
        drive(vm)
        app.graph.sync.signedInAfreshForTesting()
        idle { vm.navigation.value == null }
        assertNull(vm.navigation.value)
        assertTrue(trip.all.isEmpty())
    }

    @Test fun anEpochChangeEndsTheDriveWhileListsAreStillHidden() {
        val vm = located()
        drive(vm)
        app.graph.store.hide()
        app.graph.sync.signedInAfreshForTesting()
        idle { vm.navigation.value == null }
        assertFalse(app.graph.store.loaded.value)
        assertNull(vm.navigation.value)
        assertTrue(trip.all.isEmpty())
    }

    @Test fun aFreshSignInWhileASavedTripIsResumingStartsNothing() {
        savedTrip(SavedTrip.ownerKey(null))
        pending = kotlinx.coroutines.CompletableDeferred()
        val vm = located()
        vm.locationForTest(fix())
        idle { routeCalls == 1 }
        app.graph.sync.signedInAfreshForTesting()
        shadowOf(Looper.getMainLooper()).idle()
        pending!!.complete(Unit)
        idle(ms = 1_000) { false }
        assertNull(vm.navigation.value)
    }

    private fun savedTrip(owner: String?) {
        trip.edit().putString("name", "Museum").putFloat("lat", museum.latitude.toFloat()).putFloat("lng", museum.longitude.toFloat())
            .putString("mode", "DRIVE").putLong("at", System.currentTimeMillis())
            .apply { if (owner != null) putString(SavedTrip.OWNER, owner) }.commit()
    }

    @Test fun anotherAccountsSavedTripIsNotResumed() {
        savedTrip(SavedTrip.ownerKey("someone-else"))
        val vm = located()
        idle(ms = 1_000) { false }
        assertNull(vm.navigation.value)
        assertEquals(0, routeCalls)
        assertTrue(trip.all.isEmpty())
    }

    @Test fun aSavedTripWithoutAnOwnerIsNotResumed() {
        savedTrip(null)
        val vm = located()
        idle(ms = 1_000) { false }
        assertNull(vm.navigation.value)
        assertEquals(0, routeCalls)
    }

    @Test fun theSameAccountsSavedTripIsResumed() {
        savedTrip(SavedTrip.ownerKey(null))
        val vm = located()
        vm.locationForTest(fix())
        idle { vm.navigation.value != null }
        assertNotNull(vm.navigation.value)
    }

    // MARK: - The launch intent is handled once

    @Test fun aRecreatedActivityDoesNotReplayItsIntent() {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse("geo:0,0?q=Museum"))
        // First creation (no saved state): the intent is handled.
        val first = Robolectric.buildActivity(MainActivity::class.java, intent).create().get()
        val vm = androidx.lifecycle.ViewModelProvider(first)[MapViewModel::class.java]
        idle { vm.externalNavigation.value != null }
        assertNotNull("handled on first creation", vm.externalNavigation.value)
        // Recreated (rotation, process restore): onCreate gets saved state and the same intent.
        // (Robolectric's recreate() would also draw the Google map, which needs Play services.)
        val restored = Robolectric.buildActivity(MainActivity::class.java, Intent(Intent.ACTION_VIEW, Uri.parse("geo:0,0?q=Museum")))
            .create(android.os.Bundle().apply { putString("restored", "yes") }).get()
        val again = androidx.lifecycle.ViewModelProvider(restored)[MapViewModel::class.java]
        idle(ms = 500) { false }
        assertNull("not replayed by the recreation", again.externalNavigation.value)
        assertEquals(0, placeCalls)
    }

    @Test fun anIntentReopenedFromRecentsIsNotReplayed() {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse("geo:0,0?q=Museum")).addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)
        val activity = Robolectric.buildActivity(MainActivity::class.java, intent).create().get()
        val vm = androidx.lifecycle.ViewModelProvider(activity)[MapViewModel::class.java]
        idle(ms = 500) { false }
        assertNull(vm.externalNavigation.value)
    }
}
