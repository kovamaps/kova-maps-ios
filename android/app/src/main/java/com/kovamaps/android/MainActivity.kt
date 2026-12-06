package com.kovamaps.android

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.runtime.getValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.ui.map.MapScreen
import com.kovamaps.android.ui.map.MapViewModel
import com.kovamaps.android.ui.remote.RemoteControlsHost
import com.kovamaps.android.ui.theme.KovaTheme
import com.kovamaps.android.data.sync.AuthCallback
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    private val viewModel: MapViewModel by viewModels()

    private val locationPermission = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { grants ->
        viewModel.onPermissionResult(grants.values.any { it })
    }

    private val notificationPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        val graph = (application as KovaApp).graph
        intentCaller = launchCaller()
        handleIntent(intent)
        setContent {
            KovaTheme {
                val navigation by viewModel.navigation.collectAsStateWithLifecycle()
                // Tower's update-required and maintenance screens replace everything inside.
                RemoteControlsHost(graph.remote, navigating = navigation != null) {
                    MapScreen(
                        viewModel = viewModel,
                        requestLocation = {
                            locationPermission.launch(arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION))
                        },
                    )
                }
            }
        }
        if (!graph.location.hasPermission) {
            locationPermission.launch(arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION))
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    /**
     * The app that sent the intent being handled, when Android vouches for that intent itself.
     * Set per intent: this activity is `singleTask`, so who first launched it says nothing about
     * a later intent delivered to it.
     */
    private var intentCaller: String? = null

    /** Who launched this activity with the intent it was created for, as far as Android vouches. */
    private fun launchCaller(): String? = runCatching {
        when {
            Build.VERSION.SDK_INT >= 35 -> initialCaller.`package`
            Build.VERSION.SDK_INT >= 34 -> launchedFromPackage
            else -> callingPackage
        }
    }.getOrNull()

    /** Android 15+: the caller of this very intent. */
    @androidx.annotation.RequiresApi(35)
    override fun onNewIntent(intent: Intent, caller: android.app.ComponentCaller) {
        newIntentCaller = runCatching { caller.`package` }.getOrNull()
        newIntentCallerKnown = true
        super.onNewIntent(intent, caller)
    }
    private var newIntentCaller: String? = null
    private var newIntentCallerKnown = false

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        // Before Android 15 a reused activity is not told who sent a new intent: no name.
        intentCaller = if (newIntentCallerKnown) newIntentCaller else null
        newIntentCallerKnown = false
        newIntentCaller = null
        handleIntent(intent)
    }

    override fun onStart() {
        super.onStart()
        viewModel.onAppVisible(true)
        (application as KovaApp).graph.remote.onForeground()
    }

    override fun onStop() {
        viewModel.onAppVisible(false)
        super.onStop()
    }

    override fun onResume() {
        super.onResume()
        lifecycleScope.launch { viewModel.sync.onForeground() }
    }

    /**
     * `geo:lat,lng?q=...`, `google.navigation:q=...`, shared text and the app's own shortcuts.
     * This is how "navigate to the Met with Kova" from Gemini or Assistant lands in the app.
     */
    private fun handleIntent(intent: Intent?) {
        intent ?: return
        val data = intent.data
        when {
            com.kovamaps.android.widget.WidgetDirectionsActivity.isForwarded(intent) -> {
                val id = data?.getQueryParameter("id")
                if (id != null) viewModel.openWidgetDirections(id, data.getQueryParameter("owner"))
            }
            // A sign-in coming back from the browser: exactly one of the two callback addresses.
            data != null && AuthCallback.parse(data.toString()) != null -> {
                val link = data.toString()
                val sync = (application as KovaApp).graph.sync
                lifecycleScope.launch { sync.completeSignIn(link) }
            }
            intent.action == Intent.ACTION_SEND && intent.type == "text/plain" -> {
                intent.getStringExtra(Intent.EXTRA_TEXT)?.takeIf { it.isNotBlank() }?.let { text ->
                    val parsed = Uri.parse(text.trim())
                    if (parsed.scheme == "geo" || parsed.scheme == "google.navigation") handleUri(parsed)
                    else viewModel.handleExternal(text.lineSequence().firstOrNull()?.take(200), null, navigate = false)
                }
            }
            data != null -> handleUri(data)
        }
        // Consumed: a rotation must not replay the deep link.
        intent.data = null
        intent.action = Intent.ACTION_MAIN
    }

    private fun handleUri(uri: Uri) {
        when (uri.scheme) {
            "kova" -> when (uri.host) {
                "directions", "place" -> {
                    val coordinate = parseLatLng("${uri.getQueryParameter("lat")},${uri.getQueryParameter("lng")}") ?: return
                    viewModel.handleExternal(
                        uri.getQueryParameter("name"),
                        coordinate,
                        navigate = false,
                        requestedBy = callerLabel(),
                        previewDirections = uri.host == "directions",
                    )
                }
                else -> viewModel.requestedPanel.value = uri.host
            }
            "geo" -> {
                val parsed = parseGeo(uri)
                viewModel.handleExternal(parsed.first, parsed.second, navigate = false)
            }
            "google.navigation" -> {
                val raw = uri.schemeSpecificPart.removePrefix("//")
                val params = raw.split('&').mapNotNull { it.split('=', limit = 2).takeIf { p -> p.size == 2 }?.let { p -> p[0] to Uri.decode(p[1]) } }.toMap()
                val q = params["q"]
                val coordinate = q?.let { parseLatLng(it) }
                // Another app asked for a drive; the map asks the person before starting it.
                viewModel.handleExternal(if (coordinate == null) q else null, coordinate, navigate = true, requestedBy = callerLabel())
            }
        }
    }

    /**
     * The app that sent the current intent, by its label, only when Android itself vouches for it
     * (Android 14+, when the sender shares its identity; or a caller waiting for a result). The
     * referrer is not used: the sender writes it and can claim to be any app. Shown in the
     * confirmation only; nothing is decided on it.
     */
    private fun callerLabel(): String? = runCatching {
        val pkg = intentCaller ?: return null
        if (pkg == packageName) return null
        val info = packageManager.getApplicationInfo(pkg, 0)
        packageManager.getApplicationLabel(info).toString().takeIf { it.isNotBlank() } ?: pkg
    }.getOrNull()

    companion object {
        /** `geo:40.7,-74?q=pizza` / `geo:0,0?q=40.7,-74(Label)` / `geo:0,0?q=Empire+State` */
        fun parseGeo(uri: Uri): Pair<String?, LatLng?> {
            val ssp = uri.schemeSpecificPart.removePrefix("//")
            val (coordsPart, queryPart) = ssp.split('?', limit = 2).let { it[0] to it.getOrNull(1) }
            val q = queryPart?.split('&')?.firstOrNull { it.startsWith("q=") }?.removePrefix("q=")?.let { Uri.decode(it) }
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
