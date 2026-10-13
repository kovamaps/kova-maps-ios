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
        route.steps = [
            RouteStep(instruction: "Head east", distanceMeters: 125, startCoordinate: coordinates[0]),
            RouteStep(instruction: "Turn left", distanceMeters: 230, startCoordinate: coordinates[1], maneuver: "TURN_LEFT"),
            RouteStep(instruction: "Turn right", distanceMeters: 800, startCoordinate: coordinates[2], maneuver: "TURN_RIGHT")
        ]
        return route
    }
}
#endif
