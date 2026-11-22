package com.kovamaps.android.data.sync

import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.data.store.LocalStore
import io.github.jan.supabase.auth.status.SessionStatus
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.FlowPreview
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
                        if (_account.value?.id != previous) sync()
                    }
                    is SessionStatus.NotAuthenticated -> _account.value = null
                    else -> Unit
                }
            }
        }
        scope.launch {
            store.changes.debounce(2_000).collect { sync() }
        }
        // When Tower turns sync back on, what was edited during the pause goes up at once
        // instead of waiting for the next edit or the next return to the app.
        scope.launch {
            com.kovamaps.android.data.remote.RemoteFlags.changes
                .map { com.kovamaps.android.data.remote.RemoteFlags.allows(com.kovamaps.android.data.remote.RemoteConfig.Feature.SYNC) }
                .distinctUntilChanged().drop(1).filter { it }.collect { sync() }
        }
    }

    private var lastForegroundSync = 0L

    /** Resume fires for every dialog and share sheet that closes; one sync a minute is plenty. */
    fun onForeground() {
        val now = android.os.SystemClock.elapsedRealtime()
        if (lastForegroundSync != 0L && now - lastForegroundSync < 60_000) return
        lastForegroundSync = now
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
                        // The same account would only fail the same way again straight away.
                        passRequested.set(false)
                        break
                    }
                }
            } finally {
                passMutex.unlock()
            }
        }
    }

    private enum class PassEnd { DONE, STOPPED, FAILED }

    private suspend fun pass(account: Account): PassEnd {
        _status.value = Status.Syncing
        try {
            if (!store.loaded.value) store.loaded.first { it }
            // Asked again after every wait: the switch can go off (or maintenance come
            // on) while a step is suspended, and a pass that started allowed must not
            // then start a request.
            if (!allowed) return paused()
            val remote = backend.pull(account.id)
            if (_account.value?.id != account.id) return paused()
            // A pull that was already in the air is let finish; nothing is done with it.
            if (!allowed) return paused()
            val local = SyncSnapshot(store.favorites.value, store.recents.value, LocalStore.isoNow())
            val base = store.syncBase(account.id)
            val merged = SyncSnapshot.merged(local, remote, base, LocalStore.isoNow())
            if (!merged.hasSameContent(local)) store.applySynced(merged.favorites, merged.recents)
            if (!merged.hasSameContent(remote)) {
                // The base is left as it was, so the next allowed pass merges and pushes this again.
                if (!allowed) return paused()
                backend.push(merged, account.id)
            }
            store.saveSyncBase(account.id, merged)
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

    /** A pass that stops part-way is not an error and must not leave "Syncing" on screen. */
    private fun paused(): PassEnd {
        _status.value = Status.Idle
        return PassEnd.STOPPED
    }
}
