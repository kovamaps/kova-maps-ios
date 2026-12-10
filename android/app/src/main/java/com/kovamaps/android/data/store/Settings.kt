package com.kovamaps.android.data.store

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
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
    /**
     * Privacy & Data → Share install count: the anonymous check-in that lets Kova count installs
     * and the hours they are used. On unless turned off, as on the iPhone.
     */
    val shareInstallCount: Boolean = true,
)

/** User preferences, persisted per device. Read synchronously through [current]. */
class SettingsRepository(private val store: DataStore<Preferences>, private val scope: CoroutineScope) {
    constructor(context: Context, scope: CoroutineScope) : this(context.settingsStore, scope)

    private val _settings = MutableStateFlow(AppSettings())
    val settings: StateFlow<AppSettings> = _settings
    val current: AppSettings get() = _settings.value
    private val read = CompletableDeferred<Unit>()

    init {
        scope.launch {
            var readOk = false
            try {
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
                    shareInstallCount = p[SHARE_INSTALL_COUNT] ?: true,
                )
                readOk = true
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // An unreadable file keeps the defaults, except the one that sends something.
            } finally {
                // Fail safe: a saved choice that could not be read may have been "off".
                if (!readOk) _settings.value = _settings.value.copy(shareInstallCount = false)
                // Always completes, so a check-in waiting on [loaded] never hangs for the process.
                read.complete(Unit)
            }
        }
    }

    /**
     * The settings once the saved copy has been read. [current] holds the defaults until then,
     * which must not stand in for a choice the person made (a switched-off check-in, say).
     */
    suspend fun loaded(): AppSettings {
        read.await()
        return _settings.value
    }

    /**
     * Share install count as it stands now, without waiting: false until the saved copy has been
     * read (or failed to read), so nothing that sends the install id can go out before the
     * person's choice is known. For callers that cannot suspend, like the Google proxy's headers.
     */
    val installCountShared: Boolean get() = read.isCompleted && _settings.value.shareInstallCount

    /** Applies [transform] now; the returned job finishes when it is on disk. */
    fun update(transform: (AppSettings) -> AppSettings): Job {
        val next = transform(_settings.value)
        _settings.value = next
        return scope.launch {
            store.edit {
                it[UNITS] = next.units.name
                it[VOICE] = next.voiceGuidance
                it[TOLLS] = next.avoidTolls
                it[HIGHWAYS] = next.avoidHighways
                it[FERRIES] = next.avoidFerries
                it[TRAFFIC] = next.showTraffic
                it[MODE] = next.defaultMode
                it[CAMERAS] = next.cameraAlerts
                it[SHARE_INSTALL_COUNT] = next.shareInstallCount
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
        private val SHARE_INSTALL_COUNT = booleanPreferencesKey("share_install_count")

        /** Set at startup so formatting code without a context can honour the units choice. */
        @Volatile var units: Units = Units.AUTO
    }
}
