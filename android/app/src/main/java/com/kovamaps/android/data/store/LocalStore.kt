package com.kovamaps.android.data.store

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.MutablePreferences
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.core.stringSetPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.RecentSearch
import com.kovamaps.android.data.secure.KeystoreBox
import com.kovamaps.android.data.secure.SealedValues
import com.kovamaps.android.data.secure.SecretBox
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
    placesBox: SecretBox = KeystoreBox(SealedValues.PLACES_KEY),
) {
    private val sealed = SealedValues(placesBox)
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
        val recovering: Boolean = false,
        /** Read-only while a sign-out counts and removes them ([freeze]). */
        val frozen: Boolean = false,
    )

    /** The lists on screen, read in one go, with the [revision] they were read at. */
    data class Snapshot(val owner: String?, val favorites: List<FavoritePlace>, val recents: List<RecentSearch>, val revision: Long, val ownership: Long)

    private val lock = Any()
    /** Guarded by [lock]. */
    private var lists = Lists(null, emptyList(), emptyList(), ready = false)
    /** Guarded by [lock]; never goes back, across switches too. */
    private var revisions = 0L
    private var ownership = 0L

    /** Owner and lists as they are now, consistent with each other; null before the first switch. */
    fun snapshot(): Snapshot? = synchronized(lock) { lists.takeIf { it.ready }?.let { Snapshot(it.owner, it.favorites, it.recents, it.revision, ownership) } }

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

    enum class FavoriteToggle { ADDED, REMOVED, REJECTED, UNAVAILABLE }

    fun toggleFavorite(title: String, subtitle: String, coordinate: LatLng): FavoriteToggle {
        var result = FavoriteToggle.UNAVAILABLE
        edit(onFrozen = { result = FavoriteToggle.REJECTED }) { now ->
            val existing = now.favorites.firstOrNull { it.title == title && it.subtitle == subtitle }
            result = if (existing == null) FavoriteToggle.ADDED else FavoriteToggle.REMOVED
            now.copy(favorites = if (existing != null) now.favorites - existing else now.favorites + FavoritePlace(
                id = FavoritePlace.newId(),
                title = title,
                subtitle = subtitle,
                latitude = coordinate.latitude,
                longitude = coordinate.longitude,
            ))
        }
        return result
    }

    /**
     * Saves a favorite into [owner]'s lists only: true once it is a favorite there, null (nothing
     * written) when [owner]'s lists are not the ones on screen and editable any more. For callers
     * that started work under one owner and must not write into the next one's lists.
     */
    fun saveFavoriteFor(snapshot: Snapshot, title: String, subtitle: String, coordinate: LatLng): Boolean? {
        var mine = false
        edit { now ->
            if (now.owner != snapshot.owner || ownership != snapshot.ownership) return@edit null
            mine = true
            if (now.favorites.any { it.title == title && it.subtitle == subtitle }) return@edit null
            now.copy(favorites = now.favorites + FavoritePlace(
                id = FavoritePlace.newId(), title = title, subtitle = subtitle,
                latitude = coordinate.latitude, longitude = coordinate.longitude,
            ))
        }
        return if (mine) true else null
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
     * Makes [accountId]'s lists read-only, as they are on screen, until they leave it or [thaw]:
     * edits are refused, so what a sign-out counted as unsynced is exactly what it removes.
     * Returns the lists' revision, or null when they are not on screen (nothing to edit).
     */
    fun freeze(accountId: String): Long? = synchronized(lock) {
        val now = lists
        if (!now.ready || now.owner != accountId) return null
        lists = now.copy(frozen = true)
        now.revision
    }

    /** Ends [freeze]: [accountId]'s lists take edits again, if they are still on screen. */
    fun thaw(accountId: String) = synchronized(lock) {
        val now = lists
        if (now.owner == accountId && now.frozen) lists = now.copy(frozen = false)
    }

    /**
     * A local edit: [change] gets the lists as they are and returns them as they should be (or
     * null for no change). Refused before the first [switchTo] and while a switch is under way.
     */
    private fun edit(onFrozen: () -> Unit = {}, change: (Lists) -> Lists?) {
        val changed = synchronized(lock) {
            val now = lists
            if (now.frozen) {
                onFrozen()
                return@synchronized false
            }
            if (!now.ready || now.recovering) return@synchronized false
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
    suspend fun applySynced(
        accountId: String, revision: Long, favorites: List<FavoritePlace>, recents: List<RecentSearch>,
        /** The sync base saved with the lists, in the same write: never one on disk without the other. */
        base: SyncSnapshot? = null,
    ): Applied {
        val encodedBase = base?.let { json.encodeToString(SyncSnapshot.serializer(), it) }
        val done = synchronized(lock) {
            val now = lists
            if (!now.ready || now.owner != accountId) return Applied.NOT_ON_SCREEN
            if (now.revision != revision) return Applied.STALE
            val next = now.copy(favorites = favorites, recents = recents.take(MAX_RECENTS))
            if (next != now) {
                lists = next.copy(revision = ++revisions)
                publish(lists)
            }
            queueAwaitable(persistWrite(next, encodedBase))
        }
        done.await()
        if (base != null) synchronized(lock) {
            val now = lists
            if (now.owner == accountId && now.ready && now.recovering) lists = now.copy(recovering = false)
        }
        return Applied.DONE
    }

    /** Puts [next] on screen. Call with [lock] held. */
    private fun publish(next: Lists) {
        _owner.value = next.owner
        refreshUnreadableCount(next.owner)
        _favorites.value = next.favorites
        _recents.value = next.recents
        if (next.owner == null) _guestCount.value = next.favorites.size + next.recents.size
    }

    /** Saves [snapshot]'s lists as their owner's: the owner captured with them, not read later. */
    private fun persistWrite(snapshot: Lists, encodedBase: String? = null): suspend () -> Unit {
        val owner = snapshot.owner
        val favorites = json.encodeToString(ListSerializer(FavoritePlace.serializer()), snapshot.favorites)
        val recents = json.encodeToString(ListSerializer(RecentSearch.serializer()), snapshot.recents)
        // One DataStore edit: one atomic file write, so a crash keeps both or neither.
        return {
            dataStore.edit {
                putPrivate(it, favoritesKey(owner), favorites)
                putPrivate(it, recentsKey(owner), recents)
                if (owner != null && encodedBase != null) {
                    putPrivate(it, syncBaseKey(owner), encodedBase)
                    it.remove(repairKey(owner))
                    // A restored copy stays marked until the server has the merge and its base is
                    // saved ([saveSyncBase]): a push refused here (40001) merges as a recovery again.
                }
            }
        }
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

    /**
     * Stops edits for the length of a switch or clear, and takes the lists off the screen at
     * once, before anything waits on the disk: if the switch then fails, nothing of the account
     * that was on screen stays there (map, widget, car) under a session that is no longer its.
     * Returns the owner whose lists were on screen.
     */
    private fun hold(): String? = synchronized(lock) {
        val owner = lists.owner
        ownership++
        lists = Lists(owner, emptyList(), emptyList(), ready = false, revision = ++revisions)
        _loaded.value = false
        _favorites.value = emptyList()
        _recents.value = emptyList()
        owner
    }

    internal fun hide() { hold() }

    internal fun renewOwnership() { synchronized(lock) { ownership++ } }

    // MARK: - Owners

    /** Whose lists were on screen when the app last closed, as saved; null for the guest. */
    suspend fun savedOwner(): String? = readPreferences()[OWNER]

    /**
     * Shows [owner]'s lists (null: the guest's). An account signing in also removes every other
     * account's lists and base from the phone: one that was only hidden (its session ended on its
     * own) has now been replaced. The guest's lists stay, for [importGuest].
     *
     * The migration separates shared legacy places from current lists. [settle] (false: a
     * session came back offline) no longer changes it: an earlier build's shared list goes only
     * to the account that provably owns it, and otherwise is set aside.
     * [removeOtherAccounts] false keeps the others (tests set up several accounts this way).
     */
    suspend fun switchTo(owner: String?, settle: Boolean = true, removeOtherAccounts: Boolean = true) {
        ownerLock.withLock {
            hold()
            writeInOrder {
                dataStore.edit { prefs ->
                    sealLegacy(prefs)
                    untagEarlierGuestBatches(prefs)
                    if (prefs[LEGACY_GUEST_HELD] == true || prefs[MIGRATED] != true) {
                        // The shared list an earlier build kept is nobody's yet: one that cannot
                        // be read is set aside with its owner unknown, and decided only once it
                        // opens ([placeUnowned]), as [migrateLegacy] decides a readable one.
                        quarantineIfUnreadable(prefs, legacyScope)
                        quarantineIfUnreadable(prefs, earlierScope)
                    }
                    if (prefs[LEGACY_GUEST_HELD] == true) {
                        setAsideLegacy(prefs)
                        prefs.remove(LEGACY_GUEST_HELD)
                    }
                    if (prefs[MIGRATED] != true) {
                        prefs[MIGRATED] = true
                        migrateLegacy(prefs, owner)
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

    /**
     * The one shared list an earlier build kept, on the first launch after the update. It goes
     * to an account only when that account provably owns it: its sync base (what it last agreed
     * with the server) is exactly this list, so nothing in it is anyone else's. Anything else is
     * set aside, on no one's list: it is neither shown nor synced, and comes back only when the
     * person holding the phone asks for it ([recoverEarlierPlaces]). There is no exception for a
     * phone where "nobody signed in": every sign of a sign-in (a sync base, the SDK's settings)
     * goes at sign-out, so their absence proves nothing.
     */
    private fun migrateLegacy(prefs: androidx.datastore.preferences.core.MutablePreferences, owner: String?) {
        if (!prefs.contains(favoritesKey(null)) && !prefs.contains(recentsKey(null))) return
        val favoritesJson = privateValue(prefs, favoritesKey(null))
        val recentsJson = privateValue(prefs, recentsKey(null))
        val proven = provenOwner(prefs, favoritesJson, recentsJson, owner)
        if (proven == null) return setAsideLegacy(prefs)
        giveLegacyTo(prefs, proven, favoritesJson, recentsJson)
        prefs.remove(favoritesKey(null))
        prefs.remove(recentsKey(null))
    }

    /**
     * Once, on the first launch of this build: batches an earlier build set aside under the
     * guest's keys become unowned ([UNOWNED]), decided only once they open ([placeUnowned]).
     *
     * An earlier build quarantined an unreadable shared legacy list under the guest's keys with
     * an ordinary batch id and marked the migration complete, so Try again, signed out, put it
     * straight onto the guest's favorites. Those batches cannot be told from ones the guest's own
     * lists produced (same keys, random id), so every guest batch already on the phone is
     * treated as unowned. A genuine guest batch loses nothing: unless an account proves it is
     * theirs, it joins the places set aside at the update, which whoever holds the phone can
     * recover. There is no exception for a phone where "nobody signed in": the signs of a
     * sign-in go at sign-out. The flag is the second one: a phone that ran the first, which made
     * that exception, re-tags what it left.
     */
    private fun untagEarlierGuestBatches(prefs: MutablePreferences) {
        if (prefs[GUEST_BATCHES_UNTAGGED] == true) return
        prefs[GUEST_BATCHES_UNTAGGED] = true
        prefs.remove(booleanPreferencesKey("owners.guestBatchesUntagged.v1"))
        val guestKeys = scopeOf(null).keys
        for ((batch, values) in quarantinedBatches(prefs)) {
            if (isUnownedBatch(batch) || isEarlierBatch(values.keys) || !guestKeys.containsAll(values.keys)) continue
            for ((original, entry) in values) {
                val (quarantineKey, sealedValue) = entry
                prefs.remove(quarantineKey)
                prefs[stringPreferencesKey("$QUARANTINE$UNOWNED$batch.${original.name}")] = sealedValue
            }
        }
    }

    private fun syncedAccounts(prefs: Preferences): List<String> =
        prefs.asMap().keys.mapNotNull { k -> k.name.takeIf { it.startsWith("syncBase.") }?.removePrefix("syncBase.") }

    /**
     * The account that provably owns an earlier build's shared list ([favoritesJson],
     * [recentsJson]): its sync base is exactly that list. Only [owner]'s base counts while
     * [owner] is signed in; any account's while signed out. Null when none does.
     */
    private fun provenOwner(prefs: MutablePreferences, favoritesJson: String?, recentsJson: String?, owner: String?): String? {
        val favorites = decode(favoritesJson, FavoritePlace.serializer())
        val recents = decode(recentsJson, RecentSearch.serializer())
        return syncedAccounts(prefs).filter { owner == null || it == owner }
            .firstOrNull { id ->
                if (quarantineIfUnreadable(prefs, scopeOf(id))) return@firstOrNull false
                val rawBase = privateValue(prefs, syncBaseKey(id)) ?: return@firstOrNull false
                val base = runCatching { json.decodeFromString(SyncSnapshot.serializer(), rawBase) }.getOrNull()
                base != null && base.favorites.toSet() == favorites.toSet() && base.recents.toSet() == recents.toSet()
            }
    }

    /** The proven owner's lists, if it has none yet; its own lists are kept if it has. */
    private fun giveLegacyTo(prefs: MutablePreferences, account: String, favoritesJson: String?, recentsJson: String?) {
        if (prefs.contains(favoritesKey(account))) return
        putPrivate(prefs, favoritesKey(account), favoritesJson ?: "[]")
        putPrivate(prefs, recentsKey(account), recentsJson ?: "[]")
    }

    /**
     * An earlier build's shared list, unreadable at the update and set aside with its owner
     * unknown, that has now opened ([plain], under its original keys). The same decision as
     * [migrateLegacy] for a readable one, never the guest by default: the account whose sync
     * base it provably is ([provenOwner], for [owner] on screen) gets it; anything else is
     * ambiguous and joins the places set aside at the update, on no one's list until the person
     * holding the phone recovers or discards them ([recoverEarlierPlaces]).
     */
    private fun placeUnowned(p: MutablePreferences, plain: Map<Preferences.Key<String>, String>, owner: String?) {
        val favoritesJson = plain[favoritesKey(null)]
        val recentsJson = plain[recentsKey(null)]
        val proven = provenOwner(p, favoritesJson, recentsJson, owner)
        if (proven != null) return giveLegacyTo(p, proven, favoritesJson, recentsJson)
        restoreBatch(p, buildMap {
            favoritesJson?.let { put(EARLIER_FAVORITES, it) }
            recentsJson?.let { put(EARLIER_RECENTS, it) }
        })
    }

    private fun setAsideLegacy(prefs: androidx.datastore.preferences.core.MutablePreferences) {
        movePrivate(prefs, favoritesKey(null), EARLIER_FAVORITES)
        movePrivate(prefs, recentsKey(null), EARLIER_RECENTS)
    }

    private val _earlierCount = MutableStateFlow(0)
    /** Places set aside at the update ([migrateLegacy]) that nobody has recovered yet. */
    val earlierCount: StateFlow<Int> = _earlierCount

    private fun earlierCountIn(prefs: Preferences): Int =
        decode(privateValue(prefs, EARLIER_FAVORITES), FavoritePlace.serializer()).size + decode(privateValue(prefs, EARLIER_RECENTS), RecentSearch.serializer()).size

    /**
     * Adds the places set aside at the update to the lists on screen (the guest's or the
     * signed-in account's), when the person holding the phone asks, and forgets the set-aside
     * copy, in one write. Returns how many were added.
     */
    suspend fun recoverEarlierPlaces(canCommit: () -> Boolean = { true }): Int = ownerLock.withLock {
        val prefs = readablePreferences(earlierScope)
        if (!canCommit()) return@withLock 0
        val earlierFavorites = decode(privateValue(prefs, EARLIER_FAVORITES), FavoritePlace.serializer())
        val earlierRecents = decode(privateValue(prefs, EARLIER_RECENTS), RecentSearch.serializer())
        val added = commitMerged(earlierFavorites, earlierRecents) { it.remove(EARLIER_FAVORITES); it.remove(EARLIER_RECENTS) } ?: return@withLock 0
        _earlierCount.value = 0
        added
    }

    /** Deletes the places set aside at the update, when the person asks and [canCommit] still holds. */
    suspend fun discardEarlierPlaces(canCommit: () -> Boolean = { true }): Boolean = ownerLock.withLock {
        if (!canCommit()) return@withLock false
        writeInOrder { dataStore.edit { it.remove(EARLIER_FAVORITES); it.remove(EARLIER_RECENTS) } }
        _earlierCount.value = 0
        true
    }

    /**
     * Adds [favorites] and [recents] (those not already there) to the lists on screen, and runs
     * [alsoInSameWrite] in the same disk write. Edits wait while it is written, and the screen
     * changes only once the write has landed: a failed write leaves the screen and the disk as
     * they were, and no later edit can carry the merge to disk by itself. Returns how many were
     * added, or null if no lists are on screen. Call with [ownerLock] held.
     */
    private suspend fun commitMerged(
        favorites: List<FavoritePlace>,
        recents: List<RecentSearch>,
        alsoInSameWrite: (androidx.datastore.preferences.core.MutablePreferences) -> Unit,
    ): Int? {
        val (before, next, added) = synchronized(lock) {
            val now = lists
            if (!now.ready || now.recovering || now.frozen) return null
            val newFavorites = favorites.filter { g -> now.favorites.none { it.title == g.title && it.subtitle == g.subtitle } }
            val newRecents = recents.filter { g -> now.recents.none { it.title == g.title && it.subtitle == g.subtitle } }
            val next = now.copy(
                favorites = now.favorites + newFavorites,
                recents = (now.recents + newRecents).sortedByDescending { it.date }.take(MAX_RECENTS),
            )
            lists = now.copy(ready = false) // edits wait for the write
            Triple(now, next, newFavorites.size + newRecents.size)
        }
        val owner = next.owner
        val favoritesJson = json.encodeToString(ListSerializer(FavoritePlace.serializer()), next.favorites)
        val recentsJson = json.encodeToString(ListSerializer(RecentSearch.serializer()), next.recents)
        try {
            writeInOrder {
                dataStore.edit {
                    putPrivate(it, favoritesKey(owner), favoritesJson)
                    putPrivate(it, recentsKey(owner), recentsJson)
                    alsoInSameWrite(it)
                }
            }
        } catch (e: Throwable) {
            synchronized(lock) { if (lists.owner == before.owner) lists = before }
            throw e
        }
        synchronized(lock) {
            val committed = next.copy(ready = true, revision = ++revisions)
            lists = committed
            publish(committed)
        }
        if (added > 0) _changes.tryEmit(Unit)
        return added
    }

    /** Reads [owner]'s lists from disk and puts them on screen, editable. Call with [ownerLock] held. */
    private suspend fun show(owner: String?) {
        val prefs = readablePreferences(scopeOf(owner), scopeOf(null), earlierScope)
        val favorites = decode(privateValue(prefs, favoritesKey(owner)), FavoritePlace.serializer())
        val recents = decode(privateValue(prefs, recentsKey(owner)), RecentSearch.serializer())
        val guestCount = guestCountIn(prefs)
        val earlierCount = earlierCountIn(prefs)
        synchronized(lock) {
            val recovering = owner != null && prefs[repairKey(owner)] == true
            val next = Lists(owner, favorites, recents, ready = true, revision = ++revisions, recovering = recovering)
            lists = next
            publish(next)
            _guestCount.value = guestCount
            _earlierCount.value = earlierCount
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
                val prefs = dataStore.edit {
                    removeAccountKeys(it, accountId)
                    if (it[OWNER] == accountId) it.remove(OWNER)
                }
                updateUnreadableCount(prefs)
            }
            if (wasOnScreen) show(null)
        }
    }

    private fun removeAccountKeys(prefs: androidx.datastore.preferences.core.MutablePreferences, accountId: String) {
        prefs.remove(favoritesKey(accountId))
        prefs.remove(recentsKey(accountId))
        prefs.remove(syncBaseKey(accountId))
        prefs.remove(repairKey(accountId))
        prefs.remove(restoredKey(accountId))
        prefs.remove(restoredTokenKey(accountId))
        prefs.asMap().keys.filter { it.name.startsWith(QUARANTINE) && accountOf(it.name) == accountId }
            .forEach { prefs.remove(it) }
    }

    /**
     * Notes on disk that [accountId]'s lists must leave the phone, before its session does: if the
     * app dies (or a write fails) before the session and the lists are both gone, the next launch
     * finishes the job ([SyncCoordinator.start], before the session is put back). [unmarkRemoval]
     * takes the note off.
     */
    suspend fun markForRemoval(accountId: String) {
        writeInOrder { dataStore.edit { it[PENDING_REMOVAL] = it[PENDING_REMOVAL].orEmpty() + accountId } }
    }

    /** The removal of [accountId] is finished, its session included: the note comes off. */
    suspend fun unmarkRemoval(accountId: String) {
        writeInOrder { dataStore.edit { prefs -> prefs[PENDING_REMOVAL]?.let { prefs[PENDING_REMOVAL] = it - accountId } } }
    }

    /** Accounts whose removal was asked for and has not finished. */
    suspend fun pendingRemovals(): Set<String> = readPreferences()[PENDING_REMOVAL].orEmpty()

    /** The guest's lists as saved, whoever is on screen. */
    suspend fun guestLists(): Pair<List<FavoritePlace>, List<RecentSearch>> {
        writeInOrder { }
        val prefs = readablePreferences(scopeOf(null))
        _guestCount.value = guestCountIn(prefs)
        return decode(privateValue(prefs, favoritesKey(null)), FavoritePlace.serializer()) to decode(privateValue(prefs, recentsKey(null)), RecentSearch.serializer())
    }

    /**
     * Adds the guest's places to the signed-in account's lists (a place already there is not
     * added twice) and then empties the guest's. Only when the person asks. Returns how many
     * places were added; nothing happens when nobody is signed in.
     */
    suspend fun importGuest(canCommit: () -> Boolean = { true }): Int = ownerLock.withLock {
        val account = synchronized(lock) { lists.owner?.takeIf { lists.ready } } ?: return@withLock 0
        val (guestFavorites, guestRecents) = guestLists()
        if (!canCommit()) return@withLock 0
        // The account's new lists and the guest's removal are one write: either both land or
        // neither does, so the guest's places are never emptied without having moved.
        val added = commitMerged(guestFavorites, guestRecents) { it.remove(favoritesKey(null)); it.remove(recentsKey(null)) }
            ?: return@withLock 0
        _guestCount.value = 0
        added
    }

    private fun guestCountIn(prefs: Preferences): Int =
        decode(privateValue(prefs, favoritesKey(null)), FavoritePlace.serializer()).size + decode(privateValue(prefs, recentsKey(null)), RecentSearch.serializer()).size

    // MARK: - Sync base (what this device last agreed on with the server)

    /**
     * What a sync pass merges against. [recovering]: the account's lists could not be read and
     * are restored from the server whole. [restoredToken]: Try again put back the account's own
     * copy (and its base) before any pull; every pass merges it as a recovered copy
     * ([SyncSnapshot.restored]), matching places by title and address as well as by id, until
     * one has pushed the merge and saved its base ([saveSyncBase] with this token). A push
     * refused for a newer server copy (40001), or one that fails, leaves it marked.
     */
    internal data class SyncInput(val base: SyncSnapshot, val recovering: Boolean, val restoredToken: String? = null) {
        val restoredCopy: Boolean get() = restoredToken != null
    }

    internal suspend fun syncInput(accountId: String): SyncInput {
        val prefs = readablePreferences(scopeOf(accountId))
        val recovering = prefs[repairKey(accountId)] == true
        if (recovering) synchronized(lock) {
            val now = lists
            if (now.ready && now.owner == accountId && !now.recovering) {
                lists = now.copy(favorites = emptyList(), recents = emptyList(), recovering = true, revision = ++revisions)
                publish(lists)
            }
        }
        val raw = privateValue(prefs, syncBaseKey(accountId))
        val base = raw?.let { runCatching { json.decodeFromString(SyncSnapshot.serializer(), it) }.getOrNull() }
        return SyncInput(base ?: SyncSnapshot.empty, recovering, restoredToken = restoredToken(prefs, accountId))
    }

    suspend fun syncBase(accountId: String): SyncSnapshot = syncInput(accountId).base

    /**
     * Saves the base, in the same queue as the lists and after them, and returns once it is on
     * disk (throws if it failed). Nothing is saved for an account whose lists are not on screen.
     * [restored]: the restored copy the saved merge was made from ([SyncInput.restoredToken]),
     * unmarked in the same write, but only if it is still the one marked: a copy Try again put
     * back meanwhile stays marked for the next pass.
     */
    suspend fun saveSyncBase(accountId: String, snapshot: SyncSnapshot, restored: String? = null) {
        val encoded = json.encodeToString(SyncSnapshot.serializer(), snapshot)
        val done = synchronized(lock) {
            if (lists.owner != accountId) return
            queueAwaitable {
                dataStore.edit {
                    putPrivate(it, syncBaseKey(accountId), encoded)
                    if (restored != null && restoredToken(it, accountId) == restored) {
                        it.remove(restoredTokenKey(accountId))
                        it.remove(restoredKey(accountId))
                    }
                }
            }
        }
        done.await()
    }

    /** The restored copy marked for [accountId], or null. A mark from the build before tokens reads as [LEGACY_RESTORED]. */
    private fun restoredToken(prefs: Preferences, accountId: String): String? =
        prefs[restoredTokenKey(accountId)] ?: LEGACY_RESTORED.takeIf { prefs[restoredKey(accountId)] == true }

    /**
     * How many of [accountId]'s favorites and recents differ from what was last agreed with the
     * server: what signing out now would lose. 0 when its lists are not on screen.
     */
    /**
     * Batches of [accountId]'s places set aside as unreadable. They cannot be opened to see
     * whether they hold edits the server never got, so each is treated as if it might be the only
     * copy of some: removing the account's data from the phone must be confirmed first.
     */
    suspend fun unreadableBatches(accountId: String): Int =
        quarantinedBatches(readPreferences()).values.count { batch -> batch.keys.any { accountOf(it.name) == accountId } }

    suspend fun unsyncedChanges(accountId: String): Int {
        val now = synchronized(lock) { lists.takeIf { it.owner == accountId } } ?: return 0
        val base = syncBase(accountId)
        fun <T> diff(a: List<T>, b: List<T>) = a.count { it !in b } + b.count { it !in a }
        return diff(now.favorites, base.favorites) + diff(now.recents, base.recents)
    }

    /**
     * Keys read and set aside together. [separable] keys hold lists that do not depend on each
     * other (the places set aside at the update): only the unreadable ones are set aside, so a
     * readable list stays on offer next to an unreadable one.
     */
    private data class PlaceScope(
        val owner: String?,
        val keys: List<Preferences.Key<String>>,
        val separable: Boolean = false,
        /** Set aside with no owner yet ([placeUnowned] decides once it opens). */
        val unowned: Boolean = false,
    )

    private fun scopeOf(owner: String?) = PlaceScope(owner, buildList {
        add(favoritesKey(owner))
        add(recentsKey(owner))
        if (owner != null) add(syncBaseKey(owner))
    })

    private val earlierScope = PlaceScope(null, listOf(EARLIER_FAVORITES, EARLIER_RECENTS), separable = true)
    /** An earlier build's shared list at the update: the guest's keys, but nobody's yet. */
    private val legacyScope = PlaceScope(null, listOf(favoritesKey(null), recentsKey(null)), unowned = true)
    private val _unreadableCount = MutableStateFlow(0)
    /** Unreadable batches belonging to the current account or guest. */
    val unreadableCount: StateFlow<Int> = _unreadableCount

    private var unreadableBatchKeys: List<Pair<String, Set<Preferences.Key<String>>>> = emptyList()

    /**
     * Whether set-aside batch [batch] of [keys] is [owner]'s to see, retry and discard: their own
     * lists, or the places set aside at the update (an earlier build's list of unknown owner
     * included), which (like [recoverEarlierPlaces] and [discardEarlierPlaces]) belong to
     * whoever holds the phone, signed in or not.
     */
    private fun belongsTo(batch: String, keys: Set<Preferences.Key<String>>, owner: String?): Boolean =
        isUnownedBatch(batch) || isEarlierBatch(keys) || scopeOf(owner).keys.containsAll(keys)

    private fun isUnownedBatch(batch: String) = batch.startsWith(UNOWNED)

    private fun isEarlierBatch(keys: Set<Preferences.Key<String>>): Boolean =
        keys.isNotEmpty() && earlierScope.keys.containsAll(keys)

    fun unreadableCountFor(owner: String?): Int = synchronized(lock) {
        if (lists.ready && lists.owner == owner) _unreadableCount.value else 0
    }

    /** Deletes the set-aside batches of [owner], only while [owner]'s lists are the ones on screen. */
    suspend fun discardUnreadablePlaces(owner: String?, canCommit: () -> Boolean = { true }): Boolean = ownerLock.withLock {
        if (synchronized(lock) { !lists.ready || lists.owner != owner }) return@withLock false
        var confirmed = false
        writeInOrder {
            val prefs = dataStore.edit { current ->
                confirmed = canCommit()
                if (!confirmed) return@edit
                quarantinedBatches(current).filter { (batch, values) -> belongsTo(batch, values.keys, owner) }
                    .values.forEach { batch -> batch.values.forEach { (quarantineKey, _) -> current.remove(quarantineKey) } }
            }
            updateUnreadableCount(prefs)
        }
        confirmed
    }

    private fun updateUnreadableCount(prefs: Preferences) = synchronized(lock) {
        unreadableBatchKeys = quarantinedBatches(prefs).map { (batch, values) -> batch to values.keys }
        refreshUnreadableCount(lists.owner)
    }

    /** Recounts for [owner], the owner now on screen (also when it changes, [publish]). */
    private fun refreshUnreadableCount(owner: String?) {
        _unreadableCount.value = unreadableBatchKeys.count { (batch, keys) -> belongsTo(batch, keys, owner) }
    }

    /**
     * Whether [scope] holds a value that can never open: a wrong tag (another key, label or
     * device) or bytes that are not our envelope. Anything else (the Keystore busy, locked or
     * failing for the moment) is rethrown: the read fails and is tried again later, and nothing
     * is set aside on account of it.
     */
    private fun isUnreadable(prefs: Preferences, scope: PlaceScope): Boolean = unreadableKeys(prefs, scope).isNotEmpty()

    private fun unreadableKeys(prefs: Preferences, scope: PlaceScope): List<Preferences.Key<String>> = scope.keys.filter { key ->
        try {
            privateValue(prefs, key)
            false
        } catch (e: Exception) {
            if (isCorrupt(e)) true else throw e
        }
    }

    private fun quarantineIfUnreadable(prefs: MutablePreferences, scope: PlaceScope): Boolean {
        val unreadable = unreadableKeys(prefs, scope)
        if (unreadable.isEmpty()) return false
        val batch = (if (scope.unowned) UNOWNED else "") + java.util.UUID.randomUUID()
        for (key in if (scope.separable) unreadable else scope.keys) {
            prefs.remove(key)?.let { prefs[stringPreferencesKey("$QUARANTINE$batch.${key.name}")] = it }
        }
        scope.owner?.let { prefs[repairKey(it)] = true }
        return true
    }

    /**
     * Opens the set-aside batches again (the person tapped Try again). A batch that now opens
     * goes back where it came from: guest and earlier places join what is there; an account
     * still waiting for the server gets its copy back as it was; an account already restored
     * from the server gets the edits that copy had not synced ([SyncSnapshot.merged] against its
     * own base), which the next sync pushes. A batch that still fails stays aside. Returns how
     * many batches came back; throws if the Keystore is unavailable for now.
     */
    suspend fun retryUnreadablePlaces(): Int = ownerLock.withLock {
        val prefs = readPreferences()
        val onScreen = synchronized(lock) { lists.owner }
        // Only the owner on screen's batches: another account's are not this person's to open.
        fun openOrNull(key: Preferences.Key<String>, value: Pair<Preferences.Key<String>, String>): String? = try {
            sealed.open(value.second, "kova/datastore/${key.name}")
        } catch (e: Exception) {
            if (isCorrupt(e)) null else throw e
        }
        val opened = quarantinedBatches(prefs).filter { (batch, values) -> belongsTo(batch, values.keys, onScreen) }.mapNotNull { (batch, values) ->
            val plain: Map<Preferences.Key<String>, String> = if (isEarlierBatch(values.keys)) {
                // Independent lists: each one that opens comes back, the rest stay aside.
                values.entries.mapNotNull { (key, value) -> openOrNull(key, value)?.let { text -> Pair(key, text) } }.toMap()
            } else {
                values.mapValues { (key, value) -> openOrNull(key, value) ?: return@mapNotNull null }
            }
            if (plain.isEmpty()) null else batch to (values to plain)
        }.toMap()
        if (opened.isEmpty()) {
            updateUnreadableCount(prefs)
            return@withLock 0
        }
        val before = synchronized(lock) {
            val now = lists
            if (!now.ready || now.frozen) return@withLock 0
            lists = now.copy(ready = false) // edits wait for the write
            now
        }
        val owner = before.owner
        var restored = 0
        var shown: Lists? = null
        var guestCount = 0
        var earlierCount = 0
        try {
            writeInOrder {
                val after = dataStore.edit { p ->
                    val batches = quarantinedBatches(p)
                    for ((batch, read) in opened) {
                        val (seen, plain) = read
                        val stored = batches[batch] ?: continue
                        // Discarded meanwhile, or changed: left as it is now.
                        if (stored != seen) continue
                        if (isUnownedBatch(batch)) placeUnowned(p, plain, owner) else restoreBatch(p, plain)
                        plain.keys.forEach { key -> stored[key]?.let { (quarantineKey, _) -> p.remove(quarantineKey) } }
                        restored++
                    }
                    shown = before.copy(
                        favorites = decode(privateValue(p, favoritesKey(owner)), FavoritePlace.serializer()),
                        recents = decode(privateValue(p, recentsKey(owner)), RecentSearch.serializer()),
                        recovering = owner != null && p[repairKey(owner)] == true,
                    )
                    guestCount = guestCountIn(p)
                    earlierCount = earlierCountIn(p)
                }
                updateUnreadableCount(after)
            }
        } catch (e: Throwable) {
            synchronized(lock) { if (lists.owner == before.owner) lists = before }
            throw e
        }
        synchronized(lock) {
            val committed = checkNotNull(shown).copy(ready = true, revision = ++revisions)
            lists = committed
            publish(committed)
            _guestCount.value = guestCount
            _earlierCount.value = earlierCount
        }
        if (restored > 0) _changes.tryEmit(Unit)
        restored
    }

    /** Set-aside batches by id: each original key with its quarantine key and ciphertext. */
    private fun quarantinedBatches(prefs: Preferences): Map<String, Map<Preferences.Key<String>, Pair<Preferences.Key<String>, String>>> {
        val batches = LinkedHashMap<String, MutableMap<Preferences.Key<String>, Pair<Preferences.Key<String>, String>>>()
        for ((key, value) in prefs.asMap()) {
            val rest = key.name.takeIf { it.startsWith(QUARANTINE) }?.removePrefix(QUARANTINE) ?: continue
            val original = rest.substringAfter('.', "").takeIf { it.isNotEmpty() } ?: continue
            val sealedValue = value as? String ?: continue
            batches.getOrPut(rest.substringBefore('.')) { LinkedHashMap() }[stringPreferencesKey(original)] =
                Pair(stringPreferencesKey(key.name), sealedValue)
        }
        return batches
    }

    private fun restoreBatch(p: MutablePreferences, plain: Map<Preferences.Key<String>, String>) {
        val account = plain.keys.firstNotNullOfOrNull { accountOf(it.name) }
        if (account == null) {
            // Guest or earlier places: added to whatever is there now, nothing replaced.
            for ((key, value) in plain) {
                val isFavorites = key == favoritesKey(null) || key == EARLIER_FAVORITES
                val merged = if (isFavorites) {
                    val now = decode(privateValue(p, key), FavoritePlace.serializer())
                    val back = decode(value, FavoritePlace.serializer())
                    json.encodeToString(ListSerializer(FavoritePlace.serializer()),
                        now + back.filter { b -> now.none { it.title == b.title && it.subtitle == b.subtitle } })
                } else {
                    val now = decode(privateValue(p, key), RecentSearch.serializer())
                    val back = decode(value, RecentSearch.serializer())
                    json.encodeToString(ListSerializer(RecentSearch.serializer()),
                        (now + back.filter { b -> now.none { it.title == b.title && it.subtitle == b.subtitle } })
                            .sortedByDescending { it.date }.take(MAX_RECENTS))
                }
                putPrivate(p, key, merged)
            }
            return
        }
        if (p[repairKey(account)] == true) {
            // The server has not been asked yet: the account's own copy, as it was, editable
            // again. Until a pull lands ([applySynced] with a base), the next sync merges it as a
            // recovered copy ([SyncInput.restoredToken]), not by id alone: a place deleted on
            // another device must not come back under an id this copy re-saved it with.
            plain.forEach { (key, value) -> putPrivate(p, key, value) }
            p.remove(repairKey(account))
            p.remove(restoredKey(account))
            p[restoredTokenKey(account)] = java.util.UUID.randomUUID().toString()
            return
        }
        // Restored from the server since: only what this copy had not synced comes back, and
        // anything changed since that copy's base (on the server or on this phone) is kept.
        val local = SyncSnapshot(
            decode(plain[favoritesKey(account)], FavoritePlace.serializer()),
            decode(plain[recentsKey(account)], RecentSearch.serializer()),
            isoNow(),
        )
        val base = plain[syncBaseKey(account)]?.let { runCatching { json.decodeFromString(SyncSnapshot.serializer(), it) }.getOrNull() }
            ?: SyncSnapshot.empty
        val current = SyncSnapshot(
            decode(privateValue(p, favoritesKey(account)), FavoritePlace.serializer()),
            decode(privateValue(p, recentsKey(account)), RecentSearch.serializer()),
            isoNow(),
        )
        val merged = SyncSnapshot.restored(local, current, base, isoNow())
        putPrivate(p, favoritesKey(account), json.encodeToString(ListSerializer(FavoritePlace.serializer()), merged.favorites))
        putPrivate(p, recentsKey(account), json.encodeToString(ListSerializer(RecentSearch.serializer()), merged.recents))
        // The server's base stays: the edits added back are local changes against it.
    }

    private suspend fun readablePreferences(vararg scopes: PlaceScope): Preferences {
        val prefs = readPreferences()
        val distinct = scopes.distinct()
        val readable = if (distinct.any { isUnreadable(prefs, it) }) {
            dataStore.edit { current -> distinct.forEach { quarantineIfUnreadable(current, it) } }
        } else prefs
        updateUnreadableCount(readable)
        return readable
    }

    private fun putPrivate(prefs: MutablePreferences, key: Preferences.Key<String>, value: String) {
        prefs[key] = sealed.seal(value, "kova/datastore/${key.name}")
    }

    private fun privateValue(prefs: Preferences, key: Preferences.Key<String>): String? =
        prefs[key]?.let { sealed.open(it, "kova/datastore/${key.name}") }

    private fun movePrivate(prefs: MutablePreferences, source: Preferences.Key<String>, target: Preferences.Key<String>) {
        val value = privateValue(prefs, source) ?: return
        putPrivate(prefs, target, value)
        prefs.remove(source)
    }

    private fun legacyKeys(prefs: Preferences): List<Preferences.Key<String>> =
        prefs.asMap().mapNotNull { (key, value) ->
            val name = key.name
            val isPrivate = name == "favorites" || name == "recents" ||
                name.startsWith("favorites@") || name.startsWith("recents@") || name.startsWith("syncBase.") ||
                name == EARLIER_FAVORITES.name || name == EARLIER_RECENTS.name
            if (isPrivate && value is String && !sealed.isSealed(value)) stringPreferencesKey(name) else null
        }

    private fun sealLegacy(prefs: MutablePreferences) {
        for (key in legacyKeys(prefs)) putPrivate(prefs, key, checkNotNull(prefs[key]))
    }

    /** Publish the old contents only after their replacement ciphertext is on disk. */
    private suspend fun readPreferences(): Preferences {
        val prefs = dataStore.data.first()
        if (legacyKeys(prefs).isEmpty()) return prefs
        return dataStore.edit(::sealLegacy)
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
        private const val QUARANTINE = "quarantine."
        private fun repairKey(accountId: String) = booleanPreferencesKey("repair@$accountId")
        /** The build before tokens marked a restored copy with a flag; still read, and removed with the token. */
        private fun restoredKey(accountId: String) = booleanPreferencesKey("restored@$accountId")
        private fun restoredTokenKey(accountId: String) = stringPreferencesKey("restoredCopy@$accountId")
        private const val LEGACY_RESTORED = "legacy"
        /** Batch-id prefix of an earlier build's list set aside with its owner unknown. */
        private const val UNOWNED = "unowned-"

        /**
         * A value that will never open: a GCM tag that does not verify (another key, label or
         * device, or tampering) or bytes that are not our envelope (not Base64, too short, no
         * prefix). Keystore and provider failures are not: they may pass.
         */
        internal fun isCorrupt(e: Throwable): Boolean =
            e is javax.crypto.AEADBadTagException || e is IllegalArgumentException
        internal fun accountOf(key: String): String? = when {
            key.startsWith(QUARANTINE) -> accountOf(key.removePrefix(QUARANTINE).substringAfter('.'))
            key.startsWith("repair@") -> key.removePrefix("repair@")
            key.startsWith("restored@") -> key.removePrefix("restored@")
            key.startsWith("restoredCopy@") -> key.removePrefix("restoredCopy@")
            key.startsWith("favorites@") -> key.removePrefix("favorites@")
            key.startsWith("recents@") -> key.removePrefix("recents@")
            key.startsWith("syncBase.") -> key.removePrefix("syncBase.")
            else -> null
        }
        private val MIGRATED = booleanPreferencesKey("owners.v1")
        private val LEGACY_GUEST_HELD = booleanPreferencesKey("owners.legacyGuestHeld")
        /**
         * Set once [untagEarlierGuestBatches] has run. v2: v1 skipped phones that showed no sign
         * of a sign-in, which sign-out erases, so it runs again on them.
         */
        private val GUEST_BATCHES_UNTAGGED = booleanPreferencesKey("owners.guestBatchesUntagged.v2")
        private val PENDING_REMOVAL = stringSetPreferencesKey("owners.pendingRemoval")
        /** An earlier build's shared list that no account provably owned, set aside at the update. */
        private val EARLIER_FAVORITES = stringPreferencesKey("earlier.favorites")
        private val EARLIER_RECENTS = stringPreferencesKey("earlier.recents")

        private val iso: DateTimeFormatter = DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'").withZone(ZoneOffset.UTC)
        fun isoNow(): String = iso.format(Instant.now())
    }
}
