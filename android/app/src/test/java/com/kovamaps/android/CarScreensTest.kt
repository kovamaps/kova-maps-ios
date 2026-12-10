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
        app.graph.privatePlacesBox = testPlacesBox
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

    // MARK: - The car's trip and preview belong to the sign-in they began under

    private val app get() = ApplicationProvider.getApplicationContext<KovaApp>()

    /** The app's sign-in has settled (signed out, in tests), then [owner]'s lists are on screen. */
    private fun listsOf(owner: String?) {
        app.graph.sync.start()
        settle { app.graph.store.loaded.value }
        kotlinx.coroutines.runBlocking { app.graph.store.switchTo(owner) }
    }

    private fun running(): androidx.car.app.ScreenManager {
        car.lifecycleOwner.registry.currentState = androidx.lifecycle.Lifecycle.State.CREATED
        return car.getCarService(androidx.car.app.ScreenManager::class.java)
    }

    private fun trip(): Pair<NavigationScreen, HomeScreen> {
        listsOf("acct-1")
        val pts = (0..10).map { LatLng(40.68, -73.98 + it * 0.001) }
        val route = Route("r", TravelMode.DRIVE, pts, 120, 120, 800, "Atlantic Ave",
            listOf(RouteStep("Head east", "DEPART", 800, 120, pts, TravelMode.DRIVE, 0)), emptyList(), emptyList())
        val screens = running()
        val home = HomeScreen(car, renderer)
        val screen = NavigationScreen(car, renderer, Place.bare("Barclays Center", null, pts.last()), route)
        screens.push(home)
        screens.push(screen)
        org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
        return screen to home
    }

    private fun settle(until: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 5_000
        while (!until() && System.currentTimeMillis() < deadline) {
            org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
            Thread.sleep(10)
        }
    }

    @Test fun anotherAccountEndsTheCarsTrip() {
        val (screen, home) = trip()
        val screens = car.getCarService(androidx.car.app.ScreenManager::class.java)
        kotlinx.coroutines.runBlocking { app.graph.store.switchTo("acct-2") }
        settle { screen.finishedForTesting }
        assertTrue(screen.finishedForTesting)
        assertTrue(screen.endedBySignInForTesting)
        assertTrue(screens.top === home)
        assertTrue(renderer.route.isEmpty())
    }

    @Test fun theSamePersonSigningInAfreshEndsTheCarsTrip() {
        val (screen, _) = trip()
        app.graph.sync.signedInAfreshForTesting()
        settle { screen.finishedForTesting }
        assertTrue(screen.finishedForTesting)
    }

    @Test fun aRoutePreviewClosesWhenTheAccountChanges() {
        listsOf("acct-1")
        val screens = running()
        val home = HomeScreen(car, renderer)
        val preview = PreviewScreen(car, renderer, Place.bare("Barclays Center", null, LatLng(40.6826, -73.9754)))
        screens.push(home)
        screens.push(preview)
        org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
        kotlinx.coroutines.runBlocking { app.graph.store.switchTo(null) }
        settle { screens.top === home }
        assertTrue(screens.top === home)
    }

    @Test fun staleFavoriteRowsCannotOpenAPreview() {
        listsOf("acct-1")
        app.graph.store.toggleFavorite("Secret Spot", "1 Hidden Ln", LatLng(40.71, -74.01))
        val screens = running()
        val home = HomeScreen(car, renderer)
        screens.push(home)
        fun favoriteRow() = (home.onGetTemplate() as ListTemplate).singleList!!.items
            .filterIsInstance<androidx.car.app.model.Row>().first { it.title.toString().contains("Secret Spot") }
        fun click(row: androidx.car.app.model.Row) {
            row.onClickDelegate!!.sendClick(object : androidx.car.app.OnDoneCallback {})
            org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
        }

        val beforeEpochChange = favoriteRow()
        app.graph.sync.signedInAfreshForTesting()
        click(beforeEpochChange)
        assertTrue(screens.top === home)

        val beforeOwnerChange = favoriteRow()
        listsOf("acct-2")
        click(beforeOwnerChange)
        assertTrue(screens.top === home)
    }

    @Test fun homeShowsNoListsWhileTheyAreHidden() {
        listsOf("acct-1")
        kotlinx.coroutines.runBlocking {
            app.graph.store.toggleFavorite("Secret Spot", "1 Hidden Ln", LatLng(40.71, -74.01))
        }
        val home = HomeScreen(car, renderer)
        fun titles() = (home.onGetTemplate() as ListTemplate).singleList!!.items.map { (it as androidx.car.app.model.Row).title.toString() }
        assertTrue(titles().any { it.contains("Secret Spot") })
        app.graph.store.hide()
        assertTrue(titles().none { it.contains("Secret Spot") })
    }
}
