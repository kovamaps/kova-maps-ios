package com.kovamaps.android.data.sync

import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.data.store.LocalStore
import io.github.jan.supabase.auth.status.SessionStatus
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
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
    private val _sessionGeneration = MutableStateFlow(0L)
    val sessionGeneration: StateFlow<Long> = _sessionGeneration

    /**
     * Changes whenever what is on this phone may belong to a different sign-in: another account,
     * nobody, or the same person signed out and in again (a new session). Unlike
     * [sessionGeneration] it does not change when the account kept offline at launch is confirmed
     * by its own session coming back online: that is the same sign-in, so a drive under way goes
     * on. Trips, route previews and the car screen are bound to it.
     */
    private val _accountEpoch = MutableStateFlow(0L)
    val accountEpoch: StateFlow<Long> = _accountEpoch

    /** As if the same person had signed out and in again: a new [accountEpoch] for the same lists. */
    @androidx.annotation.VisibleForTesting internal fun signedInAfreshForTesting() { _accountEpoch.value = _accountEpoch.value + 1 }

    fun ownsSessionLists(): Boolean {
        val current = signIn
        val held = backend.currentSession()
        return store.loaded.value && (held?.key == current.sessionKey && held?.account?.id == current.account?.id)
    }

    private fun invalidateSession(nextOwner: String?, sameSignIn: Boolean = false) {
        if (!sameSignIn) _accountEpoch.value = _accountEpoch.value + 1
        if (store.loaded.value && store.owner.value == nextOwner) store.renewOwnership() else store.hide()
        signIn = SignIn(null, null, signIn.generation + 1)
        _sessionGeneration.value = signIn.generation
        sessionHooks.forEach { runCatching { it() } }
    }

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
        val changed = next?.account?.id != signIn.account?.id || next?.key != signIn.sessionKey || offline != null
        val nextOwner = next?.account?.id
        if (changed) {
            // First, before the next owner's lists are on screen: what belonged to the session
            // that is ending (the assistant's turn and conversation, Places responses) is
            // dropped, so none of it can read or write the next account's places.
            // The kept account confirmed by its own session: still the same sign-in.
            invalidateSession(nextOwner, sameSignIn = offline != null && signIn.account == null && nextOwner == offline?.id)
            offline = null
            _account.value = null
            synchronized(retryLock) { retry?.cancel(); retry = null }
            if (_status.value is Status.Error) _status.value = Status.Idle
        }
        // The lists on screen follow the session. Another account signing in removes every
        // other account's lists from the phone ([LocalStore.switchTo]); a session that ended
        // without the person asking only hides them (an explicit sign-out or a deletion clears
        // them itself), so places not yet pushed are not lost to a revoked token or a session
        // that would not open. The first call after launch is what lets the store show anything.
        if (!store.loaded.value || store.owner.value != nextOwner) store.switchTo(nextOwner)
        signIn = SignIn(next?.account, next?.key, signIn.generation)
        _account.value = next?.account
        return changed && next != null
    }

    /**
     * The account whose session is kept on this phone but could not be confirmed (offline at
     * launch): its lists are on screen and it can be signed out, but nothing syncs for it.
     * Written only with [accountLock] held.
     */
    @Volatile private var offline: Account? = null

    /** Whether [account] is only kept, not confirmed: offline since launch. */
    val accountUnconfirmed: Boolean get() = offline != null

    /**
     * Puts the kept session back ([SupabaseBackend.restoreSession]), refusing the accounts whose
     * removal is under way. Offline, the kept account's lists are shown, unconfirmed, and the
     * restore is tried again until it works, is refused, or the account changes. Call with
     * [accountLock] held.
     */
    private suspend fun restore(expect: String? = null) {
        val refused = store.pendingRemovals()
        when (val r = backend.restoreSession(refused, expect)) {
            is SupabaseBackend.Restore.Offline -> {
                if (offline?.id != r.account.id) {
                    invalidateSession(r.account.id)
                }
                offline = r.account
                if (!store.loaded.value || store.owner.value != r.account.id) store.switchTo(r.account.id, settle = false)
                _account.value = r.account
                // At launch only; a retry that is still offline just goes round again.
                if (expect == null) retryRestore(r.account.id)
            }
            // Signed in again: the status says so, and the collector takes it from there.
            SupabaseBackend.Restore.Restored -> Unit
            // Nothing kept, or refused for good: no session.
            SupabaseBackend.Restore.None -> if (expect != null || offline != null || !store.loaded.value) changeAccount(backend.currentSession())
        }
    }

    private var restoreRetry: Job? = null

    /** Tries [restore] again for [accountId], waiting longer each time, while it is still the kept account. */
    private fun retryRestore(accountId: String) {
        restoreRetry?.cancel()
        restoreRetry = scope.launch {
            var wait = RETRY_BACKOFF_MILLIS
            while (offline?.id == accountId) {
                delay(wait)
                wait = (wait * 2).coerceAtMost(RESTORE_RETRY_MAX_MILLIS)
                try {
                    accountLock.withLock { if (offline?.id == accountId) restore(expect = accountId) else return@launch }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    // Tried again on the next round.
                }
            }
        }
    }

    /**
     * What the collector does with a session status. Errors (a storage write that failed during
     * a switch) do not end the collector: the switch is tried again for whatever session is held
     * by then, and until it succeeds the store shows nothing.
     */
    private suspend fun hear(status: SessionStatus) {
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
            is SessionStatus.NotAuthenticated -> accountLock.withLock {
                // Offline with a kept session, the SDK holds nothing and says so; that is not
                // a sign-out. A real one goes through [signOut], which ends the offline state.
                if (offline != null && backend.currentSession() == null && !status.isSignOut) return@withLock
                changeAccount(backend.currentSession())
            }
            // A session the SDK held could not be refreshed: kept as it is, lists and all,
            // until it can be; nothing syncs meanwhile (the pull is refused).
            is SessionStatus.RefreshFailure -> Unit
            else -> Unit
        }
    }

    private var resettle: Job? = null

    /** After a failed switch: tries again, waiting longer each time, for the session held then. */
    private fun resettleLater() {
        if (resettle?.isActive == true) return
        resettle = scope.launch {
            var wait = 1_000L
            while (true) {
                delay(wait)
                wait = (wait * 2).coerceAtMost(RESTORE_RETRY_MAX_MILLIS)
                val done = try {
                    val changed = accountLock.withLock { offline == null && changeAccount(backend.currentSession()) }
                    if (changed) requestSync()
                    true
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    false
                }
                if (done) return@launch
            }
        }
    }

    private val passMutex = Mutex()
    /** A pass was asked for and has not started. Atomic: asked from any thread, taken by the pass loop. */
    private val passRequested = AtomicBoolean(false)

    private val started = AtomicBoolean(false)
    private val startup = CompletableDeferred<Unit>()

    /**
     * Starts following the session. Once per process, whoever asks first (the map, a widget,
     * the car): the store shows no lists until this has said whose they are.
     */
    @OptIn(FlowPreview::class)
    fun start() {
        if (!started.compareAndSet(false, true)) return
        if (!backend.isConfigured) {
            // No accounts in this build: the guest's lists are the only ones.
            scope.launch {
                try { accountLock.withLock { changeAccount(null) } } catch (e: CancellationException) { throw e }
                catch (_: Exception) { resettleLater() }
                startup.complete(Unit)
            }
            return
        }
        scope.launch {
            // Before anything is heard of the session: a sign-out or deletion cut short last
            // time is finished, so the account it was for does not come back; then the kept
            // session is put back (the SDK does not do it by itself), refusing any account
            // whose removal is still under way.
            var wait = 1_000L
            while (true) {
                try {
                    accountLock.withLock {
                        finishPendingRemovals()
                        restore()
                    }
                    break
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    _status.value = Status.Error("Waiting for access to the saved account.")
                    delay(wait)
                    wait = (wait * 2).coerceAtMost(RESTORE_RETRY_MAX_MILLIS)
                }
            }
            _status.value = Status.Idle
            startup.complete(Unit)
            backend.sessionStatus.collect { status ->
                try {
                    hear(status)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    resettleLater()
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
        startup.await()
        try {
            backend.signInWithGoogle()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            _status.value = Status.Error(failure(e, "Sign-in failed"))
        }
    }

    /**
     * The browser came back with [link]; finishes the sign-in, or shows why it did not. Under the
     * account lock, so a session cannot be replaced while an account deletion is checking which
     * session the person confirmed it for.
     */
    suspend fun completeSignIn(link: String) {
        startup.await()
        try {
            val changed = accountLock.withLock {
                if (backend.completeSignIn(link)) changeAccount(backend.currentSession()) else false
            }
            if (changed) requestSync()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            _status.value = Status.Error(failure(e, "Sign-in failed"))
        }
    }

    /** Fixed wording for the status; the SDK's own message carries the request's headers. */
    private fun failure(e: Exception, fallback: String): String {
        android.util.Log.w("KovaSync", "$fallback: ${e.javaClass.simpleName} ${com.kovamaps.android.data.net.SafeErrors.scrub(e.message.orEmpty()).take(200)}")
        return com.kovamaps.android.data.net.SafeErrors.text(e, fallback)
    }

    @ConsistentCopyVisibility
    data class SignOutTarget internal constructor(val accountId: String, internal val sessionKey: String?, internal val generation: Long)

    fun signOutTarget(): SignOutTarget? {
        val current = signIn
        val account = current.account ?: offline ?: return null
        return SignOutTarget(account.id, current.sessionKey, current.generation)
    }

    sealed interface SignOutResult {
        data object Done : SignOutResult
        data object Stale : SignOutResult
        /**
         * Signing out would remove [count] changes not yet on the server, and [unreadable] batches
         * of data set aside as unreadable that may hold more (they cannot be opened to tell).
         */
        data class Unsynced(
            val count: Int,
            val target: SignOutTarget,
            val unreadable: Int = 0,
            /** The lists' revision the person was told about: a later edit needs asking again. */
            internal val revision: Long? = null,
        ) : SignOutResult
    }

    /**
     * Signs out and removes the account's lists from the phone. Runs to its end whatever happens
     * to the caller: the wait for the lock can be as long as a push, and a sheet closed during it
     * must not leave the person signed in after all.
     *
     * Edits not yet pushed get one short chance to reach the server first (a pass already running
     * is waited for). If some still have not, nothing happens and [SignOutResult.Unsynced] says
     * how many, unless [confirmed] is that answer, given back: the person has been told and still
     * wants out. From the check to the switch away the account's lists are read-only
     * ([LocalStore.freeze]), so no edit can land between being counted and being deleted; and a
     * confirmation for lists that changed after it was shown is asked again.
     *
     * The session leaves this phone even when the server cannot be told (offline): the SDK's
     * copy is cleared locally whatever the logout call does.
     */
    suspend fun signOut(
        target: SignOutTarget? = signOutTarget(),
        confirmed: SignOutResult.Unsynced? = null,
    ): SignOutResult = withContext(NonCancellable) {
        kotlinx.coroutines.withTimeoutOrNull(SIGN_OUT_PUSH_MILLIS) { syncAndWait() }
        // Under the lock, so a pass in the middle of its writes finishes them first and none
        // starts them after: the base cleared here is not saved back by a pass still in the air.
        // The SDK's session goes under it too, so no refresh heard meanwhile signs the account
        // back in between the lists leaving and the session leaving.
        var credentialsKept = false
        accountLock.withLock {
            val leaving = signIn.account ?: offline
            val held = backend.currentSession()
            if (target == null || target != signOutTarget() ||
                (held != null && (held.key != target.sessionKey || held.account.id != target.accountId))) {
                return@withContext SignOutResult.Stale
            }
            // Read-only from here: an edit can no longer slip in between the count and the delete.
            val revision = store.freeze(target.accountId)
            try {
                val unsynced = store.unsyncedChanges(target.accountId)
                // Set-aside data may hold the only copy of edits: never removed without asking.
                val unreadable = store.unreadableBatches(target.accountId)
                val asked = SignOutResult.Unsynced(unsynced, target, unreadable, revision)
                val agreed = confirmed != null && confirmed.target == target && confirmed.revision == revision &&
                    unsynced <= confirmed.count && unreadable <= confirmed.unreadable
                if ((unsynced > 0 || unreadable > 0) && !agreed) {
                    store.thaw(target.accountId)
                    return@withContext asked
                }
            } catch (e: Throwable) {
                store.thaw(target.accountId)
                throw e
            }
            // In this order, so no failure or crash part-way can leave the session behind: the
            // removal is noted first, then the session leaves (always, even offline), then the
            // lists. The note is taken off only once the session is gone from storage too; a
            // launch after a crash or a failed write in between finishes the removal.
            try {
                leaving?.let { store.markForRemoval(it.id) }
                try {
                    backend.signOut()
                } catch (e: SupabaseBackend.CredentialsKept) {
                    credentialsKept = true
                }
                restoreRetry?.cancel()
                changeAccount(null)
                leaving?.let { store.clearAccount(it.id) }
            } catch (e: Throwable) {
                // Signed out part-way: the removal note finishes it at the next launch. Until
                // then the lists stay as they are, editable again if still on screen.
                store.thaw(target.accountId)
                throw e
            }
            onAccountLeft(leaving)
            if (leaving != null && !credentialsKept) store.unmarkRemoval(leaving.id)
        }
        _status.value = if (credentialsKept) Status.Error(SupabaseBackend.CredentialsKept().message.orEmpty()) else Status.Idle
        SignOutResult.Done
    }

    /** Asks for a pass and waits until no pass is running or queued. */
    private suspend fun syncAndWait() {
        while (true) {
            sync()
            if (passMutex.tryLock()) {
                passMutex.unlock()
                if (!passRequested.get()) return
            } else {
                delay(50)
            }
        }
    }

    /**
     * Finishes what a sign-out or deletion noted ([LocalStore.markForRemoval]) and did not get to
     * finish because the app died part-way: the session, if it is still kept and is that
     * account's, leaves the phone, then the account's lists and what else it left here. Runs
     * once, at launch, with [accountLock] held, before the session is listened to; a sign-in made
     * later is never mistaken for the one that was leaving.
     */
    private var pendingCredentialOwner: String? = null

    private suspend fun finishPendingRemovals() {
        val pending = store.pendingRemovals()
        if (pending.isEmpty()) return
        // A failed SharedPreferences commit can mask the old file in this process. Keep
        // retrying the durable delete even if a subsequent read sees no in-memory session.
        val credentialOwner = pendingCredentialOwner ?: backend.storedAccountId()
        if (credentialOwner in pending) {
            pendingCredentialOwner = credentialOwner
            backend.signOut()
            pendingCredentialOwner = null
        }
        pending.forEach { id ->
            store.clearAccount(id)
            onAccountLeft(Account(id, email = null, displayName = null, provider = null))
            store.unmarkRemoval(id)
        }
    }

    private val sessionHooks = java.util.concurrent.CopyOnWriteArrayList<() -> Unit>()
    private val removalHooks = java.util.concurrent.CopyOnWriteArrayList<suspend (Account) -> Unit>()

    /**
     * [hook] runs, with the account lock held, whenever the session changes (in, out, someone
     * else): state that belongs to one session, such as the assistant's conversation, is dropped.
     */
    fun onSessionChange(hook: () -> Unit) { sessionHooks += hook }

    /** [hook] runs when an account is signed out or deleted here, to remove what it left on the phone. */
    fun onAccountRemoved(hook: suspend (Account) -> Unit) { removalHooks += hook }

    private suspend fun onAccountLeft(account: Account?) {
        account ?: return
        // Each hook runs even if one before it failed; a cancellation is not a failure to hide.
        removalHooks.forEach { hook ->
            try {
                hook(account)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                android.util.Log.w("KovaSync", "Removal hook ${hook.javaClass.name} failed: ${e.javaClass.simpleName}")
            }
        }
    }

    /** Places an earlier build left that no account provably owned, set aside until someone asks for them. */
    val earlierPlaces: StateFlow<Int> get() = store.earlierCount

    /** The owner and sign-in shown when a places action was offered. */
    data class PlacesTarget internal constructor(
        val owner: String?,
        internal val ownership: Long,
        internal val sessionKey: String?,
        internal val generation: Long,
        internal val epoch: Long,
    )

    fun placesTarget(displayedOwner: String?): PlacesTarget? {
        val current = signIn
        val epoch = accountEpoch.value
        val lists = store.snapshot() ?: return null
        val held = backend.currentSession()
        if (lists.owner != displayedOwner || displayedOwner != (current.account ?: offline)?.id ||
            held?.account?.id != current.account?.id || held?.key != current.sessionKey
        ) return null
        return PlacesTarget(lists.owner, lists.ownership, current.sessionKey, current.generation, epoch)
    }

    private fun stillShows(target: PlacesTarget) = placesTarget(target.owner) == target

    /** Adds the set-aside places to the owner the person saw when they tapped. */
    suspend fun recoverEarlierPlaces(target: PlacesTarget?): Int {
        val added = accountLock.withLock {
            if (target == null || !stillShows(target)) return 0
            store.recoverEarlierPlaces { stillShows(target) }
        }
        if (added > 0) requestSync()
        return added
    }

    /** Deletes the set-aside places, when the person confirms, only for the owner and sign-in they saw. True when deleted. */
    suspend fun discardEarlierPlaces(target: PlacesTarget?): Boolean = accountLock.withLock {
        if (target == null || !stillShows(target)) return false
        store.discardEarlierPlaces { stillShows(target) }
    }

    val placesLoaded: StateFlow<Boolean> get() = store.loaded
    val unreadablePlaces: StateFlow<Int> get() = store.unreadableCount

    fun hasUnreadablePlaces(target: PlacesTarget): Boolean =
        stillShows(target) && store.unreadableCountFor(target.owner) > 0

    /**
     * Deletes the unreadable data of the owner the person saw (the signed-in account's, or the
     * guest's when signed out) and nobody else's. True when deleted.
     */
    suspend fun discardUnreadablePlaces(target: PlacesTarget?): Boolean = accountLock.withLock {
        if (target == null || !stillShows(target)) return false
        store.discardUnreadablePlaces(target.owner) { stillShows(target) }
    }

    /**
     * Opens the unreadable data again (Try again), for the owner and sign-in the person saw.
     * Returns how many batches came back; edits brought back are synced next.
     */
    suspend fun retryUnreadablePlaces(target: PlacesTarget?): Int {
        val restored = accountLock.withLock {
            if (target == null || !stillShows(target)) return 0
            store.retryUnreadablePlaces()
        }
        if (restored > 0) requestSync()
        return restored
    }

    /** Places kept on this phone while signed out, which [importGuestPlaces] can add to the account. */
    val guestPlaces: StateFlow<Int> get() = store.guestCount

    /** Adds guest places only to the sign-in that offered the import. */
    suspend fun importGuestPlaces(target: PlacesTarget?): Int {
        val added = accountLock.withLock {
            if (target?.sessionKey == null || !stillShows(target)) return 0
            store.importGuest { stillShows(target) }
        }
        if (added > 0) requestSync()
        return added
    }

    /** The session a confirmation is for: what [deleteAccount] must be handed back. */
    fun confirmationTarget(): AuthSession? = backend.currentSession()?.takeIf { it.account.id == signIn.account?.id }

    /** The session changed between the confirmation and the deletion; nothing was deleted. */
    class StaleConfirmation : Exception("You're signed in to a different session now. Nothing was deleted."), com.kovamaps.android.data.net.ShownToPerson
    class DeletionUnconfirmed : java.io.IOException("Kova signed out on this phone. The server did not confirm deletion."), com.kovamaps.android.data.net.ShownToPerson

    /**
     * Deletes the account the person confirmed ([confirmed], from [confirmationTarget]) and
     * nothing else: if the session is no longer that one, throws [StaleConfirmation] and
     * deletes nothing. Held under the account lock from the check to the local cleanup, and
     * [completeSignIn] takes the same lock, so no other session can take over in between and
     * have its account deleted instead. Finishes even if the caller goes away.
     *
     * Throws, and leaves the user signed in, if the server could not delete the account.
     */
    suspend fun deleteAccount(confirmed: AuthSession) = withContext(NonCancellable) {
        var credentialsKept = false
        var outcomeUnknown = false
        accountLock.withLock {
            val now = backend.currentSession()
            if (now == null || now != confirmed || signIn.account?.id != confirmed.account.id) throw StaleConfirmation()
            val id = confirmed.account.id
            // Noted before the server is asked: if the app dies once the server has deleted the
            // account, the next launch still removes what it left here. A deletion the server
            // refused takes the note off again.
            store.markForRemoval(id)
            try {
                backend.deleteAccount(confirmed)
            } catch (e: SupabaseBackend.CredentialsKept) {
                // Deleted on the server; the session is still on disk. The note stays, and the
                // next launch removes it.
                credentialsKept = true
            } catch (e: SupabaseBackend.StaleSession) {
                runCatching { store.unmarkRemoval(id) }
                throw StaleConfirmation()
            } catch (e: SupabaseBackend.DeletionRefused) {
                store.unmarkRemoval(id)
                throw e
            } catch (_: Exception) {
                // The server may have committed before the connection died. End the local
                // session and preserve the marker until its credentials have been erased.
                outcomeUnknown = true
                try {
                    backend.signOut()
                } catch (_: SupabaseBackend.CredentialsKept) {
                    credentialsKept = true
                }
            }
            changeAccount(null)
            store.clearAccount(id)
            onAccountLeft(confirmed.account)
            if (!credentialsKept) store.unmarkRemoval(id)
        }
        _status.value = if (credentialsKept) Status.Error(SupabaseBackend.CredentialsKept().message.orEmpty()) else Status.Idle
        if (outcomeUnknown) throw DeletionUnconfirmed()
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
            // A push refused because the server's copy moved on since the pull (another device
            // wrote; SQLSTATE 40001) is pulled, merged and pushed again, a few times at most.
            for (conflict in 0 until CONFLICT_ATTEMPTS) {
                try {
                    val remote = backend.pull(account.id)
                    if (!isCurrent(started)) return paused()
                    // A pull that was already in the air is let finish; nothing is done with it.
                    if (!allowed) return paused()
                    val early = store.syncInput(account.id)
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
                        // A recovery read before the lock is read again: Try again may have put
                        // the account's own copy and base back meanwhile, which a restore from the
                        // server must not overwrite.
                        val first = if (early.recovering) store.syncInput(account.id) else early
                        // Read after the last wait, in one go, so the merge is of the lists as they are
                        // now. An edit made while it is worked out (edits do not take this lock) is not
                        // overwritten: the lists' revision has moved, and the merge is made again.
                        var merged: SyncSnapshot? = null
                        // The restored copy the saved merge was made from, unmarked only once the
                        // server has that merge and its base is saved.
                        var restored: String? = null
                        for (attempt in 0 until MERGE_ATTEMPTS) {
                            // Read again after a stale attempt: Try again may have just put the
                            // account's own copy back, which a whole restore from the server
                            // must not then overwrite.
                            val input = if (attempt == 0) first else store.syncInput(account.id)
                            val now = store.snapshot()?.takeIf { it.owner == account.id } ?: return paused()
                            val local = SyncSnapshot(now.favorites, now.recents, LocalStore.isoNow())
                            val candidate = when {
                                input.recovering -> remote
                                // A copy Try again put back before any pull: recovered into the
                                // server's lists, matched by title and address as well as id, so a
                                // place deleted elsewhere stays deleted whatever id it carries here.
                                // Every pass until one pushes: a retry after a refused push (40001)
                                // pulls again and is merged the same way.
                                input.restoredCopy -> SyncSnapshot.restored(local, remote, input.base, LocalStore.isoNow())
                                else -> SyncSnapshot.merged(local, remote, input.base, LocalStore.isoNow())
                            }
                            // Persist the merge and its pulled base together. A retry or a
                            // restart can then distinguish this phone's edits from places it pulled.
                            when (store.applySynced(account.id, now.revision, candidate.favorites, candidate.recents, base = remote)) {
                                LocalStore.Applied.DONE -> { merged = candidate; restored = input.restoredToken; break }
                                LocalStore.Applied.STALE -> continue
                                LocalStore.Applied.NOT_ON_SCREEN -> return paused()
                            }
                        }
                        // Edits kept arriving: this pass stands down; the edits' own pass follows.
                        merged ?: return paused()
                        var agreed = remote
                        if (!merged.hasSameContent(remote)) {
                            // Stamp after the server's copy even when this phone's clock is behind it.
                            var pushed = merged.copy(updatedAt = SyncSnapshot.stamp(merged.updatedAt, remote.updatedAt))
                            try {
                                backend.push(pushed, account.id, remote)
                            } catch (e: SupabaseBackend.ClockAhead) {
                                val stamp = SyncSnapshot.retryStamp(e.serverTime, remote.updatedAt)
                                    ?: throw SupabaseBackend.SnapshotRejected()
                                pushed = merged.copy(updatedAt = stamp)
                                backend.push(pushed, account.id, remote)
                            }
                            agreed = pushed
                        }
                        // Still this sign-in, the lock having been held through the push: a sign-out
                        // made meanwhile clears the base after this save, never before it. Saved only
                        // once the server has the merge; an edit made during the push stays a local
                        // change against it and goes up next pass.
                        store.saveSyncBase(account.id, agreed, restored = restored)
                    }
                    break
                } catch (e: SupabaseBackend.SyncConflict) {
                    if (conflict == CONFLICT_ATTEMPTS - 1) throw e
                }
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
                    _status.value = Status.Error(failure(e, "Sync failed"))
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
        /** How many times a pass merges again when edits land while it merges. */
        const val MERGE_ATTEMPTS = 3
        /** How many times a pass pulls and merges again when the server's copy moved on during it. */
        const val CONFLICT_ATTEMPTS = 3
        /** The longest wait between tries to put a kept session back while offline. */
        const val RESTORE_RETRY_MAX_MILLIS = 5 * 60_000L
    }

    /** A pass that stops part-way is not an error and must not leave "Syncing" on screen. */
    private fun paused(): PassEnd {
        _status.value = Status.Idle
        return PassEnd.STOPPED
    }
}
