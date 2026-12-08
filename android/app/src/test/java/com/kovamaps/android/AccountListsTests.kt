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

    /** A store as after a launch where the session turned out to be [owner]'s (null: signed out). */
    private suspend fun TestScope.store(file: java.io.File, dataStore: androidx.datastore.core.DataStore<androidx.datastore.preferences.core.Preferences>? = null, owner: String? = null): LocalStore {
        val ds = dataStore ?: PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        return LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox).also { it.switchTo(owner) }
    }

    /** A DataStore whose writes can be held, like a slow disk. */
    private class GatedStore(private val inner: androidx.datastore.core.DataStore<androidx.datastore.preferences.core.Preferences>) :
        androidx.datastore.core.DataStore<androidx.datastore.preferences.core.Preferences> {
        @Volatile var gate: kotlinx.coroutines.CompletableDeferred<Unit>? = null
        val writeStarted = kotlinx.coroutines.CompletableDeferred<Unit>()
        override val data get() = inner.data
        override suspend fun updateData(
            transform: suspend (androidx.datastore.preferences.core.Preferences) -> androidx.datastore.preferences.core.Preferences,
        ): androidx.datastore.preferences.core.Preferences {
            writeStarted.complete(Unit)
            gate?.await()
            return inner.updateData(transform)
        }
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

    @Test fun nothingIsShownUntilTheSessionIsKnown() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val first = store(file, ds)
        first.switchTo("user-1")
        first.toggleFavorite("Work", "3 C St", here)
        first.guestLists() // waits for the writes
        // The next launch: the store knows whose lists were last shown, but shows none of them
        // (a widget, the car, the map) until the session has been heard.
        val again = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox)
        assertFalse(again.loaded.value)
        assertTrue(again.favorites.value.isEmpty())
        again.toggleFavorite("Before the session", "x", here)
        assertTrue("an edit before then is refused", again.favorites.value.isEmpty())
        assertEquals("user-1", again.savedOwner())
        again.switchTo("user-1")
        assertTrue(again.loaded.value)
        assertEquals(listOf("Work"), again.titles())
    }

    @Test fun aSessionThatEndsByItselfOnlyHidesTheAccountsLists() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val store = store(file, ds, owner = "user-1")
        store.toggleFavorite("Not yet synced", "3 C St", here)
        store.switchTo(null)
        assertTrue("hidden from whoever has the phone now", store.favorites.value.isEmpty())
        store.switchTo("user-1")
        assertEquals("back when the same account signs in", listOf("Not yet synced"), store.titles())
    }

    @Test fun anotherAccountSigningInRemovesEveryOtherAccountsLists() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val store = store(file, ds, owner = "user-1")
        store.toggleFavorite("Work", "3 C St", here)
        store.saveSyncBase("user-1", SyncSnapshot(store.favorites.value, emptyList(), LocalStore.isoNow()))
        store.switchTo(null) // the session ended by itself: hidden, kept
        store.toggleFavorite("Guest cafe", "1 A St", here)
        store.switchTo("user-2")
        val saved = ds.data.first().asMap()
        assertFalse("user-1's lists left with user-2's sign-in: $saved", saved.keys.any { LocalStore.accountOf(it.name) == "user-1" })
        assertEquals(SyncSnapshot.empty, store.syncBase("user-1"))
        assertEquals("the guest's stay", 1, store.guestCount.value)
    }

    @Test fun anEditDuringAClearIsRefusedAndNeverRecreatesTheAccount() = runTest {
        val file = newFile()
        val ds = GatedStore(PreferenceDataStoreFactory.create(scope = backgroundScope) { file })
        val store = store(file, ds, owner = "user-1")
        store.toggleFavorite("Work", "3 C St", here)
        store.guestLists()
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        ds.gate = gate
        val clearing = launch { store.clearAccount("user-1") }
        testScheduler.runCurrent()
        // The clear is waiting on the disk; the person taps a place meanwhile.
        store.toggleFavorite("Late", "4 D St", here)
        store.addRecent("Late search", "4 D St", here)
        gate.complete(Unit)
        ds.gate = null
        clearing.join()
        store.guestLists()
        val saved = ds.data.first().asMap()
        assertFalse("nothing of user-1 is on disk: $saved", saved.keys.any { it.name.endsWith("@user-1") })
        assertFalse(ds.data.first().privateJsonValues().contains("Late"))
        assertNull(store.owner.value)
    }

    @Test fun syncedListsAndBaseAreOnDiskBeforeApplySyncedReturns() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val store = store(file, ds, owner = "user-1")
        val pulled = com.kovamaps.android.data.model.FavoritePlace(id = "P1", title = "Pulled", subtitle = "x", latitude = 40.7, longitude = -74.0)
        val at = store.snapshot()!!.revision
        val base = SyncSnapshot(listOf(pulled), emptyList(), LocalStore.isoNow(), version = 4)
        assertEquals(LocalStore.Applied.DONE, store.applySynced("user-1", at, base.favorites, base.recents, base))
        assertTrue("written, not just queued", ds.data.first().privateJson(stringPreferencesKey("favorites@user-1")).orEmpty().contains("P1"))
        assertTrue(ds.data.first().privateJson(stringPreferencesKey("syncBase.user-1")).orEmpty().contains("P1"))
        assertEquals("another account's sync is refused", LocalStore.Applied.NOT_ON_SCREEN, store.applySynced("user-2", store.snapshot()!!.revision, emptyList(), emptyList()))
        assertEquals(listOf("Pulled"), store.titles())
    }

    @Test fun aMergeMadeBeforeAnEditIsRefusedAndTheEditKept() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val store = store(file, ds, owner = "user-1")
        val seen = store.snapshot()!!
        // An edit lands while the pass works out its merge from what it saw.
        store.toggleFavorite("Edited meanwhile", "4 D St", here)
        val pulled = com.kovamaps.android.data.model.FavoritePlace(id = "P2", title = "Pulled", subtitle = "x", latitude = 40.7, longitude = -74.0)
        assertEquals(LocalStore.Applied.STALE, store.applySynced("user-1", seen.revision, seen.favorites + pulled, seen.recents))
        assertEquals(listOf("Edited meanwhile"), store.titles())
        // Merged again from the lists as they are now, it goes through.
        val now = store.snapshot()!!
        assertEquals(LocalStore.Applied.DONE, store.applySynced("user-1", now.revision, now.favorites + pulled, now.recents))
        assertEquals(listOf("Edited meanwhile", "Pulled"), store.titles())
    }

    @Test fun aMergeEqualToTheScreenIsStillWrittenToDisk() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val store = store(file, ds, owner = "user-1")
        store.toggleFavorite("Kept", "1 A St", here)
        store.guestLists() // the edit is on disk
        ds.edit { it.remove(stringPreferencesKey("favorites@user-1")) } // as if that write had failed
        val now = store.snapshot()!!
        assertEquals(LocalStore.Applied.DONE, store.applySynced("user-1", now.revision, now.favorites, now.recents))
        assertTrue(ds.data.first().privateJson(stringPreferencesKey("favorites@user-1")).orEmpty().contains("Kept"))
    }

    private val legacyJson = kotlinx.serialization.json.Json { encodeDefaults = true }
    private fun legacyList(vararg titles: String) = legacyJson.encodeToString(
        kotlinx.serialization.builtins.ListSerializer(com.kovamaps.android.data.model.FavoritePlace.serializer()),
        titles.mapIndexed { i, t -> com.kovamaps.android.data.model.FavoritePlace(id = "L$i", title = t, subtitle = "x", latitude = 40.7, longitude = -74.0) },
    )

    @Test fun legacyPrivateValuesAreSealedInPlaceBeforeTheyAreRead() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val favorites = stringPreferencesKey("favorites@user-1")
        val recents = stringPreferencesKey("recents@user-1")
        val syncBase = stringPreferencesKey("syncBase.user-1")
        val earlier = stringPreferencesKey("earlier.favorites")
        val owner = stringPreferencesKey("owner")
        val oldFavorites = legacyList("Private favorite")
        ds.edit {
            it[owner] = "user-1"
            it[favorites] = oldFavorites
            it[recents] = "[]"
            it[syncBase] = """{"favorites":$oldFavorites,"recents":[],"updatedAt":"2026-11-22T12:00:00Z","version":3}"""
            it[earlier] = legacyList("Private legacy")
        }
        val unavailable = object : com.kovamaps.android.data.secure.SecretBox by testPlacesBox {
            override fun seal(plain: ByteArray, label: String): ByteArray = throw java.security.KeyStoreException("unavailable")
        }
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val blocked = LocalStore(context, backgroundScope, ds, placesBox = unavailable)
        try {
            blocked.savedOwner()
            org.junit.Assert.fail("first read must wait for a successful migration")
        } catch (_: java.security.KeyStoreException) {
            assertEquals(oldFavorites, ds.data.first()[favorites])
        }

        val store = LocalStore(context, backgroundScope, ds, placesBox = testPlacesBox)
        assertEquals("user-1", store.savedOwner())
        val sealed = ds.data.first()
        for (key in listOf(favorites, recents, syncBase, earlier)) assertTrue(sealed[key]!!.startsWith("aesgcm:v1:"))
        assertFalse(file.readBytes().decodeToString().contains("Private"))
        assertEquals(oldFavorites, sealed.privateJson(favorites))
        assertEquals(3L, store.syncBase("user-1").version)
        store.switchTo("user-1")
        assertEquals(listOf("Private favorite"), store.titles())

        // Ciphertext copied onto another key is quarantined with that account's other values.
        ds.edit {
            it[recents] = sealed[favorites]!!
            it[stringPreferencesKey("favorites")] = legacyList("Guest")
        }
        store.switchTo("user-1")
        assertTrue(store.loaded.value)
        assertTrue(store.favorites.value.isEmpty())
        assertEquals(1, store.guestCount.value)
        assertEquals(1, store.earlierCount.value)
        assertEquals("one batch, the account's", 1, store.unreadableCount.value)
        assertTrue(ds.data.first().asMap().filterKeys { it.name.startsWith("quarantine.") }.values.any { it == sealed[favorites] })
        assertTrue(store.syncInput("user-1").recovering)
        assertFalse("not the owner on screen", store.discardUnreadablePlaces(null))
        assertEquals(1, store.unreadableCount.value)
        assertTrue(store.discardUnreadablePlaces("user-1"))
        assertEquals(0, store.unreadableCount.value)
        assertFalse(ds.data.first().asMap().keys.any { it.name.startsWith("quarantine.") })
        assertTrue("discard does not clear the server recovery requirement", store.syncInput("user-1").recovering)
    }

    @Test fun unreadableGuestAndEarlierPlacesDoNotHideTheAccount() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val store = store(file, ds, owner = "user-1")
        store.toggleFavorite("Readable", "", here)
        store.guestLists()
        ds.edit {
            it[stringPreferencesKey("favorites")] = "aesgcm:v1:invalid"
            it[stringPreferencesKey("earlier.recents")] = "aesgcm:v1:invalid"
        }

        store.switchTo("user-1")

        assertEquals(listOf("Readable"), store.titles())
        assertEquals(0, store.guestCount.value)
        assertEquals(0, store.earlierCount.value)
        assertEquals("only the earlier batch, offered to whoever holds the phone", 1, store.unreadableCount.value)
        assertFalse(store.syncInput("user-1").recovering)
        store.switchTo(null)
        assertEquals("signed out: the guest batch and the earlier one", 2, store.unreadableCount.value)
        assertTrue(store.discardUnreadablePlaces(null))
        assertTrue(quarantined(ds.data.first()).isEmpty())
    }

    @Test fun earlierPlacesSetAsideStayOnOfferAndCanBeRetriedOrDiscarded() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val first = store(file, ds, owner = "user-1")
        first.toggleFavorite("Mine", "", here)
        val earlierFavorites = stringPreferencesKey("earlier.favorites")
        val earlierRecents = stringPreferencesKey("earlier.recents")
        ds.edit {
            it[earlierFavorites] = legacyList("Old favorite")
            it[earlierRecents] = legacyJson.encodeToString(
                kotlinx.serialization.builtins.ListSerializer(com.kovamaps.android.data.model.RecentSearch.serializer()),
                listOf(com.kovamaps.android.data.model.RecentSearch("R0", "Old search", "y", 40.7, -74.0, "2026-11-01")),
            )
        }
        first.savedOwner() // seals both in place
        val sealedRecents = ds.data.first()[earlierRecents]!!.removePrefix("aesgcm:v1:")
        val box = FlakyBox().apply { badValues = setOf(sealedRecents) }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        store.switchTo("user-1")

        assertEquals(listOf("Mine"), store.titles())
        assertEquals("the readable favorites are still offered", 1, store.earlierCount.value)
        assertTrue(quarantined(ds.data.first()).single().name.endsWith(".earlier.recents"))
        assertEquals("the signed-in person sees the earlier batch", 1, store.unreadableCount.value)
        assertEquals(0, store.retryUnreadablePlaces())
        box.badValues = emptySet()
        assertEquals("Try again reaches the earlier batch", 1, store.retryUnreadablePlaces())
        assertEquals(2, store.earlierCount.value)
        assertEquals(0, store.unreadableCount.value)
        assertTrue(quarantined(ds.data.first()).isEmpty())
        assertEquals(listOf("Mine"), store.titles())

        // A batch an earlier build set aside whole: the list that opens comes back, the other stays.
        val now = ds.data.first()
        ds.edit {
            it.remove(earlierFavorites); it.remove(earlierRecents)
            it[stringPreferencesKey("quarantine.old.earlier.favorites")] = now[earlierFavorites]!!
            it[stringPreferencesKey("quarantine.old.earlier.recents")] = now[earlierRecents]!!
        }
        box.badValues = setOf(now[earlierRecents]!!.removePrefix("aesgcm:v1:"))
        store.switchTo(null)
        assertEquals(0, store.earlierCount.value)
        assertEquals("signed out sees it too", 1, store.unreadableCount.value)
        assertEquals(1, store.retryUnreadablePlaces())
        assertEquals(1, store.earlierCount.value)
        assertEquals(1, store.unreadableCount.value)
        assertTrue(quarantined(ds.data.first()).single().name.endsWith(".earlier.recents"))
        assertTrue(store.discardUnreadablePlaces(null))
        assertTrue(quarantined(ds.data.first()).isEmpty())
        assertEquals(1, store.recoverEarlierPlaces())
        assertEquals(listOf("Old favorite"), store.titles())
    }

    /** [testPlacesBox], except that opening fails with [failure] (all values) or a bad tag ([badValues] only). */
    private class FlakyBox : com.kovamaps.android.data.secure.SecretBox by testPlacesBox {
        @Volatile var failure: (() -> Exception)? = null
        @Volatile var badValues: Set<String> = emptySet()
        override fun open(sealed: ByteArray, label: String): ByteArray {
            failure?.let { throw it() }
            if (java.util.Base64.getEncoder().encodeToString(sealed) in badValues) throw javax.crypto.AEADBadTagException("tag")
            return testPlacesBox.open(sealed, label)
        }
    }

    private fun quarantined(prefs: androidx.datastore.preferences.core.Preferences) = prefs.asMap().keys.filter { it.name.startsWith("quarantine.") }

    private fun place(title: String) = com.kovamaps.android.data.model.FavoritePlace(title, title, "", 40.7, -74.0)

    @Test fun aSignedOutSheetCannotSeeOrDiscardAnAccountsUnreadableData() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val store = store(file, ds, owner = "user-1")
        store.toggleFavorite("Mine", "", here)
        store.guestLists()
        ds.edit { it[stringPreferencesKey("recents@user-1")] = "aesgcm:v1:invalid" }
        store.switchTo("user-1")
        assertEquals(1, store.unreadableCount.value)
        // The session ended on its own: the account's lists are hidden, not removed.
        store.switchTo(null, removeOtherAccounts = false)
        assertEquals("not offered to whoever holds the phone signed out", 0, store.unreadableCount.value)
        ds.edit { it[stringPreferencesKey("recents")] = "aesgcm:v1:invalid" }
        store.switchTo(null, removeOtherAccounts = false)
        assertEquals("only the guest batch is counted", 1, store.unreadableCount.value)
        assertTrue(store.discardUnreadablePlaces(null))
        assertEquals(0, store.unreadableCount.value)
        assertEquals(0, store.retryUnreadablePlaces())
        val kept = quarantined(ds.data.first())
        assertTrue("user-1's batch is still there", kept.isNotEmpty() && kept.all { it.name.endsWith("@user-1") })
        assertFalse("nor can a stale sheet name the account", store.discardUnreadablePlaces("user-1"))
        store.switchTo("user-1")
        assertEquals("back for its own account", 1, store.unreadableCount.value)
    }

    @Test fun aKeystoreErrorFailsTheReadAndSetsNothingAside() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val first = store(file, ds, owner = "user-1")
        first.toggleFavorite("Work", "", here)
        first.guestLists()
        val box = FlakyBox().apply { failure = { java.security.ProviderException("Keystore busy") } }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        try {
            store.switchTo("user-1")
            org.junit.Assert.fail("a passing Keystore failure fails the read")
        } catch (_: java.security.ProviderException) {}
        assertFalse(store.loaded.value)
        assertTrue(quarantined(ds.data.first()).isEmpty())
        box.failure = { java.security.KeyStoreException("locked") }
        try { store.switchTo("user-1"); org.junit.Assert.fail() } catch (_: java.security.KeyStoreException) {}
        assertTrue(quarantined(ds.data.first()).isEmpty())
        // Tried again once the Keystore answers: everything is still there.
        box.failure = null
        store.switchTo("user-1")
        assertEquals(listOf("Work"), store.titles())
        assertEquals(0, store.unreadableCount.value)
        assertFalse(store.syncInput("user-1").recovering)
    }

    @Test fun tryAgainBringsBackGuestPlacesThatOpenLater() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val first = store(file, ds)
        first.toggleFavorite("Guest A", "", here)
        first.guestLists()
        val box = FlakyBox().apply { badValues = ds.data.first().asMap().values.filterIsInstance<String>().map { it.removePrefix("aesgcm:v1:") }.toSet() }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        store.switchTo(null)
        assertTrue(store.titles().isEmpty())
        assertEquals(1, store.unreadableCount.value)
        store.toggleFavorite("Guest B", "", here)
        assertEquals("still unreadable: kept aside", 0, store.retryUnreadablePlaces())
        assertEquals(1, store.unreadableCount.value)
        box.badValues = emptySet()
        assertEquals(1, store.retryUnreadablePlaces())
        assertEquals(setOf("Guest A", "Guest B"), store.titles().toSet())
        assertEquals(0, store.unreadableCount.value)
        assertTrue(quarantined(ds.data.first()).isEmpty())
        // On disk too, not only on screen.
        val again = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox).also { it.switchTo(null) }
        assertEquals(setOf("Guest A", "Guest B"), again.titles().toSet())
    }

    /** An account with a synced base of Kept and Deleted, then two edits not yet synced: Unsynced added, Deleted removed. */
    private suspend fun TestScope.accountWithUnsyncedEdits(ds: androidx.datastore.core.DataStore<androidx.datastore.preferences.core.Preferences>, file: java.io.File): Set<String> {
        val first = store(file, ds, owner = "user-1")
        val synced = listOf(place("Kept"), place("Deleted"))
        first.applySynced("user-1", first.snapshot()!!.revision, synced, emptyList(), base = SyncSnapshot(synced, emptyList(), "2026-12-01T00:00:00.000Z", 3))
        first.toggleFavorite("Unsynced", "", here)
        first.removeFavorite("Deleted")
        first.guestLists()
        return ds.data.first().asMap().filterKeys { it.name.endsWith("user-1") }.values.filterIsInstance<String>()
            .map { it.removePrefix("aesgcm:v1:") }.toSet()
    }

    @Test fun tryAgainBeforeTheServerRestoreGivesTheAccountItsOwnCopyBack() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val box = FlakyBox().apply { badValues = accountWithUnsyncedEdits(ds, file) }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        store.switchTo("user-1")
        assertTrue(store.syncInput("user-1").recovering)
        box.badValues = emptySet()
        assertEquals(1, store.retryUnreadablePlaces())
        assertEquals(setOf("Kept", "Unsynced"), store.titles().toSet())
        assertFalse(store.syncInput("user-1").recovering)
        assertTrue("the first pull still merges it as a recovered copy", store.syncInput("user-1").restoredCopy)
        assertEquals("its own base came back with it", setOf("Kept", "Deleted"), store.syncBase("user-1").favorites.map { it.title }.toSet())
        store.toggleFavorite("Editable again", "", here)
        assertTrue(store.titles().contains("Editable again"))
    }

    @Test fun tryAgainAfterTheServerRestoreMergesOnlyTheUnsyncedEdits() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val box = FlakyBox().apply { badValues = accountWithUnsyncedEdits(ds, file) }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        store.switchTo("user-1")
        // Restored from the server, which also has a place added on another device.
        val server = listOf(place("Kept"), place("Deleted"), place("From another phone"))
        val serverCopy = SyncSnapshot(server, emptyList(), "2026-12-02T00:00:00.000Z", 4)
        assertEquals(LocalStore.Applied.DONE, store.applySynced("user-1", store.snapshot()!!.revision, server, emptyList(), base = serverCopy))
        assertFalse(store.syncInput("user-1").recovering)
        box.badValues = emptySet()
        assertEquals(1, store.retryUnreadablePlaces())
        assertEquals(setOf("Kept", "From another phone", "Unsynced"), store.titles().toSet())
        assertEquals("the server's base stays, so the edits sync as local changes", serverCopy.favorites, store.syncBase("user-1").favorites)
        assertEquals(0, store.unreadableCount.value)
    }

    @Test fun tryAgainNeverOverwritesAnEditMadeSinceTheRecoveredCopysBase() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val first = store(file, ds, owner = "user-1")
        val synced = listOf(place("Kept"), place("Deleted"), place("Other"))
        first.applySynced("user-1", first.snapshot()!!.revision, synced, emptyList(), base = SyncSnapshot(synced, emptyList(), "2026-12-01T00:00:00.000Z", 3))
        // Edits this copy never synced: Kept renamed, Other removed, Fresh added.
        first.updateFavorite(place("Kept").copy(customTitle = "Older name"))
        first.removeFavorite("Other")
        first.toggleFavorite("Fresh", "", here)
        first.guestLists()
        val box = FlakyBox().apply {
            badValues = ds.data.first().asMap().filterKeys { it.name.endsWith("user-1") }.values.filterIsInstance<String>()
                .map { it.removePrefix("aesgcm:v1:") }.toSet()
        }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        store.switchTo("user-1")
        store.applySynced("user-1", store.snapshot()!!.revision, synced, emptyList(), base = SyncSnapshot(synced, emptyList(), "2026-12-02T00:00:00.000Z", 4))
        // Newer edits on this phone after the server restore.
        store.updateFavorite(place("Kept").copy(customTitle = "Newer name"))
        store.updateFavorite(place("Other").copy(customTitle = "Edited since"))
        box.badValues = emptySet()
        assertEquals(1, store.retryUnreadablePlaces())
        val byId = store.favorites.value.associateBy { it.id }
        assertEquals("the newer edit wins", "Newer name", byId["Kept"]?.customTitle)
        assertEquals("edited since: the old deletion does not remove it", "Edited since", byId["Other"]?.customTitle)
        assertTrue("untouched since the base: still there", "Deleted" in byId)
        assertTrue("added only in the recovered copy: comes back", store.titles().contains("Fresh"))
    }

    @Test fun restoredKeepsTheCurrentRecentForTheSamePlaceWhateverItsTime() {
        fun recent(id: String, title: String, date: String) = com.kovamaps.android.data.model.RecentSearch(id, title, "1 A St", 40.7, -74.0, date)
        val current = recent("now-1", "Cafe", "2026-12-01T00:00:00.000Z")
        // Same place (title and address) under another id, with a later clock: an older copy coming back.
        val recovered = recent("old-1", "Cafe", "2026-12-07T00:00:00.000Z")
        val other = recent("old-2", "Library", "2026-11-01T00:00:00.000Z")
        val out = SyncSnapshot.restored(
            SyncSnapshot(emptyList(), listOf(recovered, other), "t"),
            SyncSnapshot(emptyList(), listOf(current), "t"),
            SyncSnapshot.empty, "now",
        ).recents
        assertEquals(listOf("now-1", "old-2"), out.map { it.id })
    }

    @Test fun restoredKeepsUnchangedCurrentEntriesWhenRecoveredIdsWereRecreated() {
        val favorite = place("Cafe").copy(subtitle = "1 A St")
        val recent = com.kovamaps.android.data.model.RecentSearch("recent", "Cafe", "1 A St", 40.7, -74.0, "2026-12-01")
        val current = SyncSnapshot(listOf(favorite), listOf(recent), "t")
        val recovered = SyncSnapshot(
            listOf(favorite.copy(id = "recreated-favorite", emoji = "old")),
            listOf(recent.copy(id = "recreated-recent", date = "2026-12-07")),
            "t",
        )

        val restored = SyncSnapshot.restored(recovered, current, current, "now")
        assertEquals(listOf(favorite), restored.favorites)
        assertEquals(listOf(recent), restored.recents)
    }

    @Test fun restoredDoesNotBringBackAPlaceDeletedElsewhereUnderANewId() {
        val a = place("A").copy(title = "Cafe", subtitle = "1 A St")
        // The recovered copy holds the same place re-saved as B (another id, other spacing and case).
        val b = a.copy(id = "B", title = "cafe ", subtitle = "1  a st")
        val recentA = com.kovamaps.android.data.model.RecentSearch("rA", "Cafe", "1 A St", 40.7, -74.0, "2026-12-01")
        val recentB = recentA.copy(id = "rB", title = "CAFE", date = "2026-12-07")
        val base = SyncSnapshot(listOf(a), listOf(recentA), "t")
        val recovered = SyncSnapshot(listOf(b), listOf(recentB), "t")
        // The cloud deleted A (and its recent): current no longer has the place.
        val current = SyncSnapshot(emptyList(), emptyList(), "t")
        val out = SyncSnapshot.restored(recovered, current, base, "now")
        assertTrue("the deletion elsewhere wins", out.favorites.isEmpty())
        assertTrue(out.recents.isEmpty())
        // A place the base never had is still restored.
        val added = SyncSnapshot.restored(SyncSnapshot(listOf(b, place("New")), emptyList(), "t"), current, base, "now")
        assertEquals(listOf("New"), added.favorites.map { it.title })
    }

    @Test fun restoredLetsTheCurrentListsWinEveryConflict() {
        fun snap(vararg places: com.kovamaps.android.data.model.FavoritePlace) = SyncSnapshot(places.toList(), emptyList(), "t")
        val a = place("A"); val b = place("B"); val c = place("C"); val d = place("D")
        val base = snap(a, b, c)
        // Recovered: A edited, B deleted, C edited, E added. Current: A edited too, B unchanged, C deleted, D added.
        val recovered = snap(a.copy(emoji = "old"), c.copy(emoji = "old"), place("E"))
        val current = snap(a.copy(emoji = "new"), b, d)
        val out = SyncSnapshot.restored(recovered, current, base, "now").favorites.associateBy { it.id }
        assertEquals("new", out["A"]?.emoji)
        assertFalse("recovered deletion of an untouched item applies", "B" in out)
        assertFalse("current's deletion wins over the recovered edit", "C" in out)
        assertTrue("D" in out)
        assertTrue("E" in out)
    }

    /**
     * An earlier build's shared list, sealed in place but not yet migrated, whose favorites will
     * not open at the update. [base] is user-9's sync base on this phone.
     */
    private suspend fun TestScope.unreadableLegacyList(
        ds: androidx.datastore.core.DataStore<androidx.datastore.preferences.core.Preferences>, base: List<String>,
    ): FlakyBox {
        val legacy = legacyList("Their home")
        val baseFavorites = legacyJson.decodeFromString(
            kotlinx.serialization.builtins.ListSerializer(com.kovamaps.android.data.model.FavoritePlace.serializer()), legacyList(*base.toTypedArray()))
        ds.edit {
            it[stringPreferencesKey("favorites")] = legacy
            it[stringPreferencesKey("syncBase.user-9")] = legacyJson.encodeToString(SyncSnapshot.serializer(), SyncSnapshot(baseFavorites, emptyList(), "2026-11-01T00:00:00.000Z"))
        }
        LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox).savedOwner() // seals in place
        return FlakyBox().apply { badValues = setOf(ds.data.first()[stringPreferencesKey("favorites")]!!.removePrefix("aesgcm:v1:")) }
    }

    @Test fun anUnreadableLegacyListIsNeverTheGuestsWhenItOpensLater() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        // user-9 synced here once, with a list that is not this one: ownership is ambiguous.
        val box = unreadableLegacyList(ds, base = emptyList())
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        store.switchTo(null)
        assertTrue(store.titles().isEmpty())
        assertEquals(0, store.guestCount.value)
        assertTrue("set aside with its owner unknown, not under the guest's keys",
            quarantined(ds.data.first()).single().name.startsWith("quarantine.unowned-"))
        assertEquals("offered to whoever holds the phone", 1, store.unreadableCount.value)

        // It opens later, signed out: Try again decides as the migration would, and the
        // ambiguous list is set aside on no one's list, not restored into the guest's favorites.
        box.badValues = emptySet()
        assertEquals(1, store.retryUnreadablePlaces())
        assertTrue("not in the guest's favorites", store.titles().isEmpty())
        assertEquals(0, store.guestCount.value)
        assertEquals(emptyList<String>(), store.guestLists().first.map { it.title })
        assertEquals("set aside, offered to recover or discard", 1, store.earlierCount.value)
        assertTrue(quarantined(ds.data.first()).isEmpty())
        assertEquals(0, store.unreadableCount.value)
    }

    /**
     * The state the build before de4fe4f8 left: the unreadable shared list quarantined under the
     * guest's keys with an ordinary batch id, and the migration marked complete.
     */
    private suspend fun TestScope.legacyQuarantinedAsGuests(
        ds: androidx.datastore.core.DataStore<androidx.datastore.preferences.core.Preferences>, syncedAccount: Boolean,
    ): FlakyBox {
        val box = if (syncedAccount) unreadableLegacyList(ds, base = emptyList()) else {
            ds.edit { it[stringPreferencesKey("favorites")] = legacyList("Their home") }
            LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox).savedOwner()
            FlakyBox().apply { badValues = setOf(ds.data.first()[stringPreferencesKey("favorites")]!!.removePrefix("aesgcm:v1:")) }
        }
        ds.edit {
            val sealed = it.remove(stringPreferencesKey("favorites"))!!
            it[stringPreferencesKey("quarantine.${java.util.UUID.randomUUID()}.favorites")] = sealed
            it[androidx.datastore.preferences.core.booleanPreferencesKey("owners.v1")] = true
        }
        return box
    }

    @Test fun anUpgradeUntagsAGuestBatchAnEarlierBuildQuarantinedFromTheLegacyList() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val box = legacyQuarantinedAsGuests(ds, syncedAccount = true)
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        store.switchTo(null)
        assertTrue("re-tagged as unowned on the upgrade",
            quarantined(ds.data.first()).single().name.startsWith("quarantine.unowned-"))
        assertEquals(1, store.unreadableCount.value)

        // Signed out, it opens: never straight into the guest's favorites.
        box.badValues = emptySet()
        assertEquals(1, store.retryUnreadablePlaces())
        assertTrue(store.titles().isEmpty())
        assertEquals(0, store.guestCount.value)
        assertEquals(emptyList<String>(), store.guestLists().first.map { it.title })
        assertEquals("set aside, offered to recover or discard", 1, store.earlierCount.value)
        assertTrue(quarantined(ds.data.first()).isEmpty())

        // Once only: a guest batch made after the upgrade stays the guest's.
        ds.edit { it[stringPreferencesKey("quarantine.later.favorites")] = "aesgcm:v1:x" }
        store.switchTo(null)
        assertTrue(quarantined(ds.data.first()).any { it.name == "quarantine.later.favorites" })
    }

    @Test fun anUpgradeUntagsTheGuestBatchEvenWithNoSignOfASignIn() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        // No sync base and no sign-in marker: sign-out removes both, so this proves nothing.
        val box = legacyQuarantinedAsGuests(ds, syncedAccount = false)
        // The previous build already ran its one re-tag here and skipped the batch.
        ds.edit { it[androidx.datastore.preferences.core.booleanPreferencesKey("owners.guestBatchesUntagged.v1")] = true }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        store.switchTo(null)
        assertTrue("re-tagged as unowned all the same",
            quarantined(ds.data.first()).single().name.startsWith("quarantine.unowned-"))
        box.badValues = emptySet()
        assertEquals(1, store.retryUnreadablePlaces())
        assertTrue("not straight into the guest's favorites", store.titles().isEmpty())
        assertEquals(0, store.guestCount.value)
        assertEquals("set aside, still recoverable", 1, store.earlierCount.value)
        assertEquals(1, store.recoverEarlierPlaces())
        assertEquals("recovered when whoever holds the phone asks", listOf("Their home"), store.titles())
    }

    @Test fun anUnreadableLegacyListThatOpensGoesToTheAccountThatProvablyOwnsIt() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        // user-9's sync base is exactly this list: the migration would give it to user-9.
        val box = unreadableLegacyList(ds, base = listOf("Their home"))
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        store.switchTo(null)
        assertTrue(quarantined(ds.data.first()).single().name.startsWith("quarantine.unowned-"))
        box.badValues = emptySet()
        assertEquals(1, store.retryUnreadablePlaces())
        assertTrue(store.titles().isEmpty())
        assertEquals(0, store.guestCount.value)
        assertEquals(0, store.earlierCount.value)
        assertTrue(ds.data.first().privateJson(stringPreferencesKey("favorites@user-9")).orEmpty().contains("Their home"))
    }

    @Test fun anEarlierBuildsListWithUnprovenEditsIsSetAsideWhenSignedOut() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        ds.edit {
            it[stringPreferencesKey("favorites")] = legacyList("Their home")
            it[stringPreferencesKey("syncBase.user-9")] = legacyJson.encodeToString(SyncSnapshot.serializer(), SyncSnapshot(emptyList(), emptyList(), "2026-11-01T00:00:00.000Z"))
        }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox)
        store.switchTo(null)
        assertTrue("signed out, the account's list is not shown", store.titles().isEmpty())
        assertEquals(0, store.guestCount.value)
        assertNull(ds.data.first()[stringPreferencesKey("favorites@user-9")])
        assertEquals(1, store.earlierCount.value)
    }

    @Test fun anEarlierBuildsListIsNeverImportedWhenSomeoneHadSignedInHere() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        ds.edit { it[stringPreferencesKey("favorites")] = legacyList("Maybe someone else's") }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox)
        store.switchTo(null)
        assertTrue(store.titles().isEmpty())
        assertEquals(1, store.earlierCount.value)
        assertEquals("not offered to an account", 0, store.guestCount.value)
        store.switchTo("user-1")
        assertEquals(0, store.importGuest())
        assertTrue(store.titles().isEmpty())
    }

    @Test fun anEarlierBuildsListIsSetAsideEvenWithNoSignOfASignIn() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        ds.edit { it[stringPreferencesKey("favorites")] = legacyList("My cafe") }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox)
        store.switchTo(null)
        assertEquals("not the guest's by default", 0, store.guestCount.value)
        assertTrue(store.titles().isEmpty())
        assertEquals(1, store.earlierCount.value)
        val saved = ds.data.first()
        assertNull("moved in the same write", saved[stringPreferencesKey("favorites")])
        assertEquals(1, store.recoverEarlierPlaces())
        assertEquals(listOf("My cafe"), store.titles())
    }

    @Test fun unsyncedChangesCountWhatTheServerHasNotGot() = runTest {
        val store = store(newFile(), owner = "user-1")
        store.toggleFavorite("Work", "3 C St", here)
        store.saveSyncBase("user-1", SyncSnapshot(store.favorites.value, emptyList(), LocalStore.isoNow()))
        assertEquals(0, store.unsyncedChanges("user-1"))
        store.toggleFavorite("Gym", "5 E St", here)
        store.addRecent("Search", "6 F St", here)
        assertEquals(2, store.unsyncedChanges("user-1"))
        assertEquals("not on screen: nothing to lose here", 0, store.unsyncedChanges("user-2"))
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
        assertFalse("nothing of the account is left on disk: $saved", saved.keys.any { LocalStore.accountOf(it.name) == "user-1" })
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
        assertFalse(ds.data.first().asMap().keys.any { LocalStore.accountOf(it.name) == "user-1" })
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
            it[stringPreferencesKey("syncBase.user-1")] = """{"favorites":$legacy,"recents":[],"updatedAt":"2026-11-22T12:00:00.000Z"}"""
        }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox)
        assertTrue("before the session is heard nothing shows", store.favorites.value.isEmpty())
        store.switchTo("user-1")
        assertEquals(listOf("Home"), store.titles())
        assertEquals(0, store.guestCount.value)
        store.switchTo(null)
        assertTrue("it is the account's now, not the guest's", store.favorites.value.isEmpty())
    }

    @Test fun anUnprovenLegacyListDoesNotJoinTheAccountWhoseSessionCameBack() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        // A current session by itself is not evidence of who wrote the previous list.
        ds.edit { it[stringPreferencesKey("favorites")] = """[{"id":"A1","title":"Home","subtitle":"1 Main St","latitude":40.7,"longitude":-74.0}]""" }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox)
        store.switchTo("user-1")
        assertTrue(store.titles().isEmpty())
        assertEquals(1, store.earlierCount.value)
        assertEquals(0, store.guestCount.value)
    }

    @Test fun anOfflineLaunchDoesNotShowAnAmbiguousLegacyList() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        ds.edit { it[stringPreferencesKey("favorites")] = """[{"id":"A1","title":"Home","subtitle":"1 Main St","latitude":40.7,"longitude":-74.0}]""" }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox)
        store.switchTo(null, settle = false) // a session is kept but could not be refreshed yet
        assertTrue(store.titles().isEmpty())
        assertEquals(1, store.earlierCount.value)
        store.switchTo("user-1") // confirmed once online
        assertTrue(store.titles().isEmpty())
        assertEquals(1, store.earlierCount.value)
    }

    @Test fun anEarlierBuildsListThatWasNeverSyncedIsSetAside() = runTest {
        val file = newFile()
        val ds = PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        ds.edit { it[stringPreferencesKey("favorites")] = """[{"id":"A1","title":"Home","subtitle":"1 Main St","latitude":40.7,"longitude":-74.0}]""" }
        val store = store(file, ds) // launched signed out
        store.switchTo("user-1")
        assertTrue("a later sign-in does not take it either", store.favorites.value.isEmpty())
        assertEquals(0, store.guestCount.value)
        assertEquals(1, store.earlierCount.value)
    }

    @Test fun theEarlierPlacesPromptSaysWhichAccountGetsThemAndThatTheySync() {
        val account = com.kovamaps.android.data.sync.Account("user-1", "dana@example.com", "Dana", "email")
        val signedIn = com.kovamaps.android.ui.account.earlierPlacesPrompt(2, account)
        assertTrue(signedIn, signedIn.startsWith("2 places from an earlier version of Kova are set aside on this phone."))
        assertTrue(signedIn, signedIn.contains("Adding them puts them in the account you're signed in to now (dana@example.com) and syncs them to every device signed in to it."))
        val one = com.kovamaps.android.ui.account.earlierPlacesPrompt(1, account.copy(email = null))
        assertTrue(one, one.contains("Adding it puts it in the account you're signed in to now (Dana) and syncs it"))
        val guest = com.kovamaps.android.ui.account.earlierPlacesPrompt(3, null)
        assertTrue(guest, guest.endsWith("Adding them puts them in this phone's places only, not in any account."))
        assertFalse(guest, guest.contains("sync"))
    }
}
