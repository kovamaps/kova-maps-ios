package com.kovamaps.android.data

import android.content.Context
import com.kovamaps.android.BuildConfig
import com.kovamaps.android.data.gemini.GeminiClient
import com.kovamaps.android.data.gemini.KovaAssistant
import com.kovamaps.android.data.location.LocationRepository
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.remote.ClientCheckIn
import com.kovamaps.android.data.remote.PrefsRemoteStorage
import com.kovamaps.android.data.remote.RemoteConfigService
import com.kovamaps.android.data.remote.SupabaseRemoteTransport
import com.kovamaps.android.data.reports.TrafficReportsRepository
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.data.routes.RoutesService
import com.kovamaps.android.data.store.LocalStore
import com.kovamaps.android.data.sync.SupabaseBackend
import com.kovamaps.android.data.sync.SyncCoordinator
import com.kovamaps.android.data.weather.WeatherService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob

/**
 * Hand-wired dependency graph. The app is small enough that a DI framework would be more
 * ceremony than code; everything long-lived is built once here and handed down.
 */
class AppGraph(context: Context) {
    // Services are built on first use so app start only pays for what the first screen needs.
    private val context = context.applicationContext
    val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    /**
     * Every billed Google Places request asks this first: off in debug builds, on emulators and
     * in tests; Tower's switch; per-device daily budgets; a pause after a 429.
     */
    val googleGate: com.kovamaps.android.data.net.GoogleCallGate by lazy {
        com.kovamaps.android.data.net.GoogleCallGate(
            com.kovamaps.android.data.net.GoogleCallGate.PrefsStore(context),
            com.kovamaps.android.data.net.GoogleCallGate.Environment.current(context, BuildConfig.DEBUG, BuildConfig.KOVA_ENABLE_GOOGLE),
            // While Google is in use, Tower's switches are never more than 15 minutes old.
            onUse = { remote.refreshIfOlderThan(TOWER_MAX_AGE_MS) },
        )
    }
    val config = AppConfig(
        mapsApiKey = BuildConfig.MAPS_API_KEY,
        geminiApiKey = BuildConfig.GEMINI_API_KEY,
        supabaseUrl = BuildConfig.SUPABASE_URL,
        supabaseAnonKey = BuildConfig.SUPABASE_ANON_KEY,
    )
    /** Where place photos come from: Kova's shared photo cache first, Google directly as the fallback. */
    val placePhotos by lazy {
        com.kovamaps.android.data.places.PlacePhotos(
            SupabaseBackend.projectUrl(config.supabaseUrl), config.supabaseAnonKey, config.mapsApiKey,
            cacheAllowed = { RemoteFlags.config.googleSpend.photoCache },
        )
    }
    val http: Http by lazy { Http(context, googleGate, placePhotos) }
    val places by lazy { PlacesService(http, config.mapsApiKey, java.io.File(context.cacheDir, "places"), placePhotos) }
    val routes by lazy { RoutesService(http, config.mapsApiKey) }
    val weather by lazy { WeatherService(http) }
    val location by lazy { LocationRepository(context) }
    val store by lazy { LocalStore(context, appScope) }
    val settings by lazy { com.kovamaps.android.data.store.SettingsRepository(context, appScope) }
    val backend by lazy { SupabaseBackend(config) }
    val sync by lazy { SyncCoordinator(store, backend, appScope) }
    val reports by lazy { TrafficReportsRepository(backend) }
    /** Kova Tower's app controls. Created at app start so the cached switches apply before anything runs. */
    val remote: RemoteConfigService by lazy {
        RemoteConfigService(
            transport = SupabaseRemoteTransport({ http }, { backend }, config),
            storage = PrefsRemoteStorage(context),
            scope = appScope,
            appVersion = BuildConfig.VERSION_NAME,
            build = BuildConfig.VERSION_CODE.toString(),
            osVersion = "Android ${android.os.Build.VERSION.RELEASE}",
            channel = ClientCheckIn.channel(BuildConfig.DEBUG),
            elapsedMillis = android.os.SystemClock::elapsedRealtime,
        )
    }
    val gemini by lazy { GeminiClient(http, config.geminiApiKey) }
    val assistant by lazy { KovaAssistant(gemini, places, routes, store) }

    /** Kova's published lane tiles, one copy in memory for the phone's trip and the car's. */
    private val laneTiles by lazy { com.kovamaps.android.data.lanes.LaneTiles(http) }

    /**
     * Speed limits and lane guidance for one trip surface. The phone and the car each take their
     * own, on their own main-thread scope; what they learn is shared through the disk caches.
     */
    fun driveGuidance(scope: CoroutineScope): com.kovamaps.android.data.navigation.DriveGuidance {
        val cache = java.io.File(context.cacheDir, "guidance")
        return com.kovamaps.android.data.navigation.DriveGuidance(
            scope,
            com.kovamaps.android.data.speed.SpeedLimitService(
                scope, http, cache, BuildConfig.MAPBOX_ACCESS_TOKEN,
                SupabaseBackend.projectUrl(config.supabaseUrl), config.supabaseAnonKey,
                allowed = { RemoteFlags.allows(RemoteConfig.Feature.SPEED_LIMITS) },
            ),
            com.kovamaps.android.data.lanes.LaneGuidanceService(scope, http, cache, BuildConfig.MAPBOX_ACCESS_TOKEN, tiles = laneTiles),
        )
    }

    // Cameras, their warnings and the junction markers: one of each for the phone's trip and the
    // car's, on the main thread, so an area is fetched once and a warning is said once.
    private val driveScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val cameras by lazy {
        com.kovamaps.android.data.cameras.SpeedCameraService(
            driveScope, http, java.io.File(context.cacheDir, "cameras"),
            tollsAllowed = { RemoteFlags.allows(RemoteConfig.Feature.TOLL_TRAFFIC_CAMERAS) },
            official = com.kovamaps.android.data.cameras.SpeedCameraService.OfficialCameras.of(
                SupabaseBackend.projectUrl(config.supabaseUrl), config.supabaseAnonKey,
            ),
        )
    }
    val cameraAlerts by lazy { com.kovamaps.android.data.cameras.CameraAlertCenter(cameras, enabled = { settings.current.cameraAlerts }, usesMiles = { !com.kovamaps.android.ui.common.Format.usesMetric() }) }
    val trafficSignals by lazy { com.kovamaps.android.data.cameras.TrafficSignalService(driveScope, http, java.io.File(context.cacheDir, "cameras")) }

    /** The Transit map's network overlay. Kova Tower's switch off: nothing is fetched; bundled and cached data still draw. */
    val transit by lazy {
        com.kovamaps.android.data.transit.TransitRepository.create(
            openAsset = { context.assets.open(it) },
            fetch = { url, headers -> http.get(url, headers) },
            supabaseUrl = SupabaseBackend.projectUrl(config.supabaseUrl),
            anonKey = config.supabaseAnonKey,
            cacheDir = java.io.File(context.cacheDir, "transit"),
            scope = appScope,
            allowed = { RemoteFlags.allows(RemoteConfig.Feature.TRANSIT) },
            // A switch flipped while the map stands still is acted on at once.
            switchChanges = RemoteFlags.changes,
        )
    }
    // Indoor maps. `allowed` is the remote switch: while it returns false nothing new is fetched.
    val indoor by lazy { com.kovamaps.android.data.indoor.IndoorServices(context, http, config, places, allowed = { RemoteFlags.allows(RemoteConfig.Feature.INDOOR_MAPS) }, switchChanges = RemoteFlags.changes) }
}

/** How stale Tower's switches may get while Google is being used. */
const val TOWER_MAX_AGE_MS = 15 * 60_000L

data class AppConfig(
    val mapsApiKey: String,
    val geminiApiKey: String,
    val supabaseUrl: String,
    val supabaseAnonKey: String,
) {
    val hasMaps get() = mapsApiKey.isNotBlank()
    val hasGemini get() = geminiApiKey.isNotBlank()
    val hasSupabase get() = SupabaseBackend.projectUrl(supabaseUrl) != null && supabaseAnonKey.isNotBlank()
}
