import CoreLocation
import Foundation
import MapKit
import OSLog

/// Traffic-aware driving routes from Google, with congestion tied to the geometry Google measured it on.
struct GoogleDrivingService {
    private let apiKey: String
    private let session: URLSession

    init(apiKey: String? = nil, session: URLSession = .shared) {
        self.apiKey = apiKey ?? GoogleAPIRequest.apiKey
        self.session = session
    }

    // Traffic goes stale in minutes; this only absorbs duplicate requests and a quick mode switch.
    private static let cache = DiskCache<CachedDrivingRoutes>(
        name: "traffic-aware-driving-routes",
        ttl: 120,
        retention: 600
    )

    func routes(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        stops: [CLLocationCoordinate2D] = [],
        avoidTolls: Bool,
        avoidHighways: Bool,
        avoidFerries: Bool,
        departureDate: Date?
    ) async throws -> [RouteOption] {
        guard !apiKey.isEmpty else { throw GooglePlacesError.missingAPIKey }

        let key = Self.cacheKey(
            points: [origin] + stops + [destination],
            avoidTolls: avoidTolls,
            avoidHighways: avoidHighways,
            avoidFerries: avoidFerries,
            departureDate: departureDate
        )
        if let cached = await Self.cache.value(forKey: key) {
            return cached.routes.map(\.routeOption)
        }

        var request = URLRequest(url: URL(string: "https://routes.googleapis.com/directions/v2:computeRoutes")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        GoogleAPIRequest.authorize(&request, key: apiKey)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(
            [
                "routes.duration",
                "routes.staticDuration",
                "routes.distanceMeters",
                "routes.description",
                "routes.polyline.encodedPolyline",
                "routes.travelAdvisory.speedReadingIntervals",
                "routes.legs.steps.navigationInstruction",
                "routes.legs.steps.distanceMeters",
                "routes.legs.steps.polyline.encodedPolyline",
            ].joined(separator: ","),
            forHTTPHeaderField: "X-Goog-FieldMask"
        )

        var body: [String: Any] = [
            "origin": Self.waypoint(origin),
            "destination": Self.waypoint(destination),
            "travelMode": "DRIVE",
            "routingPreference": "TRAFFIC_AWARE_OPTIMAL",
            "extraComputations": ["TRAFFIC_ON_POLYLINE"],
            "polylineQuality": "HIGH_QUALITY",
            // Google rejects alternatives once a trip has intermediate stops.
            "computeAlternativeRoutes": stops.isEmpty,
            "routeModifiers": [
                "avoidTolls": avoidTolls,
                "avoidHighways": avoidHighways,
                "avoidFerries": avoidFerries,
            ],
        ]
        if !stops.isEmpty { body["intermediates"] = stops.map(Self.waypoint) }
        if let departureDate, departureDate > Date() {
            body["departureTime"] = Formatters.iso8601.string(from: departureDate)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            Logger.navigation.error("Traffic-aware driving route failed with status \(status)")
            throw GooglePlacesError.requestFailed(status)
        }

        let decoded = try JSONDecoder().decode(Response.self, from: data)
        let parsed = (decoded.routes ?? []).compactMap { ParsedDrivingRoute($0, stops: stops) }
        guard !parsed.isEmpty else { return [] }
        await Self.cache.store(CachedDrivingRoutes(routes: parsed), forKey: key)
        return parsed.map(\.routeOption)
    }

    private static func waypoint(_ coordinate: CLLocationCoordinate2D) -> [String: Any] {
        ["location": ["latLng": ["latitude": coordinate.latitude, "longitude": coordinate.longitude]]]
    }

    // ~100m and two-minute buckets: finer only fragments the cache without changing the route.
    private static func cacheKey(
        points: [CLLocationCoordinate2D],
        avoidTolls: Bool,
        avoidHighways: Bool,
        avoidFerries: Bool,
        departureDate: Date?
    ) -> String {
        func rounded(_ value: Double) -> Double { (value * 1_000).rounded() / 1_000 }
        let path = points.map { "\(rounded($0.latitude)),\(rounded($0.longitude))" }.joined(separator: "|")
        let time = departureDate.map { Int($0.timeIntervalSince1970 / 300) }
            ?? Int(Date().timeIntervalSince1970 / 120)
        return "\(path)|\(avoidTolls)|\(avoidHighways)|\(avoidFerries)|\(time)"
    }
}

private extension GoogleDrivingService {
    struct Response: Decodable { let routes: [Route]? }
    struct Route: Decodable {
        let duration: String?
        let staticDuration: String?
        let distanceMeters: Int?
        let description: String?
        let polyline: Polyline?
        let travelAdvisory: TravelAdvisory?
        let legs: [Leg]?
    }
    struct Polyline: Decodable { let encodedPolyline: String? }
    struct TravelAdvisory: Decodable { let speedReadingIntervals: [SpeedInterval]? }
    struct SpeedInterval: Decodable {
        // proto3 omits a zero start index, so the first interval arrives without one.
        let startPolylinePointIndex: Int?
        let endPolylinePointIndex: Int?
        let speed: String?
    }
    struct Leg: Decodable { let steps: [Step]? }
    struct Step: Decodable {
        let navigationInstruction: NavigationInstruction?
        let distanceMeters: Int?
        let polyline: Polyline?
    }
    struct NavigationInstruction: Decodable {
        let maneuver: String?
        let instructions: String?
    }
}

private struct ParsedDrivingRoute: Codable {
    struct Point: Codable {
        let latitude: Double
        let longitude: Double
        var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    }
    struct Step: Codable {
        let instruction: String
        let distance: Double
        let maneuver: String?
        let start: Point?
    }
    struct Interval: Codable {
        let start: Int
        let end: Int
        let level: CongestionLevel
    }

    let points: [Point]
    let seconds: Double
    let staticSeconds: Double
    let distance: Double
    let summary: String
    let steps: [Step]
    let intervals: [Interval]
    let stopIndices: [Int]

    init?(_ route: GoogleDrivingService.Route, stops: [CLLocationCoordinate2D]) {
        guard let encoded = route.polyline?.encodedPolyline else { return nil }
        let coordinates = PolylineDecoder.decode(encoded)
        guard coordinates.count > 1 else { return nil }
        points = coordinates.map { Point(latitude: $0.latitude, longitude: $0.longitude) }
        seconds = Self.seconds(route.duration)
        staticSeconds = Self.seconds(route.staticDuration)
        distance = Double(route.distanceMeters ?? 0)
        summary = route.description.flatMap { $0.isEmpty ? nil : $0 } ?? "Route"
        steps = (route.legs ?? []).flatMap { $0.steps ?? [] }.compactMap { step in
            guard let instruction = step.navigationInstruction?.instructions, !instruction.isEmpty else { return nil }
            let start = step.polyline?.encodedPolyline.flatMap { PolylineDecoder.decode($0).first }
            return Step(
                instruction: instruction,
                distance: Double(step.distanceMeters ?? 0),
                maneuver: step.navigationInstruction?.maneuver,
                start: start.map { Point(latitude: $0.latitude, longitude: $0.longitude) }
            )
        }
        intervals = (route.travelAdvisory?.speedReadingIntervals ?? []).compactMap { interval in
            guard let speed = interval.speed,
                  let level = CongestionLevel(googleSpeed: speed),
                  let end = interval.endPolylinePointIndex else { return nil }
            return Interval(start: interval.startPolylinePointIndex ?? 0, end: end, level: level)
        }
        // Each stop is searched for after the previous one, so a route that doubles back can't reorder them.
        var floor = 0
        stopIndices = stops.compactMap { stop in
            guard floor < coordinates.count else { return nil }
            let target = MKMapPoint(stop)
            let index = (floor..<coordinates.count).min {
                target.distance(to: MKMapPoint(coordinates[$0])) < target.distance(to: MKMapPoint(coordinates[$1]))
            }
            if let index { floor = index }
            return index
        }
    }

    var routeOption: RouteOption {
        let coordinates = points.map(\.coordinate)
        return RouteOption(
            coordinates: coordinates,
            travelTime: seconds,
            distanceMeters: distance,
            summary: summary,
            transitSteps: [],
            steps: steps.map {
                RouteStep(
                    instruction: $0.instruction,
                    distanceMeters: $0.distance,
                    startCoordinate: $0.start?.coordinate,
                    maneuver: $0.maneuver
                )
            },
            // Same bar MapKit's traffic factor uses: over 15% slower than the empty road.
            hasTraffic: staticSeconds > 0 && seconds > staticSeconds * 1.15,
            congestionSpans: CongestionSpan.spans(
                from: intervals.map { (start: $0.start, end: $0.end, level: $0.level) },
                on: coordinates
            ),
            stopIndices: stopIndices
        )
    }

    private static func seconds(_ raw: String?) -> Double {
        Double(raw?.replacingOccurrences(of: "s", with: "") ?? "") ?? 0
    }
}

private struct CachedDrivingRoutes: Codable {
    let routes: [ParsedDrivingRoute]
}

/// Google first for its live traffic; MapKit for arrive-by trips and whenever Google can't answer.
@MainActor
struct DrivingRoutesService {
    private let google: GoogleDrivingService
    private let apple = AppleRoutesService()

    init(google: GoogleDrivingService = GoogleDrivingService()) {
        self.google = google
    }

    func routes(
        from origin: CLLocationCoordinate2D,
        to destination: MKMapItem,
        stops: [MKMapItem],
        avoidTolls: Bool,
        avoidHighways: Bool,
        avoidFerries: Bool,
        departureDate: Date?,
        arrivalDate: Date?,
        avoiding blocked: [CLLocationCoordinate2D]
    ) async throws -> [RouteOption] {
        // Google's driving routes take a departure time but have no arrive-by, so those stay Apple's.
        if arrivalDate == nil {
            do {
                let routes = try await google.routes(
                    from: origin,
                    to: destination.placemark.coordinate,
                    stops: stops.map(\.placemark.coordinate),
                    avoidTolls: avoidTolls,
                    avoidHighways: avoidHighways,
                    avoidFerries: avoidFerries,
                    departureDate: departureDate
                )
                if !routes.isEmpty { return AppleRoutesService.preferring(routes, avoiding: blocked) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Logger.navigation.notice("Falling back to MapKit driving: \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        return try await apple.computeRoutes(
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
    }
}
