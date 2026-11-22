package com.kovamaps.android.data.sync

import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.data.store.LocalStore
import io.github.jan.supabase.auth.status.SessionStatus
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Keeps [LocalStore] and the server in step. Every pass: pull, three-way merge against the
 * base this device last agreed on, apply locally, push if the server is behind. Runs at
 * sign-in, when the app returns to the foreground, and debounced after local edits.
 */
class SyncCoordinator(
    private val store: LocalStore,
    private val backend: SupabaseBackend,
    private val scope: CoroutineScope,
) {
    sealed interface Status {
        data object Idle : Status
        data object Syncing : Status
        data class Error(val message: String) : Status
    }

    private val _status = MutableStateFlow<Status>(Status.Idle)
    val status: StateFlow<Status> = _status

    private val _account = MutableStateFlow<Account?>(null)
    val account: StateFlow<Account?> = _account

    val isConfigured: Boolean get() = backend.isConfigured

    private val passMutex = Mutex()
    /** A pass was asked for and has not started. Atomic: asked from any thread, taken by the pass loop. */
    private val passRequested = AtomicBoolean(false)

    @OptIn(FlowPreview::class)
    fun start() {
        if (!backend.isConfigured) return
        scope.launch {
            backend.sessionStatus.collect { status ->
                when (status) {
                    is SessionStatus.Authenticated -> {
                        val previous = _account.value?.id
                        _account.value = backend.currentAccount()
                        // Asked for, never waited for: this collector has to stay free to hear
                        // the next sign-in or sign-out while a pull hangs, or the pass in the
                        // air would go on believing in an account that has already left.
                        if (_account.value?.id != previous) requestSync()
                    }
                    is SessionStatus.NotAuthenticated -> _account.value = null
                    else -> Unit
                }
            }
        }
        scope.launch {
            store.changes.debounce(2_000).collect { requestSync() }
        }
        // When Tower turns sync back on, what was edited during the pause goes up at once
        // instead of waiting for the next edit or the next return to the app.
        scope.launch {
            com.kovamaps.android.data.remote.RemoteFlags.changes
                .map { com.kovamaps.android.data.remote.RemoteFlags.allows(com.kovamaps.android.data.remote.RemoteConfig.Feature.SYNC) }
                .distinctUntilChanged().drop(1).filter { it }.collect { requestSync() }
        }
    }

    private var lastForegroundSync = 0L

    /** Resume fires for every dialog and share sheet that closes; one sync a minute is plenty. */
    fun onForeground() {
        val now = android.os.SystemClock.elapsedRealtime()
        if (lastForegroundSync != 0L && now - lastForegroundSync < 60_000) return
        lastForegroundSync = now
        requestSync()
    }

    /**
     * Asks for a pass on the coordinator's own scope and returns at once. What screens call: a
     * pass run in a screen's scope dies with the screen, and if it was holding the lock with
     * someone else's request queued behind it, that request would be left with nobody to run it.
     */
    fun requestSync() {
        scope.launch { sync() }
    }

    suspend fun signInWithGoogle() {
        if (!backend.isConfigured) {
            _status.value = Status.Error("Accounts are not configured in this build.")
            return
        }
        try {
            backend.signInWithGoogle()
        } catch (e: Exception) {
            _status.value = Status.Error(e.message ?: "Sign-in failed")
        }
    }

    suspend fun signOut() {
        _account.value?.let { store.clearSyncBase(it.id) }
        runCatching { backend.signOut() }
        _account.value = null
        _status.value = Status.Idle
    }

    /** Throws, and leaves the user signed in, if the server could not delete the account. */
    suspend fun deleteAccount() {
        val account = _account.value ?: return
        backend.deleteAccount()
        store.clearSyncBase(account.id)
        _account.value = null
        _status.value = Status.Idle
    }

    /**
     * Asks for a pass. While one is running the request is queued, and the running pass (or
     * whoever finds the queue next) answers it for whoever is signed in by then: a pass that
     * stops because the account changed under it must still leave the new account synced.
     */
    suspend fun sync() {
        if (_account.value == null) return
        if (!backend.isConfigured) return
        // Tower's switch (or maintenance): no pull and no push. Local edits wait for the next pass.
        if (!allowed) return
        passRequested.set(true)
        // Tried again after every release: a request that arrived between a pass reading the
        // queue empty and letting go of the lock found the lock held and left, so it is picked
        // up here. Whoever holds the lock does the same, so no request is ever left behind.
        while (passRequested.get()) {
            if (!passMutex.tryLock()) return
            try {
                while (passRequested.getAndSet(false)) {
                    // Read now, not when the request was made: this may be the next account's pass.
                    val account = _account.value ?: break
                    if (!allowed) break
                    if (pass(account) == PassEnd.FAILED && _account.value?.id == account.id) {
                        // The same account would only fail the same way again straight away,
                        // so this loop stops. But a request that arrived during the failed
                        // pass (an edit, most likely) was never answered: it gets one more
                        // pass after a short wait, instead of being dropped until the next
                        // edit or return to the app.
                        if (passRequested.getAndSet(false)) retryLater(account.id)
                        break
                    }
                }
            } catch (e: CancellationException) {
                // Whoever called this was cancelled while holding the lock. A request queued
                // behind it found the lock held and left, counting on this loop: it is handed
                // to the coordinator's own scope instead of being left with nobody to run it.
                if (passRequested.get()) requestSync()
                throw e
            } finally {
                passMutex.unlock()
            }
        }
    }

    private var retry: Job? = null

    /**
     * One retry, [RETRY_BACKOFF_MILLIS] from now, for the account whose pass failed with a
     * request waiting. Only ever called with the pass lock held, so one at a time; a retry
     * already waiting covers the new request too. A retry that fails with nothing new asked
     * during it schedules nothing, so this cannot loop on a server that is down.
     */
    private fun retryLater(accountId: String) {
        if (retry?.isActive == true) return
        retry = scope.launch {
            delay(RETRY_BACKOFF_MILLIS)
            retry = null
            if (_account.value?.id == accountId) sync()
        }
    }

    private enum class PassEnd { DONE, STOPPED, FAILED }

    /** Whether [account] is still the one signed in. Asked after every wait and before every write. */
    private fun stillSignedIn(account: Account): Boolean = _account.value?.id == account.id

    private suspend fun pass(account: Account): PassEnd {
        _status.value = Status.Syncing
        try {
            if (!store.loaded.value) store.loaded.first { it }
            // Asked again after every wait: the switch can go off (or maintenance come
            // on) while a step is suspended, and a pass that started allowed must not
            // then start a request. The same for the account: whoever was signed in when
            // the step began may have signed out, or someone else in, by the time it ends.
            if (!stillSignedIn(account)) return paused()
            if (!allowed) return paused()
            val remote = backend.pull(account.id)
            if (!stillSignedIn(account)) return paused()
            // A pull that was already in the air is let finish; nothing is done with it.
            if (!allowed) return paused()
            val base = store.syncBase(account.id)
            if (!stillSignedIn(account)) return paused()
            // Read after the last wait, so the merge is of the lists as they are now, and
            // nothing suspends between here and the write below.
            val local = SyncSnapshot(store.favorites.value, store.recents.value, LocalStore.isoNow())
            val merged = SyncSnapshot.merged(local, remote, base, LocalStore.isoNow())
            // One account's places must never be written into the lists of the next.
            if (!stillSignedIn(account)) return paused()
            if (!merged.hasSameContent(local)) store.applySynced(merged.favorites, merged.recents)
            if (!merged.hasSameContent(remote)) {
                // The base is left as it was, so the next allowed pass merges and pushes this again.
                if (!allowed) return paused()
                if (!stillSignedIn(account)) return paused()
                backend.push(merged, account.id)
            }
            // Keyed by account, and true of that account's server row whoever is here now.
            store.saveSyncBase(account.id, merged)
            if (!stillSignedIn(account)) return paused()
            _status.value = Status.Idle
            return PassEnd.DONE
        } catch (e: CancellationException) {
            _status.value = Status.Idle
            throw e
        } catch (e: Exception) {
            _status.value = Status.Error(e.message ?: "Sync failed")
            return PassEnd.FAILED
        }
    }

    /** Tower's `sync` switch, with maintenance once Tower has confirmed it this launch. */
    private val allowed: Boolean get() = RemoteFlags.allows(RemoteConfig.Feature.SYNC)

    companion object {
        /** How long a request left unanswered by a failed pass waits for its one retry. */
        const val RETRY_BACKOFF_MILLIS = 15_000L
    }

    /** A pass that stops part-way is not an error and must not leave "Syncing" on screen. */
    private fun paused(): PassEnd {
        _status.value = Status.Idle
        return PassEnd.STOPPED
    }
}
