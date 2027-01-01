import CoreLocation

/// What a venue calls its floors where OpenStreetMap doesn't say (`level:ref`): the signs of the few
/// buildings whose own names we know, what their floors are for, and how each country counts.
///
/// Order of trust: the building's mapped signs, this table, then the floor's number counted the way
/// the country does. The floor button, its banner, the directory and a place's card all read the
/// same result (`IndoorViewModel.shownNames`), so one floor never goes by two names.
enum VenueFloorSigns {
    struct Venue {
        let name: String
        /// A point inside the building's outline.
        let center: CLLocationCoordinate2D
        /// The wall's name for a floor, by OpenStreetMap's number.
        var signs: [Double: String] = [:]
        /// What a floor is, for the banner: "Level B1 · Dining Concourse".
        var purposes: [Double: String] = [:]
    }

    static let venues = [
        // The names are the terminal's own; its floors carry no numbers. The passages of Grand Central
        // North are mapped on -0.5, which would read "B0.5".
        Venue(name: "Grand Central Terminal", center: .init(latitude: 40.75273, longitude: -73.97723),
              signs: [-0.5: "N"], purposes: [1: "Balcony", 0: "Main Concourse", -0.5: "Grand Central North", -1: "Dining Concourse"]),
        // The Port Authority's campus map: L1 is the street, C1 the Oculus balcony, C2 its main floor.
        Venue(name: "Westfield World Trade Center", center: .init(latitude: 40.71141, longitude: -74.01115),
              signs: [0: "L1", -1: "C1", -2: "C2"], purposes: [0: "Street", -1: "Balcony", -2: "Main Level"]),
        // As Apple Maps signs them (read there on 2026-12-25), matched floor by floor to OpenStreetMap's numbers by
        // the stores on each (#158).
        Venue(name: "Yorkdale Shopping Centre", center: .init(latitude: 43.72547, longitude: -79.45242), signs: [-1: "LL", 0: "GL", 1: "UL", 2: "D3"]),
        Venue(name: "Menlo Park Mall", center: .init(latitude: 40.54778, longitude: -74.33548), signs: [0: "FL", 1: "SL"]),
        Venue(name: "The Dubai Mall", center: .init(latitude: 25.19701, longitude: 55.27819),
              signs: [-1: "LG", 0: "GF", 1: "1F", 2: "2F", 3: "3F", 4: "4F"]),
        // The luxury floor over the food hall is M, so "1" is the third floor up and the cinema's 6 is 5F.
        Venue(name: "Siam Paragon", center: .init(latitude: 13.74656, longitude: 100.53471),
              signs: [-1: "BF", 0: "GF", 1: "MF", 2: "1F", 3: "2F", 4: "3F", 5: "4F", 6: "5F"]),
        Venue(name: "Westfield Centro", center: .init(latitude: 51.49016, longitude: 6.87917), signs: [0: "EG", 1: "1 OG"]),
        Venue(name: "Riem Arcaden", center: .init(latitude: 48.13219, longitude: 11.69096), signs: [-1: "UG", 0: "EG", 1: "1 OG"]),
        Venue(name: "Brent Cross Shopping Centre", center: .init(latitude: 51.57660, longitude: -0.22349), signs: [0: "LM", 1: "UM", 2: "L3"]),
        // OpenStreetMap tags its floors with these letters, which the importer turns into 0 and 1 (#182).
        Venue(name: "Wolfchase Galleria", center: .init(latitude: 35.20103, longitude: -89.78828), signs: [0: "LL", 1: "UL"]),
        // Lehigh University. Its room numbers name the floors: L101 is on OpenStreetMap's 0, 101 on 1 and 201 on 2 (#182).
        Venue(name: "Health, Science, and Technology Building", center: .init(latitude: 40.60965, longitude: -75.37659), signs: [0: "L", 1: "1", 2: "2"]),
    ]

    static func venue(in outline: [CLLocationCoordinate2D]) -> Venue? {
        venues.first { IndoorViewModel.contains(outline, $0.center) }
    }

    /// `names` with the venue's own signs on the floors nobody mapped one for.
    static func adding(to names: [Double: String], outline: [CLLocationCoordinate2D], floors: [Double]) -> [Double: String] {
        guard let known = venue(in: outline)?.signs, !known.isEmpty else { return names }
        let added = known.filter { floors.contains($0.key) && !names.values.contains($0.value) }
        return names.merging(added) { mapped, _ in mapped }
    }

    // MARK: Counting

    /// Airports whose OpenStreetMap floors already carry the numbers on their signs though they have a
    /// floor 0 too: Denver's baggage claim is 5 and its tickets 6, Haneda's arrivals 2 and departures
    /// 3, the gates at the others are on 2. Checked against each airport's mapped gates, claims and ticket halls (docs/indoor-audit.md).
    static let numberedAsSigned: [(code: String, center: CLLocationCoordinate2D)] = [
        ("DEN", .init(latitude: 39.8561, longitude: -104.6737)), ("IAD", .init(latitude: 38.9480, longitude: -77.4500)),
        ("LAS", .init(latitude: 36.0840, longitude: -115.1480)), ("DCA", .init(latitude: 38.8512, longitude: -77.0402)),
        ("PDX", .init(latitude: 45.5887, longitude: -122.5930)), ("MSP", .init(latitude: 44.8820, longitude: -93.2120)),
        ("SDF", .init(latitude: 38.1850, longitude: -85.7410)), ("HND", .init(latitude: 35.5500, longitude: 139.7792)),
    ]

    /// Whether a place is at one of the airports in `numberedAsSigned`. MSP's box covers Mall of America too, which isn't.
    static func isNumberedAsSigned(_ place: CLLocationCoordinate2D) -> Bool {
        if let mall = mallOfAmerica, IndoorViewModel.metres(from: place, to: mall.center) <= mall.radius { return false }
        return numberedAsSigned.contains {
            abs($0.center.latitude - place.latitude) < 0.04 && abs($0.center.longitude - place.longitude) < 0.05
        }
    }

    // MSP's coarse airport box also covers Mall of America. Use the mall's own
    // footprint for its fixed numbering, independent of which tenant matches arrived.
    static func statedOffset(in outline: [CLLocationCoordinate2D], calibrated: Double?) -> Double? {
        guard let mall = mallOfAmerica, IndoorViewModel.contains(outline, mall.center) else { return calibrated }
        return -1
    }

    private static let mallOfAmerica = KnownVenue.bundled.first { $0.name == "Mall of America" }

    /// Whether the floor OpenStreetMap numbers 0 is the first floor to the people in the building.
    /// It is in the US, Canada, Japan, Korea, Singapore, Finland and Estonia (the mapped signs there: 174 of
    /// 182 and 11 of 15 say one more than the floor's number); in the rest of Europe, Mexico, Australia and Hong Kong the
    /// ground floor is 0 or G and the floor above it 1, as mapped.
    static func groundIsOne(at place: CLLocationCoordinate2D) -> Bool {
        if let mall = mallOfAmerica, IndoorViewModel.metres(from: place, to: mall.center) <= mall.radius { return true }
        if isNumberedAsSigned(place) { return false }
        let countsFromOne: [(south: Double, west: Double, north: Double, east: Double)] = [
            (32.53, -180, 72, -52),     // the US and Canada, then the US states along Mexico's border:
            (31.3, -114.8, 33, -52), (29.3, -104.6, 32, -52), (25.8, -99.4, 30, -52), (24.4, -97.1, 26, -79),
            (18.8, -160.6, 22.4, -154.7), (17.6, -67.4, 18.6, -64.5), // Hawaii, Puerto Rico
            (24, 126.2, 46, 146),       // Japan, and Korea's east coast
            (33, 124.5, 38.7, 129.6),   // Korea
            (1.15, 103.6, 1.45, 104.1), // Singapore
            (59.7, 20.5, 70.1, 31.6),   // Finland
            (57.7, 23.3, 59.7, 28.2),   // Estonia (its mainland, north of Latvia)
        ]
        return countsFromOne.contains {
            ($0.south...$0.north).contains(place.latitude) && ($0.west...$0.east).contains(place.longitude)
        }
    }
}
