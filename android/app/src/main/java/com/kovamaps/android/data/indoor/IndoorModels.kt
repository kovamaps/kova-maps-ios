package com.kovamaps.android.data.indoor

import com.kovamaps.android.data.model.LatLng
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.math.BigDecimal
import java.math.MathContext
import java.util.Locale
import kotlin.math.abs
import kotlin.math.floor

/**
 * One drawable thing inside a building (a shop, a corridor, a wall, a staircase) taken from
 * OpenStreetMap's indoor tagging. Port of `IndoorMap.swift`.
 */
data class IndoorFeature(
    val id: Long,
    val kind: Kind,
    val name: String?,
    /** Every floor this feature appears on; a staircase or an atrium often spans several. */
    val levels: List<Double>,
    val coordinates: List<LatLng>,
    /** Closed rings are filled; open ones (walls, steps) are only stroked. */
    val isArea: Boolean,
    /** The OSM `shop` / `amenity` value, used to pick a point's icon and colour. */
    val subtype: String? = null,
    /** A footprint tagged `aeroway=terminal`: how Android tells an airport from a station. */
    val isTerminal: Boolean = false,
    /** The kind of OpenStreetMap element [id] belongs to: node 5 and way 5 are different things. */
    val type: Type = Type.WAY,
    /** Which closed ring of a relation's outline this is; 0 for everything else. */
    val ring: Int = 0,
) {
    enum class Type { NODE, WAY, RELATION }

    /**
     * What makes a feature itself. OpenStreetMap numbers nodes, ways and relations separately,
     * so the number alone is not an identity, and a relation can give several rings.
     */
    data class Key(val type: Type, val id: Long, val ring: Int = 0) {
        override fun toString(): String = type.name.lowercase() + "/" + id + if (ring > 0) "/$ring" else ""
    }

    val key: Key get() = Key(type, id, ring)

    enum class Kind {
        ROOM, CORRIDOR, AREA, SHOP, AMENITY, GATE, STAIRS, WALL,
        /** The terminal or station building itself, drawn under every floor as the venue's base. */
        FOOTPRINT,
    }

    val centroid: LatLng = if (coordinates.isEmpty()) LatLng(0.0, 0.0) else LatLng(
        coordinates.sumOf { it.latitude } / coordinates.size,
        coordinates.sumOf { it.longitude } / coordinates.size,
    )
}

/** A floor, as the floor button shows it. */
data class IndoorLevel(val value: Double) {
    /** "B1" below ground, otherwise the number. */
    val label: String
        get() {
            if (value < 0) {
                val magnitude = abs(value)
                return if (magnitude == floor(magnitude)) "B${magnitude.toLong()}" else "B" + general(magnitude)
            }
            if (value == floor(value)) return value.toLong().toString()
            return String.format(Locale.US, "%.1f", value)
        }

    companion object {
        /** C's `%g`: six significant digits, no trailing zeros. Java's `%g` keeps the zeros. */
        internal fun general(value: Double): String =
            BigDecimal.valueOf(value).round(MathContext(6)).stripTrailingZeros().toPlainString()
    }
}

object IndoorParsing {
    private val number = Regex("""[+-]?(\d+(\.\d*)?|\.\d+)""")
    private val integer = Regex("""[+-]?\d+""")

    /** Swift's `Double(String)` for the forms floors use; never NaN or infinite, never -0. */
    private fun double(text: String): Double? =
        if (number.matches(text)) text.toDoubleOrNull()?.takeIf { it.isFinite() }?.let { it + 0.0 } else null

    /** OSM's `level` tag is a free-form string: "1", "-1", "0;1", "1-3", "0.5". */
    fun levels(raw: String?): List<Double> {
        if (raw == null) return emptyList()
        val result = HashSet<Double>()
        // Some mappers list floors with commas ("0,1,2" for a three-storey department store).
        // A comma is a decimal point only in the one form floors really use: "0,5".
        val commaParts = raw.split(",").filter { it.isNotEmpty() }.map { it.trim() }
        val isCommaList = !raw.contains(";") && commaParts.size >= 2 &&
            commaParts.all { integer.matches(it) } && !(commaParts.size == 2 && commaParts[1] == "5")
        for (part in raw.split(if (isCommaList) "," else ";")) {
            val text = part.trim().replace(",", ".")
            if (text.isEmpty()) continue
            val value = double(text)
            if (value != null) {
                result.add(value)
            } else {
                val range = parseRange(text) ?: continue
                var step = range.first
                while (step <= range.second) { result.add(step + 0.0); step += 1 }
            }
        }
        return result.sorted()
    }

    /** "1-3" is 1..3, "-1-2" is -1..2. A leading minus is a sign, not a separator. */
    private fun parseRange(text: String): Pair<Double, Double>? {
        if (text.length <= 2) return null
        val split = text.indexOf('-', startIndex = 1)
        if (split < 0) return null
        val lower = double(text.substring(0, split)) ?: return null
        val upper = double(text.substring(split + 1)) ?: return null
        if (lower > upper || upper - lower > 60) return null
        return lower to upper
    }

    fun kind(tags: Map<String, String>, isClosed: Boolean): IndoorFeature.Kind? {
        if (isClosed && tags["indoor"] == null && isVenueBuilding(tags)) return IndoorFeature.Kind.FOOTPRINT
        if (tags["aeroway"] == "gate") return IndoorFeature.Kind.GATE
        if (tags["highway"] == "steps" || tags["highway"] == "elevator") return IndoorFeature.Kind.STAIRS
        if (tags["shop"] != null) return if (isClosed) IndoorFeature.Kind.SHOP else null
        if (tags["amenity"] != null && (tags["level"] != null || tags["indoor"] != null)) {
            return if (isClosed) IndoorFeature.Kind.AMENITY else null
        }
        return when (tags["indoor"]) {
            "room" -> if (isClosed) IndoorFeature.Kind.ROOM else null
            "corridor" -> if (isClosed) IndoorFeature.Kind.CORRIDOR else null
            "area" -> if (isClosed) IndoorFeature.Kind.AREA else null
            "wall" -> IndoorFeature.Kind.WALL
            "yes" -> if (isClosed) IndoorFeature.Kind.ROOM else null
            else -> null
        }
    }

    internal fun isVenueBuilding(tags: Map<String, String>): Boolean =
        tags["aeroway"] == "terminal" || tags["building"] == "train_station" || tags["building"] == "transportation"
}

/** A cell file: a raw Overpass API response (`out tags geom`). The format is a contract. */
@Serializable
data class OverpassIndoorResponse(
    /**
     * Required. A reply without it (`{}`, `{"error":"…"}`) is some other JSON, not a cell, and
     * must fail to decode; `{"elements":[]}` is a real cell with nothing mapped in it.
     */
    val elements: List<Element>,
    /** Overpass reports a query that ran out of time or memory here, with HTTP 200 and no elements. */
    val remark: String? = null,
) {
    /**
     * True when the server left a remark: Overpass writes one only when the query did not
     * finish (a timeout says "Query timed out", without "error"), so its elements are not the
     * whole cell. Same rule as iOS.
     */
    val isIncomplete: Boolean get() = remark != null

    @Serializable
    data class Point(val lat: Double, val lon: Double)

    @Serializable
    data class Member(val role: String? = null, val geometry: List<Point>? = null)

    @Serializable
    data class Element(
        val type: String,
        val id: Long,
        val tags: Map<String, String>? = null,
        val geometry: List<Point>? = null,
        val lat: Double? = null,
        val lon: Double? = null,
        val members: List<Member>? = null,
    )

    val features: List<IndoorFeature>
        get() = elements.flatMap { element ->
            if (element.type == "relation") footprints(element) else listOfNotNull(feature(element))
        }

    companion object {
        private val json = Json { ignoreUnknownKeys = true; explicitNulls = false; isLenient = true }

        /** Throws when the text is not a cell file. */
        fun decode(text: String): OverpassIndoorResponse = json.decodeFromString(serializer(), text)

        /** The cell's features, or null when the text is not a cell or the server did not finish the query. */
        fun featuresOrNull(text: String): List<IndoorFeature>? =
            runCatching { decode(text).takeUnless { it.isIncomplete }?.features }.getOrNull()

        /**
         * Terminal and station outlines are often multipolygon relations: big buildings get
         * split into several ways, which have to be joined back into closed rings.
         */
        private fun footprints(element: Element): List<IndoorFeature> {
            val tags = element.tags ?: return emptyList()
            if (!IndoorParsing.isVenueBuilding(tags)) return emptyList()
            // A member with no role, or a blank one, is part of the outline: a station mapped as a
            // `site` relation (Penn Station) lists its buildings that way. Only "inner" and other
            // named roles are left out.
            val outers = element.members.orEmpty().filter { it.role.isNullOrEmpty() || it.role == "outer" }.mapNotNull { it.geometry }
            return stitch(outers).mapIndexed { index, ring ->
                IndoorFeature(
                    id = element.id,
                    kind = IndoorFeature.Kind.FOOTPRINT,
                    name = tags["name"],
                    levels = listOf(0.0),
                    coordinates = ring.map { LatLng(it.lat, it.lon) },
                    isArea = true,
                    isTerminal = tags["aeroway"] == "terminal",
                    type = IndoorFeature.Type.RELATION,
                    ring = index,
                )
            }
        }

        /** Joins way segments end to end until each ring closes; segments that never close are dropped. */
        fun stitch(segments: List<List<Point>>): List<List<Point>> {
            val remaining = segments.filter { it.size >= 2 }.toMutableList()
            val rings = ArrayList<List<Point>>()
            while (remaining.isNotEmpty()) {
                val ring = remaining.removeAt(0).toMutableList()
                var grew = true
                while (ring.first() != ring.last() && grew) {
                    grew = false
                    for ((index, segment) in remaining.withIndex()) {
                        when (ring.last()) {
                            segment.first() -> ring.addAll(segment.drop(1))
                            segment.last() -> ring.addAll(segment.reversed().drop(1))
                            else -> continue
                        }
                        remaining.removeAt(index)
                        grew = true
                        break
                    }
                }
                if (ring.size >= 4 && ring.first() == ring.last()) rings.add(ring)
            }
            return rings
        }

        private fun feature(element: Element): IndoorFeature? {
            if (element.type == "node") return point(element)
            if (element.type != "way") return null
            val tags = element.tags ?: return null
            val points = element.geometry ?: return null
            if (points.size < 2) return null
            val closed = points.size >= 4 && points.first() == points.last()
            val kind = IndoorParsing.kind(tags, closed) ?: return null
            // Missing floor information stays unknown rather than inventing a ground floor.
            val levels = (IndoorParsing.levels(tags["level"]) + IndoorParsing.levels(tags["repeat_on"])).distinct().sorted()
            return IndoorFeature(
                id = element.id,
                kind = kind,
                name = tags["name"],
                levels = levels,
                coordinates = points.map { LatLng(it.lat, it.lon) },
                isArea = closed && kind != IndoorFeature.Kind.WALL && kind != IndoorFeature.Kind.STAIRS,
                subtype = tags["shop"] ?: tags["amenity"],
                isTerminal = kind == IndoorFeature.Kind.FOOTPRINT && tags["aeroway"] == "terminal",
            )
        }

        /** Shops, cafés and gates are usually mapped as single points rather than outlines. */
        private fun point(element: Element): IndoorFeature? {
            val tags = element.tags ?: return null
            val lat = element.lat ?: return null
            val lon = element.lon ?: return null
            val kind = when {
                tags["aeroway"] == "gate" -> IndoorFeature.Kind.GATE
                tags["shop"] != null -> IndoorFeature.Kind.SHOP
                tags["amenity"] != null -> IndoorFeature.Kind.AMENITY
                else -> return null
            }
            val levels = IndoorParsing.levels(tags["level"])
            // Keep gates with unknown floors for the directory without inventing an assignment.
            if (levels.isEmpty() && kind != IndoorFeature.Kind.GATE) return null
            return IndoorFeature(
                id = element.id,
                kind = kind,
                name = tags["name"] ?: tags["ref"],
                levels = levels,
                coordinates = listOf(LatLng(lat, lon)),
                isArea = false,
                subtype = tags["shop"] ?: tags["amenity"],
                type = IndoorFeature.Type.NODE,
            )
        }
    }
}

/** A place inside a venue, as a dot or a named badge on the floor plan. */
data class IndoorPoi(
    val id: String,
    val name: String,
    val category: Category,
    /** Null when the source didn't say which floor (Google's place search has no floor field). */
    val level: Double?,
    val coordinate: LatLng,
    val additionalLevels: List<Double> = emptyList(),
    /** Google's primary type or OSM's `shop`/`amenity` value; picks the icon. */
    val hint: String? = null,
    /** The floor the place's own address states ("Level 2"), counted from 1. See [StatedFloor]. */
    val statedFloor: Int? = null,
    /** The Google place behind it, when it came from Google, so its card can be opened. */
    val placeId: String? = null,
) {
    enum class Category(val title: String) {
        FOOD("Food & Drink"), SHOP("Shops"), ATTRACTION("Rides & Attractions"), RESTROOM("Restrooms"),
        TRANSIT("Transit"), GATE("Gates"), INFO("Information"), SERVICE("Services"), OTHER("Other"),
    }

    val floors: List<Double> = (additionalLevels + listOfNotNull(level)).distinct().sorted()

    /** Named food, shops and stations get an icon and a label; the rest are dots. */
    val isProminent: Boolean
        get() = category in prominent && name.lowercase() !in genericNames

    companion object {
        private val prominent = setOf(Category.FOOD, Category.SHOP, Category.ATTRACTION, Category.TRANSIT)
        private val genericNames = setOf("escalator", "stairs", "elevator", "restroom", "check-in desk")

        fun category(osmKind: IndoorFeature.Kind, subtype: String?): Category {
            when (osmKind) {
                IndoorFeature.Kind.GATE -> return Category.GATE
                IndoorFeature.Kind.SHOP -> return Category.SHOP
                else -> Unit
            }
            return when (subtype) {
                "restaurant", "cafe", "fast_food", "bar", "pub", "food_court", "ice_cream" -> Category.FOOD
                "toilets" -> Category.RESTROOM
                "information" -> Category.INFO
                else -> Category.SERVICE
            }
        }

        /**
         * Google's place types in the same buckets iOS sorts Apple's categories into, falling
         * back to the name for places that come back without a useful type.
         */
        fun category(googleTypes: List<String>, name: String): Category {
            val types = googleTypes.map { it.lowercase() }
            fun any(vararg exact: String) = types.any { it in exact }
            fun ends(vararg suffix: String) = types.any { type -> suffix.any { type.endsWith(it) } }
            return when {
                any("public_bathroom") -> Category.RESTROOM
                any("restaurant", "cafe", "coffee_shop", "bar", "bakery", "meal_takeaway", "meal_delivery", "food_court",
                    "pub", "wine_bar", "ice_cream_shop", "night_club", "brewery", "winery") || ends("_restaurant") -> Category.FOOD
                any("amusement_park", "aquarium", "zoo", "museum", "movie_theater", "performing_arts_theater", "planetarium",
                    "bowling_alley", "tourist_attraction", "historical_landmark", "stadium", "convention_center",
                    "amusement_center", "art_gallery", "concert_hall") -> Category.ATTRACTION
                any("store", "shopping_mall", "pharmacy", "drugstore", "supermarket", "beauty_salon") || ends("_store", "_shop") -> Category.SHOP
                any("airport", "transit_station", "train_station", "subway_station", "bus_station", "light_rail_station",
                    "ferry_terminal", "bus_stop", "taxi_stand") -> Category.TRANSIT
                any("visitor_center", "tourist_information_center") -> Category.INFO
                types.isNotEmpty() -> Category.SERVICE
                else -> {
                    val lower = name.lowercase()
                    when {
                        lower.contains("restroom") || lower.contains("bathroom") -> Category.RESTROOM
                        lower.startsWith("gate ") -> Category.GATE
                        lower.contains("information") -> Category.INFO
                        else -> Category.SERVICE
                    }
                }
            }
        }
    }
}

/**
 * The floor a place's own address states, where it states one: "Level 2", "3rd Floor",
 * "Upper Level". Counted the way the building's own signs count: 1 is the ground floor.
 * Port of `StatedFloor.swift`.
 */
object StatedFloor {
    private val patterns = listOf(
        // "level 2", "floor 3", "fl 2", "lvl. 1"; then "2nd floor", "3rd level".
        Regex("""\b(?:level|lvl|floor|flr|fl)\.?\s*#?\s*(\d{1,2})\b"""),
        Regex("""\b(\d{1,2})(?:st|nd|rd|th)\s+(?:floor|level|flr|fl)\b"""),
    )
    private val words = listOf(
        "ground floor" to 1, "ground level" to 1, "street level" to 1, "first floor" to 1,
        "lower level" to 1, "second floor" to 2, "upper level" to 2, "third floor" to 3,
    )

    fun floor(text: String?): Int? {
        if (text.isNullOrEmpty()) return null
        val lower = text.lowercase()
        for (pattern in patterns) {
            // Like iOS, only the first match of each pattern is considered.
            val match = pattern.find(lower) ?: continue
            val number = match.groupValues[1].toIntOrNull()
            if (number != null && number in 1..60) return number
        }
        return words.firstOrNull { lower.contains(it.first) }?.second
    }

    /**
     * The same floor in the numbering the venue's mapped places use. A venue that has a floor
     * 0 is counting from zero, so "Level 2" there is its floor 1.
     */
    fun level(statedFloor: Int, venueLevels: List<Double>): Double =
        if (venueLevels.contains(0.0)) (statedFloor - 1).toDouble() else statedFloor.toDouble()

    /**
     * What the directory shows beside a place, or nothing when the floor isn't known. Worded
     * as the malls' own signs word it: "Level 1" is the ground floor.
     */
    fun label(floors: List<Double>, countsFromZero: Boolean): String? {
        if (floors.isEmpty()) return null
        val names = floors.map { value ->
            if (value < 0) return@map IndoorLevel(value).label
            val shown = if (countsFromZero) value + 1 else value
            if (shown == floor(shown)) shown.toLong().toString() else IndoorLevel.general(shown)
        }
        return "Level " + names.joinToString(", ")
    }

    /** Whether a venue's mapped floors start at 0. One place on floor 0 settles it. */
    fun countsFromZero(floors: List<List<Double>>): Boolean = floors.any { it.contains(0.0) }
}
