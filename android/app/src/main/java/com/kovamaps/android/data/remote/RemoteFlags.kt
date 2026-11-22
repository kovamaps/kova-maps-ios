package com.kovamaps.android.data.remote

/**
 * The current remote config, readable from anywhere on any thread. Repositories and services ask
 * here where their network work starts, instead of being handed [RemoteConfigService].
 *
 * Until a config is loaded every feature is allowed.
 */
object RemoteFlags {
    @Volatile
    private var current: RemoteConfig = RemoteConfig.NORMAL

    val config: RemoteConfig get() = current

    fun allows(feature: RemoteConfig.Feature): Boolean = current.allows(feature)

    fun set(config: RemoteConfig) {
        current = config
    }
}

/** Thrown where a feature Tower has paused is asked to do its network work. */
class FeaturePaused(message: String) : Exception(message)
