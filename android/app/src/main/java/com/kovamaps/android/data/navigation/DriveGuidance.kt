package com.kovamaps.android.data.navigation

import android.location.Location
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.lanes.LaneGuidanceService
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

    private data class Approach(val trip: String, val step: Int, val visible: Boolean)

    private val approach = MutableStateFlow<Approach?>(null)

    /** The lane strip to draw now: empty until the junction is close and its lanes are known. */
    val lanes: StateFlow<List<LaneGuidanceService.Lane>> = combine(laneService.lanes, approach) { _, a ->
        if (a == null || !a.visible) emptyList() else laneService.lanes(a.trip, a.step) ?: emptyList()
    }.stateIn(scope, SharingStarted.Eagerly, emptyList())

    private var trip: String? = null
    private var tripRoute: Route? = null

    /** Call on every fix of a trip, after navigation has worked out its progress. */
    fun onFix(location: Location, mode: TravelMode, route: Route, progress: NavigationEngine.Progress) {
        if (mode != TravelMode.DRIVE) return end()
        if (tripRoute !== route) {
            // A new route (a new trip, a reroute, an added stop): the road table described the
            // old one. The sign stays up; it is still the limit for the road under the car.
            if (tripRoute != null) speed.invalidatePrefetch()
            tripRoute = route
            trip = UUID.randomUUID().toString()
        }
        if (progress.arrived) {
            approach.value = null
            return
        }
        val metresPerSecond = if (location.hasSpeed()) location.speed.toDouble() else -1.0
        val fix = SpeedLimitService.Fix(
            // The point on the route while the car is on it: that is the line the road table was built along.
            coordinate = progress.snapped,
            accuracy = if (location.hasAccuracy()) location.accuracy.toDouble() else -1.0,
            speed = metresPerSecond,
            timeMs = location.time,
        )
        if (!progress.offRoute) {
            val from = progress.segmentIndex.coerceIn(0, (route.coordinates.size - 1).coerceAtLeast(0))
            speed.prefetch(route.coordinates.subList(from, route.coordinates.size), progress.remainingMeters)
        }
        speed.refreshIfNeeded(fix)

        val next = progress.nextStep
        val stepIndex = if (next == null) -1 else route.steps.indexOfFirst { it === next }
        val pivot = next?.startIndex?.takeIf { it in route.coordinates.indices }
        val junction: LatLng? = pivot?.let { route.coordinates[it] }
        val distance = if (junction == null || progress.offRoute) null else progress.distanceToNextManeuverMeters
        val trip = trip
        approach.value = if (trip == null || distance == null) null else
            Approach(trip, stepIndex, LaneGuidanceService.isVisible(distance, metresPerSecond.takeIf { it >= 0 }))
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

    /** The trip is over: the sign and the arrows come down and nothing more is asked. */
    fun end() {
        if (trip == null && tripRoute == null) return
        trip = null
        tripRoute = null
        approach.value = null
        speed.reset()
        laneService.reset()
    }
}
