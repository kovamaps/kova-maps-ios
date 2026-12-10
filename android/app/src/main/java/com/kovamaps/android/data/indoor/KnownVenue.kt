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

        /**
         * The venues that ship with the app, the same list as iOS build 83 (`KnownVenue.swift`):
         * the centre and radius reach every passenger terminal, concourse or mall outline. Floor
         * plans for the ones without a cell in the app's assets come from the CDN, then Overpass.
         * iOS marks the airports Mapbox is not known to draw inside; that says nothing about
         * Google's plans, so none is marked here: an airport shows Google's plan where Google
         * has one and ours where it has none, as before, unless the venues table says otherwise.
         */
        val bundled: List<KnownVenue> = listOf(
            KnownVenue("John F. Kennedy International Airport", "JFK", LatLng(40.6440, -73.7830), 1_500.0, Kind.AIRPORT),
            KnownVenue("LaGuardia Airport", "LGA", LatLng(40.7740, -73.8720), 1_500.0, Kind.AIRPORT),
            KnownVenue("Newark Liberty International Airport", "EWR", LatLng(40.6900, -74.1790), 1_500.0, Kind.AIRPORT),
            KnownVenue("Orlando International Airport", "MCO", LatLng(28.4265, -81.3085), 2_300.0, Kind.AIRPORT),
            KnownVenue("Hartsfield-Jackson Atlanta International Airport", "ATL", LatLng(33.6400, -84.4325), 1_700.0, Kind.AIRPORT),
            KnownVenue("Los Angeles International Airport", "LAX", LatLng(33.9435, -118.4035), 1_400.0, Kind.AIRPORT),
            KnownVenue("O'Hare International Airport", "ORD", LatLng(41.9785, -87.8995), 1_700.0, Kind.AIRPORT),
            KnownVenue("Miami International Airport", "MIA", LatLng(25.7955, -80.2830), 1_300.0, Kind.AIRPORT),
            KnownVenue("Dallas Fort Worth International Airport", "DFW", LatLng(32.8985, -97.0390), 1_750.0, Kind.AIRPORT),
            KnownVenue("San Francisco International Airport", "SFO", LatLng(37.6155, -122.3880), 1_300.0, Kind.AIRPORT),
            KnownVenue("Boston Logan International Airport", "BOS", LatLng(42.3650, -71.0230), 1_300.0, Kind.AIRPORT),
            KnownVenue("Tampa International Airport", "TPA", LatLng(27.9793, -82.5351), 800.0, Kind.AIRPORT),
            KnownVenue("Denver International Airport", "DEN", LatLng(39.8545, -104.6732), 1_300.0, Kind.AIRPORT),
            KnownVenue("Seattle-Tacoma International Airport", "SEA", LatLng(47.4439, -122.3006), 850.0, Kind.AIRPORT),
            KnownVenue("Minneapolis-Saint Paul International Airport", "MSP", LatLng(44.8836, -93.2133), 1_950.0, Kind.AIRPORT),
            KnownVenue("George Bush Intercontinental Airport", "IAH", LatLng(29.9870, -95.3419), 1_200.0, Kind.AIRPORT),
            KnownVenue("San Diego International Airport", "SAN", LatLng(32.7324, -117.1980), 1_050.0, Kind.AIRPORT),
            KnownVenue("Washington Dulles International Airport", "IAD", LatLng(38.9479, -77.4475), 1_100.0, Kind.AIRPORT),
            KnownVenue("Harry Reid International Airport", "LAS", LatLng(36.0835, -115.1438), 1_300.0, Kind.AIRPORT),
            KnownVenue("Salt Lake City International Airport", "SLC", LatLng(40.7870, -111.9855), 900.0, Kind.AIRPORT),
            KnownVenue("Ronald Reagan Washington National Airport", "DCA", LatLng(38.8525, -77.0429), 900.0, Kind.AIRPORT),
            KnownVenue("Daniel K. Inouye International Airport", "HNL", LatLng(21.3328, -157.9187), 1_150.0, Kind.AIRPORT),
            KnownVenue("Detroit Metropolitan Wayne County Airport", "DTW", LatLng(42.2162, -83.3547), 1_950.0, Kind.AIRPORT),
            KnownVenue("Baltimore/Washington International Airport", "BWI", LatLng(39.1800, -76.6681), 900.0, Kind.AIRPORT),
            KnownVenue("San José Mineta International Airport", "SJC", LatLng(37.3664, -121.9266), 1_000.0, Kind.AIRPORT),
            KnownVenue("John Wayne Airport", "SNA", LatLng(33.6785, -117.8624), 750.0, Kind.AIRPORT),
            KnownVenue("Sacramento International Airport", "SMF", LatLng(38.6937, -121.5906), 700.0, Kind.AIRPORT),
            KnownVenue("Phoenix Sky Harbor International Airport", "PHX", LatLng(33.4359, -112.0030), 1_100.0, Kind.AIRPORT),
            KnownVenue("Austin-Bergstrom International Airport", "AUS", LatLng(30.2021, -97.6671), 700.0, Kind.AIRPORT),
            KnownVenue("Nashville International Airport", "BNA", LatLng(36.1304, -86.6693), 900.0, Kind.AIRPORT),
            KnownVenue("Portland International Airport", "PDX", LatLng(45.5894, -122.5936), 800.0, Kind.AIRPORT),
            KnownVenue("Raleigh-Durham International Airport", "RDU", LatLng(35.8764, -78.7927), 750.0, Kind.AIRPORT),
            KnownVenue("Kansas City International Airport", "MCI", LatLng(39.2985, -94.7209), 600.0, Kind.AIRPORT),
            KnownVenue("Cleveland Hopkins International Airport", "CLE", LatLng(41.4094, -81.8395), 800.0, Kind.AIRPORT),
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
            KnownVenue("Mall of America", "Mall of America", LatLng(44.8549, -93.2422), 380.0, Kind.MALL),
            KnownVenue("King of Prussia", "King of Prussia", LatLng(40.0880, -75.3920), 500.0, Kind.MALL),
            KnownVenue("South Coast Plaza", "South Coast Plaza", LatLng(33.6911, -117.8899), 630.0, Kind.MALL),
            KnownVenue("Tysons Corner Center", "Tysons Corner", LatLng(38.9171, -77.2213), 410.0, Kind.MALL),
            KnownVenue("Del Amo Fashion Center", "Del Amo", LatLng(33.8311, -118.3492), 500.0, Kind.MALL),
            KnownVenue("Ala Moana Center", "Ala Moana", LatLng(21.2915, -157.8438), 540.0, Kind.MALL),
            KnownVenue("Fashion Show", "Fashion Show", LatLng(36.1273, -115.1715), 420.0, Kind.MALL),
            KnownVenue("NorthPark Center", "NorthPark", LatLng(32.8685, -96.7734), 360.0, Kind.MALL),
            KnownVenue("Westfield Valley Fair", "Valley Fair", LatLng(37.3253, -121.9454), 390.0, Kind.MALL),
            KnownVenue("Westfield Century City", "Century City", LatLng(34.0588, -118.4190), 380.0, Kind.MALL),
            KnownVenue("Prudential Center", "Prudential Center", LatLng(42.3471, -71.0797), 410.0, Kind.MALL),
            KnownVenue("Fashion Centre at Pentagon City", "Pentagon City", LatLng(38.8634, -77.0605), 310.0, Kind.MALL),
            KnownVenue("Somerset Collection", "Somerset", LatLng(42.5613, -83.1841), 380.0, Kind.MALL),
            KnownVenue("Bellevue Square", "Bellevue Square", LatLng(47.6157, -122.2036), 300.0, Kind.MALL),
            KnownVenue("Denver Union Station", "Denver Union", LatLng(39.7532, -105.0002), 170.0, Kind.STATION),
            KnownVenue("Washington Union Station", "DC Union Station", LatLng(38.8976, -77.0062), 220.0, Kind.STATION),
            KnownVenue("Los Angeles Union Station", "LA Union Station", LatLng(34.0561, -118.2358), 200.0, Kind.STATION),
            KnownVenue("Ogilvie Transportation Center", "Ogilvie", LatLng(41.8825, -87.6405), 150.0, Kind.STATION),
            KnownVenue("Philadelphia International Airport", "PHL", LatLng(39.8774, -75.2441), 1_170.0, Kind.AIRPORT),
            KnownVenue("Charlotte Douglas International Airport", "CLT", LatLng(35.2217, -80.9438), 870.0, Kind.AIRPORT),
            KnownVenue("Chicago Midway International Airport", "MDW", LatLng(41.7867, -87.7431), 660.0, Kind.AIRPORT),
            KnownVenue("St. Louis Lambert International Airport", "STL", LatLng(38.7408, -90.3609), 1_100.0, Kind.AIRPORT),
            KnownVenue("Pittsburgh International Airport", "PIT", LatLng(40.4956, -80.2453), 680.0, Kind.AIRPORT),
            KnownVenue("Indianapolis International Airport", "IND", LatLng(39.7160, -86.2965), 620.0, Kind.AIRPORT),
            KnownVenue("Luis Muñoz Marín International Airport", "SJU", LatLng(18.4382, -66.0048), 740.0, Kind.AIRPORT),
            KnownVenue("John Glenn Columbus International Airport", "CMH", LatLng(39.9980, -82.8838), 580.0, Kind.AIRPORT),
            KnownVenue("William P. Hobby Airport", "HOU", LatLng(29.6538, -95.2773), 570.0, Kind.AIRPORT),
            KnownVenue("Louisville Muhammad Ali International Airport", "SDF", LatLng(38.1844, -85.7407), 560.0, Kind.AIRPORT),
            KnownVenue("Albuquerque International Sunport", "ABQ", LatLng(35.0429, -106.6168), 1_020.0, Kind.AIRPORT),
            KnownVenue("Boise Airport", "BOI", LatLng(43.5683, -116.2213), 490.0, Kind.AIRPORT),
            KnownVenue("Tucson International Airport", "TUS", LatLng(32.1209, -110.9377), 590.0, Kind.AIRPORT),
            KnownVenue("Tulsa International Airport", "TUL", LatLng(36.1909, -95.8888), 520.0, Kind.AIRPORT),
            KnownVenue("Dallas Love Field", "DAL", LatLng(32.8449, -96.8499), 480.0, Kind.AIRPORT),
            KnownVenue("Birmingham-Shuttlesworth International Airport", "BHM", LatLng(33.5620, -86.7525), 520.0, Kind.AIRPORT),
            KnownVenue("Manchester-Boston Regional Airport", "MHT", LatLng(42.9276, -71.4385), 430.0, Kind.AIRPORT),
            KnownVenue("Oakland San Francisco Bay Airport", "OAK", LatLng(37.7113, -122.2135), 640.0, Kind.AIRPORT),
            KnownVenue("San Antonio International Airport", "SAT", LatLng(29.5266, -98.4718), 590.0, Kind.AIRPORT),
            KnownVenue("Louis Armstrong New Orleans International Airport", "MSY", LatLng(29.9950, -90.2567), 630.0, Kind.AIRPORT),
            KnownVenue("Milwaukee Mitchell International Airport", "MKE", LatLng(42.9483, -87.9013), 650.0, Kind.AIRPORT),
            KnownVenue("Cincinnati/Northern Kentucky International Airport", "CVG", LatLng(39.0528, -84.6554), 700.0, Kind.AIRPORT),
            KnownVenue("Ontario International Airport", "ONT", LatLng(34.0604, -117.5949), 1_160.0, Kind.AIRPORT),
            KnownVenue("Bradley International Airport", "BDL", LatLng(41.9312, -72.6856), 690.0, Kind.AIRPORT),
            KnownVenue("Westfield Southcenter", "Southcenter", LatLng(47.4589, -122.2584), 330.0, Kind.MALL),
            KnownVenue("Gurnee Mills", "Gurnee Mills", LatLng(42.3893, -87.9576), 610.0, Kind.MALL),
            KnownVenue("The Shops at Santa Anita", "Santa Anita", LatLng(34.1349, -118.0505), 380.0, Kind.MALL),
            KnownVenue("Easton Town Center", "Easton", LatLng(40.0529, -82.9109), 920.0, Kind.MALL),
            KnownVenue("Westfield Galleria at Roseville", "Galleria Roseville", LatLng(38.7739, -121.2696), 390.0, Kind.MALL),
            KnownVenue("Fashion Outlets of Chicago", "Fashion Outlets Chicago", LatLng(41.9751, -87.8671), 260.0, Kind.MALL),
            KnownVenue("Twelve Oaks Mall", "Twelve Oaks", LatLng(42.4921, -83.4697), 400.0, Kind.MALL),
            KnownVenue("The Mall at Green Hills", "Green Hills", LatLng(36.1071, -86.8164), 340.0, Kind.MALL),
            KnownVenue("Chandler Fashion Center", "Chandler Fashion", LatLng(33.3017, -111.8987), 400.0, Kind.MALL),
            KnownVenue("Perimeter Mall", "Perimeter Mall", LatLng(33.9235, -84.3413), 380.0, Kind.MALL),
            KnownVenue("Memorial City Mall", "Memorial City", LatLng(29.7813, -95.5399), 440.0, Kind.MALL),
            KnownVenue("Mayfair", "Mayfair", LatLng(43.0638, -88.0444), 340.0, Kind.MALL),
            KnownVenue("Jordan Creek Town Center", "Jordan Creek", LatLng(41.5696, -93.8046), 290.0, Kind.MALL),
            KnownVenue("Washington Square", "Washington Square", LatLng(45.4500, -122.7805), 290.0, Kind.MALL),
            KnownVenue("Galleria Dallas", "Galleria Dallas", LatLng(32.9302, -96.8196), 290.0, Kind.MALL),
            KnownVenue("Montclair Place", "Montclair Place", LatLng(34.0868, -117.6937), 370.0, Kind.MALL),
            KnownVenue("Clackamas Town Center", "Clackamas", LatLng(45.4358, -122.5733), 590.0, Kind.MALL),
            KnownVenue("Rosedale Center", "Rosedale", LatLng(45.0130, -93.1721), 330.0, Kind.MALL),
            KnownVenue("Eastridge", "Eastridge", LatLng(37.3252, -121.8139), 380.0, Kind.MALL),
            KnownVenue("Springfield Town Center", "Springfield TC", LatLng(38.7745, -77.1744), 260.0, Kind.MALL),
            KnownVenue("The Mall in Columbia", "Mall in Columbia", LatLng(39.2158, -76.8608), 270.0, Kind.MALL),
            KnownVenue("Short Pump Town Center", "Short Pump", LatLng(37.6561, -77.6194), 430.0, Kind.MALL),
            KnownVenue("City Creek Center", "City Creek", LatLng(40.7683, -111.8911), 320.0, Kind.MALL),
            KnownVenue("Arden Fair", "Arden Fair", LatLng(38.6016, -121.4274), 380.0, Kind.MALL),
            KnownVenue("Ross Park Mall", "Ross Park", LatLng(40.5431, -80.0075), 390.0, Kind.MALL),
            KnownVenue("Stonestown Galleria", "Stonestown", LatLng(37.7280, -122.4772), 200.0, Kind.MALL),
            KnownVenue("Hillsdale Shopping Center", "Hillsdale", LatLng(37.5373, -122.3003), 250.0, Kind.MALL),
            KnownVenue("Danbury Fair", "Danbury Fair", LatLng(41.3794, -73.4805), 670.0, Kind.MALL),
            KnownVenue("Fashion Island", "Fashion Island", LatLng(33.6159, -117.8755), 520.0, Kind.MALL),
            KnownVenue("Westfield Plaza Bonita", "Plaza Bonita", LatLng(32.6561, -117.0658), 360.0, Kind.MALL),
            KnownVenue("San Francisco Ferry Building", "Ferry Building", LatLng(37.7955, -122.3934), 200.0, Kind.MALL),
            KnownVenue("Westfield Oakridge", "Oakridge", LatLng(37.2525, -121.8628), 400.0, Kind.MALL),
            KnownVenue("Westfield Culver City", "Culver City", LatLng(33.9856, -118.3932), 360.0, Kind.MALL),
            KnownVenue("Crabtree Valley Mall", "Crabtree", LatLng(35.8405, -78.6800), 390.0, Kind.MALL),
            KnownVenue("Willow Grove Park", "Willow Grove", LatLng(40.1402, -75.1234), 320.0, Kind.MALL),
            KnownVenue("Scottsdale Fashion Square", "Scottsdale Fashion", LatLng(33.5030, -111.9304), 580.0, Kind.MALL),
            KnownVenue("CambridgeSide", "CambridgeSide", LatLng(42.3681, -71.0763), 240.0, Kind.MALL),
            KnownVenue("Beverly Center", "Beverly Center", LatLng(34.0749, -118.3779), 270.0, Kind.MALL),
            KnownVenue("International Market Place", "Intl Market Place", LatLng(21.2784, -157.8263), 130.0, Kind.MALL),
            KnownVenue("Santa Monica Place", "Santa Monica Place", LatLng(34.0136, -118.4938), 250.0, Kind.MALL),
            KnownVenue("The Forum Shops at Caesars", "Forum Shops", LatLng(36.1189, -115.1758), 360.0, Kind.MALL),
            KnownVenue("Providence Place", "Providence Place", LatLng(41.8276, -71.4166), 290.0, Kind.MALL),
            KnownVenue("Walden Galleria", "Walden Galleria", LatLng(42.9138, -78.7621), 360.0, Kind.MALL),
            KnownVenue("The Shops at Crystals", "Crystals", LatLng(36.1077, -115.1745), 220.0, Kind.MALL),
            KnownVenue("CoolSprings Galleria", "CoolSprings", LatLng(35.9573, -86.8140), 380.0, Kind.MALL),
            KnownVenue("Flatiron Crossing", "Flatiron Crossing", LatLng(39.9331, -105.1338), 310.0, Kind.MALL),
            KnownVenue("Royal Hawaiian Center", "Royal Hawaiian", LatLng(21.2784, -157.8288), 220.0, Kind.MALL),
            KnownVenue("Coronado Center", "Coronado Center", LatLng(35.1071, -106.5729), 380.0, Kind.MALL),
            KnownVenue("Woodland Hills Mall", "Woodland Hills", LatLng(36.0633, -95.8819), 540.0, Kind.MALL),
            KnownVenue("Park City Center", "Park City Center", LatLng(40.0672, -76.3390), 430.0, Kind.MALL),
            KnownVenue("The Mall at Fairfield Commons", "Fairfield Commons", LatLng(39.7673, -84.0566), 350.0, Kind.MALL),
            KnownVenue("Boise Towne Square", "Boise Towne Square", LatLng(43.6087, -116.2781), 350.0, Kind.MALL),
            KnownVenue("Pheasant Lane Mall", "Pheasant Lane", LatLng(42.7013, -71.4369), 240.0, Kind.MALL),
            KnownVenue("Dayton Mall", "Dayton Mall", LatLng(39.6340, -84.2205), 440.0, Kind.MALL),
            KnownVenue("Salesforce Transit Center", "Salesforce Transit", LatLng(37.7891, -122.3969), 320.0, Kind.STATION),
            KnownVenue("Chicago Union Station", "Chicago Union Station", LatLng(41.8787, -87.6392), 150.0, Kind.STATION),
            KnownVenue("South Station", "South Station", LatLng(42.3507, -71.0555), 280.0, Kind.STATION),
            KnownVenue("North Station", "North Station", LatLng(42.3663, -71.0621), 190.0, Kind.STATION),
            KnownVenue("Back Bay Station", "Back Bay", LatLng(42.3474, -71.0753), 140.0, Kind.STATION),
            KnownVenue("Capital One Arena", "Capital One Arena", LatLng(38.8981, -77.0210), 150.0, Kind.OTHER),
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
