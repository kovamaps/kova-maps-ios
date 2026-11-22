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
    }

    /** Coil shares the app's OkHttp client so Google photo requests carry the Android key headers. */
    override fun newImageLoader(): ImageLoader =
        ImageLoader.Builder(this)
            .okHttpClient { graph.http.client }
            .crossfade(true)
            // Place photos never change for a given photo name; ignoring the redirect's no-cache headers
            // stops every scroll back from re-downloading (and re-billing) the same image.
            .respectCacheHeaders(false)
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
    }
}
