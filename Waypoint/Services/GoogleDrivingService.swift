import CoreLocation
import Foundation
import MapKit
import OSLog

/// Google driving routes with live, per-segment congestion attached to the returned geometry.
/// Apple remains the fallback in `DrivingRoutesService`; this service never infers traffic from a
/// whole-route ETA and never applies Google's intervals to an Apple polyline.
struct GoogleDrivingService {
    private let apiKey: String
    private let session: URLSession

    init(apiKey: String? = nil, session: URLSession = .shared) {
        self.apiKey = apiKey ?? Bundle.main.object(forInfoDictionaryKey: "GOOGLE_PLACES_API_KEY") as? String ?? ""
        self.session = session
    }

    private static let cache = DiskCache<CachedGoogleDrivingRoutes>(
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
            origin: origin, destination: destination, stops: stops,
            avoidTolls: avoidTolls, avoidHighways: avoidHighways,
            avoidFerries: avoidFerries, departureDate: departureDate
        )
        if let cached = await Self.cache.value(forKey: key) {
            return cached.routes.map(\.routeOption)
        }

        var request = URLRequest(url: URL(string: "https://routes.googleapis.com/directions/v2:computeRoutes")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue(apiKey, forHTTPHeaderField: "X-Goog-Api-Key")
        GoogleAPIRequest.addBundleIdentifierHeader(to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue([
            "routes.duration", "routes.distanceMeters", "routes.description",
            "routes.polyline.encodedPolyline",
            "routes.travelAdvisory.speedReadingIntervals",
            "routes.legs.steps.navigationInstruction",
            "routes.legs.steps.distanceMeters",
            "routes.legs.steps.polyline.encodedPolyline",
        ].joined(separator: ","), forHTTPHeaderField: "X-Goog-FieldMask")

        var body: [String: Any] = [
            "origin": Self.waypoint(origin),
            "destination": Self.waypoint(destination),
            "travelMode": "DRIVE",
            "routingPreference": "TRAFFIC_AWARE",
            "extraComputations": ["TRAFFIC_ON_POLYLINE"],
            "polylineQuality": "HIGH_QUALITY",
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
            let detail = String(data: data, encoding: .utf8)?.prefix(300) ?? ""
            Logger.navigation.error("Traffic-aware driving route failed (\(status)): \(detail)")
            throw GooglePlacesError.requestFailed(status)
        }

        let responseBody = try JSONDecoder().decode(Response.self, from: data)
        let parsed = (responseBody.routes ?? []).compactMap { ParsedGoogleDrivingRoute($0, stops: stops) }
        guard !parsed.isEmpty else { return [] }
        await Self.cache.store(CachedGoogleDrivingRoutes(routes: parsed), forKey: key)
        return parsed.map(\.routeOption)
    }

    private static func waypoint(_ coordinate: CLLocationCoordinate2D) -> [String: Any] {
        ["location": ["latLng": ["latitude": coordinate.latitude, "longitude": coordinate.longitude]]]
    }

    private static func cacheKey(
        origin: CLLocationCoordinate2D,
        destination: CLLocationCoordinate2D,
        stops: [CLLocationCoordinate2D],
        avoidTolls: Bool,
        avoidHighways: Bool,
        avoidFerries: Bool,
        departureDate: Date?
    ) -> String {
        func rounded(_ value: Double) -> Double { (value * 1_000).rounded() / 1_000 }
        let points = ([origin] + stops + [destination]).map {
            "\(rounded($0.latitude)),\(rounded($0.longitude))"
        }.joined(separator: "|")
        let time = departureDate.map { Int($0.timeIntervalSince1970 / 300) }
            ?? Int(Date().timeIntervalSince1970 / 120)
        return "\(points)|\(avoidTolls)|\(avoidHighways)|\(avoidFerries)|\(time)"
    }
}

private extension GoogleDrivingService {
    struct Response: Decodable { let routes: [Route]? }
    struct Route: Decodable {
        let duration: String?
        let distanceMeters: Int?
        let description: String?
        let polyline: Polyline?
        let travelAdvisory: TravelAdvisory?
        let legs: [Leg]?
    }
    struct Polyline: Decodable { let encodedPolyline: String? }
    struct TravelAdvisory: Decodable { let speedReadingIntervals: [SpeedInterval]? }
    struct SpeedInterval: Decodable {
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

private struct ParsedGoogleDrivingRoute: Codable {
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
    struct Congestion: Codable {
        let start: Int
        let end: Int
        let speed: String
    }

    let points: [Point]
    let seconds: Double
    let distance: Double
    let summary: String
    let steps: [Step]
    let congestion: [Congestion]
    let stopIndices: [Int]

    init?(_ route: GoogleDrivingService.Route, stops: [CLLocationCoordinate2D]) {
        guard let encoded = route.polyline?.encodedPolyline else { return nil }
        let coordinates = PolylineDecoder.decode(encoded)
        guard coordinates.count > 1 else { return nil }
        points = coordinates.map { Point(latitude: $0.latitude, longitude: $0.longitude) }
        seconds = Self.duration(route.duration)
        distance = Double(route.distanceMeters ?? 0)
        summary = route.description?.nilIfEmpty ?? "Route"
        steps = (route.legs ?? []).flatMap { $0.steps ?? [] }.compactMap { step in
            guard let instruction = step.navigationInstruction?.instructions?.nilIfEmpty else { return nil }
            let start = step.polyline?.encodedPolyline.flatMap { PolylineDecoder.decode($0).first }.map {
                Point(latitude: $0.latitude, longitude: $0.longitude)
            }
            return Step(
                instruction: instruction,
                distance: Double(step.distanceMeters ?? 0),
                maneuver: step.navigationInstruction?.maneuver,
                start: start
            )
        }
        congestion = (route.travelAdvisory?.speedReadingIntervals ?? []).compactMap { interval in
            guard let speed = interval.speed,
                  speed == "SLOW" || speed == "TRAFFIC_JAM" else { return nil }
            return Congestion(
                start: interval.startPolylinePointIndex ?? 0,
                end: interval.endPolylinePointIndex ?? 0,
                speed: speed
            )
        }

        var floor = 0
        stopIndices = stops.compactMap { stop in
            guard floor < coordinates.count else { return nil }
            let target = MKMapPoint(stop)
            let index = (floor..<coordinates.count).min {
                target.distance(to: MKMapPoint(coordinates[$0]))
                    < target.distance(to: MKMapPoint(coordinates[$1]))
            }
            if let index { floor = index }
            return index
        }
    }

    private static func duration(_ raw: String?) -> Double {
        Double(raw?.replacingOccurrences(of: "s", with: "") ?? "") ?? 0
    }

    var routeOption: RouteOption {
        let coordinates = points.map(\.coordinate)
        var option = RouteOption(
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
            hasTraffic: !congestion.isEmpty,
            stopIndices: stopIndices
        )
        option.trafficSegments = congestion.compactMap { interval in
            let start = max(0, min(interval.start, coordinates.count - 1))
            let end = max(start, min(interval.end, coordinates.count - 1))
            guard end > start,
                  let level = TrafficSegment.Level(rawValue: interval.speed) else { return nil }
            return TrafficSegment(
                coordinates: Array(coordinates[start...end]),
                range: start..<(end + 1),
                level: level
            )
        }
        return option
    }
}

private struct CachedGoogleDrivingRoutes: Codable {
    let routes: [ParsedGoogleDrivingRoute]
}

/// Uses Google when segment-level traffic is available and falls back to MapKit on any failure.
@MainActor
struct DrivingRoutesService {
    private let google = GoogleDrivingService()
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
        avoiding blocked: [CLLocationCoordinate2D]
    ) async throws -> [RouteOption] {
        // Compute Routes accepts a departure time for driving, not an arrive-by constraint.
        // Preserve that user choice through MapKit instead of silently treating it as "leave now."
        if arrivalDate != nil {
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
            Logger.navigation.notice("Using Apple driving fallback because traffic route failed: \(error.localizedDescription)")
        }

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
