import CoreLocation
import Foundation
import OSLog

/// Live congestion readings for a driving route, from Google's Routes API.
///
/// This exists because MapKit won't tell us. `MKDirections` returns a route and one total travel
/// time, and nothing about *where* along it the traffic is — Apple's own app colours its route
/// line amber and red from data the framework doesn't expose to anyone else. Google will hand
/// over that per-stretch reading, so the driving route still comes from MapKit and only the
/// colouring comes from here.
///
/// The catch that comes with that split is geometry: these readings are indexed to Google's own
/// polyline, not ours, so they're returned as points on the ground for `CongestionMatcher` to lay
/// onto whatever route MapKit picked. When the two services disagree about which streets to take,
/// the matcher throws the whole overlay away rather than colouring the wrong road.
struct TrafficFlowService {
    private let apiKey: String
    private let session: URLSession

    init(apiKey: String? = nil, session: URLSession = .shared) {
        self.apiKey = apiKey ?? GoogleAPIRequest.apiKey
        self.session = session
    }

    private var isConfigured: Bool { !apiKey.isEmpty }

    /// Short on purpose. Traffic is the one thing in this app that's worthless stale — a jam
    /// from ten minutes ago is a lie about the road now. This is only long enough to stop a
    /// burst of reroutes each billing a fresh call for the same stretch of road.
    private static let cache = DiskCache<[CongestionSample]>(name: "traffic-flow", ttl: 90)

    func congestion(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        stops: [CLLocationCoordinate2D] = []
    ) async throws -> [CongestionSample] {
        guard isConfigured else { return [] }

        let key = Self.cacheKey(origin: origin, destination: destination, stops: stops)
        if let cached = await Self.cache.value(forKey: key) { return cached }

        var request = URLRequest(url: URL(string: "https://routes.googleapis.com/directions/v2:computeRoutes")!)
        request.httpMethod = "POST"
        GoogleAPIRequest.authorize(&request, key: apiKey)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Deliberately narrow. We already have a route; the only things wanted back are the
        // geometry the readings are indexed against and the readings themselves. Asking for
        // legs and steps here would be paying to parse a second route we're going to discard.
        request.setValue(
            "routes.polyline.encodedPolyline,routes.travelAdvisory.speedReadingIntervals",
            forHTTPHeaderField: "X-Goog-FieldMask"
        )

        let body: [String: Any] = [
            "origin": Self.waypoint(origin),
            "destination": Self.waypoint(destination),
            "intermediates": stops.map(Self.waypoint),
            "travelMode": "DRIVE",
            // Both are required for the readings to come back at all: the traffic-aware
            // preference is what makes Google consult live conditions, and the extra computation
            // is what makes it report them per stretch instead of just folding them into an ETA.
            "routingPreference": "TRAFFIC_AWARE",
            "extraComputations": ["TRAFFIC_ON_POLYLINE"],
            "polylineQuality": "HIGH_QUALITY"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            Logger.navigation.error("Traffic flow request failed with status \(code)")
            return []
        }

        let decoded = try JSONDecoder().decode(TrafficResponse.self, from: data)
        let samples = decoded.samples()
        await Self.cache.store(samples, forKey: key)
        return samples
    }

    private static func waypoint(_ coordinate: CLLocationCoordinate2D) -> [String: Any] {
        ["location": ["latLng": ["latitude": coordinate.latitude, "longitude": coordinate.longitude]]]
    }

    private static func cacheKey(
        origin: CLLocationCoordinate2D,
        destination: CLLocationCoordinate2D,
        stops: [CLLocationCoordinate2D]
    ) -> String {
        // Rounded to about 10m: a driver creeping forward between reroutes is on the same stretch
        // of road and shouldn't buy a new reading for every metre.
        func place(_ c: CLLocationCoordinate2D) -> String {
            String(format: "%.4f,%.4f", c.latitude, c.longitude)
        }
        return ([place(origin), place(destination)] + stops.map(place)).joined(separator: "|")
    }
}

private struct TrafficResponse: Codable {
    let routes: [Route]?

    struct Route: Codable {
        let polyline: Polyline?
        let travelAdvisory: TravelAdvisory?
    }

    struct Polyline: Codable {
        let encodedPolyline: String?
    }

    struct TravelAdvisory: Codable {
        let speedReadingIntervals: [Interval]?
    }

    struct Interval: Codable {
        /// Absent rather than zero when the interval starts at the beginning of the polyline —
        /// proto3 omits default values, so this has to be optional or the first interval fails
        /// to decode and the whole overlay comes back empty.
        let startPolylinePointIndex: Int?
        let endPolylinePointIndex: Int?
        let speed: String?
    }

    /// Flattens the intervals into one reading per point of Google's polyline.
    func samples() -> [CongestionSample] {
        guard let route = routes?.first,
              let encoded = route.polyline?.encodedPolyline,
              let intervals = route.travelAdvisory?.speedReadingIntervals
        else { return [] }

        let coordinates = PolylineDecoder.decode(encoded)
        guard !coordinates.isEmpty else { return [] }

        var samples: [CongestionSample] = []
        samples.reserveCapacity(coordinates.count)
        for interval in intervals {
            guard let speed = interval.speed, let level = CongestionLevel(googleSpeed: speed) else { continue }
            let start = max(interval.startPolylinePointIndex ?? 0, 0)
            let end = min(interval.endPolylinePointIndex ?? start, coordinates.count - 1)
            guard start <= end else { continue }
            for index in start...end {
                samples.append(
                    CongestionSample(
                        latitude: coordinates[index].latitude,
                        longitude: coordinates[index].longitude,
                        level: level
                    )
                )
            }
        }
        return samples
    }
}
