package com.kovamaps.android.widget

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.GlanceTheme
import androidx.glance.action.clickable
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.GlanceAppWidgetManager
import androidx.glance.appwidget.GlanceAppWidgetReceiver
import androidx.glance.appwidget.action.actionStartActivity
import androidx.glance.appwidget.cornerRadius
import androidx.glance.appwidget.provideContent
import androidx.glance.appwidget.updateAll
import androidx.glance.background
import androidx.glance.layout.Alignment
import androidx.glance.layout.Box
import androidx.glance.layout.Column
import androidx.glance.layout.Row
import androidx.glance.layout.Spacer
import androidx.glance.layout.fillMaxSize
import androidx.glance.layout.fillMaxWidth
import androidx.glance.layout.height
import androidx.glance.layout.padding
import androidx.glance.layout.width
import androidx.glance.text.FontWeight
import androidx.glance.text.Text
import androidx.glance.text.TextStyle
import androidx.glance.unit.ColorProvider
import com.kovamaps.android.KovaApp
import com.kovamaps.android.MainActivity
import com.kovamaps.android.data.model.FavoritePlace
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue

/** Home-screen widget: up to four favorites (tap for directions) and an Ask Kova button. */
class FavoritesWidget : GlanceAppWidget() {
    override suspend fun provideGlance(context: Context, id: GlanceId) {
        val store = (context.applicationContext as KovaApp).graph.store
        // Read inside the composition, not captured once: Glance keeps a running session and
        // recomposes it rather than calling this again, so a list captured here would stay on
        // the home screen after its account signed out. Until the app knows whose session it
        // holds, nothing is shown.
        provideContent {
            val loaded by store.loaded.collectAsState()
            val favorites by store.favorites.collectAsState()
            val owner by store.owner.collectAsState()
            val snapshot = store.snapshot()?.takeIf { loaded && it.owner == owner && it.favorites == favorites }
            GlanceTheme { Content(context, snapshot?.favorites.orEmpty().take(4), snapshot?.owner) }
        }
    }

    @Composable
    private fun Content(context: Context, favorites: List<FavoritePlace>, owner: String?) {
        val blue = ColorProvider(Color(0xFF0A84FF))
        Column(
            GlanceModifier.fillMaxSize().background(GlanceTheme.colors.widgetBackground).cornerRadius(24.dp).padding(14.dp),
        ) {
            Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text("Kova Maps", style = TextStyle(fontWeight = FontWeight.Bold, fontSize = 15.sp, color = GlanceTheme.colors.onSurface), modifier = GlanceModifier.defaultWeight())
                Box(
                    GlanceModifier.background(blue).cornerRadius(14.dp).padding(horizontal = 10.dp, vertical = 5.dp)
                        .clickable(actionStartActivity(link(context, "kova://assistant"))),
                ) { Text("✨ Ask Kova", style = TextStyle(color = ColorProvider(Color.White), fontSize = 12.sp, fontWeight = FontWeight.Medium)) }
            }
            Spacer(GlanceModifier.height(10.dp))
            if (favorites.isEmpty()) {
                Text("Save places with the heart and they'll appear here.", style = TextStyle(fontSize = 13.sp, color = GlanceTheme.colors.onSurfaceVariant))
            } else {
                Row(GlanceModifier.fillMaxWidth()) {
                    favorites.forEachIndexed { i, f ->
                        if (i > 0) Spacer(GlanceModifier.width(8.dp))
                        Column(
                            GlanceModifier.defaultWeight().background(GlanceTheme.colors.secondaryContainer).cornerRadius(16.dp).padding(8.dp)
                                .clickable(actionStartActivity(WidgetDirectionsActivity.intent(context, f.id, owner))),
                            horizontalAlignment = Alignment.CenterHorizontally,
                        ) {
                            Text(f.emoji ?: "❤️", style = TextStyle(fontSize = 20.sp))
                            Text(f.displayTitle, maxLines = 1, style = TextStyle(fontSize = 12.sp, color = GlanceTheme.colors.onSecondaryContainer))
                        }
                    }
                }
            }
        }
    }

    private fun link(context: Context, uri: String) =
        Intent(Intent.ACTION_VIEW, Uri.parse(uri), context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    companion object {
        suspend fun refresh(context: Context) {
            if (GlanceAppWidgetManager(context).getGlanceIds(FavoritesWidget::class.java).isNotEmpty()) FavoritesWidget().updateAll(context)
        }
    }
}

class FavoritesWidgetReceiver : GlanceAppWidgetReceiver() {
    override val glanceAppWidget: GlanceAppWidget = FavoritesWidget()
}
