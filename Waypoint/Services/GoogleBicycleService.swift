import CoreLocation
import Foundation
import OSLog

enum BicycleRoutingError: Error {
    /// The Routes API key is present but the API isn't enabled on the Cloud project. Worth its
    /// own case because the fix is a console setting, not a retry.
    case apiNotEnabled
}

/// Bicycle routing via Google's Routes API.
///
/// Google bicycle routing is retained as a real coverage fallback when MapKit can't produce a
/// cycling route. Bike used to quietly serve a *driving* route with a car's travel time, decorated
/// with hardcoded captions; this service never does that.
///
/// What this returns is what Google actually sends: bicycle-specific geometry, a bicycle travel
/// time, and turn-by-turn steps. What it deliberately does *not* return is elevation profiles,
/// hill/stair avoidance, or a "mostly flat" verdict — the Routes API doesn't expose elevation on
/// this endpoint, so the UI says nothing about terrain rather than guessing at it.
struct GoogleBicycleService {
    private let apiKey: String
    private let session: URLSession
    /// False only for tests that answer from a stubbed `URLProtocol` fixture: those never
    /// reach Google, and the test host's network guard fails any that tries.
    private let gated: Bool

    init(apiKey: String? = nil, session: URLSession = .shared, gated: Bool = true) {
        self.apiKey = apiKey ?? Bundle.main.object(forInfoDictionaryKey: "GOOGLE_PLACES_API_KEY") as? String ?? ""
        self.session = session
        self.gated = gated
    }

    private var isConfigured: Bool { !apiKey.isEmpty }

    /// Bike routes don't depend on live traffic, so unlike transit these cache for a while — the
    /// roads and bike lanes between two points don't change over a coffee.
    private static let cache = DiskCache<CachedRoutes>(name: "bicycle-routes", ttl: 900)

    func routes(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        stops: [CLLocationCoordinate2D] = []
    ) async throws -> [RouteOption] {
        guard isConfigured else { throw GooglePlacesError.missingAPIKey }

        let key = Self.cacheKey(origin: origin, destination: destination, stops: stops)
        if let cached = await Self.cache.value(forKey: key) {
            return cached.routes.map(\.routeOption)
        }

        var request = URLRequest(url: URL(string: "https://routes.googleapis.com/directions/v2:computeRoutes")!)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "X-Goog-Api-Key")
        GoogleAPIRequest.addBundleIdentifierHeader(to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(
            [
                "routes.duration", "routes.distanceMeters", "routes.description",
                "routes.polyline.encodedPolyline",
                "routes.legs.steps.navigationInstruction",
                "routes.legs.steps.distanceMeters",
                "routes.legs.steps.polyline.encodedPolyline",
                // Google marks the legs of a bike route you're expected to walk; that's where
                // "May require walking" comes from rather than a guess about the route's shape.
                "routes.legs.steps.travelMode",
            ].joined(separator: ","),
            forHTTPHeaderField: "X-Goog-FieldMask"
        )
        request.timeoutInterval = 12

        var body: [String: Any] = [
            "origin": ["location": ["latLng": ["latitude": origin.latitude, "longitude": origin.longitude]]],
            "destination": ["location": ["latLng": ["latitude": destination.latitude, "longitude": destination.longitude]]],
            "travelMode": "BICYCLE",
            "polylineQuality": "HIGH_QUALITY",
            // Google returns exactly one shape for a route with required waypoints, so asking for
            // alternates alongside stops just wastes the request.
            "computeAlternativeRoutes": stops.isEmpty,
        ]
        if !stops.isEmpty {
            body["intermediates"] = stops.map {
                ["location": ["latLng": ["latitude": $0.latitude, "longitude": $0.longitude]]]
            }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        if gated { try GoogleCallGate.spend(.bicycleRoute) }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        if GoogleCallGate.isQuotaError(status: status) {
            GoogleCallGate.reportQuotaExceeded(.routes)
            throw GooglePlacesError.disabled
        }
        if status == 403 { throw BicycleRoutingError.apiNotEnabled }
        guard (200..<300).contains(status) else {
            let detail = String(data: data, encoding: .utf8)?.prefix(300) ?? ""
            Logger.navigation.error("Bicycle routing failed (\(status)): \(detail)")
            throw GooglePlacesError.requestFailed(status)
        }

        let decoded = try JSONDecoder().decode(RoutesResponse.self, from: data)
        let parsed = (decoded.routes ?? []).compactMap(ParsedRoute.init)
        guard !parsed.isEmpty else { return [] }

        await Self.cache.store(CachedRoutes(routes: parsed), forKey: key)
        return parsed.map(\.routeOption)
    }

    /// Rounded to ~100m so nudging the map by a few metres doesn't re-bill for the same trip.
    private static func cacheKey(
        origin: CLLocationCoordinate2D,
        destination: CLLocationCoordinate2D,
        stops: [CLLocationCoordinate2D]
    ) -> String {
        func round(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
        let waypoints = stops.map { "\(round($0.latitude)),\(round($0.longitude))" }.joined(separator: ";")
        return "\(round(origin.latitude)),\(round(origin.longitude))|\(round(destination.latitude)),\(round(destination.longitude))|\(waypoints)"
    }
}

// MARK: - Wire format

private struct RoutesResponse: Codable {
    let routes: [Route]?

    struct Route: Codable {
        let duration: String?
        let distanceMeters: Int?
        let description: String?
        let polyline: Polyline?
        let legs: [Leg]?
    }

    struct Leg: Codable {
        let steps: [Step]?
    }

    struct Step: Codable {
        let navigationInstruction: NavigationInstruction?
        let distanceMeters: Int?
        let polyline: Polyline?
        let travelMode: String?
    }

    struct NavigationInstruction: Codable {
        let maneuver: String?
        let instructions: String?
    }

    struct Polyline: Codable {
        let encodedPolyline: String?
    }
}

/// Decoded once and cached, so a cache hit doesn't re-parse polylines.
private struct ParsedRoute: Codable {
    let coordinates: [Coordinate]
    let seconds: TimeInterval
    let distanceMeters: Double
    let summary: String
    let steps: [Step]
    let requiresWalking: Bool

    struct Coordinate: Codable {
        let latitude: Double
        let longitude: Double
        var clLocation: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    }

    struct Step: Codable {
        let instruction: String
        let distanceMeters: Double
        let maneuver: String?
        let start: Coordinate?
    }

    init?(_ route: RoutesResponse.Route) {
        guard let encoded = route.polyline?.encodedPolyline else { return nil }
        let decoded = PolylineDecoder.decode(encoded)
        guard !decoded.isEmpty else { return nil }

        coordinates = decoded.map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
        seconds = Self.parseDuration(route.duration)
        distanceMeters = Double(route.distanceMeters ?? 0)
        summary = route.description ?? ""
        let allSteps = (route.legs ?? []).flatMap { $0.steps ?? [] }
        requiresWalking = allSteps.contains { $0.travelMode == "WALK" }
        steps = allSteps.compactMap { step in
            guard let instruction = step.navigationInstruction?.instructions, !instruction.isEmpty else { return nil }
            let first = step.polyline?.encodedPolyline.flatMap { PolylineDecoder.decode($0).first }
            return Step(
                instruction: instruction,
                distanceMeters: Double(step.distanceMeters ?? 0),
                maneuver: step.navigationInstruction?.maneuver,
                start: first.map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
            )
        }
    }

    /// Google returns durations as a seconds string, e.g. "1263s".
    static func parseDuration(_ raw: String?) -> TimeInterval {
        guard let raw else { return 0 }
        return TimeInterval(raw.replacingOccurrences(of: "s", with: "")) ?? 0
    }

    var routeOption: RouteOption {
        RouteOption(
            coordinates: coordinates.map(\.clLocation),
            travelTime: seconds,
            distanceMeters: distanceMeters,
            summary: summary,
            transitSteps: [],
            steps: steps.map {
                RouteStep(
                    instruction: $0.instruction,
                    distanceMeters: $0.distanceMeters,
                    startCoordinate: $0.start?.clLocation,
                    maneuver: $0.maneuver
                )
            },
            requiresWalking: requiresWalking
        )
    }
}

private struct CachedRoutes: Codable {
    let routes: [ParsedRoute]
}
