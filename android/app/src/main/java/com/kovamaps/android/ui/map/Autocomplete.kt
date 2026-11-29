package com.kovamaps.android.ui.map

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.launch

/**
 * When the search box may ask autocomplete, and whether a reply still matters. Text the app put
 * in the box itself (a picked suggestion, a submitted search) is not typing: asking about it
 * would be a billed request for nothing. Once the box has been answered another way, a reply
 * still in flight is dropped. Typed text whose suggestions are already showing is not asked
 * again.
 */
class AutocompleteGuard {
    private var quiet: String? = null
    private var generation = 0
    /** The typed text last asked about, whose suggestions are showing (or on their way). */
    private var asked: String? = null

    /** The app set [text] itself. */
    @Synchronized fun setByApp(text: String) { generation++; quiet = text; asked = null }

    /** The box was answered another way (cleared, a category picked): a reply on its way is dropped. */
    @Synchronized fun dropPending() { generation++; asked = null }

    /** The person typed. */
    @Synchronized fun setByUser() { quiet = null }

    /** The list was emptied by something other than a reply: nothing is showing any more. */
    @Synchronized fun listCleared() { asked = null }

    /** A token to check the reply against; null when [text] should not be asked about (clear the list); [SHOWING] when it was just asked. */
    @Synchronized fun begin(text: String): Int? {
        if (text.length < 2) { asked = null; return null }
        if (text == quiet) return null
        if (text == asked) return SHOWING
        asked = text
        return generation
    }

    /** The question failed or was abandoned: the same text may be asked again. */
    @Synchronized fun failed(text: String) { if (asked == text) asked = null }

    @Synchronized fun isCurrent(token: Int): Boolean = token == generation

    companion object {
        /** From [begin]: this text's suggestions are already showing; leave them. */
        const val SHOWING = -1
    }
}

/**
 * The search box's autocomplete: asks once typing pauses for [debounceMs], through [guard].
 * A request already on its way for the same text is left to finish (cancelling it would pay
 * for it twice), as long as its reply would still be shown; one for other text is cancelled.
 * Runs on one thread ([scope] is the view model's main-thread scope): its fields are not locked.
 */
class AutocompleteRunner<S>(
    private val scope: CoroutineScope,
    private val guard: AutocompleteGuard,
    private val debounceMs: Long = DEBOUNCE_MS,
    private val fetch: suspend (String) -> List<S>,
    private val publish: (List<S>) -> Unit,
) {
    private var job: Job? = null
    private var inFlight: String? = null
    private var inFlightToken = 0

    @OptIn(FlowPreview::class)
    fun start(queries: Flow<String>): Job = scope.launch {
        queries.debounce(debounceMs).collect { text -> onText(text) }
    }

    private fun onText(text: String) {
        // Still on its way, and its reply still wanted: leave it.
        if (text == inFlight && job?.isActive == true && guard.isCurrent(inFlightToken)) return
        job?.cancel()
        // A request whose reply would be dropped no longer stands for this text.
        if (inFlight != null && !guard.isCurrent(inFlightToken)) guard.failed(inFlight!!)
        inFlight = null
        val token = guard.begin(text) ?: run { publish(emptyList()); return }
        if (token == AutocompleteGuard.SHOWING) return
        inFlight = text
        inFlightToken = token
        job = scope.launch {
            try {
                val found = fetch(text)
                if (guard.isCurrent(token)) publish(found)
            } catch (e: CancellationException) {
                guard.failed(text)
                throw e
            } catch (e: Exception) {
                guard.failed(text)
                publish(emptyList())
            }
        }
    }

    companion object { const val DEBOUNCE_MS = 220L }
}
