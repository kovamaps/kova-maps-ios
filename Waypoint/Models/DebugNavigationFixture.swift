#if DEBUG
import CoreLocation

/// A deterministic presentation replay, enabled only by an explicit debug launch argument.
/// No network route request, account, saved trip, or background tracking is started.
enum DebugNavigationFixture {
    static let coordinates = [
        CLLocationCoordinate2D(latitude: 40.7039, longitude: -73.9435),
        CLLocationCoordinate2D(latitude: 40.7039, longitude: -73.9420),
        CLLocationCoordinate2D(latitude: 40.7060, longitude: -73.9420),
        CLLocationCoordinate2D(latitude: 40.7060, longitude: -73.9330)
    ]
    static var route: RouteOption {
        var route = RouteOption(coordinates: coordinates, travelTime: 600, distanceMeters: 1200,
                                summary: "Presentation replay", transitSteps: [])
        // A step's instruction is the maneuver at its end, so the first step already says
        // "turn left", and the street it names is joined where the second step starts.
        route.steps = [
            RouteStep(instruction: "Turn left onto Bushwick Ave", distanceMeters: 125, startCoordinate: coordinates[0], maneuver: "TURN_LEFT"),
            RouteStep(instruction: "Turn right onto Grand St", distanceMeters: 230, startCoordinate: coordinates[1], maneuver: "TURN_RIGHT"),
            RouteStep(instruction: "Arrive at Navigation replay", distanceMeters: 800, startCoordinate: coordinates[2], maneuver: "ARRIVE_STOP")
        ]
        return route
    }
}
#endif
