package com.kovamaps.android.ui.assistant

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.LocationOn
import androidx.compose.material.icons.outlined.LocationOn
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
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.kovamaps.android.data.gemini.KovaAssistant
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.ui.common.Chip
import kotlinx.coroutines.launch

/** Chat with Kova. Gemini answers with the app's own place and route data and can drive the map. */
@Composable
fun AssistantSheet(assistant: KovaAssistant, onOpenPlace: (Place) -> Unit) {
    val messages by assistant.messages.collectAsStateWithLifecycle()
    val busy by assistant.busy.collectAsStateWithLifecycle()
    val confirmations by assistant.confirmations.collectAsStateWithLifecycle()
    val useLocation by assistant.useLocation.collectAsStateWithLifecycle()
    var draft by rememberSaveable { mutableStateOf("") }
    val scope = rememberCoroutineScope()
    val listState = rememberLazyListState()

    LaunchedEffect(messages.size, messages.lastOrNull()?.text) {
        if (messages.isNotEmpty()) listState.animateScrollToItem(messages.size - 1)
    }

    fun send(text: String) {
        if (text.isBlank() || busy) return
        draft = ""
        scope.launch { assistant.send(text) }
    }

    Column(Modifier.fillMaxWidth().imePadding().navigationBarsPadding()) {
        Row(Modifier.padding(horizontal = 20.dp), verticalAlignment = Alignment.CenterVertically) {
            Text("✨", style = MaterialTheme.typography.titleLarge)
            Spacer(Modifier.width(8.dp))
            Column(Modifier.weight(1f)) {
                Text("Ask Kova", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                Text("Powered by Gemini", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (messages.isNotEmpty()) TextButton(onClick = assistant::reset) { Text("New chat") }
        }
        Spacer(Modifier.height(8.dp))
        if (messages.isEmpty()) {
            Text(
                "Try asking for a kind of place, how long it takes to get somewhere, or to save a spot. I'll use live Google data and show results on the map. Ask Kova uses no location unless you turn on Use my location below, and then only your area (about 11 km). A route starts from your exact location only after you tap Start on its card.",
                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = 20.dp),
            )
            Spacer(Modifier.height(10.dp))
            LazyRow(contentPadding = PaddingValues(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                items(
                    listOf(
                        "Best coffee near me that's open now",
                        "How long to drive to JFK right now?",
                        "Find a quiet park within walking distance",
                        "Cheap tacos nearby with good ratings",
                    ),
                ) { prompt -> Chip(prompt) { send(prompt) } }
            }
            Spacer(Modifier.height(12.dp))
        } else {
            LazyColumn(
                state = listState,
                modifier = Modifier.fillMaxWidth().heightIn(max = 420.dp),
                contentPadding = PaddingValues(horizontal = 16.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                items(messages, key = { it.id }) { message -> MessageBubble(message, onOpenPlace) }
            }
        }
        // What Kova was not allowed to do unasked, named by the app, one card per destination:
        // only Start runs it.
        confirmations.forEach { offer ->
            androidx.compose.runtime.key(offer.id) {
                ConfirmationCard(offer, busy, onConfirm = { scope.launch { assistant.accept(offer) } }, onCancel = { assistant.dismiss(offer) })
            }
        }
        // Off until the person turns it on; while on it says so, filled and with a pin.
        Row(Modifier.padding(start = 16.dp, end = 16.dp, top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            androidx.compose.material3.FilterChip(
                selected = useLocation,
                onClick = { assistant.setUseLocation(!useLocation) },
                label = { Text(if (useLocation) "Using my location" else "Use my location") },
                leadingIcon = {
                    Icon(
                        if (useLocation) Icons.Filled.LocationOn else Icons.Outlined.LocationOn,
                        contentDescription = null,
                        modifier = Modifier.size(androidx.compose.material3.FilterChipDefaults.IconSize),
                    )
                },
                modifier = Modifier.semantics { stateDescription = if (useLocation) "On: nearby searches use your approximate area" else "Off: no location is shared" },
            )
            if (useLocation) {
                Spacer(Modifier.width(8.dp))
                Text("Area only, about 11 km", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        Row(Modifier.padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            TextField(
                value = draft,
                onValueChange = { draft = it },
                modifier = Modifier.weight(1f),
                placeholder = { Text("Ask about places, routes, traffic…") },
                singleLine = true,
                shape = RoundedCornerShape(22.dp),
                colors = TextFieldDefaults.colors(
                    focusedIndicatorColor = Color.Transparent,
                    unfocusedIndicatorColor = Color.Transparent,
                    focusedContainerColor = MaterialTheme.colorScheme.surfaceVariant,
                    unfocusedContainerColor = MaterialTheme.colorScheme.surfaceVariant,
                ),
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                keyboardActions = KeyboardActions(onSend = { send(draft) }),
            )
            Spacer(Modifier.width(8.dp))
            IconButton(onClick = { send(draft) }, enabled = draft.isNotBlank() && !busy, modifier = Modifier.size(48.dp).background(MaterialTheme.colorScheme.primary, CircleShape)) {
                if (busy) CircularProgressIndicator(Modifier.size(20.dp), color = Color.White, strokeWidth = 2.dp)
                else Icon(Icons.AutoMirrored.Filled.Send, "Send", tint = Color.White)
            }
        }
    }
}

/** The app's own card for an action Kova may not take unasked: [KovaAssistant.Confirmation.question], Cancel and Start. */
@Composable
private fun ConfirmationCard(offer: KovaAssistant.Confirmation, busy: Boolean, onConfirm: () -> Unit, onCancel: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.secondaryContainer,
        contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
    ) {
        Column(Modifier.padding(14.dp)) {
            Text(offer.question, style = MaterialTheme.typography.bodyLarge)
            Spacer(Modifier.height(8.dp))
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End, verticalAlignment = Alignment.CenterVertically) {
                TextButton(onClick = onCancel) { Text("Cancel") }
                Spacer(Modifier.width(8.dp))
                androidx.compose.material3.Button(onClick = onConfirm, enabled = !busy) { Text(offer.confirm) }
            }
        }
    }
}

@Composable
private fun MessageBubble(message: KovaAssistant.Message, onOpenPlace: (Place) -> Unit) {
    Column(Modifier.fillMaxWidth(), horizontalAlignment = if (message.fromUser) Alignment.End else Alignment.Start) {
        Surface(
            shape = RoundedCornerShape(18.dp),
            color = if (message.fromUser) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surfaceVariant,
            contentColor = if (message.fromUser) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSurface,
            modifier = Modifier.widthIn(max = 320.dp),
        ) {
            Box(Modifier.padding(horizontal = 14.dp, vertical = 10.dp)) {
                if (message.pending) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                else Text(message.text, style = MaterialTheme.typography.bodyLarge)
            }
        }
        if (message.places.isNotEmpty()) {
            Spacer(Modifier.height(6.dp))
            LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                items(message.places, key = { it.id }) { place ->
                    Surface(onClick = { onOpenPlace(place) }, shape = RoundedCornerShape(12.dp), color = MaterialTheme.colorScheme.surface, border = androidx.compose.foundation.BorderStroke(1.dp, MaterialTheme.colorScheme.outline)) {
                        Column(Modifier.padding(10.dp).widthIn(max = 180.dp)) {
                            Text(place.name, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis)
                            val meta = listOfNotNull(place.rating?.let { "★ $it" }, place.category).joinToString(" · ")
                            if (meta.isNotEmpty()) Text(meta, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                        }
                    }
                }
            }
        }
    }
}
