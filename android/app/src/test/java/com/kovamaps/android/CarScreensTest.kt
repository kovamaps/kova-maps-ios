package com.kovamaps.android

import androidx.car.app.model.ListTemplate
import androidx.car.app.model.SearchTemplate
import androidx.car.app.navigation.model.NavigationTemplate
import androidx.car.app.navigation.model.RoutePreviewNavigationTemplate
import androidx.car.app.testing.TestCarContext
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.car.CarMapRenderer
import com.kovamaps.android.car.HomeScreen
import com.kovamaps.android.car.NavigationScreen
import com.kovamaps.android.car.PreviewScreen
import com.kovamaps.android.car.SearchScreen
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.RouteStep
import com.kovamaps.android.data.model.TravelMode
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Builds every car screen's template in a simulated car host; template rule violations throw. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class CarScreensTest {
    private lateinit var car: TestCarContext
    private lateinit var renderer: CarMapRenderer

    @Before fun setUp() {
        car = TestCarContext.createCarContext(ApplicationProvider.getApplicationContext())
        renderer = CarMapRenderer(car)
    }

    @Test fun homeIsAList() {
        assertTrue(HomeScreen(car, renderer).onGetTemplate() is ListTemplate)
    }

    @Test fun searchIsASearchTemplate() {
        assertTrue(SearchScreen(car, renderer).onGetTemplate() is SearchTemplate)
    }

    @Test fun previewStartsLoading() {
        val t = PreviewScreen(car, renderer, Place.bare("Barclays Center", null, LatLng(40.6826, -73.9754))).onGetTemplate()
        assertTrue(t is RoutePreviewNavigationTemplate || t is androidx.car.app.model.MessageTemplate)
    }

    @Test fun navigationTemplateBuilds() {
        val pts = (0..10).map { LatLng(40.68, -73.98 + it * 0.001) }
        val steps = listOf(
            RouteStep("Head east", "DEPART", 400, 60, pts, TravelMode.DRIVE, 0),
            RouteStep("Turn left onto Flatbush Ave", "TURN_LEFT", 400, 60, pts, TravelMode.DRIVE, 5),
        )
        val route = Route("r", TravelMode.DRIVE, pts, 120, 120, 800, "Atlantic Ave", steps, emptyList(), emptyList())
        val screen = NavigationScreen(car, renderer, Place.bare("Barclays Center", null, pts.last()), route)
        assertTrue(screen.onGetTemplate() is NavigationTemplate)
    }

    private fun fix(at: LatLng) = android.location.Location("test").apply {
        latitude = at.latitude; longitude = at.longitude; accuracy = 5f; speed = 8f; bearing = 90f
        time = System.currentTimeMillis(); elapsedRealtimeNanos = android.os.SystemClock.elapsedRealtimeNanos()
    }

    @Test fun arrivedStaysUpForTenSecondsThenTheTripClosesItselfOnce() {
        val pts = (0..10).map { LatLng(40.68, -73.98 + it * 0.001) }
        val steps = listOf(
            RouteStep("Head east", "DEPART", 400, 60, pts, TravelMode.DRIVE, 0),
            RouteStep("Turn left onto Flatbush Ave", "TURN_LEFT", 400, 60, pts, TravelMode.DRIVE, 5),
        )
        val route = Route("r", TravelMode.DRIVE, pts, 120, 120, 800, "Atlantic Ave", steps, emptyList(), emptyList())
        val screens = car.getCarService(androidx.car.app.ScreenManager::class.java)
        // A running car session: screens are created when pushed, so popping one can destroy it.
        // Left INITIALIZED, the pop at the end throws on the main thread and the exception leaks
        // into whichever coroutine test runs next.
        car.lifecycleOwner.registry.currentState = androidx.lifecycle.Lifecycle.State.CREATED
        val home = HomeScreen(car, renderer)
        val screen = NavigationScreen(car, renderer, Place.bare("Barclays Center", null, pts.last()), route)
        screens.push(home)
        screens.push(screen)
        val looper = org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper())
        looper.idle()
        // Well off the line: a reroute is asked for (and fails here, so it sits in its ten-second wait).
        screen.locationForTesting(fix(LatLng(40.69, -73.975)))
        looper.idle()
        // Then the destination.
        screen.locationForTesting(fix(pts.last()))
        looper.idle()
        assertTrue(screen.onGetTemplate() is NavigationTemplate) // the "Arrived" card
        assertTrue(!screen.finishedForTesting)
        assertTrue(screens.top === screen)
        looper.idleFor(java.time.Duration.ofSeconds(9))
        assertTrue(!screen.finishedForTesting) // still up nine seconds on, whatever the reroute's wait did
        assertTrue(screens.top === screen)
        looper.idleFor(java.time.Duration.ofSeconds(2))
        assertTrue(screen.finishedForTesting)
        assertTrue(screens.top === home) // popped to the root
        assertTrue(renderer.route.isEmpty())
        // Nothing left over closes it a second time, or moves the trip: later fixes and the reroute's wait are ignored.
        screen.locationForTesting(fix(pts[3]))
        looper.idleFor(java.time.Duration.ofSeconds(30))
        assertTrue(screens.top === home)
        assertTrue(renderer.route.isEmpty())
    }
}
