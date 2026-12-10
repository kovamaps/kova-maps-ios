package com.kovamaps.android.ui.remote

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Build
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Error
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.SystemUpdate
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.LifecycleStartEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteConfigService
import com.kovamaps.android.data.remote.RemoteMessage
import com.kovamaps.android.data.remote.RemoteState
import com.kovamaps.android.ui.theme.KovaOrange
import com.kovamaps.android.ui.theme.KovaRed
import kotlinx.coroutines.delay
import java.time.Duration
import java.time.Instant

/**
 * How far below the status bar Tower's banner and update nudge reach, gap included; zero when
 * neither is showing. Anything the hosted screen pins to the top of the map adds this as top
 * padding so it sits under the notices instead of behind them.
 */
val LocalTopNoticeInset = compositionLocalOf { 0.dp }

/**
 * Hosts the app under Kova Tower's controls. "Update required" and maintenance replace
 * [content] entirely, so nothing behind them can be reached; otherwise the announcement banner,
 * the "update available" nudge and one message card at a time sit on top of it.
 *
 * None of it shows while [navigating]: the screen a driver is steering by is not covered.
 */
@Composable
fun RemoteControlsHost(service: RemoteConfigService, navigating: Boolean, content: @Composable () -> Unit) {
    val state by service.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val now = rememberAnnouncementClock(state.config)

    when (state.gate(service.appVersion, navigating)) {
        RemoteState.Gate.UPDATE -> GateScreen(
            icon = Icons.Filled.SystemUpdate,
            title = "Update required",
            message = state.config.minimumVersion.message.ifBlank { "This version of Kova Maps is no longer supported. Update to keep going." },
            action = "Update",
            onAction = { openLink(context, state.config.storeUrl) },
        )
        RemoteState.Gate.MAINTENANCE -> {
            val refreshing by service.refreshing.collectAsStateWithLifecycle()
            GateScreen(
                icon = Icons.Filled.Build,
                title = "Down for maintenance",
                message = state.config.maintenance.message.ifBlank { "Kova Maps is getting some work done. Please try again in a little while." },
                action = "Try again",
                busy = refreshing,
                onAction = service::retry,
            )
        }
        null -> Box(Modifier.fillMaxSize()) {
            val announcement = state.liveAnnouncement(now, navigating)
            val nudge = state.showsUpdateNudge(service.appVersion, navigating)
            val notices = announcement != null || nudge
            val density = LocalDensity.current
            var noticesHeight by remember { mutableStateOf(0.dp) }
            CompositionLocalProvider(LocalTopNoticeInset provides if (notices) noticesHeight + NOTICE_GAP else 0.dp) {
                content()
            }
            if (notices) {
                // The end padding leaves the map's own buttons in the top corner reachable.
                Column(
                    Modifier.align(Alignment.TopCenter).statusBarsPadding().padding(start = 12.dp, end = 72.dp, top = 12.dp).widthIn(max = 520.dp)
                        .onSizeChanged { noticesHeight = with(density) { it.height.toDp() } },
                    verticalArrangement = Arrangement.spacedBy(NOTICE_GAP),
                ) {
                    announcement?.let { a ->
                        NoticeCard(
                            level = a.level,
                            title = a.title,
                            body = a.body,
                            link = a.url?.let { url -> "Learn more" to { openLink(context, url) } },
                            dismissLabel = "Dismiss announcement",
                            onDismiss = { service.dismissAnnouncement(a) },
                        )
                    }
                    if (nudge) {
                        NoticeCard(
                            level = RemoteConfig.Level.INFO,
                            icon = Icons.Filled.SystemUpdate,
                            title = "Update available",
                            body = state.config.latestVersion.message.ifBlank { "A newer version of Kova Maps is ready." },
                            link = "Update" to { openLink(context, state.config.storeUrl) },
                            dismissLabel = "Not now",
                            onDismiss = service::dismissUpdateNudge,
                        )
                    }
                }
            }
            if (!navigating) {
                state.pendingMessages.firstOrNull()?.let { message ->
                    key(message.id) {
                        MessageCard(message, onLink = { openLink(context, it) }, onGotIt = { service.markRead(message) })
                    }
                }
            }
        }
    }
}

private val NOTICE_GAP: Dp = 8.dp

/**
 * The time an announcement's window is judged against. A window opens and closes on its own,
 * with no new config arriving, so the clock is read again exactly when the next `starts_at` or
 * `ends_at` passes (a window shorter than any polling interval is still shown) and every time
 * the app comes back to the foreground (the time it held while away is stale).
 */
@Composable
private fun rememberAnnouncementClock(config: RemoteConfig): Instant {
    var now by remember { mutableStateOf(Instant.now()) }
    LifecycleStartEffect(Unit) {
        now = Instant.now()
        onStopOrDispose { }
    }
    LaunchedEffect(config, now) {
        val next = config.nextAnnouncementChange(now) ?: return@LaunchedEffect
        // In steps of a minute at most, so a clock that was set meanwhile is noticed too.
        val wait = Duration.between(Instant.now(), next).toMillis().coerceIn(0, 60_000)
        delay(wait)
        // Short of the boundary only by the rounding of the wait: call it reached, or the
        // window would open a recomposition late. Short by more, the clock moved: wait again.
        now = Instant.now().let { read -> if (read.isBefore(next) && Duration.between(read, next).toMillis() < 50) next else read }
    }
    return now
}

@Composable
private fun levelColor(level: RemoteConfig.Level): Color = when (level) {
    RemoteConfig.Level.INFO -> MaterialTheme.colorScheme.primary
    RemoteConfig.Level.WARNING -> KovaOrange
    RemoteConfig.Level.CRITICAL -> KovaRed
}

private fun levelIcon(level: RemoteConfig.Level): ImageVector = when (level) {
    RemoteConfig.Level.INFO -> Icons.Filled.Info
    RemoteConfig.Level.WARNING -> Icons.Filled.Warning
    RemoteConfig.Level.CRITICAL -> Icons.Filled.Error
}

private fun levelName(level: RemoteConfig.Level): String = when (level) {
    RemoteConfig.Level.INFO -> "Information"
    RemoteConfig.Level.WARNING -> "Warning"
    RemoteConfig.Level.CRITICAL -> "Important"
}

/** A full-screen stop: an icon, a title, Tower's message and one button. Back leaves the app. */
@Composable
private fun GateScreen(icon: ImageVector, title: String, message: String, action: String, busy: Boolean = false, onAction: () -> Unit) {
    Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background, contentColor = MaterialTheme.colorScheme.onSurface) {
        Column(
            Modifier.fillMaxSize().systemBarsPadding().verticalScroll(rememberScrollState()).padding(horizontal = 32.dp, vertical = 24.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.Center,
        ) {
            Box(Modifier.size(88.dp).background(MaterialTheme.colorScheme.primaryContainer, CircleShape), contentAlignment = Alignment.Center) {
                Icon(icon, contentDescription = null, tint = MaterialTheme.colorScheme.onPrimaryContainer, modifier = Modifier.size(40.dp))
            }
            Spacer(Modifier.height(24.dp))
            Text(title, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold, textAlign = TextAlign.Center, modifier = Modifier.semantics { heading() })
            Spacer(Modifier.height(10.dp))
            Text(message, style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center, modifier = Modifier.widthIn(max = 420.dp))
            Spacer(Modifier.height(28.dp))
            Button(onClick = onAction, enabled = !busy, shape = RoundedCornerShape(14.dp), modifier = Modifier.widthIn(max = 320.dp).fillMaxWidth().height(52.dp)) {
                if (busy) {
                    CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Spacer(Modifier.width(10.dp))
                }
                Text(action, style = MaterialTheme.typography.titleMedium)
            }
        }
    }
}

/** The announcement banner and the update nudge: a floating card in the level's colour. */
@Composable
private fun NoticeCard(
    level: RemoteConfig.Level,
    title: String,
    body: String,
    link: Pair<String, () -> Unit>?,
    dismissLabel: String,
    onDismiss: () -> Unit,
    icon: ImageVector = levelIcon(level),
) {
    val accent = levelColor(level)
    Surface(
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.surface,
        contentColor = MaterialTheme.colorScheme.onSurface,
        border = BorderStroke(1.dp, accent.copy(alpha = 0.55f)),
        shadowElevation = 6.dp,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(Modifier.fillMaxWidth().background(accent.copy(alpha = 0.12f)).padding(start = 14.dp, top = 12.dp, bottom = if (link == null) 12.dp else 2.dp), verticalAlignment = Alignment.Top) {
            Icon(icon, contentDescription = levelName(level), tint = accent, modifier = Modifier.padding(top = 1.dp).size(22.dp))
            Spacer(Modifier.width(10.dp))
            Column(Modifier.weight(1f)) {
                if (title.isNotBlank()) Text(title, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                if (body.isNotBlank()) Text(body, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                link?.let { (label, open) ->
                    // Pulled left so the label lines up with the text above it.
                    TextButton(onClick = open, contentPadding = androidx.compose.foundation.layout.PaddingValues(horizontal = 0.dp, vertical = 8.dp)) {
                        Text(label, fontWeight = FontWeight.SemiBold)
                    }
                }
            }
            IconButton(onClick = onDismiss, modifier = Modifier.padding(end = 2.dp).size(40.dp)) {
                Icon(Icons.Filled.Close, contentDescription = dismissLabel, tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(20.dp))
            }
        }
    }
}

/** One message from Tower. It stays until "Got it"; the back button counts as that too. */
@Composable
private fun MessageCard(message: RemoteMessage, onLink: (String) -> Unit, onGotIt: () -> Unit) {
    val accent = levelColor(message.level)
    Dialog(onDismissRequest = onGotIt, properties = DialogProperties(dismissOnClickOutside = false)) {
        Surface(
            shape = RoundedCornerShape(24.dp),
            color = MaterialTheme.colorScheme.surface,
            contentColor = MaterialTheme.colorScheme.onSurface,
            border = BorderStroke(1.dp, MaterialTheme.colorScheme.outline),
            modifier = Modifier.widthIn(max = 420.dp).fillMaxWidth(),
        ) {
            Column(Modifier.padding(24.dp)) {
                Box(Modifier.size(44.dp).background(accent.copy(alpha = 0.16f), CircleShape), contentAlignment = Alignment.Center) {
                    Icon(levelIcon(message.level), contentDescription = levelName(message.level), tint = accent, modifier = Modifier.size(24.dp))
                }
                Spacer(Modifier.height(16.dp))
                if (message.title.isNotBlank()) {
                    Text(message.title, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold, modifier = Modifier.semantics { heading() })
                    Spacer(Modifier.height(8.dp))
                }
                if (message.body.isNotBlank()) {
                    Text(
                        message.body,
                        style = MaterialTheme.typography.bodyLarge,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.heightIn(max = 320.dp).verticalScroll(rememberScrollState()),
                    )
                }
                message.url?.let { url ->
                    TextButton(onClick = { onLink(url) }, contentPadding = androidx.compose.foundation.layout.PaddingValues(horizontal = 0.dp, vertical = 8.dp)) {
                        Text("Learn more", fontWeight = FontWeight.SemiBold)
                    }
                }
                Spacer(Modifier.height(16.dp))
                Button(onClick = onGotIt, shape = RoundedCornerShape(14.dp), modifier = Modifier.fillMaxWidth().height(50.dp)) {
                    Text("Got it", style = MaterialTheme.typography.titleMedium)
                }
            }
        }
    }
}

/** Opens an already-validated http(s) link in the browser or the Play Store. */
private fun openLink(context: Context, url: String) {
    runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
}
