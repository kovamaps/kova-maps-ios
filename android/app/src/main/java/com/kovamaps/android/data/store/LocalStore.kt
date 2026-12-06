package com.kovamaps.android.data.store

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.core.stringSetPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.RecentSearch
import com.kovamaps.android.data.sync.SyncSnapshot
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter

private val Context.dataStore: DataStore<Preferences> by preferencesDataStore(name = "kova")

/**
 * Favorites and recents on this device, plus the per-account sync base. One JSON blob per key,
 * same shape the other editions use, so the sync row needs no translation.
 *
 * The lists belong to an owner: the guest (nobody signed in) or one account. Each owner's lists
 * are kept apart on disk, and [favorites] / [recents] are always the current owner's
 * ([owner]). Signing in shows the account's lists, not the guest's; the guest's places join an
 * account only through [importGuest], which the person asks for. When an account leaves the
 * phone (sign-out, account deleted, someone else signs in) its lists are removed
 * ([clearAccount], or [switchTo] another account); the guest's stay. A session that ends without
 * the person asking (a revoked token, a session that would not open) only hides the account's
 * lists: they come back when that account signs in again, and go when someone else does.
 *
 * Nothing is on screen until the sync coordinator has said whose lists to show ([switchTo]):
 * [loaded] stays false until then, so a widget, the car or the map never shows an account's
 * places to someone whose session did not come back. Edits made before that are ignored.
 */
class LocalStore(
    context: Context,
    private val scope: CoroutineScope,
    /** The app's one store by default; a test hands in its own so it shares no file or thread with another. */
    private val dataStore: DataStore<Preferences> = context.dataStore,
    /**
     * Whether an earlier build ever started a sign-in on this phone (it left the SDK's plain
     * settings file behind). Read once, at the update, to tell a shared list that may hold a
     * signed-out account's places from one only a guest ever used.
     */
    private val signedInBefore: () -> Boolean = { false },
) {
    private val json = Json { ignoreUnknownKeys = true; explicitNulls = false; encodeDefaults = true }

    /**
     * Whose lists, and the lists, changed only together under [lock]: an edit can never pair one
     * owner's lists with another's id. [ready] is false while a switch or clear is under way,
     * and edits are refused then, so none is written for an account after its lists were removed.
     */
    private data class Lists(
        val owner: String?,
        val favorites: List<FavoritePlace>,
        val recents: List<RecentSearch>,
        val ready: Boolean,
        /** Goes up with every change of the lists or their owner. */
        val revision: Long = 0,
    )

    /** The lists on screen, read in one go, with the [revision] they were read at. */
    data class Snapshot(val owner: String?, val favorites: List<FavoritePlace>, val recents: List<RecentSearch>, val revision: Long)

    private val lock = Any()
    /** Guarded by [lock]. */
    private var lists = Lists(null, emptyList(), emptyList(), ready = false)
    /** Guarded by [lock]; never goes back, across switches too. */
    private var revisions = 0L

    /** Owner and lists as they are now, consistent with each other; null before the first switch. */
    fun snapshot(): Snapshot? = synchronized(lock) { lists.takeIf { it.ready }?.let { Snapshot(it.owner, it.favorites, it.recents, it.revision) } }

    private val _favorites = MutableStateFlow<List<FavoritePlace>>(emptyList())
    val favorites: StateFlow<List<FavoritePlace>> = _favorites

    private val _recents = MutableStateFlow<List<RecentSearch>>(emptyList())
    val recents: StateFlow<List<RecentSearch>> = _recents

    /** True once the lists on screen are known to be the right owner's (the first [switchTo]). */
    private val _loaded = MutableStateFlow(false)
    val loaded: StateFlow<Boolean> = _loaded

    /** Whose lists [favorites] and [recents] are: an account id, or null for the guest. */
    private val _owner = MutableStateFlow<String?>(null)
    val owner: StateFlow<String?> = _owner

    /** How many places the guest has kept on this phone, for the "add them to your account" offer. */
    private val _guestCount = MutableStateFlow(0)
    val guestCount: StateFlow<Int> = _guestCount

    /** Fires after a local edit (not after [applySynced]); the sync coordinator pushes on it. */
    private val _changes = MutableSharedFlow<Unit>(extraBufferCapacity = 8)
    val changes: SharedFlow<Unit> = _changes

    /**
     * Every write to disk goes through here, one at a time, in the order asked: a list saved for
     * an account just before that account is cleared must not land after the clear. Writes are
     * queued with [lock] held, so the queue's order is the order the lists changed in.
     */
    private val writes = Channel<suspend () -> Unit>(Channel.UNLIMITED)

    /** Held for a whole switch or clear, so two never interleave. */
    private val ownerLock = Mutex()

    init {
        scope.launch {
            for (write in writes) {
                try { write() } catch (e: CancellationException) { throw e } catch (e: Exception) {
                    android.util.Log.w("Kova", "Saving the lists failed: ${e.javaClass.simpleName}")
                }
            }
        }
    }

    fun isFavorite(title: String, subtitle: String): Boolean =
        _favorites.value.any { it.title == title && it.subtitle == subtitle }

    fun favoriteFor(title: String, subtitle: String): FavoritePlace? =
        _favorites.value.firstOrNull { it.title == title && it.subtitle == subtitle }

    /** Returns whether the place is now a favorite. */
    fun toggleFavorite(title: String, subtitle: String, coordinate: LatLng): Boolean {
        var added = false
        edit { now ->
            val existing = now.favorites.firstOrNull { it.title == title && it.subtitle == subtitle }
            added = existing == null
            now.copy(favorites = if (existing != null) now.favorites - existing else now.favorites + FavoritePlace(
                id = FavoritePlace.newId(),
                title = title,
                subtitle = subtitle,
                latitude = coordinate.latitude,
                longitude = coordinate.longitude,
            ))
        }
        return added
    }

    fun updateFavorite(updated: FavoritePlace) {
        edit { now -> now.copy(favorites = now.favorites.map { if (it.id == updated.id) updated else it }) }
    }

    fun removeFavorite(id: String) {
        edit { now -> now.copy(favorites = now.favorites.filterNot { it.id == id }) }
    }

    fun addRecent(title: String, subtitle: String, coordinate: LatLng) {
        val entry = RecentSearch(
            id = FavoritePlace.newId(),
            title = title,
            subtitle = subtitle,
            latitude = coordinate.latitude,
            longitude = coordinate.longitude,
            date = isoNow(),
        )
        edit { now ->
            val without = now.recents.filterNot { it.title == title && it.subtitle == subtitle }
            now.copy(recents = (listOf(entry) + without).take(MAX_RECENTS))
        }
    }

    fun clearRecents() = edit { it.copy(recents = emptyList()) }

    /**
     * A local edit: [change] gets the lists as they are and returns them as they should be (or
     * null for no change). Refused before the first [switchTo] and while a switch is under way.
     */
    private fun edit(change: (Lists) -> Lists?) {
        val changed = synchronized(lock) {
            val now = lists
            if (!now.ready) return@synchronized false
            val next = change(now)?.takeIf { it != now }?.copy(revision = ++revisions) ?: return@synchronized false
            lists = next
            publish(next)
            queue(persistWrite(next))
            true
        }
        if (changed) _changes.tryEmit(Unit)
    }

    enum class Applied { DONE, STALE, NOT_ON_SCREEN }

    /**
     * A merge with the server, made from the lists at [revision], for [accountId]: stored, not
     * re-announced as a local change. Written even when it matches what is on screen, and
     * returns once it is on disk (throws if the write failed), so a sync base saved after it is
     * never newer than the lists on disk, whatever an earlier write did.
     *
     * [Applied.STALE], writing nothing, when the lists changed since [revision] (an edit made
     * while the merge was worked out, which must not be overwritten: merge again);
     * [Applied.NOT_ON_SCREEN] when [accountId]'s lists are not the ones on screen.
     */
    suspend fun applySynced(accountId: String, revision: Long, favorites: List<FavoritePlace>, recents: List<RecentSearch>): Applied {
        val done = synchronized(lock) {
            val now = lists
            if (!now.ready || now.owner != accountId) return Applied.NOT_ON_SCREEN
            if (now.revision != revision) return Applied.STALE
            val next = now.copy(favorites = favorites, recents = recents.take(MAX_RECENTS))
            if (next != now) {
                lists = next.copy(revision = ++revisions)
                publish(lists)
            }
            queueAwaitable(persistWrite(next))
        }
        done.await()
        return Applied.DONE
    }

    /** Puts [next] on screen. Call with [lock] held. */
    private fun publish(next: Lists) {
        _owner.value = next.owner
        _favorites.value = next.favorites
        _recents.value = next.recents
        if (next.owner == null) _guestCount.value = if (guestHeld) 0 else next.favorites.size + next.recents.size
    }

    /** Saves [snapshot]'s lists as their owner's: the owner captured with them, not read later. */
    private fun persistWrite(snapshot: Lists): suspend () -> Unit {
        val owner = snapshot.owner
        val favorites = json.encodeToString(ListSerializer(FavoritePlace.serializer()), snapshot.favorites)
        val recents = json.encodeToString(ListSerializer(RecentSearch.serializer()), snapshot.recents)
        return { dataStore.edit { it[favoritesKey(owner)] = favorites; it[recentsKey(owner)] = recents } }
    }

    private fun queue(write: suspend () -> Unit) {
        writes.trySend(write)
    }

    /** Queues [write] and returns a handle that completes when it has run (exceptionally if it failed). */
    private fun queueAwaitable(write: suspend () -> Unit): CompletableDeferred<Unit> {
        val done = CompletableDeferred<Unit>()
        writes.trySend {
            try { write(); done.complete(Unit) } catch (e: Throwable) { done.completeExceptionally(e); throw e }
        }
        return done
    }

    /** Runs [write] after every write already asked for, and returns when it has run; rethrows its failure. */
    private suspend fun writeInOrder(write: suspend () -> Unit) {
        queueAwaitable(write).await()
    }

    /** Stops edits for the length of a switch. Returns the owner whose lists were on screen. */
    private fun hold(): String? = synchronized(lock) {
        lists = lists.copy(ready = false)
        lists.owner
    }

    // MARK: - Owners

    /** Whose lists were on screen when the app last closed, as saved; null for the guest. */
    suspend fun savedOwner(): String? = dataStore.data.first()[OWNER]

    /**
     * Shows [owner]'s lists (null: the guest's). An account signing in also removes every other
     * account's lists and base from the phone: one that was only hidden (its session ended on its
     * own) has now been replaced. The guest's lists stay, for [importGuest].
     *
     * The first switch to an account after updating from a build that kept one shared list hands
     * that list to the account, whose session came back with the update, so a signed-in person
     * keeps their places, synced or not. A switch to the guest settles it as the guest's, unless
     * [settle] is false: the session is there but could not be confirmed yet (offline).
     * [removeOtherAccounts] false keeps the others (tests set up several accounts this way).
     */
    suspend fun switchTo(owner: String?, settle: Boolean = true, removeOtherAccounts: Boolean = true) {
        ownerLock.withLock {
            hold()
            writeInOrder {
                dataStore.edit { prefs ->
                    if (prefs[MIGRATED] != true && (owner != null || settle)) {
                        prefs[MIGRATED] = true
                        // The one shared list an earlier build kept belongs to an account: the
                        // one signing in now, whose session survived the update; or, signed out,
                        // the account that last synced on this phone (it was that account's and
                        // stayed behind after it left), hidden like any account's. Only a list
                        // no account ever synced is the guest's.
                        val heir = owner ?: prefs.asMap().keys.mapNotNull { k -> k.name.takeIf { it.startsWith("syncBase.") } }
                            .maxByOrNull { k -> runCatching { json.decodeFromString(SyncSnapshot.serializer(), prefs[stringPreferencesKey(k)]!!).updatedAt }.getOrDefault("") }
                            ?.removePrefix("syncBase.")
                        val hasLegacy = prefs.contains(favoritesKey(null)) || prefs.contains(recentsKey(null))
                        if (heir != null && hasLegacy && !prefs.contains(favoritesKey(heir))) {
                            prefs[favoritesKey(heir)] = prefs[favoritesKey(null)] ?: "[]"
                            prefs[recentsKey(heir)] = prefs[recentsKey(null)] ?: "[]"
                            prefs.remove(favoritesKey(null))
                            prefs.remove(recentsKey(null))
                        } else if (heir == null && hasLegacy && signedInBefore()) {
                            // No account to hand it to, but someone signed in on this phone
                            // before: the list may hold that account's places, left behind when
                            // it signed out. It stays where it was (signed out, the phone shows
                            // what it showed before the update) but is never offered to an
                            // account through [importGuest], so nobody signing in next takes
                            // in another person's places.
                            prefs[GUEST_HELD] = true
                        }
                    }
                    if (owner != null && removeOtherAccounts) {
                        prefs.asMap().keys.filter { accountOf(it.name)?.let { id -> id != owner } == true }
                            .forEach { prefs.remove(it) }
                    }
                    if (owner == null) prefs.remove(OWNER) else prefs[OWNER] = owner
                }
            }
            show(owner)
        }
    }

    /** Reads [owner]'s lists from disk and puts them on screen, editable. Call with [ownerLock] held. */
    private suspend fun show(owner: String?) {
        val prefs = dataStore.data.first()
        synchronized(lock) {
            val next = Lists(owner, decode(prefs[favoritesKey(owner)], FavoritePlace.serializer()), decode(prefs[recentsKey(owner)], RecentSearch.serializer()), ready = true, revision = ++revisions)
            lists = next
            publish(next)
            guestHeld = prefs[GUEST_HELD] == true
            _guestCount.value = guestCountIn(prefs)
        }
        _loaded.value = true
    }

    /**
     * Removes [accountId]'s lists and sync base from this phone. If they are on screen, the
     * guest's lists take their place. Never touches the guest's lists.
     */
    suspend fun clearAccount(accountId: String) {
        ownerLock.withLock {
            val wasOnScreen = synchronized(lock) { lists.owner == accountId }
            // Edits stop first, so no write for this account can be queued behind the clear.
            if (wasOnScreen) hold()
            writeInOrder {
                dataStore.edit {
                    removeAccountKeys(it, accountId)
                    it[PENDING_REMOVAL]?.let { p -> it[PENDING_REMOVAL] = p - accountId }
                    if (it[OWNER] == accountId) it.remove(OWNER)
                }
            }
            if (wasOnScreen) show(null)
        }
    }

    private fun removeAccountKeys(prefs: androidx.datastore.preferences.core.MutablePreferences, accountId: String) {
        prefs.remove(favoritesKey(accountId))
        prefs.remove(recentsKey(accountId))
        prefs.remove(syncBaseKey(accountId))
    }

    /**
     * Notes on disk that [accountId]'s lists must leave the phone, before its session does: if the
     * app dies before [clearAccount] has run, the next launch finishes the job
     * ([SyncCoordinator.start], before it listens to the session). [clearAccount] takes the note off.
     */
    suspend fun markForRemoval(accountId: String) {
        writeInOrder { dataStore.edit { it[PENDING_REMOVAL] = it[PENDING_REMOVAL].orEmpty() + accountId } }
    }

    /** Accounts whose removal was asked for and has not finished. */
    suspend fun pendingRemovals(): Set<String> = dataStore.data.first()[PENDING_REMOVAL].orEmpty()

    /** The guest's lists as saved, whoever is on screen. */
    suspend fun guestLists(): Pair<List<FavoritePlace>, List<RecentSearch>> {
        writeInOrder { }
        val prefs = dataStore.data.first()
        return decode(prefs[favoritesKey(null)], FavoritePlace.serializer()) to decode(prefs[recentsKey(null)], RecentSearch.serializer())
    }

    /**
     * Adds the guest's places to the signed-in account's lists (a place already there is not
     * added twice) and then empties the guest's. Only when the person asks. Returns how many
     * places were added; nothing happens when nobody is signed in.
     */
    suspend fun importGuest(): Int = ownerLock.withLock {
        val account = synchronized(lock) { lists.owner?.takeIf { lists.ready } } ?: return@withLock 0
        if (dataStore.data.first()[GUEST_HELD] == true) return@withLock 0
        val (guestFavorites, guestRecents) = guestLists()
        // The account's new lists and the guest's removal are one write: either both land or
        // neither does, so the guest's places are never emptied without having moved.
        val done = synchronized(lock) {
            val now = lists
            if (!now.ready || now.owner != account) return@withLock 0
            val newFavorites = guestFavorites.filter { g -> now.favorites.none { it.title == g.title && it.subtitle == g.subtitle } }
            val newRecents = guestRecents.filter { g -> now.recents.none { it.title == g.title && it.subtitle == g.subtitle } }
            val next = now.copy(
                favorites = now.favorites + newFavorites,
                recents = (now.recents + newRecents).sortedByDescending { it.date }.take(MAX_RECENTS),
                revision = ++revisions,
            )
            lists = next
            publish(next)
            val favorites = json.encodeToString(ListSerializer(FavoritePlace.serializer()), next.favorites)
            val recents = json.encodeToString(ListSerializer(RecentSearch.serializer()), next.recents)
            newFavorites.size + newRecents.size to queueAwaitable {
                dataStore.edit {
                    it[favoritesKey(account)] = favorites
                    it[recentsKey(account)] = recents
                    it.remove(favoritesKey(null))
                    it.remove(recentsKey(null))
                }
            }
        }
        done.second.await()
        if (done.first > 0) _changes.tryEmit(Unit)
        _guestCount.value = 0
        done.first
    }

    /** The guest's lists came from an earlier build that had a sign-in, and are not importable ([switchTo]). */
    @Volatile private var guestHeld = false

    private fun guestCountIn(prefs: Preferences): Int = if (prefs[GUEST_HELD] == true) 0 else
        decode(prefs[favoritesKey(null)], FavoritePlace.serializer()).size + decode(prefs[recentsKey(null)], RecentSearch.serializer()).size

    // MARK: - Sync base (what this device last agreed on with the server)

    suspend fun syncBase(accountId: String): SyncSnapshot {
        val raw = dataStore.data.first()[syncBaseKey(accountId)] ?: return SyncSnapshot.empty
        return runCatching { json.decodeFromString(SyncSnapshot.serializer(), raw) }.getOrDefault(SyncSnapshot.empty)
    }

    /**
     * Saves the base, in the same queue as the lists and after them, and returns once it is on
     * disk (throws if it failed). Nothing is saved for an account whose lists are not on screen.
     */
    suspend fun saveSyncBase(accountId: String, snapshot: SyncSnapshot) {
        val encoded = json.encodeToString(SyncSnapshot.serializer(), snapshot)
        val done = synchronized(lock) {
            if (lists.owner != accountId) return
            queueAwaitable { dataStore.edit { it[syncBaseKey(accountId)] = encoded } }
        }
        done.await()
    }

    /**
     * How many of [accountId]'s favorites and recents differ from what was last agreed with the
     * server: what signing out now would lose. 0 when its lists are not on screen.
     */
    suspend fun unsyncedChanges(accountId: String): Int {
        val now = synchronized(lock) { lists.takeIf { it.owner == accountId } } ?: return 0
        val base = syncBase(accountId)
        fun <T> diff(a: List<T>, b: List<T>) = a.count { it !in b } + b.count { it !in a }
        return diff(now.favorites, base.favorites) + diff(now.recents, base.recents)
    }

    private fun <T> decode(raw: String?, serializer: kotlinx.serialization.KSerializer<T>): List<T> {
        raw ?: return emptyList()
        return runCatching { json.decodeFromString(ListSerializer(serializer), raw) }.getOrDefault(emptyList())
    }

    companion object {
        const val MAX_RECENTS = 10
        /** The guest's lists keep the keys every earlier build used; an account's carry its id. */
        private fun favoritesKey(owner: String?) = stringPreferencesKey(if (owner == null) "favorites" else "favorites@$owner")
        private fun recentsKey(owner: String?) = stringPreferencesKey(if (owner == null) "recents" else "recents@$owner")
        private fun syncBaseKey(accountId: String) = stringPreferencesKey("syncBase.$accountId")
        private val OWNER = stringPreferencesKey("owner")
        /** The account a per-account key belongs to, or null for any other key. */
        internal fun accountOf(key: String): String? = when {
            key.startsWith("favorites@") -> key.removePrefix("favorites@")
            key.startsWith("recents@") -> key.removePrefix("recents@")
            key.startsWith("syncBase.") -> key.removePrefix("syncBase.")
            else -> null
        }
        private val MIGRATED = booleanPreferencesKey("owners.v1")
        private val PENDING_REMOVAL = stringSetPreferencesKey("owners.pendingRemoval")
        private val GUEST_HELD = booleanPreferencesKey("owners.legacyGuestHeld")

        private val iso: DateTimeFormatter = DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'").withZone(ZoneOffset.UTC)
        fun isoNow(): String = iso.format(Instant.now())
    }
}
