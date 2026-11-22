package com.kovamaps.android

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
import org.junit.Assert.assertTrue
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
    private class FakeBackend : SupabaseBackend(AppConfig("", "", "", "")) {
        override val isConfigured: Boolean get() = true
        val session = MutableStateFlow<SessionStatus>(signedIn("t"))
        override val sessionStatus: Flow<SessionStatus> = session
        @Volatile var account = Account("user-1", null, null, null)
        override fun currentAccount(): Account? = account

        /** Another person signs in on the same phone. */
        fun signIn(id: String) {
            account = Account(id, null, null, null)
            session.value = signedIn("token-$id")
        }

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
            return SyncSnapshot.empty
        }
        override suspend fun push(snapshot: SyncSnapshot, accountId: String) { pushes++; pushedFor += accountId }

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
            return listOf(TrafficReportRow("r-1", "user-1", "Hazard", 40.7, -74.0, "2026-11-22T12:00:00Z"), TrafficReportRow("r-2", "user-2", "Accident", 40.7, -74.0, "2026-11-22T12:00:00Z"))
        }
        override suspend fun postTrafficReport(kind: String, latitude: Double, longitude: Double, createdAtIso: String) { calls += "post" }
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
        val dataStore = androidx.datastore.preferences.core.PreferenceDataStoreFactory.create(scope = backgroundScope) { file }
        val store = LocalStore(ApplicationProvider.getApplicationContext(), backgroundScope, dataStore)
        store.loaded.first { it }
        // A place no earlier test (the store's file outlives a test) has ever synced.
        store.toggleFavorite("Home ${java.util.UUID.randomUUID()}", "1 Main St", LatLng(40.7, -74.0))
        return SyncCoordinator(store, backend, backgroundScope)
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

    // MARK: - Traffic reports

    private val here = LatLng(40.7, -74.0)

    @Test fun trafficReportsOffMeansNoRequestOfAnyKind() = runTest {
        val backend = FakeBackend()
        val reports = TrafficReportsRepository(backend)
        assertEquals(listOf("r-1", "r-2"), reports.recent(here).map { it.id })
        assertEquals(listOf(true, false), reports.recent(here).map { it.isMine })
        reports.report(IncidentKind.HAZARD, here)
        reports.delete("r-1")
        reports.flag("r-2")
        assertEquals(listOf("fetch", "fetch", "post", "delete", "flag"), backend.calls)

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
