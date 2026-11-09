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
fun AccountSheet(sync: SyncCoordinator, favoritesCount: Int, onDone: () -> Unit) {
    val account by sync.account.collectAsStateWithLifecycle()
    val status by sync.status.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    var confirmDelete by remember { mutableStateOf(false) }

    Column(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 20.dp, vertical = 8.dp)) {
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
        } else {
            Text(current.displayName ?: current.email ?: "Signed in", style = MaterialTheme.typography.titleMedium)
            current.email?.takeIf { current.displayName != null }?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant) }
            Spacer(Modifier.height(10.dp))
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    when (val s = status) {
                        SyncCoordinator.Status.Idle -> "Synced · $favoritesCount favorite${if (favoritesCount == 1) "" else "s"}"
                        SyncCoordinator.Status.Syncing -> "Syncing…"
                        is SyncCoordinator.Status.Error -> "Sync problem: ${s.message}"
                    },
                    style = MaterialTheme.typography.bodyMedium,
                    color = if (status is SyncCoordinator.Status.Error) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.weight(1f),
                )
                TextButton(onClick = { scope.launch { sync.sync() } }) { Text("Sync now") }
            }
            Spacer(Modifier.height(12.dp))
            OutlinedButton(onClick = { scope.launch { sync.signOut(); onDone() } }, modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(14.dp)) { Text("Sign out") }
            Spacer(Modifier.height(8.dp))
            TextButton(onClick = { confirmDelete = true }, colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)) { Text("Delete account") }
        }
        Spacer(Modifier.height(12.dp))
        HorizontalDivider()
        Row(Modifier.padding(top = 6.dp)) {
            TextButton(onClick = { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://kovamaps.com/privacy"))) }) { Text("Privacy") }
            TextButton(onClick = { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://kovamaps.com/terms"))) }) { Text("Terms") }
            TextButton(onClick = { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://kovamaps.com/support"))) }) { Text("Support") }
            Spacer(Modifier.width(4.dp))
        }
    }

    if (confirmDelete) {
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            title = { Text("Delete your account?") },
            text = { Text("This removes the account, your synced favorites and recents, and your traffic reports from the server. Places saved on this phone stay here.") },
            confirmButton = {
                TextButton(onClick = {
                    confirmDelete = false
                    scope.launch { runCatching { sync.deleteAccount() }.onSuccess { onDone() } }
                }, colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)) { Text("Delete") }
            },
            dismissButton = { TextButton(onClick = { confirmDelete = false }) { Text("Cancel") } },
        )
    }
}
