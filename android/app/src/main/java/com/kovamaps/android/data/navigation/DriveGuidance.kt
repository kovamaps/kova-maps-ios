package com.kovamaps.android.data.navigation

import android.location.Location
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.lanes.LaneGuidanceService
import com.kovamaps.android.data.location.elapsedMsOrNull
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.speed.SpeedLimitService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import java.util.UUID

/**
 * What a driving trip shows beside the turn instruction: the posted speed limit and the lanes
 * for the next maneuver. One per trip surface (the phone and the car each run their own trip),
 * fed the same fix navigation just used. Main thread only.
 */
class DriveGuidance(
    private val scope: CoroutineScope,
    val speed: SpeedLimitService,
    private val laneService: LaneGuidanceService,
) {
    /** The posted limit in km/h, or null when none is known for this road. */
    val speedLimitKph: StateFlow<Int?> get() = speed.speedLimitKph

    /** The lanes for one maneuver: [stepStartIndex] is that step's place on the route, so a screen can check the strip is for the turn it is showing. */
    data class LaneStrip(val routeId: String, val stepStartIndex: Int, val lanes: List<LaneGuidanceService.Lane>) {
        /** Whether this strip is for [step] of [route]: a start index alone can recur on a replacement route. */
        fun isFor(route: Route, step: com.kovamaps.android.data.model.RouteStep?) = step != null && route.id == routeId && step.startIndex == stepStartIndex
    }

    private data class Approach(val trip: String, val step: Int, val routeId: String, val stepStartIndex: Int, val visible: Boolean)

    private val approach = MutableStateFlow<Approach?>(null)

    /** The lane strip to draw now: null until the junction is close and its lanes are known. */
    val lanes: StateFlow<LaneStrip?> = combine(laneService.lanes, approach) { _, a ->
        if (a == null || !a.visible) null else laneService.lanes(a.trip, a.step)?.let { LaneStrip(a.routeId, a.stepStartIndex, it) }
    }.stateIn(scope, SharingStarted.Eagerly, null)

    private var trip: String? = null
    private var tripRoute: Route? = null
    private var outsideTolerance = 0

    /** Call on every fix of a trip, after navigation has worked out its progress. */
    fun onFix(location: Location, mode: TravelMode, route: Route, progress: NavigationEngine.Progress) {
        // Arrived, or not driving: the sign and the arrows come down and nothing more is asked.
        if (mode != TravelMode.DRIVE || progress.arrived) return end()
        if (tripRoute !== route) routeReplaced(route)
        val accuracy = if (location.hasAccuracy()) location.accuracy.toDouble() else -1.0
        val metresPerSecond = if (location.hasSpeed()) location.speed.toDouble() else -1.0
        // Navigation follows the route out to 45 m before it calls the car off it. That is too
        // generous to say which road the car is on: a fix on a frontage road 25 m from the
        // planned motorway would be given the motorway's limit and lanes. As on iOS, the route
        // is believed only inside the fix's own error radius (12 m at least, 60 at most).
        // Never beyond navigation's own limit, past which `snapped` is the raw fix, not a point on the line.
        val onRoute = !progress.offRoute &&
            progress.distanceFromRouteMeters <= minOf(matchTolerance(accuracy), NavigationEngine.OFF_ROUTE_METERS)
        val fix = SpeedLimitService.Fix(
            coordinate = if (onRoute) progress.snapped else LatLng(location.latitude, location.longitude),
            accuracy = accuracy,
            speed = metresPerSecond,
            timeMs = location.time,
            // The fix's own monotonic stamp, when it has one: the device clock may be wrong.
            elapsedMs = location.elapsedMsOrNull(),
        )
        // Which road's limit to show is judged fix by fix (above). Whether the car is still
        // driving the route at all is not: in the outer lane of a wide motorway the line down
        // the middle is easily 12 m away, and one such fix must not take the lane strip down, or
        // throw away a lane answer already asked for, just as the exit lane matters. Only three
        // fixes in a row outside the tolerance (or navigation calling the car off the route) do.
        outsideTolerance = if (onRoute) 0 else outsideTolerance + 1
        val followingRoute = !progress.offRoute && progress.distanceFromRouteMeters <= NavigationEngine.OFF_ROUTE_METERS &&
            outsideTolerance < FIXES_OUTSIDE_BEFORE_LEAVING
        if (followingRoute) {
            val from = progress.segmentIndex.coerceIn(0, (route.coordinates.size - 1).coerceAtLeast(0))
            speed.prefetch(listOf(progress.snapped) + route.coordinates.subList((from + 1).coerceAtMost(route.coordinates.size), route.coordinates.size), progress.remainingMeters)
        }
        speed.refreshIfNeeded(fix, matchedToRoute = onRoute)

        val next = progress.nextStep
        val stepIndex = if (next == null) -1 else route.steps.indexOfFirst { it === next }
        val pivot = next?.startIndex?.takeIf { it in route.coordinates.indices }
        val junction: LatLng? = pivot?.let { route.coordinates[it] }
        val distance = if (junction == null || !followingRoute) null else progress.distanceToNextManeuverMeters
        val trip = trip
        approach.value = if (trip == null || distance == null || pivot == null) null else
            Approach(trip, stepIndex, route.id, pivot, LaneGuidanceService.isVisible(distance, metresPerSecond.takeIf { it >= 0 }))
        scope.launch {
            laneService.refreshIfNeeded(
                tripId = trip,
                stepIndex = stepIndex,
                maneuver = next?.maneuver,
                maneuverCoordinate = junction,
                approachBearing = pivot?.takeIf { it > 0 }?.let { Geo.bearing(route.coordinates[it - 1], route.coordinates[it]) },
                distanceToManeuver = distance,
                route = route.coordinates,
                pivotIndex = pivot,
            )
        }
    }

    /**
     * The trip has a new route (a reroute, an added stop). Call it the moment the route is
     * installed, not at the next fix: the road table and anything still being asked described
     * the old one and must not land in between. The sign stays up; it is still the limit for the
     * road under the car.
     */
    fun routeReplaced(route: Route) {
        if (tripRoute === route) return
        if (tripRoute != null) {
            speed.invalidatePrefetch()
            // The lane lookup still out was asked about a junction of the old route: it loses
            // its claim here, so its answer is not shown and not written down.
            laneService.routeChanged()
        }
        tripRoute = route
        trip = UUID.randomUUID().toString()
        outsideTolerance = 0
        approach.value = null
    }

    /** The trip is over: the sign and the arrows come down and nothing more is asked. */
    fun end() {
        if (trip == null && tripRoute == null) return
        trip = null
        tripRoute = null
        approach.value = null
        speed.reset()
        laneService.reset()
    }

    companion object {
        /** Fixes in a row outside the tolerance before the car is taken to have left the route for lanes and prefetch. */
        const val FIXES_OUTSIDE_BEFORE_LEAVING = 3

        /** How far a fix may sit from the route and still be taken to be on it. */
        fun matchTolerance(accuracy: Double): Double = if (accuracy < 0) 12.0 else maxOf(12.0, minOf(accuracy, 60.0))
    }
}
