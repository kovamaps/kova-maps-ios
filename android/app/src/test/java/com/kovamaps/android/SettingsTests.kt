package com.kovamaps.android

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.emptyPreferences
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.store.AppSettings
import com.kovamaps.android.data.store.SettingsRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.IOException

/** A settings file in memory: readable, unreadable ([fails]) or one whose read never finishes ([never]). */
internal class FakeSettingsStore(
    initial: Preferences = emptyPreferences(),
    private val fails: Boolean = false,
    private val never: Boolean = false,
) : DataStore<Preferences> {
    private val state = MutableStateFlow(initial)
    override val data: Flow<Preferences> = when {
        fails -> flow { throw IOException("unreadable settings") }
        never -> flow { awaitCancellation() }
        else -> state
    }
    override suspend fun updateData(transform: suspend (t: Preferences) -> Preferences): Preferences =
        transform(state.value).also { state.value = it }
}

/** Settings kept on the device: Privacy & Data → Share install count. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class SettingsTests {
    @Test fun shareInstallCountIsOnUntilTurnedOffAndStaysOffAcrossLaunches() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            assertTrue("on by default, as on the iPhone", AppSettings().shareInstallCount)
            val first = SettingsRepository(context, scope)
            assertTrue(first.loaded().shareInstallCount)

            first.update { it.copy(shareInstallCount = false) }.join()
            assertFalse(first.current.shareInstallCount)

            // The next launch reads it back off the disk, and nothing else moved with it.
            val relaunched = SettingsRepository(context, scope)
            assertFalse(relaunched.loaded().shareInstallCount)
            assertTrue(relaunched.loaded().voiceGuidance)

            relaunched.update { it.copy(shareInstallCount = true) }.join()
            assertTrue(SettingsRepository(context, scope).loaded().shareInstallCount)
        } finally {
            scope.cancel()
        }
    }

    @Test fun anUnreadableSettingsFileStillFinishesLoadingAndCountsShareInstallCountAsOff() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val settings = SettingsRepository(FakeSettingsStore(fails = true), scope)
            // Before the fix the read never completed and every check-in waited on it forever.
            val loaded = withTimeout(5_000) { settings.loaded() }
            assertFalse("a choice that could not be read may have been off", loaded.shareInstallCount)
            assertFalse(settings.installCountShared)
            assertTrue("the other defaults stand", loaded.voiceGuidance)
        } finally {
            scope.cancel()
        }
    }

    @Test fun installCountIsNotSharedUntilTheSavedCopyHasBeenRead() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val pending = SettingsRepository(FakeSettingsStore(never = true), scope)
            assertTrue("the default is on", pending.current.shareInstallCount)
            assertFalse("but it is not the person's choice yet", pending.installCountShared)

            val read = SettingsRepository(FakeSettingsStore(), scope)
            assertTrue(read.loaded().shareInstallCount)
            assertTrue(read.installCountShared)
            read.update { it.copy(shareInstallCount = false) }.join()
            assertFalse(read.installCountShared)
        } finally {
            scope.cancel()
        }
    }
}
