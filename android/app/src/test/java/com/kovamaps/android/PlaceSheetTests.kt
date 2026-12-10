package com.kovamaps.android

import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.ui.place.PlaceSheet
import com.kovamaps.android.ui.place.rememberFavorite
import androidx.compose.runtime.getValue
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
                    place = place, loading = false, favorites = kotlinx.coroutines.flow.MutableStateFlow(emptyList()),
                    // No address, so no picture is loaded here: being asked for one is the point.
                    photoUrl = { photo, _ -> asked += photo.name; null },
                    onClose = {}, onDirections = {}, onToggleFavorite = { false },
                )
            }
        }
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(names.take(10), asked.toList())
    }

    @Test fun anOpenCardsHeartFollowsTheFavoritesList() {
        val place = Place(id = "p", displayName = Place.LocalizedText("Cafe"), formattedAddress = "1 Main St")
        val saved = FavoritePlace(id = "F1", title = "Cafe", subtitle = "1 Main St", latitude = 40.0, longitude = -74.0)
        val favorites = kotlinx.coroutines.flow.MutableStateFlow(listOf(saved))
        var shown: Boolean? = null
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        activity.setContent {
            val favorite by rememberFavorite(place, favorites)
            shown = favorite
        }
        fun heart(): Boolean? { shadowOf(Looper.getMainLooper()).idle(); return shown }
        assertEquals("saved: the filled heart", true, heart())
        // Deleted elsewhere (a pull from another device) while the card is open.
        favorites.value = emptyList()
        assertEquals("the heart follows the list", false, heart())
        favorites.value = listOf(saved)
        assertEquals(true, heart())
    }
}
