package com.kovamaps.android.data.remote

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import java.io.IOException
import java.time.Instant
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger

/** What this install tells Tower about itself. */
data class ClientReport(
    val installId: String,
    val appVersion: String,
    val build: String?,
    val osVersion: String?,
    val channel: String,
    val configKeys: List<String>,
)

/** The four requests of the contract. Every one may throw; the service treats that as "no news". */
interface RemoteTransport {
    val isConfigured: Boolean
    /** Body of `GET /app_config?select=key,value`. */
    suspend fun config(): String
    /** Body of `GET /app_messages?...&limit=20`. */
    suspend fun messages(): String
    suspend fun report(report: ClientReport)
    /** Records the read when someone is signed in; does nothing otherwise. */
    suspend fun markRead(messageId: String)
}

/** Small strings kept on the device. Reads are synchronous so the cache is there at first frame. */
interface RemoteStorage {
    fun get(key: String): String?
    fun put(key: String, value: String?)
}

/** Everything the gate screens, banner, nudge and message cards are drawn from. */
data class RemoteState(
    val config: RemoteConfig = RemoteConfig.NORMAL,
    /** True once Tower has answered during this launch. The copy on disk can be days old. */
    val confirmedThisLaunch: Boolean = false,
    /** Messages not yet shown on this device, oldest first. */
    val pendingMessages: List<RemoteMessage> = emptyList(),
    val dismissedAnnouncement: String? = null,
    val dismissedUpdate: String? = null,
) {
    enum class Gate { UPDATE, MAINTENANCE }

    fun gate(appVersion: String, navigating: Boolean): Gate? =
        gate(config, appVersion, confirmedThisLaunch, navigating)

    /** The "update available" nudge, until dismissed for this particular latest version. */
    fun showsUpdateNudge(appVersion: String, navigating: Boolean): Boolean =
        !navigating && config.updateAvailable(appVersion) && config.latestVersion.android != dismissedUpdate

    fun liveAnnouncement(now: Instant, navigating: Boolean): RemoteConfig.Announcement? {
        if (navigating) return null
        val a = config.announcement(now)
        return a.takeIf { it.isLive(now) && it.dismissalKey != dismissedAnnouncement }
    }

    companion object {
        /**
         * The full-screen gate to show, if any; update-required wins over maintenance.
         *
         * A gate needs Tower's word from this launch: a phone that last heard "maintenance" and
         * has had no signal since (an airport, a tunnel, a drive on offline maps) would otherwise
         * stay locked out long after the maintenance ended. And nothing from Tower goes over
         * turn-by-turn directions: the screen a driver is steering by is not ours to cover.
         */
        fun gate(config: RemoteConfig, appVersion: String, confirmed: Boolean, navigating: Boolean): Gate? {
            if (!confirmed || navigating) return null
            if (config.requiresUpdate(appVersion)) return Gate.UPDATE
            return if (config.maintenance.enabled) Gate.MAINTENANCE else null
        }
    }
}

/**
 * Fetches Tower's switches and messages at launch and whenever the app comes back to the
 * foreground, keeps the last good copy on disk, and publishes it for the gate screens.
 *
 * Failure is always "keep what we had": offline, Supabase down or a bad response leaves the
 * cached config (or the all-on default) in place.
 */
class RemoteConfigService(
    private val transport: RemoteTransport,
    private val storage: RemoteStorage,
    private val scope: CoroutineScope,
    val appVersion: String,
    private val build: String?,
    private val osVersion: String?,
    private val channel: String,
    /** A clock that only moves forward (elapsed realtime), for the 30-second throttle. */
    private val elapsedMillis: () -> Long = { System.nanoTime() / 1_000_000 },
) {
    private val _state = MutableStateFlow(
        RemoteState(
            // The cache is the response text that last parsed, so it is read by the same parser.
            config = storage.get(KEY_CONFIG)?.let(RemoteConfig::parse) ?: RemoteConfig.NORMAL,
            dismissedAnnouncement = storage.get(KEY_DISMISSED_ANNOUNCEMENT),
            dismissedUpdate = storage.get(KEY_DISMISSED_UPDATE),
        ),
    )
    val state: StateFlow<RemoteState> = _state.asStateFlow()

    private val _refreshing = MutableStateFlow(false)
    /** True while a fetch is in the air, for the maintenance screen's "Try again". */
    val refreshing: StateFlow<Boolean> = _refreshing.asStateFlow()

    private val fetching = Mutex()
    private val throttleLock = Any()
    private var lastFetch: Long? = null
    private val reportState = AtomicInteger(REPORT_PENDING)

    init {
        RemoteFlags.set(_state.value.config)
    }

    /** Launch and every return to the foreground. Never blocks the caller. */
    fun onForeground() {
        scope.launch { refresh() }
    }

    /** The maintenance screen's "Try again". */
    fun retry() {
        scope.launch { refresh(force = true) }
    }

    /**
     * Refreshes unless it did so in the last 30 seconds; [force] skips that throttle. Config and
     * messages are fetched side by side and fail on their own.
     */
    suspend fun refresh(force: Boolean = false) {
        if (!transport.isConfigured) return
        if (!fetching.tryLock()) return
        try {
            synchronized(throttleLock) {
                val now = elapsedMillis()
                val last = lastFetch
                if (!force && last != null && now - last < THROTTLE_MILLIS) return
                lastFetch = now
            }
            _refreshing.value = true
            coroutineScope {
                launch {
                    quietly { transport.config() }?.let { text ->
                        RemoteConfig.parse(text)?.let { parsed ->
                            apply(parsed)
                            if (text.length <= MAX_CACHED_CHARS) storage.put(KEY_CONFIG, text)
                        }
                    }
                    reportOnce()
                }
                launch {
                    quietly { transport.messages() }?.let { text ->
                        val unread = RemoteMessage.unread(RemoteMessage.parse(text), shownIds())
                        _state.update { it.copy(pendingMessages = unread) }
                    }
                }
            }
        } finally {
            _refreshing.value = false
            fetching.unlock()
        }
    }

    private fun apply(config: RemoteConfig) {
        RemoteFlags.set(config)
        _state.update { it.copy(config = config, confirmedThisLaunch = true) }
    }

    /** Once per launch, after the first config fetch has finished either way. Fire-and-forget. */
    private fun reportOnce() {
        if (!reportState.compareAndSet(REPORT_PENDING, REPORT_SENDING)) return
        val report = ClientReport(
            installId = installId(),
            appVersion = appVersion.take(32),
            build = build?.take(32),
            osVersion = osVersion?.take(64),
            channel = channel,
            configKeys = ClientCheckIn.configKeys,
        )
        scope.launch {
            val settled = try {
                transport.report(report)
                true
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // Tower answered and said no: asking again won't help. No answer at all (offline
                // at launch): the next refresh may try once more.
                e !is IOException || e is com.kovamaps.android.data.net.HttpException
            }
            reportState.set(if (settled) REPORT_DONE else REPORT_PENDING)
        }
    }

    /** A random id for this install, kept across launches, so Tower can count installs per version. */
    fun installId(): String = synchronized(storage) {
        storage.get(KEY_INSTALL_ID)?.let(RemoteMessage::uuid)
            ?: UUID.randomUUID().toString().also { storage.put(KEY_INSTALL_ID, it) }
    }

    fun dismissAnnouncement(announcement: RemoteConfig.Announcement) {
        val key = announcement.dismissalKey
        storage.put(KEY_DISMISSED_ANNOUNCEMENT, key)
        _state.update { it.copy(dismissedAnnouncement = key) }
    }

    fun dismissUpdateNudge() {
        val latest = _state.value.config.latestVersion.android ?: return
        storage.put(KEY_DISMISSED_UPDATE, latest)
        _state.update { it.copy(dismissedUpdate = latest) }
    }

    /** Marks a message shown here and, when signed in, on the server so Tower counts the read. */
    fun markRead(message: RemoteMessage) {
        synchronized(storage) {
            storage.put(KEY_SHOWN_MESSAGES, RemoteMessage.remember(shownIds(), message.id).joinToString(","))
        }
        _state.update { s -> s.copy(pendingMessages = s.pendingMessages.filterNot { it.id == message.id }) }
        scope.launch { quietly { transport.markRead(message.id) } }
    }

    private fun shownIds(): List<String> =
        storage.get(KEY_SHOWN_MESSAGES)?.split(',')?.filter { it.isNotEmpty() }.orEmpty()

    private suspend fun <T> quietly(block: suspend () -> T): T? = try {
        block()
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        null
    }

    companion object {
        const val THROTTLE_MILLIS = 30_000L
        /** A real config is a few hundred bytes; anything huge is not worth keeping. */
        private const val MAX_CACHED_CHARS = 256 * 1024

        const val KEY_CONFIG = "config.v1"
        const val KEY_SHOWN_MESSAGES = "shownMessages"
        const val KEY_DISMISSED_ANNOUNCEMENT = "dismissedAnnouncement"
        const val KEY_DISMISSED_UPDATE = "dismissedUpdate"
        const val KEY_INSTALL_ID = "installId"

        private const val REPORT_PENDING = 0
        private const val REPORT_SENDING = 1
        private const val REPORT_DONE = 2
    }
}
