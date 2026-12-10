package com.kovamaps.android.data.remote

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/**
 * The current remote config, readable from anywhere on any thread. Repositories and services ask
 * here where their network work starts, instead of being handed [RemoteConfigService].
 *
 * Until a config is loaded every feature is allowed. A maintenance flag pauses nothing until
 * Tower has confirmed it during this launch: the copy on disk can be days old, and nothing on
 * screen would explain why sync or the Transit map had stopped. An explicit `false` switch from
 * that copy applies at once.
 */
object RemoteFlags {
    private class Snapshot(val config: RemoteConfig, val confirmed: Boolean)

    @Volatile
    private var current = Snapshot(RemoteConfig.NORMAL, confirmed = false)

    private val _changes = MutableStateFlow(0L)

    /**
     * Ticks whenever what [allows] would answer may have changed. Collect it (or read it in a
     * composable) and ask [allows] again; the number itself means nothing.
     */
    val changes: StateFlow<Long> = _changes.asStateFlow()

    val config: RemoteConfig get() = current.config

    fun allows(feature: RemoteConfig.Feature): Boolean =
        current.let { it.config.allows(feature, maintenanceConfirmed = it.confirmed) }

    /**
     * [confirmed] says Tower has answered during this launch, so [config]'s maintenance flag
     * counts. [RemoteConfigService] passes false for the copy it reads from disk.
     */
    @Synchronized
    fun set(config: RemoteConfig, confirmed: Boolean = true) {
        val before = current
        if (before.config == config && before.confirmed == confirmed) return
        // The value first, then the tick: whoever wakes on the tick reads the new answer.
        current = Snapshot(config, confirmed)
        _changes.update { it + 1 }
    }
}

/** Thrown where a feature Tower has paused is asked to do its network work. */
class FeaturePaused(message: String) : Exception(message), com.kovamaps.android.data.net.ShownToPerson
