import CoreLocation

/// The New York venues Apple Maps has mapped inside, named the way its "Browse" button names them.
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

    var isAirport: Bool { ["JFK", "LGA", "EWR", "MCO"].contains(shortName) }

    /// The venue under `coordinate`, preferring the smallest one when they nest or overlap
    /// (the Oculus sits beside Brookfield Place).
    static func at(_ coordinate: CLLocationCoordinate2D) -> KnownVenue? {
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return all
            .filter { CLLocation(latitude: $0.center.latitude, longitude: $0.center.longitude).distance(from: here) <= $0.radius }
            .min { $0.radius < $1.radius }
    }

    static let all: [KnownVenue] = [
        KnownVenue(name: "John F. Kennedy International Airport", shortName: "JFK",
                   center: CLLocationCoordinate2D(latitude: 40.6440, longitude: -73.7830), radius: 1_500),
        KnownVenue(name: "LaGuardia Airport", shortName: "LGA",
                   center: CLLocationCoordinate2D(latitude: 40.7740, longitude: -73.8720), radius: 1_300),
        KnownVenue(name: "Newark Liberty International Airport", shortName: "EWR",
                   center: CLLocationCoordinate2D(latitude: 40.6900, longitude: -74.1790), radius: 1_300),
        // Outside New York, but mapped inside by Mapbox and OpenStreetMap alike (every airside,
        // the gates and the eateries), so it gets the same treatment as the three home airports.
        KnownVenue(name: "Orlando International Airport", shortName: "MCO",
                   center: CLLocationCoordinate2D(latitude: 28.4265, longitude: -81.3085), radius: 2_000),
        KnownVenue(name: "Grand Central Terminal", shortName: "Grand Central",
                   center: CLLocationCoordinate2D(latitude: 40.7527, longitude: -73.9772), radius: 230),
        KnownVenue(name: "Penn Station", shortName: "Penn Station",
                   center: CLLocationCoordinate2D(latitude: 40.7506, longitude: -73.9935), radius: 220),
        KnownVenue(name: "Moynihan Train Hall", shortName: "Moynihan",
                   center: CLLocationCoordinate2D(latitude: 40.7518, longitude: -73.9966), radius: 120),
        KnownVenue(name: "Westfield World Trade Center", shortName: "Westfield WTC",
                   center: CLLocationCoordinate2D(latitude: 40.7116, longitude: -74.0110), radius: 170),
        KnownVenue(name: "Brookfield Place", shortName: "Brookfield Pl",
                   center: CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0155), radius: 200),
        KnownVenue(name: "Fulton Center", shortName: "Fulton Center",
                   center: CLLocationCoordinate2D(latitude: 40.7104, longitude: -74.0089), radius: 90),
        KnownVenue(name: "The Shops at Hudson Yards", shortName: "Hudson Yards",
                   center: CLLocationCoordinate2D(latitude: 40.7538, longitude: -74.0021), radius: 140),
        KnownVenue(name: "Port Authority Bus Terminal", shortName: "Port Authority",
                   center: CLLocationCoordinate2D(latitude: 40.7570, longitude: -73.9912), radius: 160),
        KnownVenue(name: "The Shops at Columbus Circle", shortName: "Columbus Circle",
                   center: CLLocationCoordinate2D(latitude: 40.7684, longitude: -73.9827), radius: 110),
        KnownVenue(name: "Macy's Herald Square", shortName: "Macy's",
                   center: CLLocationCoordinate2D(latitude: 40.7508, longitude: -73.9895), radius: 110),
        KnownVenue(name: "Atlantic Terminal", shortName: "Atlantic Terminal",
                   center: CLLocationCoordinate2D(latitude: 40.6843, longitude: -73.9772), radius: 150),
        KnownVenue(name: "Jamaica Station", shortName: "Jamaica",
                   center: CLLocationCoordinate2D(latitude: 40.6999, longitude: -73.8080), radius: 160),
        KnownVenue(name: "Newport Centre", shortName: "Newport Centre",
                   center: CLLocationCoordinate2D(latitude: 40.7270, longitude: -74.0355), radius: 180),
        KnownVenue(name: "Roosevelt Field", shortName: "Roosevelt Field",
                   center: CLLocationCoordinate2D(latitude: 40.7395, longitude: -73.6130), radius: 320),
        KnownVenue(name: "Staten Island Mall", shortName: "SI Mall",
                   center: CLLocationCoordinate2D(latitude: 40.5810, longitude: -74.1660), radius: 320),
    ]
}
