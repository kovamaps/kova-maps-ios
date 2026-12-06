package com.kovamaps.android.data.sync

import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.data.store.LocalStore
import io.github.jan.supabase.auth.status.SessionStatus
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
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
import kotlinx.coroutines.sync.withLock
import kotlin.coroutines.coroutineContext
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

    /**
     * Who is signed in, and which sign-in this is. The number goes up every time the session
     * changes (in, out, someone else, or the same person signed in afresh), so the same person
     * signing out and back in is a new sign-in too: a pass belongs to the sign-in it started
     * under, not to an account id. [sessionKey] is the backend's own name for that session
     * ([AuthSession.key]); a refreshed token keeps it.
     */
    private class SignIn(val account: Account?, val sessionKey: String?, val generation: Long)

    /** Written only with [accountLock] held; read from anywhere. */
    @Volatile private var signIn = SignIn(null, null, 0)

    /**
     * Held to change who is signed in, and by a pass from its last check of the sign-in to the
     * end of its writes (the lists, the push, the base). So a pass either commits whole for the
     * sign-in it started under, or sees that the sign-in changed and writes nothing. The pull
     * is made outside it: a sign-out is heard at once however long a pull hangs.
     */
    private val accountLock = Mutex()

    /**
     * Makes [next] the signed-in session, and its lists the ones on screen. Call with [accountLock] held. A different session (or
     * none) is a new generation, which also ends the retry the old one was waiting on and takes
     * the old one's error off the screen. Returns whether a new session is now signed in.
     */
    private suspend fun changeAccount(next: AuthSession?): Boolean {
        // The lists on screen follow the account. One that has left this phone (signed out,
        // replaced by someone else, its session gone) takes its places with it; the guest's
        // stay. Read from the store, not from [signIn]: after a restart the store remembers
        // whose lists it was showing, and a session that did not come back must still clear them.
        val nextOwner = next?.account?.id
        store.owner.value?.takeIf { it != nextOwner }?.let { store.clearAccount(it) }
        if (store.owner.value != nextOwner) store.switchTo(nextOwner)
        val changed = next?.account?.id != signIn.account?.id || next?.key != signIn.sessionKey
        if (changed) {
            signIn = SignIn(next?.account, next?.key, signIn.generation + 1)
            synchronized(retryLock) { retry?.cancel(); retry = null }
            if (_status.value is Status.Error) _status.value = Status.Idle
        } else {
            signIn = SignIn(next?.account, next?.key, signIn.generation)
        }
        _account.value = next?.account
        return changed && next != null
    }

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
                        // Read with the lock held, and from the backend as it is now, not from
                        // the event: by the time the lock is free (a pass may be pushing) the
                        // session this event announced may already have been replaced.
                        val isNewSignIn = accountLock.withLock { changeAccount(backend.currentSession()) }
                        // Asked for, never waited for: this collector has to stay free to hear
                        // the next sign-in or sign-out while a pull hangs, or the pass in the
                        // air would go on believing in an account that has already left.
                        if (isNewSignIn) requestSync()
                    }
                    is SessionStatus.NotAuthenticated -> accountLock.withLock { changeAccount(null) }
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

    /** The browser came back with [link]; finishes the sign-in, or shows why it did not. */
    suspend fun completeSignIn(link: String) {
        try {
            backend.completeSignIn(link)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            _status.value = Status.Error(e.message ?: "Sign-in failed")
        }
    }

    /**
     * Runs to its end whatever happens to the caller: the wait for the lock can be as long as a
     * push, and a sheet closed during it must not leave the person signed in after all.
     */
    suspend fun signOut() = withContext(NonCancellable) {
        // The account's places are about to leave the phone: an edit not yet pushed gets one
        // short chance to reach the server first. A pass already running is waited for below.
        kotlinx.coroutines.withTimeoutOrNull(SIGN_OUT_PUSH_MILLIS) { sync() }
        // Under the lock, so a pass in the middle of its writes finishes them first and none
        // starts them after: the base cleared here is not saved back by a pass still in the air.
        accountLock.withLock {
            val leaving = signIn.account
            changeAccount(null)
            // Its lists and base leave the phone with it (changeAccount already did, when the
            // store was showing them; this covers a store that was not).
            leaving?.let { store.clearAccount(it.id) }
        }
        runCatching { backend.signOut() }
        _status.value = Status.Idle
    }

    /** Places kept on this phone while signed out, which [importGuestPlaces] can add to the account. */
    val guestPlaces: StateFlow<Int> get() = store.guestCount

    /**
     * Adds the places kept while signed out to the signed-in account, when the person asks.
     * Under the account lock, so they can only ever join the account that is signed in now.
     */
    suspend fun importGuestPlaces(): Int {
        val added = accountLock.withLock {
            val account = signIn.account ?: return 0
            if (store.owner.value != account.id) return 0
            store.importGuest()
        }
        if (added > 0) requestSync()
        return added
    }

    /** Throws, and leaves the user signed in, if the server could not delete the account. */
    suspend fun deleteAccount() {
        val account = signIn.account ?: return
        backend.deleteAccount()
        accountLock.withLock {
            if (signIn.account?.id == account.id) changeAccount(null)
            store.clearAccount(account.id)
        }
        _status.value = Status.Idle
    }

    /**
     * Asks for a pass. While one is running the request is queued, and the running pass (or
     * whoever finds the queue next) answers it for whoever is signed in by then: a pass that
     * stops because the account changed under it must still leave the new account synced.
     */
    suspend fun sync() {
        if (signIn.account == null) return
        if (!backend.isConfigured) return
        // Tower's switch (or maintenance): no pull and no push. Local edits wait for the next pass.
        if (!allowed) return
        passRequested.set(true)
        // Tried again after every release: a request that arrived between a pass reading the
        // queue empty and letting go of the lock found the lock held and left, so it is picked
        // up here. Whoever holds the lock does the same, so no request is ever left behind.
        while (passRequested.get()) {
            if (!passMutex.tryLock()) return
            var cancelled = false
            try {
                while (passRequested.getAndSet(false)) {
                    // Read now, not when the request was made: this may be the next account's pass.
                    val current = signIn
                    if (current.account == null) break
                    if (!allowed) break
                    if (pass(current) == PassEnd.FAILED && signIn.generation == current.generation) {
                        // The same sign-in would only fail the same way again straight away,
                        // so this loop stops. But a request that arrived during the failed
                        // pass (an edit, most likely) was never answered: it gets one more
                        // pass after a short wait, instead of being dropped until the next
                        // edit or return to the app.
                        if (passRequested.getAndSet(false) && !retryLater(current.generation)) {
                            // Someone else signed in between the check above and here, so the
                            // request just taken may be theirs. It goes back, for their pass.
                            passRequested.set(true)
                            continue
                        }
                        break
                    }
                }
            } catch (e: CancellationException) {
                cancelled = true
                throw e
            } finally {
                passMutex.unlock()
                // Whoever called this was cancelled while holding the lock. A request queued
                // behind it found the lock held and left, counting on this loop: it is handed
                // to the coordinator's own scope instead of being left with nobody to run it.
                // Only once the lock is free: a worker started while it was still held could
                // find it held, leave as well, and the request would be lost for good.
                if (cancelled && passRequested.get()) requestSync()
            }
        }
    }

    private val retryLock = Any()
    /** Guarded by [retryLock]. Belongs to one sign-in: [changeAccount] cancels it for the next. */
    private var retry: Job? = null

    /**
     * One retry, [RETRY_BACKOFF_MILLIS] from now, for the sign-in whose pass failed with a
     * request waiting; a retry already waiting covers the new request too. A new sign-in ends
     * the old one's retry, so the timer found waiting here is always this sign-in's own, and
     * one account's wait never stands in for another's. A retry that fails with nothing new
     * asked during it schedules nothing, so this cannot loop on a server that is down.
     *
     * Returns false, scheduling nothing, when [generation] is no longer the sign-in.
     */
    private fun retryLater(generation: Long): Boolean = synchronized(retryLock) {
        if (signIn.generation != generation) return false
        if (retry?.isActive == true) return true
        retry = scope.launch {
            delay(RETRY_BACKOFF_MILLIS)
            val me = coroutineContext[Job]
            synchronized(retryLock) { if (retry === me) retry = null }
            if (signIn.generation == generation) sync()
        }
        true
    }

    private enum class PassEnd { DONE, STOPPED, FAILED }

    /** Whether [started] is still the sign-in. Asked after every wait and before every write. */
    private fun isCurrent(started: SignIn): Boolean = signIn.generation == started.generation

    /**
     * Whether the backend's session, as it is this moment, is the one [started] was made from.
     * The coordinator only learns of a new session when its collector hears of it, which is
     * after the backend already holds it: until then [isCurrent] still says yes. So the writes
     * also ask the backend itself, with [accountLock] held.
     */
    private fun backendHolds(started: SignIn): Boolean {
        val session = backend.currentSession() ?: return false
        return session.account.id == started.account?.id && session.key == started.sessionKey
    }

    private suspend fun pass(started: SignIn): PassEnd {
        val account = started.account ?: return PassEnd.STOPPED
        _status.value = Status.Syncing
        try {
            if (!store.loaded.value) store.loaded.first { it }
            // Asked again after every wait: the switch can go off (or maintenance come
            // on) while a step is suspended, and a pass that started allowed must not
            // then start a request. The same for the sign-in: whoever was signed in when
            // the step began may have signed out, or someone else in, by the time it ends.
            if (!isCurrent(started)) return paused()
            if (!allowed) return paused()
            val remote = backend.pull(account.id)
            if (!isCurrent(started)) return paused()
            // A pull that was already in the air is let finish; nothing is done with it.
            if (!allowed) return paused()
            val base = store.syncBase(account.id)
            // Everything written from here on is written with the sign-in held still: nobody
            // can sign out, or in, between the check below and the last write.
            accountLock.withLock {
                // One account's places must never be written into the lists of the next.
                if (!isCurrent(started)) return paused()
                // Nor under a session the backend no longer holds, though nobody has been told
                // yet: what was pulled was pulled for the old one, and a push would go out with
                // the new one's token. The collector's turn comes next and asks for a pass.
                if (!backendHolds(started)) return paused()
                // The switch may have gone off while the base was being read. Nothing has
                // been written yet, so the pass stops whole: no merge into the lists either.
                if (!allowed) return paused()
                // Read after the last wait, so the merge is of the lists as they are now.
                val local = SyncSnapshot(store.favorites.value, store.recents.value, LocalStore.isoNow())
                val merged = SyncSnapshot.merged(local, remote, base, LocalStore.isoNow())
                if (!merged.hasSameContent(local)) store.applySynced(merged.favorites, merged.recents)
                if (!merged.hasSameContent(remote)) backend.push(merged, account.id)
                // Still this sign-in, the lock having been held through the push: a sign-out
                // made meanwhile clears the base after this save, never before it.
                store.saveSyncBase(account.id, merged)
            }
            _status.value = Status.Idle
            return PassEnd.DONE
        } catch (e: CancellationException) {
            _status.value = Status.Idle
            throw e
        } catch (e: Exception) {
            // A failure belongs to the sign-in it happened under. With the lock held, so the
            // answer cannot change between the check and the status: one that has since left
            // (or been replaced in the backend, unheard as yet) shows no error to whoever is here.
            return accountLock.withLock {
                if (isCurrent(started) && backendHolds(started)) {
                    _status.value = Status.Error(e.message ?: "Sync failed")
                    PassEnd.FAILED
                } else {
                    paused()
                }
            }
        }
    }

    /** Tower's `sync` switch, with maintenance once Tower has confirmed it this launch. */
    private val allowed: Boolean get() = RemoteFlags.allows(RemoteConfig.Feature.SYNC)

    companion object {
        /** How long a request left unanswered by a failed pass waits for its one retry. */
        const val RETRY_BACKOFF_MILLIS = 15_000L
        /** How long signing out waits for a last push of unsynced edits. */
        const val SIGN_OUT_PUSH_MILLIS = 5_000L
    }

    /** A pass that stops part-way is not an error and must not leave "Syncing" on screen. */
    private fun paused(): PassEnd {
        _status.value = Status.Idle
        return PassEnd.STOPPED
    }
}
