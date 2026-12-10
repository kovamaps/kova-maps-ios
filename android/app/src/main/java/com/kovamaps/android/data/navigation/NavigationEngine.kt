package com.kovamaps.android.data.navigation

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.RouteStep
import com.kovamaps.android.ui.common.Format

/**
 * Pure progress logic for turn-by-turn: where on the route the user is, which manoeuvre is
 * next, how far it is, whether they've left the route. No Android types, so it's unit-testable.
 */
class NavigationEngine(val route: Route) {
    private val cumulative = Geo.cumulativeDistances(route.coordinates)
    private val totalMeters = cumulative.last()

    data class Progress(
        val snapped: LatLng,
        val segmentIndex: Int,
        val distanceAlongMeters: Double,
        val remainingMeters: Double,
        val remainingSeconds: Long,
        val currentStep: RouteStep?,
        val nextStep: RouteStep?,
        val distanceToNextManeuverMeters: Double,
        val offRoute: Boolean,
        val arrived: Boolean,
        val bearing: Double,
        /** Every stop this fix reached, in route order: one fix can reach two stops that sit close together. */
        val reachedStopIndices: List<Int> = emptyList(),
        /** How far the fix itself was from the route line, in metres. */
        val distanceFromRouteMeters: Double = 0.0,
    )

    private var lastSegment = 0
    private var offRouteCount = 0
    private var reachedStops = HashSet<Int>()
    private var hasArrived = false

    /** The rider-added stops not reached yet, in order, so a reroute can keep them. */
    fun remainingStops(): List<LatLng> = route.stopIndices.mapIndexedNotNull { i, idx -> if (i in reachedStops) null else route.coordinates.getOrNull(idx) }

    /**
     * [accuracyMeters] is the fix's own error radius and [fixAgeMs] how old the fix is by its
     * own time against the clock, when known. Progress along the route is worked out from any
     * fix; saying the car is *at* a place (the destination, a stop) takes one that [placesTheCar].
     */
    fun update(location: LatLng, rawBearing: Double?, accuracyMeters: Double? = null, fixAgeMs: Long? = null): Progress {
        // Search a window ahead of where we last were, then widen if nothing is close.
        val near = Geo.project(route.coordinates, location, fromIndex = (lastSegment - 3).coerceAtLeast(0), window = 60)
        val projection = if (near == null || near.distanceMeters > OFF_ROUTE_METERS) {
            Geo.project(route.coordinates, location) ?: near
        } else near
        projection ?: return Progress(location, 0, 0.0, totalMeters, route.durationSeconds, route.steps.firstOrNull(), route.steps.getOrNull(1), 0.0, false, false, rawBearing ?: 0.0)

        val onRoute = projection.distanceMeters <= OFF_ROUTE_METERS
        offRouteCount = if (onRoute) 0 else offRouteCount + 1
        // Only move forward along the route when the fix is credible; a wild GPS point behind
        // us shouldn't rewind the instructions.
        if (onRoute) lastSegment = maxOf(lastSegment.takeIf { projection.segmentIndex < it - 3 } ?: projection.segmentIndex, projection.segmentIndex)

        val segmentStart = cumulative[projection.segmentIndex]
        val segmentLength = cumulative[projection.segmentIndex + 1] - segmentStart
        val along = segmentStart + segmentLength * projection.fraction
        val remaining = (totalMeters - along).coerceAtLeast(0.0)
        val remainingSeconds = if (totalMeters > 0) Math.round(route.durationSeconds * (remaining / totalMeters)) else 0L

        val stepIndex = currentStepIndex(projection.segmentIndex, projection.fraction)
        val current = route.steps.getOrNull(stepIndex)
        val next = route.steps.getOrNull(stepIndex + 1)
        val nextStart = next?.let { cumulative.getOrNull(it.startIndex) } ?: totalMeters
        val toManeuver = (nextStart - along).coerceAtLeast(0.0)

        // Arrival is judged from the fix itself, not only from where it lands on the line: a
        // fix on another road hundreds of metres to the side projects onto the route's end and
        // reads as "nothing left". And once arrived, the trip stays arrived.
        val nearEnd = route.coordinates.lastOrNull()?.let { Geo.distance(location, it) <= ARRIVAL_FIX_METERS } ?: false
        // As on iOS, a fix vaguer than 50 m, or one that does not say how vague it is, does not
        // say the car is there; nor does one from ten seconds ago (the provider's cached fix).
        val sure = placesTheCar(accuracyMeters, fixAgeMs)
        if (remaining < ARRIVAL_METERS && onRoute && nearEnd && sure) hasArrived = true
        val arrived = hasArrived
        // The same goes for a stop: ticking one off on a poor fix would drop it from the trip.
        // Every stop the fix reaches is reported, so the count never drifts from the route.
        val reachedNow = ArrayList<Int>()
        if (sure) route.stopIndices.forEachIndexed { i, idx ->
            if (i !in reachedStops && projection.segmentIndex >= idx - 1 && Geo.distance(location, route.coordinates[idx]) < STOP_METERS) {
                reachedStops += i
                reachedNow += i
            }
        }

        val bearing = when {
            rawBearing != null && rawBearing > 0 -> rawBearing
            projection.segmentIndex + 1 < route.coordinates.size ->
                Geo.bearing(route.coordinates[projection.segmentIndex], route.coordinates[projection.segmentIndex + 1])
            else -> 0.0
        }

        return Progress(
            snapped = if (onRoute) projection.point else location,
            segmentIndex = projection.segmentIndex,
            distanceAlongMeters = along,
            remainingMeters = remaining,
            remainingSeconds = remainingSeconds,
            currentStep = current,
            nextStep = next,
            distanceToNextManeuverMeters = toManeuver,
            offRoute = offRouteCount >= OFF_ROUTE_FIXES,
            arrived = arrived,
            bearing = bearing,
            reachedStopIndices = reachedNow,
            distanceFromRouteMeters = projection.distanceMeters,
        )
    }

    private fun currentStepIndex(segment: Int, fraction: Double): Int {
        var index = 0
        for (i in route.steps.indices) {
            val start = route.steps[i].startIndex
            if (start <= segment) index = i else break
        }
        // Standing exactly on a step boundary counts as having started the new step.
        if (fraction >= 0.999 && index + 1 < route.steps.size && route.steps[index + 1].startIndex == segment + 1) index++
        return index
    }

    /** What to say about the upcoming manoeuvre at this distance, or nothing yet. */
    fun announcement(progress: Progress, spoken: MutableSet<String>): String? {
        val next = progress.nextStep ?: return if (progress.arrived && spoken.add("arrive")) "You have arrived." else null
        val d = progress.distanceToNextManeuverMeters
        val key = "${next.startIndex}"
        val threshold = when {
            d <= 40 -> "now"
            d <= 250 -> "soon"
            d <= 800 -> "far"
            else -> return null
        }
        if (!spoken.add("$key/$threshold")) return null
        val instruction = next.instruction.replaceFirstChar { it.lowercase() }
        return when (threshold) {
            "now" -> next.instruction
            "soon" -> "In ${Format.shortDistance(d)}, $instruction"
            else -> "In ${Format.shortDistance(d)}, $instruction"
        }
    }

    companion object {
        const val OFF_ROUTE_METERS = 45.0
        const val OFF_ROUTE_FIXES = 4
        const val ARRIVAL_METERS = 25.0
        /** How near the end of the route the fix itself must be, and how sure of itself. */
        const val ARRIVAL_FIX_METERS = 40.0
        const val ARRIVAL_ACCURACY_METERS = 50.0
        const val STOP_METERS = 40.0
        /** A fix this old by its own time, or stamped this far ahead of the clock, is not about where the car is now. */
        const val FRESH_FIX_MS = 10_000L
        const val FUTURE_FIX_MS = 5_000L

        /**
         * Whether a fix is fit to say the car is at a place: its error radius known and no more
         * than 50 m, and its age known and under ten seconds. Unknown is not good enough.
         */
        fun placesTheCar(accuracyMeters: Double?, fixAgeMs: Long?): Boolean =
            accuracyMeters != null && accuracyMeters >= 0 && accuracyMeters <= ARRIVAL_ACCURACY_METERS &&
                fixAgeMs != null && fixAgeMs < FRESH_FIX_MS && fixAgeMs > -FUTURE_FIX_MS
    }
}
