import CoreLocation
import MapKit

/// Driving routes, from Apple.
///
/// MapKit's driving times already include live traffic, and it's free — Google's traffic-aware
/// routing was the most expensive call the app made. The one thing Google gave that MapKit
/// doesn't is *where* the traffic is; `AppleTrafficEstimator` fills that in afterwards, so the
/// route can be shown immediately and coloured a moment later.
@MainActor
struct DrivingRoutesService {
    private let apple = AppleRoutesService()

    func routes(
        from origin: CLLocationCoordinate2D,
        to destination: MKMapItem,
        stops: [MKMapItem],
        avoidTolls: Bool,
        avoidHighways: Bool,
        avoidFerries: Bool,
        departureDate: Date?,
        arrivalDate: Date?,
        avoiding blocked: [CLLocationCoordinate2D],
        matching: RouteRoadMatcher.Scope = .all
    ) async throws -> [RouteOption] {
        // MapKit has no ferry preference; `avoidFerries` stays in the signature for the options UI.
        let routes = try await apple.computeRoutes(
            from: origin,
            to: destination,
            stops: stops,
            transportType: .automobile,
            avoidTolls: avoidTolls,
            avoidHighways: avoidHighways,
            departureDate: departureDate,
            arrivalDate: arrivalDate,
            avoiding: blocked
        )
        // Onto the map's own roads, so a divided highway's line is on the car's side of it.
        return await RouteRoadMatcher.matched(routes, scope: matching)
    }
}
