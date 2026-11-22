package com.kovamaps.android.data.navigation

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import java.util.Locale

/**
 * What became of each thing handed to the speech engine, for the callers that asked to be told.
 *
 * The engine reports from its own thread, so every answer goes through [post] (the main thread
 * in the app). Each caller is answered exactly once: true when its words started (or finished),
 * false when they were swept from the queue before a word of them, or failed.
 */
class UtteranceOutcomes(private val post: (() -> Unit) -> Unit) {
    private val waiting = HashMap<String, (Boolean) -> Unit>()

    fun expect(id: String, onOutcome: (Boolean) -> Unit) { synchronized(waiting) { waiting[id] = onOutcome } }

    fun started(id: String?) = settle(id, true)
    fun done(id: String?) = settle(id, true)
    /** [interrupted] means it was cut off part-way: heard, if not whole. Otherwise it was flushed before it began. */
    fun stopped(id: String?, interrupted: Boolean) = settle(id, interrupted)
    fun failed(id: String?) = settle(id, false)

    /** The engine is going away: whatever is still queued will not be said. */
    fun abandonAll() {
        val left = synchronized(waiting) { waiting.values.toList().also { waiting.clear() } }
        left.forEach { post { it(false) } }
    }

    private fun settle(id: String?, heard: Boolean) {
        val onOutcome = synchronized(waiting) { waiting.remove(id ?: return) } ?: return
        post { onOutcome(heard) }
    }
}

/** Spoken turn prompts. Ducks music while it talks, like every navigation app should. */
class VoiceGuidance(context: Context) {
    private val audioManager = context.getSystemService(AudioManager::class.java)
    private var ready = false
    private var pendingText: String? = null
    private var pendingOutcome: ((Boolean) -> Unit)? = null
    private val mainThread = Handler(Looper.getMainLooper())
    private val outcomes = UtteranceOutcomes { mainThread.post(it) }
    var muted = false

    private val attributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()

    private val focusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
        .setAudioAttributes(attributes)
        .build()

    /** The engine reported it cannot start: nothing will be said, and callers are told so at once. */
    private var failed = false

    private lateinit var tts: TextToSpeech

    init {
        tts = TextToSpeech(context) { status ->
            ready = status == TextToSpeech.SUCCESS
            if (ready) {
                tts.setLanguage(Locale.getDefault())
                tts.setAudioAttributes(attributes)
                val text = pendingText
                val outcome = pendingOutcome
                pendingText = null; pendingOutcome = null
                text?.let { speak(it, onOutcome = outcome) }
            } else {
                failed = true
                // No engine: what waited for it will not be said, and its caller may say it later.
                val outcome = pendingOutcome
                pendingText = null; pendingOutcome = null
                outcome?.invoke(false)
            }
        }
        tts.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
            override fun onStart(utteranceId: String?) { outcomes.started(utteranceId) }
            override fun onDone(utteranceId: String?) { outcomes.done(utteranceId); audioManager.abandonAudioFocusRequest(focusRequest) }
            override fun onStop(utteranceId: String?, interrupted: Boolean) { outcomes.stopped(utteranceId, interrupted) }
            @Deprecated("Deprecated in Java")
            override fun onError(utteranceId: String?) { outcomes.failed(utteranceId); audioManager.abandonAudioFocusRequest(focusRequest) }
        })
    }

    /**
     * @param afterCurrent queue it behind what is being said instead of cutting that off: a
     *   camera warning must not swallow the turn it arrives with. This is no promise it will be
     *   said: the next prompt spoken without [afterCurrent] (a turn, an arrival) empties the
     *   queue, this with it. A caller that must know asks through [onOutcome].
     * @param onOutcome called once, on the main thread: true when the words started (or the
     *   voice is muted or switched off, so nothing is owed), false when they were swept from
     *   the queue before a word of them or the engine failed. Then the caller may say them again.
     */
    fun speak(text: String, afterCurrent: Boolean = false, onOutcome: ((Boolean) -> Unit)? = null) {
        if (muted || !RemoteFlags.allows(RemoteConfig.Feature.VOICE_GUIDANCE)) { onOutcome?.invoke(true); return }
        if (failed) { onOutcome?.invoke(false); return }
        if (!ready) {
            // Only the latest waits for the engine; the one it replaces will not be said.
            pendingOutcome?.invoke(false)
            pendingText = text; pendingOutcome = onOutcome
            return
        }
        audioManager.requestAudioFocus(focusRequest)
        val id = "kova-${System.nanoTime()}"
        if (onOutcome != null) outcomes.expect(id, onOutcome)
        val queued = tts.speak(text, if (afterCurrent) TextToSpeech.QUEUE_ADD else TextToSpeech.QUEUE_FLUSH, Bundle(), id)
        if (queued != TextToSpeech.SUCCESS) outcomes.failed(id)
    }

    fun shutdown() {
        tts.stop()
        outcomes.abandonAll()
        // What was still waiting for the engine will not be said either, and its caller is told
        // so: a camera warning left unanswered would stay announced and unheard.
        val unsaid = pendingOutcome
        pendingText = null; pendingOutcome = null
        unsaid?.invoke(false)
        audioManager.abandonAudioFocusRequest(focusRequest)
        // Lets go of the engine's service: without it every trip leaks a binding.
        tts.shutdown()
    }
}
