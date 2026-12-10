package com.kovamaps.android

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.store.AppSettings
import com.kovamaps.android.data.store.SettingsRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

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
}
