package com.kovamaps.android

import android.content.Intent
import android.net.Uri
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.sync.AuthCallback
import com.kovamaps.android.widget.WidgetDirectionsActivity

/** What an intent delivered to the exported [MainActivity] asks for. Pure, so it can be tested. */
sealed interface IncomingIntent {
    /** A favorite tapped in Kova's own widget (proved by [WidgetDirectionsActivity.isForwarded]). */
    data class WidgetDirections(val id: String, val owner: String?) : IncomingIntent
    /** The browser coming back from sign-in to exactly one of the two callback addresses. */
    data class SignInCallback(val link: String) : IncomingIntent
    /** One of the app's own panels; any other `kova://` host is ignored. */
    data class Panel(val name: String) : IncomingIntent
    /**
     * A destination from another app. Nothing in it is acted on unasked: a drive or a directions
     * preview asks first, and a name with no coordinate is looked up only after a tap.
     */
    data class External(
        val query: String?,
        val coordinate: LatLng?,
        val navigate: Boolean,
        val previewDirections: Boolean = false,
    ) : IncomingIntent

    companion object {
        val PANELS = setOf("assistant", "favorites")
        private const val MAX_TEXT = 200

        fun route(intent: Intent?): IncomingIntent? {
            intent ?: return null
            // Reopened from Recents: Android hands back the intent the task started with. It
            // was handled then; acting on it again would replay another app's request.
            if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return null
            val data = intent.data
            val viewing = intent.action == Intent.ACTION_VIEW
            return when {
                WidgetDirectionsActivity.isForwarded(intent) ->
                    data?.getQueryParameter("id")?.let { WidgetDirections(it, data.getQueryParameter("owner")) }
                // Addresses are only taken from a VIEW; any other action carrying one is not ours.
                viewing && data != null && AuthCallback.parse(data.toString()) != null -> SignInCallback(data.toString())
                intent.action == Intent.ACTION_SEND && intent.type == "text/plain" -> {
                    val text = runCatching { intent.getStringExtra(Intent.EXTRA_TEXT) }.getOrNull()?.trim()?.takeIf { it.isNotBlank() }
                        ?: return null
                    val parsed = Uri.parse(text)
                    if (parsed.scheme == "geo" || parsed.scheme == "google.navigation") uri(parsed)
                    else External(text.lineSequence().first().take(MAX_TEXT), null, navigate = false)
                }
                viewing && data != null -> uri(data)
                else -> null
            }
        }

        private fun uri(uri: Uri): IncomingIntent? = when (uri.scheme) {
            "kova" -> when (uri.host) {
                "directions", "place" -> parseLatLng("${uri.getQueryParameter("lat")},${uri.getQueryParameter("lng")}")?.let {
                    External(uri.getQueryParameter("name")?.take(MAX_TEXT), it, navigate = false, previewDirections = uri.host == "directions")
                }
                in PANELS -> Panel(uri.host!!)
                else -> null
            }
            "geo" -> parseGeo(uri).let { (query, coordinate) ->
                if (query == null && coordinate == null) null else External(query?.take(MAX_TEXT), coordinate, navigate = false)
            }
            "google.navigation" -> {
                val raw = uri.schemeSpecificPart.removePrefix("//")
                val params = raw.split('&').mapNotNull { it.split('=', limit = 2).takeIf { p -> p.size == 2 }?.let { p -> p[0] to Uri.decode(p[1]) } }.toMap()
                val q = params["q"]?.takeIf { it.isNotBlank() }
                val coordinate = q?.let { parseLatLng(it) }
                if (q == null) null else External(if (coordinate == null) q.take(MAX_TEXT) else null, coordinate, navigate = true)
            }
            else -> null
        }

        /** `geo:40.7,-74?q=pizza` / `geo:0,0?q=40.7,-74(Label)` / `geo:0,0?q=Empire+State` */
        fun parseGeo(uri: Uri): Pair<String?, LatLng?> {
            val ssp = uri.schemeSpecificPart.removePrefix("//")
            val (coordsPart, queryPart) = ssp.split('?', limit = 2).let { it[0] to it.getOrNull(1) }
            val q = queryPart?.split('&')?.firstOrNull { it.startsWith("q=") }?.removePrefix("q=")?.let { Uri.decode(it.replace('+', ' ')) }
            var coordinate = parseLatLng(coordsPart.substringBefore(';'))
            if (coordinate != null && coordinate.latitude == 0.0 && coordinate.longitude == 0.0) coordinate = null
            var query = q
            if (q != null) {
                val label = Regex("""\((.*)\)""").find(q)?.groupValues?.get(1)
                val qCoordinate = parseLatLng(q.substringBefore('('))
                if (qCoordinate != null) { coordinate = qCoordinate; query = label }
            }
            return query?.takeIf { it.isNotBlank() } to coordinate
        }

        fun parseLatLng(text: String): LatLng? {
            val parts = text.trim().split(',')
            if (parts.size < 2) return null
            val lat = parts[0].trim().toDoubleOrNull() ?: return null
            val lng = parts[1].trim().substringBefore('(').trim().toDoubleOrNull() ?: return null
            if (lat !in -90.0..90.0 || lng !in -180.0..180.0) return null
            return LatLng(lat, lng)
        }
    }
}
