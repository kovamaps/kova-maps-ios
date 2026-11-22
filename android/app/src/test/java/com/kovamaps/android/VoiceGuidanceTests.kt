package com.kovamaps.android

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.navigation.VoiceGuidance
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowTextToSpeech

/** The voice and the speech engine it holds. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class VoiceGuidanceTests {
    @Test fun shuttingDownLetsGoOfTheSpeechEngine() {
        // Every car trip makes its own voice: one that only stops leaks the engine's binding.
        val voice = VoiceGuidance(ApplicationProvider.getApplicationContext<Context>())
        val engine = shadowOf(ShadowTextToSpeech.getLastTextToSpeechInstance().also(::assertNotNull))
        assertFalse(engine.isShutdown)
        voice.shutdown()
        assertTrue(engine.isShutdown)
        assertTrue(engine.isStopped)
    }
}
