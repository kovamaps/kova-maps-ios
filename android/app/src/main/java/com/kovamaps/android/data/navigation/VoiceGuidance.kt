package com.kovamaps.android.data.navigation

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Bundle
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import java.util.Locale

/** Spoken turn prompts. Ducks music while it talks, like every navigation app should. */
class VoiceGuidance(context: Context) {
    private val audioManager = context.getSystemService(AudioManager::class.java)
    private var ready = false
    private var pendingText: String? = null
    var muted = false

    private val attributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()

    private val focusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
        .setAudioAttributes(attributes)
        .build()

    private lateinit var tts: TextToSpeech

    init {
        tts = TextToSpeech(context) { status ->
            ready = status == TextToSpeech.SUCCESS
            if (ready) {
                tts.setLanguage(Locale.getDefault())
                tts.setAudioAttributes(attributes)
                pendingText?.let { speak(it) }
                pendingText = null
            }
        }
        tts.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
            override fun onStart(utteranceId: String?) {}
            override fun onDone(utteranceId: String?) { audioManager.abandonAudioFocusRequest(focusRequest) }
            @Deprecated("Deprecated in Java")
            override fun onError(utteranceId: String?) { audioManager.abandonAudioFocusRequest(focusRequest) }
        })
    }

    fun speak(text: String) {
        if (muted || !RemoteFlags.allows(RemoteConfig.Feature.VOICE_GUIDANCE)) return
        if (!ready) { pendingText = text; return }
        audioManager.requestAudioFocus(focusRequest)
        tts.speak(text, TextToSpeech.QUEUE_FLUSH, Bundle(), "kova-${System.nanoTime()}")
    }

    fun shutdown() {
        tts.stop()
        tts.shutdown()
        audioManager.abandonAudioFocusRequest(focusRequest)
    }
}
