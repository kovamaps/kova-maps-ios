package com.kovamaps.android

import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.ui.place.PlaceSheet
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** The place card, composed for real in a sheet too short to show more than its header. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class PlaceSheetTests {
    @Test fun everyCardPhotoIsAskedForAsTheCardOpensEvenWhenTheHeaderFillsTheSheet() {
        val names = List(14) { "places/p/photos/$it" }
        val place = Place(id = "p", displayName = Place.LocalizedText("A place with a long name"), photos = names.map { Place.Photo(it) })
        val asked = LinkedHashSet<String>()
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        activity.setContent {
            // Far shorter than the header: a lazy list composes the first item and nothing after it.
            Box(Modifier.width(320.dp).height(40.dp)) {
                PlaceSheet(
                    place = place, loading = false, isFavorite = false,
                    // No address, so no picture is loaded here: being asked for one is the point.
                    photoUrl = { photo, _ -> asked += photo.name; null },
                    onClose = {}, onDirections = {}, onToggleFavorite = { false },
                )
            }
        }
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(names.take(10), asked.toList())
    }
}
