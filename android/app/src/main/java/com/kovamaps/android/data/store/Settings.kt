package com.kovamaps.android.data.store

import android.content.Context
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

private val Context.settingsStore by preferencesDataStore(name = "kova_settings")

enum class Units { AUTO, IMPERIAL, METRIC }

data class AppSettings(
    val units: Units = Units.AUTO,
    val voiceGuidance: Boolean = true,
    val avoidTolls: Boolean = false,
    val avoidHighways: Boolean = false,
    val avoidFerries: Boolean = false,
    val showTraffic: Boolean = false,
    val defaultMode: String = "DRIVE",
    /** Speed, red-light and toll camera warnings, and the cameras on the driving map. */
    val cameraAlerts: Boolean = true,
)

/** User preferences, persisted per device. Read synchronously through [current]. */
class SettingsRepository(context: Context, private val scope: CoroutineScope) {
    private val store = context.settingsStore
    private val _settings = MutableStateFlow(AppSettings())
    val settings: StateFlow<AppSettings> = _settings
    val current: AppSettings get() = _settings.value

    init {
        scope.launch {
            val p = store.data.first()
            _settings.value = AppSettings(
                units = p[UNITS]?.let { runCatching { Units.valueOf(it) }.getOrNull() } ?: Units.AUTO,
                voiceGuidance = p[VOICE] ?: true,
                avoidTolls = p[TOLLS] ?: false,
                avoidHighways = p[HIGHWAYS] ?: false,
                avoidFerries = p[FERRIES] ?: false,
                showTraffic = p[TRAFFIC] ?: false,
                defaultMode = p[MODE] ?: "DRIVE",
                cameraAlerts = p[CAMERAS] ?: true,
            )
        }
    }

    fun update(transform: (AppSettings) -> AppSettings) {
        val next = transform(_settings.value)
        _settings.value = next
        scope.launch {
            store.edit {
                it[UNITS] = next.units.name
                it[VOICE] = next.voiceGuidance
                it[TOLLS] = next.avoidTolls
                it[HIGHWAYS] = next.avoidHighways
                it[FERRIES] = next.avoidFerries
                it[TRAFFIC] = next.showTraffic
                it[MODE] = next.defaultMode
                it[CAMERAS] = next.cameraAlerts
            }
        }
    }

    companion object {
        private val UNITS = stringPreferencesKey("units")
        private val VOICE = booleanPreferencesKey("voice")
        private val TOLLS = booleanPreferencesKey("avoid_tolls")
        private val HIGHWAYS = booleanPreferencesKey("avoid_highways")
        private val FERRIES = booleanPreferencesKey("avoid_ferries")
        private val TRAFFIC = booleanPreferencesKey("traffic")
        private val MODE = stringPreferencesKey("default_mode")
        private val CAMERAS = booleanPreferencesKey("camera_alerts")

        /** Set at startup so formatting code without a context can honour the units choice. */
        @Volatile var units: Units = Units.AUTO
    }
}
