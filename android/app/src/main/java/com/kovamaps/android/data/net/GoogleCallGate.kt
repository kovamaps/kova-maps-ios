package com.kovamaps.android.data.net

import android.content.Context
import android.os.Build
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import okhttp3.HttpUrl
import okhttp3.Interceptor
import java.io.IOException
import java.time.Instant
import java.time.ZoneId

/** A Google Places request that was not sent: see [GoogleCallGate.Answer] for why. */
class GoogleCallRefused(val answer: GoogleCallGate.Answer) : IOException("Google Places request not sent: ${answer.name}")

/**
 * The one place every billed Google Places request asks before it goes out: the Android
 * counterpart of the iPhone app's `GoogleCallGate` (see `docs/google-cost.md` on iOS).
 *
 * It says no when:
 * - the process is a unit test (JUnit or Robolectric), always;
 * - the build is a debug build, or the app runs on an emulator, unless the build was made with
 *   `KOVA_ENABLE_GOOGLE=true` (local.properties or the environment). Development runs were most
 *   of November's bill;
 * - Tower's `google.enabled` is false (the remote kill switch);
 * - this phone has already made `google.daily_budget` billed data calls (searches, place cards)
 *   or bought `google.daily_photo_budget` photos from Google today;
 * - Google answered 429 (a Cloud Console quota is used up) within the last hour.
 *
 * It sits on the shared OkHttp client, so it sees a request only when it really goes to the
 * network: a cached search or image never reaches it and is never counted or refused. A refused
 * request fails like a lost connection; search shows its error line and a photo its grey
 * placeholder. Autocomplete is gated but not counted (a session ending in a place card is billed
 * as that card), and so are photos from Kova's own photo cache, which bill Google at most once
 * per place for every phone together.
 */
class GoogleCallGate(
    private val store: Store,
    private val environment: Environment,
    private val limits: () -> RemoteConfig.GoogleSpend = { RemoteFlags.config.googleSpend },
    private val now: () -> Long = System::currentTimeMillis,
    private val zone: () -> ZoneId = ZoneId::systemDefault,
) {
    /** The counts that survive a restart: the local day they belong to, and Google's quota pause. */
    interface Store {
        var day: String
        var count: Int
        var dataCount: Int
        var pausedUntil: Long
    }

    enum class Kind {
        /** Text Search, Nearby Search, Place Details: counted against `daily_budget`. */
        DATA,
        /** A photo bought from Google: counted against `daily_photo_budget`. */
        PHOTO,
        /** Autocomplete and Kova's photo cache: gated, never counted. */
        UNCOUNTED,
    }

    enum class Answer { ALLOWED, OFF_IN_THIS_BUILD, SWITCHED_OFF, BUDGET_SPENT, QUOTA_PAUSED }

    /** What the process itself says about spending money on Google. */
    data class Environment(
        val isRunningTests: Boolean = false,
        val isDebugBuild: Boolean = false,
        val isEmulator: Boolean = false,
        val forceEnabled: Boolean = false,
    ) {
        val blocks: Boolean get() = isRunningTests || ((isDebugBuild || isEmulator) && !forceEnabled)

        companion object {
            fun current(isDebugBuild: Boolean, forceEnabled: Boolean) = Environment(
                isRunningTests = isRunningTests(),
                isDebugBuild = isDebugBuild,
                isEmulator = isEmulator(Build.FINGERPRINT, Build.MODEL, Build.HARDWARE, Build.PRODUCT, Build.MANUFACTURER),
                forceEnabled = forceEnabled,
            )

            /** JUnit is never on the app's own class path; Robolectric reports itself in the fingerprint. */
            private fun isRunningTests(): Boolean =
                runCatching { Class.forName("org.junit.Test"); true }.getOrDefault(false) ||
                    Build.FINGERPRINT == "robolectric"

            /** The Android Studio emulator, Genymotion and similar; a few checks because vendors vary. */
            fun isEmulator(fingerprint: String?, model: String?, hardware: String?, product: String?, manufacturer: String?): Boolean {
                val f = fingerprint.orEmpty().lowercase()
                val m = model.orEmpty().lowercase()
                val h = hardware.orEmpty().lowercase()
                val p = product.orEmpty().lowercase()
                return f.startsWith("generic") || "emulator" in f || f.contains("/sdk_gphone") || f == "robolectric" ||
                    h == "goldfish" || h == "ranchu" || "vbox" in h ||
                    "sdk_gphone" in m || "emulator" in m || "android sdk built for" in m ||
                    p.startsWith("sdk") || "emulator" in p || "simulator" in p ||
                    manufacturer.orEmpty().lowercase() == "genymotion"
            }
        }
    }

    private fun today(): String = Instant.ofEpochMilli(now()).atZone(zone()).toLocalDate().toString()

    /** How many photos this phone has bought from Google today. */
    val usedToday: Int @Synchronized get() = if (store.day == today()) store.count else 0

    /** How many billed searches and place cards this phone has made today. */
    val dataUsedToday: Int @Synchronized get() = if (store.day == today()) store.dataCount else 0

    /** Whether one more request of [kind] may go now, without counting it. */
    @Synchronized fun check(kind: Kind = Kind.PHOTO): Answer {
        if (environment.blocks) return Answer.OFF_IN_THIS_BUILD
        val config = limits()
        return when {
            !config.enabled -> Answer.SWITCHED_OFF
            now() < store.pausedUntil -> Answer.QUOTA_PAUSED
            kind == Kind.PHOTO && usedToday >= config.dailyPhotoBudget -> Answer.BUDGET_SPENT
            kind == Kind.DATA && dataUsedToday >= config.dailyBudget -> Answer.BUDGET_SPENT
            else -> Answer.ALLOWED
        }
    }

    /** Whether Google may be asked for anything right now: for deciding whether to even build a request. */
    val isOpen: Boolean get() = check(Kind.UNCOUNTED) == Answer.ALLOWED

    /** Checks and, when allowed, counts one request of [kind] against today. */
    @Synchronized fun spend(kind: Kind = Kind.PHOTO): Answer {
        val answer = check(kind)
        if (answer != Answer.ALLOWED || kind == Kind.UNCOUNTED) return answer
        val day = today()
        val photos = usedToday
        val data = dataUsedToday
        store.day = day
        store.count = photos + if (kind == Kind.PHOTO) 1 else 0
        store.dataCount = data + if (kind == Kind.DATA) 1 else 0
        return answer
    }

    /** Google answered 429: nothing more is asked for until [QUOTA_PAUSE_MS] has passed. */
    @Synchronized fun reportQuotaExceeded() {
        store.pausedUntil = now() + QUOTA_PAUSE_MS
    }

    /** For the app's OkHttp client. Everything that is not Google Places (or Kova's photo cache) passes untouched. */
    val interceptor = Interceptor { chain ->
        val request = chain.request()
        val kind = kindOf(request.url) ?: return@Interceptor chain.proceed(request)
        val answer = spend(kind)
        if (answer != Answer.ALLOWED) throw GoogleCallRefused(answer)
        chain.proceed(request).also {
            // Our own photo cache answering 429 is its own limit, not a Cloud Console quota.
            if (it.code == 429 && request.url.host == PLACES_HOST) reportQuotaExceeded()
        }
    }

    /** SharedPreferences behind [Store]. The file keeps its old name so today's photo count carries over. */
    class PrefsStore(context: Context) : Store {
        private val prefs = context.getSharedPreferences("google_photo_gate", Context.MODE_PRIVATE)
        override var day: String
            get() = prefs.getString("day", "").orEmpty()
            set(value) = prefs.edit().putString("day", value).apply()
        override var count: Int
            get() = prefs.getInt("count", 0)
            set(value) = prefs.edit().putInt("count", value).apply()
        override var dataCount: Int
            get() = prefs.getInt("data_count", 0)
            set(value) = prefs.edit().putInt("data_count", value).apply()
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

        const val PLACES_HOST = "places.googleapis.com"

        /** `https://places.googleapis.com/v1/places/<id>/photos/<ref>/media`: the billed photo request. */
        fun isPhoto(url: HttpUrl): Boolean =
            url.host == PLACES_HOST && url.encodedPath.endsWith("/media") && "/photos/" in url.encodedPath

        /** What a request costs, or null when it is not one the gate looks at. */
        fun kindOf(url: HttpUrl): Kind? = when {
            com.kovamaps.android.data.places.PlacePhotos.isCachedPhoto(url) -> Kind.UNCOUNTED
            url.host != PLACES_HOST -> null
            isPhoto(url) -> Kind.PHOTO
            url.encodedPath.endsWith(":autocomplete") -> Kind.UNCOUNTED
            else -> Kind.DATA
        }
    }
}
