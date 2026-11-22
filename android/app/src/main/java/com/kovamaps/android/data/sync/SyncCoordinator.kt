package com.kovamaps.android.data.sync

import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.data.store.LocalStore
import io.github.jan.supabase.auth.status.SessionStatus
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
import kotlinx.coroutines.sync.withLock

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
    private var needsAnotherPass = false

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

    suspend fun sync() {
        val account = _account.value ?: return
        if (!backend.isConfigured) return
        // Tower's switch (or maintenance): no pull and no push. Local edits wait for the next pass.
        if (!allowed) return
        if (passMutex.isLocked) {
            needsAnotherPass = true
            return
        }
        passMutex.withLock {
            do {
                needsAnotherPass = false
                if (!allowed) return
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
                } catch (e: Exception) {
                    _status.value = Status.Error(e.message ?: "Sync failed")
                    return
                }
            } while (needsAnotherPass)
        }
    }

    /** Tower's `sync` switch, with maintenance once Tower has confirmed it this launch. */
    private val allowed: Boolean get() = RemoteFlags.allows(RemoteConfig.Feature.SYNC)

    /** A pass that stops part-way is not an error and must not leave "Syncing" on screen. */
    private fun paused() {
        _status.value = Status.Idle
    }
}
