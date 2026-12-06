package com.kovamaps.android

import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.model.LatLng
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
    private fun idle(@Suppress("UNUSED_PARAMETER") vm: MapViewModel, ms: Long = 10_000, until: () -> Boolean) {
        val deadline = System.currentTimeMillis() + ms
        while (!until() && System.currentTimeMillis() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(10)
        }
    }

    @Test fun anotherAppsNavigationRequestWaitsForConfirmation() {
        val vm = MapViewModel(ApplicationProvider.getApplicationContext())
        val museum = LatLng(40.7794, -73.9632)
        vm.handleExternal(null, museum, navigate = true, requestedBy = "Assistant")
        idle(vm) { vm.externalNavigation.value != null }
        val pending = vm.externalNavigation.value
        assertNotNull("the request is held for the person", pending)
        assertEquals(museum, pending!!.place.coordinate)
        assertEquals("Assistant", pending.requestedBy)
        assertNull("no drive has started", vm.navigation.value)

        vm.declineExternalNavigation()
        assertNull(vm.externalNavigation.value)
        assertNull(vm.navigation.value)
    }

    @Test fun showingAPlaceIsNotHeldBack() {
        val vm = MapViewModel(ApplicationProvider.getApplicationContext())
        vm.handleExternal(null, LatLng(40.7, -74.0), navigate = false)
        idle(vm, ms = 500) { false }
        assertNull(vm.externalNavigation.value)
        assertNull(vm.navigation.value)
    }
}
