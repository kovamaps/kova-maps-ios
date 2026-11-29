package com.kovamaps.android

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import coil.ImageLoader
import coil.ImageLoaderFactory
import coil.disk.DiskCache
import com.kovamaps.android.data.AppGraph

class KovaApp : Application(), ImageLoaderFactory {
    lateinit var graph: AppGraph
        private set

    override fun onCreate() {
        super.onCreate()
        graph = AppGraph(this)
        // Loads Tower's cached switches into RemoteFlags before any screen, widget or car session
        // asks. Fetching waits for something visible: the activity or an Android Auto session.
        graph.remote
        createNotificationChannels()
    }

    /**
     * Coil shares the app's OkHttp client so Google photo requests carry the Android key headers
     * and pass the Google gate. Images are kept on disk ([PHOTO_DISK_CACHE_BYTES]) so a photo is
     * bought once per phone, not once per screen or launch. Place photos carry a bounded
     * `Cache-Control` set on this phone (`PhotoCacheHeaders`), which Coil honours: after that
     * they are fetched again. (Before, they were kept with no limit at all.) The folder is
     * Coil's default, so photos already on the phone are not orphaned.
     */
    override fun newImageLoader(): ImageLoader =
        ImageLoader.Builder(this)
            .okHttpClient { graph.http.client }
            .crossfade(true)
            .diskCache {
                DiskCache.Builder()
                    .directory(cacheDir.resolve("image_cache"))
                    .maxSizeBytes(PHOTO_DISK_CACHE_BYTES)
                    .build()
            }
            .respectCacheHeaders(true)
            .build()

    private fun createNotificationChannels() {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(
                NAV_CHANNEL_ID,
                getString(R.string.nav_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply { description = getString(R.string.nav_channel_description) },
        )
    }

    companion object {
        const val NAV_CHANNEL_ID = "navigation"
        /** About 2,000 photos at 800 px. */
        const val PHOTO_DISK_CACHE_BYTES = 250L * 1024 * 1024
    }
}
