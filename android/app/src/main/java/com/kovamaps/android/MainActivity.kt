package com.kovamaps.android

import android.Manifest
import android.content.Intent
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
import com.kovamaps.android.ui.map.MapScreen
import com.kovamaps.android.ui.map.MapViewModel
import com.kovamaps.android.ui.remote.RemoteControlsHost
import com.kovamaps.android.ui.theme.KovaTheme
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
        // A recreated activity (rotation, process restore) gets its old intent again: handled once.
        if (savedInstanceState == null) handleIntent(intent)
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
     * `geo:lat,lng?q=...`, `google.navigation:q=...`, shared text and the app's own shortcuts
     * ([IncomingIntent.route]). This is how "navigate to the Met with Kova" from Gemini or
     * Assistant lands in the app; nothing from another app starts a drive or a billed lookup
     * without the person's tap.
     */
    private fun handleIntent(intent: Intent?) {
        intent ?: return
        when (val route = IncomingIntent.route(intent)) {
            is IncomingIntent.WidgetDirections -> viewModel.openWidgetDirections(route.id, route.owner)
            is IncomingIntent.SignInCallback -> {
                val sync = (application as KovaApp).graph.sync
                lifecycleScope.launch { sync.completeSignIn(route.link) }
            }
            is IncomingIntent.Panel -> viewModel.requestedPanel.value = route.name
            is IncomingIntent.External -> viewModel.handleExternal(
                route.query,
                route.coordinate,
                navigate = route.navigate,
                requestedBy = callerLabel(),
                previewDirections = route.previewDirections,
            )
            null -> Unit
        }
        // Consumed: a rotation must not replay the deep link.
        intent.data = null
        intent.action = Intent.ACTION_MAIN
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
}
