package com.kovamaps.android.ui.common

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.ui.theme.KovaYellow

@Composable
fun RatingRow(place: Place, modifier: Modifier = Modifier) {
    val rating = place.rating ?: return
    Row(modifier, verticalAlignment = Alignment.CenterVertically) {
        Icon(Icons.Filled.Star, contentDescription = null, tint = KovaYellow, modifier = Modifier.size(16.dp))
        Spacer(Modifier.width(3.dp))
        Text(Format.rating(rating), style = MaterialTheme.typography.labelLarge)
        place.userRatingCount?.let {
            Spacer(Modifier.width(4.dp))
            Text("(${Format.count(it)})", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@Composable
fun MetaLine(place: Place, modifier: Modifier = Modifier) {
    val parts = buildList {
        place.category?.let { add(it) }
        place.priceIndicator?.let { add(it) }
    }
    val status = place.currentOpeningHours?.statusLine()
    Row(modifier, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        if (parts.isNotEmpty()) Text(parts.joinToString(" · "), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (status != null) {
            if (parts.isNotEmpty()) Text("·", color = MaterialTheme.colorScheme.onSurfaceVariant)
            Text(status.first, style = MaterialTheme.typography.bodyMedium, color = if (status.second) Color(0xFF2E9E4F) else MaterialTheme.colorScheme.error)
        }
    }
}

@Composable
fun Chip(text: String, selected: Boolean = false, leading: (@Composable () -> Unit)? = null, onClick: () -> Unit) {
    Surface(
        onClick = onClick,
        shape = CircleShape,
        color = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surfaceVariant,
        contentColor = if (selected) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSurface,
    ) {
        Row(Modifier.padding(horizontal = 14.dp, vertical = 9.dp), verticalAlignment = Alignment.CenterVertically) {
            leading?.let { it(); Spacer(Modifier.width(6.dp)) }
            Text(text, style = MaterialTheme.typography.labelLarge)
        }
    }
}

@Composable
fun Dot(color: Color, size: Int = 8) {
    Box(Modifier.size(size.dp).background(color, CircleShape))
}
