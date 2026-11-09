package com.kovamaps.android.data

import android.content.Context
import com.kovamaps.android.BuildConfig
import com.kovamaps.android.data.gemini.GeminiClient
import com.kovamaps.android.data.gemini.KovaAssistant
import com.kovamaps.android.data.location.LocationRepository
import com.kovamaps.android.data.net.Http
import com.kovamaps.android.data.places.PlacesService
import com.kovamaps.android.data.reports.TrafficReportsRepository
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
    val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    val http = Http(context)
    val config = AppConfig(
        mapsApiKey = BuildConfig.MAPS_API_KEY,
        geminiApiKey = BuildConfig.GEMINI_API_KEY,
        supabaseUrl = BuildConfig.SUPABASE_URL,
        supabaseAnonKey = BuildConfig.SUPABASE_ANON_KEY,
    )
    val places = PlacesService(http, config.mapsApiKey, java.io.File(context.cacheDir, "places"))
    val routes = RoutesService(http, config.mapsApiKey)
    val weather = WeatherService(http)
    val location = LocationRepository(context)
    val store = LocalStore(context, appScope)
    val settings = com.kovamaps.android.data.store.SettingsRepository(context, appScope)
    val backend = SupabaseBackend(config)
    val sync = SyncCoordinator(store, backend, appScope)
    val reports = TrafficReportsRepository(backend)
    val gemini = GeminiClient(http, config.geminiApiKey)
    val assistant = KovaAssistant(gemini, places, routes, store)
}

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
