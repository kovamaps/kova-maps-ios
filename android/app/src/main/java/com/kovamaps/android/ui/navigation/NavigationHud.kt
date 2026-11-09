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
import com.kovamaps.android.ui.common.Format
import com.kovamaps.android.ui.directions.maneuverIcon
import com.kovamaps.android.ui.map.NavigationState
import com.kovamaps.android.ui.theme.KovaRed

/** The driving screen: next turn up top, ETA strip at the bottom, map in between. */
@Composable
fun NavigationHud(state: NavigationState, onEnd: () -> Unit, onMute: () -> Unit, onReport: () -> Unit, onSearchAlong: () -> Unit = {}) {
    val progress = state.progress
    Box(Modifier.fillMaxSize()) {
        Surface(
            Modifier.statusBarsPadding().padding(12.dp).fillMaxWidth(),
            shape = RoundedCornerShape(20.dp),
            color = Color(0xFF0F7A3A),
            contentColor = Color.White,
            shadowElevation = 8.dp,
        ) {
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
        }

        Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth()) {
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

@Suppress("unused")
private fun Modifier.placeholder() = this.background(Color.Transparent)
