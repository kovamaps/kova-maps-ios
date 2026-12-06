package com.kovamaps.android

import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.store.LocalStore
import com.kovamaps.android.data.sync.SyncSnapshot
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Favorites and recents per owner: the guest's and each account's kept apart, joined only on request. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class AccountListsTests {
    private val here = LatLng(40.7, -74.0)

    private fun TestScope.newFile() = java.io.File.createTempFile("kova-lists", ".preferences_pb").also { it.delete(); it.deleteOnExit() }

    private suspend fun TestScope.store(file: java.io.File, dataStore: androidx.datastore.core.DataStore<androidx.datastore.preferences.core.Preferences>? = null): LocalStore {
        val ds = dataStore ?: PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        return LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds).also { it.loaded.first { l -> l } }
    }

    private fun LocalStore.titles() = favorites.value.map { it.title }

    @Test fun signingInShowsTheAccountsListsNotTheGuests() = runTest {
        val store = store(newFile())
        store.toggleFavorite("Guest cafe", "1 A St", here)
        store.addRecent("Guest search", "2 B St", here)
        store.switchTo("user-1")
        assertEquals(emptyList<String>(), store.titles())
        assertTrue(store.recents.value.isEmpty())
        store.toggleFavorite("Work", "3 C St", here)
        store.switchTo(null)
        assertEquals(listOf("Guest cafe"), store.titles())
        assertEquals(listOf("Guest search"), store.recents.value.map { it.title })
        store.switchTo("user-1")
        assertEquals(listOf("Work"), store.titles())
        assertEquals(2, store.guestCount.value)
    }

    @Test fun theOwnerOnScreenIsRememberedAcrossLaunches() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val first = store(file, ds)
        first.switchTo("user-1")
        first.toggleFavorite("Work", "3 C St", here)
        first.guestLists() // waits for the writes
        val again = store(file, ds)
        assertEquals("user-1", again.owner.value)
        assertEquals(listOf("Work"), again.titles())
    }

    @Test fun clearingAnAccountRemovesItsListsAndBaseButNotTheGuests() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val store = store(file, ds)
        store.toggleFavorite("Guest cafe", "1 A St", here)
        store.switchTo("user-1")
        store.toggleFavorite("Work", "3 C St", here)
        store.saveSyncBase("user-1", SyncSnapshot(store.favorites.value, emptyList(), LocalStore.isoNow()))
        store.clearAccount("user-1")
        assertNull("the guest's lists are on screen", store.owner.value)
        assertEquals(listOf("Guest cafe"), store.titles())
        assertEquals(SyncSnapshot.empty, store.syncBase("user-1"))
        val saved = ds.data.first().asMap()
        assertFalse("nothing of the account is left on disk: $saved", saved.values.joinToString().contains("Work"))
        store.switchTo("user-1")
        assertTrue(store.favorites.value.isEmpty())
    }

    @Test fun aWriteAskedBeforeAClearNeverLandsAfterIt() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val store = store(file, ds)
        store.switchTo("user-1")
        repeat(20) { store.toggleFavorite("Place $it", "x", here) }
        store.clearAccount("user-1")
        store.guestLists()
        assertFalse(ds.data.first().asMap().values.joinToString().contains("Place "))
    }

    @Test fun guestPlacesJoinAnAccountOnlyWhenAsked() = runTest {
        val store = store(newFile())
        store.toggleFavorite("Guest cafe", "1 A St", here)
        store.toggleFavorite("Shared", "9 Z St", here)
        store.addRecent("Guest search", "2 B St", here)
        assertEquals("nothing to import while signed out", 0, store.importGuest())
        store.switchTo("user-1")
        store.toggleFavorite("Shared", "9 Z St", here)
        store.toggleFavorite("Work", "3 C St", here)
        assertEquals(3, store.guestCount.value)
        val changes = mutableListOf<Unit>()
        val watch = backgroundScope.launch(kotlinx.coroutines.Dispatchers.Unconfined) { store.changes.collect { changes += it } }
        assertEquals(2, store.importGuest())
        watch.cancel()
        assertEquals(listOf("Shared", "Work", "Guest cafe"), store.titles())
        assertEquals(listOf("Guest search"), store.recents.value.map { it.title })
        assertTrue("an import is a local edit, so it syncs", changes.isNotEmpty())
        assertEquals(0, store.guestCount.value)
        store.switchTo(null)
        assertTrue("the guest's copy is emptied", store.favorites.value.isEmpty())
    }

    @Test fun anEarlierBuildsSyncedListMovesToItsAccount() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val legacy = """[{"id":"A1","title":"Home","subtitle":"1 Main St","latitude":40.7,"longitude":-74.0}]"""
        ds.edit {
            it[stringPreferencesKey("favorites")] = legacy
            it[stringPreferencesKey("syncBase.user-1")] = """{"favorites":[],"recents":[],"updatedAt":"2026-11-22T12:00:00.000Z"}"""
        }
        val store = store(file, ds)
        assertEquals("before the session is heard the old list shows", listOf("Home"), store.titles())
        store.switchTo("user-1")
        assertEquals(listOf("Home"), store.titles())
        assertEquals(0, store.guestCount.value)
        store.switchTo(null)
        assertTrue("it is the account's now, not the guest's", store.favorites.value.isEmpty())
    }

    @Test fun anEarlierBuildsListThatWasNeverSyncedStaysTheGuests() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        ds.edit { it[stringPreferencesKey("favorites")] = """[{"id":"A1","title":"Home","subtitle":"1 Main St","latitude":40.7,"longitude":-74.0}]""" }
        val store = store(file, ds)
        store.switchTo(null)
        store.switchTo("user-1")
        assertTrue("a later sign-in does not take it either", store.favorites.value.isEmpty())
        assertEquals(1, store.guestCount.value)
    }
}
