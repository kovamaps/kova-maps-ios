package com.kovamaps.android.data.remote

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.IOException
import java.time.Instant
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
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

/**
 * One page of the messages request and the account whose token it was sent with (null: the anon
 * key). [attempts] is how many HTTP requests it took: two when a rejected session was tried
 * again with the anon key.
 */
data class MessagesReply(val body: String, val accountId: String?, val attempts: Int = 1)

/** The four requests of the contract. Every one may throw; the service treats that as "no news". */
interface RemoteTransport {
    val isConfigured: Boolean
    /** Body of `GET /app_config?select=key,value`. */
    suspend fun config(): String
    /**
     * `GET /app_messages?...&order=created_at.asc,id.asc&limit=20`: the oldest rows, or with
     * [after] the rows that follow that one in the same order.
     * Row-level security decides the rows by who asks, so the reply says who that was.
     *
     * Sends at most [maxAttempts] HTTP requests: with only one left, a rejected session is the
     * answer (it throws) instead of being tried again with the anon key.
     */
    suspend fun messages(after: MessageCursor?, maxAttempts: Int = 2): MessagesReply
    suspend fun report(report: ClientReport)
    /** Who is signed in right now; null when nobody is. */
    fun accountId(): String?
    /** The signed-in account's id, or null for signed out, each time it changes. */
    val accountChanges: Flow<String?>
    /** Records the read for [accountId], and only while that account is still the one signed in. */
    suspend fun markRead(messageId: String, accountId: String)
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
    /** Tower has said, this launch, what maintenance is. Until then a maintenance flag pauses and gates nothing. */
    val maintenanceConfirmed: Boolean = false,
    /**
     * Tower's `min_version` row has been read whole this launch. Until then a minimum (from the
     * copy on disk, or one kept because the row would not parse) blocks nobody: some other row
     * parsing confirms that Tower answered, not what the minimum is.
     */
    val minimumConfirmed: Boolean = false,
    /** Messages not yet shown on this device, oldest first. */
    val pendingMessages: List<RemoteMessage> = emptyList(),
    /**
     * The account [pendingMessages] were fetched for; null when they were fetched signed out,
     * which makes them messages to everyone. They are dropped when someone else signs in or
     * this account signs out, and their reads are only ever recorded for this account.
     */
    val messagesAccount: String? = null,
    val dismissedAnnouncement: String? = null,
    val dismissedUpdate: String? = null,
) {
    enum class Gate { UPDATE, MAINTENANCE }

    fun gate(appVersion: String, navigating: Boolean): Gate? =
        gate(
            (if (maintenanceConfirmed) config else config.withoutMaintenance()).let { if (minimumConfirmed) it else it.withoutMinimum() },
            appVersion, confirmedThisLaunch, navigating,
        )

    /** The "update available" nudge, until dismissed for this particular latest version. */
    fun showsUpdateNudge(appVersion: String, navigating: Boolean): Boolean =
        !navigating && (if (minimumConfirmed) config else config.withoutMinimum()).updateAvailable(appVersion) &&
            config.latestVersion.android != dismissedUpdate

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
         * Both rules follow the iPhone app, the reference implementation, where the written
         * contract is silent or looser.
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

    /** Guards the shown ids and every change to the pending messages, so neither can be written from a stale read. */
    private val messageLock = Any()
    private var shown: List<String> = storage.get(KEY_SHOWN_MESSAGES)?.split(',')?.filter { it.isNotEmpty() }.orEmpty()
    /** One messages fetch at a time: the refresh, a sign-in and an emptied backlog can all ask. */
    private val messageFetch = Mutex()
    /** The last fetch stopped on a full page, so there may be more behind the cards now waiting. */
    private var moreMessages = false
    /** Who the last successful messages fetch was made as. */
    private var fetchedAs: FetchedAs? = null
    private val watchingAccount = AtomicBoolean(false)

    /**
     * Where the next messages fetch picks up, when the last one used its whole page budget
     * without reaching an unread row or the end; null to start from the oldest row. Only read
     * and written inside [messageFetch].
     */
    private var resumeAt: Resume? = null

    private class FetchedAs(val accountId: String?)
    private class Resume(val after: MessageCursor, val accountId: String?)
    private class Fetched(val messages: List<RemoteMessage>, val accountId: String?, val more: Boolean)

    init {
        // The copy on disk: its explicit switches apply now, its maintenance flag not until Tower repeats it.
        RemoteFlags.set(_state.value.config, confirmed = false)
    }

    /** Launch and every return to the foreground. Never blocks the caller. */
    fun onForeground() {
        scope.launch { refresh() }
    }

    /**
     * Refreshes in the background when the last fetch is older than [maxAgeMillis]. Called as
     * Google is used, so a switch Tower flips (the Google kill switch above all) reaches a
     * session that has been open for hours within that time, not at its next launch.
     */
    fun refreshIfOlderThan(maxAgeMillis: Long) {
        // Measured from the last reply Tower really answered, not the last attempt. While it
        // doesn't answer, attempts back off: 30 s, 1, 2, 4… minutes, up to [maxAgeMillis], so
        // every phone doesn't keep hammering a struggling server.
        val now = elapsedMillis()
        val go = synchronized(staleLock) {
            val stale = lastAnswered.let { it == null || now - it >= maxAgeMillis }
            if (!stale || now < staleRetryAt) return@synchronized false
            staleRetryAt = now + minOf(THROTTLE_MILLIS shl minOf(staleTries, 10), maxAgeMillis)
            staleTries++
            true
        }
        if (go) scope.launch {
            // Nothing was asked (no Tower set up): the attempt isn't spent, so the backoff doesn't
            // grow without a request. One already under way counts: it is asking Tower.
            if (!refresh(force = true)) synchronized(staleLock) { staleTries = maxOf(0, staleTries - 1); staleRetryAt = 0L }
        }
    }

    private val staleLock = Any()
    /** When Tower's config last came back with something read in it. */
    @Volatile private var lastAnswered: Long? = null
    private var staleRetryAt = 0L
    private var staleTries = 0

    /** The maintenance screen's "Try again". */
    fun retry() {
        scope.launch { refresh(force = true) }
    }

    /**
     * Refreshes unless it did so in the last 30 seconds; [force] skips that throttle. Config and
     * messages are fetched side by side and fail on their own. True when Tower is being asked
     * (by this call, or by one already under way); false when nothing was asked (throttled, or
     * no Tower set up).
     */
    suspend fun refresh(force: Boolean = false): Boolean {
        if (!transport.isConfigured) return false
        if (!fetching.tryLock()) return true
        try {
            synchronized(throttleLock) {
                val now = elapsedMillis()
                val last = lastFetch
                if (!force && last != null && now - last < THROTTLE_MILLIS) return false
                lastFetch = now
            }
            watchAccount()
            _refreshing.value = true
            coroutineScope {
                launch {
                    quietly { transport.config() }?.let { text ->
                        RemoteConfig.parseReply(text, previous = _state.value.config)?.let(::apply)
                    }
                    reportOnce()
                }
                launch { fetchMessages() }
            }
            return true
        } finally {
            _refreshing.value = false
            fetching.unlock()
        }
    }

    /**
     * Puts a reply in force and on disk. Only config fetches call this, one at a time. A reply in
     * which no key parsed is not Tower's word: whatever it kept from the last good copy stays
     * as unconfirmed as it was, so it can neither raise a gate nor start a maintenance pause.
     */
    private fun apply(reply: RemoteConfig.Companion.Reply) {
        // A reply in which nothing parsed (an empty list from a server in trouble) is not
        // Tower's word, so it doesn't count as fresh: the stale path keeps asking.
        if (reply.parsedKeys > 0) synchronized(staleLock) {
            lastAnswered = elapsedMillis()
            staleTries = 0
            staleRetryAt = 0L
        }
        val confirmed = _state.value.confirmedThisLaunch || reply.parsedKeys > 0
        // Maintenance needs Tower's own word on maintenance this launch: a reply whose
        // maintenance row was unreadable kept the cached value, and another row parsing does not
        // vouch for it. Once confirmed this launch it stays so through a later broken row.
        val maintenanceConfirmed = _state.value.maintenanceConfirmed || (reply.parsedKeys > 0 && reply.maintenanceRead)
        // The same for the minimum version, which locks the whole app: only Tower's own
        // `min_version` row, read whole this launch, lets a minimum block.
        val minimumConfirmed = _state.value.minimumConfirmed || reply.minimumRead
        RemoteFlags.set(reply.config, maintenanceConfirmed)
        _state.update {
            it.copy(config = reply.config, confirmedThisLaunch = confirmed, maintenanceConfirmed = maintenanceConfirmed, minimumConfirmed = minimumConfirmed)
        }
        // The config in force, not the raw text: a broken row must not replace a good one on disk.
        val text = RemoteConfig.encode(reply.config)
        if (text.length <= MAX_CACHED_CHARS) storage.put(KEY_CONFIG, text)
    }

    // MARK: - Messages

    /** [unlessFetchedAs]: skip when the last fetch was already made as that account. */
    private suspend fun fetchMessages(unlessFetchedAs: FetchedAs? = null) {
        messageFetch.withLock {
            if (unlessFetchedAs != null && fetchedAs?.let { it.accountId == unlessFetchedAs.accountId } == true) return
            val fetched = quietly { unreadFromServer() } ?: return
            synchronized(messageLock) {
                // Someone signed out or switched account while the request was in the air: these
                // rows were chosen for the account that asked, not for whoever is here now.
                if (fetched.accountId != null && fetched.accountId != transport.accountId()) return
                fetchedAs = FetchedAs(fetched.accountId)
                moreMessages = fetched.more
                // Filtered inside the update, against the shown ids as they are now: a "Got it"
                // that landed while the request was out is not undone.
                _state.update { it.copy(pendingMessages = RemoteMessage.unread(fetched.messages, shown), messagesAccount = fetched.accountId) }
            }
        }
    }

    /**
     * Pages through the live messages, oldest first, until a page holds one this device has not
     * shown, or the rows run out. The server's page is 20 rows whatever has been shown here, so
     * once the first 20 are dismissed the 21st is only reachable by asking further in.
     *
     * "Further in" is the rows after the last one seen, by the list's own order, never a count
     * of rows: live rows expire, and a count would then step over the row that moved up.
     *
     * There is no fixed depth at which the search gives up: the oldest live rows can all be ones
     * already shown here, however many that is, with the unread one right behind them. One fetch
     * sends at most [MAX_PAGES_PER_FETCH] HTTP requests, counting a start-over and every second
     * attempt the transport makes with the anon key after a rejected session; when that is not
     * enough, the next fetch carries on from where this one stopped instead of walking the same
     * rows again.
     *
     * A page asked for after a place must lie wholly after it, every row of it, whether the place
     * came from the page before or was kept from the last fetch. One that does not (a server that ignored the
     * filter, say, and sent the oldest rows again) is not an answer: nothing is shown from it
     * and the walk does not follow it.
     */
    private suspend fun unreadFromServer(): Fetched? {
        val resume = resumeAt
        var after = resume?.after
        var accountId: String? = null
        var first = true
        var spent = 0
        // What the last request cost. A walk whose every page needs the second attempt stops
        // while two requests are still left; otherwise the transport is told how many remain.
        var cost = 1
        while (spent + cost <= MAX_PAGES_PER_FETCH) {
            val reply = transport.messages(after, maxAttempts = MAX_PAGES_PER_FETCH - spent)
            cost = reply.attempts.coerceAtLeast(1)
            spent += cost
            if (first) {
                first = false
                accountId = reply.accountId
                // The place was kept for another account's rows: these start from the oldest,
                // and the request just made counts against this fetch like any other.
                if (resume != null && resume.accountId != accountId) {
                    resumeAt = null
                    if (after != null) {
                        after = null
                        first = true
                        continue
                    }
                }
            } else if (reply.accountId != accountId) {
                return null
            }
            val page = RemoteMessage.parsePage(reply.body) ?: return null
            // Checked before anything of the page is used, shown rows included.
            val asked = after
            if (asked != null && !page.liesAfter(asked)) return null
            val unread = RemoteMessage.unread(page.messages, synchronized(messageLock) { shown })
            // Counted in rows as the server sent them, usable or not: that is what its limit counts.
            val full = page.rows >= RemoteMessage.PAGE_SIZE
            if (unread.isNotEmpty() || !full) {
                // Found, or the end. Either way the next fetch starts over from the oldest row:
                // what was found is still unread until its card is dismissed.
                resumeAt = null
                return Fetched(unread, accountId, more = full)
            }
            // A full page with no row to carry on from cannot be walked past. Not an answer:
            // what is on screen stays.
            after = page.last ?: return null
        }
        // Only a walk that got somewhere, as the account it ended as, is worth carrying on.
        resumeAt = after?.takeIf { !first }?.let { Resume(it, accountId) }
        return Fetched(emptyList(), accountId, more = true)
    }

    /** Starts following sign-in and sign-out, once, at the first refresh (not at app start). */
    private fun watchAccount() {
        if (!watchingAccount.compareAndSet(false, true)) return
        scope.launch { quietly { transport.accountChanges.collect(::onAccount) } }
    }

    /**
     * A message fetched for one account must not wait for the next: it may have been sent to
     * that person alone, and its read would be recorded under the wrong name. Messages fetched
     * signed out went to everyone, so they stay. Either way the new account gets its own fetch.
     */
    private fun onAccount(accountId: String?) {
        synchronized(messageLock) {
            _state.update { s ->
                if (s.messagesAccount != null && s.messagesAccount != accountId) s.copy(pendingMessages = emptyList(), messagesAccount = null) else s
            }
        }
        scope.launch { fetchMessages(unlessFetchedAs = FetchedAs(accountId)) }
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

    /**
     * Marks a message shown here and, when it was fetched for the account still signed in, on the
     * server so Tower counts the read.
     */
    fun markRead(message: RemoteMessage) {
        var account: String? = null
        var fetchMore = false
        synchronized(messageLock) {
            shown = RemoteMessage.remember(shown, message.id)
            storage.put(KEY_SHOWN_MESSAGES, shown.joinToString(","))
            _state.update { s ->
                account = s.messagesAccount
                s.copy(pendingMessages = s.pendingMessages.filterNot { it.id == message.id })
            }
            // The last card of a full page: the rest of the backlog is behind it.
            fetchMore = moreMessages && _state.value.pendingMessages.isEmpty()
        }
        account?.let { id -> scope.launch { quietly { transport.markRead(message.id, id) } } }
        if (fetchMore) scope.launch { fetchMessages() }
    }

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
        /**
         * The most HTTP requests one fetch sends for pages (a page that needs a second attempt
         * with the anon key costs two): twice what the remembered shown ids can fill, so the
         * usual backlog is walked in one go and a longer one over the next fetches.
         */
        const val MAX_PAGES_PER_FETCH = 2 * RemoteMessage.SHOWN_CAP / RemoteMessage.PAGE_SIZE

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
