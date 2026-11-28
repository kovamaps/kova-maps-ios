package com.kovamaps.android.ui.indoor

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AttachMoney
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.BakeryDining
import androidx.compose.material.icons.filled.Bolt
import androidx.compose.material.icons.filled.CardGiftcard
import androidx.compose.material.icons.filled.Checkroom
import androidx.compose.material.icons.filled.Circle
import androidx.compose.material.icons.filled.Diamond
import androidx.compose.material.icons.filled.Elevator
import androidx.compose.material.icons.filled.Fastfood
import androidx.compose.material.icons.filled.Flight
import androidx.compose.material.icons.filled.Headphones
import androidx.compose.material.icons.filled.Icecream
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.LocalBar
import androidx.compose.material.icons.filled.LocalCafe
import androidx.compose.material.icons.filled.LocalPharmacy
import androidx.compose.material.icons.filled.Luggage
import androidx.compose.material.icons.filled.MenuBook
import androidx.compose.material.icons.filled.Movie
import androidx.compose.material.icons.filled.Museum
import androidx.compose.material.icons.filled.MusicNote
import androidx.compose.material.icons.filled.Restaurant
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.ShoppingBag
import androidx.compose.material.icons.filled.Spa
import androidx.compose.material.icons.filled.SportsGolf
import androidx.compose.material.icons.filled.Stairs
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.filled.Toys
import androidx.compose.material.icons.filled.Train
import androidx.compose.material.icons.filled.Wc
import androidx.compose.material.icons.filled.Weekend
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.kovamaps.android.data.indoor.IndoorNames
import com.kovamaps.android.data.indoor.IndoorPoi
import com.kovamaps.android.data.indoor.StatedFloor

/** Colours and glyphs for places inside a venue, the same on the plan and in the directory. */
object IndoorPoiStyle {
    fun color(category: IndoorPoi.Category): Color = when (category) {
        IndoorPoi.Category.FOOD -> Color(0xFFF57A33)
        IndoorPoi.Category.SHOP -> Color(0xFFF2BD29)
        IndoorPoi.Category.ATTRACTION -> Color(0xFFB052DE)
        IndoorPoi.Category.RESTROOM -> Color(0xFF5C8CF0)
        IndoorPoi.Category.TRANSIT -> Color(0xFF3373F2)
        IndoorPoi.Category.GATE -> Color(0xFFFACC1A)
        IndoorPoi.Category.INFO -> Color(0xFF408CF2)
        IndoorPoi.Category.SERVICE, IndoorPoi.Category.OTHER -> Color(0xFF999999)
    }

    fun icon(poi: IndoorPoi): ImageVector {
        val name = poi.name.lowercase()
        val hint = poi.hint.orEmpty().lowercase()
        fun has(vararg words: String) = words.any { name.contains(it) || hint == it }
        return when (poi.category) {
            IndoorPoi.Category.FOOD -> when {
                has("lounge", "bar", "pub", "nightlife", "brewery", "winery", "wine", "cocktail") -> Icons.Filled.LocalBar
                has("coffee", "starbucks", "dunkin", "cafe", "café", "espresso", "tea", "coffee_shop") -> Icons.Filled.LocalCafe
                has("mcdonald", "burger", "shake shack", "wendy", "fast_food", "chick", "fast_food_restaurant") -> Icons.Filled.Fastfood
                has("bakery", "bagel", "pastry", "donut") -> Icons.Filled.BakeryDining
                has("ice cream", "gelato", "ice_cream", "ice_cream_shop") -> Icons.Filled.Icecream
                else -> Icons.Filled.Restaurant
            }
            IndoorPoi.Category.SHOP -> when {
                has("lego", "toy", "toy_store") -> Icons.Filled.Toys
                has("hugo boss", "kors", "clothes", "apparel", "fashion", "polo", "coach", "boutique", "clothing_store") -> Icons.Filled.Checkroom
                has("pharmacy", "hudson", "cvs", "duane", "chemist", "drugstore") -> Icons.Filled.LocalPharmacy
                has("book", "news", "book_store") -> Icons.Filled.MenuBook
                has("electronic", "tech", "inmotion", "headphone", "mobile_phone", "electronics_store") -> Icons.Filled.Headphones
                has("beauty", "cosmetics", "perfume", "sephora", "mac ") -> Icons.Filled.AutoAwesome
                has("chocolate", "candy", "confectionery", "sweets", "gift_shop") -> Icons.Filled.CardGiftcard
                has("jewel", "watch", "jewelry_store") -> Icons.Filled.Diamond
                else -> Icons.Filled.ShoppingBag
            }
            IndoorPoi.Category.ATTRACTION -> when {
                has("movie", "cinema", "movie_theater", "theater", "theatre", "amc") -> Icons.Filled.Movie
                has("museum", "aquarium", "zoo", "planetarium") -> Icons.Filled.Museum
                has("golf", "bowling", "skating", "gokart", "bowling_alley") -> Icons.Filled.SportsGolf
                has("music", "concert", "live", "stage", "show") -> Icons.Filled.MusicNote
                else -> Icons.Filled.Star
            }
            IndoorPoi.Category.RESTROOM -> Icons.Filled.Wc
            IndoorPoi.Category.TRANSIT -> Icons.Filled.Train
            IndoorPoi.Category.GATE -> Icons.Filled.Flight
            IndoorPoi.Category.INFO -> Icons.Filled.Info
            IndoorPoi.Category.SERVICE, IndoorPoi.Category.OTHER -> when {
                has("currency", "exchange", "bank", "atm") -> Icons.Filled.AttachMoney
                has("spa", "xwell", "massage", "salon", "beauty") -> Icons.Filled.Spa
                has("lounge") -> Icons.Filled.Weekend
                has("charging") -> Icons.Filled.Bolt
                has("elevator") -> Icons.Filled.Elevator
                has("escalator", "stairs") -> Icons.Filled.Stairs
                has("check-in", "ticket", "baggage") -> Icons.Filled.Luggage
                else -> Icons.Filled.Circle
            }
        }
    }
}

/**
 * The floor control: one round button showing the floor on screen. Tapping it opens the floors
 * as a column in place, highest on top, and picking one closes it again. The same button
 * serves Google's levels and our own.
 */
@Composable
fun IndoorFloorButton(control: FloorControl, onSelect: (String) -> Unit, modifier: Modifier = Modifier) {
    var expanded by remember { mutableStateOf(false) }
    val haptics = LocalHapticFeedback.current
    val current = control.options.firstOrNull { it.key == control.selectedKey }?.label ?: "–"
    // A different building, or leaving one, shouldn't reopen on a stale list.
    LaunchedEffect(control.options) { expanded = false }

    if (!expanded) {
        Surface(
            onClick = { haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove); expanded = true },
            modifier = modifier.size(48.dp).testTag("indoorFloorButton")
                .semantics { contentDescription = "Floor $current. Shows the other floors" },
            shape = CircleShape,
            color = MaterialTheme.colorScheme.surface,
            contentColor = MaterialTheme.colorScheme.onSurface,
            shadowElevation = 4.dp,
        ) {
            Box(contentAlignment = Alignment.Center) {
                Text(current, fontSize = if (current.length > 2) 14.sp else 17.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
            }
        }
        return
    }
    Surface(
        modifier = modifier.width(56.dp),
        shape = RoundedCornerShape(28.dp),
        color = MaterialTheme.colorScheme.surface,
        contentColor = MaterialTheme.colorScheme.onSurface,
        shadowElevation = 4.dp,
    ) {
        // Opens scrolled to the bottom: the ground floor end, nearest the thumb.
        Column(
            Modifier.heightIn(max = (minOf(control.options.size, 6) * 50 + 8).dp).verticalScroll(rememberScrollState(Int.MAX_VALUE)).padding(4.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            control.options.forEach { option ->
                val isSelected = option.key == control.selectedKey
                Box(
                    Modifier.size(48.dp).clip(CircleShape)
                        .background(if (isSelected) MaterialTheme.colorScheme.primary else Color.Transparent)
                        .clickable(role = Role.Button) {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            onSelect(option.key)
                            expanded = false
                        }
                        .testTag("indoorLevel-${option.label}")
                        .semantics { contentDescription = "Floor ${option.label}"; selected = isSelected },
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        option.label,
                        fontSize = if (option.label.length > 2) 13.sp else 16.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        color = if (isSelected) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSurface,
                    )
                }
            }
        }
    }
}

/** "Browse JFK": opens the venue's directory. */
@Composable
fun IndoorBrowseButton(title: String, onClick: () -> Unit, modifier: Modifier = Modifier) {
    Surface(
        onClick = onClick,
        modifier = modifier.height(44.dp).testTag("indoorBrowseButton"),
        shape = CircleShape,
        color = MaterialTheme.colorScheme.surface,
        contentColor = MaterialTheme.colorScheme.onSurface,
        shadowElevation = 4.dp,
    ) {
        Box(Modifier.padding(horizontal = 16.dp), contentAlignment = Alignment.Center) {
            Text("Browse $title", fontSize = 15.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

/**
 * The venue's directory: places grouped by category (Food & Drink, Shops, …), searchable, each
 * with its floor where one is known. Content for a bottom sheet.
 */
@Composable
fun IndoorDirectory(
    venueName: String,
    pois: List<IndoorPoi>,
    onSelect: (IndoorPoi) -> Unit,
    onDone: () -> Unit,
    modifier: Modifier = Modifier,
    /** A Google place's lead photo by place id, from Kova's shared photo cache; null draws the category icon only. */
    photoUrl: ((placeId: String) -> String?)? = null,
) {
    var query by rememberSaveable { mutableStateOf("") }
    val countsFromZero = remember(pois) { StatedFloor.countsFromZero(pois.map { it.floors }) }
    val grouped = remember(pois, query) {
        val matching = pois.filter { query.isBlank() || it.name.contains(query.trim(), ignoreCase = true) }
        IndoorPoi.Category.entries.mapNotNull { category ->
            matching.filter { it.category == category }.sortedBy { it.name }.takeIf { it.isNotEmpty() }?.let { category to it }
        }
    }
    Column(modifier.fillMaxWidth().fillMaxHeight(0.9f).navigationBarsPadding()) {
        Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(venueName, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
            TextButton(onClick = onDone) { Text("Done") }
        }
        OutlinedTextField(
            value = query,
            onValueChange = { query = it },
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
            placeholder = { Text("Search ${IndoorNames.shortName(venueName)}") },
            leadingIcon = { Icon(Icons.Filled.Search, contentDescription = null) },
            singleLine = true,
            shape = RoundedCornerShape(14.dp),
        )
        LazyColumn(Modifier.fillMaxWidth().weight(1f)) {
            if (grouped.isEmpty()) {
                item(key = "empty") {
                    Text(
                        if (pois.isEmpty()) "No places are listed for this venue yet." else "Nothing here matches “${query.trim()}”.",
                        style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(horizontal = 20.dp, vertical = 16.dp),
                    )
                }
            }
            grouped.forEach { (category, places) ->
                item(key = "header:${category.name}") {
                    Text(
                        category.title, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(start = 20.dp, end = 20.dp, top = 14.dp, bottom = 4.dp),
                    )
                }
                items(places, key = { it.id }) { poi ->
                    Row(
                        // 48 dp at least: the smallest comfortable touch target.
                        Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(role = Role.Button) { onSelect(poi) }.testTag("indoorDirectoryRow")
                            .padding(horizontal = 20.dp, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Box(Modifier.size(30.dp).background(IndoorPoiStyle.color(poi.category), CircleShape), contentAlignment = Alignment.Center) {
                            Icon(IndoorPoiStyle.icon(poi), contentDescription = null, tint = Color.White, modifier = Modifier.size(16.dp))
                            // Only rows on screen compose, so only those ask for a photo. One that
                            // can't load leaves the icon showing underneath.
                            val photo = remember(poi.placeId) { poi.placeId?.let { id -> photoUrl?.invoke(id) } }
                            if (photo != null) {
                                coil.compose.AsyncImage(photo, contentDescription = null, contentScale = androidx.compose.ui.layout.ContentScale.Crop, modifier = Modifier.size(30.dp).clip(CircleShape))
                            }
                        }
                        Spacer(Modifier.width(12.dp))
                        Text(poi.name, style = MaterialTheme.typography.bodyLarge, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                        // Nothing at all when the floor isn't known.
                        StatedFloor.label(poi.floors, countsFromZero)?.let { floor ->
                            Spacer(Modifier.width(8.dp))
                            Text(floor, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                }
            }
            // ODbL asks for visible credit wherever the floor plans are shown.
            item(key = "credit") {
                Text(
                    "Floor plans © OpenStreetMap contributors. Places from OpenStreetMap and Google.",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 16.dp),
                )
            }
        }
    }
}

/**
 * The floor button, the Browse button and the directory sheet, in one piece for the map screen.
 *
 * @param mapIsFree false while navigating: both buttons hide and an open directory closes.
 * @param visibleMapHeightDp how much map really shows above the bottom sheet, wherever the
 *   sheet has been dragged to; under 300 both buttons hide. Read inside a derived state, so a
 *   drag recomposes this only when it crosses the line.
 * @param onFly a directory row was picked: animate the camera there.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun IndoorControls(
    state: IndoorState,
    mapIsFree: Boolean,
    visibleMapHeightDp: () -> Float,
    onFly: (IndoorFlight) -> Unit,
    modifier: Modifier = Modifier,
    photoUrl: ((placeId: String) -> String?)? = null,
) {
    // The venue the directory was opened for. It shows that venue's list or nothing.
    var directoryFor by rememberSaveable { mutableStateOf<String?>(null) }
    val free by rememberUpdatedState(mapIsFree)
    val height by rememberUpdatedState(visibleMapHeightDp)
    val roomy by remember { derivedStateOf { free && height() >= IndoorControlRules.MINIMUM_MAP_HEIGHT_DP } }
    val floors = state.floorControl
    val browse = state.browseTitle
    val venue = state.identityKey
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.Bottom) {
        if (roomy && floors != null) IndoorFloorButton(floors, onSelect = state::selectFloor)
        if (roomy && browse != null && venue != null) IndoorBrowseButton(browse, onClick = { directoryFor = venue })
    }
    val showDirectory = IndoorControlRules.showsDirectory(directoryFor, venue, mapIsFree)
    // Navigation started, or the map is on another venue now: the directory closes. In an
    // effect, never during composition.
    LaunchedEffect(directoryFor, showDirectory) {
        if (directoryFor != null && !showDirectory) directoryFor = null
    }
    if (showDirectory) {
        ModalBottomSheet(onDismissRequest = { directoryFor = null }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            IndoorDirectory(
                venueName = state.directoryTitle,
                pois = state.pois,
                onSelect = { poi -> directoryFor = null; onFly(state.select(poi)) },
                onDone = { directoryFor = null },
                photoUrl = photoUrl,
            )
        }
    }
}

object IndoorControlRules {
    /** Both buttons need this much map showing (docs/INDOOR.md section 7). */
    const val MINIMUM_MAP_HEIGHT_DP = 300f

    /**
     * The directory shows only for the venue it was opened for. When the venue under the map
     * changes, the list and the title are another venue's, and the directory goes.
     */
    fun showsDirectory(openedFor: String?, current: String?, mapIsFree: Boolean): Boolean =
        openedFor != null && openedFor == current && mapIsFree
}
