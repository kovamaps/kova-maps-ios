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
}
