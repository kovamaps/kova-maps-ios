package com.kovamaps.android

import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.net.GoogleProxy
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.routes.RoutesService
import com.kovamaps.android.ui.map.Sheet
import org.junit.After
import org.junit.Before
import com.kovamaps.android.ui.map.MapViewModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** `google.navigation:` from another app shows the destination and waits; it never starts a drive by itself. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ExternalNavigationTests {
    private val app get() = ApplicationProvider.getApplicationContext<KovaApp>()
    private val here = LatLng(40.7700, -73.9700)
    private val museum = LatLng(40.7794, -73.9632)
    private var routeCalls = 0
    /** Held until [answer] is called, like a slow network. */
    private var pending: kotlinx.coroutines.CompletableDeferred<Unit>? = null

    private val fakeRoutes = object : HttpFetcher {
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = error("GET")
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String {
            routeCalls++
            pending?.await()
            val line = com.kovamaps.android.data.geo.Polyline.encode(listOf(here, museum)).replace("\\", "\\\\")
            return """{"routes":[{"distanceMeters":1200,"duration":"300s","staticDuration":"300s","polyline":{"encodedPolyline":"$line"},
              "legs":[{"distanceMeters":1200,"duration":"300s","steps":[{"distanceMeters":1200,"staticDuration":"300s",
              "polyline":{"encodedPolyline":"$line"},"navigationInstruction":{"maneuver":"DEPART","instructions":"Head north"}}]}]}]}"""
        }
    }

    @Before fun fakeTheRoutes() {
        app.graph.privatePlacesBox = testPlacesBox
        app.graph.routesOverride = RoutesService(Http(app), GoogleProxy(fakeRoutes, "project.supabase.co", "anon"))
    }

    @After fun restore() {
        app.graph.routesOverride = null
    }

    private fun located(): MapViewModel = MapViewModel(app).also {
        it.locationForTest(android.location.Location("test").apply { latitude = here.latitude; longitude = here.longitude; time = System.currentTimeMillis() })
    }

    private fun request(vm: MapViewModel, requestedBy: String = "Assistant"): MapViewModel.ExternalNavigation {
        vm.handleExternal(null, museum, navigate = true, requestedBy = requestedBy)
        idle(vm) { vm.externalNavigation.value != null }
        return vm.externalNavigation.value!!
    }

    private fun idle(@Suppress("UNUSED_PARAMETER") vm: MapViewModel, ms: Long = 10_000, until: () -> Boolean) {
        val deadline = System.currentTimeMillis() + ms
        while (!until() && System.currentTimeMillis() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(10)
        }
    }

    @Test fun anotherAppsNavigationRequestWaitsForConfirmation() {
        val vm = MapViewModel(ApplicationProvider.getApplicationContext())
        vm.handleExternal(null, museum, navigate = true, requestedBy = "Assistant")
        idle(vm) { vm.externalNavigation.value != null }
        val pending = vm.externalNavigation.value
        assertNotNull("the request is held for the person", pending)
        assertEquals(museum, pending!!.coordinate)
        assertEquals("Assistant", pending.requestedBy)
        assertNull("no drive has started", vm.navigation.value)

        vm.declineExternalNavigation()
        assertNull(vm.externalNavigation.value)
        assertNull(vm.navigation.value)
    }

    @Test fun aNamedDestinationWaitsWithoutLookingItUp() {
        val vm = located()
        vm.handleExternal("Museum near me", null, navigate = true)
        val request = vm.externalNavigation.value!!
        assertEquals("Museum near me", request.name)
        assertNull(request.coordinate)
        vm.declineExternalNavigation(request.id)
        assertEquals(0, routeCalls)
    }

    @Test fun anotherAppsPreviewWaitsAndDoesNotStartADrive() {
        val vm = located()
        vm.handleExternal("Museum", museum, navigate = false, previewDirections = true)
        val request = vm.externalNavigation.value!!
        assertEquals(0, routeCalls)
        vm.confirmExternalNavigation(request.id)
        idle(vm) { (vm.sheet.value as? Sheet.Directions)?.loading == false }
        assertEquals(1, routeCalls)
        assertNull(vm.navigation.value)
    }

    @Test fun choosingAnotherRouteForTheSameDestinationCancelsAutoStart() {
        val vm = located()
        pending = kotlinx.coroutines.CompletableDeferred()
        val r = request(vm)
        vm.confirmExternalNavigation(r.id)
        idle(vm) { routeCalls == 1 }
        val place = (vm.sheet.value as Sheet.Directions).destination
        vm.directions(place, com.kovamaps.android.data.model.TravelMode.DRIVE)
        pending!!.complete(Unit)
        idle(vm) { (vm.sheet.value as? Sheet.Directions)?.loading == false }
        assertEquals(2, routeCalls)
        assertNull(vm.navigation.value)
    }

    @Test fun showingAPlaceIsNotHeldBack() {
        val vm = MapViewModel(ApplicationProvider.getApplicationContext())
        vm.handleExternal(null, LatLng(40.7, -74.0), navigate = false)
        idle(vm, ms = 500) { false }
        assertNull(vm.externalNavigation.value)
        assertNull(vm.navigation.value)
    }

    @Test fun confirmingStartsTheDriveOnTheRouteForThatRequest() {
        val vm = located()
        val r = request(vm)
        vm.confirmExternalNavigation(r.id)
        idle(vm) { vm.navigation.value != null }
        val nav = vm.navigation.value
        assertNotNull("Start begins the drive", nav)
        assertEquals(museum, nav!!.destination.coordinate)
        assertEquals(1, routeCalls)
    }

    @Test fun closingTheDirectionsBeforeTheRouteArrivesCallsTheDriveOff() {
        val vm = located()
        pending = kotlinx.coroutines.CompletableDeferred()
        val r = request(vm)
        vm.confirmExternalNavigation(r.id)
        idle(vm) { vm.sheet.value is Sheet.Directions }
        vm.closeDirections()
        pending!!.complete(Unit)
        idle(vm, ms = 1_000) { false }
        assertNull("the person moved on; nothing starts", vm.navigation.value)
    }

    @Test fun directionsSomewhereElseAreNotMistakenForTheRequest() {
        val vm = located()
        pending = kotlinx.coroutines.CompletableDeferred()
        val r = request(vm)
        vm.confirmExternalNavigation(r.id)
        idle(vm) { vm.sheet.value is Sheet.Directions }
        // The person asks for directions to another place before the first route comes back.
        vm.directions(Place.bare("Elsewhere", null, LatLng(40.75, -73.99)), com.kovamaps.android.data.model.TravelMode.DRIVE)
        pending!!.complete(Unit)
        idle(vm, ms = 1_000) { false }
        assertNull(vm.navigation.value)
    }

    @Test fun aStaleOrRepeatedTapDoesNothing() {
        val vm = located()
        val first = request(vm, "Old app")
        val second = request(vm, "New app")
        vm.confirmExternalNavigation(first.id)
        assertEquals("the older request's tap is ignored", second, vm.externalNavigation.value)
        vm.declineExternalNavigation(id = second.id)
        vm.confirmExternalNavigation(second.id)
        idle(vm, ms = 500) { false }
        assertNull(vm.navigation.value)
        assertEquals(0, routeCalls)
    }
}
