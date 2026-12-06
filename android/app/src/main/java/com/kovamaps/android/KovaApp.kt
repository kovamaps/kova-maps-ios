package com.kovamaps.android

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import coil.ImageLoader
import coil.ImageLoaderFactory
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
        purgeGoogleContentOnce(this)
    }

    /**
     * Coil shares the app's OkHttp client so photo requests to Kova's proxy carry its headers.
     * That client has no HTTP cache, so the proxy's redirect to Google's image host is never
     * stored on the phone, whatever its headers say; Coil keeps the image itself only as long as
     * Google's image host allows (cache headers respected), which is Google's call under its
     * terms, not the app's.
     */
    override fun newImageLoader(): ImageLoader =
        ImageLoader.Builder(this)
            .okHttpClient { graph.http.client }
            .crossfade(true)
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
        private const val CACHE_POLICY = "cache-policy-2"
        /** Coil's default disk cache folder inside the cache dir. */
        const val IMAGE_CACHE = "image_cache"

        /**
         * Earlier builds kept Google photos on disk regardless of their cache headers. Once per
         * install, the image cache is emptied so only what Google's headers allow is kept from
         * here on. (Places' own old files are purged by PlacesService.)
         */
        fun purgeGoogleContentOnce(context: android.content.Context) {
            val marker = java.io.File(context.noBackupFilesDir, CACHE_POLICY)
            if (marker.exists()) return
            // Moved aside before Coil opens it (a rename is instant), deleted off the main thread.
            val old = java.io.File(context.cacheDir, IMAGE_CACHE)
            val doomed = java.io.File(context.cacheDir, "$IMAGE_CACHE.purge")
            runCatching { doomed.deleteRecursively(); if (old.exists()) old.renameTo(doomed) }
            Thread({ runCatching { doomed.deleteRecursively() } }, "cache-purge").start()
            runCatching { marker.parentFile?.mkdirs(); marker.createNewFile() }
        }
    }
}
