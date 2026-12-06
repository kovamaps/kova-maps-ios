package com.kovamaps.android.data.routes

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.geo.Polyline
import com.kovamaps.android.data.model.Congestion
import com.kovamaps.android.data.model.CongestionSpan
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.RouteLeg
import com.kovamaps.android.data.model.RouteStep
import com.kovamaps.android.data.model.TransitDetails
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.net.GoogleProxy
import com.kovamaps.android.data.net.GoogleProxyException
import com.kovamaps.android.data.net.Http
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import java.time.Instant
import java.util.Locale
import java.util.UUID

class RoutesNotConfigured : Exception("Google Routes is not configured (SUPABASE_URL / SUPABASE_ANON_KEY)."), com.kovamaps.android.data.net.ShownToPerson

/**
 * Google Routes API v2 for every mode. iOS splits this between MapKit (drive/walk) and Google
 * (transit/bike); on Android Google is the natural choice for all four and the traffic-on-
 * polyline data gives the route line the same coloured congestion stretches. Called through
 * Kova's Google proxy ([GoogleProxy]); the app holds no Routes key.
 */
class RoutesService(private val http: Http, private val proxy: GoogleProxy) {
    val isConfigured: Boolean get() = proxy.isConfigured

    suspend fun compute(
        origin: LatLng,
        destination: LatLng,
        mode: TravelMode,
        intermediates: List<LatLng> = emptyList(),
        departureTime: Instant? = null,
        arrivalTime: Instant? = null,
        alternatives: Boolean = true,
        avoidTolls: Boolean = false,
        avoidHighways: Boolean = false,
        avoidFerries: Boolean = false,
    ): List<Route> {
        if (!isConfigured) throw RoutesNotConfigured()
        require(intermediates.size <= MAX_STOPS) { "A route can have at most $MAX_STOPS stops." }
        fun body(liveTraffic: Boolean) = buildJsonObject {
            putJsonObject("origin") { putLatLng(origin) }
            putJsonObject("destination") { putLatLng(destination) }
            if (intermediates.isNotEmpty()) {
                putJsonArray("intermediates") {
                    intermediates.forEach { add(buildJsonObject { putLatLng(it) }) }
                }
            }
            put("travelMode", mode.apiValue)
            put("fieldMask", FIELD_MASK)
            put("computeAlternativeRoutes", alternatives && intermediates.isEmpty())
            GoogleProxy.languageCode()?.let { put("languageCode", it) }
            put("units", if (com.kovamaps.android.ui.common.Format.usesMetric()) "METRIC" else "IMPERIAL")
            if ((mode == TravelMode.DRIVE) && (avoidTolls || avoidHighways || avoidFerries)) {
                putJsonObject("routeModifiers") {
                    put("avoidTolls", avoidTolls); put("avoidHighways", avoidHighways); put("avoidFerries", avoidFerries)
                }
            }
            when (mode) {
                TravelMode.DRIVE -> {
                    if (liveTraffic) {
                        put("routingPreference", "TRAFFIC_AWARE_OPTIMAL")
                        put("extraComputations", buildJsonArray { add(JsonPrimitive("TRAFFIC_ON_POLYLINE")) })
                    } else {
                        put("routingPreference", "TRAFFIC_UNAWARE")
                    }
                    departureTime?.let { put("departureTime", it.toString()) }
                }
                TravelMode.TRANSIT -> {
                    // One or the other: an arrival time wins.
                    if (arrivalTime != null) put("arrivalTime", arrivalTime.toString())
                    else departureTime?.let { put("departureTime", it.toString()) }
                    putJsonObject("transitPreferences") { put("routingPreference", "FEWER_TRANSFERS") }
                }
                else -> {}
            }
        }
        val text = try {
            proxy.post("routes", body(liveTraffic = true))
        } catch (e: GoogleProxyException) {
            // Signed out, and this network's share of live-traffic routes is spent for today:
            // a route without live traffic is not on that allowance, and a driver off route
            // still gets one.
            if (mode != TravelMode.DRIVE || e.limit != "anonx") throw e
            // Avoiding tolls, highways or ferries is billed on the same spent allowance, so a
            // retry would fail too; the setting is not dropped behind the driver's back.
            if (avoidTolls || avoidHighways || avoidFerries) {
                throw GoogleProxyException(e.code, e.body, AVOIDANCE_UNAVAILABLE, e.limit, e.signInRequired)
            }
            proxy.post("routes", body(liveTraffic = false))
        }
        val built = parse(text, mode)
        // Google lists transit by its own preference; riders want the soonest arrival first.
        return if (mode == TravelMode.TRANSIT) built.sortedBy { it.durationSeconds } else built
    }

    /** A computeRoutes reply as routes, in the order Google gave them. */
    internal fun parse(text: String, mode: TravelMode): List<Route> =
        http.json.decodeFromString<ComputeRoutesResponse>(text).routes.orEmpty().mapNotNull { it.toRoute(mode) }

    private fun kotlinx.serialization.json.JsonObjectBuilder.putLatLng(p: LatLng) {
        putJsonObject("location") {
            putJsonObject("latLng") { put("latitude", p.latitude); put("longitude", p.longitude) }
        }
    }

    private fun usesMetric(): Boolean {
        val country = Locale.getDefault().country
        return country !in setOf("US", "LR", "MM")
    }

    // MARK: - Response → model

    private fun ApiRoute.toRoute(mode: TravelMode): Route? {
        val legsIn = legs.orEmpty()
        val coordinates = ArrayList<LatLng>()
        val steps = ArrayList<RouteStep>()
        val legs = ArrayList<RouteLeg>()
        for (leg in legsIn) {
            for (step in leg.steps.orEmpty()) {
                val pts = step.polyline?.encodedPolyline?.let(Polyline::decode).orEmpty()
                // A step's first point is the previous step's last, and is appended only once: the
                // step starts at that shared point (where its maneuver happens), not the one after it.
                val sharesEndpoint = coordinates.isNotEmpty() && pts.isNotEmpty() && Geo.approxEqual(coordinates.last(), pts.first())
                val startIndex = if (sharesEndpoint) coordinates.size - 1 else coordinates.size
                appendPoints(coordinates, pts)
                val stepMode = step.travelMode?.let { m -> TravelMode.entries.firstOrNull { it.apiValue == m } } ?: mode
                steps += RouteStep(
                    instruction = step.navigationInstruction?.instructions
                        ?: step.transitDetails?.let { "Take ${it.transitLine?.nameShort ?: it.transitLine?.name ?: "transit"} toward ${it.headsign ?: it.stopDetails?.arrivalStop?.name ?: ""}".trim() }
                        ?: if (stepMode == TravelMode.WALK) "Walk" else "Continue",
                    maneuver = step.navigationInstruction?.maneuver,
                    distanceMeters = step.distanceMeters ?: 0,
                    durationSeconds = parseDuration(step.staticDuration),
                    coordinates = pts,
                    travelMode = stepMode,
                    startIndex = startIndex,
                    transit = step.transitDetails?.toModel(),
                )
            }
            if (leg.steps.isNullOrEmpty()) {
                appendPoints(coordinates, leg.polyline?.encodedPolyline?.let(Polyline::decode).orEmpty())
            }
            legs += RouteLeg(
                durationSeconds = parseDuration(leg.duration),
                distanceMeters = leg.distanceMeters ?: 0,
                endIndex = (coordinates.size - 1).coerceAtLeast(0),
                startAddress = leg.startLocation?.let { null },
                endAddress = null,
            )
        }
        if (coordinates.size < 2) {
            // No per-step geometry: fall back to the whole-route polyline.
            coordinates.clear()
            coordinates += polyline?.encodedPolyline?.let(Polyline::decode).orEmpty()
            if (coordinates.size < 2) return null
        }
        val congestion = travelAdvisory?.speedReadingIntervals.orEmpty().mapNotNull { interval ->
            val level = when (interval.speed) {
                "SLOW" -> Congestion.SLOW
                "TRAFFIC_JAM" -> Congestion.JAM
                else -> return@mapNotNull null
            }
            val start = interval.startPolylinePointIndex ?: 0
            val end = interval.endPolylinePointIndex ?: return@mapNotNull null
            // Speed intervals index the whole-route polyline. The route is drawn from step
            // polylines, which match the whole-route one vertex for vertex except at step joins,
            // so a tolerant remap by nearest vertex keeps the colours on the right stretch.
            val whole = polyline?.encodedPolyline?.let(Polyline::decode).orEmpty()
            if (whole.isEmpty() || whole.size == coordinates.size) {
                CongestionSpan(start.coerceIn(0, coordinates.size - 1), end.coerceIn(0, coordinates.size - 1), level)
            } else {
                val s = nearestIndex(coordinates, whole.getOrNull(start) ?: return@mapNotNull null)
                val e = nearestIndex(coordinates, whole.getOrNull(end) ?: return@mapNotNull null)
                if (e > s) CongestionSpan(s, e, level) else null
            }
        }
        val fare = travelAdvisory?.transitFare?.let { f ->
            val units = f.units?.toLongOrNull() ?: 0L
            val nanos = f.nanos ?: 0
            val amount = units + nanos / 1_000_000_000.0
            if (amount > 0) java.text.NumberFormat.getCurrencyInstance().apply {
                runCatching { currency = java.util.Currency.getInstance(f.currencyCode ?: "USD") }
            }.format(amount) else null
        }
        return Route(
            id = UUID.randomUUID().toString(),
            mode = mode,
            coordinates = coordinates,
            durationSeconds = parseDuration(duration),
            staticDurationSeconds = parseDuration(staticDuration).takeIf { it > 0 } ?: parseDuration(duration),
            distanceMeters = distanceMeters ?: 0,
            description = description ?: routeLabels?.firstOrNull()?.lowercase()?.replace('_', ' ') ?: "",
            steps = steps,
            congestion = congestion,
            legs = legs,
            fare = fare,
            warnings = warnings.orEmpty(),
        )
    }

    private fun appendPoints(into: ArrayList<LatLng>, pts: List<LatLng>) {
        for (p in pts) {
            if (into.isNotEmpty() && Geo.approxEqual(into.last(), p)) continue
            into += p
        }
    }

    private fun nearestIndex(path: List<LatLng>, p: LatLng): Int {
        var best = 0
        var bestD = Double.MAX_VALUE
        for (i in path.indices) {
            val d = Geo.distance(path[i], p)
            if (d < bestD) { bestD = d; best = i }
        }
        return best
    }

    private fun ApiTransitDetails.toModel() = TransitDetails(
        lineName = transitLine?.name,
        lineShortName = transitLine?.nameShort,
        color = transitLine?.color,
        textColor = transitLine?.textColor,
        vehicleType = transitLine?.vehicle?.type,
        headsign = headsign,
        departureStop = stopDetails?.departureStop?.name,
        arrivalStop = stopDetails?.arrivalStop?.name,
        stopCount = stopCount,
        departureTime = stopDetails?.departureTime,
        arrivalTime = stopDetails?.arrivalTime,
        agency = transitLine?.agencies?.firstOrNull()?.name,
    )

    @Serializable private data class ComputeRoutesResponse(val routes: List<ApiRoute>? = null)

    @Serializable
    private data class ApiRoute(
        val duration: String? = null,
        val staticDuration: String? = null,
        val distanceMeters: Int? = null,
        val description: String? = null,
        val routeLabels: List<String>? = null,
        val warnings: List<String>? = null,
        val polyline: ApiPolyline? = null,
        val legs: List<ApiLeg>? = null,
        val travelAdvisory: ApiAdvisory? = null,
    )

    @Serializable private data class ApiPolyline(val encodedPolyline: String? = null)

    @Serializable
    private data class ApiLeg(
        val duration: String? = null,
        val distanceMeters: Int? = null,
        val polyline: ApiPolyline? = null,
        val steps: List<ApiStep>? = null,
        val startLocation: ApiLocation? = null,
    )

    @Serializable private data class ApiLocation(val latLng: LatLng? = null)

    @Serializable
    private data class ApiStep(
        val distanceMeters: Int? = null,
        val staticDuration: String? = null,
        val polyline: ApiPolyline? = null,
        val navigationInstruction: ApiInstruction? = null,
        val travelMode: String? = null,
        val transitDetails: ApiTransitDetails? = null,
    )

    @Serializable private data class ApiInstruction(val maneuver: String? = null, val instructions: String? = null)

    @Serializable
    private data class ApiTransitDetails(
        val stopDetails: ApiStopDetails? = null,
        val headsign: String? = null,
        val transitLine: ApiTransitLine? = null,
        val stopCount: Int? = null,
    )

    @Serializable
    private data class ApiStopDetails(
        val arrivalStop: ApiStop? = null,
        val departureStop: ApiStop? = null,
        val arrivalTime: String? = null,
        val departureTime: String? = null,
    )

    @Serializable private data class ApiStop(val name: String? = null, val location: ApiLocation? = null)

    @Serializable
    private data class ApiTransitLine(
        val name: String? = null,
        val nameShort: String? = null,
        val color: String? = null,
        val textColor: String? = null,
        val vehicle: ApiVehicle? = null,
        val agencies: List<ApiAgency>? = null,
    )

    @Serializable private data class ApiVehicle(val type: String? = null)
    @Serializable private data class ApiAgency(val name: String? = null)

    @Serializable
    private data class ApiAdvisory(
        val speedReadingIntervals: List<ApiSpeedInterval>? = null,
        val transitFare: ApiMoney? = null,
    )

    @Serializable
    private data class ApiSpeedInterval(
        val startPolylinePointIndex: Int? = null,
        val endPolylinePointIndex: Int? = null,
        val speed: String? = null,
    )

    @Serializable private data class ApiMoney(val currencyCode: String? = null, val units: String? = null, val nanos: Int? = null)

    companion object {
        const val AVOIDANCE_UNAVAILABLE = "Routes that avoid tolls, highways or ferries need an account once today's free lookups are used. Sign in, or turn the avoid settings off."
        /** The proxy takes at most 10 intermediate stops. */
        const val MAX_STOPS = 10
        private val FIELD_MASK = listOf(
            "routes.duration", "routes.staticDuration", "routes.distanceMeters", "routes.description",
            "routes.routeLabels", "routes.warnings", "routes.polyline.encodedPolyline",
            "routes.legs.duration", "routes.legs.distanceMeters", "routes.legs.polyline.encodedPolyline",
            "routes.legs.steps.distanceMeters", "routes.legs.steps.staticDuration",
            "routes.legs.steps.polyline.encodedPolyline", "routes.legs.steps.navigationInstruction",
            "routes.legs.steps.travelMode", "routes.legs.steps.transitDetails",
            "routes.travelAdvisory.speedReadingIntervals", "routes.travelAdvisory.transitFare",
        ).joinToString(",")

        /** "1234s" → 1234. */
        fun parseDuration(value: String?): Long =
            value?.trimEnd('s')?.toDoubleOrNull()?.toLong() ?: 0L
    }
}
