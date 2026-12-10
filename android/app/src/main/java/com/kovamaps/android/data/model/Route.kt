package com.kovamaps.android.data.model

import kotlinx.serialization.Serializable

enum class TravelMode(val apiValue: String, val label: String) {
    DRIVE("DRIVE", "Drive"),
    WALK("WALK", "Walk"),
    TRANSIT("TRANSIT", "Transit"),
    BICYCLE("BICYCLE", "Bike"),
}

/** One route alternative, unified across modes so the directions UI draws them all the same way. */
data class Route(
    val id: String,
    val mode: TravelMode,
    val coordinates: List<LatLng>,
    val durationSeconds: Long,
    val staticDurationSeconds: Long,
    val distanceMeters: Int,
    val description: String,
    val steps: List<RouteStep>,
    val congestion: List<CongestionSpan>,
    val legs: List<RouteLeg>,
    val fare: String? = null,
    val warnings: List<String> = emptyList(),
) {
    val transitSteps: List<RouteStep> get() = steps.filter { it.transit != null }
    val hasTrafficDelay: Boolean get() = durationSeconds - staticDurationSeconds > 180
    /** Where each rider-added stop lands along [coordinates]. Empty for a trip with no stops. */
    val stopIndices: List<Int>
        get() = if (legs.size <= 1) emptyList() else legs.dropLast(1).map { it.endIndex }
}

data class RouteLeg(
    val durationSeconds: Long,
    val distanceMeters: Int,
    /** Index into Route.coordinates where this leg ends. */
    val endIndex: Int,
    val startAddress: String? = null,
    val endAddress: String? = null,
)

data class RouteStep(
    val instruction: String,
    val maneuver: String?,
    val distanceMeters: Int,
    val durationSeconds: Long,
    val coordinates: List<LatLng>,
    val travelMode: TravelMode,
    /** Where this step starts inside Route.coordinates. */
    val startIndex: Int,
    val transit: TransitDetails? = null,
)

data class TransitDetails(
    val lineName: String?,
    val lineShortName: String?,
    val color: String?,
    val textColor: String?,
    val vehicleType: String?,
    val headsign: String?,
    val departureStop: String?,
    val arrivalStop: String?,
    val stopCount: Int?,
    val departureTime: String?,
    val arrivalTime: String?,
    val agency: String?,
) {
    val label: String get() = lineShortName ?: lineName ?: vehicleType?.lowercase()?.replaceFirstChar { it.uppercase() } ?: "Transit"
}

enum class Congestion { NORMAL, SLOW, JAM }

/** A traffic-colored stretch of the route, as indices into Route.coordinates. */
@Serializable
data class CongestionSpan(val startIndex: Int, val endIndex: Int, val level: Congestion)
