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

    /// The venue under `coordinate`: the one whose own ground holds the point (`outlines`), else the one whose
    /// circle does. Where circles overlap, the smallest if one venue stands inside the other (Jewel in Changi
    /// Airport), else the nearest centre (malls side by side). Reads the live directory: bundled venues plus
    /// whatever the `venues` table has added since.
    @MainActor
    static func at(_ coordinate: CLLocationCoordinate2D) -> KnownVenue? {
        at(coordinate, in: VenueDirectory.shared.venues)
    }

    nonisolated static func at(_ coordinate: CLLocationCoordinate2D, in venues: [KnownVenue]) -> KnownVenue? {
        // Its own ground can reach past a venue's circle (the station gallery in Warsaw).
        let near = venues.filter { $0.distance(to: coordinate) <= $0.radius * 2 }
        if let owner = near.first(where: { $0.ownsGround(at: coordinate) }) { return owner }
        let held = near.filter { $0.distance(to: coordinate) <= $0.radius }
        guard held.count > 1, let smallest = held.min(by: { $0.radius < $1.radius }) else { return held.first }
        return held.filter { $0 == smallest || !$0.nests(with: smallest) }
            .min { $0.distance(to: coordinate) < $1.distance(to: coordinate) }
    }

    nonisolated func distance(to coordinate: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: center.latitude, longitude: center.longitude)
            .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
    }

    /// One stands inside the other: the bigger circle holds the smaller one out to half its radius. Holding
    /// only its centre is a neighbour (Emporium beside Melbourne Central, Złote Tarasy beside its station).
    nonisolated func nests(with other: KnownVenue) -> Bool {
        distance(to: other.center) + min(radius, other.radius) / 2 <= max(radius, other.radius)
    }

    /// Where two venues touch, circles can't tell them apart: each one's own ground. From OpenStreetMap's
    /// retail areas (ways 344004792, 64622193, 64622187, 367870683 and 365218045) and Warszawa Centralna's
    /// railway land (way 575701389) with the end of its northern gallery (134703241), within 4 m along the lines
    /// between them.
    /// The corners of 365218045 and 575701389 on Aleja Jana Pawła II are left out: a road project's drawings are
    /// their source.
    nonisolated private static let outlines: [String: [CLLocationCoordinate2D]] = [
        "The Arbors": [(33.62092, -117.70272), (33.62193, -117.70388), (33.61908, -117.70673), (33.61861, -117.70612),
                       (33.61734, -117.70490), (33.61737, -117.70475), (33.61993, -117.70160)],
        "The Orchard": [(33.61728, -117.70420), (33.61977, -117.70113), (33.61913, -117.69967), (33.61597, -117.70169),
                        (33.61630, -117.70239), (33.61559, -117.70284), (33.61571, -117.70310), (33.61603, -117.70360),
                        (33.61631, -117.70391), (33.61672, -117.70423), (33.61694, -117.70394)],
        "Lake Forest Marketplace": [(33.61882, -117.70678), (33.61840, -117.70625), (33.61720, -117.70518), (33.61703, -117.70524),
                                    (33.61625, -117.70620), (33.61802, -117.70779), (33.61892, -117.70693)],
        "Bell Tower Plaza": [(33.62092, -117.70272), (33.61993, -117.70160), (33.62051, -117.70091), (33.62061, -117.70088),
                             (33.62105, -117.70128), (33.62179, -117.70166)],
        "Warszawa Centralna": [(52.22909, 21.00155), (52.22874, 21.00182), (52.22836, 21.00203), (52.22823, 21.00227),
                               (52.22815, 21.00255), (52.22839, 21.00396), (52.22852, 21.00453), (52.22869, 21.00487),
                               (52.22884, 21.00493), (52.22951, 21.00453), (52.22971, 21.00530), (52.22981, 21.00522),
                               (52.22971, 21.00441), (52.22968, 21.00420), (52.22964, 21.00422)],
        "Złote Tarasy": [(52.22948, 21.00133), (52.22909, 21.00155), (52.22964, 21.00422), (52.22968, 21.00420),
                         (52.22971, 21.00431), (52.23013, 21.00408), (52.23018, 21.00417), (52.23062, 21.00392),
                         (52.23057, 21.00368), (52.23103, 21.00342), (52.23048, 21.00090)],
    ].mapValues { $0.map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) } }

    nonisolated var hasOutline: Bool { Self.outlines[name] != nil }

    /// Whether `coordinate` is on the venue's own ground, or within `margin` metres of it. False without an outline.
    nonisolated func ownsGround(at coordinate: CLLocationCoordinate2D, margin: CLLocationDistance = 0) -> Bool {
        guard let ring = Self.outlines[name] else { return false }
        if IndoorViewModel.contains(ring, coordinate) { return true }
        guard margin > 0 else { return false }
        let perLatitude = 111_320.0, perLongitude = perLatitude * cos(coordinate.latitude * .pi / 180)
        let corners = ring.map { (x: ($0.longitude - coordinate.longitude) * perLongitude, y: ($0.latitude - coordinate.latitude) * perLatitude) }
        return zip(corners, corners.dropFirst() + [corners[0]]).contains { a, b in
            let dx = b.x - a.x, dy = b.y - a.y
            let along = min(max(-(a.x * dx + a.y * dy) / (dx * dx + dy * dy), 0), 1)
            return hypot(a.x + along * dx, a.y + along * dy) <= margin
        }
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

    static let bundled: [KnownVenue] = home + world

    /// Public buildings whose outlines carry no tag that says so (`IndoorMapParsing.isPublicBuilding`): a museum, a
    /// college's student services, a school for the blind (#233).
    nonisolated static let publicBuildings: Set<String> = ["Getty Villa", "DTCC Wynn Student Services Center", "Braille Institute", "Shedd Aquarium"]

    /// Names of the bundled public buildings (`.other`), as their outlines in the published cells carry them.
    nonisolated static let hallNames = Set(bundled.filter { $0.kind == .other }.map(\.name))

    /// Listed by hand; the world's others are in `WorldVenues.swift`.
    private static let home: [KnownVenue] = [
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
                   center: CLLocationCoordinate2D(latitude: 40.7270, longitude: -74.0376), radius: 240, kind: .mall),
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
        KnownVenue(name: "San Jose McEnery Convention Center", shortName: "San Jose McEnery Convention Center",
                   center: CLLocationCoordinate2D(latitude: 37.3290, longitude: -121.8888), radius: 220, kind: .other),
        KnownVenue(name: "Coors Field", shortName: "Coors Field",
                   center: CLLocationCoordinate2D(latitude: 39.7560, longitude: -104.9941), radius: 240, kind: .other),
        KnownVenue(name: "ArtsQuest Center at SteelStacks", shortName: "ArtsQuest Center at SteelStacks",
                   center: CLLocationCoordinate2D(latitude: 40.6140, longitude: -75.3676), radius: 60, kind: .other),
        // Student unions and casino resorts, listed as halls (#182, batch 18).
        KnownVenue(name: "Kent State Student Center", shortName: "Kent State Student Center",
                   center: CLLocationCoordinate2D(latitude: 41.1476, longitude: -81.3431), radius: 140, kind: .other),
        KnownVenue(name: "Bowen-Thompson Student Union", shortName: "Bowen-Thompson Student Union",
                   center: CLLocationCoordinate2D(latitude: 41.3774, longitude: -83.6408), radius: 100, kind: .other),
        KnownVenue(name: "Russell House University Union", shortName: "Russell House University Union",
                   center: CLLocationCoordinate2D(latitude: 33.9965, longitude: -81.0272), radius: 100, kind: .other),
        KnownVenue(name: "Tresidder Memorial Union", shortName: "Tresidder Memorial Union",
                   center: CLLocationCoordinate2D(latitude: 37.4242, longitude: -122.1710), radius: 80, kind: .other),
        KnownVenue(name: "Carlton Union Building", shortName: "Carlton Union Building",
                   center: CLLocationCoordinate2D(latitude: 29.0366, longitude: -81.3019), radius: 80, kind: .other),
        KnownVenue(name: "University Center River Falls", shortName: "University Center River Falls",
                   center: CLLocationCoordinate2D(latitude: 44.8522, longitude: -92.6212), radius: 80, kind: .other),
        KnownVenue(name: "UCSB University Center", shortName: "UCSB University Center",
                   center: CLLocationCoordinate2D(latitude: 34.4116, longitude: -119.8479), radius: 100, kind: .other),
        KnownVenue(name: "Cohon University Center", shortName: "Cohon University Center",
                   center: CLLocationCoordinate2D(latitude: 40.4435, longitude: -79.9421), radius: 120, kind: .other),
        KnownVenue(name: "Ilani Casino Resort", shortName: "Ilani Casino Resort",
                   center: CLLocationCoordinate2D(latitude: 45.8534, longitude: -122.7071), radius: 180, kind: .other),
        KnownVenue(name: "Grand Sierra Resort", shortName: "Grand Sierra Resort",
                   center: CLLocationCoordinate2D(latitude: 39.5236, longitude: -119.7789), radius: 240, kind: .other),
        KnownVenue(name: "Hard Rock Hotel and Casino Atlantic City", shortName: "Hard Rock Hotel and Casino Atlantic City",
                   center: CLLocationCoordinate2D(latitude: 39.3601, longitude: -74.4199), radius: 280, kind: .other),
        // Campus buildings, a hospital and an office park with clinics, listed as halls (#182, batch 19).
        KnownVenue(name: "Kent State University Library", shortName: "Kent State University Library",
                   center: CLLocationCoordinate2D(latitude: 41.1466, longitude: -81.3425), radius: 100, kind: .other),
        KnownVenue(name: "Bowman Hall", shortName: "Bowman Hall",
                   center: CLLocationCoordinate2D(latitude: 41.1484, longitude: -81.3465), radius: 100, kind: .other),
        KnownVenue(name: "BGSU Fine Arts Center", shortName: "BGSU Fine Arts Center",
                   center: CLLocationCoordinate2D(latitude: 41.3766, longitude: -83.6337), radius: 100, kind: .other),
        KnownVenue(name: "BGSU Health and Human Services", shortName: "BGSU Health and Human Services",
                   center: CLLocationCoordinate2D(latitude: 41.3786, longitude: -83.6351), radius: 60, kind: .other),
        KnownVenue(name: "UCHealth Memorial Hospital North", shortName: "UCHealth Memorial Hospital North",
                   center: CLLocationCoordinate2D(latitude: 38.9673, longitude: -104.7552), radius: 160, kind: .other),
        // Buildings of medical offices, listed as halls (#182, batch 20).
        KnownVenue(name: "Wendover Medical Center", shortName: "Wendover Medical Center",
                   center: CLLocationCoordinate2D(latitude: 36.0887, longitude: -79.7859), radius: 80, kind: .other),
        KnownVenue(name: "Corporate Commons Three", shortName: "Corporate Commons Three",
                   center: CLLocationCoordinate2D(latitude: 40.6044, longitude: -74.1807), radius: 100, kind: .other),
        // Medical and office buildings, listed as halls (#182, batch 21).
        KnownVenue(name: "Meridian Pavilion", shortName: "Meridian Pavilion",
                   center: CLLocationCoordinate2D(latitude: 47.7089, longitude: -122.3346), radius: 60, kind: .other),
        KnownVenue(name: "Goodlette Medical Park", shortName: "Goodlette Medical Park",
                   center: CLLocationCoordinate2D(latitude: 26.1568, longitude: -81.7917), radius: 60, kind: .other),
        KnownVenue(name: "Fifty West Fairfax", shortName: "Fifty West Fairfax",
                   center: CLLocationCoordinate2D(latitude: 38.8718, longitude: -77.3690), radius: 60, kind: .other),
        KnownVenue(name: "Research One", shortName: "Research One",
                   center: CLLocationCoordinate2D(latitude: 38.9554, longitude: -104.7311), radius: 60, kind: .other),
        // A student center, listed as a hall (#182, batch 22).
        KnownVenue(name: "Taggart Student Center", shortName: "Taggart Student Center",
                   center: CLLocationCoordinate2D(latitude: 41.7430, longitude: -111.8133), radius: 100, kind: .other),
        // Campus and public buildings, listed as halls (#182, batch 30).
        KnownVenue(name: "Manhattan Area Technical College", shortName: "Manhattan Tech",
                   center: CLLocationCoordinate2D(latitude: 39.1975, longitude: -96.6157), radius: 90, kind: .other),
        KnownVenue(name: "J.E.R. Chilton YMCA at Rockwall", shortName: "Rockwall YMCA",
                   center: CLLocationCoordinate2D(latitude: 32.9450, longitude: -96.4602), radius: 40, kind: .other),
        KnownVenue(name: "Brier Creek Medical Complex", shortName: "Brier Creek Medical",
                   center: CLLocationCoordinate2D(latitude: 35.9178, longitude: -78.7801), radius: 40, kind: .other),
        // Campus and public buildings, listed as halls (#182, batch 29).
        KnownVenue(name: "Home2 Suites Shepherdsville", shortName: "Home2 Suites",
                   center: CLLocationCoordinate2D(latitude: 38.0665, longitude: -85.6945), radius: 40, kind: .other),
        KnownVenue(name: "Hampton Inn Louisville I-65 @ Brooks Rd.", shortName: "Hampton Inn",
                   center: CLLocationCoordinate2D(latitude: 38.0628, longitude: -85.7040), radius: 40, kind: .other),
        KnownVenue(name: "Durham Technical Community College Orange Campus", shortName: "Durham Tech Orange",
                   center: CLLocationCoordinate2D(latitude: 36.0411, longitude: -79.0928), radius: 40, kind: .other),
        KnownVenue(name: "Santiago Canyon College Humanities", shortName: "Humanities",
                   center: CLLocationCoordinate2D(latitude: 33.7961, longitude: -117.7659), radius: 60, kind: .other),
        KnownVenue(name: "Driftmier Engineering Center", shortName: "Driftmier Center",
                   center: CLLocationCoordinate2D(latitude: 33.9388, longitude: -83.3750), radius: 100, kind: .other),
        KnownVenue(name: "Santiago Canyon College Science", shortName: "Science",
                   center: CLLocationCoordinate2D(latitude: 33.7955, longitude: -117.7656), radius: 60, kind: .other),
        KnownVenue(name: "Comfort Inn Humboldt Bay", shortName: "Comfort Inn",
                   center: CLLocationCoordinate2D(latitude: 40.7679, longitude: -124.1922), radius: 40, kind: .other),
        KnownVenue(name: "Gateway Technical College IMET Center", shortName: "IMET Center",
                   center: CLLocationCoordinate2D(latitude: 42.7084, longitude: -87.9140), radius: 70, kind: .other),
        KnownVenue(name: "Good Shepherd Hyland Center", shortName: "Hyland Center",
                   center: CLLocationCoordinate2D(latitude: 40.5927, longitude: -75.4638), radius: 50, kind: .other),
        KnownVenue(name: "Arrabelle at Vail", shortName: "Arrabelle at Vail",
                   center: CLLocationCoordinate2D(latitude: 39.6434, longitude: -106.3884), radius: 50, kind: .other),
        KnownVenue(name: "The Lodge at Vail", shortName: "The Lodge at Vail",
                   center: CLLocationCoordinate2D(latitude: 39.6402, longitude: -106.3748), radius: 70, kind: .other),
        // Campus and public buildings, listed as halls (#182, batch 28).
        KnownVenue(name: "Braille Institute", shortName: "Braille Institute",
                   center: CLLocationCoordinate2D(latitude: 33.8391, longitude: -117.9852), radius: 40, kind: .other),
        KnownVenue(name: "DTCC Wynn Student Services Center", shortName: "Wynn Center",
                   center: CLLocationCoordinate2D(latitude: 35.9732, longitude: -78.8812), radius: 50, kind: .other),
        KnownVenue(name: "Wyndham Grand Pittsburgh Downtown", shortName: "Wyndham Grand",
                   center: CLLocationCoordinate2D(latitude: 40.4417, longitude: -80.0064), radius: 60, kind: .other),
        KnownVenue(name: "Shedd Aquarium", shortName: "Shedd Aquarium",
                   center: CLLocationCoordinate2D(latitude: 41.8676, longitude: -87.6137), radius: 90, kind: .other),
        KnownVenue(name: "Anthem Community Church", shortName: "Anthem Community Church",
                   center: CLLocationCoordinate2D(latitude: 35.9941, longitude: -115.1025), radius: 40, kind: .other),
        KnownVenue(name: "Lynchburg City Hall", shortName: "Lynchburg City Hall",
                   center: CLLocationCoordinate2D(latitude: 37.4141, longitude: -79.1426), radius: 40, kind: .other),
        KnownVenue(name: "Kirner-Johnson Building", shortName: "Kirner-Johnson Building",
                   center: CLLocationCoordinate2D(latitude: 43.0484, longitude: -75.4094), radius: 70, kind: .other),
        // Campus and public buildings, listed as halls (#182, batch 27).
        KnownVenue(name: "Henderson Multigenerational Center", shortName: "Multigenerational Center",
                   center: CLLocationCoordinate2D(latitude: 36.0192, longitude: -115.0789), radius: 90, kind: .other),
        KnownVenue(name: "Getty Villa", shortName: "Getty Villa",
                   center: CLLocationCoordinate2D(latitude: 34.0455, longitude: -118.5648), radius: 50, kind: .other),
        KnownVenue(name: "Centre Church", shortName: "Centre Church",
                   center: CLLocationCoordinate2D(latitude: 38.8328, longitude: -77.4705), radius: 80, kind: .other),
        KnownVenue(name: "Warren M. Lee Center for the Fine Arts", shortName: "Warren M. Lee Center",
                   center: CLLocationCoordinate2D(latitude: 42.7888, longitude: -96.9233), radius: 80, kind: .other),
        KnownVenue(name: "Brentwood Library", shortName: "Brentwood Library",
                   center: CLLocationCoordinate2D(latitude: 35.9946, longitude: -86.7896), radius: 90, kind: .other),
        KnownVenue(name: "Engineering and Computer Science West", shortName: "ECSW",
                   center: CLLocationCoordinate2D(latitude: 32.9861, longitude: -96.7517), radius: 70, kind: .other),
        // Campus buildings at Bowling Green State University, listed as halls (#182, batch 26).
        KnownVenue(name: "Life Science Building", shortName: "Life Science Building",
                   center: CLLocationCoordinate2D(latitude: 41.3799, longitude: -83.6407), radius: 50, kind: .other),
        KnownVenue(name: "Psychology Building", shortName: "Psychology Building",
                   center: CLLocationCoordinate2D(latitude: 41.3805, longitude: -83.6398), radius: 40, kind: .other),
        // Campus and public buildings, listed as halls (#182, batch 25).
        KnownVenue(name: "Tarrant County College Southeast", shortName: "TCC Southeast",
                   center: CLLocationCoordinate2D(latitude: 32.6391, longitude: -97.0715), radius: 200, kind: .other),
        KnownVenue(name: "Health, Science, and Technology Building", shortName: "Health, Science, and Technology Building",
                   center: CLLocationCoordinate2D(latitude: 40.6096, longitude: -75.3766), radius: 50, kind: .other),
        KnownVenue(name: "Southwest Justice Center", shortName: "Southwest Justice Center",
                   center: CLLocationCoordinate2D(latitude: 33.5821, longitude: -117.1209), radius: 70, kind: .other),
        KnownVenue(name: "Cedar Point Center", shortName: "Cedar Point Center",
                   center: CLLocationCoordinate2D(latitude: 41.3968, longitude: -82.5948), radius: 50, kind: .other),
        KnownVenue(name: "Foundation Hall", shortName: "Foundation Hall",
                   center: CLLocationCoordinate2D(latitude: 41.3975, longitude: -82.5942), radius: 40, kind: .other),
        KnownVenue(name: "Hayes Hall", shortName: "Hayes Hall",
                   center: CLLocationCoordinate2D(latitude: 41.3779, longitude: -83.6396), radius: 40, kind: .other),
        KnownVenue(name: "Central Hall", shortName: "Central Hall",
                   center: CLLocationCoordinate2D(latitude: 41.3771, longitude: -83.6377), radius: 60, kind: .other),
        KnownVenue(name: "Vista Grande Dining Complex", shortName: "Vista Grande Dining Complex",
                   center: CLLocationCoordinate2D(latitude: 35.2993, longitude: -120.6559), radius: 60, kind: .other),
        // Student centers, listed as halls (#182, batch 23).
        KnownVenue(name: "Hinds University Center", shortName: "Hinds University Center",
                   center: CLLocationCoordinate2D(latitude: 35.3112, longitude: -83.1828), radius: 60, kind: .other),
        KnownVenue(name: "UT Dallas Student Union", shortName: "UT Dallas Student Union",
                   center: CLLocationCoordinate2D(latitude: 32.9867, longitude: -96.7489), radius: 100, kind: .other),
        KnownVenue(name: "UW-Stout Memorial Student Center", shortName: "UW-Stout Memorial Student Center",
                   center: CLLocationCoordinate2D(latitude: 44.8731, longitude: -91.9265), radius: 80, kind: .other),
        // Outside the US, and two more US halls (#144): the airports, stations and malls whose insides
        // OpenStreetMap maps well enough for a plan. Mapbox draws these airports' plans itself, but for
        // Copenhagen's. Radii as above.
        KnownVenue(name: "Zurich Airport", shortName: "ZRH",
                   center: CLLocationCoordinate2D(latitude: 47.4554, longitude: 8.5573), radius: 1_030, kind: .airport),
        KnownVenue(name: "Singapore Changi Airport", shortName: "SIN",
                   center: CLLocationCoordinate2D(latitude: 1.3545, longitude: 103.9884), radius: 1_620, kind: .airport),
        KnownVenue(name: "Frankfurt Airport", shortName: "FRA",
                   center: CLLocationCoordinate2D(latitude: 50.0481, longitude: 8.5705), radius: 1_080, kind: .airport),
        KnownVenue(name: "Munich Airport", shortName: "MUC",
                   center: CLLocationCoordinate2D(latitude: 48.3537, longitude: 11.7882), radius: 1_010, kind: .airport),
        KnownVenue(name: "Copenhagen Airport", shortName: "CPH",
                   center: CLLocationCoordinate2D(latitude: 55.6268, longitude: 12.6442), radius: 1_130, kind: .airport,
                   hasMapboxPlan: false),
        KnownVenue(name: "Amsterdam Airport Schiphol", shortName: "AMS",
                   center: CLLocationCoordinate2D(latitude: 52.3086, longitude: 4.7633), radius: 950, kind: .airport),
        KnownVenue(name: "Paris Charles de Gaulle Airport", shortName: "CDG",
                   center: CLLocationCoordinate2D(latitude: 49.0072, longitude: 2.5717), radius: 1_460, kind: .airport),
        KnownVenue(name: "Paris Orly Airport", shortName: "ORY",
                   center: CLLocationCoordinate2D(latitude: 48.7277, longitude: 2.3662), radius: 940, kind: .airport),
        KnownVenue(name: "Heathrow Airport", shortName: "LHR",
                   center: CLLocationCoordinate2D(latitude: 51.4712, longitude: -0.4666), radius: 1_910, kind: .airport),
        KnownVenue(name: "Gatwick Airport", shortName: "LGW",
                   center: CLLocationCoordinate2D(latitude: 51.1587, longitude: -0.1714), radius: 1_040, kind: .airport),
        KnownVenue(name: "Vienna International Airport", shortName: "VIE",
                   center: CLLocationCoordinate2D(latitude: 48.1195, longitude: 16.5633), radius: 780, kind: .airport),
        KnownVenue(name: "Berlin Brandenburg Airport", shortName: "BER",
                   center: CLLocationCoordinate2D(latitude: 52.3644, longitude: 13.5099), radius: 640, kind: .airport),
        KnownVenue(name: "Düsseldorf Airport", shortName: "DUS",
                   center: CLLocationCoordinate2D(latitude: 51.2794, longitude: 6.7649), radius: 600, kind: .airport),
        KnownVenue(name: "Hamburg Airport", shortName: "HAM",
                   center: CLLocationCoordinate2D(latitude: 53.6316, longitude: 10.0045), radius: 600, kind: .airport),
        KnownVenue(name: "Barcelona–El Prat Airport", shortName: "BCN",
                   center: CLLocationCoordinate2D(latitude: 41.289, longitude: 2.0761), radius: 840, kind: .airport),
        KnownVenue(name: "Madrid–Barajas Airport", shortName: "MAD",
                   center: CLLocationCoordinate2D(latitude: 40.4914, longitude: -3.5916), radius: 830, kind: .airport),
        KnownVenue(name: "Vancouver International Airport", shortName: "YVR",
                   center: CLLocationCoordinate2D(latitude: 49.1949, longitude: -123.1796), radius: 800, kind: .airport),
        KnownVenue(name: "Tokyo Haneda Airport", shortName: "HND",
                   center: CLLocationCoordinate2D(latitude: 35.55, longitude: 139.7792), radius: 1_530, kind: .airport),
        KnownVenue(name: "Hong Kong International Airport", shortName: "HKG",
                   center: CLLocationCoordinate2D(latitude: 22.3139, longitude: 113.9315), radius: 1_120, kind: .airport),
        KnownVenue(name: "Sydney Airport", shortName: "SYD",
                   center: CLLocationCoordinate2D(latitude: -33.9359, longitude: 151.1708), radius: 1_030, kind: .airport),
        KnownVenue(name: "Westfield Forum des Halles", shortName: "Forum des Halles",
                   center: CLLocationCoordinate2D(latitude: 48.8619, longitude: 2.3471), radius: 230, kind: .mall),
        KnownVenue(name: "Westfield Les 4 Temps", shortName: "Les 4 Temps",
                   center: CLLocationCoordinate2D(latitude: 48.8906, longitude: 2.2378), radius: 300, kind: .mall),
        KnownVenue(name: "Metropolis at Metrotown", shortName: "Metrotown",
                   center: CLLocationCoordinate2D(latitude: 49.2264, longitude: -122.9998), radius: 410, kind: .mall),
        KnownVenue(name: "CF Pacific Centre", shortName: "CF Pacific Centre",
                   center: CLLocationCoordinate2D(latitude: 49.2834, longitude: -123.1177), radius: 280, kind: .mall),
        KnownVenue(name: "The Trafford Centre", shortName: "Trafford Centre",
                   center: CLLocationCoordinate2D(latitude: 53.4653, longitude: -2.3484), radius: 370, kind: .mall),
        KnownVenue(name: "Bullring", shortName: "Bullring",
                   center: CLLocationCoordinate2D(latitude: 52.4773, longitude: -1.8952), radius: 260, kind: .mall),
        KnownVenue(name: "Union Station", shortName: "Union Station",
                   center: CLLocationCoordinate2D(latitude: 43.6447, longitude: -79.3804), radius: 270, kind: .station),
        KnownVenue(name: "King's Cross St Pancras", shortName: "King's Cross",
                   center: CLLocationCoordinate2D(latitude: 51.532, longitude: -0.1266), radius: 340, kind: .station),
        KnownVenue(name: "London Paddington", shortName: "Paddington",
                   center: CLLocationCoordinate2D(latitude: 51.5173, longitude: -0.1775), radius: 210, kind: .station),
        KnownVenue(name: "London Waterloo", shortName: "Waterloo",
                   center: CLLocationCoordinate2D(latitude: 51.502, longitude: -0.1133), radius: 290, kind: .station),
        KnownVenue(name: "London Liverpool Street", shortName: "Liverpool Street",
                   center: CLLocationCoordinate2D(latitude: 51.5186, longitude: -0.0815), radius: 160, kind: .station),
        KnownVenue(name: "London Bridge", shortName: "London Bridge",
                   center: CLLocationCoordinate2D(latitude: 51.5041, longitude: -0.0843), radius: 310, kind: .station),
        KnownVenue(name: "London Victoria", shortName: "Victoria",
                   center: CLLocationCoordinate2D(latitude: 51.495, longitude: -0.1441), radius: 280, kind: .station),
        KnownVenue(name: "Gare du Nord", shortName: "Gare du Nord",
                   center: CLLocationCoordinate2D(latitude: 48.8809, longitude: 2.3554), radius: 170, kind: .station),
        KnownVenue(name: "Gare de l'Est", shortName: "Gare de l'Est",
                   center: CLLocationCoordinate2D(latitude: 48.8769, longitude: 2.3595), radius: 140, kind: .station),
        KnownVenue(name: "Gare de Lyon", shortName: "Gare de Lyon",
                   center: CLLocationCoordinate2D(latitude: 48.8444, longitude: 2.3748), radius: 180, kind: .station),
        KnownVenue(name: "Gare Montparnasse", shortName: "Gare Montparnasse",
                   center: CLLocationCoordinate2D(latitude: 48.8409, longitude: 2.3201), radius: 350, kind: .station),
        KnownVenue(name: "Gare Saint-Lazare", shortName: "Gare Saint-Lazare",
                   center: CLLocationCoordinate2D(latitude: 48.877, longitude: 2.325), radius: 360, kind: .station),
        KnownVenue(name: "Berlin Hauptbahnhof", shortName: "Berlin Hbf",
                   center: CLLocationCoordinate2D(latitude: 52.525, longitude: 13.3695), radius: 140, kind: .station),
        KnownVenue(name: "Hamburg Hauptbahnhof", shortName: "Hamburg Hbf",
                   center: CLLocationCoordinate2D(latitude: 53.553, longitude: 10.0068), radius: 150, kind: .station),
        KnownVenue(name: "München Hauptbahnhof", shortName: "München Hbf",
                   center: CLLocationCoordinate2D(latitude: 48.1407, longitude: 11.5578), radius: 180, kind: .station),
        KnownVenue(name: "Frankfurt Hauptbahnhof", shortName: "Frankfurt Hbf",
                   center: CLLocationCoordinate2D(latitude: 50.1066, longitude: 8.6624), radius: 190, kind: .station),
        KnownVenue(name: "Leipzig Hauptbahnhof", shortName: "Leipzig Hbf",
                   center: CLLocationCoordinate2D(latitude: 51.3455, longitude: 12.3819), radius: 230, kind: .station),
        KnownVenue(name: "Köln Hauptbahnhof", shortName: "Köln Hbf",
                   center: CLLocationCoordinate2D(latitude: 50.943, longitude: 6.9578), radius: 130, kind: .station),
        KnownVenue(name: "Zürich Hauptbahnhof", shortName: "Zürich HB",
                   center: CLLocationCoordinate2D(latitude: 47.3779, longitude: 8.5402), radius: 130, kind: .station),
        KnownVenue(name: "Bern Railway Station", shortName: "Bern",
                   center: CLLocationCoordinate2D(latitude: 46.9489, longitude: 7.4399), radius: 380, kind: .station),
        KnownVenue(name: "Basel SBB", shortName: "Basel SBB",
                   center: CLLocationCoordinate2D(latitude: 47.5464, longitude: 7.5886), radius: 270, kind: .station),
        KnownVenue(name: "Wien Hauptbahnhof", shortName: "Wien Hbf",
                   center: CLLocationCoordinate2D(latitude: 48.1851, longitude: 16.3778), radius: 250, kind: .station),
        KnownVenue(name: "Roma Termini", shortName: "Roma Termini",
                   center: CLLocationCoordinate2D(latitude: 41.9012, longitude: 12.5017), radius: 140, kind: .station),
        KnownVenue(name: "Amsterdam Centraal", shortName: "Amsterdam Centraal",
                   center: CLLocationCoordinate2D(latitude: 52.379, longitude: 4.9006), radius: 260, kind: .station),
        KnownVenue(name: "Utrecht Centraal", shortName: "Utrecht Centraal",
                   center: CLLocationCoordinate2D(latitude: 52.0909, longitude: 5.112), radius: 380, kind: .station),
        KnownVenue(name: "Stockholm Central", shortName: "Stockholm Central",
                   center: CLLocationCoordinate2D(latitude: 59.3301, longitude: 18.0576), radius: 140, kind: .station),
        KnownVenue(name: "The O2", shortName: "The O2",
                   center: CLLocationCoordinate2D(latitude: 51.5029, longitude: 0.0032), radius: 200, kind: .other),
        KnownVenue(name: "Little Caesars Arena", shortName: "Little Caesars Arena",
                   center: CLLocationCoordinate2D(latitude: 42.341, longitude: -83.055), radius: 140, kind: .other),
        KnownVenue(name: "Walter E. Washington Convention Center", shortName: "Convention Center",
                   center: CLLocationCoordinate2D(latitude: 38.9051, longitude: -77.0229), radius: 260, kind: .other),
    ]
}
