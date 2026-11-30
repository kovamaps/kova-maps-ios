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
    /** The token [asked] was given. */
    private var askedToken = 0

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
        // Each question its own token: a newer one supersedes it, and its cleanup can't touch
        // a later question about the same text.
        generation++
        asked = text
        askedToken = generation
        return generation
    }

    /**
     * The question asked under [token] failed or was abandoned: the same text may be asked again.
     * Only that question: a newer one for the same text keeps its place.
     */
    @Synchronized fun failed(text: String, token: Int) { if (asked == text && askedToken == token) asked = null }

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
    /** The last request: its text, the token its reply is checked against, its job, and its reply once it came. */
    private class Pending<S>(val text: String, var token: Int) {
        lateinit var job: Job
        var result: List<S>? = null
    }
    private var pending: Pending<S>? = null

    @OptIn(FlowPreview::class)
    fun start(queries: Flow<String>): Job = scope.launch {
        queries.debounce(debounceMs).collect { text -> onText(text) }
    }

    private fun onText(text: String) {
        val p = pending
        if (p != null && p.text == text && (p.job.isActive || p.result != null)) {
            // The last request was for this very text: never asked again (that pays twice).
            // Still on its way with its reply wanted: leave it.
            if (p.job.isActive && guard.isCurrent(p.token)) return
            val token = guard.begin(text) ?: run { p.job.cancel(); pending = null; publish(emptyList()); return }
            if (token == AutocompleteGuard.SHOWING) return
            // Its reply would have been dropped (the box was answered another way since): a fresh
            // token lets the same, already paid-for reply show, now or when it lands.
            p.token = token
            p.result?.let(publish)
            return
        }
        p?.job?.cancel()
        pending = null
        val token = guard.begin(text) ?: run { publish(emptyList()); return }
        if (token == AutocompleteGuard.SHOWING) return
        val next = Pending<S>(text, token)
        pending = next
        next.job = scope.launch {
            try {
                val found = fetch(text)
                next.result = found
                if (guard.isCurrent(next.token)) publish(found)
            } catch (e: CancellationException) {
                guard.failed(text, next.token)
                throw e
            } catch (e: Exception) {
                guard.failed(text, next.token)
                publish(emptyList())
            }
        }
    }

    companion object { const val DEBOUNCE_MS = 220L }
}
