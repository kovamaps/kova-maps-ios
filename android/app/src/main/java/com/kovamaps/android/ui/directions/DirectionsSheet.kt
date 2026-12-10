package com.kovamaps.android.ui.directions

import androidx.compose.foundation.background
import androidx.compose.foundation.border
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
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.DirectionsBike
import androidx.compose.material.icons.automirrored.filled.DirectionsWalk
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.DirectionsCar
import androidx.compose.material.icons.filled.DirectionsTransit
import androidx.compose.material.icons.filled.Navigation
import androidx.compose.material.icons.filled.Remove
import androidx.compose.material.icons.filled.RoundaboutLeft
import androidx.compose.material.icons.filled.Straight
import androidx.compose.material.icons.filled.TurnLeft
import androidx.compose.material.icons.filled.TurnRight
import androidx.compose.material.icons.filled.UTurnLeft
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.RouteStep
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.ui.common.Dot
import com.kovamaps.android.ui.common.Format
import com.kovamaps.android.ui.map.Sheet
import com.kovamaps.android.ui.theme.KovaGreen
import com.kovamaps.android.ui.theme.TrafficJam
import com.kovamaps.android.ui.theme.TrafficSlow

fun TravelMode.icon(): ImageVector = when (this) {
    TravelMode.DRIVE -> Icons.Filled.DirectionsCar
    TravelMode.WALK -> Icons.AutoMirrored.Filled.DirectionsWalk
    TravelMode.TRANSIT -> Icons.Filled.DirectionsTransit
    TravelMode.BICYCLE -> Icons.AutoMirrored.Filled.DirectionsBike
}

@Composable
fun DirectionsSheet(
    state: Sheet.Directions,
    onClose: () -> Unit,
    onMode: (TravelMode) -> Unit,
    onSelect: (String) -> Unit,
    onGo: () -> Unit,
    onAddStop: () -> Unit,
    onRemoveStop: (Place) -> Unit,
    onTiming: (com.kovamaps.android.ui.map.Timing) -> Unit = {},
) {
    var showSteps by remember(state.selectedId) { mutableStateOf(false) }
    LazyColumn(Modifier.fillMaxWidth(), contentPadding = PaddingValues(bottom = 32.dp)) {
        item {
            Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("To ${state.destination.name}", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text("From your location" + if (state.stops.isNotEmpty()) " · ${state.stops.size} stop${if (state.stops.size > 1) "s" else ""}" else "", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                if (state.mode != TravelMode.TRANSIT && state.selected != null) {
                    Button(onClick = onGo, shape = CircleShape, colors = androidx.compose.material3.ButtonDefaults.buttonColors(containerColor = KovaGreen)) {
                        Icon(Icons.Default.Navigation, null, modifier = Modifier.size(18.dp)); Spacer(Modifier.width(4.dp)); Text("GO", fontWeight = FontWeight.Bold)
                    }
                }
                IconButton(onClick = onClose) {
                    Box(Modifier.size(30.dp).background(MaterialTheme.colorScheme.surfaceVariant, CircleShape), contentAlignment = Alignment.Center) {
                        Icon(Icons.Default.Close, "Close", modifier = Modifier.size(18.dp))
                    }
                }
            }
            Spacer(Modifier.height(12.dp))
            Row(Modifier.padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                TravelMode.entries.forEach { mode ->
                    val selected = mode == state.mode
                    Surface(
                        onClick = { onMode(mode) },
                        shape = CircleShape,
                        color = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surfaceVariant,
                        contentColor = if (selected) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSurface,
                        modifier = Modifier.weight(1f),
                    ) {
                        Row(Modifier.padding(vertical = 10.dp), horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
                            Icon(mode.icon(), mode.label, modifier = Modifier.size(20.dp))
                        }
                    }
                }
            }
            Spacer(Modifier.height(8.dp))
        }
        if (state.stops.isNotEmpty()) {
            items(state.stops, key = { it.id }) { stop ->
                Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    Dot(MaterialTheme.colorScheme.primary, 10)
                    Spacer(Modifier.width(10.dp))
                    Text("Stop: ${stop.name}", style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    IconButton(onClick = { onRemoveStop(stop) }) { Icon(Icons.Default.Remove, "Remove stop") }
                }
            }
        }
        if (state.mode == TravelMode.DRIVE || state.mode == TravelMode.TRANSIT) {
            item { TimingRow(state.timing, allowArrive = state.mode == TravelMode.TRANSIT, onTiming) }
        }
        item {
            if (state.mode != TravelMode.TRANSIT) {
                TextButton(onClick = onAddStop, modifier = Modifier.padding(horizontal = 8.dp)) {
                    Icon(Icons.Default.Add, null); Spacer(Modifier.width(4.dp)); Text("Add a stop")
                }
            }
        }
        when {
            state.loading && state.routes.isEmpty() -> item {
                Box(Modifier.fillMaxWidth().padding(32.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
            }
            state.error != null && state.routes.isEmpty() -> item {
                Text(state.error, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(20.dp))
            }
            else -> {
                items(state.routes, key = { it.id }) { route ->
                    RouteCard(route, selected = route.id == state.selected?.id, timing = state.timing, onClick = { onSelect(route.id) })
                }
                state.selected?.let { route ->
                    item {
                        Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp), horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
                            TextButton(onClick = { showSteps = !showSteps }) { Text(if (showSteps) "Hide steps" else "Steps") }
                        }
                    }
                    if (showSteps || state.mode == TravelMode.TRANSIT) {
                        items(route.steps.size) { i -> StepRow(route.steps[i]) }
                    }
                }
            }
        }
    }
}

@Composable
private fun RouteCard(route: Route, selected: Boolean, timing: com.kovamaps.android.ui.map.Timing, onClick: () -> Unit) {
    val stroke = if (selected) MaterialTheme.colorScheme.primary else Color.Transparent
    Column(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 5.dp)
            .background(MaterialTheme.colorScheme.surfaceVariant, RoundedCornerShape(16.dp))
            .border(2.dp, stroke, RoundedCornerShape(16.dp))
            .clickable(onClick = onClick)
            .padding(14.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(Format.duration(route.durationSeconds), style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
            Spacer(Modifier.width(10.dp))
            Text(Format.distance(route.distanceMeters.toDouble()), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Spacer(Modifier.weight(1f))
            val fmtT = java.time.format.DateTimeFormatter.ofLocalizedTime(java.time.format.FormatStyle.SHORT)
            val zone = java.time.ZoneId.systemDefault()
            val etaText = when (timing) {
                is com.kovamaps.android.ui.map.Timing.LeaveAt -> "Arrive " + timing.at.plusSeconds(route.durationSeconds).atZone(zone).format(fmtT)
                is com.kovamaps.android.ui.map.Timing.ArriveBy -> "Leave " + timing.at.minusSeconds(route.durationSeconds).atZone(zone).format(fmtT)
                else -> "Arrive ${Format.eta(route.durationSeconds)}"
            }
            Text(etaText, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (route.mode == TravelMode.TRANSIT && route.transitSteps.isNotEmpty()) {
            Spacer(Modifier.height(6.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                route.steps.filter { it.transit != null || it.distanceMeters > 150 }.take(6).forEach { step ->
                    val transit = step.transit
                    if (transit == null) {
                        Icon(Icons.AutoMirrored.Filled.DirectionsWalk, null, modifier = Modifier.size(16.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    } else {
                        val color = transit.color?.let { runCatching { Color(android.graphics.Color.parseColor(it)) }.getOrNull() } ?: MaterialTheme.colorScheme.primary
                        val text = transit.textColor?.let { runCatching { Color(android.graphics.Color.parseColor(it)) }.getOrNull() } ?: Color.White
                        Box(Modifier.background(color, RoundedCornerShape(6.dp)).padding(horizontal = 7.dp, vertical = 2.dp)) {
                            Text(transit.label, color = text, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.Bold)
                        }
                    }
                }
                route.fare?.let { Spacer(Modifier.weight(1f)); Text(it, style = MaterialTheme.typography.labelLarge) }
            }
        } else {
            val detail = buildList {
                if (route.description.isNotBlank()) add("via ${route.description}")
                if (route.hasTrafficDelay) add("${(route.durationSeconds - route.staticDurationSeconds) / 60} min of traffic")
                if (route.steps.any { it.travelMode == TravelMode.WALK } && route.mode == TravelMode.BICYCLE) add("includes walking")
            }
            if (detail.isNotEmpty()) {
                Spacer(Modifier.height(4.dp))
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    if (route.congestion.any { it.level == com.kovamaps.android.data.model.Congestion.JAM }) Dot(TrafficJam)
                    else if (route.congestion.isNotEmpty()) Dot(TrafficSlow)
                    Text(detail.joinToString(" · "), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }
}

@Composable
fun StepRow(step: RouteStep) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp), verticalAlignment = Alignment.Top) {
        val transit = step.transit
        if (transit != null) {
            val color = transit.color?.let { runCatching { Color(android.graphics.Color.parseColor(it)) }.getOrNull() } ?: MaterialTheme.colorScheme.primary
            Box(Modifier.size(28.dp).background(color, RoundedCornerShape(8.dp)), contentAlignment = Alignment.Center) {
                Text(transit.label.take(3), color = Color.White, style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold)
            }
        } else {
            Icon(maneuverIcon(step), null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(28.dp))
        }
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(step.instruction, style = MaterialTheme.typography.bodyLarge)
            if (transit != null) {
                val line = listOfNotNull(
                    transit.departureStop?.let { "From $it" },
                    transit.arrivalStop?.let { "to $it" },
                    transit.stopCount?.let { "$it stops" },
                ).joinToString(" ")
                Text(line, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            } else {
                Text("${Format.distance(step.distanceMeters.toDouble())} · ${Format.duration(step.durationSeconds)}", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

fun maneuverIcon(step: RouteStep): ImageVector {
    val m = step.maneuver.orEmpty()
    return when {
        step.travelMode == TravelMode.WALK -> Icons.AutoMirrored.Filled.DirectionsWalk
        m.contains("LEFT") -> Icons.Filled.TurnLeft
        m.contains("RIGHT") -> Icons.Filled.TurnRight
        m.contains("UTURN") -> Icons.Filled.UTurnLeft
        m.contains("ROUNDABOUT") -> Icons.Filled.RoundaboutLeft
        m == "DEPART" -> Icons.Filled.Navigation
        else -> Icons.Filled.Straight
    }
}

@Composable
private fun TimingRow(timing: com.kovamaps.android.ui.map.Timing, allowArrive: Boolean, onTiming: (com.kovamaps.android.ui.map.Timing) -> Unit) {
    val context = androidx.compose.ui.platform.LocalContext.current
    fun pick(arrive: Boolean) {
        val now = java.time.LocalDateTime.now()
        android.app.TimePickerDialog(context, { _, h, m ->
            var t = now.withHour(h).withMinute(m).withSecond(0)
            if (t.isBefore(now.minusMinutes(1))) t = t.plusDays(1)
            val instant = t.atZone(java.time.ZoneId.systemDefault()).toInstant()
            onTiming(if (arrive) com.kovamaps.android.ui.map.Timing.ArriveBy(instant) else com.kovamaps.android.ui.map.Timing.LeaveAt(instant))
        }, now.hour, now.minute, android.text.format.DateFormat.is24HourFormat(context)).show()
    }
    val fmt = java.time.format.DateTimeFormatter.ofLocalizedTime(java.time.format.FormatStyle.SHORT)
    fun label(i: java.time.Instant) = i.atZone(java.time.ZoneId.systemDefault()).format(fmt)
    androidx.compose.foundation.lazy.LazyRow(contentPadding = PaddingValues(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.padding(top = 6.dp)) {
        item { com.kovamaps.android.ui.common.Chip("Leave now", selected = timing is com.kovamaps.android.ui.map.Timing.Now) { onTiming(com.kovamaps.android.ui.map.Timing.Now) } }
        item { com.kovamaps.android.ui.common.Chip((timing as? com.kovamaps.android.ui.map.Timing.LeaveAt)?.let { "Leave ${label(it.at)}" } ?: "Leave at…", selected = timing is com.kovamaps.android.ui.map.Timing.LeaveAt) { pick(false) } }
        if (allowArrive) item { com.kovamaps.android.ui.common.Chip((timing as? com.kovamaps.android.ui.map.Timing.ArriveBy)?.let { "Arrive ${label(it.at)}" } ?: "Arrive by…", selected = timing is com.kovamaps.android.ui.map.Timing.ArriveBy) { pick(true) } }
    }
}
