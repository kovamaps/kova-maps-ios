package com.kovamaps.android

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.navigation.VoiceGuidance
import android.os.Looper
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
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

    @Test fun shuttingDownAnswersAWarningStillWaitingForTheEngineAsNotHeard() {
        // The car's voice is shut down before its engine is ready: the camera warning waiting
        // for it was never said, and the alert centre must hear so to hand it to the phone.
        val voice = VoiceGuidance(ApplicationProvider.getApplicationContext<Context>())
        val engine = shadowOf(ShadowTextToSpeech.getLastTextToSpeechInstance())
        val outcomes = ArrayList<Boolean>()
        voice.speak("Toll Camera ahead, 500 feet", afterCurrent = true) { outcomes += it }
        assertTrue("still waiting for the engine", outcomes.isEmpty())
        voice.shutdown()
        assertEquals(listOf(false), outcomes)
        // The engine coming up afterwards neither says it nor answers it again.
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf(false), outcomes)
        assertNull(engine.lastSpokenText)
    }

    @Test fun anEngineThatFailsToStartAnswersTheWaitingWarningAsNotHeard() {
        val voice = VoiceGuidance(ApplicationProvider.getApplicationContext<Context>())
        val engine = shadowOf(ShadowTextToSpeech.getLastTextToSpeechInstance())
        val outcomes = ArrayList<Boolean>()
        voice.speak("Toll Camera ahead, 500 feet", afterCurrent = true) { outcomes += it }
        engine.onInitListener.onInit(android.speech.tts.TextToSpeech.ERROR)
        assertEquals(listOf(false), outcomes)
        // One asked for after the engine failed is answered at once, not left waiting.
        voice.speak("Speed camera ahead, 300 feet", afterCurrent = true) { outcomes += it }
        assertEquals(listOf(false, false), outcomes)
        assertNull(engine.lastSpokenText)
    }
}
