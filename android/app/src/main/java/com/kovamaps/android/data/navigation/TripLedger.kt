package com.kovamaps.android.data.navigation

/**
 * Who may still act on the running trip. Routes are worked out over the network, and by the time
 * a reply lands the trip may have ended, another may have started, or a newer route may be in
 * place. Every reply asks here before it touches anything. No Android types and no coroutines, so
 * the rules are tested on their own. One per trip surface; main thread only.
 */
class TripLedger {
    /** Changes with every trip that starts or ends, so a reply for an old trip is not applied to a new one. */
    var trip = 0
        private set

    /** Changes every time the trip's route (or the stops still on it) changes, so of two route replies only the one asked last is applied. */
    var routeRevision = 0
        private set

    private var rerouteRequests = 0
    private var rerouteSlot: Int? = null

    /** One request for a new route: the trip and route it was asked for, and its own number. */
    data class Reroute(val trip: Int, val revision: Int, val number: Int)

    /** A reroute is being worked out, or is waiting out its failure: the next off-route fix does not ask again. */
    val rerouting: Boolean get() = rerouteSlot != null

    /** A trip started or ended. Nothing asked before this may act after it, and no reroute is out. */
    fun tripChanged() {
        trip++
        rerouteSlot = null
    }

    /**
     * The driver asked for the trip to end (End in its notification). Whatever is still on its
     * way to starting or changing a trip may no longer do so: a route being worked out, and a
     * saved trip waiting to be resumed, which has no running trip to end and would otherwise
     * start one a moment after the driver said to stop.
     */
    fun endRequested() = tripChanged()

    /** Whether [token] (the value of [trip] when something was asked) is still this trip, with none started or ended since. */
    fun isCurrent(token: Int) = token == trip

    /** A stop was reached: a route still being worked out was asked for with that stop on it. */
    fun stopsChanged() {
        routeRevision++
    }

    /** A new route is in place. Whatever reroute was out is no longer wanted, and its slot is free. */
    fun routeInstalled() {
        routeRevision++
        rerouteSlot = null
    }

    /** Takes the reroute slot for a new request. */
    fun beginReroute(): Reroute {
        val request = Reroute(trip, routeRevision, ++rerouteRequests)
        rerouteSlot = request.number
        return request
    }

    /** Whether [request] still holds the slot: same trip, and no later request or installed route has taken it. */
    fun holds(request: Reroute) = request.trip == trip && rerouteSlot == request.number

    /** Whether [request]'s route may be installed: it holds the slot and the route it was worked out from is still the one in place. */
    fun mayInstall(request: Reroute) = holds(request) && request.revision == routeRevision

    /**
     * Frees the slot, but only for the request that holds it. Returns whether it did: an older
     * request that failed and waited must not clear a newer one's "rerouting".
     */
    fun release(request: Reroute): Boolean {
        if (!holds(request)) return false
        rerouteSlot = null
        return true
    }
}
