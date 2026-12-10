package com.kovamaps.android.data

import android.content.Context
import com.kovamaps.android.BuildConfig
import com.kovamaps.android.data.gemini.GeminiClient
import com.kovamaps.android.data.gemini.KovaAssistant
import com.kovamaps.android.data.location.LocationRepository
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.remote.ClientCheckIn
import com.kovamaps.android.data.remote.SecureRemoteStorage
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
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch

/**
 * Hand-wired dependency graph. The app is small enough that a DI framework would be more
 * ceremony than code; everything long-lived is built once here and handed down.
 */
@OptIn(kotlinx.coroutines.FlowPreview::class)
class AppGraph(context: Context) {
    // Services are built on first use so app start only pays for what the first screen needs.
    private val context = context.applicationContext
    val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    /** The per-device daily limit on billed place photos, and Tower's switch for them. */
    val photoGate by lazy { com.kovamaps.android.data.net.GooglePhotoGate(com.kovamaps.android.data.net.GooglePhotoGate.PrefsStore(context)) }
    val http: Http by lazy { Http(context, photoGate, proxy = { googleProxy }) }
    val config = AppConfig(
        supabaseUrl = BuildConfig.SUPABASE_URL,
        supabaseAnonKey = BuildConfig.SUPABASE_ANON_KEY,
    )
    /** Places, Routes and Gemini, through the Supabase `google` function; the app holds no Google key. */
    val googleProxy: com.kovamaps.android.data.net.GoogleProxy by lazy {
        com.kovamaps.android.data.net.GoogleProxy(
            http, config.supabaseUrl, config.supabaseAnonKey,
            accessToken = { if (config.hasSupabase) backend.accessToken() else null },
            refreshToken = { rejected -> if (config.hasSupabase) backend.refreshAccessToken(rejected) else null },
            // Off in Settings, or not read yet: no x-kova-install header, and no id made for it.
            installId = { proxyInstallId(settings.installCountShared) { remote } },
        )
    }
    private val defaultPlaces by lazy { PlacesService(http, googleProxy, java.io.File(context.cacheDir, "places")) }
    /** Tests put a PlacesService over a fake fetcher here, before any screen reads [places]. */
    @androidx.annotation.VisibleForTesting var placesOverride: PlacesService? = null
    val places: PlacesService get() = placesOverride ?: defaultPlaces
    private val defaultRoutes by lazy { RoutesService(http, googleProxy) }
    /** Tests put a RoutesService over a fake fetcher here, before any screen reads [routes]. */
    @androidx.annotation.VisibleForTesting var routesOverride: RoutesService? = null
    val routes: RoutesService get() = routesOverride ?: defaultRoutes
    val weather by lazy { WeatherService(http) }
    val location by lazy { LocationRepository(context) }
    @androidx.annotation.VisibleForTesting
    internal var privatePlacesBox: com.kovamaps.android.data.secure.SecretBox =
        com.kovamaps.android.data.secure.KeystoreBox(com.kovamaps.android.data.secure.SealedValues.PLACES_KEY)
    internal val savedTrip by lazy {
        com.kovamaps.android.data.navigation.SavedTrip.Storage(
            context.getSharedPreferences(com.kovamaps.android.data.navigation.SavedTrip.PREFS, Context.MODE_PRIVATE),
            privatePlacesBox,
            deleteFile = { context.deleteSharedPreferences(com.kovamaps.android.data.navigation.SavedTrip.PREFS) },
        )
    }
    private val localStore by lazy {
        LocalStore(context, appScope, placesBox = privatePlacesBox)
    }
    /**
     * Favorites and recents. Reading them starts the sync coordinator if nothing has yet (a
     * widget or the car can be first): it alone says whose lists may be shown, and until it has,
     * the store shows none.
     */
    val store: LocalStore get() = sync.let { localStore }
    val settings by lazy { com.kovamaps.android.data.store.SettingsRepository(context, appScope) }
    val backend by lazy {
        SupabaseBackend(
            config,
            secure = com.kovamaps.android.data.secure.SecureStore.of(context),
            legacyPrefs = context.getSharedPreferences(com.kovamaps.android.data.secure.SecureSessionManager.legacyFile(context.packageName), android.content.Context.MODE_PRIVATE),
            redirectUrl = { com.kovamaps.android.data.sync.AuthCallback.redirectUrl(context) },
            scope = appScope,
        )
    }
    val sync by lazy {
        SyncCoordinator(localStore, backend, appScope).also { s ->
            // What one account leaves on the phone goes when it is signed out or deleted here.
            AccountTraces.install(s, context, places) { id -> reports.forget(id) }
            s.start()
            // The home-screen widget follows the lists on screen, whoever's they are, from the
            // app's own scope: a widget-only or car-only process has no map to do it.
            appScope.launch {
                kotlinx.coroutines.flow.combine(localStore.loaded, localStore.owner, localStore.favorites) { l, o, f -> Triple(l, o, f) }
                    // Not dropping the first value: if the store settled before this started
                    // collecting, that first value is the one the launcher has not seen yet.
                    .distinctUntilChanged().debounce(500)
                    .collect { runCatching { com.kovamaps.android.widget.FavoritesWidget.refresh(context) } }
            }
        }
    }
    val reports by lazy {
        TrafficReportsRepository(backend, com.kovamaps.android.data.reports.FiledReports.Sealed(com.kovamaps.android.data.secure.SecureStore.of(context)))
    }
    /** Kova Tower's app controls. Created at app start so the cached switches apply before anything runs. */
    val remote by lazy {
        RemoteConfigService(
            transport = SupabaseRemoteTransport({ http }, { backend }, config),
            storage = SecureRemoteStorage.of(context),
            scope = appScope,
            appVersion = BuildConfig.VERSION_NAME,
            build = BuildConfig.VERSION_CODE.toString(),
            osVersion = "Android ${android.os.Build.VERSION.RELEASE}",
            channel = ClientCheckIn.channel(BuildConfig.DEBUG),
            elapsedMillis = android.os.SystemClock::elapsedRealtime,
            shareInstallCount = { settings.loaded().shareInstallCount },
        )
    }
    val gemini by lazy { GeminiClient(http, googleProxy) }
    /** Its conversation belongs to one session: any change of session starts a new one, with "Use my location" off. */
    val assistant by lazy { KovaAssistant(gemini, places, routes, store, sync::ownsSessionLists).also { a -> sync.onSessionChange { a.reset(); a.setUseLocation(false) } } }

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

    companion object {
        /**
         * The install id the Google proxy sends with Places, Routes and Gemini calls. Share install
         * count off, or not read yet ([sharing] false): none, and [remote] is not asked, so no id
         * is made for it. The proxy then budgets the call by network alone.
         */
        internal fun proxyInstallId(sharing: Boolean, remote: () -> RemoteConfigService): String? =
            if (sharing) remote().installId() else null
    }
}

/**
 * The build's public settings. Only the Supabase project and its public anon key: the Maps SDK
 * key lives in the manifest (restricted to this package and Maps SDK for Android), and no Google
 * REST or Gemini key is in the app at all.
 */
data class AppConfig(
    val supabaseUrl: String,
    val supabaseAnonKey: String,
) {
    val hasSupabase get() = SupabaseBackend.projectUrl(supabaseUrl) != null && supabaseAnonKey.isNotBlank()
}
