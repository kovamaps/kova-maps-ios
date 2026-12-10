#if DEBUG
import CoreLocation

/// A deterministic presentation replay, enabled only by an explicit debug launch argument.
/// No network route request, account, saved trip, or background tracking is started.
enum DebugNavigationFixture {
    /// The short replay, or with `WaypointDebugLongTrip` the same start followed by about
    /// 40 miles of road: what a real trip hands the app, which the short one never showed.
    static let coordinates: [CLLocationCoordinate2D] = {
        let short: [CLLocationCoordinate2D] = [
            CLLocationCoordinate2D(latitude: 40.7039, longitude: -73.9435),
            CLLocationCoordinate2D(latitude: 40.7039, longitude: -73.9420),
            CLLocationCoordinate2D(latitude: 40.7060, longitude: -73.9420),
            CLLocationCoordinate2D(latitude: 40.7060, longitude: -73.9330)
        ]
        guard UserDefaults.standard.bool(forKey: "WaypointDebugLongTrip") else { return short }
        let road: [CLLocationCoordinate2D] = (1...12_000).map { (index: Int) -> CLLocationCoordinate2D in
            let step = Double(index)
            let wiggle: Double = sin(step / 60) * 0.0003
            let latitude: Double = 40.7060 + step * 0.00002 + wiggle
            let longitude: Double = -73.9330 + step * 0.00006
            return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
        return short + road
    }()
    static var route: RouteOption {
        let isLong = coordinates.count > 4
        var route = RouteOption(coordinates: coordinates, travelTime: isLong ? 2_900 : 600, distanceMeters: isLong ? 64_000 : 1200,
                                summary: "Presentation replay", transitSteps: [])
        // A step's instruction is the maneuver at its end, so the first step already says
        // "turn left", and the street it names is joined where the second step starts.
        route.steps = [
            RouteStep(instruction: "Turn left onto Bushwick Ave", distanceMeters: 125, startCoordinate: coordinates[0], maneuver: "TURN_LEFT"),
            RouteStep(instruction: "Turn right onto Grand St", distanceMeters: 230, startCoordinate: coordinates[1], maneuver: "TURN_RIGHT"),
            RouteStep(instruction: "Arrive at Navigation replay", distanceMeters: 800, startCoordinate: coordinates[2], maneuver: "ARRIVE_STOP")
        ]
        if isLong {
            route.steps.removeLast()
            route.steps.append(RouteStep(instruction: "Continue onto Grand St", distanceMeters: 800, startCoordinate: coordinates[2], maneuver: "STRAIGHT"))
            for leg in stride(from: 4, to: coordinates.count - 300, by: 300) {
                route.steps.append(RouteStep(instruction: "Turn \(leg % 600 == 0 ? "left" : "right") onto Road \(leg / 300)", distanceMeters: 1_560,
                                             startCoordinate: coordinates[leg], maneuver: leg % 600 == 0 ? "TURN_LEFT" : "TURN_RIGHT"))
            }
        }
        return route
    }
}
#endif
