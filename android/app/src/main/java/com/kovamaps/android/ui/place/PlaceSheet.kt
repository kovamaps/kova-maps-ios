package com.kovamaps.android.ui.place

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Call
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Directions
import androidx.compose.material.icons.filled.Favorite
import androidx.compose.material.icons.filled.FavoriteBorder
import androidx.compose.material.icons.filled.Language
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.Button
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.kovamaps.android.ui.common.PlacePhoto
import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.ui.common.MetaLine
import com.kovamaps.android.ui.common.RatingRow
import com.kovamaps.android.ui.theme.KovaYellow

/** How many of a place's photos its card shows, all loaded as it opens. */
const val CARD_PHOTO_COUNT = 10

/** The photos a place card shows, each once: a repeated name would be asked for (and keyed) twice. */
fun cardPhotos(place: Place): List<Place.Photo> = place.photos.orEmpty().distinctBy { it.name }.take(CARD_PHOTO_COUNT)

/** Whether [place] is among [favorites]: the same title and address, as the store saves it. */
fun isFavoritePlace(place: Place, favorites: List<FavoritePlace>): Boolean {
    val subtitle = place.formattedAddress ?: place.shortFormattedAddress ?: ""
    return favorites.any { it.title == place.name && it.subtitle == subtitle }
}

/**
 * Whether [place] shows as saved: what a tap on the heart answered, until [favorites] itself
 * changes, and then the list. Observed, not read once, so the heart follows a deletion pulled
 * from another device while the card is open.
 */
@Composable
fun rememberFavorite(place: Place, favorites: kotlinx.coroutines.flow.StateFlow<List<FavoritePlace>>): androidx.compose.runtime.MutableState<Boolean> {
    val saved by favorites.collectAsState()
    val listed = isFavoritePlace(place, saved)
    return remember(place.id, listed) { mutableStateOf(listed) }
}

/**
 * The place card. Its heart follows [favorites] while it is open: a place removed on another
 * device (or anywhere else) shows as no longer saved as soon as the list changes.
 */
@Composable
fun PlaceSheet(
    place: Place,
    loading: Boolean,
    favorites: kotlinx.coroutines.flow.StateFlow<List<FavoritePlace>>,
    photoUrl: (Place.Photo, Int) -> String?,
    onClose: () -> Unit,
    onDirections: (TravelMode?) -> Unit,
    onToggleFavorite: () -> Boolean,
) {
    val context = LocalContext.current
    var favorite by rememberFavorite(place, favorites)
    LazyColumn(Modifier.fillMaxWidth(), contentPadding = PaddingValues(bottom = 32.dp)) {
        item {
            Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp), verticalAlignment = Alignment.Top) {
                Column(Modifier.weight(1f)) {
                    Text(place.name, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    RatingRow(place)
                    MetaLine(place)
                }
                IconButton(onClick = onClose) {
                    Box(Modifier.size(30.dp).background(MaterialTheme.colorScheme.surfaceVariant, CircleShape), contentAlignment = Alignment.Center) {
                        Icon(Icons.Default.Close, "Close", modifier = Modifier.size(18.dp))
                    }
                }
            }
            if (loading) LinearProgressIndicator(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp))
            Spacer(Modifier.height(12.dp))
            Row(Modifier.padding(horizontal = 20.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(onClick = { onDirections(null) }, modifier = Modifier.weight(1f), shape = RoundedCornerShape(14.dp), contentPadding = PaddingValues(horizontal = 8.dp, vertical = 10.dp)) {
                    Icon(Icons.Default.Directions, null, modifier = Modifier.size(20.dp)); Spacer(Modifier.width(6.dp)); Text("Directions", maxLines = 1, softWrap = false)
                }
                FilledTonalButton(onClick = { favorite = onToggleFavorite() }, shape = RoundedCornerShape(14.dp), contentPadding = PaddingValues(horizontal = 14.dp, vertical = 10.dp)) {
                    Icon(if (favorite) Icons.Default.Favorite else Icons.Default.FavoriteBorder, if (favorite) "Remove favorite" else "Save")
                }
                place.internationalPhoneNumber?.let { phone ->
                    FilledTonalButton(onClick = { context.startActivity(Intent(Intent.ACTION_DIAL, Uri.parse("tel:$phone"))) }, shape = RoundedCornerShape(14.dp)) {
                        Icon(Icons.Default.Call, "Call")
                    }
                }
                FilledTonalButton(onClick = {
                    val c = place.coordinate
                    val text = listOfNotNull(place.name, place.formattedAddress, c?.let { "https://maps.google.com/?q=${it.latitude},${it.longitude}" }).joinToString("\n")
                    context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text), "Share place"))
                }, shape = RoundedCornerShape(14.dp)) { Icon(Icons.Default.Share, "Share") }
            }
            Spacer(Modifier.height(16.dp))
            // Part of the card's first item, not an item of its own: a lazy list only composes
            // what fits, and with large type the header alone fills the collapsed sheet, so a
            // separate photo item would not ask for anything until the card was dragged up.
            val photos = cardPhotos(place)
            if (photos.isNotEmpty()) {
                // Not a lazy row either: all ten are asked for as the card opens, so every photo
                // is there without swiping to it. Each is a billed request; the per-device photo
                // budget (GooglePhotoGate, on the shared HTTP client) still caps them.
                Row(
                    Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 20.dp),
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    photos.forEach { photo ->
                        key(photo.name) {
                            val url = photoUrl(photo, 660)
                            Box(Modifier.size(220.dp, 160.dp).clip(RoundedCornerShape(14.dp)).background(MaterialTheme.colorScheme.surfaceVariant)) {
                                if (url != null) PlacePhoto(url, modifier = Modifier.size(220.dp, 160.dp))
                            }
                        }
                    }
                }
                Spacer(Modifier.height(16.dp))
            }
        }
        place.editorialSummary?.text?.let { summary ->
            item {
                Text(summary, style = MaterialTheme.typography.bodyLarge, modifier = Modifier.padding(horizontal = 20.dp))
                Spacer(Modifier.height(16.dp))
            }
        }
        item {
            HorizontalDivider(Modifier.padding(horizontal = 20.dp))
            place.currentOpeningHours?.let { hours ->
                val status = hours.statusLine()
                InfoRow("Hours", status?.first ?: "", hours.weekdayDescriptions?.joinToString("\n"))
            }
            place.formattedAddress?.let { InfoRow("Address", it) }
            place.internationalPhoneNumber?.let { InfoRow("Phone", it) { context.startActivity(Intent(Intent.ACTION_DIAL, Uri.parse("tel:$it"))) } }
            place.websiteUri?.let { InfoRow("Website", it.removePrefix("https://").removePrefix("http://").trimEnd('/'), icon = Icons.Default.Language) { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(it))) } }
        }
        val goodToKnow = place.goodToKnow
        if (goodToKnow.isNotEmpty()) {
            item {
                Spacer(Modifier.height(8.dp))
                Text("Good to know", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(horizontal = 20.dp))
                Text(goodToKnow.joinToString(" · "), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(horizontal = 20.dp, vertical = 6.dp))
            }
        }
        val reviews = place.reviews.orEmpty()
        if (reviews.isNotEmpty()) {
            item {
                Spacer(Modifier.height(12.dp))
                Text("Reviews", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(horizontal = 20.dp))
            }
            items(reviews.take(5), key = { it.name }) { review ->
                Column(Modifier.padding(horizontal = 20.dp, vertical = 10.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        review.authorAttribution?.photoUri?.let { PlacePhoto(it, modifier = Modifier.size(28.dp).clip(CircleShape)); Spacer(Modifier.width(8.dp)) }
                        Text(review.authorAttribution?.displayName ?: "Google user", style = MaterialTheme.typography.labelLarge, modifier = Modifier.weight(1f))
                        review.rating?.let { r -> repeat(r.toInt().coerceIn(0, 5)) { Icon(Icons.Default.Star, null, tint = KovaYellow, modifier = Modifier.size(14.dp)) } }
                    }
                    review.relativePublishTimeDescription?.let { Text(it, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant) }
                    review.text?.text?.let { Text(it, style = MaterialTheme.typography.bodyMedium, maxLines = 6, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(top = 4.dp)) }
                }
            }
        }
        if (place.googleMapsUri != null || place.userRatingCount != null) {
            item {
                Text("Place data and photos from Google", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(horizontal = 20.dp, vertical = 12.dp))
            }
        }
    }
}

@Composable
private fun InfoRow(label: String, value: String, detail: String? = null, icon: ImageVector? = null, onClick: (() -> Unit)? = null) {
    var expanded by remember { mutableStateOf(false) }
    Column(
        Modifier.fillMaxWidth()
            .then(if (onClick != null) Modifier.clickable { onClick() } else if (detail != null) Modifier.clickable { expanded = !expanded } else Modifier)
            .padding(horizontal = 20.dp, vertical = 12.dp),
    ) {
        Text(label, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Row(verticalAlignment = Alignment.CenterVertically) {
            icon?.let { Icon(it, null, modifier = Modifier.size(16.dp), tint = MaterialTheme.colorScheme.primary); Spacer(Modifier.width(6.dp)) }
            Text(value, style = MaterialTheme.typography.bodyLarge, color = if (onClick != null) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface)
        }
        if (expanded && detail != null) Text(detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(top = 6.dp))
    }
    HorizontalDivider(Modifier.padding(horizontal = 20.dp))
}
