package com.kovamaps.android

import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import android.os.Looper
import androidx.car.app.ScreenManager
import androidx.car.app.testing.SessionController
import androidx.car.app.testing.TestCarContext
import androidx.lifecycle.Lifecycle
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.car.CarUnavailableScreen
import com.kovamaps.android.car.HomeScreen
import com.kovamaps.android.car.KovaCarSession
import com.kovamaps.android.data.AppConfig
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.remote.FeaturePaused
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.data.reports.IncidentKind
import com.kovamaps.android.data.reports.TrafficReportsRepository
import com.kovamaps.android.data.store.LocalStore
import com.kovamaps.android.data.sync.Account
import com.kovamaps.android.data.sync.AuthSession
import com.kovamaps.android.data.sync.SupabaseBackend
import com.kovamaps.android.data.sync.SyncCoordinator
import com.kovamaps.android.data.sync.SyncSnapshot
import io.github.jan.supabase.auth.status.SessionStatus
import io.github.jan.supabase.auth.user.UserSession
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNull
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * Tower's switches where the work starts: sync, traffic reports and the car screen, including a
 * switch that changes while a request is already out.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RemoteGateTests {
    @Before fun resetBefore() = RemoteFlags.set(RemoteConfig.NORMAL)
    @After fun resetAfter() = RemoteFlags.set(RemoteConfig.NORMAL)

    private fun off(vararg keys: String) = RemoteConfig(disabledFeatures = keys.toSet())
    private val maintenance = RemoteConfig(globalMaintenance = RemoteConfig.Maintenance(enabled = true))

    /** A signed-in server that counts what reaches it and can hold a request in the air. */
    private class FakeBackend : SupabaseBackend(AppConfig("", "")) {
        @Volatile var deletes = 0
        override suspend fun deleteAccount(confirmed: AuthSession) {
            if (held != confirmed) throw StaleSession()
            deletes++
        }
        /** The account the session kept on disk names; by default the one held. */
        @Volatile var stored: String? = null
        override suspend fun storedAccountId(): String? = stored ?: held?.account?.id
        @Volatile var signOuts = 0
        /** Whether [signOut] ends the session as the SDK would (off by default: most tests end it themselves). */
        @Volatile var endOnSignOut = false
        @Volatile var onSignOut: (suspend () -> Unit)? = null
        override suspend fun signOut() { onSignOut?.invoke(); signOuts++; if (endOnSignOut) { stored = null; endSession() } }
        override val isConfigured: Boolean get() = true
        val session = MutableStateFlow<SessionStatus>(signedIn("t"))
        override val sessionStatus: Flow<SessionStatus> = session
        @Volatile var account = Account("user-1", null, null, null)
        /** The session the SDK holds, which it holds before anyone collecting its status hears of it. */
        @Volatile var held: AuthSession? = AuthSession(account, "session-0")
        private var sessions = 0
        override fun currentSession(): AuthSession? = held
        override suspend fun restoreSession(refused: Set<String>, expect: String?): Restore {
            if (held != null) return Restore.Restored
            val id = stored?.takeUnless { it in refused } ?: return Restore.None
            return Restore.Offline(Account(id, null, null, null))
        }

        /** Another person signs in on the same phone. */
        fun signIn(id: String) {
            replaceSessionUnheard(id)
            announceSession()
        }

        /** A new session is in place in the SDK; its status has not been delivered yet. */
        fun replaceSessionUnheard(id: String) {
            account = Account(id, null, null, null)
            held = AuthSession(account, "session-${++sessions}")
        }

        /** The status for the session now held arrives. */
        fun announceSession() { session.value = signedIn("token-${held?.key}") }

        @Volatile var pulls = 0
        @Volatile var pushes = 0
        val pulledFor = java.util.concurrent.CopyOnWriteArrayList<String>()
        val pushedFor = java.util.concurrent.CopyOnWriteArrayList<String>()
        var pullStarted = CompletableDeferred<Unit>()
        @Volatile var pullGate: CompletableDeferred<Unit>? = null
        override suspend fun pull(accountId: String): SyncSnapshot {
            pulls++
            pulledFor += accountId
            pullStarted.complete(Unit)
            pullGate?.await()
            pullError?.let { throw it }
            return pullResult
        }
        /** What the server holds, and a failure to answer with instead. */
        @Volatile var pullResult = SyncSnapshot.empty
        @Volatile var pullError: Exception? = null

        /** Signs out: the session ends and nobody is named any more. */
        fun endSession() { held = null; session.value = SessionStatus.NotAuthenticated(isSignOut = true) }
        var pushStarted = CompletableDeferred<Unit>()
        @Volatile var pushGate: CompletableDeferred<Unit>? = null
        /** Refusals the next pushes get, in order (the server's 40001 / 23514), and what happens as each is given. */
        val pushRefusals = java.util.concurrent.ConcurrentLinkedQueue<Exception>()
        @Volatile var onRefusal: (() -> Unit)? = null
        val pushedSnapshots = java.util.concurrent.CopyOnWriteArrayList<SyncSnapshot>()
        val expectedVersions = java.util.concurrent.CopyOnWriteArrayList<Long?>()
        override suspend fun push(snapshot: SyncSnapshot, accountId: String, pulled: SyncSnapshot) {
            expectedVersions += pulled.version
            pushStarted.complete(Unit)
            pushGate?.await()
            pushRefusals.poll()?.let { onRefusal?.invoke(); throw it }
            pushedSnapshots += snapshot
            pushes++
            pushedFor += accountId
            if (keepPushes) pullResult = snapshot
        }
        /** Whether the server keeps what is pushed, so the next pull returns it. */
        @Volatile var keepPushes = false

        companion object {
            fun signedIn(token: String) =
                SessionStatus.Authenticated(UserSession(accessToken = token, refreshToken = "r", expiresIn = 3600, tokenType = "bearer", user = null))
        }

        val calls = mutableListOf<String>()
        var fetchGate: CompletableDeferred<Unit>? = null
        var fetchStarted = CompletableDeferred<Unit>()
        override suspend fun trafficReports(minLat: Double, maxLat: Double, minLng: Double, maxLng: Double, sinceIso: String): List<TrafficReportRow> {
            calls += "fetch"
            fetchStarted.complete(Unit)
            fetchGate?.await()
            return listOf(TrafficReportRow("r-1", "Hazard", 40.7, -74.0, "2026-11-22T12:00:00Z"), TrafficReportRow("r-2", "Accident", 40.7, -74.0, "2026-11-22T12:00:00Z"))
        }
        var postGate: CompletableDeferred<Unit>? = null
        var postStarted = CompletableDeferred<Unit>()
        override suspend fun postTrafficReport(kind: String, latitude: Double, longitude: Double, createdAtIso: String): String? {
            calls += "post"
            postStarted.complete(Unit)
            postGate?.await()
            return "r-1"
        }
        override suspend fun deleteTrafficReport(id: String) { calls += "delete" }
        override suspend fun flagTrafficReport(id: String) { calls += "flag" }
    }

    // MARK: - Sync

    /** A coordinator whose account is signed in and whose local data differs from the (empty) server, so a full pass pushes. */
    private suspend fun TestScope.coordinator(backend: FakeBackend): SyncCoordinator {
        // Its own store, on this test's own scheduler: the app's store lives on real IO threads
        // and is shared with every other test in the process (the car tests leave it running),
        // which made this setup stall, and time out, on a busy machine.
        val file = java.io.File.createTempFile("kova-sync-test", ".preferences_pb").also { it.delete(); it.deleteOnExit() }
        val dataStore = HookedStore(androidx.datastore.preferences.core.PreferenceDataStoreFactory.create(scope = backgroundScope) { file })
        disk = dataStore
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, dataStore, placesBox = testPlacesBox)
        // Each account the tests sign in as has a place of its own on this phone that no
        // earlier test (the store's file outlives a test) has ever synced, so every account's
        // first pass pushes. The lists on screen are user-1's, as after a launch signed in.
        for (id in listOf("user-2", "user-3", "user-1")) {
            store.switchTo(id, removeOtherAccounts = false)
            store.toggleFavorite("Home $id ${java.util.UUID.randomUUID()}", "1 Main St", LatLng(40.7, -74.0))
        }
        this@RemoteGateTests.store = store
        return SyncCoordinator(store, backend, backgroundScope)
    }

    /** [place] is in no list on screen and in nothing saved on this phone, for any account. */
    private suspend fun assertNeverReached(message: String, place: com.kovamaps.android.data.model.FavoritePlace) {
        assertFalse(message, store.favorites.value.any { it.id == place.id })
        val saved = disk.data.first().privateJsonValues()
        assertFalse("$message (on disk)", saved.contains("\"${place.id}\""))
    }

    /** The store behind the last [coordinator]. */
    private lateinit var store: LocalStore
    private lateinit var disk: HookedStore

    /** The store's file, with a moment to act in just before a read of it (the sync base is one). */
    private class HookedStore(
        private val inner: androidx.datastore.core.DataStore<androidx.datastore.preferences.core.Preferences>,
    ) : androidx.datastore.core.DataStore<androidx.datastore.preferences.core.Preferences> {
        @Volatile var beforeRead: (suspend () -> Unit)? = null
        override val data: Flow<androidx.datastore.preferences.core.Preferences>
            get() = kotlinx.coroutines.flow.flow {
                beforeRead?.also { beforeRead = null }?.invoke()
                emit(inner.data.first())
            }
        override suspend fun updateData(
            transform: suspend (androidx.datastore.preferences.core.Preferences) -> androidx.datastore.preferences.core.Preferences,
        ) = inner.updateData(transform)
    }

    /** Runs the pass that sign-in starts, flipping [during] while the pull is in the air, and waits for it to end. */
    private suspend fun TestScope.passWith(backend: FakeBackend, during: () -> Unit) {
        val sync = coordinator(backend)
        backend.pullGate = CompletableDeferred()
        sync.start()
        backend.pullStarted.await()
        assertEquals(SyncCoordinator.Status.Syncing, sync.status.value)
        during()
        backend.pullGate!!.complete(Unit)
        sync.status.first { it !is SyncCoordinator.Status.Syncing }
    }

    private fun fav(title: String) = com.kovamaps.android.data.model.FavoritePlace(
        id = "id-$title", title = title, subtitle = "1 St", latitude = 40.7, longitude = -74.0)

    @Test fun aConflictIsPulledMergedAndPushedAgain() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        val pullsBefore = backend.pulls
        // Another device writes between this pass's pull and its push: the server says 40001.
        backend.pushRefusals += SupabaseBackend.SyncConflict()
        backend.onRefusal = { backend.pullResult = SyncSnapshot(listOf(fav("From iPhone")), emptyList(), "2026-12-06T12:00:00.000Z") }
        val pushesBefore = backend.pushes
        store.toggleFavorite("From Android", "2 St", LatLng(40.7, -74.0))
        sync.requestSync()
        eventually("the retried push") { backend.pushes > pushesBefore }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        val sent = backend.pushedSnapshots.last()
        assertEquals(setOf("From iPhone", "From Android"), sent.favorites.map { it.title }.toSet())
        assertTrue("pulled again after the conflict", backend.pulls >= pullsBefore + 2)
        assertTrue(store.favorites.value.any { it.title == "From iPhone" })
        assertTrue("stamped after the server's copy", sent.updatedAt > "2026-12-06T12:00:00.000Z")
    }

    @Test fun aPlaceDeletedOnTheServerDuringAConflictStaysDeleted() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        // Another device added R; this phone has an edit of its own waiting.
        backend.pullResult = SyncSnapshot(listOf(fav("R")), emptyList(), "2026-12-06T12:00:00.000Z", version = 1)
        // The push loses to that device, which has meanwhile deleted R again.
        backend.pushRefusals += SupabaseBackend.SyncConflict()
        backend.onRefusal = { backend.pullResult = SyncSnapshot(emptyList(), emptyList(), "2026-12-06T12:01:00.000Z", version = 2) }
        val pushesBefore = backend.pushes
        store.toggleFavorite("L", "5 St", LatLng(40.7, -74.0))
        sync.requestSync()
        eventually("the retried push") { backend.pushes > pushesBefore }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals("R stays deleted; L is kept", setOf("L"), backend.pushedSnapshots.last().favorites.map { it.title }.toSet())
        assertTrue(store.favorites.value.none { it.title == "R" })
        assertEquals("the first push was made over the pulled copy", 1L, backend.expectedVersions[backend.expectedVersions.size - 2])
        assertEquals("the retry over the copy pulled again", 2L, backend.expectedVersions.last())
    }

    @Test fun aDeletionOnTheServerSurvivesConflictsThatOutlastThePass() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        backend.pullResult = SyncSnapshot(listOf(fav("R")), emptyList(), "2026-12-06T12:00:00.000Z", version = 1)
        repeat(SyncCoordinator.CONFLICT_ATTEMPTS) { backend.pushRefusals += SupabaseBackend.SyncConflict() }
        backend.onRefusal = { backend.pullResult = SyncSnapshot(emptyList(), emptyList(), "2026-12-06T12:01:00.000Z", version = 2) }
        store.toggleFavorite("L", "5 St", LatLng(40.7, -74.0))
        sync.requestSync()
        sync.status.first { it is SyncCoordinator.Status.Error }
        // A later pass (the next launch reads the same base from disk) still knows R came from the server.
        val again = SyncCoordinator(LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, disk, placesBox = testPlacesBox), backend, backgroundScope)
        val pushesBefore = backend.pushes
        again.start()
        eventually("the next launch's push") { backend.pushes > pushesBefore }
        assertEquals(setOf("L"), backend.pushedSnapshots.last().favorites.map { it.title }.toSet())
    }

    @Test fun aFastClockIsRetriedUsingTheServersTime() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        backend.pullResult = SyncSnapshot(emptyList(), emptyList(), "2026-12-06T12:00:00.000Z")
        backend.pushRefusals += SupabaseBackend.ClockAhead("2026-12-06T12:02:00.000Z")
        val pushesBefore = backend.pushes
        store.toggleFavorite("Clock", "3 St", LatLng(40.7, -74.0))
        sync.requestSync()
        eventually("the clamped push") { backend.pushes > pushesBefore }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals("2026-12-06T12:02:00.000Z", backend.pushedSnapshots.last().updatedAt)
    }

    @Test fun aClockStillAheadAfterTheRetrySaysToCheckIt() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        backend.pushRefusals += SupabaseBackend.ClockAhead("2026-12-06T12:02:00.000Z")
        backend.pushRefusals += SupabaseBackend.ClockAhead("2026-12-06T12:02:00.000Z")
        store.toggleFavorite("Clock", "3 St", LatLng(40.7, -74.0))
        sync.requestSync()
        val shown = (sync.status.first { it is SyncCoordinator.Status.Error } as SyncCoordinator.Status.Error).message
        assertTrue(shown, shown.contains("clock"))
        assertTrue("kept on the phone", store.favorites.value.any { it.title == "Clock" })
    }

    @Test fun conflictsThatKeepComingStopAfterThreeTries() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        repeat(SyncCoordinator.CONFLICT_ATTEMPTS) { backend.pushRefusals += SupabaseBackend.SyncConflict() }
        store.toggleFavorite("Busy", "4 St", LatLng(40.7, -74.0))
        sync.requestSync()
        val shown = (sync.status.first { it is SyncCoordinator.Status.Error } as SyncCoordinator.Status.Error).message
        assertTrue(shown, shown.contains("another device"))
        assertTrue(backend.pushRefusals.isEmpty())
    }

    @Test fun theServersRefusalsAreRecognised() {
        fun rest(message: String) = io.github.jan.supabase.exceptions.RestException(message, "", 400, message)
        assertTrue(com.kovamaps.android.data.sync.syncRefusal(rest("stale snapshot: the stored copy is newer")) is SupabaseBackend.SyncConflict)
        assertTrue(com.kovamaps.android.data.sync.syncRefusal(rest("sync_snapshots.updated_at is in the future (check the device clock)")) is SupabaseBackend.SnapshotRejected)
        assertTrue(com.kovamaps.android.data.sync.syncRefusal(rest("code 40001")) is SupabaseBackend.SyncConflict)
        assertNull(com.kovamaps.android.data.sync.syncRefusal(rest("permission denied")))
        assertEquals("2026-12-06T12:00:00.001Z", SyncSnapshot.stamp("2026-12-06T11:00:00.000Z", "2026-12-06T12:00:00+00:00"))
        assertEquals("2026-12-06T13:00:00.000Z", SyncSnapshot.stamp("2026-12-06T13:00:00.000Z", "2026-12-06T12:00:00.000Z"))
        assertEquals("1970-01-01T00:00:00.001Z", SyncSnapshot.justAfter("not a time"))
    }

    @Test fun signingOutRemovesThePlaceIndexAndTheSavedTrip() = runTest {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val dir = java.io.File(context.cacheDir, "places-signout").apply { mkdirs(); java.io.File(this, "match-abc.txt").writeText("ChIJ1") }
        val trip = context.getSharedPreferences(com.kovamaps.android.data.navigation.SavedTrip.PREFS, android.content.Context.MODE_PRIVATE)
        trip.edit().putString("name", "Clinic").putLong("at", System.currentTimeMillis()).putString("owner", "account:user-1").commit()
        val offline = object : com.kovamaps.android.data.net.HttpFetcher {
            override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long) = error("GET")
            override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long) = error("POST")
        }
        val places = com.kovamaps.android.data.places.PlacesService(com.kovamaps.android.data.net.Http(context),
            com.kovamaps.android.data.net.GoogleProxy(offline, "p.supabase.co", "anon"), dir)
        val backend = FakeBackend()
        val sync = coordinator(backend)
        val forgotten = java.util.concurrent.CopyOnWriteArrayList<String>()
        // A hook that fails does not keep the others from running.
        sync.onAccountRemoved { throw IllegalStateException("broken hook") }
        com.kovamaps.android.data.AccountTraces.install(sync, context, places) { forgotten += it }
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals(SyncCoordinator.SignOutResult.Done, sync.signOut())
        assertTrue("the place index is gone", dir.listFiles().isNullOrEmpty())
        assertEquals("the saved trip is gone", 0L, trip.getLong("at", 0L))
        assertEquals(listOf("user-1"), forgotten.toList())
    }

    @Test fun aServerRefusalNeverPutsTheAccessTokenInTheStatus() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        // supabase-kt puts the request's URL and headers in its message.
        val leak = "URL: https://p.supabase.co/rest/v1/x\nHeaders: [Authorization=[Bearer eyJhbGciOi.eyJzdWIi.c2ln], apikey=[sb_publishable_k]]"
        backend.pullError = io.github.jan.supabase.exceptions.RestException("invalid_jwt", leak, 500, leak)
        sync.requestSync()
        val shown = (sync.status.first { it is SyncCoordinator.Status.Error } as SyncCoordinator.Status.Error).message
        assertFalse(shown, shown.contains("Bearer") || shown.contains("eyJ") || shown.contains("sb_publishable"))
        assertEquals("Kova's server is having trouble. Try again shortly.", shown)
    }

    @Test fun aFullPassPullsAndPushes() = runTest {
        val backend = FakeBackend()
        passWith(backend) { }
        assertEquals(1, backend.pulls)
        assertEquals(1, backend.pushes)
    }

    /** Waits in real time, with a limit, for work that runs on its own. */
    private suspend fun eventually(what: String, condition: () -> Boolean) {
        kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
            try {
                kotlinx.coroutines.withTimeout(10_000) { while (!condition()) kotlinx.coroutines.delay(10) }
            } catch (e: kotlinx.coroutines.TimeoutCancellationException) {
                fail("Timed out waiting for: $what")
            }
        }
    }

    @Test fun aPassQueuedForANewAccountRunsWhenTheOldAccountsPassStops() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        // The pass sign-in starts runs to its end.
        eventually("the first account's pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals(listOf("user-1"), backend.pushedFor.toList())

        // A second pass for the same account, as a return to the app starts one, held at its pull.
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        backend.pullStarted = CompletableDeferred()
        backgroundScope.launch { sync.sync() }
        backend.pullStarted.await()
        assertEquals(listOf("user-1", "user-1"), backend.pulledFor.toList())

        // Someone else signs in while that pull is in the air. Their sync finds a pass running
        // and is queued.
        backend.signIn("user-2")
        sync.account.first { it?.id == "user-2" }
        runCurrent()
        assertEquals("nothing new starts while the pass holds the lock", 2, backend.pulls)

        // The old pass comes back, sees it is no longer its account, and stops without pushing.
        // The queued request must not go with it: the new account gets its own pass.
        backend.pullGate = null
        gate.complete(Unit)
        eventually("the new account's pass") { backend.pushedFor.contains("user-2") }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals(listOf("user-1", "user-1", "user-2"), backend.pulledFor.toList())
        assertEquals("nothing of the first account's stopped pass was pushed", listOf("user-1", "user-2"), backend.pushedFor.toList())
    }

    private val theirPlace = com.kovamaps.android.data.model.FavoritePlace("theirs", "Their home", "9 Elm St", 41.0, -73.0)

    @Test fun aSignOutIsHeardWhileTheSignInPassIsStillWaitingOnItsPull() = runTest {
        val backend = FakeBackend().apply { pullResult = SyncSnapshot(listOf(theirPlace), emptyList(), "2026-11-22T12:00:00.000Z") }
        val sync = coordinator(backend)
        val mine = store.favorites.value
        // The pass that sign-in itself starts (the session collector's own), held at its pull.
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        sync.start()
        backend.pullStarted.await()
        assertEquals("user-1", sync.account.value?.id)

        // The pull is still out. The collector is not waiting for it: it hears the sign-out now.
        backend.endSession()
        eventually("the sign-out to be heard while the pull hangs") { sync.account.value == null }
        assertEquals(1, backend.pulls)

        // The pull comes back with the first account's places. Nobody is signed in: nothing of
        // it reaches this phone's lists and nothing is pushed.
        backend.pullGate = null
        gate.complete(Unit)
        sync.status.first { it is SyncCoordinator.Status.Idle }
        runCurrent()
        assertNeverReached("nothing of the pull reached this phone", theirPlace)
        assertEquals("the guest's lists are on screen", null, store.owner.value)
        assertTrue("the account's places are off the screen", store.favorites.value.none { it in mine })
        // The session ended without the person signing out here (it was revoked, or expired):
        // its places are hidden, not deleted, so edits not yet pushed survive until it is back.
        assertTrue("kept on the phone for the same account", mine.all { m -> disk.data.first().privateJson(stringPreferencesKey("favorites@user-1")).orEmpty().contains(m.id) })
        assertEquals(0, backend.pushes)
    }

    @Test fun anotherAccountSigningInDuringThePullGetsItsOwnPassAndNoneOfTheFirstOnesData() = runTest {
        val first = SyncSnapshot(listOf(theirPlace), emptyList(), "2026-11-22T12:00:00.000Z")
        val backend = FakeBackend().apply { pullResult = first }
        val sync = coordinator(backend)
        val mine = store.favorites.value
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        sync.start()
        backend.pullStarted.await()

        // Someone else signs in while the collector-started pass is at its pull; then signs
        // out and in again as a third person. Every one of those is heard as it happens.
        backend.signIn("user-2")
        eventually("the second sign-in to be heard") { sync.account.value?.id == "user-2" }
        backend.signIn("user-3")
        eventually("the third sign-in to be heard") { sync.account.value?.id == "user-3" }
        assertEquals("nothing new starts while the pass holds the lock", 1, backend.pulls)

        // The first account's pull lands. It is dropped whole; the pass queued behind it is user-3's.
        backend.pullResult = SyncSnapshot.empty
        backend.pullGate = null
        gate.complete(Unit)
        eventually("the newest account's pass") { backend.pulledFor.contains("user-3") }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        runCurrent()
        assertEquals(listOf("user-1", "user-3"), backend.pulledFor.toList())
        // Each sign-in removed every other account's lists from the phone, user-3's earlier ones
        // too (user-2 signed in over them): user-3's pass has nothing of its own to push.
        assertEquals(emptyList<String>(), backend.pushedFor.toList())
        val saved = disk.data.first().asMap().keys.map { it.name }
        assertTrue("no other account's lists are left: $saved", saved.none { it.endsWith("@user-1") || it.endsWith("@user-2") })
        assertNeverReached("the first account's pulled places never reached the lists", theirPlace)
        assertEquals("user-3", store.owner.value)
        assertTrue("user-1's places left the phone when user-1 did", store.favorites.value.none { it in mine })
    }

    @Test fun theSameAccountSigningOutAndBackInDuringThePullIsANewSignIn() = runTest {
        val backend = FakeBackend().apply { pullResult = SyncSnapshot(listOf(theirPlace), emptyList(), "2026-11-22T12:00:00.000Z") }
        val sync = coordinator(backend)
        val mine = store.favorites.value
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        sync.start()
        backend.pullStarted.await()

        // Out and in again as the same person while the pull hangs. The id is the same; the
        // sign-in is not, and the pass in the air belongs to the one that ended.
        backend.endSession()
        eventually("the sign-out to be heard") { sync.account.value == null }
        backend.signIn("user-1")
        eventually("the sign-in to be heard") { sync.account.value?.id == "user-1" }
        assertEquals(1, backend.pulls)

        // The old pull lands and is dropped whole; the new sign-in gets its own pass. The session
        // ended by itself (not a sign-out here), so the account's places were only hidden: they
        // come back with it, and this pass pushes them.
        backend.pullResult = SyncSnapshot.empty
        backend.pullGate = null
        gate.complete(Unit)
        eventually("the new sign-in's pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        runCurrent()
        assertEquals(listOf("user-1", "user-1"), backend.pulledFor.toList())
        assertEquals(1, backend.pushes)
        assertNeverReached("what the ended sign-in pulled never reached the lists", theirPlace)
        assertTrue("the hidden places came back with the same account", store.favorites.value.containsAll(mine))
    }

    @Test fun aSessionReplacedBeforeItsStatusIsHeardStopsThePassAtItsWrites() = runTest {
        for (next in listOf("user-2", "user-1")) {
            val backend = FakeBackend().apply { pullResult = SyncSnapshot(listOf(theirPlace), emptyList(), "2026-11-22T12:00:00.000Z") }
            val sync = coordinator(backend)
            val mine = store.favorites.value
            val gate = CompletableDeferred<Unit>()
            backend.pullGate = gate
            sync.start()
            backend.pullStarted.await()

            // The SDK already holds another session (someone else's, or the same person signed
            // in afresh); the status that says so has not reached the coordinator.
            backend.replaceSessionUnheard(next)
            assertEquals("user-1", sync.account.value?.id)
            backend.pullGate = null
            gate.complete(Unit)
            assertEquals(SyncCoordinator.Status.Idle, sync.status.first { it !is SyncCoordinator.Status.Syncing })
            runCurrent()
            assertEquals("nothing pushed with the new session's token", 0, backend.pushes)
            assertEquals("what the old session pulled never reached the lists", mine, store.favorites.value)
            assertEquals("no base saved for the old session", SyncSnapshot.empty, store.syncBase("user-1"))

            // The status arrives late. The new session gets its own pass, whole.
            backend.pullResult = SyncSnapshot.empty
            backend.announceSession()
            eventually("the new session's pass") { backend.pushes >= 1 }
            sync.status.first { it is SyncCoordinator.Status.Idle }
            assertEquals(listOf("user-1", next), backend.pulledFor.toList())
            assertEquals(listOf(next), backend.pushedFor.toList())
        }
    }

    @Test fun aRefreshedTokenIsTheSameSignIn() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        sync.start()
        backend.pullStarted.await()
        // The token is refreshed while the pull is out: a new status, the same session.
        backend.session.value = FakeBackend.signedIn("refreshed")
        runCurrent()
        backend.pullGate = null
        gate.complete(Unit)
        eventually("the pass to finish under the refreshed token") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals(1, backend.pulls)
    }

    @Test fun aPullThatFailsAfterItsSessionWasReplacedShowsNoError() = runTest {
        // Heard: someone else has signed in by the time the first one's pull fails.
        // Unheard: the SDK holds the new session and its status is still on the way.
        for (heard in listOf(true, false)) {
            val backend = FakeBackend()
            val sync = coordinator(backend)
            val gate = CompletableDeferred<Unit>()
            backend.pullGate = gate
            sync.start()
            backend.pullStarted.await()
            val statuses = java.util.concurrent.CopyOnWriteArrayList<SyncCoordinator.Status>()
            val watch = backgroundScope.launch(kotlinx.coroutines.Dispatchers.Unconfined) { sync.status.collect { statuses += it } }

            backend.replaceSessionUnheard("user-2")
            if (heard) {
                backend.announceSession()
                eventually("the second sign-in to be heard") { sync.account.value?.id == "user-2" }
            }
            // The old session's pull fails (its token is gone). That is nobody's error now.
            backend.pullGate = null
            gate.completeExceptionally(java.io.IOException("401 for the session that left"))
            if (!heard) {
                assertEquals(SyncCoordinator.Status.Idle, sync.status.first { it !is SyncCoordinator.Status.Syncing })
                backend.announceSession()
            }
            eventually("the new session's pass") { backend.pushedFor.contains("user-2") }
            sync.status.first { it is SyncCoordinator.Status.Idle }
            runCurrent()
            watch.cancel()
            assertTrue("no error from the session that left: $statuses", statuses.none { it is SyncCoordinator.Status.Error })
            // Nor a retry on its behalf.
            testScheduler.advanceTimeBy(2 * SyncCoordinator.RETRY_BACKOFF_MILLIS)
            runCurrent()
            assertEquals(listOf("user-1", "user-2"), backend.pulledFor.toList())
        }
    }

    @Test fun signOutFinishesThoughTheSheetThatAskedForItCloses() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        val gate = CompletableDeferred<Unit>()
        backend.pushGate = gate
        sync.start()
        backend.pushStarted.await()

        // Sign out is pressed while the pass holds the account lock for its push, and the sheet
        // (whose scope the press runs in) is closed before the lock comes free.
        val sheet = launch { sync.signOut() }
        runCurrent()
        assertEquals("still waiting for the push", "user-1", sync.account.value?.id)
        sheet.cancel()
        runCurrent()
        gate.complete(Unit)
        sheet.join()
        assertEquals("the sign-out was not dropped with the sheet", null, sync.account.value)
        assertEquals("the base saved by the pass is cleared", SyncSnapshot.empty, store.syncBase("user-1"))
        assertEquals(SyncCoordinator.Status.Idle, sync.status.value)
    }

    @Test fun signingOutTakesTheAccountsPlacesOffThePhoneAndLeavesTheGuests() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        store.switchTo(null)
        store.toggleFavorite("Guest cafe", "1 A St", LatLng(40.7, -74.0))
        store.switchTo("user-1")
        val mine = store.favorites.value
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        sync.signOut()
        assertEquals(null, store.owner.value)
        assertEquals(listOf("Guest cafe"), store.favorites.value.map { it.title })
        val saved = disk.data.first().privateJsonValues()
        assertTrue("the account's places are gone from disk", mine.none { saved.contains(it.id) })
        assertEquals(SyncSnapshot.empty, store.syncBase("user-1"))
    }

    @Test fun deletingTheAccountTakesItsPlacesOffThePhone() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        val mine = store.favorites.value
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        sync.deleteAccount(sync.confirmationTarget()!!)
        assertEquals(1, backend.deletes)
        assertEquals(null, store.owner.value)
        val saved = disk.data.first().privateJsonValues()
        assertTrue(mine.none { saved.contains(it.id) })
    }

    @Test fun signingOutWithChangesTheServerHasNotGotAsksFirst() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        // Offline from here: the last push before signing out fails.
        backend.pullError = java.io.IOException("offline")
        store.toggleFavorite("Unsynced", "7 G St", LatLng(40.7, -74.0))
        val asked = sync.signOut()
        assertEquals(1, (asked as SyncCoordinator.SignOutResult.Unsynced).count)
        assertEquals("still signed in", "user-1", sync.account.value?.id)
        assertTrue(store.favorites.value.any { it.title == "Unsynced" })
        // The person has been told and still wants out.
        assertEquals(SyncCoordinator.SignOutResult.Done, sync.signOut(asked.target, confirmed = asked))
        assertEquals(null, sync.account.value)
        assertEquals(null, store.owner.value)
        assertFalse(disk.data.first().privateJsonValues().contains("Unsynced"))
    }

    @Test fun signingOutWithUnreadableDataSetAsideAsksFirst() = runTest {
        val backend = FakeBackend().apply {
            pullResult = SyncSnapshot(listOf(theirPlace), emptyList(), "2026-11-22T12:00:00Z", version = 4)
        }
        val sync = coordinator(backend)
        store.guestLists()
        disk.edit { it[stringPreferencesKey("syncBase.user-1")] = "aesgcm:v1:invalid" }
        sync.start()
        eventually("server copy recovered") { store.favorites.value == listOf(theirPlace) }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        suspend fun setAside() = disk.data.first().asMap().keys.count { it.name.startsWith("quarantine.") }
        assertTrue(setAside() > 0)
        // Everything readable is synced, but the set-aside copy may hold edits that never were.
        val asked = sync.signOut() as SyncCoordinator.SignOutResult.Unsynced
        assertEquals(0, asked.count)
        assertEquals(1, asked.unreadable)
        assertEquals("user-1", store.owner.value)
        assertTrue("nothing deleted without asking", setAside() > 0)
        assertEquals(SyncCoordinator.SignOutResult.Done, sync.signOut(asked.target, confirmed = asked))
        assertEquals(0, setAside())
    }

    @Test fun anEditAfterTheSignOutQuestionIsAskedAboutAgain() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        backend.pullError = java.io.IOException("offline")
        store.toggleFavorite("Unsynced", "7 G St", LatLng(40.7, -74.0))
        val asked = sync.signOut() as SyncCoordinator.SignOutResult.Unsynced
        // Asked, not signed out: the lists take edits again while the dialog is up.
        store.toggleFavorite("Added while asked", "8 H St", LatLng(40.7, -74.0))
        assertTrue(store.favorites.value.any { it.title == "Added while asked" })
        val again = sync.signOut(asked.target, confirmed = asked)
        assertEquals("the confirmation was for fewer changes", 2, (again as SyncCoordinator.SignOutResult.Unsynced).count)
        assertEquals("user-1", sync.account.value?.id)
        assertTrue(store.favorites.value.any { it.title == "Added while asked" })
        assertEquals(SyncCoordinator.SignOutResult.Done, sync.signOut(again.target, confirmed = again))
        assertEquals(null, store.owner.value)
    }

    @Test fun noEditLandsBetweenTheUnsyncedCheckAndTheDelete() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        var lateResult: LocalStore.FavoriteToggle? = null
        backend.onSignOut = {
            // Mid sign-out (the network call): the lists are read-only.
            lateResult = store.toggleFavorite("Late edit", "9 J St", LatLng(40.7, -74.0))
            assertFalse(store.favorites.value.any { it.title == "Late edit" })
        }
        assertEquals(SyncCoordinator.SignOutResult.Done, sync.signOut())
        assertEquals(LocalStore.FavoriteToggle.REJECTED, lateResult)
        assertFalse(disk.data.first().privateJsonValues().contains("Late edit"))
        // The guest's lists, now on screen, are editable as usual.
        assertEquals(LocalStore.FavoriteToggle.ADDED, store.toggleFavorite("Guest edit", "", LatLng(40.7, -74.0)))
    }

    @Test fun discardConfirmationFromAnEarlierSignInCannotSignOutTheNewSession() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        backend.pullError = java.io.IOException("offline")
        store.toggleFavorite("Unsynced", "7 G St", LatLng(40.7, -74.0))
        val confirmation = sync.signOut() as SyncCoordinator.SignOutResult.Unsynced
        backend.signIn("user-1")
        eventually("the second sign-in") { sync.signOutTarget() != confirmation.target }
        assertEquals(SyncCoordinator.SignOutResult.Stale, sync.signOut(confirmation.target, confirmed = confirmation))
        assertEquals(0, backend.signOuts)
        assertEquals("user-1", sync.account.value?.id)
    }

    @Test fun aDeletionConfirmedForOneSessionNeverDeletesAnother() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        val confirmed = sync.confirmationTarget()!!
        // While the dialog is open, a sign-in callback puts someone else's session in place.
        backend.signIn("user-2")
        eventually("the new sign-in to be heard") { sync.account.value?.id == "user-2" }
        val thrown = runCatching { sync.deleteAccount(confirmed) }.exceptionOrNull()
        assertTrue("refused: $thrown", thrown is SyncCoordinator.StaleConfirmation)
        assertEquals("nothing was deleted", 0, backend.deletes)
        assertEquals("user-2", sync.account.value?.id)
    }

    @Test fun aLaunchWhoseSessionDidNotComeBackShowsNothingOfTheAccount() = runTest {
        val backend = FakeBackend()
        coordinator(backend) // user-1's lists were on screen when the app last closed
        val mine = store.favorites.value
        store.guestLists() // on disk
        backend.held = null
        backend.session.value = SessionStatus.NotAuthenticated(isSignOut = false)
        // The next launch: a new store over the same file, the session already known to be gone.
        val again = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, disk, placesBox = testPlacesBox)
        assertTrue("nothing is shown before the session is heard", again.favorites.value.isEmpty())
        val sync = SyncCoordinator(again, backend, backgroundScope)
        sync.start()
        again.loaded.first { it }
        assertEquals(null, again.owner.value)
        assertTrue("user-1's places are not on screen", again.favorites.value.none { it in mine })
    }

    @Test fun anOfflineLaunchShowsTheListsOfTheSessionItKeeps() = runTest {
        val backend = FakeBackend()
        coordinator(backend)
        val mine = store.favorites.value
        store.guestLists()
        backend.held = null
        backend.stored = "user-1" // kept on disk, not refreshed
        backend.session.value = SessionStatus.RefreshFailure(io.github.jan.supabase.auth.status.RefreshFailureCause.NetworkError(java.io.IOException("offline")))
        val again = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, disk, placesBox = testPlacesBox)
        SyncCoordinator(again, backend, backgroundScope).start()
        again.loaded.first { it }
        assertEquals("user-1", again.owner.value)
        assertEquals(mine, again.favorites.value)
    }

    @Test fun theSamePersonSigningInAfreshIsANewSignInForTripsButComingBackOnlineIsNot() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in to be heard") { sync.account.value?.id == "user-1" && store.loaded.value }
        val first = sync.accountEpoch.value
        backend.signIn("user-1") // signed out and in again: a new session, same account
        eventually("the fresh sign-in") { sync.accountEpoch.value != first }
        assertEquals("user-1", store.owner.value)
        // Next launch, offline: the kept session shows its lists; then it comes back online.
        store.guestLists()
        backend.held = null
        backend.stored = "user-1"
        backend.session.value = SessionStatus.RefreshFailure(io.github.jan.supabase.auth.status.RefreshFailureCause.NetworkError(java.io.IOException("offline")))
        val again = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, disk, placesBox = testPlacesBox)
        val relaunched = SyncCoordinator(again, backend, backgroundScope)
        relaunched.start()
        eventually("the kept account shown") { again.owner.value == "user-1" && relaunched.account.value?.id == "user-1" }
        val kept = relaunched.accountEpoch.value
        backend.held = AuthSession(Account("user-1", null, null, null), "session-kept")
        backend.announceSession()
        eventually("confirmed online") { !relaunched.accountUnconfirmed && relaunched.account.value?.id == "user-1" }
        assertEquals("the same sign-in, confirmed: a drive under way goes on", kept, relaunched.accountEpoch.value)
    }

    @Test fun everySessionChangeIsAnnouncedAndARemovedAccountIsNamed() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        var changes = 0
        val removed = java.util.concurrent.CopyOnWriteArrayList<String>()
        sync.onSessionChange { changes++ }
        sync.onAccountRemoved { removed += it.id }
        sync.start()
        eventually("the sign-in to be heard") { sync.account.value?.id == "user-1" }
        backend.signIn("user-2")
        eventually("the second sign-in") { sync.account.value?.id == "user-2" }
        sync.signOut().let { if (it is SyncCoordinator.SignOutResult.Unsynced) sync.signOut(it.target, confirmed = it) }
        assertEquals("in, someone else, out", 3, changes)
        assertEquals(listOf("user-2"), removed.toList())
    }

    @Test fun guestPlacesAreAddedOnlyToTheSignedInAccountAndOnlyWhenAsked() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        store.switchTo(null)
        store.toggleFavorite("Guest cafe", "1 A St", LatLng(40.7, -74.0))
        store.switchTo("user-1")
        assertEquals("signed out: nothing to add to", 0, sync.importGuestPlaces(sync.placesTarget(null)))
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertTrue("not added by signing in", store.favorites.value.none { it.title == "Guest cafe" })
        assertEquals(1, sync.guestPlaces.value)
        assertEquals(1, sync.importGuestPlaces(sync.placesTarget("user-1")))
        assertTrue(store.favorites.value.any { it.title == "Guest cafe" })
        eventually("the import is pushed") { backend.pushes >= 2 }
        assertEquals(0, sync.guestPlaces.value)
    }

    @Test fun stalePlacesActionsCannotCrossAnAccountOrEpoch() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        store.switchTo(null)
        store.toggleFavorite("Guest stays here", "", LatLng(40.7, -74.0))
        store.switchTo("user-1")
        disk.edit { it[stringPreferencesKey("earlier.favorites")] = """[{"id":"legacy","title":"Earlier stays here","subtitle":"","latitude":40.7,"longitude":-74.0}]""" }
        sync.start()
        eventually("first sign-in") { sync.account.value?.id == "user-1" }
        val first = checkNotNull(sync.placesTarget("user-1"))
        sync.signedInAfreshForTesting()
        assertEquals(0, sync.importGuestPlaces(first))
        assertEquals(0, sync.recoverEarlierPlaces(first))
        assertFalse("Delete them from a stale sheet deletes nothing", sync.discardEarlierPlaces(first))
        assertEquals(0, sync.retryUnreadablePlaces(first))

        val second = checkNotNull(sync.placesTarget("user-1"))
        backend.signIn("user-2")
        eventually("second sign-in") { sync.account.value?.id == "user-2" }
        assertEquals(0, sync.importGuestPlaces(second))
        assertEquals(0, sync.recoverEarlierPlaces(second))
        assertFalse(sync.discardEarlierPlaces(second))
        assertTrue(store.favorites.value.none { it.title.endsWith("stays here") })
        assertEquals(1, sync.guestPlaces.value)
        assertEquals(1, sync.earlierPlaces.value)
        // Offered to the account now on screen, it works.
        assertTrue(sync.discardEarlierPlaces(checkNotNull(sync.placesTarget("user-2"))))
        assertEquals(0, sync.earlierPlaces.value)
    }

    @Test fun aSessionChangeWhileTheGuestListIsReadAbortsImport() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        store.switchTo(null)
        store.toggleFavorite("Guest stays here", "", LatLng(40.7, -74.0))
        store.switchTo("user-1")
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        val target = checkNotNull(sync.placesTarget("user-1"))
        disk.beforeRead = { backend.replaceSessionUnheard("user-2") }
        assertEquals(0, sync.importGuestPlaces(target))
        assertTrue(store.favorites.value.none { it.title == "Guest stays here" })
        assertEquals(listOf("Guest stays here"), store.guestLists().first.map { it.title })
    }

    @Test fun anUnreadableBaseRestoresTheAccountFromTheServerWithoutPushingLocalData() = runTest {
        val backend = FakeBackend().apply {
            pullResult = SyncSnapshot(listOf(theirPlace), emptyList(), "2026-11-22T12:00:00Z", version = 4)
        }
        val sync = coordinator(backend)
        store.guestLists()
        disk.edit { it[stringPreferencesKey("syncBase.user-1")] = "aesgcm:v1:invalid" }
        sync.start()
        eventually("server copy recovered") { store.favorites.value == listOf(theirPlace) }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals(0, backend.pushes)
        assertEquals(listOf(theirPlace), store.syncBase("user-1").favorites)
        assertFalse(store.syncInput("user-1").recovering)
        assertTrue(sync.unreadablePlaces.value > 0)
    }

    @Test fun tryAgainBeforeTheFirstPullStillMergesAsARecoveryAndKeepsRemoteDeletions() = runTest {
        val file = java.io.File.createTempFile("kova-sync-test", ".preferences_pb").also { it.delete(); it.deleteOnExit() }
        val ds = HookedStore(androidx.datastore.preferences.core.PreferenceDataStoreFactory.create(scope = backgroundScope) { file })
        disk = ds
        val here = LatLng(40.7, -74.0)
        val kept = fav("Kept")
        val gone = fav("Gone")
        // Synced: Kept and Gone. Then, on this phone only, Gone re-saved under a new id and a new place.
        val first = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox)
        first.switchTo("user-1")
        first.applySynced("user-1", first.snapshot()!!.revision, listOf(kept, gone), emptyList(),
            base = SyncSnapshot(listOf(kept, gone), emptyList(), "2026-12-01T00:00:00.000Z", 3))
        first.removeFavorite(gone.id)
        first.toggleFavorite(gone.title, gone.subtitle, here)
        first.toggleFavorite("Unsynced", "2 St", here)
        first.guestLists()
        assertTrue("re-saved under a new id", first.favorites.value.any { it.title == "Gone" && it.id != gone.id })
        val bad = ds.data.first().asMap().filterKeys { it.name.endsWith("user-1") }.values.filterIsInstance<String>()
            .map { it.removePrefix("aesgcm:v1:") }.toSet()
        // The account's lists will not open at the next launch, until they do.
        var unreadable = true
        val box = object : com.kovamaps.android.data.secure.SecretBox by testPlacesBox {
            override fun open(sealed: ByteArray, label: String): ByteArray {
                if (unreadable && java.util.Base64.getEncoder().encodeToString(sealed) in bad) throw javax.crypto.AEADBadTagException("tag")
                return testPlacesBox.open(sealed, label)
            }
        }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        this@RemoteGateTests.store = store
        store.switchTo("user-1")
        assertTrue(store.syncInput("user-1").recovering)

        // Try again succeeds before the first pull: the own copy and its base come back.
        unreadable = false
        assertEquals(1, store.retryUnreadablePlaces())
        assertTrue(store.syncInput("user-1").restoredCopy)

        // Meanwhile another device deleted Gone and added a place.
        val other = fav("From another phone")
        val backend = FakeBackend().apply { pullResult = SyncSnapshot(listOf(kept, other), emptyList(), "2026-12-02T00:00:00.000Z", 4) }
        val sync = SyncCoordinator(store, backend, backgroundScope)
        sync.start()
        eventually("the first pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }

        assertEquals(setOf("Kept", "From another phone", "Unsynced"), store.favorites.value.map { it.title }.toSet())
        assertEquals("the deletion was not undone under the new id", setOf("Kept", "From another phone", "Unsynced"),
            backend.pushedSnapshots.last().favorites.map { it.title }.toSet())
        assertFalse("cleared once a pull has landed", store.syncInput("user-1").restoredCopy)
    }

    /**
     * The account's own copy, put back by Try again before any pull: synced Kept and Gone, then on
     * this phone Gone re-saved under a new id and Unsynced added. Returns the store and the two
     * synced places.
     */
    private suspend fun TestScope.restoredCopyBeforeAnyPull(): Triple<LocalStore, com.kovamaps.android.data.model.FavoritePlace, com.kovamaps.android.data.model.FavoritePlace> {
        val file = java.io.File.createTempFile("kova-sync-test", ".preferences_pb").also { it.delete(); it.deleteOnExit() }
        val ds = HookedStore(androidx.datastore.preferences.core.PreferenceDataStoreFactory.create(scope = backgroundScope) { file })
        disk = ds
        val here = LatLng(40.7, -74.0)
        val kept = fav("Kept")
        val gone = fav("Gone")
        val first = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = testPlacesBox)
        first.switchTo("user-1")
        first.applySynced("user-1", first.snapshot()!!.revision, listOf(kept, gone), emptyList(),
            base = SyncSnapshot(listOf(kept, gone), emptyList(), "2026-12-01T00:00:00.000Z", 3))
        first.removeFavorite(gone.id)
        first.toggleFavorite(gone.title, gone.subtitle, here)
        first.toggleFavorite("Unsynced", "2 St", here)
        first.guestLists()
        val bad = ds.data.first().asMap().filterKeys { it.name.endsWith("user-1") }.values.filterIsInstance<String>()
            .map { it.removePrefix("aesgcm:v1:") }.toSet()
        var unreadable = true
        val box = object : com.kovamaps.android.data.secure.SecretBox by testPlacesBox {
            override fun open(sealed: ByteArray, label: String): ByteArray {
                if (unreadable && java.util.Base64.getEncoder().encodeToString(sealed) in bad) throw javax.crypto.AEADBadTagException("tag")
                return testPlacesBox.open(sealed, label)
            }
        }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, ds, placesBox = box)
        this@RemoteGateTests.store = store
        store.switchTo("user-1")
        unreadable = false
        assertEquals(1, store.retryUnreadablePlaces())
        assertTrue(store.syncInput("user-1").restoredCopy)
        return Triple(store, kept, gone)
    }

    @Test fun aRestoredCopyStaysMarkedThroughAConflictAndADeletionBetweenPullAndPushHolds() = runTest {
        val (store, kept, gone) = restoredCopyBeforeAnyPull()
        // The first pull still has Gone; another device deletes it before this phone's push lands.
        val backend = FakeBackend().apply { pullResult = SyncSnapshot(listOf(kept, gone), emptyList(), "2026-12-02T00:00:00.000Z", 4) }
        backend.pushRefusals += SupabaseBackend.SyncConflict()
        val secondPull = CompletableDeferred<Unit>()
        backend.onRefusal = {
            backend.pullResult = SyncSnapshot(listOf(kept), emptyList(), "2026-12-02T00:01:00.000Z", 5)
            backend.pullGate = secondPull
            backend.pullStarted = CompletableDeferred()
        }
        val sync = SyncCoordinator(store, backend, backgroundScope)
        sync.start()
        eventually("the refused push") { backend.pullGate === secondPull }
        backend.pullStarted.await()
        // Between the refused push and the retry's pull: the merge was saved with its pulled base,
        // but the server never took it, so the copy is still merged as a recovery.
        assertTrue("still marked after the 40001", store.syncInput("user-1").restoredCopy)
        secondPull.complete(Unit)
        eventually("the retried push") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }

        assertEquals(setOf("Kept", "Unsynced"), backend.pushedSnapshots.single().favorites.map { it.title }.toSet())
        assertEquals("the deletion made between pull and push holds", setOf("Kept", "Unsynced"), store.favorites.value.map { it.title }.toSet())
        assertFalse("unmarked once the merge is pushed and its base saved", store.syncInput("user-1").restoredCopy)
        assertEquals(setOf("Kept", "Unsynced"), store.syncBase("user-1").favorites.map { it.title }.toSet())
    }

    @Test fun aRestoredCopyStaysMarkedWhenThePushFails() = runTest {
        val (store, kept, gone) = restoredCopyBeforeAnyPull()
        val backend = FakeBackend().apply { pullResult = SyncSnapshot(listOf(kept, gone), emptyList(), "2026-12-02T00:00:00.000Z", 4) }
        backend.pushRefusals += java.io.IOException("offline")
        val sync = SyncCoordinator(store, backend, backgroundScope)
        sync.start()
        sync.status.first { it is SyncCoordinator.Status.Error }
        assertEquals(0, backend.pushes)
        assertTrue("the server never took the merge", store.syncInput("user-1").restoredCopy)
    }

    @Test fun aCheckViolationWithoutServerTimeDoesNotRetryTheWrite() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        backend.pushRefusals += SupabaseBackend.SnapshotRejected()
        sync.start()
        val shown = (sync.status.first { it is SyncCoordinator.Status.Error } as SyncCoordinator.Status.Error).message
        assertTrue(shown.contains("too large"))
        assertEquals(1, backend.expectedVersions.size)
        assertEquals(0, backend.pushes)
    }

    @Test fun someoneElseSigningInWhileTheBaseIsReadGetsNoneOfTheFirstOnesData() = runTest {
        val backend = FakeBackend().apply { pullResult = SyncSnapshot(listOf(theirPlace), emptyList(), "2026-11-22T12:00:00.000Z") }
        val sync = coordinator(backend)
        val mine = store.favorites.value
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        sync.start()
        backend.pullStarted.await()
        // The pull is back; the account changes while the pass reads its base from disk.
        disk.beforeRead = {
            backend.pullResult = SyncSnapshot.empty
            backend.signIn("user-2")
            eventually("the second sign-in to be heard") { sync.account.value?.id == "user-2" }
        }
        backend.pullGate = null
        gate.complete(Unit)
        eventually("the second account's pass") { backend.pushedFor.contains("user-2") }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals(listOf("user-2"), backend.pushedFor.toList())
        assertNeverReached("the first account's pull never reached the lists", theirPlace)
        assertEquals("user-2", store.owner.value)
        assertTrue("user-1's places left with user-1", store.favorites.value.none { it in mine })
    }

    @Test fun syncSwitchedOffWhileTheBaseIsReadWritesNothing() = runTest {
        val backend = FakeBackend().apply { pullResult = SyncSnapshot(listOf(theirPlace), emptyList(), "2026-11-22T12:00:00.000Z") }
        val sync = coordinator(backend)
        val mine = store.favorites.value
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        sync.start()
        backend.pullStarted.await()
        // Allowed when the pull came back; switched off during the read that follows it.
        disk.beforeRead = { RemoteFlags.set(off("sync")) }
        backend.pullGate = null
        gate.complete(Unit)
        assertEquals(SyncCoordinator.Status.Idle, sync.status.first { it !is SyncCoordinator.Status.Syncing })
        runCurrent()
        assertEquals("nothing merged into the lists", mine, store.favorites.value)
        assertEquals(0, backend.pushes)
        assertEquals("and no base saved, so the next allowed pass does the whole job", SyncSnapshot.empty, store.syncBase("user-1"))
    }

    @Test fun aSignOutDuringThePushDoesNotGetItsClearedBaseWrittenBack() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        val gate = CompletableDeferred<Unit>()
        backend.pushGate = gate
        sync.start()
        backend.pushStarted.await()

        // Signing out waits for the writes in the air instead of racing them.
        val leaving = launch { sync.signOut() }
        runCurrent()
        assertEquals("user-1", sync.account.value?.id)
        gate.complete(Unit)
        leaving.join()
        runCurrent()
        assertEquals(null, sync.account.value)
        assertEquals(1, backend.pushes)
        assertEquals("the base cleared at sign-out stays cleared", SyncSnapshot.empty, store.syncBase("user-1"))
    }

    @Test fun oneAccountsRetryDoesNotStandInForTheNextAccounts() = runTest {
        val backend = FakeBackend().apply { pullError = java.io.IOException("offline") }
        val sync = coordinator(backend)
        var gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        sync.start()
        backend.pullStarted.await()
        // The first account's pass fails with an edit asked during it: its retry is now waiting.
        sync.requestSync()
        runCurrent()
        backend.pullGate = null
        gate.complete(Unit)
        sync.status.first { it is SyncCoordinator.Status.Error }
        runCurrent()
        testScheduler.advanceTimeBy(10_000)
        runCurrent()

        // Someone else signs in, and the same happens to them.
        gate = CompletableDeferred()
        backend.pullGate = gate
        backend.pullStarted = CompletableDeferred()
        backend.signIn("user-2")
        backend.pullStarted.await()
        sync.requestSync()
        runCurrent()
        backend.pullGate = null
        gate.complete(Unit)
        sync.status.first { it is SyncCoordinator.Status.Error }
        runCurrent()
        assertEquals(listOf("user-1", "user-2"), backend.pulledFor.toList())

        // The moment the first account's retry was due: it ended with that sign-in, so nothing runs.
        testScheduler.advanceTimeBy(SyncCoordinator.RETRY_BACKOFF_MILLIS - 10_000 + 1)
        runCurrent()
        assertEquals(2, backend.pulls)

        // The second account's own wait, counted from its own failure, then its retry.
        backend.pullError = null
        testScheduler.advanceTimeBy(10_000)
        eventually("the second account's retry") { backend.pushedFor.contains("user-2") }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals(listOf("user-1", "user-2", "user-2"), backend.pulledFor.toList())
        assertEquals(listOf("user-2"), backend.pushedFor.toList())
    }

    @Test fun aRequestMadeDuringAFailedPassGetsOneRetryAfterAWait() = runTest {
        val backend = FakeBackend().apply { pullError = java.io.IOException("offline") }
        val sync = coordinator(backend)
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        sync.start()
        backend.pullStarted.await()
        // An edit asks for a pass while this one is out; then this one fails.
        sync.requestSync()
        runCurrent()
        backend.pullGate = null
        gate.complete(Unit)
        sync.status.first { it is SyncCoordinator.Status.Error }
        runCurrent()
        assertEquals("not tried again straight away", 1, backend.pulls)
        testScheduler.advanceTimeBy(SyncCoordinator.RETRY_BACKOFF_MILLIS - 1)
        runCurrent()
        assertEquals(1, backend.pulls)

        // After the wait the request is answered, once. The server is back by then.
        backend.pullError = null
        testScheduler.advanceTimeBy(2)
        eventually("the retry") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals(2, backend.pulls)
    }

    @Test fun aFailedPassWithNothingAskedDuringItIsNotRetried() = runTest {
        val backend = FakeBackend().apply { pullError = java.io.IOException("offline") }
        val sync = coordinator(backend)
        sync.start()
        backend.pullStarted.await()
        sync.status.first { it is SyncCoordinator.Status.Error }
        // A retry that fails with nothing new asked schedules nothing either: no loop on a dead server.
        testScheduler.advanceTimeBy(10 * SyncCoordinator.RETRY_BACKOFF_MILLIS)
        runCurrent()
        assertEquals(1, backend.pulls)
        // The next trigger still gets its pass.
        backend.pullError = null
        sync.sync()
        assertEquals(2, backend.pulls)
        assertEquals(1, backend.pushes)
    }

    @Test fun aQueuedRequestSurvivesTheScreenThatHeldThePassClosing() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }

        // A pass run in a screen's own scope, held at its pull, with another request queued behind it.
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        backend.pullStarted = CompletableDeferred()
        val screen = launch { sync.sync() }
        backend.pullStarted.await()
        sync.requestSync()
        runCurrent()
        assertEquals(2, backend.pulls)

        // The screen closes. Its pass dies; the queued request must not die with it.
        backend.pullGate = null
        screen.cancel()
        screen.join()
        eventually("the queued pass, on the coordinator's own scope") { backend.pulls >= 3 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertEquals(3, backend.pulls)
    }

    @Test fun syncNowDoesNotBelongToTheScreenThatAskedForIt() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        backend.pullStarted = CompletableDeferred()
        // The button, pressed in a screen that then closes while the pull is out.
        val screen = launch { sync.requestSync(); kotlinx.coroutines.awaitCancellation() }
        backend.pullStarted.await()
        screen.cancel()
        screen.join()
        backend.pullGate = null
        gate.complete(Unit)
        sync.status.first { it is SyncCoordinator.Status.Idle }
        runCurrent()
        assertEquals("the pass ran to its end", SyncCoordinator.Status.Idle, sync.status.value)
        assertEquals(2, backend.pulls)
    }

    @Test fun aRequestMadeDuringAPassGetsExactlyOneMorePass() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        val gate = CompletableDeferred<Unit>()
        backend.pullGate = gate
        sync.start()
        backend.pullStarted.await()
        // Asked three times while the pass is out, from other threads as an edit or a return to the app would.
        kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
            kotlinx.coroutines.coroutineScope { repeat(3) { launch { sync.sync() } } }
        }
        assertEquals(1, backend.pulls)
        backend.pullGate = null
        gate.complete(Unit)
        eventually("the queued pass") { backend.pulls >= 2 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        runCurrent()
        assertEquals("the three requests are one more pass, not three", 2, backend.pulls)
        assertEquals(listOf("user-1", "user-1"), backend.pulledFor.toList())
    }

    @Test fun syncSwitchedOffWhileThePullIsOutNeverPushes() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        backend.pullGate = CompletableDeferred()
        sync.start()
        backend.pullStarted.await()
        RemoteFlags.set(off("sync"))
        backend.pullGate!!.complete(Unit)
        assertEquals("a paused pass is not an error and not left spinning", SyncCoordinator.Status.Idle, sync.status.first { it !is SyncCoordinator.Status.Syncing })
        assertEquals(1, backend.pulls)
        assertEquals(0, backend.pushes)

        // While it stays off nothing starts at all.
        sync.sync()
        assertEquals(1, backend.pulls)
        // Switched back on, a pass starts by itself and finishes the job: no edit or return to the app needed.
        backend.pullGate = null
        RemoteFlags.set(RemoteConfig.NORMAL)
        // The pass runs on its own; wait for it in real time, with a limit, so a miss fails fast and clearly.
        kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
            kotlinx.coroutines.withTimeout(10_000) { while (backend.pushes < 1) kotlinx.coroutines.delay(10) }
        }
        assertEquals(2, backend.pulls)
        assertEquals(1, backend.pushes)
    }

    @Test fun maintenanceConfirmedWhileThePullIsOutNeverPushes() = runTest {
        val backend = FakeBackend()
        passWith(backend) { RemoteFlags.set(maintenance, confirmed = true) }
        assertEquals(1, backend.pulls)
        assertEquals(0, backend.pushes)
    }

    @Test fun syncOffBeforeThePassStartsNothing() = runTest {
        RemoteFlags.set(off("sync"))
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        sync.account.first { it != null }
        runCurrent()
        sync.sync()
        assertEquals(0, backend.pulls)
        assertEquals(0, backend.pushes)
        assertEquals(SyncCoordinator.Status.Idle, sync.status.value)
    }

    @Test fun aMaintenanceFlagFromTheCacheAloneDoesNotPauseSync() = runTest {
        RemoteFlags.set(maintenance, confirmed = false)
        val backend = FakeBackend()
        passWith(backend) { }
        assertEquals(1, backend.pulls)
        assertEquals(1, backend.pushes)
    }

    @Test fun aSignOutCutShortIsFinishedAtTheNextLaunch() = runTest {
        val backend = FakeBackend().apply { endOnSignOut = true }
        coordinator(backend)
        val mine = store.favorites.value
        // The app died after the sign-out was noted and before anything else happened.
        store.markForRemoval("user-1")
        val again = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, disk, placesBox = testPlacesBox)
        val sync = SyncCoordinator(again, backend, backgroundScope)
        val removed = java.util.concurrent.CopyOnWriteArrayList<String>()
        sync.onAccountRemoved { removed += it.id }
        sync.start()
        again.loaded.first { it }
        eventually("the session to be heard gone") { sync.account.value == null }
        assertEquals("the kept session left", 1, backend.signOuts)
        assertEquals(null, again.owner.value)
        val saved = disk.data.first().privateJsonValues()
        assertTrue("the account's places are gone from disk", mine.none { saved.contains(it.id) })
        assertTrue(again.pendingRemovals().isEmpty())
        assertEquals(listOf("user-1"), removed.toList())
        // The same person signing in again later is a new sign-in, not the one that was leaving.
        backend.signIn("user-1")
        eventually("the new sign-in") { sync.account.value?.id == "user-1" }
        assertEquals(1, backend.signOuts)
    }

    @Test fun launchRetriesRemovalEvenIfTheFirstFailedWriteHidesTheSessionInMemory() = runTest {
        val backend = FakeBackend().apply { endOnSignOut = true }
        coordinator(backend)
        store.markForRemoval("user-1")
        var attempts = 0
        backend.onSignOut = {
            attempts++
            if (attempts == 1) {
                backend.endSession()
                throw SupabaseBackend.CredentialsKept()
            }
        }
        val again = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, disk, placesBox = testPlacesBox)
        val sync = SyncCoordinator(again, backend, backgroundScope)
        sync.start()
        sync.status.first { it is SyncCoordinator.Status.Error }
        assertEquals(1, attempts)
        assertFalse(again.loaded.value)
        assertEquals(setOf("user-1"), again.pendingRemovals())
        testScheduler.advanceTimeBy(1_001)
        again.loaded.first { it }
        assertEquals(2, attempts)
        assertTrue(again.pendingRemovals().isEmpty())
        assertNull(again.owner.value)
    }

    @Test fun aSignOutNotesTheRemovalBeforeTheSessionLeaves() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        var notedFirst = false
        backend.onSignOut = { notedFirst = "user-1" in store.pendingRemovals() }
        sync.signOut().let { if (it is SyncCoordinator.SignOutResult.Unsynced) sync.signOut(it.target, confirmed = it) }
        assertTrue("noted before the session left", notedFirst)
        assertTrue("and taken off once done", store.pendingRemovals().isEmpty())
    }

    @Test fun anEditMadeWhileAPassReadsItsBaseIsKeptAndPushed() = runTest {
        val backend = FakeBackend().apply { keepPushes = true }
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        // The next pass's base is read; an edit lands right then, after the pass took its look.
        disk.beforeRead = { store.toggleFavorite("Added mid-merge", "9 Z St", LatLng(40.7, -74.0)) }
        sync.requestSync()
        eventually("the edit is pushed") { backend.pushes >= 2 }
        sync.status.first { it is SyncCoordinator.Status.Idle }
        assertTrue("still on screen: ${store.favorites.value.map { it.title }}", store.favorites.value.any { it.title == "Added mid-merge" })
        assertTrue("and on disk", disk.data.first().privateJson(stringPreferencesKey("favorites@user-1")).orEmpty().contains("Added mid-merge"))
        assertTrue("and on the server", backend.pullResult.favorites.any { it.title == "Added mid-merge" })
    }

    @Test fun aDeletionWhoseSessionChangedInsideTheBackendDeletesNothing() = runTest {
        val backend = FakeBackend()
        val sync = coordinator(backend)
        sync.start()
        eventually("the sign-in pass") { backend.pushes >= 1 }
        val confirmed = sync.confirmationTarget()!!
        // Replaced in the SDK, not heard by the coordinator yet: the backend's own check refuses.
        backend.replaceSessionUnheard("user-1")
        val thrown = runCatching { sync.deleteAccount(confirmed) }.exceptionOrNull()
        assertTrue("refused: $thrown", thrown is SyncCoordinator.StaleConfirmation)
        assertEquals(0, backend.deletes)
    }

    // MARK: - Traffic reports

    @Test fun aReportThatLandsAfterSignOutLeavesNoRecordBehind() = runTest {
        val backend = FakeBackend().apply { postGate = CompletableDeferred() }
        val filed = com.kovamaps.android.data.reports.FiledReports.InMemory()
        val reports = TrafficReportsRepository(backend, filed)
        val sent = async { reports.report(IncidentKind.HAZARD, here) }
        backend.postStarted.await()
        // Signed out while the report is in the air.
        backend.endSession()
        reports.forget("user-1")
        backend.postGate!!.complete(Unit)
        sent.await()
        assertTrue("nothing written back for the account that left", filed.ids("user-1").isEmpty())
    }

    private val here = LatLng(40.7, -74.0)

    @Test fun trafficReportsOffMeansNoRequestOfAnyKind() = runTest {
        val backend = FakeBackend()
        val reports = TrafficReportsRepository(backend)
        assertEquals(listOf("r-1", "r-2"), reports.recent(here).map { it.id })
        assertEquals("nothing filed yet", listOf(false, false), reports.recent(here).map { it.isMine })
        reports.report(IncidentKind.HAZARD, here)
        assertEquals("known as mine from the id it was filed under", listOf(true, false), reports.recent(here).map { it.isMine })
        reports.delete("r-1")
        reports.flag("r-2")
        assertEquals(listOf("fetch", "fetch", "post", "fetch", "delete", "flag"), backend.calls)

        for (paused in listOf(off("traffic_reports"), maintenance)) {
            RemoteFlags.set(paused)
            backend.calls.clear()
            assertTrue(reports.recent(here).isEmpty())
            for (write in listOf<suspend () -> Unit>({ reports.report(IncidentKind.HAZARD, here) }, { reports.delete("r-1") }, { reports.flag("r-2") })) {
                try { write(); fail("expected the pause") } catch (e: FeaturePaused) { assertEquals("Traffic reports are paused right now", e.message) }
            }
            assertEquals(emptyList<String>(), backend.calls)
        }
        // Maintenance that only the copy on disk speaks of pauses nothing.
        RemoteFlags.set(maintenance, confirmed = false)
        assertEquals(2, reports.recent(here).size)
    }

    @Test fun reportsFetchedWhileTheSwitchGoesOffAreNotShown() = runTest {
        val backend = FakeBackend().apply { fetchGate = CompletableDeferred() }
        val reports = TrafficReportsRepository(backend)
        val result = async { reports.recent(here) }
        backend.fetchStarted.await()
        RemoteFlags.set(off("traffic_reports"))
        backend.fetchGate!!.complete(Unit)
        assertTrue(result.await().isEmpty())
        assertEquals(listOf("fetch"), backend.calls)
    }

    // MARK: - Android Auto

    private fun idle() = shadowOf(Looper.getMainLooper()).idle()

    private fun startSession(): ScreenManager {
        val car = TestCarContext.createCarContext(ApplicationProvider.getApplicationContext())
        // The controller drives the session's lifecycle but not the one the test screen manager
        // watches; a real host has one for both, so the screens here are moved by hand.
        car.lifecycleOwner.registry.currentState = Lifecycle.State.CREATED
        SessionController(KovaCarSession(), car, android.content.Intent()).moveToState(Lifecycle.State.RESUMED)
        car.lifecycleOwner.registry.currentState = Lifecycle.State.RESUMED
        idle()
        assertEquals(Lifecycle.State.RESUMED, car.getCarService(ScreenManager::class.java).top.lifecycle.currentState)
        return car.getCarService(ScreenManager::class.java)
    }

    @Test fun theCarScreenComesBackWhenTowerAllowsIt() {
        // The copy on disk says off, as the session starts.
        RemoteFlags.set(off("android_auto"), confirmed = false)
        val screens = startSession()
        val unavailable = screens.top
        assertTrue(unavailable is CarUnavailableScreen)

        // A change that is not the one waited for leaves it up.
        RemoteFlags.set(off("android_auto", "sync"))
        idle()
        assertTrue(screens.top is CarUnavailableScreen)

        // Tower answers "on": the app takes over, and the unavailable screen is not left underneath.
        RemoteFlags.set(RemoteConfig.NORMAL)
        idle()
        assertTrue("top is ${screens.top::class.simpleName}", screens.top is HomeScreen)
        assertEquals(1, screens.stackSize)
        assertEquals("and it is live, not just on the stack", Lifecycle.State.RESUMED, screens.top.lifecycle.currentState)
        assertEquals("the screen it replaced is gone for good", Lifecycle.State.DESTROYED, unavailable.lifecycle.currentState)
    }

    @Test fun aRunningCarSessionIsNeverBlanked() {
        val screens = startSession()
        assertTrue(screens.top is HomeScreen)
        RemoteFlags.set(off("android_auto"))
        idle()
        assertTrue("a switch does not take the car screen away mid-session", screens.top is HomeScreen)
        assertEquals(1, screens.stackSize)
        // Maintenance does not concern the car screen at all.
        RemoteFlags.set(maintenance)
        assertTrue(startSession().top is HomeScreen)
    }
}
