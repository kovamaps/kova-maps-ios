import CoreLocation

/// The venues Apple Maps has mapped inside, named the way its "Browse" button names them.
///
/// MapKit draws these venues itself, but it doesn't tell an app that the camera is over one. The
/// OpenStreetMap outlines that used to decide this are missing or untagged at half of them
/// (Brookfield Place, LaGuardia's Terminal B, Hudson Yards), so the list is kept here instead.
struct KnownVenue: Equatable {
    let name: String
    /// What the button says: "Browse JFK".
    let shortName: String
    let center: CLLocationCoordinate2D
    /// How far from the centre still counts as inside.
    let radius: CLLocationDistance

    static func == (a: KnownVenue, b: KnownVenue) -> Bool { a.name == b.name }

    var kind: Kind = .other

    enum Kind: String, CaseIterable {
        case airport, station, mall, other
    }

    var isAirport: Bool { kind == .airport }

    /// Whether Mapbox has floor plans here, from the venue list's `sources`. Nil when the list
    /// didn't say (the bundled airports, and ones found from Mapbox's own floor tiles).
    var hasMapboxPlan: Bool?

    /// Airports Mapbox maps inside draw its floor plans and keep our OpenStreetMap plan off.
    /// The others (Fort Lauderdale, Jacksonville, Palm Beach and more) have no Mapbox plan, so
    /// ours is the only one there is and must draw.
    var usesMapboxPlan: Bool { isAirport && (hasMapboxPlan ?? true) }

    /// The venue under `coordinate`, preferring the smallest one when they nest or overlap
    /// (the Oculus sits beside Brookfield Place). Reads the live directory: bundled venues
    /// plus whatever the `venues` table has added since.
    @MainActor
    static func at(_ coordinate: CLLocationCoordinate2D) -> KnownVenue? {
        at(coordinate, in: VenueDirectory.shared.venues)
    }

    nonisolated static func at(_ coordinate: CLLocationCoordinate2D, in venues: [KnownVenue]) -> KnownVenue? {
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return venues
            .filter { CLLocation(latitude: $0.center.latitude, longitude: $0.center.longitude).distance(from: here) <= $0.radius }
            .min { $0.radius < $1.radius }
    }

    /// The listed airport whose radius plus `reach` covers `coordinate`, nearest first.
    @MainActor
    static func airport(near coordinate: CLLocationCoordinate2D, reach: CLLocationDistance) -> KnownVenue? {
        airport(near: coordinate, reach: reach, in: VenueDirectory.shared.venues)
    }

    nonisolated static func airport(near coordinate: CLLocationCoordinate2D, reach: CLLocationDistance,
                                    in venues: [KnownVenue]) -> KnownVenue? {
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        func distance(_ venue: KnownVenue) -> CLLocationDistance {
            CLLocation(latitude: venue.center.latitude, longitude: venue.center.longitude).distance(from: here)
        }
        return venues.filter { $0.isAirport && distance($0) <= $0.radius + reach }.min { distance($0) < distance($1) }
    }

    /// An airport the map itself has found: Mapbox names its buildings "MCO Terminal C",
    /// "ATL Concourse D", so the airport code is the first word. Used where the directory has
    /// no entry, so every airport Mapbox maps inside gets a "Browse" button and a directory.
    nonisolated static func airport(fromStructureName name: String, center: CLLocationCoordinate2D) -> KnownVenue? {
        guard let code = name.split(separator: " ").first.map(String.init),
              code.count == 3, code.allSatisfy({ $0.isUppercase && $0.isLetter }) else { return nil }
        return KnownVenue(name: "\(code) Airport", shortName: code, center: center, radius: 2_500, kind: .airport)
    }

    static let bundled: [KnownVenue] = [
        KnownVenue(name: "John F. Kennedy International Airport", shortName: "JFK",
                   center: CLLocationCoordinate2D(latitude: 40.6440, longitude: -73.7830), radius: 1_500, kind: .airport),
        KnownVenue(name: "LaGuardia Airport", shortName: "LGA",
                   center: CLLocationCoordinate2D(latitude: 40.7740, longitude: -73.8720), radius: 1_500, kind: .airport),
        KnownVenue(name: "Newark Liberty International Airport", shortName: "EWR",
                   center: CLLocationCoordinate2D(latitude: 40.6900, longitude: -74.1790), radius: 1_500, kind: .airport),
        // Outside New York, but mapped inside by Mapbox and OpenStreetMap alike (every airside,
        // the gates and the eateries), so it gets the same treatment as the three home airports.
        KnownVenue(name: "Orlando International Airport", shortName: "MCO",
                   center: CLLocationCoordinate2D(latitude: 28.4265, longitude: -81.3085), radius: 2_300, kind: .airport),
        // The other big US airports with OpenStreetMap coverage bundled (Scripts/fetch_indoor_venues.py).
        // Radii reach every passenger terminal outline plus ~200 m (checked by AirportIndoorTests).
        // Mapbox draws ATL, LAX, ORD, MIA and DFW inside, and (seen on 2026-11-22) SFO and BOS
        // too, though they were listed without. Which plan draws is decided at runtime, per
        // building (`IndoorViewModel.mapboxDrawsPlan`).
        KnownVenue(name: "Hartsfield-Jackson Atlanta International Airport", shortName: "ATL",
                   center: CLLocationCoordinate2D(latitude: 33.6400, longitude: -84.4325), radius: 1_700, kind: .airport),
        KnownVenue(name: "Los Angeles International Airport", shortName: "LAX",
                   center: CLLocationCoordinate2D(latitude: 33.9435, longitude: -118.4035), radius: 1_400, kind: .airport),
        KnownVenue(name: "O'Hare International Airport", shortName: "ORD",
                   center: CLLocationCoordinate2D(latitude: 41.9785, longitude: -87.8995), radius: 1_700, kind: .airport),
        KnownVenue(name: "Miami International Airport", shortName: "MIA",
                   center: CLLocationCoordinate2D(latitude: 25.7955, longitude: -80.2830), radius: 1_300, kind: .airport),
        KnownVenue(name: "Dallas Fort Worth International Airport", shortName: "DFW",
                   center: CLLocationCoordinate2D(latitude: 32.8985, longitude: -97.0390), radius: 1_750, kind: .airport),
        KnownVenue(name: "San Francisco International Airport", shortName: "SFO",
                   center: CLLocationCoordinate2D(latitude: 37.6155, longitude: -122.3880), radius: 1_300, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Boston Logan International Airport", shortName: "BOS",
                   center: CLLocationCoordinate2D(latitude: 42.3650, longitude: -71.0230), radius: 1_300, kind: .airport,
                   hasMapboxPlan: false),
        // Tampa: Mapbox draws its plan; its bundled cells (added by the 2026-11-23 indoor audit)
        // give the directory the airsides' gates. Radius: every terminal outline and gate + ~200 m.
        KnownVenue(name: "Tampa International Airport", shortName: "TPA",
                   center: CLLocationCoordinate2D(latitude: 27.9793, longitude: -82.5351), radius: 800, kind: .airport),
        // Top-30 US airports with good OpenStreetMap indoor mapping, bundled after the 2026-11-23
        // audit. Our plan draws (no Mapbox plan is known there). Centre and radius: every terminal
        // and concourse outline and gate, plus ~200 m.
        KnownVenue(name: "Denver International Airport", shortName: "DEN",
                   center: CLLocationCoordinate2D(latitude: 39.8545, longitude: -104.6732), radius: 1_300, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Seattle-Tacoma International Airport", shortName: "SEA",
                   center: CLLocationCoordinate2D(latitude: 47.4439, longitude: -122.3006), radius: 850, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Minneapolis-Saint Paul International Airport", shortName: "MSP",
                   center: CLLocationCoordinate2D(latitude: 44.8836, longitude: -93.2133), radius: 1_950, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "George Bush Intercontinental Airport", shortName: "IAH",
                   center: CLLocationCoordinate2D(latitude: 29.9870, longitude: -95.3419), radius: 1_200, kind: .airport,
                   hasMapboxPlan: false),
        // The rest of the top US airports OpenStreetMap maps inside, bundled on 2026-11-23
        // (branch indoor/experience). Centre and radius: every passenger terminal and concourse
        // outline (not cargo, FBOs or hangars), plus ~250 m. Our plan draws unless Mapbox is seen
        // drawing one there (`IndoorViewModel.mapboxDrawsPlan`).
        KnownVenue(name: "San Diego International Airport", shortName: "SAN",
                   center: CLLocationCoordinate2D(latitude: 32.7324, longitude: -117.1980), radius: 1_050, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Washington Dulles International Airport", shortName: "IAD",
                   center: CLLocationCoordinate2D(latitude: 38.9479, longitude: -77.4475), radius: 1_100, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Harry Reid International Airport", shortName: "LAS",
                   center: CLLocationCoordinate2D(latitude: 36.0835, longitude: -115.1438), radius: 1_300, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Salt Lake City International Airport", shortName: "SLC",
                   center: CLLocationCoordinate2D(latitude: 40.7870, longitude: -111.9855), radius: 900, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Ronald Reagan Washington National Airport", shortName: "DCA",
                   center: CLLocationCoordinate2D(latitude: 38.8525, longitude: -77.0429), radius: 900, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Daniel K. Inouye International Airport", shortName: "HNL",
                   center: CLLocationCoordinate2D(latitude: 21.3328, longitude: -157.9187), radius: 1_150, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Detroit Metropolitan Wayne County Airport", shortName: "DTW",
                   center: CLLocationCoordinate2D(latitude: 42.2162, longitude: -83.3547), radius: 1_950, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Baltimore/Washington International Airport", shortName: "BWI",
                   center: CLLocationCoordinate2D(latitude: 39.1800, longitude: -76.6681), radius: 900, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "San José Mineta International Airport", shortName: "SJC",
                   center: CLLocationCoordinate2D(latitude: 37.3664, longitude: -121.9266), radius: 1_000, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "John Wayne Airport", shortName: "SNA",
                   center: CLLocationCoordinate2D(latitude: 33.6785, longitude: -117.8624), radius: 750, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Sacramento International Airport", shortName: "SMF",
                   center: CLLocationCoordinate2D(latitude: 38.6937, longitude: -121.5906), radius: 700, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Phoenix Sky Harbor International Airport", shortName: "PHX",
                   center: CLLocationCoordinate2D(latitude: 33.4359, longitude: -112.0030), radius: 1_100, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Austin-Bergstrom International Airport", shortName: "AUS",
                   center: CLLocationCoordinate2D(latitude: 30.2021, longitude: -97.6671), radius: 700, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Nashville International Airport", shortName: "BNA",
                   center: CLLocationCoordinate2D(latitude: 36.1304, longitude: -86.6693), radius: 900, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Portland International Airport", shortName: "PDX",
                   center: CLLocationCoordinate2D(latitude: 45.5894, longitude: -122.5936), radius: 800, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Raleigh-Durham International Airport", shortName: "RDU",
                   center: CLLocationCoordinate2D(latitude: 35.8764, longitude: -78.7927), radius: 750, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Kansas City International Airport", shortName: "MCI",
                   center: CLLocationCoordinate2D(latitude: 39.2985, longitude: -94.7209), radius: 600, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Cleveland Hopkins International Airport", shortName: "CLE",
                   center: CLLocationCoordinate2D(latitude: 41.4094, longitude: -81.8395), radius: 800, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Grand Central Terminal", shortName: "Grand Central",
                   center: CLLocationCoordinate2D(latitude: 40.7527, longitude: -73.9772), radius: 230, kind: .station),
        KnownVenue(name: "Penn Station", shortName: "Penn Station",
                   center: CLLocationCoordinate2D(latitude: 40.7506, longitude: -73.9935), radius: 220, kind: .station),
        KnownVenue(name: "Moynihan Train Hall", shortName: "Moynihan",
                   center: CLLocationCoordinate2D(latitude: 40.7518, longitude: -73.9966), radius: 120, kind: .station),
        KnownVenue(name: "Westfield World Trade Center", shortName: "Westfield WTC",
                   center: CLLocationCoordinate2D(latitude: 40.7116, longitude: -74.0110), radius: 170, kind: .mall),
        KnownVenue(name: "Brookfield Place", shortName: "Brookfield Pl",
                   center: CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0155), radius: 200, kind: .mall),
        KnownVenue(name: "Fulton Center", shortName: "Fulton Center",
                   center: CLLocationCoordinate2D(latitude: 40.7104, longitude: -74.0089), radius: 90, kind: .station),
        KnownVenue(name: "The Shops at Hudson Yards", shortName: "Hudson Yards",
                   center: CLLocationCoordinate2D(latitude: 40.7538, longitude: -74.0021), radius: 140, kind: .mall),
        KnownVenue(name: "Port Authority Bus Terminal", shortName: "Port Authority",
                   center: CLLocationCoordinate2D(latitude: 40.7570, longitude: -73.9912), radius: 160, kind: .station),
        KnownVenue(name: "The Shops at Columbus Circle", shortName: "Columbus Circle",
                   center: CLLocationCoordinate2D(latitude: 40.7684, longitude: -73.9827), radius: 110, kind: .mall),
        KnownVenue(name: "Macy's Herald Square", shortName: "Macy's",
                   center: CLLocationCoordinate2D(latitude: 40.7508, longitude: -73.9895), radius: 110, kind: .mall),
        KnownVenue(name: "Atlantic Terminal", shortName: "Atlantic Terminal",
                   center: CLLocationCoordinate2D(latitude: 40.6843, longitude: -73.9772), radius: 150, kind: .station),
        KnownVenue(name: "Jamaica Station", shortName: "Jamaica",
                   center: CLLocationCoordinate2D(latitude: 40.6999, longitude: -73.8080), radius: 160, kind: .station),
        KnownVenue(name: "Newport Centre", shortName: "Newport Centre",
                   center: CLLocationCoordinate2D(latitude: 40.7270, longitude: -74.0355), radius: 180, kind: .mall),
        KnownVenue(name: "Roosevelt Field", shortName: "Roosevelt Field",
                   center: CLLocationCoordinate2D(latitude: 40.7395, longitude: -73.6130), radius: 320, kind: .mall),
        KnownVenue(name: "City Point", shortName: "City Point",
                   center: CLLocationCoordinate2D(latitude: 40.69098, longitude: -73.98293), radius: 105, kind: .mall),
        KnownVenue(name: "Queens Place", shortName: "Queens Place",
                   center: CLLocationCoordinate2D(latitude: 40.73575, longitude: -73.874), radius: 90, kind: .mall),
        KnownVenue(name: "Staten Island Mall", shortName: "SI Mall",
                   center: CLLocationCoordinate2D(latitude: 40.5810, longitude: -74.1660), radius: 320, kind: .mall),
        // The two largest US malls with their stores mapped on floors in OpenStreetMap (bundled
        // by the 2026-11-23 indoor audit); their `shop=mall` outlines draw our plan.
        KnownVenue(name: "Mall of America", shortName: "Mall of America",
                   center: CLLocationCoordinate2D(latitude: 44.8549, longitude: -93.2422), radius: 380, kind: .mall),
        KnownVenue(name: "King of Prussia", shortName: "King of Prussia",
                   center: CLLocationCoordinate2D(latitude: 40.0880, longitude: -75.3920), radius: 500, kind: .mall),
        // More large US malls and stations with their floors mapped in OpenStreetMap, bundled on
        // 2026-11-23 (branch indoor/experience). Centre and radius: the outline plus ~80 m.
        KnownVenue(name: "South Coast Plaza", shortName: "South Coast Plaza",
                   center: CLLocationCoordinate2D(latitude: 33.6911, longitude: -117.8899), radius: 630, kind: .mall),
        KnownVenue(name: "Tysons Corner Center", shortName: "Tysons Corner",
                   center: CLLocationCoordinate2D(latitude: 38.9171, longitude: -77.2213), radius: 410, kind: .mall),
        KnownVenue(name: "Del Amo Fashion Center", shortName: "Del Amo",
                   center: CLLocationCoordinate2D(latitude: 33.8311, longitude: -118.3492), radius: 500, kind: .mall),
        KnownVenue(name: "Ala Moana Center", shortName: "Ala Moana",
                   center: CLLocationCoordinate2D(latitude: 21.2915, longitude: -157.8438), radius: 540, kind: .mall),
        KnownVenue(name: "Fashion Show", shortName: "Fashion Show",
                   center: CLLocationCoordinate2D(latitude: 36.1273, longitude: -115.1715), radius: 420, kind: .mall),
        KnownVenue(name: "NorthPark Center", shortName: "NorthPark",
                   center: CLLocationCoordinate2D(latitude: 32.8685, longitude: -96.7734), radius: 360, kind: .mall),
        KnownVenue(name: "Westfield Valley Fair", shortName: "Valley Fair",
                   center: CLLocationCoordinate2D(latitude: 37.3253, longitude: -121.9454), radius: 390, kind: .mall),
        KnownVenue(name: "Westfield Century City", shortName: "Century City",
                   center: CLLocationCoordinate2D(latitude: 34.0588, longitude: -118.4190), radius: 380, kind: .mall),
        KnownVenue(name: "Prudential Center", shortName: "Prudential Center",
                   center: CLLocationCoordinate2D(latitude: 42.3471, longitude: -71.0797), radius: 410, kind: .mall),
        KnownVenue(name: "Fashion Centre at Pentagon City", shortName: "Pentagon City",
                   center: CLLocationCoordinate2D(latitude: 38.8634, longitude: -77.0605), radius: 310, kind: .mall),
        KnownVenue(name: "Somerset Collection", shortName: "Somerset",
                   center: CLLocationCoordinate2D(latitude: 42.5613, longitude: -83.1841), radius: 380, kind: .mall),
        KnownVenue(name: "Bellevue Square", shortName: "Bellevue Square",
                   center: CLLocationCoordinate2D(latitude: 47.6157, longitude: -122.2036), radius: 300, kind: .mall),
        KnownVenue(name: "Denver Union Station", shortName: "Denver Union",
                   center: CLLocationCoordinate2D(latitude: 39.7532, longitude: -105.0002), radius: 170, kind: .station),
        KnownVenue(name: "Washington Union Station", shortName: "DC Union Station",
                   center: CLLocationCoordinate2D(latitude: 38.8976, longitude: -77.0062), radius: 220, kind: .station),
        KnownVenue(name: "Los Angeles Union Station", shortName: "LA Union Station",
                   center: CLLocationCoordinate2D(latitude: 34.0561, longitude: -118.2358), radius: 200, kind: .station),
        KnownVenue(name: "Ogilvie Transportation Center", shortName: "Ogilvie",
                   center: CLLocationCoordinate2D(latitude: 41.8825, longitude: -87.6405), radius: 150, kind: .station),
        // The remaining large US airports, the biggest US malls and five more stations that
        // OpenStreetMap maps inside, bundled on 2026-11-24 (branch indoor/more-venues). Airports
        // are centred on their terminals; malls on their `shop=mall` outline plus ~150 m.
        KnownVenue(name: "Philadelphia International Airport", shortName: "PHL",
                   center: CLLocationCoordinate2D(latitude: 39.8774, longitude: -75.2441), radius: 1_170, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Charlotte Douglas International Airport", shortName: "CLT",
                   center: CLLocationCoordinate2D(latitude: 35.2217, longitude: -80.9438), radius: 870, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Chicago Midway International Airport", shortName: "MDW",
                   center: CLLocationCoordinate2D(latitude: 41.7867, longitude: -87.7431), radius: 660, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "St. Louis Lambert International Airport", shortName: "STL",
                   center: CLLocationCoordinate2D(latitude: 38.7408, longitude: -90.3609), radius: 1_100, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Pittsburgh International Airport", shortName: "PIT",
                   center: CLLocationCoordinate2D(latitude: 40.4956, longitude: -80.2453), radius: 680, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Indianapolis International Airport", shortName: "IND",
                   center: CLLocationCoordinate2D(latitude: 39.7160, longitude: -86.2965), radius: 620, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Luis Muñoz Marín International Airport", shortName: "SJU",
                   center: CLLocationCoordinate2D(latitude: 18.4382, longitude: -66.0048), radius: 740, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "John Glenn Columbus International Airport", shortName: "CMH",
                   center: CLLocationCoordinate2D(latitude: 39.9980, longitude: -82.8838), radius: 580, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "William P. Hobby Airport", shortName: "HOU",
                   center: CLLocationCoordinate2D(latitude: 29.6538, longitude: -95.2773), radius: 570, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Louisville Muhammad Ali International Airport", shortName: "SDF",
                   center: CLLocationCoordinate2D(latitude: 38.1844, longitude: -85.7407), radius: 560, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Albuquerque International Sunport", shortName: "ABQ",
                   center: CLLocationCoordinate2D(latitude: 35.0429, longitude: -106.6168), radius: 1_020, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Boise Airport", shortName: "BOI",
                   center: CLLocationCoordinate2D(latitude: 43.5683, longitude: -116.2213), radius: 490, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Tucson International Airport", shortName: "TUS",
                   center: CLLocationCoordinate2D(latitude: 32.1209, longitude: -110.9377), radius: 590, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Tulsa International Airport", shortName: "TUL",
                   center: CLLocationCoordinate2D(latitude: 36.1909, longitude: -95.8888), radius: 520, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Dallas Love Field", shortName: "DAL",
                   center: CLLocationCoordinate2D(latitude: 32.8449, longitude: -96.8499), radius: 480, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Birmingham-Shuttlesworth International Airport", shortName: "BHM",
                   center: CLLocationCoordinate2D(latitude: 33.5620, longitude: -86.7525), radius: 520, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Manchester-Boston Regional Airport", shortName: "MHT",
                   center: CLLocationCoordinate2D(latitude: 42.9276, longitude: -71.4385), radius: 430, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Oakland San Francisco Bay Airport", shortName: "OAK",
                   center: CLLocationCoordinate2D(latitude: 37.7113, longitude: -122.2135), radius: 640, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "San Antonio International Airport", shortName: "SAT",
                   center: CLLocationCoordinate2D(latitude: 29.5266, longitude: -98.4718), radius: 590, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Louis Armstrong New Orleans International Airport", shortName: "MSY",
                   center: CLLocationCoordinate2D(latitude: 29.9950, longitude: -90.2567), radius: 630, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Milwaukee Mitchell International Airport", shortName: "MKE",
                   center: CLLocationCoordinate2D(latitude: 42.9483, longitude: -87.9013), radius: 650, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Cincinnati/Northern Kentucky International Airport", shortName: "CVG",
                   center: CLLocationCoordinate2D(latitude: 39.0528, longitude: -84.6554), radius: 700, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Ontario International Airport", shortName: "ONT",
                   center: CLLocationCoordinate2D(latitude: 34.0604, longitude: -117.5949), radius: 1_160, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Bradley International Airport", shortName: "BDL",
                   center: CLLocationCoordinate2D(latitude: 41.9312, longitude: -72.6856), radius: 690, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Westfield Southcenter", shortName: "Southcenter",
                   center: CLLocationCoordinate2D(latitude: 47.4589, longitude: -122.2584), radius: 330, kind: .mall),
        KnownVenue(name: "Gurnee Mills", shortName: "Gurnee Mills",
                   center: CLLocationCoordinate2D(latitude: 42.3893, longitude: -87.9576), radius: 610, kind: .mall),
        KnownVenue(name: "The Shops at Santa Anita", shortName: "Santa Anita",
                   center: CLLocationCoordinate2D(latitude: 34.1349, longitude: -118.0505), radius: 380, kind: .mall),
        KnownVenue(name: "Easton Town Center", shortName: "Easton",
                   center: CLLocationCoordinate2D(latitude: 40.0529, longitude: -82.9109), radius: 920, kind: .mall),
        KnownVenue(name: "Westfield Galleria at Roseville", shortName: "Galleria Roseville",
                   center: CLLocationCoordinate2D(latitude: 38.7739, longitude: -121.2696), radius: 390, kind: .mall),
        KnownVenue(name: "Fashion Outlets of Chicago", shortName: "Fashion Outlets Chicago",
                   center: CLLocationCoordinate2D(latitude: 41.9751, longitude: -87.8671), radius: 260, kind: .mall),
        KnownVenue(name: "Twelve Oaks Mall", shortName: "Twelve Oaks",
                   center: CLLocationCoordinate2D(latitude: 42.4921, longitude: -83.4697), radius: 400, kind: .mall),
        KnownVenue(name: "The Mall at Green Hills", shortName: "Green Hills",
                   center: CLLocationCoordinate2D(latitude: 36.1071, longitude: -86.8164), radius: 340, kind: .mall),
        KnownVenue(name: "Chandler Fashion Center", shortName: "Chandler Fashion",
                   center: CLLocationCoordinate2D(latitude: 33.3017, longitude: -111.8987), radius: 400, kind: .mall),
        KnownVenue(name: "Perimeter Mall", shortName: "Perimeter Mall",
                   center: CLLocationCoordinate2D(latitude: 33.9235, longitude: -84.3413), radius: 380, kind: .mall),
        KnownVenue(name: "Memorial City Mall", shortName: "Memorial City",
                   center: CLLocationCoordinate2D(latitude: 29.7813, longitude: -95.5399), radius: 440, kind: .mall),
        KnownVenue(name: "Mayfair", shortName: "Mayfair",
                   center: CLLocationCoordinate2D(latitude: 43.0638, longitude: -88.0444), radius: 340, kind: .mall),
        KnownVenue(name: "Jordan Creek Town Center", shortName: "Jordan Creek",
                   center: CLLocationCoordinate2D(latitude: 41.5696, longitude: -93.8046), radius: 290, kind: .mall),
        KnownVenue(name: "Washington Square", shortName: "Washington Square",
                   center: CLLocationCoordinate2D(latitude: 45.4500, longitude: -122.7805), radius: 290, kind: .mall),
        KnownVenue(name: "Galleria Dallas", shortName: "Galleria Dallas",
                   center: CLLocationCoordinate2D(latitude: 32.9302, longitude: -96.8196), radius: 290, kind: .mall),
        KnownVenue(name: "Montclair Place", shortName: "Montclair Place",
                   center: CLLocationCoordinate2D(latitude: 34.0868, longitude: -117.6937), radius: 370, kind: .mall),
        KnownVenue(name: "Clackamas Town Center", shortName: "Clackamas",
                   center: CLLocationCoordinate2D(latitude: 45.4358, longitude: -122.5733), radius: 590, kind: .mall),
        KnownVenue(name: "Rosedale Center", shortName: "Rosedale",
                   center: CLLocationCoordinate2D(latitude: 45.0130, longitude: -93.1721), radius: 330, kind: .mall),
        KnownVenue(name: "Eastridge", shortName: "Eastridge",
                   center: CLLocationCoordinate2D(latitude: 37.3252, longitude: -121.8139), radius: 380, kind: .mall),
        KnownVenue(name: "Springfield Town Center", shortName: "Springfield TC",
                   center: CLLocationCoordinate2D(latitude: 38.7745, longitude: -77.1744), radius: 260, kind: .mall),
        KnownVenue(name: "The Mall in Columbia", shortName: "Mall in Columbia",
                   center: CLLocationCoordinate2D(latitude: 39.2158, longitude: -76.8608), radius: 270, kind: .mall),
        KnownVenue(name: "Short Pump Town Center", shortName: "Short Pump",
                   center: CLLocationCoordinate2D(latitude: 37.6561, longitude: -77.6194), radius: 430, kind: .mall),
        KnownVenue(name: "City Creek Center", shortName: "City Creek",
                   center: CLLocationCoordinate2D(latitude: 40.7683, longitude: -111.8911), radius: 320, kind: .mall),
        KnownVenue(name: "Arden Fair", shortName: "Arden Fair",
                   center: CLLocationCoordinate2D(latitude: 38.6016, longitude: -121.4274), radius: 380, kind: .mall),
        KnownVenue(name: "Ross Park Mall", shortName: "Ross Park",
                   center: CLLocationCoordinate2D(latitude: 40.5431, longitude: -80.0075), radius: 390, kind: .mall),
        KnownVenue(name: "Stonestown Galleria", shortName: "Stonestown",
                   center: CLLocationCoordinate2D(latitude: 37.7280, longitude: -122.4772), radius: 200, kind: .mall),
        KnownVenue(name: "Hillsdale Shopping Center", shortName: "Hillsdale",
                   center: CLLocationCoordinate2D(latitude: 37.5373, longitude: -122.3003), radius: 250, kind: .mall),
        KnownVenue(name: "Danbury Fair", shortName: "Danbury Fair",
                   center: CLLocationCoordinate2D(latitude: 41.3794, longitude: -73.4805), radius: 670, kind: .mall),
        KnownVenue(name: "Fashion Island", shortName: "Fashion Island",
                   center: CLLocationCoordinate2D(latitude: 33.6159, longitude: -117.8755), radius: 520, kind: .mall),
        KnownVenue(name: "Westfield Plaza Bonita", shortName: "Plaza Bonita",
                   center: CLLocationCoordinate2D(latitude: 32.6561, longitude: -117.0658), radius: 360, kind: .mall),
        KnownVenue(name: "San Francisco Ferry Building", shortName: "Ferry Building",
                   center: CLLocationCoordinate2D(latitude: 37.7955, longitude: -122.3934), radius: 200, kind: .mall),
        KnownVenue(name: "Westfield Oakridge", shortName: "Oakridge",
                   center: CLLocationCoordinate2D(latitude: 37.2525, longitude: -121.8628), radius: 400, kind: .mall),
        KnownVenue(name: "Westfield Culver City", shortName: "Culver City",
                   center: CLLocationCoordinate2D(latitude: 33.9856, longitude: -118.3932), radius: 360, kind: .mall),
        KnownVenue(name: "Crabtree Valley Mall", shortName: "Crabtree",
                   center: CLLocationCoordinate2D(latitude: 35.8405, longitude: -78.6800), radius: 390, kind: .mall),
        KnownVenue(name: "Willow Grove Park", shortName: "Willow Grove",
                   center: CLLocationCoordinate2D(latitude: 40.1402, longitude: -75.1234), radius: 320, kind: .mall),
        KnownVenue(name: "Scottsdale Fashion Square", shortName: "Scottsdale Fashion",
                   center: CLLocationCoordinate2D(latitude: 33.5030, longitude: -111.9304), radius: 580, kind: .mall),
        KnownVenue(name: "CambridgeSide", shortName: "CambridgeSide",
                   center: CLLocationCoordinate2D(latitude: 42.3681, longitude: -71.0763), radius: 240, kind: .mall),
        KnownVenue(name: "Beverly Center", shortName: "Beverly Center",
                   center: CLLocationCoordinate2D(latitude: 34.0749, longitude: -118.3779), radius: 270, kind: .mall),
        KnownVenue(name: "International Market Place", shortName: "Intl Market Place",
                   center: CLLocationCoordinate2D(latitude: 21.2784, longitude: -157.8263), radius: 130, kind: .mall),
        KnownVenue(name: "Santa Monica Place", shortName: "Santa Monica Place",
                   center: CLLocationCoordinate2D(latitude: 34.0136, longitude: -118.4938), radius: 250, kind: .mall),
        KnownVenue(name: "The Forum Shops at Caesars", shortName: "Forum Shops",
                   center: CLLocationCoordinate2D(latitude: 36.1189, longitude: -115.1758), radius: 360, kind: .mall),
        KnownVenue(name: "Providence Place", shortName: "Providence Place",
                   center: CLLocationCoordinate2D(latitude: 41.8276, longitude: -71.4166), radius: 290, kind: .mall),
        KnownVenue(name: "Walden Galleria", shortName: "Walden Galleria",
                   center: CLLocationCoordinate2D(latitude: 42.9138, longitude: -78.7621), radius: 360, kind: .mall),
        KnownVenue(name: "The Shops at Crystals", shortName: "Crystals",
                   center: CLLocationCoordinate2D(latitude: 36.1077, longitude: -115.1745), radius: 220, kind: .mall),
        KnownVenue(name: "CoolSprings Galleria", shortName: "CoolSprings",
                   center: CLLocationCoordinate2D(latitude: 35.9573, longitude: -86.8140), radius: 380, kind: .mall),
        KnownVenue(name: "Flatiron Crossing", shortName: "Flatiron Crossing",
                   center: CLLocationCoordinate2D(latitude: 39.9331, longitude: -105.1338), radius: 310, kind: .mall),
        KnownVenue(name: "Royal Hawaiian Center", shortName: "Royal Hawaiian",
                   center: CLLocationCoordinate2D(latitude: 21.2784, longitude: -157.8288), radius: 220, kind: .mall),
        KnownVenue(name: "Coronado Center", shortName: "Coronado Center",
                   center: CLLocationCoordinate2D(latitude: 35.1071, longitude: -106.5729), radius: 380, kind: .mall),
        KnownVenue(name: "Woodland Hills Mall", shortName: "Woodland Hills",
                   center: CLLocationCoordinate2D(latitude: 36.0633, longitude: -95.8819), radius: 540, kind: .mall),
        KnownVenue(name: "Park City Center", shortName: "Park City Center",
                   center: CLLocationCoordinate2D(latitude: 40.0672, longitude: -76.3390), radius: 430, kind: .mall),
        KnownVenue(name: "The Mall at Fairfield Commons", shortName: "Fairfield Commons",
                   center: CLLocationCoordinate2D(latitude: 39.7673, longitude: -84.0566), radius: 350, kind: .mall),
        KnownVenue(name: "Boise Towne Square", shortName: "Boise Towne Square",
                   center: CLLocationCoordinate2D(latitude: 43.6087, longitude: -116.2781), radius: 350, kind: .mall),
        KnownVenue(name: "Pheasant Lane Mall", shortName: "Pheasant Lane",
                   center: CLLocationCoordinate2D(latitude: 42.7013, longitude: -71.4369), radius: 240, kind: .mall),
        KnownVenue(name: "Dayton Mall", shortName: "Dayton Mall",
                   center: CLLocationCoordinate2D(latitude: 39.6340, longitude: -84.2205), radius: 440, kind: .mall),
        KnownVenue(name: "Salesforce Transit Center", shortName: "Salesforce Transit",
                   center: CLLocationCoordinate2D(latitude: 37.7891, longitude: -122.3969), radius: 320, kind: .station),
        KnownVenue(name: "Chicago Union Station", shortName: "Chicago Union Station",
                   center: CLLocationCoordinate2D(latitude: 41.8787, longitude: -87.6392), radius: 150, kind: .station),
        KnownVenue(name: "South Station", shortName: "South Station",
                   center: CLLocationCoordinate2D(latitude: 42.3507, longitude: -71.0555), radius: 280, kind: .station),
        KnownVenue(name: "North Station", shortName: "North Station",
                   center: CLLocationCoordinate2D(latitude: 42.3663, longitude: -71.0621), radius: 190, kind: .station),
        KnownVenue(name: "Back Bay Station", shortName: "Back Bay",
                   center: CLLocationCoordinate2D(latitude: 42.3474, longitude: -71.0753), radius: 140, kind: .station),
        // An arena whose concourses OSM maps inside (fetch_indoor_venues.HALLS).
        KnownVenue(name: "Capital One Arena", shortName: "Capital One Arena",
                   center: CLLocationCoordinate2D(latitude: 38.8981, longitude: -77.0210), radius: 150, kind: .other),
    ]
}
