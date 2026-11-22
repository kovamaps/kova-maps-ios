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
import androidx.compose.material.icons.filled.Straight
import androidx.compose.material.icons.filled.TurnLeft
import androidx.compose.material.icons.filled.TurnRight
import androidx.compose.material.icons.filled.TurnSharpLeft
import androidx.compose.material.icons.filled.TurnSharpRight
import androidx.compose.material.icons.filled.TurnSlightLeft
import androidx.compose.material.icons.filled.TurnSlightRight
import androidx.compose.material.icons.filled.UTurnLeft
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.sp
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.material.icons.filled.CameraAlt
import androidx.compose.material.icons.filled.Toll
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import com.kovamaps.android.data.cameras.SpeedCameraAlert
import com.kovamaps.android.data.lanes.LaneGuidanceService
import com.kovamaps.android.data.navigation.DriveGuidance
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
    lanes: DriveGuidance.LaneStrip? = null,
    speedometer: Speedometer? = null,
    cameraAlert: SpeedCameraAlert? = null,
) {
    val progress = state.progress
    Box(Modifier.fillMaxSize()) {
        Column(Modifier.statusBarsPadding().padding(12.dp)) {
        Surface(
            Modifier.fillMaxWidth(),
            shape = RoundedCornerShape(20.dp),
            color = Color(0xFF0F7A3A),
            contentColor = Color.White,
            shadowElevation = 8.dp,
        ) {
            Column {
            Row(Modifier.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                // Past the last turn there is no next step: the banner counts down to the destination.
                val finalStretch = progress != null && progress.nextStep == null
                val step = progress?.nextStep ?: state.route.steps.firstOrNull()
                if (finalStretch || state.arrived) Icon(Icons.Default.Flag, null, modifier = Modifier.size(44.dp))
                else if (step != null) Icon(maneuverIcon(step), null, modifier = Modifier.size(44.dp))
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
                            progress != null && progress.nextStep == null -> "Arrive at ${state.destination.name}"
                            else -> (progress?.nextStep ?: state.route.steps.firstOrNull())?.instruction ?: "Arrive at ${state.destination.name}"
                        },
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            // Only the strip for the turn in the banner: one still up from the junction just passed is not shown.
            val strip = lanes?.takeIf { it.isFor(state.route, progress?.nextStep) }?.lanes.orEmpty()
            if (strip.isNotEmpty() && !state.rerouting && !state.arrived) LaneStrip(strip)
            }
        }
        // The camera warning, directly under the banner it belongs with. It slides in and out
        // as the shared warning changes; the bar that is leaving keeps its last words.
        var shownAlert by remember { mutableStateOf(cameraAlert) }
        if (cameraAlert != null) shownAlert = cameraAlert
        AnimatedVisibility(visible = cameraAlert != null && !state.arrived, enter = slideInVertically() + fadeIn(), exit = slideOutVertically() + fadeOut()) {
            shownAlert?.let { CameraAlertBar(it, Modifier.padding(top = 6.dp)) }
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
    BoxWithConstraints(
        Modifier.fillMaxWidth().background(Color(0xFF0A5C2B)).padding(horizontal = 10.dp, vertical = 8.dp)
            .semantics(mergeDescendants = true) { contentDescription = laneDescription(lanes) },
    ) {
        // Every lane gets an equal share of the banner. What fits in a share decides the rest:
        // two arrows where there is room, one (the one that serves the turn) where there is not,
        // so on a narrow phone at a twelve-lane junction the lane to be in is still drawn.
        val layout = laneLayout(maxWidth.value, lanes.size)
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
            lanes.forEachIndexed { index, lane ->
                if (index > 0) Box(Modifier.width(1.dp).height(30.dp).background(Color.White.copy(alpha = 0.3f)))
                Row(
                    Modifier.width(layout.cellDp.dp).padding(horizontal = 1.dp)
                        .background(if (lane.isRecommended) Color.White.copy(alpha = 0.16f) else Color.Transparent, RoundedCornerShape(8.dp)).padding(vertical = 2.dp),
                    horizontalArrangement = Arrangement.Center,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    laneArrows(lane, layout.arrowsPerLane).forEach { (indication, bright) ->
                        Icon(laneIcon(indication), null, modifier = Modifier.size(layout.iconDp.dp), tint = Color.White.copy(alpha = if (bright) 1f else 0.38f))
                    }
                }
            }
        }
    }
}

internal class LaneLayout(val cellDp: Float, val iconDp: Float, val arrowsPerLane: Int)

/** How wide each lane's cell is, how big its arrows are and how many fit, for a strip [widthDp] wide. */
internal fun laneLayout(widthDp: Float, lanes: Int): LaneLayout {
    val count = lanes.coerceAtLeast(1)
    val cell = ((widthDp - (count - 1)) / count).coerceAtMost(72f)
    val room = cell - 4 // the cell's own padding
    // Two arrows only if each can be at least 16 dp; otherwise one, as large as the cell allows.
    val two = room / 2 >= 16f
    val icon = (if (two) room / 2 else room).coerceIn(10f, 26f)
    return LaneLayout(cell, icon, if (two) 2 else 1)
}

/**
 * The arrows to draw in one lane, and which are bright. Room for [limit]: the markings that take
 * the route through this turn come first, so the one that matters is never the one left out, and
 * in a lit lane only those are bright (a through-and-right lane lit for a right turn dims its
 * through arrow).
 */
internal fun laneArrows(lane: LaneGuidanceService.Lane, limit: Int = 2): List<Pair<LaneGuidanceService.Indication, Boolean>> {
    val serving = lane.serving.toSet()
    val painted = lane.indications.distinct()
    val shown = (painted.filter { it in serving } + painted.filter { it !in serving }).take(limit.coerceAtLeast(1))
    // Kept in painted order, left to right.
    return painted.filter { it in shown }.map { it to (lane.isRecommended && (serving.isEmpty() || it in serving)) }
}

/** What a screen reader says for the strip: which lanes, counted from the left. */
internal fun laneDescription(lanes: List<LaneGuidanceService.Lane>): String {
    val lit = lanes.mapIndexedNotNull { index, lane -> if (lane.isRecommended) index + 1 else null }
    val total = lanes.size
    return when {
        lit.isEmpty() -> "$total lanes"
        lit.size == total -> "Use any of the $total lanes"
        lit.size == 1 && lit[0] == 1 -> "Use the left lane of $total"
        lit.size == 1 && lit[0] == total -> "Use the right lane of $total"
        lit.size == 1 -> "Use lane ${lit[0]} of $total, counted from the left"
        lit == (1..lit.size).toList() -> "Use the ${lit.size} left lanes of $total"
        lit == (total - lit.size + 1..total).toList() -> "Use the ${lit.size} right lanes of $total"
        else -> "Use lanes ${lit.dropLast(1).joinToString(", ")} and ${lit.last()} of $total, counted from the left"
    }
}

private fun laneIcon(indication: LaneGuidanceService.Indication): ImageVector = when (indication) {
    LaneGuidanceService.Indication.LEFT -> Icons.Filled.TurnLeft
    // A merge is drawn as a lean to its side, the same as on the car screen.
    LaneGuidanceService.Indication.SLIGHT_LEFT, LaneGuidanceService.Indication.MERGE_LEFT -> Icons.Filled.TurnSlightLeft
    LaneGuidanceService.Indication.SHARP_LEFT -> Icons.Filled.TurnSharpLeft
    LaneGuidanceService.Indication.RIGHT -> Icons.Filled.TurnRight
    LaneGuidanceService.Indication.SLIGHT_RIGHT, LaneGuidanceService.Indication.MERGE_RIGHT -> Icons.Filled.TurnSlightRight
    LaneGuidanceService.Indication.SHARP_RIGHT -> Icons.Filled.TurnSharpRight
    LaneGuidanceService.Indication.REVERSE -> Icons.Filled.UTurnLeft
    LaneGuidanceService.Indication.THROUGH, LaneGuidanceService.Indication.NONE -> Icons.Filled.Straight
}

/** The posted limit as a road sign, with the car's own speed beside it (red once it is over). */
@Composable
private fun SpeedReadout(speedometer: Speedometer, modifier: Modifier = Modifier) {
    val limit = speedometer.limit
    val speed = speedometer.speed
    if (limit == null && speed == null) return
    // A road sign is a fixed object: its lettering does not grow with the text-size setting,
    // which would push three digits out of the ring.
    val density = LocalDensity.current
    fun fixed(dp: Int) = with(density) { dp.dp.toSp() }
    // The sign's number is in the local sign's units, which it does not show: they are spoken.
    val limitWords = speedometer.limitUnitWords
    Row(modifier, verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        if (limit != null) {
            if (speedometer.usSign) {
                // The US sign: black on white, in a rounded rectangle.
                Column(
                    Modifier.background(Color.White, RoundedCornerShape(8.dp)).border(2.dp, Color.Black, RoundedCornerShape(8.dp)).padding(horizontal = 8.dp, vertical = 4.dp)
                        .semantics(mergeDescendants = true) { contentDescription = "Speed limit $limit $limitWords" },
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    Text("SPEED", color = Color.Black, fontSize = fixed(9), lineHeight = fixed(10), fontWeight = FontWeight.Bold)
                    Text("LIMIT", color = Color.Black, fontSize = fixed(9), lineHeight = fixed(10), fontWeight = FontWeight.Bold)
                    Text("$limit", color = Color.Black, fontSize = fixed(24), lineHeight = fixed(26), fontWeight = FontWeight.Bold)
                }
            } else {
                // Everywhere else: a number in a red ring.
                Box(
                    Modifier.size(56.dp).background(Color.White, CircleShape).border(5.dp, Color(0xFFD32F2F), CircleShape)
                        .semantics(mergeDescendants = true) { contentDescription = "Speed limit $limit $limitWords" },
                    contentAlignment = Alignment.Center,
                ) { Text("$limit", color = Color.Black, fontSize = fixed(if (limit >= 100) 17 else 20), fontWeight = FontWeight.Bold) }
            }
        }
        if (speed != null) {
            // Judged in the rider's units, not against the sign's number, which may be in the other.
            val over = speedometer.over
            Column(
                // Over the limit is shown by a red outline as well as red digits, not by colour of text alone.
                Modifier.background(MaterialTheme.colorScheme.surface, RoundedCornerShape(12.dp))
                    .then(if (over) Modifier.border(2.dp, KovaRed, RoundedCornerShape(12.dp)) else Modifier).padding(horizontal = 10.dp, vertical = 5.dp)
                    .semantics(mergeDescendants = true) { contentDescription = "Your speed $speed ${speedometer.speedUnitWords}" + if (over) ", over the limit" else "" },
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Text("$speed", color = if (over) KovaRed else MaterialTheme.colorScheme.onSurface, fontSize = 22.sp, lineHeight = 24.sp, fontWeight = FontWeight.Bold)
                Text(speedometer.unit, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 10.sp, lineHeight = 11.sp)
            }
        }
    }
}

/**
 * The camera warning under the turn banner: what kind of camera, how far to its coverage, and
 * red once the car is inside it. One line, nothing to tap. Tolls get their own wording, and
 * never a speed to hold.
 */
@Composable
private fun CameraAlertBar(alert: SpeedCameraAlert, modifier: Modifier = Modifier) {
    val usesMiles = !Format.usesMetric()
    val title = alert.title
    val detail = alert.detail(usesMiles)
    Surface(
        modifier.fillMaxWidth().semantics(mergeDescendants = true) { contentDescription = "$title, $detail" },
        shape = RoundedCornerShape(16.dp),
        color = if (alert.level == SpeedCameraAlert.Level.IN_ZONE) KovaRed else Color(0xFFE07B00),
        contentColor = Color.White,
        shadowElevation = 6.dp,
    ) {
        Row(Modifier.padding(horizontal = 14.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(if (alert.camera.type.isToll) Icons.Default.Toll else Icons.Default.CameraAlt, null, modifier = Modifier.size(24.dp))
            Spacer(Modifier.width(10.dp))
            Column(Modifier.weight(1f)) {
                Text(title, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                Text(detail, style = MaterialTheme.typography.bodySmall, color = Color.White.copy(alpha = 0.85f))
            }
            // A toll enforces no speed, so it never carries one.
            alert.camera.formattedLimit(usesMiles)?.takeIf { !alert.camera.type.isToll }?.let { limit ->
                Text(
                    limit, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.Bold,
                    modifier = Modifier.background(Color.White.copy(alpha = 0.2f), CircleShape).padding(horizontal = 8.dp, vertical = 4.dp),
                )
            }
        }
    }
}
