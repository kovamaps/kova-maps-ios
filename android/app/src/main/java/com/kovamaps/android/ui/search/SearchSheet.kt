package com.kovamaps.android.ui.search

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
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
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Favorite
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Place
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import coil.compose.AsyncImage
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import androidx.compose.runtime.getValue
import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.ui.common.Chip
import com.kovamaps.android.ui.common.Format
import com.kovamaps.android.ui.common.MetaLine
import com.kovamaps.android.ui.common.RatingRow
import com.kovamaps.android.ui.map.MapViewModel

@Composable
fun SearchSheet(
    viewModel: MapViewModel,
    photoUrl: (Place, Place.Photo, Int) -> String?,
    onVoiceSearch: () -> Unit,
    onAccount: () -> Unit,
    onAskKova: () -> Unit,
    onEditFavorite: (FavoritePlace) -> Unit,
) {
    val query by viewModel.query.collectAsStateWithLifecycle()
    val suggestions by viewModel.suggestions.collectAsStateWithLifecycle()
    val results by viewModel.results.collectAsStateWithLifecycle()
    val searching by viewModel.searching.collectAsStateWithLifecycle()
    val error by viewModel.searchError.collectAsStateWithLifecycle()
    val category by viewModel.activeCategory.collectAsStateWithLifecycle()
    val favorites by viewModel.store.favorites.collectAsStateWithLifecycle()
    val recents by viewModel.store.recents.collectAsStateWithLifecycle()
    val discover by viewModel.discover.collectAsStateWithLifecycle()
    val weather by viewModel.weather.collectAsStateWithLifecycle()
    val account by viewModel.sync.account.collectAsStateWithLifecycle()
    // Distances only need ~100 m precision; a coarse location stops every GPS fix redrawing the sheet.
    val here by androidx.compose.runtime.remember(viewModel) {
        viewModel.location.map { l -> l?.let { android.location.Location("").apply { latitude = Math.round(it.latitude * 1000) / 1000.0; longitude = Math.round(it.longitude * 1000) / 1000.0 } } }
            .distinctUntilChanged { a, b -> a?.latitude == b?.latitude && a?.longitude == b?.longitude }
    }.collectAsStateWithLifecycle(null)

    Column(Modifier.fillMaxWidth()) {
        Row(Modifier.padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            TextField(
                value = query,
                onValueChange = viewModel::setQuery,
                modifier = Modifier.weight(1f),
                placeholder = { Text("Search Kova Maps") },
                leadingIcon = { Icon(Icons.Default.Search, null) },
                trailingIcon = {
                    if (query.isNotEmpty() || results.isNotEmpty()) {
                        IconButton(onClick = viewModel::clearSearch) { Icon(Icons.Default.Close, "Clear") }
                    } else {
                        IconButton(onClick = onVoiceSearch) { Icon(Icons.Default.Mic, "Voice search") }
                    }
                },
                singleLine = true,
                shape = RoundedCornerShape(14.dp),
                colors = TextFieldDefaults.colors(
                    focusedIndicatorColor = Color.Transparent,
                    unfocusedIndicatorColor = Color.Transparent,
                    focusedContainerColor = MaterialTheme.colorScheme.surfaceVariant,
                    unfocusedContainerColor = MaterialTheme.colorScheme.surfaceVariant,
                ),
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                keyboardActions = KeyboardActions(onSearch = { viewModel.submitSearch() }),
            )
            Spacer(Modifier.width(10.dp))
            Surface(onClick = onAccount, shape = CircleShape, color = MaterialTheme.colorScheme.surfaceVariant, modifier = Modifier.size(44.dp)) {
                Box(contentAlignment = Alignment.Center) {
                    if (account != null) {
                        Text((account?.displayName ?: account?.email ?: "?").take(1).uppercase(), fontWeight = FontWeight.SemiBold)
                    } else {
                        Icon(Icons.Default.Person, "Account")
                    }
                }
            }
        }
        Spacer(Modifier.height(10.dp))

        when {
            suggestions.isNotEmpty() && query.isNotBlank() -> SuggestionList(suggestions) { viewModel.open(it) }
            searching -> Box(Modifier.fillMaxWidth().padding(32.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
            results.isNotEmpty() || error != null -> ResultList(results, error, category, photoUrl, here?.let { com.kovamaps.android.data.model.LatLng(it.latitude, it.longitude) }) { viewModel.open(it) }
            else -> HomeContent(viewModel, favorites, recents, discover, weather, photoUrl, onAskKova, onEditFavorite)
        }
    }
}

@Composable
private fun SuggestionList(suggestions: List<PlacesService.Suggestion>, onPick: (PlacesService.Suggestion) -> Unit) {
    LazyColumn(Modifier.fillMaxWidth(), contentPadding = PaddingValues(bottom = 24.dp)) {
        items(suggestions, key = { it.placeId }) { s ->
            Row(
                Modifier.fillMaxWidth().clickable { onPick(s) }.padding(horizontal = 20.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(Icons.Default.Place, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.width(14.dp))
                Column(Modifier.weight(1f)) {
                    Text(s.primaryText, style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    s.secondaryText?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis) }
                }
                s.distanceMeters?.let { Text(Format.distance(it.toDouble()), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant) }
            }
        }
    }
}

@Composable
private fun ResultList(
    results: List<Place>,
    error: String?,
    category: PlacesService.Category?,
    photoUrl: (Place, Place.Photo, Int) -> String?,
    here: com.kovamaps.android.data.model.LatLng?,
    onPick: (Place) -> Unit,
) {
    LazyColumn(Modifier.fillMaxWidth(), contentPadding = PaddingValues(bottom = 24.dp)) {
        category?.let {
            item { Text("${it.emoji} ${it.title} nearby", style = MaterialTheme.typography.titleMedium, modifier = Modifier.padding(horizontal = 20.dp, vertical = 6.dp)) }
        }
        error?.let { item { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(20.dp)) } }
        items(results, key = { it.id }) { place -> PlaceRow(place, photoUrl, here) { onPick(place) } }
    }
}

@Composable
fun PlaceRow(place: Place, photoUrl: (Place, Place.Photo, Int) -> String?, here: com.kovamaps.android.data.model.LatLng?, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clickable(onClick = onClick).padding(horizontal = 20.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        val photo = place.photos?.firstOrNull()?.let { photoUrl(place, it, 200) }
        Box(Modifier.size(64.dp).clip(RoundedCornerShape(12.dp)).background(MaterialTheme.colorScheme.surfaceVariant), contentAlignment = Alignment.Center) {
            if (photo != null) AsyncImage(photo, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.size(64.dp))
            else Icon(Icons.Default.Place, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Text(place.name, style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            RatingRow(place)
            MetaLine(place)
            val distance = here?.let { h -> place.coordinate?.let { c -> com.kovamaps.android.data.geo.Geo.distance(h, c) } }
            val address = place.shortFormattedAddress ?: place.formattedAddress
            val line = listOfNotNull(distance?.let(Format::distance), address).joinToString(" · ")
            if (line.isNotEmpty()) Text(line, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
private fun HomeContent(
    viewModel: MapViewModel,
    favorites: List<FavoritePlace>,
    recents: List<com.kovamaps.android.data.model.RecentSearch>,
    discover: List<Pair<String, List<Place>>>,
    weather: com.kovamaps.android.data.weather.WeatherService.Current?,
    photoUrl: (Place, Place.Photo, Int) -> String?,
    onAskKova: () -> Unit,
    onEditFavorite: (FavoritePlace) -> Unit,
) {
    LazyColumn(Modifier.fillMaxWidth(), contentPadding = PaddingValues(bottom = 32.dp)) {
        item {
            LazyRow(contentPadding = PaddingValues(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (viewModel.assistant.isAvailable) {
                    item { Chip("Ask Kova", leading = { Text("✨") }, onClick = onAskKova) }
                }
                weather?.let { w -> item { Chip("${w.symbol} ${w.label}", onClick = {}) } }
                items(PlacesService.categories) { c -> Chip(c.title, leading = { Text(c.emoji) }) { viewModel.searchCategory(c) } }
            }
            Spacer(Modifier.height(16.dp))
        }
        item {
            SectionHeader("Favorites")
            if (favorites.isEmpty()) {
                Text("Tap the heart on any place to save it here. Favorites sync to your iPhone and the web when you sign in.",
                    style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(horizontal = 20.dp))
            } else {
                LazyRow(contentPadding = PaddingValues(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    items(favorites, key = { it.id }) { f ->
                        Column(
                            Modifier.width(76.dp).clickable { viewModel.open(f) },
                            horizontalAlignment = Alignment.CenterHorizontally,
                        ) {
                            val tint = f.colorHex?.let { runCatching { Color(android.graphics.Color.parseColor(if (it.startsWith("#")) it else "#$it")) }.getOrNull() } ?: MaterialTheme.colorScheme.primary
                            Box(Modifier.size(56.dp).background(tint.copy(alpha = 0.15f), CircleShape).clickable { onEditFavorite(f) }, contentAlignment = Alignment.Center) {
                                if (f.emoji != null) Text(f.emoji, style = MaterialTheme.typography.titleLarge)
                                else Icon(Icons.Default.Favorite, null, tint = tint)
                            }
                            Spacer(Modifier.height(6.dp))
                            Text(f.displayTitle, style = MaterialTheme.typography.labelMedium, maxLines = 2, overflow = TextOverflow.Ellipsis, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
                        }
                    }
                }
            }
            Spacer(Modifier.height(18.dp))
        }
        if (recents.isNotEmpty()) {
            item {
                Row(Modifier.fillMaxWidth().padding(end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    SectionHeader("Recents", Modifier.weight(1f))
                    TextButton(onClick = viewModel::clearRecents) { Text("Clear") }
                }
            }
            items(recents.take(5), key = { it.id }) { r ->
                Row(Modifier.fillMaxWidth().clickable { viewModel.open(r) }.padding(horizontal = 20.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Default.History, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    Spacer(Modifier.width(14.dp))
                    Column {
                        Text(r.title, style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        if (r.subtitle.isNotBlank()) Text(r.subtitle, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
            item { Spacer(Modifier.height(10.dp)) }
        }
        discover.forEach { (title, places) ->
            item {
                SectionHeader(title)
                LazyRow(contentPadding = PaddingValues(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    items(places, key = { it.id }) { p ->
                        Column(Modifier.width(150.dp).clickable { viewModel.open(p) }) {
                            val photo = p.photos?.firstOrNull()?.let { photoUrl(p, it, 400) }
                            Box(Modifier.size(150.dp, 110.dp).clip(RoundedCornerShape(14.dp)).background(MaterialTheme.colorScheme.surfaceVariant)) {
                                if (photo != null) AsyncImage(photo, null, contentScale = ContentScale.Crop, modifier = Modifier.size(150.dp, 110.dp))
                            }
                            Spacer(Modifier.height(6.dp))
                            Text(p.name, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            // Shelves carry no stars (Pro fields); the kind of place stands in.
                            p.category?.let { Text(it, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis) }
                        }
                    }
                }
                Spacer(Modifier.height(18.dp))
            }
        }
    }
}

@Composable
fun SectionHeader(title: String, modifier: Modifier = Modifier) {
    Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, modifier = modifier.padding(horizontal = 20.dp, vertical = 8.dp))
}
