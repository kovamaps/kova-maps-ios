package com.kovamaps.android.data.indoor

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng

/**
 * A venue Kova maps inside: an airport, a station, a mall. Port of `KnownVenue.swift`; the
 * rules here are the contract in docs/INDOOR.md sections 2 and 7a.
 */
data class KnownVenue(
    val name: String,
    /** What the button says: "Browse JFK". */
    val shortName: String,
    val center: LatLng,
    /** How far from the centre still counts as inside, in metres. */
    val radius: Double,
    val kind: Kind = Kind.OTHER,
    /**
     * Whether the map's own floor plan covers this venue, from the venue list's `sources`
     * (true when it lists "mapbox"). Null when the list didn't say: the bundled venues and
     * airports the map found by itself.
     */
    val hasBuiltInPlan: Boolean? = null,
) {
    enum class Kind {
        AIRPORT, STATION, MALL, OTHER;

        companion object {
            fun from(raw: String): Kind = entries.firstOrNull { it.name.equals(raw, ignoreCase = true) } ?: OTHER
        }
    }

    val isAirport: Boolean get() = kind == Kind.AIRPORT

    /**
     * Airports the base map draws inside keep our OpenStreetMap plan off. On iOS that base plan
     * is Mapbox's; on Android it is Google's, for the same airports. A row that lists only
     * `osm` (Fort Lauderdale, Jacksonville, Palm Beach and more) draws ours.
     */
    val usesBuiltInPlan: Boolean get() = isAirport && (hasBuiltInPlan ?: true)

    companion object {
        /** Floor plans only mean something once the building fills a decent part of the screen. */
        const val MAX_CAMERA_DISTANCE = 1_400.0

        /**
         * The venue under [coordinate], preferring the smallest one when they nest or overlap
         * (the Oculus sits beside Brookfield Place).
         */
        fun at(coordinate: LatLng, venues: List<KnownVenue>): KnownVenue? =
            venues.filter { Geo.distance(it.center, coordinate) <= it.radius }.minByOrNull { it.radius }

        /**
         * An airport read from a building name that starts with its code ("MCO Terminal C").
         * iOS feeds this from Mapbox's building names. Google's indoor buildings carry no name,
         * so Android calls it with OpenStreetMap terminal names instead and falls back to
         * [foundAirport] when the name has no code.
         */
        fun airport(fromStructureName: String, center: LatLng): KnownVenue? {
            val code = fromStructureName.split(" ").firstOrNull { it.isNotEmpty() } ?: return null
            if (code.length != 3 || !code.all { it.isLetter() && it.isUpperCase() }) return null
            return KnownVenue("$code Airport", code, center, FOUND_AIRPORT_RADIUS, Kind.AIRPORT)
        }

        /** An airport terminal the map found by itself, named after the terminal. */
        fun foundAirport(terminalName: String?, center: LatLng): KnownVenue {
            val name = terminalName?.trim().orEmpty()
            airport(fromStructureName = name, center = center)?.let { return it }
            val full = name.ifEmpty { "Airport terminal" }
            return KnownVenue(full, IndoorNames.shortName(full), center, FOUND_AIRPORT_RADIUS, Kind.AIRPORT)
        }

        const val FOUND_AIRPORT_RADIUS = 2_500.0

        val bundled: List<KnownVenue> = listOf(
            KnownVenue("John F. Kennedy International Airport", "JFK", LatLng(40.6440, -73.7830), 1_500.0, Kind.AIRPORT),
            KnownVenue("LaGuardia Airport", "LGA", LatLng(40.7740, -73.8720), 1_300.0, Kind.AIRPORT),
            KnownVenue("Newark Liberty International Airport", "EWR", LatLng(40.6900, -74.1790), 1_300.0, Kind.AIRPORT),
            KnownVenue("Orlando International Airport", "MCO", LatLng(28.4265, -81.3085), 2_000.0, Kind.AIRPORT),
            KnownVenue("Grand Central Terminal", "Grand Central", LatLng(40.7527, -73.9772), 230.0, Kind.STATION),
            KnownVenue("Penn Station", "Penn Station", LatLng(40.7506, -73.9935), 220.0, Kind.STATION),
            KnownVenue("Moynihan Train Hall", "Moynihan", LatLng(40.7518, -73.9966), 120.0, Kind.STATION),
            KnownVenue("Westfield World Trade Center", "Westfield WTC", LatLng(40.7116, -74.0110), 170.0, Kind.MALL),
            KnownVenue("Brookfield Place", "Brookfield Pl", LatLng(40.7128, -74.0155), 200.0, Kind.MALL),
            KnownVenue("Fulton Center", "Fulton Center", LatLng(40.7104, -74.0089), 90.0, Kind.STATION),
            KnownVenue("The Shops at Hudson Yards", "Hudson Yards", LatLng(40.7538, -74.0021), 140.0, Kind.MALL),
            KnownVenue("Port Authority Bus Terminal", "Port Authority", LatLng(40.7570, -73.9912), 160.0, Kind.STATION),
            KnownVenue("The Shops at Columbus Circle", "Columbus Circle", LatLng(40.7684, -73.9827), 110.0, Kind.MALL),
            KnownVenue("Macy's Herald Square", "Macy's", LatLng(40.7508, -73.9895), 110.0, Kind.MALL),
            KnownVenue("Atlantic Terminal", "Atlantic Terminal", LatLng(40.6843, -73.9772), 150.0, Kind.STATION),
            KnownVenue("Jamaica Station", "Jamaica", LatLng(40.6999, -73.8080), 160.0, Kind.STATION),
            KnownVenue("Newport Centre", "Newport Centre", LatLng(40.7270, -74.0355), 180.0, Kind.MALL),
            KnownVenue("Roosevelt Field", "Roosevelt Field", LatLng(40.7395, -73.6130), 320.0, Kind.MALL),
            KnownVenue("Staten Island Mall", "SI Mall", LatLng(40.5810, -74.1660), 320.0, Kind.MALL),
        )
    }
}

object IndoorNames {
    /**
     * "John F. Kennedy International Airport Terminal 4" reads as "Terminal 4": a venue is
     * shortened to the part that tells it apart.
     */
    fun shortName(name: String): String {
        // "World Trade Center Transportation Hub - Oculus" -> "Oculus": OpenStreetMap puts the
        // familiar name after the dash.
        for (separator in listOf(" - ", " – ", " — ")) {
            if (name.contains(separator)) {
                val tail = name.split(separator).last().trim()
                if (tail.isNotEmpty()) return tail
            }
        }
        val terminal = name.lastIndexOf("Terminal ")
        if (terminal >= 0) return name.substring(terminal)
        return if (name.length > 24) name.take(22) + "…" else name
    }
}

/**
 * Opens the floor plan when the person is standing in a venue: once per visit, and never
 * against a camera the person has taken hold of. Port of `VenueArrival.swift`.
 */
class VenueArrival {
    /** The venue already opened this visit; cleared on leaving so the next visit opens again. */
    var presented: String? = null
        private set

    /**
     * The person has taken the map somewhere of their own choosing inside [venue] (a directory
     * pick): the arrival flight for this visit is used up, and is not sprung on them afterwards.
     */
    fun markPresented(venue: KnownVenue?) {
        if (venue != null) presented = venue.name
    }

    /**
     * The venue to fly into for this fix, or null when there is nothing new to show.
     * [accuracy] is the fix's horizontal accuracy in metres, negative when unknown.
     */
    fun venueToPresent(accuracy: Double, venue: KnownVenue?, cameraIsFree: Boolean): KnownVenue? {
        // A vague fix could be the car park or the highway outside. It never ends a visit either.
        if (accuracy.isNaN() || accuracy < 0 || accuracy > MAXIMUM_ACCURACY) return null
        if (venue == null) {
            presented = null
            return null
        }
        // Not presented yet and the camera is busy: still owed once the map is free again.
        if (venue.name == presented || !cameraIsFree) return null
        presented = venue.name
        return venue
    }

    companion object {
        /** Close enough that shops and gates have names, far enough to see the concourse. */
        const val CAMERA_DISTANCE = 420.0
        const val MAXIMUM_ACCURACY = 250.0
        /** How near a terminal the map found by itself (not in the directory) counts as inside. */
        const val STRUCTURE_REACH = 600.0

        /**
         * The venue the person is standing in: a listed one, else an airport building the map
         * found on its own that they are within reach of.
         */
        fun venue(at: LatLng, listed: List<KnownVenue>, found: KnownVenue?): KnownVenue? {
            KnownVenue.at(at, listed)?.let { return it }
            if (found == null) return null
            return if (Geo.distance(at, found.center) <= STRUCTURE_REACH) found else null
        }
    }
}
