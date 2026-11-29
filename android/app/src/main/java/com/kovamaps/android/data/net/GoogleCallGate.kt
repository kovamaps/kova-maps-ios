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
 * - this phone has already made `google.daily_budget` billed data calls (searches, place cards),
 *   twice that many autocomplete requests, or bought `google.daily_photo_budget` photos from
 *   Google today;
 * - Google said a quota is used up (429, or a 403 RESOURCE_EXHAUSTED) within the last hour.
 *
 * It sits on the shared OkHttp client, so it sees a request only when it really goes to the
 * network: a cached search or image never reaches it and is never counted or refused. A refused
 * request fails like a lost connection; search shows its error line and a photo its grey
 * placeholder. Photos from Kova's own photo cache have their own, larger allowance: they bill
 * Google at most once per place and size for every phone together, under the server's limits.
 */
class GoogleCallGate(
    private val store: Store,
    private val environment: Environment,
    private val limits: () -> RemoteConfig.GoogleSpend = { RemoteFlags.config.googleSpend },
    private val now: () -> Long = System::currentTimeMillis,
    private val zone: () -> ZoneId = ZoneId::systemDefault,
    /** Told of each request let through; the app uses it to keep Tower's switches fresh. */
    private val onUse: () -> Unit = {},
) {
    /** The counts that survive a restart: the local day they belong to, and Google's quota pause. */
    interface Store {
        var day: String
        var count: Int
        var dataCount: Int
        var autocompleteCount: Int
        var cachedPhotoCount: Int
        var pausedUntil: Long

        /** The day and its counts together. */
        fun save(day: String, count: Int, dataCount: Int, autocompleteCount: Int, cachedPhotoCount: Int) {
            this.day = day
            this.count = count
            this.dataCount = dataCount
            this.autocompleteCount = autocompleteCount
            this.cachedPhotoCount = cachedPhotoCount
        }
    }

    enum class Kind {
        /** Text Search, Nearby Search, Place Details: counted against `daily_budget`. */
        DATA,
        /** A photo bought from Google: counted against `daily_photo_budget`. */
        PHOTO,
        /**
         * Autocomplete, counted against twice `daily_budget`. Free when its session ends in a
         * place card; billed one by one when it doesn't, so a phone can't type without limit.
         */
        AUTOCOMPLETE,
        /**
         * A photo from Kova's shared photo cache. Counted against three times
         * `daily_photo_budget` (a miss there buys from Google once for every phone), and not held
         * back by Google's quota pause, since a hit never reaches Google.
         */
        CACHED_PHOTO,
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
            /**
             * Robolectric reports itself in the fingerprint (JVM unit tests run the debug build
             * too, which is off anyway). Firebase Test Lab, which runs Play's pre-launch report
             * on real phones for every upload, counts as an emulator.
             */
            fun current(context: Context?, isDebugBuild: Boolean, forceEnabled: Boolean) = Environment(
                isRunningTests = Build.FINGERPRINT == "robolectric",
                isDebugBuild = isDebugBuild,
                isEmulator = isEmulator(Build.FINGERPRINT, Build.MODEL, Build.HARDWARE, Build.PRODUCT, Build.MANUFACTURER) ||
                    context?.let(::isTestLab) == true,
                forceEnabled = forceEnabled,
            )

            internal fun isTestLab(context: Context): Boolean = runCatching {
                android.provider.Settings.System.getString(context.contentResolver, "firebase.test.lab") == "true"
            }.getOrDefault(false)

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

    /** Today's counts, all read against one day, so a check made across midnight is consistent. */
    private class Counts(val day: String, val photos: Int, val data: Int, val typed: Int, val cached: Int)

    private fun counts(): Counts {
        val day = today()
        val same = store.day == day
        return Counts(day, if (same) store.count else 0, if (same) store.dataCount else 0,
            if (same) store.autocompleteCount else 0, if (same) store.cachedPhotoCount else 0)
    }

    /** How many photos this phone has bought from Google today. */
    val usedToday: Int @Synchronized get() = counts().photos

    /** How many billed searches and place cards this phone has made today. */
    val dataUsedToday: Int @Synchronized get() = counts().data

    /** How many autocomplete requests this phone has made today. */
    val autocompleteUsedToday: Int @Synchronized get() = counts().typed

    /** How many photos this phone has had from Kova's photo cache today. */
    val cachedPhotosUsedToday: Int @Synchronized get() = counts().cached

    /** Whether one more request of [kind] may go now, without counting it. */
    @Synchronized fun check(kind: Kind = Kind.PHOTO): Answer = check(kind, counts())

    private fun check(kind: Kind, c: Counts): Answer {
        if (environment.blocks) return Answer.OFF_IN_THIS_BUILD
        val config = limits()
        return when {
            !config.enabled -> Answer.SWITCHED_OFF
            kind == Kind.CACHED_PHOTO && !config.photoCache -> Answer.SWITCHED_OFF
            kind != Kind.CACHED_PHOTO && now() < store.pausedUntil -> Answer.QUOTA_PAUSED
            kind == Kind.PHOTO && c.photos >= config.dailyPhotoBudget -> Answer.BUDGET_SPENT
            kind == Kind.DATA && c.data >= config.dailyBudget -> Answer.BUDGET_SPENT
            kind == Kind.AUTOCOMPLETE && c.typed >= config.dailyBudget * AUTOCOMPLETE_FACTOR -> Answer.BUDGET_SPENT
            kind == Kind.CACHED_PHOTO && c.cached >= config.dailyPhotoBudget * CACHED_PHOTO_FACTOR -> Answer.BUDGET_SPENT
            else -> Answer.ALLOWED
        }
    }

    /**
     * Checks and, when allowed, counts one request of [kind] against today. Any attempt this
     * build could make (allowed, switched off, over budget) tells [onUse], so Tower's word is
     * kept fresh in both directions: a switch turned off reaches a running session, and one
     * turned back on (or a raised budget) does too.
     */
    fun spend(kind: Kind = Kind.PHOTO): Answer = count(kind).also { if (it != Answer.OFF_IN_THIS_BUILD) runCatching(onUse) }

    @Synchronized private fun count(kind: Kind): Answer {
        val c = counts()
        val answer = check(kind, c)
        if (answer != Answer.ALLOWED) return answer
        store.save(
            day = c.day,
            count = c.photos + if (kind == Kind.PHOTO) 1 else 0,
            dataCount = c.data + if (kind == Kind.DATA) 1 else 0,
            autocompleteCount = c.typed + if (kind == Kind.AUTOCOMPLETE) 1 else 0,
            cachedPhotoCount = c.cached + if (kind == Kind.CACHED_PHOTO) 1 else 0,
        )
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
            // Judged by who answered: Kova's cache answering 429 is its own limit, and an image
            // CDN at the end of a photo redirect is not a Cloud Console quota either.
            if (it.request.url.host == PLACES_HOST && isQuotaError(it.code) { runCatching { it.peekBody(4_096).string() }.getOrDefault("") }) {
                reportQuotaExceeded()
            }
        }
    }

    /**
     * The same gate as a network interceptor, which OkHttp runs for every hop of a call:
     * redirects and connection retries included. A hop to Google Places (or Kova's photo cache)
     * that the app never asked for directly (a redirect from somewhere else) is checked and
     * counted here like a request of its own, and so is a hop to a different kind than the one
     * asked for (Kova's cache redirecting to a Google photo, say), except a cache photo that fell
     * back to Google, which the application gate already counted as a photo. A later hop of a
     * kind already sent in the same call (a retry, a redirect within the same kind) is counted
     * too. Only the first hop of the kind the call was asked for (and that marked fallback) is
     * merely checked again, since the application gate counted it.
     */
    val networkGuard = Interceptor { chain ->
        val request = chain.request()
        // The fallback marker is for this phone only: off every hop, Google's or the CDN's after it.
        val clean = if (request.header(FALLBACK_HEADER) != null) request.newBuilder().removeHeader(FALLBACK_HEADER).build() else request
        val wire = request.url
        val kind = kindOf(wire) ?: return@Interceptor chain.proceed(clean)
        val askedKind = kindOf(chain.call().request().url)
        val fallback = askedKind == Kind.CACHED_PHOTO && kind == Kind.PHOTO && request.header(FALLBACK_HEADER) != null
        // The application gate counted the first hop of each kind it saw; any later hop of that
        // kind in the same call (a retry, a redirect) is a request of its own and is counted.
        val first = (askedKind == kind || fallback) && firstHop(chain.call(), kind)
        val answer = if (first) recheck(kind) else spend(kind)
        if (answer != Answer.ALLOWED) throw GoogleCallRefused(answer)
        chain.proceed(clean).also {
            // At this level the body is still as sent: gzip is undone before reading it.
            if (wire.host == PLACES_HOST && isQuotaError(it.code) { runCatching { rawBodyText(it) }.getOrDefault("") }) {
                reportQuotaExceeded()
            }
        }
    }

    /** Calls whose first hop of a kind has gone out; weak, so finished calls drop away. */
    private val hopsSeen = java.util.WeakHashMap<okhttp3.Call, MutableSet<Kind>>()

    @Synchronized private fun firstHop(call: okhttp3.Call, kind: Kind): Boolean =
        hopsSeen.getOrPut(call) { HashSet() }.add(kind)

    /** [check] without the daily budgets: for the first hop of a request already counted. */
    @Synchronized private fun recheck(kind: Kind): Answer = when {
        environment.blocks -> Answer.OFF_IN_THIS_BUILD
        !limits().enabled -> Answer.SWITCHED_OFF
        kind == Kind.CACHED_PHOTO && !limits().photoCache -> Answer.SWITCHED_OFF
        kind != Kind.CACHED_PHOTO && now() < store.pausedUntil -> Answer.QUOTA_PAUSED
        else -> Answer.ALLOWED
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
        override var autocompleteCount: Int
            get() = prefs.getInt("autocomplete_count", 0)
            set(value) = prefs.edit().putInt("autocomplete_count", value).apply()
        override var cachedPhotoCount: Int
            get() = prefs.getInt("cached_photo_count", 0)
            set(value) = prefs.edit().putInt("cached_photo_count", value).apply()
        override var pausedUntil: Long
            get() = prefs.getLong("paused_until", 0)
            set(value) = prefs.edit().putLong("paused_until", value).apply()

        /** One write, so the day and its counts can never be stored apart. */
        override fun save(day: String, count: Int, dataCount: Int, autocompleteCount: Int, cachedPhotoCount: Int) {
            prefs.edit().putString("day", day).putInt("count", count).putInt("data_count", dataCount)
                .putInt("autocomplete_count", autocompleteCount).putInt("cached_photo_count", cachedPhotoCount).apply()
        }
    }

    companion object {
        /**
         * Console quotas reset at midnight Pacific; an hour keeps a capped day from turning into
         * a retry storm and still picks back up the same day if the cap was per minute.
         */
        const val QUOTA_PAUSE_MS = 3_600_000L

        const val PLACES_HOST = "places.googleapis.com"

        /** Marks the Google request a cache photo fell back to (already counted); never sent. */
        const val FALLBACK_HEADER = "X-Kova-Photo-Fallback"

        /** Autocomplete may run to this many times `daily_budget`: it is typed a key at a time. */
        const val AUTOCOMPLETE_FACTOR = 2

        /** Photos from Kova's cache may run to this many times `daily_photo_budget`. */
        const val CACHED_PHOTO_FACTOR = 3

        /** Up to 4 KB of a network-level reply's body, unzipped if it was sent gzipped. */
        internal fun rawBodyText(response: okhttp3.Response): String {
            val peeked = response.peekBody(64 * 1024)
            if (!response.header("Content-Encoding").equals("gzip", ignoreCase = true)) return peeked.string().take(4_096)
            return okio.GzipSource(peeked.source()).use { gz ->
                val out = okio.Buffer()
                while (out.size < 4_096 && gz.read(out, 4_096) != -1L) Unit
                out.readUtf8()
            }
        }

        /**
         * A Cloud Console quota used up: 429, or the 403 RESOURCE_EXHAUSTED Google documents for
         * photos. Any other 403 is a key or restriction problem, not a reason to pause.
         */
        fun isQuotaError(code: Int, body: () -> String): Boolean =
            code == 429 || code == 403 && body().let { "RESOURCE_EXHAUSTED" in it || "quota" in it.lowercase() }

        /** `https://places.googleapis.com/v1/places/<id>/photos/<ref>/media`: the billed photo request. */
        fun isPhoto(url: HttpUrl): Boolean =
            url.host == PLACES_HOST && url.encodedPath.endsWith("/media") && "/photos/" in url.encodedPath

        /** What a request costs, or null when it is not one the gate looks at. */
        fun kindOf(url: HttpUrl): Kind? = when {
            com.kovamaps.android.data.places.PlacePhotos.isCachedPhoto(url) -> Kind.CACHED_PHOTO
            url.host != PLACES_HOST -> null
            isPhoto(url) -> Kind.PHOTO
            url.encodedPath.endsWith(":autocomplete") -> Kind.AUTOCOMPLETE
            else -> Kind.DATA
        }
    }
}
