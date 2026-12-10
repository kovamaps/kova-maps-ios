package com.kovamaps.android.ui.account

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.kovamaps.android.data.sync.SyncCoordinator
import kotlinx.coroutines.launch

@Composable
fun AccountSheet(sync: SyncCoordinator, favoritesCount: Int, onDone: () -> Unit, settings: com.kovamaps.android.data.store.SettingsRepository) {
    val prefs by settings.settings.collectAsStateWithLifecycle()
    val account by sync.account.collectAsStateWithLifecycle()
    val status by sync.status.collectAsStateWithLifecycle()
    val guestPlaces by sync.guestPlaces.collectAsStateWithLifecycle()
    val earlierPlaces by sync.earlierPlaces.collectAsStateWithLifecycle()
    val unreadablePlaces by sync.unreadablePlaces.collectAsStateWithLifecycle()
    val epoch by sync.accountEpoch.collectAsStateWithLifecycle()
    val generation by sync.sessionGeneration.collectAsStateWithLifecycle()
    val placesLoaded by sync.placesLoaded.collectAsStateWithLifecycle()
    val placesTarget = if (placesLoaded) sync.placesTarget(account?.id)?.takeIf { it.epoch == epoch && it.generation == generation } else null
    var discardUnreadable by remember { mutableStateOf<SyncCoordinator.PlacesTarget?>(null) }
    /** The owner and sign-in shown when "Delete them" was tapped; null while the dialog is closed. */
    var discardEarlier by remember { mutableStateOf<SyncCoordinator.PlacesTarget?>(null) }
    var placesNotice by remember { mutableStateOf<String?>(null) }
    var importing by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    /** The session the person is being asked to delete; null while the dialog is closed. */
    var confirmDelete by remember { mutableStateOf<com.kovamaps.android.data.sync.AuthSession?>(null) }
    /** Changes that would be lost by signing out now, and whose; the person is asked first. */
    var unsynced by remember { mutableStateOf<SyncCoordinator.SignOutResult.Unsynced?>(null) }
    var deleteError by remember { mutableStateOf<String?>(null) }
    var signingOut by remember { mutableStateOf(false) }

    fun changePlaces(action: suspend () -> Unit) {
        importing = true
        scope.launch {
            try {
                action()
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                deleteError = com.kovamaps.android.data.net.SafeErrors.text(e, "Couldn't update the saved places.")
            } finally {
                importing = false
            }
        }
    }

    discardUnreadable?.takeIf { it == placesTarget && sync.hasUnreadablePlaces(it) }?.let { target ->
        AlertDialog(
            onDismissRequest = { discardUnreadable = null },
            title = { Text("Discard unreadable data?") },
            text = { Text("This permanently removes the unreadable copies from this device.") },
            confirmButton = {
                TextButton(onClick = {
                    discardUnreadable = null
                    changePlaces {
                        if (!sync.discardUnreadablePlaces(target)) {
                            placesNotice = "Nothing was discarded because the account changed. Try again."
                        }
                    }
                }) { Text("Discard") }
            },
            dismissButton = { TextButton(onClick = { discardUnreadable = null }) { Text("Cancel") } },
        )
    }

    discardEarlier?.let { target ->
        AlertDialog(
            onDismissRequest = { discardEarlier = null },
            title = { Text("Delete set-aside places?") },
            text = { Text("This permanently removes the places from an earlier version of Kova from this phone.") },
            confirmButton = {
                TextButton(onClick = {
                    discardEarlier = null
                    changePlaces {
                        if (!sync.discardEarlierPlaces(target)) placesNotice = "Nothing was deleted because the account changed. Try again."
                    }
                }) { Text("Delete") }
            },
            dismissButton = { TextButton(onClick = { discardEarlier = null }) { Text("Cancel") } },
        )
    }

    Column(Modifier.fillMaxWidth().navigationBarsPadding().verticalScroll(androidx.compose.foundation.rememberScrollState()).padding(horizontal = 20.dp, vertical = 8.dp)) {
        Text("Account", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
        Spacer(Modifier.height(6.dp))
        val current = account
        if (current == null) {
            Text(
                if (sync.isConfigured) "Sign in to keep your favorites and recents in sync with the Kova Maps iPhone app and app.kovamaps.com."
                else "Accounts are switched off in this build (no Supabase keys in local.properties).",
                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(16.dp))
            Button(onClick = { scope.launch { sync.signInWithGoogle() } }, enabled = sync.isConfigured, modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(14.dp)) {
                Text("Continue with Google")
            }
            (status as? SyncCoordinator.Status.Error)?.let { error ->
                Spacer(Modifier.height(8.dp))
                Text(error.message, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
            }
        } else {
            Text(current.displayName ?: current.email ?: "Signed in", style = MaterialTheme.typography.titleMedium)
            current.email?.takeIf { current.displayName != null }?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant) }
            Spacer(Modifier.height(10.dp))
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    if (sync.accountUnconfirmed) "Offline · changes sync when you're back online" else when (val s = status) {
                        SyncCoordinator.Status.Idle -> "Synced · $favoritesCount favorite${if (favoritesCount == 1) "" else "s"}"
                        SyncCoordinator.Status.Syncing -> "Syncing…"
                        is SyncCoordinator.Status.Error -> "Sync problem: ${s.message}"
                    },
                    style = MaterialTheme.typography.bodyMedium,
                    color = if (status is SyncCoordinator.Status.Error) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.weight(1f),
                )
                TextButton(onClick = { sync.requestSync() }) { Text("Sync now") }
            }
            // Places saved while signed out stay this phone's own until the person moves them.
            if (guestPlaces > 0) {
                Spacer(Modifier.height(8.dp))
                Text(
                    "$guestPlaces place${if (guestPlaces == 1) " was" else "s were"} saved on this phone while signed out.",
                    style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                TextButton(onClick = { changePlaces { sync.importGuestPlaces(placesTarget) } }, enabled = !importing && placesTarget != null) {
                    Text("Add them to this account")
                }
            }
            Spacer(Modifier.height(12.dp))
            // Signing out waits for a push already on its way. It finishes whether or not this
            // sheet is still open, so the button only has to say that it was heard.
            OutlinedButton(
                onClick = {
                    val target = sync.signOutTarget()
                    signingOut = true
                    scope.launch {
                        val result = try { sync.signOut(target) } catch (e: Exception) {
                            deleteError = com.kovamaps.android.data.net.SafeErrors.text(e, "Couldn't sign out. Try again.")
                            return@launch
                        } finally { signingOut = false }
                        when (result) {
                            is SyncCoordinator.SignOutResult.Unsynced -> unsynced = result
                            SyncCoordinator.SignOutResult.Done -> onDone()
                            SyncCoordinator.SignOutResult.Stale -> deleteError = "The signed-in session changed. Try again."
                        }
                    }
                },
                enabled = !signingOut, modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(14.dp),
            ) { Text(if (signingOut) "Signing out…" else "Sign out") }
            Spacer(Modifier.height(8.dp))
            if (!sync.accountUnconfirmed) TextButton(onClick = { deleteError = null; confirmDelete = sync.confirmationTarget() }, colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)) { Text("Delete account") }
        }
        deleteError?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error) }
        if (unreadablePlaces > 0 && placesTarget != null && sync.hasUnreadablePlaces(placesTarget)) {
            Spacer(Modifier.height(12.dp))
            Text(
                "Some saved places on this device couldn't be opened. Kova kept the unreadable data apart from your places.",
                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.error,
            )
            Row {
                TextButton(onClick = {
                    val target = placesTarget
                    placesNotice = null
                    changePlaces {
                        val restored = sync.retryUnreadablePlaces(target)
                        if (sync.unreadablePlaces.value > 0) {
                            placesNotice = if (restored > 0) "Some data was restored. The rest still can't be opened."
                                else "The data still can't be opened."
                        }
                    }
                }, enabled = !importing) {
                    Text("Try again")
                }
                TextButton(onClick = { discardUnreadable = placesTarget }, enabled = !importing) {
                    Text("Discard unreadable data")
                }
            }
        }
        placesNotice?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant) }
        // What an earlier version left on this phone that no account could be shown to own:
        // only the person holding the phone decides where it goes.
        if (earlierPlaces > 0) {
            Spacer(Modifier.height(12.dp))
            Text(
                earlierPlacesPrompt(earlierPlaces, current),
                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Row {
                TextButton(onClick = { changePlaces { sync.recoverEarlierPlaces(placesTarget) } }, enabled = !importing && placesTarget != null) {
                    Text(if (current == null) "Add to this phone's places" else "Add to this account")
                }
                TextButton(onClick = { discardEarlier = placesTarget }, enabled = !importing && placesTarget != null) { Text("Delete them") }
            }
        }
        Spacer(Modifier.height(16.dp))
        HorizontalDivider()
        Spacer(Modifier.height(12.dp))
        Text("Settings", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
        Spacer(Modifier.height(6.dp))
        Text("Distance units", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Row(horizontalArrangement = androidx.compose.foundation.layout.Arrangement.spacedBy(8.dp), modifier = Modifier.padding(vertical = 6.dp)) {
            com.kovamaps.android.data.store.Units.entries.forEach { u ->
                com.kovamaps.android.ui.common.Chip(
                    when (u) { com.kovamaps.android.data.store.Units.AUTO -> "Automatic"; com.kovamaps.android.data.store.Units.IMPERIAL -> "Miles"; com.kovamaps.android.data.store.Units.METRIC -> "Kilometers" },
                    selected = prefs.units == u,
                ) { settings.update { it.copy(units = u) } }
            }
        }
        Text("Preferred travel mode", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Row(horizontalArrangement = androidx.compose.foundation.layout.Arrangement.spacedBy(8.dp), modifier = Modifier.padding(vertical = 6.dp)) {
            com.kovamaps.android.data.model.TravelMode.entries.forEach { m ->
                com.kovamaps.android.ui.common.Chip(m.label, selected = prefs.defaultMode == m.name) { settings.update { it.copy(defaultMode = m.name) } }
            }
        }
        SettingSwitch("Voice guidance", "Speak turns during navigation", prefs.voiceGuidance) { v -> settings.update { it.copy(voiceGuidance = v) } }
        SettingSwitch("Camera alerts", "Speed, red-light and toll cameras on a drive", prefs.cameraAlerts) { v -> settings.update { it.copy(cameraAlerts = v) } }
        SettingSwitch("Avoid tolls", null, prefs.avoidTolls) { v -> settings.update { it.copy(avoidTolls = v) } }
        SettingSwitch("Avoid highways", null, prefs.avoidHighways) { v -> settings.update { it.copy(avoidHighways = v) } }
        SettingSwitch("Avoid ferries", null, prefs.avoidFerries) { v -> settings.update { it.copy(avoidFerries = v) } }
        SettingSwitch("Show traffic on the map", null, prefs.showTraffic) { v -> settings.update { it.copy(showTraffic = v) } }
        Text("Privacy & Data", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(top = 10.dp))
        SettingSwitch(
            "Share install count",
            "Sends a random ID with the app and Android version and your phone's UTC offset (not your time zone or location) when the app opens or comes back on screen, at most once an hour, and your account ID if you're signed in, so Kova can count installs and the hours they're used. Turning it off also stops the app from sending that ID with searches, directions and Ask Kova.",
            prefs.shareInstallCount,
        ) { v -> settings.update { it.copy(shareInstallCount = v) } }
        Spacer(Modifier.height(8.dp))
        HorizontalDivider()
        Text("About", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold, modifier = Modifier.padding(top = 16.dp, bottom = 4.dp))
        AboutRow("Version", com.kovamaps.android.BuildConfig.VERSION_NAME)
        AboutRow("Build", com.kovamaps.android.BuildConfig.VERSION_CODE.toString())
        Row(Modifier.padding(top = 2.dp)) {
            TextButton(onClick = { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://kovamaps.com/privacy"))) }) { Text("Privacy") }
            TextButton(onClick = { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://kovamaps.com/terms"))) }) { Text("Terms") }
            TextButton(onClick = { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://kovamaps.com/support"))) }) { Text("Support") }
            Spacer(Modifier.width(4.dp))
        }
    }

    unsynced?.let { asked ->
        val n = asked.count
        val changes = if (n > 0) "$n change${if (n == 1) " hasn't" else "s haven't"} reached your account yet. Signing out now removes ${if (n == 1) "it" else "them"} from this phone for good. Connect to the internet and try again to keep ${if (n == 1) "it" else "them"}." else null
        val unreadable = if (asked.unreadable > 0) "Some of your places on this phone were set aside because they couldn't be opened, and they may include changes that never synced. Signing out deletes them for good. Use Try again first to recover them." else null
        AlertDialog(
            onDismissRequest = { unsynced = null },
            title = { Text("Sign out without syncing?") },
            text = { Text(listOfNotNull(changes, unreadable).joinToString("\n\n")) },
            confirmButton = {
                TextButton(onClick = {
                    unsynced = null
                    signingOut = true
                    scope.launch {
                        val result = try { sync.signOut(asked.target, confirmed = asked) } catch (e: Exception) {
                            deleteError = com.kovamaps.android.data.net.SafeErrors.text(e, "Couldn't sign out. Try again.")
                            return@launch
                        } finally { signingOut = false }
                        when (result) {
                            is SyncCoordinator.SignOutResult.Unsynced -> unsynced = result
                            SyncCoordinator.SignOutResult.Done -> onDone()
                            SyncCoordinator.SignOutResult.Stale -> deleteError = "The signed-in session changed. Try again."
                        }
                    }
                }, colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)) { Text("Sign out anyway") }
            },
            dismissButton = { TextButton(onClick = { unsynced = null }) { Text("Stay signed in") } },
        )
    }

    confirmDelete?.let { target ->
        AlertDialog(
            onDismissRequest = { confirmDelete = null },
            title = { Text("Delete ${target.account.email ?: "your account"}?") },
            text = { Text("This removes the account, your synced favorites and recents, and your traffic reports from the server, and the account's places from this phone. Places saved while signed out stay here.") },
            confirmButton = {
                TextButton(onClick = {
                    confirmDelete = null
                    deleteError = null
                    scope.launch {
                        runCatching { sync.deleteAccount(target) }
                            .onSuccess { onDone() }
                            .onFailure { deleteError = "Couldn't delete the account: ${com.kovamaps.android.data.net.SafeErrors.text(it, "try again")}" }
                    }
                }, colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)) { Text("Delete") }
            },
            dismissButton = { TextButton(onClick = { confirmDelete = null }) { Text("Cancel") } },
        )
    }
}

/**
 * What the person is told about places an earlier version left on this phone, and where adding
 * them puts them: into the account signed in right now ([account]), which then syncs them to
 * every device signed in to it, or into this phone's own places when no one is signed in.
 */
internal fun earlierPlacesPrompt(count: Int, account: com.kovamaps.android.data.sync.Account?): String {
    val places = "$count place${if (count == 1) "" else "s"} from an earlier version of Kova ${if (count == 1) "is" else "are"} set aside on this phone. ${if (count == 1) "It" else "They"} may have been saved by someone else who used it."
    val them = if (count == 1) "it" else "them"
    val who = account?.email?.takeIf { it.isNotBlank() } ?: account?.displayName?.takeIf { it.isNotBlank() }
    return if (account == null) "$places Adding $them puts $them in this phone's places only, not in any account."
    else "$places Adding $them puts $them in the account you're signed in to now${who?.let { " ($it)" }.orEmpty()} and syncs $them to every device signed in to it."
}

@Composable
private fun AboutRow(label: String, value: String) {
    Row(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
        Text(label, style = MaterialTheme.typography.bodyLarge, modifier = Modifier.weight(1f))
        Text(value, style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun SettingSwitch(title: String, subtitle: String?, checked: Boolean, onChange: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth().padding(vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyLarge)
            subtitle?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant) }
        }
        androidx.compose.material3.Switch(checked = checked, onCheckedChange = onChange)
    }
}
