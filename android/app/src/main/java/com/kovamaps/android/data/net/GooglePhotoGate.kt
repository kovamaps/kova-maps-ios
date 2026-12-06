package com.kovamaps.android.data.net

import android.content.Context
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import okhttp3.HttpUrl
import okhttp3.Interceptor
import java.io.IOException
import java.time.Instant
import java.time.ZoneId

/** A place photo that was not asked for: Tower's switch is off, today's photos are spent, or Google said its quota is. */
class GooglePhotoRefused(reason: String) : IOException("Google photo not requested: $reason")

/**
 * The one place every billed Google Places photo request asks before it goes out: the Android
 * counterpart of the photo half of the iPhone app's `GoogleCallGate`.
 *
 * Each photo is a billed request, and a place card buys up to ten the moment it opens. So one
 * phone may buy only so many in a local day (Tower's `google.daily_photo_budget`, 800 unless it
 * says otherwise), Tower can stop them altogether (`google.enabled: false`), and a 429 from
 * Google (a Cloud Console quota used up) stops them for an hour instead of asking again for
 * every thumbnail on screen.
 *
 * It sits on the shared OkHttp client, so it sees a photo only when it really goes to the
 * network: one already in the image cache costs nothing and is never counted or refused. A
 * refused photo fails like a lost connection, and the screen shows its grey placeholder.
 */
class GooglePhotoGate(
    private val store: Store,
    private val limits: () -> RemoteConfig.GoogleSpend = { RemoteFlags.config.googleSpend },
    private val now: () -> Long = System::currentTimeMillis,
    private val zone: () -> ZoneId = ZoneId::systemDefault,
) {
    /** The count that survives a restart: the local day it belongs to, and Google's quota pause. */
    interface Store {
        var day: String
        var count: Int
        var pausedUntil: Long
    }

    enum class Answer { ALLOWED, SWITCHED_OFF, BUDGET_SPENT, QUOTA_PAUSED }

    private fun today(): String = Instant.ofEpochMilli(now()).atZone(zone()).toLocalDate().toString()

    /** How many photos this phone has bought today. */
    val usedToday: Int @Synchronized get() = if (store.day == today()) store.count else 0

    /** Whether one more photo may be bought now, without buying it. */
    @Synchronized fun check(): Answer {
        val config = limits()
        return when {
            !config.enabled -> Answer.SWITCHED_OFF
            now() < store.pausedUntil -> Answer.QUOTA_PAUSED
            usedToday >= config.dailyPhotoBudget -> Answer.BUDGET_SPENT
            else -> Answer.ALLOWED
        }
    }

    /** Checks and, when allowed, counts one photo against today. */
    @Synchronized fun spend(): Answer {
        val answer = check()
        if (answer == Answer.ALLOWED) {
            val day = today()
            val used = usedToday
            store.day = day
            store.count = used + 1
        }
        return answer
    }

    /** Google answered 429: no more photos are asked for until [QUOTA_PAUSE_MS] has passed. */
    @Synchronized fun reportQuotaExceeded() {
        store.pausedUntil = now() + QUOTA_PAUSE_MS
    }

    /** For the app's OkHttp client. Everything that is not a Places photo passes untouched. */
    val interceptor = Interceptor { chain ->
        val request = chain.request()
        if (!isPhoto(request.url)) return@Interceptor chain.proceed(request)
        val answer = spend()
        if (answer != Answer.ALLOWED) throw GooglePhotoRefused(answer.name)
        chain.proceed(request).also { if (it.code == 429) reportQuotaExceeded() }
    }

    /** SharedPreferences behind [Store]. */
    class PrefsStore(context: Context) : Store {
        private val prefs = context.getSharedPreferences("google_photo_gate", Context.MODE_PRIVATE)
        override var day: String
            get() = prefs.getString("day", "").orEmpty()
            set(value) = prefs.edit().putString("day", value).apply()
        override var count: Int
            get() = prefs.getInt("count", 0)
            set(value) = prefs.edit().putInt("count", value).apply()
        override var pausedUntil: Long
            get() = prefs.getLong("paused_until", 0)
            set(value) = prefs.edit().putLong("paused_until", value).apply()
    }

    companion object {
        /**
         * Console quotas reset at midnight Pacific; an hour keeps a capped day from turning into
         * a retry storm and still picks back up the same day if the cap was per minute.
         */
        const val QUOTA_PAUSE_MS = 3_600_000L

        /**
         * A billed photo request: Kova's proxy route (`…/functions/v1/google/places/photo`), or
         * Google's own `places.googleapis.com/v1/places/<id>/photos/<ref>/media`.
         */
        fun isPhoto(url: HttpUrl): Boolean =
            url.encodedPath.endsWith("/functions/v1/google/places/photo") ||
                (url.host == "places.googleapis.com" && url.encodedPath.endsWith("/media") && "/photos/" in url.encodedPath)
    }
}
