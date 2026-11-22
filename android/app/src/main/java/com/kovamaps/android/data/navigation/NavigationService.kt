package com.kovamaps.android.data.navigation

import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import com.kovamaps.android.KovaApp
import com.kovamaps.android.MainActivity
import com.kovamaps.android.R
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow

/**
 * Keeps location flowing while a trip is running and the screen is off or another app is in
 * front, and shows the next turn in the shade. The navigation logic lives in the view model;
 * this only holds the process alive and mirrors the instruction into a notification.
 */
class NavigationService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_END) {
            // "End" in the shade ends the trip, not just this notification. The trip lives in
            // the view model, which is told and tears it down as its own End button does. Until
            // a new trip starts nothing puts the notification back, and the saved trip goes
            // here too, so it is not resumed if no screen was alive to hear.
            endRequested = true
            getSharedPreferences(SavedTrip.PREFS, Context.MODE_PRIVATE).edit().clear().apply()
            _endRequests.tryEmit(Unit)
        }
        if (intent?.action == ACTION_STOP || intent?.action == ACTION_END) {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }
        // A tick that was already on its way when the driver pressed End.
        if (endRequested) {
            // Started as a foreground service, so it has to become one before it may stop.
            startInForeground(build("Navigating", ""))
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }
        val title = intent?.getStringExtra(EXTRA_TITLE) ?: "Navigating"
        val text = intent?.getStringExtra(EXTRA_TEXT) ?: ""
        startInForeground(build(title, text))
        return START_NOT_STICKY
    }

    private fun startInForeground(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun build(title: String, text: String): Notification {
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stop = PendingIntent.getService(
            this, 1, Intent(this, NavigationService::class.java).setAction(ACTION_END),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, KovaApp.NAV_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_NAVIGATION)
            .setContentIntent(open)
            .addAction(0, "End", stop)
            .build()
    }

    companion object {
        const val NOTIFICATION_ID = 41
        /** Takes the notification down; sent by the trip itself as it ends. */
        const val ACTION_STOP = "com.kovamaps.android.navigation.STOP"
        /** The notification's own End button: the driver asking for the trip to end. */
        const val ACTION_END = "com.kovamaps.android.navigation.END"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_TEXT = "text"

        private val _endRequests = MutableSharedFlow<Unit>(extraBufferCapacity = 1)
        /** Fires when the driver presses End in the notification. Whoever runs the trip ends it. */
        val endRequests: SharedFlow<Unit> = _endRequests

        /** Set by End in the notification and cleared by the next trip's start: in between, no update brings the notification back. */
        @Volatile var endRequested = false
            private set

        /** [starting] marks the first update of a new trip, which is what lifts an earlier End. */
        fun update(context: Context, title: String, text: String, starting: Boolean = false) {
            if (starting) endRequested = false
            if (endRequested) return
            val intent = Intent(context, NavigationService::class.java)
                .putExtra(EXTRA_TITLE, title)
                .putExtra(EXTRA_TEXT, text)
            runCatching { context.startForegroundService(intent) }
        }

        fun stop(context: Context) {
            runCatching { context.startService(Intent(context, NavigationService::class.java).setAction(ACTION_STOP)) }
        }
    }
}
