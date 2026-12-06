package com.kovamaps.android.data.store

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.RecentSearch
import com.kovamaps.android.data.sync.SyncSnapshot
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
 * ([clearAccount]); the guest's stay.
 */
class LocalStore(
    context: Context,
    private val scope: CoroutineScope,
    /** The app's one store by default; a test hands in its own so it shares no file or thread with another. */
    private val dataStore: DataStore<Preferences> = context.dataStore,
) {
    private val json = Json { ignoreUnknownKeys = true; explicitNulls = false; encodeDefaults = true }

    private val _favorites = MutableStateFlow<List<FavoritePlace>>(emptyList())
    val favorites: StateFlow<List<FavoritePlace>> = _favorites

    private val _recents = MutableStateFlow<List<RecentSearch>>(emptyList())
    val recents: StateFlow<List<RecentSearch>> = _recents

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
     * an account just before that account is cleared must not land after the clear.
     */
    private val writes = Channel<suspend () -> Unit>(Channel.UNLIMITED)

    /** Held to change [owner] or load lists, so a switch and a load never interleave. */
    private val ownerLock = Mutex()

    init {
        scope.launch { for (write in writes) runCatching { write() } }
        scope.launch {
            ownerLock.withLock {
                val prefs = dataStore.data.first()
                val owner = prefs[OWNER]
                _owner.value = owner
                _favorites.value = decode(prefs[favoritesKey(owner)], FavoritePlace.serializer())
                _recents.value = decode(prefs[recentsKey(owner)], RecentSearch.serializer())
                _guestCount.value = guestCountIn(prefs)
                _loaded.value = true
            }
        }
    }

    fun isFavorite(title: String, subtitle: String): Boolean =
        _favorites.value.any { it.title == title && it.subtitle == subtitle }

    fun favoriteFor(title: String, subtitle: String): FavoritePlace? =
        _favorites.value.firstOrNull { it.title == title && it.subtitle == subtitle }

    fun toggleFavorite(title: String, subtitle: String, coordinate: LatLng): Boolean {
        val existing = favoriteFor(title, subtitle)
        val next = if (existing != null) _favorites.value - existing else _favorites.value + FavoritePlace(
            id = FavoritePlace.newId(),
            title = title,
            subtitle = subtitle,
            latitude = coordinate.latitude,
            longitude = coordinate.longitude,
        )
        setFavorites(next)
        return existing == null
    }

    fun updateFavorite(updated: FavoritePlace) {
        setFavorites(_favorites.value.map { if (it.id == updated.id) updated else it })
    }

    fun removeFavorite(id: String) {
        setFavorites(_favorites.value.filterNot { it.id == id })
    }

    fun addRecent(title: String, subtitle: String, coordinate: LatLng) {
        val without = _recents.value.filterNot { it.title == title && it.subtitle == subtitle }
        val entry = RecentSearch(
            id = FavoritePlace.newId(),
            title = title,
            subtitle = subtitle,
            latitude = coordinate.latitude,
            longitude = coordinate.longitude,
            date = isoNow(),
        )
        setRecents((listOf(entry) + without).take(MAX_RECENTS))
    }

    fun clearRecents() = setRecents(emptyList())

    /** Data that just came from the server: stored, not re-announced as a local change. */
    fun applySynced(favorites: List<FavoritePlace>, recents: List<RecentSearch>) {
        _favorites.value = favorites
        _recents.value = recents.take(MAX_RECENTS)
        persist()
    }

    private fun setFavorites(list: List<FavoritePlace>) {
        _favorites.value = list
        persist()
        _changes.tryEmit(Unit)
    }

    private fun setRecents(list: List<RecentSearch>) {
        _recents.value = list
        persist()
        _changes.tryEmit(Unit)
    }

    /** Saves the lists on screen as their owner's, the owner read now, not when the write runs. */
    private fun persist() {
        val owner = _owner.value
        val favorites = json.encodeToString(ListSerializer(FavoritePlace.serializer()), _favorites.value)
        val recents = json.encodeToString(ListSerializer(RecentSearch.serializer()), _recents.value)
        if (owner == null) _guestCount.value = _favorites.value.size + _recents.value.size
        enqueue { dataStore.edit { it[favoritesKey(owner)] = favorites; it[recentsKey(owner)] = recents } }
    }

    private fun enqueue(write: suspend () -> Unit) {
        writes.trySend(write)
    }

    /** Runs [write] after every write already asked for, and returns when it has run. */
    private suspend fun writeInOrder(write: suspend () -> Unit) {
        val done = CompletableDeferred<Unit>()
        writes.send { try { write() } finally { done.complete(Unit) } }
        done.await()
    }

    // MARK: - Owners

    /**
     * Shows [owner]'s lists (null: the guest's). The first switch after updating from a build
     * that kept one shared list hands that list to the account it was last synced with, so a
     * signed-in person keeps their places; otherwise it stays the guest's.
     */
    suspend fun switchTo(owner: String?) {
        if (!_loaded.value) _loaded.first { it }
        ownerLock.withLock {
            writeInOrder {
                dataStore.edit { prefs ->
                    if (prefs[MIGRATED] != true) {
                        prefs[MIGRATED] = true
                        if (owner != null && prefs.contains(syncBaseKey(owner)) && !prefs.contains(favoritesKey(owner))) {
                            prefs[favoritesKey(owner)] = prefs[favoritesKey(null)] ?: "[]"
                            prefs[recentsKey(owner)] = prefs[recentsKey(null)] ?: "[]"
                            prefs.remove(favoritesKey(null))
                            prefs.remove(recentsKey(null))
                        }
                    }
                    if (owner == null) prefs.remove(OWNER) else prefs[OWNER] = owner
                }
            }
            val prefs = dataStore.data.first()
            _owner.value = owner
            _favorites.value = decode(prefs[favoritesKey(owner)], FavoritePlace.serializer())
            _recents.value = decode(prefs[recentsKey(owner)], RecentSearch.serializer())
            _guestCount.value = guestCountIn(prefs)
        }
    }

    /**
     * Removes [accountId]'s lists and sync base from this phone. If they are on screen, the
     * guest's lists take their place. Never touches the guest's lists.
     */
    suspend fun clearAccount(accountId: String) {
        writeInOrder {
            dataStore.edit {
                it.remove(favoritesKey(accountId))
                it.remove(recentsKey(accountId))
                it.remove(syncBaseKey(accountId))
                if (it[OWNER] == accountId) it.remove(OWNER)
            }
        }
        if (_owner.value == accountId) switchTo(null)
    }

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
    suspend fun importGuest(): Int {
        val account = _owner.value ?: return 0
        val (guestFavorites, guestRecents) = guestLists()
        if (_owner.value != account) return 0
        val favorites = _favorites.value
        val newFavorites = guestFavorites.filter { g -> favorites.none { it.title == g.title && it.subtitle == g.subtitle } }
        val recents = _recents.value
        val newRecents = guestRecents.filter { g -> recents.none { it.title == g.title && it.subtitle == g.subtitle } }
        if (newFavorites.isNotEmpty()) setFavorites(favorites + newFavorites)
        if (newRecents.isNotEmpty()) setRecents((recents + newRecents).sortedByDescending { it.date }.take(MAX_RECENTS))
        writeInOrder { dataStore.edit { it.remove(favoritesKey(null)); it.remove(recentsKey(null)) } }
        _guestCount.value = 0
        return newFavorites.size + newRecents.size
    }

    private fun guestCountIn(prefs: Preferences): Int =
        decode(prefs[favoritesKey(null)], FavoritePlace.serializer()).size + decode(prefs[recentsKey(null)], RecentSearch.serializer()).size

    // MARK: - Sync base (what this device last agreed on with the server)

    suspend fun syncBase(accountId: String): SyncSnapshot {
        val raw = dataStore.data.first()[syncBaseKey(accountId)] ?: return SyncSnapshot.empty
        return runCatching { json.decodeFromString(SyncSnapshot.serializer(), raw) }.getOrDefault(SyncSnapshot.empty)
    }

    suspend fun saveSyncBase(accountId: String, snapshot: SyncSnapshot) {
        dataStore.edit { it[syncBaseKey(accountId)] = json.encodeToString(SyncSnapshot.serializer(), snapshot) }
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
        private val MIGRATED = booleanPreferencesKey("owners.v1")

        private val iso: DateTimeFormatter = DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'").withZone(ZoneOffset.UTC)
        fun isoNow(): String = iso.format(Instant.now())
    }
}
