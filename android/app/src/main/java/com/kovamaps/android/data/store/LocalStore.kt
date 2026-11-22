package com.kovamaps.android.data.store

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.RecentSearch
import com.kovamaps.android.data.sync.SyncSnapshot
import kotlinx.coroutines.CoroutineScope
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

    /** Fires after a local edit (not after [applySynced]); the sync coordinator pushes on it. */
    private val _changes = MutableSharedFlow<Unit>(extraBufferCapacity = 8)
    val changes: SharedFlow<Unit> = _changes

    init {
        scope.launch {
            val prefs = dataStore.data.first()
            _favorites.value = decode(prefs[FAVORITES], FavoritePlace.serializer())
            _recents.value = decode(prefs[RECENTS], RecentSearch.serializer())
            _loaded.value = true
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

    private fun persist() {
        val favorites = json.encodeToString(ListSerializer(FavoritePlace.serializer()), _favorites.value)
        val recents = json.encodeToString(ListSerializer(RecentSearch.serializer()), _recents.value)
        scope.launch {
            dataStore.edit { it[FAVORITES] = favorites; it[RECENTS] = recents }
        }
    }

    // MARK: - Sync base (what this device last agreed on with the server)

    suspend fun syncBase(accountId: String): SyncSnapshot {
        val raw = dataStore.data.first()[stringPreferencesKey("syncBase.$accountId")] ?: return SyncSnapshot.empty
        return runCatching { json.decodeFromString(SyncSnapshot.serializer(), raw) }.getOrDefault(SyncSnapshot.empty)
    }

    suspend fun saveSyncBase(accountId: String, snapshot: SyncSnapshot) {
        dataStore.edit { it[stringPreferencesKey("syncBase.$accountId")] = json.encodeToString(SyncSnapshot.serializer(), snapshot) }
    }

    suspend fun clearSyncBase(accountId: String) {
        dataStore.edit { it.remove(stringPreferencesKey("syncBase.$accountId")) }
    }

    private fun <T> decode(raw: String?, serializer: kotlinx.serialization.KSerializer<T>): List<T> {
        raw ?: return emptyList()
        return runCatching { json.decodeFromString(ListSerializer(serializer), raw) }.getOrDefault(emptyList())
    }

    companion object {
        const val MAX_RECENTS = 10
        private val FAVORITES = stringPreferencesKey("favorites")
        private val RECENTS = stringPreferencesKey("recents")

        private val iso: DateTimeFormatter = DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'").withZone(ZoneOffset.UTC)
        fun isoNow(): String = iso.format(Instant.now())
    }
}
