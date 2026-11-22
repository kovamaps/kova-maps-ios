package com.kovamaps.android.data.indoor

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.ln
import kotlin.math.log2
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sqrt
import kotlin.math.tan

/**
 * Converts between the "camera distance" the indoor rules are written in (metres, as on iOS)
 * and Google Maps zoom levels.
 *
 * iOS frames a camera at distance `d` so that the map's height shows `d * 2 * tan(22.5°)`
 * metres of ground (`MapboxCameraBridge`). Google's world is 256 dp wide at zoom 0 and doubles
 * each level, so one dp covers `equator * cos(latitude) / (256 * 2^zoom)` metres. Setting the
 * two equal over a map `mapHeightDp` tall:
 *
 *     zoom = log2(equator * cos(latitude) * mapHeightDp / (256 * distance * 2 * tan(22.5°)))
 *
 * On a 760 dp tall map at New York's latitude: 220 m is zoom 18.9, 420 m is zoom 18.0 and
 * 1,400 m is zoom 16.2.
 */
object IndoorCamera {
    const val DEFAULT_MAP_HEIGHT_DP = 760.0
    private const val EQUATOR = 40_075_016.686
    private val FRAMING = 2 * tan(PI / 8)

    private fun world(latitude: Double) = EQUATOR * cos(Math.toRadians(min(abs(latitude), 85.0)))

    fun zoom(distance: Double, latitude: Double, mapHeightDp: Double = DEFAULT_MAP_HEIGHT_DP): Float {
        val ground = max(distance, 1.0) * FRAMING
        return log2(world(latitude) * max(mapHeightDp, 1.0) / (256 * ground)).coerceIn(2.0, 21.0).toFloat()
    }

    fun distance(zoom: Float, latitude: Double, mapHeightDp: Double = DEFAULT_MAP_HEIGHT_DP): Double =
        world(latitude) * max(mapHeightDp, 1.0) / (256 * 2.0.pow(zoom.toDouble()) * FRAMING)

    /** Camera distance in steps of 1.4x, so labels re-thin as you zoom without redrawing every frame. */
    fun zoomStep(distance: Double): Int = (ln(max(distance, 1.0) / 100) / ln(1.4)).roundToInt()

    fun steppedDistance(step: Int): Double = 100 * 1.4.pow(step)
}

/** Pure venue rules: which building, which floor, which places, which labels. Port of `IndoorViewModel.swift`. */
object IndoorPlanner {
    /** A venue must have this much mapped inside it to be worth switching the map into indoor mode. */
    const val MINIMUM_FEATURES = 8

    data class Venue(val footprint: IndoorFeature, val contents: List<IndoorFeature>)

    data class Labels(val badges: List<IndoorPoi>, val dots: List<IndoorPoi>)

    /**
     * How far from the camera centre a venue still counts as on screen. The search sheet covers
     * the bottom of the map, so the centre often sits above the building you're looking at.
     */
    fun venueRadius(cameraDistance: Double): Double = min(600.0, max(220.0, cameraDistance * 0.45))

    /** Select one mapped building before deriving floors or directory entries from it. */
    fun selectVenue(all: List<IndoorFeature>, center: LatLng, radius: Double): Venue? {
        val inside = all.filter { it.kind != IndoorFeature.Kind.FOOTPRINT }
        var best: Triple<Venue, Double, Double>? = null
        for (footprint in all) {
            if (footprint.kind != IndoorFeature.Kind.FOOTPRINT || footprint.coordinates.size < 4) continue
            val ring = footprint.coordinates
            val box = Geo.bounds(ring) ?: continue
            val contents = inside.filter { feature ->
                val c = feature.centroid
                c.latitude >= box.first.latitude && c.latitude <= box.second.latitude &&
                    c.longitude >= box.first.longitude && c.longitude <= box.second.longitude && contains(ring, c)
            }
            if (contents.size < MINIMUM_FEATURES) continue
            val distance = if (contains(ring, center)) 0.0 else boundaryDistance(ring, center)
            if (distance > radius) continue
            // Nearest wins; ties (two buildings both under the camera) go to the smaller one.
            val size = area(ring)
            val current = best
            if (current == null || distance < current.second || (distance == current.second && size < current.third)) {
                best = Triple(Venue(footprint, contents), distance, size)
            }
        }
        return best?.first
    }

    /** Metres from [point] to the nearest edge of [ring], on a local flat plane. */
    fun boundaryDistance(ring: List<LatLng>, point: LatLng): Double {
        if (ring.isEmpty()) return Double.MAX_VALUE
        val metresLat = 111_320.0
        val metresLon = 111_320.0 * cos(Math.toRadians(point.latitude))
        var best = Double.MAX_VALUE
        for (i in ring.indices) {
            val a = ring[i]
            val b = ring[(i + 1) % ring.size]
            val ax = (a.longitude - point.longitude) * metresLon
            val ay = (a.latitude - point.latitude) * metresLat
            val dx = (b.longitude - a.longitude) * metresLon
            val dy = (b.latitude - a.latitude) * metresLat
            val t = ((-ax * dx - ay * dy) / max(dx * dx + dy * dy, 0.000001)).coerceIn(0.0, 1.0)
            val x = ax + t * dx
            val y = ay + t * dy
            best = min(best, sqrt(x * x + y * y))
        }
        return best
    }

    /**
     * The floor to open on: the one with the most mapped content. Areas count double, while
     * gates, walls and stairs still make a floor useful when a venue has no room polygons.
     * Ties go to the floor nearest the ground.
     */
    fun defaultLevel(features: List<IndoorFeature>): Double? {
        val counts = HashMap<Double, Int>()
        for (feature in features) {
            if (feature.kind == IndoorFeature.Kind.FOOTPRINT) continue
            for (level in feature.levels) counts[level] = (counts[level] ?: 0) + if (feature.isArea) 2 else 1
        }
        return counts.keys.maxWithOrNull(
            compareBy<Double> { counts[it] ?: 0 }.thenByDescending { abs(it) }.thenByDescending { it },
        )
    }

    /** Even-odd ray cast; fine at building scale where the earth is flat. */
    fun contains(ring: List<LatLng>, point: LatLng): Boolean {
        var inside = false
        var j = ring.size - 1
        for (i in ring.indices) {
            val a = ring[i]
            val b = ring[j]
            if ((a.latitude > point.latitude) != (b.latitude > point.latitude) &&
                point.longitude < (b.longitude - a.longitude) * (point.latitude - a.latitude) / (b.latitude - a.latitude) + a.longitude
            ) inside = !inside
            j = i
        }
        return inside
    }

    /** Square metres, near enough for comparing buildings with each other. */
    fun area(ring: List<LatLng>): Double {
        if (ring.size <= 2) return 0.0
        val metresLat = 111_320.0
        val metresLon = 111_320.0 * cos(Math.toRadians(ring[0].latitude))
        var sum = 0.0
        for (i in ring.indices) {
            val a = ring[i]
            val b = ring[(i + 1) % ring.size]
            sum += (a.longitude * metresLon) * (b.latitude * metresLat) - (b.longitude * metresLon) * (a.latitude * metresLat)
        }
        return abs(sum) / 2
    }

    /**
     * The square searched for a listed venue's places: the venue's own circle, kept between a
     * small plaza and a large park.
     */
    fun venueSearchArea(venue: KnownVenue): Pair<LatLng, List<LatLng>> =
        venue.center to square(venue.center, min(max(venue.radius, 150.0), 800.0))

    fun square(center: LatLng, halfSide: Double): List<LatLng> {
        val dLat = halfSide / 111_320
        val dLon = halfSide / (111_320 * cos(Math.toRadians(center.latitude)))
        return listOf(-1 to -1, -1 to 1, 1 to 1, 1 to -1, -1 to -1).map {
            LatLng(center.latitude + it.first * dLat, center.longitude + it.second * dLon)
        }
    }

    // region Places

    /** The named places OpenStreetMap has inside the venue; these are the ones that know their floor. */
    fun osmPlaces(mapped: List<IndoorFeature>): List<IndoorPoi> = mapped.mapNotNull { feature ->
        val isPoint = feature.coordinates.size == 1
        val placeKind = feature.kind == IndoorFeature.Kind.GATE || feature.kind == IndoorFeature.Kind.SHOP || feature.kind == IndoorFeature.Kind.AMENITY
        if (!isPoint && !placeKind) return@mapNotNull null
        val name = feature.name?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
        if (!isPoint && !feature.isArea) return@mapNotNull null
        IndoorPoi(
            id = "osm:${feature.id}",
            name = name,
            category = IndoorPoi.category(feature.kind, feature.subtype),
            level = feature.levels.firstOrNull(),
            coordinate = feature.centroid,
            additionalLevels = feature.levels,
            hint = feature.subtype,
        )
    }

    /**
     * OpenStreetMap places carry floors; searched places ([external], from Google on Android)
     * carry better names and coverage but no floor. A searched place takes the floor of an
     * OpenStreetMap place with the same name within 60 m, and that duplicate is dropped. With
     * no twin it takes, in order: the floor its address states, the smallest room around it,
     * the nearest mapped place within 25 m, the venue's main floor.
     */
    fun mergePlaces(mapped: List<IndoorFeature>, external: List<IndoorPoi>, mainLevel: Double?): List<IndoorPoi> {
        val venueLevels = mapped.flatMap { it.levels }.distinct().sorted()
        val osm = osmPlaces(mapped)
        val matched = HashSet<String>()
        val merged = ArrayList<IndoorPoi>()
        for (place in external) {
            val twin = osm.firstOrNull { sameName(it.name, place.name) && Geo.distance(it.coordinate, place.coordinate) < 60 }
            if (twin != null) matched.add(twin.id)
            val floors = twin?.floors
                ?: place.statedFloor?.let { listOf(StatedFloor.level(it, venueLevels)) }
                ?: floorsAt(place.coordinate, mapped, osm, mainLevel)
            merged.add(place.copy(level = floors.firstOrNull(), additionalLevels = floors, hint = place.hint ?: twin?.hint))
        }
        merged.addAll(osm.filter { it.id !in matched })
        return merged
    }

    /**
     * Floors for a place with no floor of its own: the smallest room around it, else the nearest
     * place within a shopfront's width, else the venue's main floor.
     */
    fun floorsAt(coordinate: LatLng, mapped: List<IndoorFeature>, osm: List<IndoorPoi>, mainLevel: Double?): List<Double> {
        val room = mapped
            .filter {
                it.isArea && it.kind != IndoorFeature.Kind.FOOTPRINT && it.kind != IndoorFeature.Kind.CORRIDOR &&
                    it.kind != IndoorFeature.Kind.AREA && it.levels.isNotEmpty() && contains(it.coordinates, coordinate)
            }
            .minByOrNull { area(it.coordinates) }
        if (room != null) return room.levels
        val nearest = osm.filter { it.floors.isNotEmpty() }.minByOrNull { Geo.distance(it.coordinate, coordinate) }
        if (nearest != null && Geo.distance(nearest.coordinate, coordinate) < 25) return nearest.floors
        return listOfNotNull(mainLevel)
    }

    fun sameName(a: String, b: String): Boolean {
        val x = a.lowercase().filter { it.isLetterOrDigit() }
        val y = b.lowercase().filter { it.isLetterOrDigit() }
        return x.isNotEmpty() && y.isNotEmpty() && x == y
    }

    /**
     * The venue's own name, in order of how reliably it names the building rather than something
     * inside or beside it: the outline holding most of the floor plan, then a searched station
     * or terminal place, then the largest named indoor area.
     */
    fun venueName(external: List<IndoorPoi>, osm: List<IndoorFeature>, near: LatLng?): String? {
        fun distance(c: LatLng) = if (near == null) 0.0 else Geo.distance(c, near)
        // Around the World Trade Center a dozen station outlines overlap: the nearest is a
        // doorway (Dey Street), the biggest is the next station over (Chambers Street), and the
        // one holding the shops is the Oculus.
        val footprints = osm.filter { it.kind == IndoorFeature.Kind.FOOTPRINT && it.name != null && distance(it.centroid) < 350 }
        val inside = osm.filter { it.kind != IndoorFeature.Kind.FOOTPRINT && distance(it.centroid) < 350 }
        val scored = footprints.map { footprint -> footprint to inside.count { contains(footprint.coordinates, it.centroid) } }
            .filter { it.second > 0 }
        // Most contents wins; between equals, the smaller building.
        scored.maxWithOrNull(compareBy<Pair<IndoorFeature, Int>> { it.second }.thenByDescending { area(it.first.coordinates) })
            ?.let { return it.first.name }
        external.filter { it.category == IndoorPoi.Category.TRANSIT && !it.name.lowercase().contains("stop") && distance(it.coordinate) < 400 }
            .minByOrNull { distance(it.coordinate) }?.let { return it.name }
        return osm.filter { it.isArea && it.name != null }.maxByOrNull { it.coordinates.size }?.name
    }

    // endregion

    // region Labels

    private val quiet = setOf(IndoorPoi.Category.SERVICE, IndoorPoi.Category.OTHER, IndoorPoi.Category.RESTROOM, IndoorPoi.Category.INFO)

    /** Camera distance under which escalators, restrooms and information points appear. */
    const val SERVICES_DISTANCE = 320.0

    /**
     * Places on [level]. Escalators, check-in desks and the like only appear once you're close;
     * from further out they're a grey speckle over the shops people are looking for.
     */
    fun visiblePlaces(pois: List<IndoorPoi>, level: Double, cameraDistance: Double): List<IndoorPoi> {
        val showsServices = cameraDistance < SERVICES_DISTANCE
        return pois.filter { it.floors.contains(level) && (showsServices || it.category !in quiet) }
    }

    /**
     * Which places get an icon and a name, and which are just a dot. The floor is cut into
     * squares about one label wide at this zoom and each square names one place; gates always
     * show.
     */
    fun declutter(pois: List<IndoorPoi>, cameraDistance: Double): Labels {
        // A label is about 90 dp wide; on a phone the screen spans roughly the camera distance in metres.
        val cellWidth = max(6.0, cameraDistance * 0.2)
        val cellHeight = cellWidth * 0.4
        val taken = HashSet<Long>()
        val badges = ArrayList<IndoorPoi>()
        val dots = ArrayList<IndoorPoi>()
        // Shops and food first: they're what people browse a terminal for. The sort is stable.
        for (poi in pois.sortedBy { priority(it) }) {
            if (poi.category == IndoorPoi.Category.GATE) { badges.add(poi); continue }
            val (x, y) = planeMetres(poi.coordinate)
            val column = floor(x / cellWidth).toLong()
            val row = floor(y / cellHeight).toLong()
            if ((poi.isProminent || cameraDistance < 160) && taken.add(row * 4_000_003L + column)) badges.add(poi) else dots.add(poi)
        }
        return Labels(badges, dots)
    }

    private fun priority(poi: IndoorPoi): Int = when (poi.category) {
        IndoorPoi.Category.FOOD, IndoorPoi.Category.SHOP, IndoorPoi.Category.ATTRACTION -> if (poi.isProminent) 0 else 2
        IndoorPoi.Category.TRANSIT -> 1
        IndoorPoi.Category.RESTROOM, IndoorPoi.Category.INFO -> 3
        else -> 4
    }

    /**
     * Web Mercator position scaled to true metres at the point's own latitude: the same plane
     * iOS gets from `MKMapPoint` divided by `MKMapPointsPerMeterAtLatitude`.
     */
    private fun planeMetres(c: LatLng): Pair<Double, Double> {
        val radius = 6_378_137.0
        val lat = Math.toRadians(c.latitude.coerceIn(-85.0, 85.0))
        val scale = radius * cos(lat)
        val x = Math.toRadians(c.longitude + 180) * scale
        val y = (PI - ln(tan(PI / 4 + lat / 2))) * scale
        return x to y
    }

    // endregion
}
