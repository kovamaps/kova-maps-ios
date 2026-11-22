package com.kovamaps.android.ui.navigation

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Flag
import androidx.compose.material.icons.filled.Report
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.VolumeOff
import androidx.compose.material.icons.filled.VolumeUp
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.border
import androidx.compose.material.icons.filled.Merge
import androidx.compose.material.icons.filled.Straight
import androidx.compose.material.icons.filled.TurnLeft
import androidx.compose.material.icons.filled.TurnRight
import androidx.compose.material.icons.filled.TurnSharpLeft
import androidx.compose.material.icons.filled.TurnSharpRight
import androidx.compose.material.icons.filled.TurnSlightLeft
import androidx.compose.material.icons.filled.TurnSlightRight
import androidx.compose.material.icons.filled.UTurnLeft
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.sp
import com.kovamaps.android.data.lanes.LaneGuidanceService
import com.kovamaps.android.ui.map.Speedometer
import com.kovamaps.android.ui.common.Format
import com.kovamaps.android.ui.directions.maneuverIcon
import com.kovamaps.android.ui.map.NavigationState
import com.kovamaps.android.ui.theme.KovaRed

/** The driving screen: next turn up top, ETA strip at the bottom, map in between. */
@Composable
fun NavigationHud(
    state: NavigationState,
    onEnd: () -> Unit,
    onMute: () -> Unit,
    onReport: () -> Unit,
    onSearchAlong: () -> Unit = {},
    lanes: List<LaneGuidanceService.Lane> = emptyList(),
    speedometer: Speedometer? = null,
) {
    val progress = state.progress
    Box(Modifier.fillMaxSize()) {
        Surface(
            Modifier.statusBarsPadding().padding(12.dp).fillMaxWidth(),
            shape = RoundedCornerShape(20.dp),
            color = Color(0xFF0F7A3A),
            contentColor = Color.White,
            shadowElevation = 8.dp,
        ) {
            Column {
            Row(Modifier.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                val step = progress?.nextStep ?: progress?.currentStep ?: state.route.steps.firstOrNull()
                if (step != null) Icon(maneuverIcon(step), null, modifier = Modifier.size(44.dp))
                Spacer(Modifier.width(14.dp))
                Column(Modifier.weight(1f)) {
                    Text(
                        when {
                            state.rerouting -> "Rerouting…"
                            state.arrived -> "Arrived"
                            progress != null -> Format.shortDistance(progress.distanceToNextManeuverMeters)
                            else -> "Starting"
                        },
                        style = MaterialTheme.typography.headlineMedium,
                        fontWeight = FontWeight.Bold,
                    )
                    Text(
                        when {
                            state.arrived -> state.destination.name
                            else -> (progress?.nextStep ?: state.route.steps.firstOrNull())?.instruction ?: "Arrive at ${state.destination.name}"
                        },
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (lanes.isNotEmpty() && !state.rerouting && !state.arrived) LaneStrip(lanes)
            }
        }

        Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth()) {
            if (speedometer != null && !state.arrived) {
                SpeedReadout(speedometer, Modifier.padding(start = 12.dp, bottom = 10.dp))
            }
            Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilledIconButton(onClick = onMute, colors = IconButtonDefaults.filledIconButtonColors(containerColor = MaterialTheme.colorScheme.surface)) {
                    Icon(if (state.muted) Icons.Default.VolumeOff else Icons.Default.VolumeUp, if (state.muted) "Unmute" else "Mute", tint = MaterialTheme.colorScheme.onSurface)
                }
                FilledIconButton(onClick = onSearchAlong, colors = IconButtonDefaults.filledIconButtonColors(containerColor = MaterialTheme.colorScheme.surface)) {
                    Icon(androidx.compose.material.icons.Icons.Default.Search, "Search along route", tint = MaterialTheme.colorScheme.onSurface)
                }
                Spacer(Modifier.weight(1f))
                FilledIconButton(onClick = onReport, colors = IconButtonDefaults.filledIconButtonColors(containerColor = MaterialTheme.colorScheme.surface)) {
                    Icon(Icons.Default.Report, "Report incident", tint = KovaRed)
                }
            }
            Spacer(Modifier.height(10.dp))
            Surface(
                Modifier.fillMaxWidth(),
                shape = RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp),
                color = MaterialTheme.colorScheme.surface,
                shadowElevation = 12.dp,
            ) {
                Row(Modifier.navigationBarsPadding().padding(horizontal = 20.dp, vertical = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        val remaining = progress?.remainingSeconds ?: state.route.durationSeconds
                        Text(Format.duration(remaining), style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold, color = Color(0xFF2E9E4F))
                        Text(
                            "${Format.distance(progress?.remainingMeters ?: state.route.distanceMeters.toDouble())} · ${Format.eta(remaining)}" +
                                if (state.stopsRemaining > 0) " · ${state.stopsRemaining} stop${if (state.stopsRemaining > 1) "s" else ""} left" else "",
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    Button(onClick = onEnd, colors = ButtonDefaults.buttonColors(containerColor = KovaRed), shape = CircleShape) {
                        Icon(Icons.Default.Flag, null, modifier = Modifier.size(18.dp)); Spacer(Modifier.width(6.dp)); Text("End")
                    }
                }
            }
        }
    }
}

/** The lanes across the road at the next maneuver, left to right; the ones to be in are bright. */
@Composable
private fun LaneStrip(lanes: List<LaneGuidanceService.Lane>) {
    val lit = lanes.count { it.isRecommended }
    Row(
        Modifier.fillMaxWidth().background(Color(0xFF0A5C2B)).padding(horizontal = 12.dp, vertical = 8.dp)
            .semantics(mergeDescendants = true) { contentDescription = "Use ${if (lit == 1) "the highlighted lane" else "any of the $lit highlighted lanes"} of ${lanes.size}" },
        horizontalArrangement = Arrangement.Center,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        lanes.forEachIndexed { index, lane ->
            if (index > 0) Box(Modifier.padding(horizontal = 5.dp).width(1.dp).height(30.dp).background(Color.White.copy(alpha = 0.3f)))
            Row(
                Modifier.background(if (lane.isRecommended) Color.White.copy(alpha = 0.16f) else Color.Transparent, RoundedCornerShape(8.dp)).padding(horizontal = 3.dp, vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                // At most two arrows per lane; a third marking is rare and would not fit a phone.
                lane.indications.take(2).forEach { indication ->
                    Icon(
                        laneIcon(indication), null,
                        modifier = Modifier.size(if (lanes.size > 6) 22.dp else 28.dp).then(if (indication == LaneGuidanceService.Indication.MERGE_RIGHT) Modifier.scale(scaleX = -1f, scaleY = 1f) else Modifier),
                        tint = Color.White.copy(alpha = if (lane.isRecommended) 1f else 0.38f),
                    )
                }
            }
        }
    }
}

private fun laneIcon(indication: LaneGuidanceService.Indication): ImageVector = when (indication) {
    LaneGuidanceService.Indication.LEFT -> Icons.Filled.TurnLeft
    LaneGuidanceService.Indication.SLIGHT_LEFT -> Icons.Filled.TurnSlightLeft
    LaneGuidanceService.Indication.SHARP_LEFT -> Icons.Filled.TurnSharpLeft
    LaneGuidanceService.Indication.RIGHT -> Icons.Filled.TurnRight
    LaneGuidanceService.Indication.SLIGHT_RIGHT -> Icons.Filled.TurnSlightRight
    LaneGuidanceService.Indication.SHARP_RIGHT -> Icons.Filled.TurnSharpRight
    LaneGuidanceService.Indication.REVERSE -> Icons.Filled.UTurnLeft
    LaneGuidanceService.Indication.MERGE_LEFT, LaneGuidanceService.Indication.MERGE_RIGHT -> Icons.Filled.Merge
    LaneGuidanceService.Indication.THROUGH, LaneGuidanceService.Indication.NONE -> Icons.Filled.Straight
}

/** The posted limit as a road sign, with the car's own speed beside it (red once it is over). */
@Composable
private fun SpeedReadout(speedometer: Speedometer, modifier: Modifier = Modifier) {
    val limit = speedometer.limit
    val speed = speedometer.speed
    if (limit == null && speed == null) return
    Row(modifier, verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        if (limit != null) {
            if (speedometer.unit == "mph") {
                // The US sign: black on white, in a rounded rectangle.
                Column(
                    Modifier.background(Color.White, RoundedCornerShape(8.dp)).border(2.dp, Color.Black, RoundedCornerShape(8.dp)).padding(horizontal = 8.dp, vertical = 4.dp)
                        .semantics(mergeDescendants = true) { contentDescription = "Speed limit $limit miles per hour" },
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    Text("SPEED", color = Color.Black, fontSize = 9.sp, lineHeight = 10.sp, fontWeight = FontWeight.Bold)
                    Text("LIMIT", color = Color.Black, fontSize = 9.sp, lineHeight = 10.sp, fontWeight = FontWeight.Bold)
                    Text("$limit", color = Color.Black, fontSize = 24.sp, lineHeight = 26.sp, fontWeight = FontWeight.Bold)
                }
            } else {
                // Everywhere else: a number in a red ring.
                Box(
                    Modifier.size(56.dp).background(Color.White, CircleShape).border(5.dp, Color(0xFFD32F2F), CircleShape)
                        .semantics(mergeDescendants = true) { contentDescription = "Speed limit $limit kilometres per hour" },
                    contentAlignment = Alignment.Center,
                ) { Text("$limit", color = Color.Black, fontSize = 20.sp, fontWeight = FontWeight.Bold) }
            }
        }
        if (speed != null) {
            val over = limit != null && speed > limit
            Column(
                Modifier.background(MaterialTheme.colorScheme.surface, RoundedCornerShape(12.dp)).padding(horizontal = 10.dp, vertical = 5.dp)
                    .semantics(mergeDescendants = true) { contentDescription = "Your speed $speed ${speedometer.unit}" },
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Text("$speed", color = if (over) KovaRed else MaterialTheme.colorScheme.onSurface, fontSize = 22.sp, lineHeight = 24.sp, fontWeight = FontWeight.Bold)
                Text(speedometer.unit, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 10.sp, lineHeight = 11.sp)
            }
        }
    }
}
