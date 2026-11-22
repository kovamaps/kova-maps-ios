package com.kovamaps.android.data.navigation

import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Picking a saved trip back up after the app was closed. No Android types, so the rules are
 * tested on their own.
 */
object TripResume {
    /** How long a resume waits for the device to say where it is now. */
    const val FIX_TIMEOUT_MS = 15_000L

    /**
     * Works out the route to resume with, or null when the trip is not to be resumed.
     *
     * The route starts from where the device is *now*: the first fix that [isFresh], waited
     * for up to [timeoutMs]. The location on hand when the app opens is the provider's cached
     * one, which can be minutes old and from somewhere else, and a route from there is a route
     * from the wrong place. With no fresh fix in time, nothing is resumed.
     *
     * [token] is [TripLedger.trip] as it was when the resume was decided on. If any trip has
     * started or ended since, or the driver pressed End ([TripLedger.endRequested]), while this
     * waited for the fix or for the route, the resume is dropped: theirs is the last word.
     */
    suspend fun <L : Any, R : Any> route(
        trips: TripLedger,
        token: Int,
        locations: Flow<L?>,
        isFresh: (L) -> Boolean,
        timeoutMs: Long = FIX_TIMEOUT_MS,
        compute: suspend (L) -> R?,
    ): R? {
        val here = withTimeoutOrNull(timeoutMs) { locations.first { it != null && isFresh(it) } } ?: return null
        if (!trips.isCurrent(token)) return null
        val route = compute(here) ?: return null
        return route.takeIf { trips.isCurrent(token) }
    }
}
