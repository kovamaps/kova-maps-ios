import CoreLocation
import Foundation
import MapKit
import OSLog

/// Transit routing via Google's Routes API.
///
/// This exists because MapKit simply cannot do it: `MKDirections.calculate()` does not return
/// transit routes for `.transit` — Apple only supports transit by handing the trip off to the
/// Maps app with `MKMapItem.openMaps`. So every transit request in this app failed with
/// "Couldn't calculate a transit route" no matter what, and no amount of MapKit tuning would
/// have changed that.
///
/// Google returns the detail the transit UI was already built for and never had a source for:
/// line names and colors, vehicle type (subway/bus/rail), boarding and arrival stops, stop
/// counts, headsigns, and real departure/arrival times.
struct GoogleTransitService {
    /// Through Kova's proxy, which holds the key and the field mask (see `GoogleProxy`).
    private let proxy: GoogleProxy?
    private let session: URLSession
    private let gated: Bool

    init(proxy: GoogleProxy? = GoogleProxy.shared, session: URLSession = .shared, gated: Bool = true) {
        self.proxy = proxy
        self.session = session
        self.gated = gated
    }

    private var isConfigured: Bool { proxy != nil }

    /// Transit results are time-sensitive — a cached departure time goes wrong fast — so this is
    /// a much shorter TTL than the place caches. It still collapses the repeat calls you get from
    /// toggling between modes in the directions card.
    private static let cache = DiskCache<CachedRoutes>(name: "transit-routes", ttl: 180, accountBound: true)

    func routes(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        departureDate: Date?,
        arrivalDate: Date? = nil
    ) async throws -> [RouteOption] {
        guard isConfigured else { throw GooglePlacesError.missingAPIKey }

        let key = Self.cacheKey(origin: origin, destination: destination, departureDate: departureDate)
            + "|arrive:" + (arrivalDate.map { String(Int($0.timeIntervalSince1970 / 60)) } ?? "none")
        // Note the missing `allowingStale:` here, unlike the place caches. Those fall back to an
        // expired copy when there's no network, because a restaurant's address and photos don't
        // go wrong in a few hours. A transit route does: its whole value is "the J is in four
        // minutes", and a four-minute-old answer served an hour later is worse than admitting we
        // don't know. Offline transit gets the offline banner, not a confidently wrong departure.
        if let cached = await Self.cache.value(forKey: key) {
            return cached.routes.map(\.routeOption)
        }

        guard let proxy else { throw GooglePlacesError.missingAPIKey }
        let started = AccountSession.generation
        // Only a time still ahead is sent: Google refuses a departure in the past.
        let arrival = arrivalDate.flatMap { $0 > Date() ? $0 : nil }
        let departure = departureDate.flatMap { $0 > Date() ? $0 : nil }
        let data = try await proxy.send(
            .routes(.init(mode: .transit, origin: origin, destination: destination, fieldMask: Self.fieldMask,
                          alternatives: true, departure: departure, arrival: arrival)),
            kind: .transitRoute, gated: gated, session: session
        )

        let parsed = try Self.parsedRoutes(data)
        guard !parsed.isEmpty else { return [] }

        await Self.cache.store(CachedRoutes(routes: parsed), forKey: key, since: started)
        return parsed.map(\.routeOption)
    }

    /// A Routes response turned into route options exactly as a live answer is. Used by tests and
    /// by the debug screenshot fixtures, which replay recorded responses.
    static func routeOptions(fromResponse data: Data) throws -> [RouteOption] {
        try parsedRoutes(data).map(\.routeOption)
    }

    /// "$2.90" from Google's money value, whose whole units and billionths come separately: the
    /// NYC fare is `units: "2", nanos: 900000000`, which reading `units` alone showed as $2.00.
    static func fareText(currencyCode: String?, units: String?, nanos: Int?) -> String? {
        // Units that don't parse make the whole amount unknown, not just its cents.
        if let units, Double(units) == nil { return nil }
        let whole = units.flatMap(Double.init) ?? 0
        let amount = whole + Double(nanos ?? 0) / 1_000_000_000
        guard amount.isFinite, amount > 0 else { return nil }
        // The currency's own symbol and decimals ("$2.90", "€2.50", "¥210"), always in the
        // US English style so a fare reads the same on every phone.
        return amount.formatted(.currency(code: currencyCode ?? "USD").locale(Locale(identifier: "en_US")))
    }

    private static func parsedRoutes(_ data: Data) throws -> [ParsedRoute] {
        let decoded = try JSONDecoder().decode(RoutesResponse.self, from: data)
        return (decoded.routes ?? []).map(ParsedRoute.init)
    }

    static let fieldMask = [
        "routes.duration", "routes.distanceMeters", "routes.polyline.encodedPolyline",
        "routes.description", "routes.legs.steps.transitDetails",
        "routes.legs.steps.travelMode", "routes.legs.steps.staticDuration",
        // Per-step geometry, so each ride can be drawn in its own line's colour rather
        // than the whole trip taking the first ride's. This doesn't move the request to
        // a pricier SKU — `routes.legs.steps.transitDetails` above already puts it in
        // the advanced tier, and step polylines ride along in the same one.
        "routes.legs.steps.polyline.encodedPolyline",
        "routes.travelAdvisory.transitFare",
    ].joined(separator: ",")

    /// Rounded to ~100m and to the minute: finer precision would fragment the cache and re-bill
    /// for what is effectively the same trip.
    private static func cacheKey(
        origin: CLLocationCoordinate2D,
        destination: CLLocationCoordinate2D,
        departureDate: Date?
    ) -> String {
        func round(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
        let departure = departureDate.map { String(Int($0.timeIntervalSince1970 / 60)) } ?? "now"
        return "\(round(origin.latitude)),\(round(origin.longitude))|\(round(destination.latitude)),\(round(destination.longitude))|\(departure)"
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
        let travelAdvisory: TravelAdvisory?
    }

    struct Polyline: Codable { let encodedPolyline: String? }
    struct TravelAdvisory: Codable { let transitFare: Money? }
    struct Money: Codable { let currencyCode: String?; let units: String?; let nanos: Int? }
    struct Leg: Codable { let steps: [Step]? }

    struct Step: Codable {
        let travelMode: String?
        let staticDuration: String?
        let transitDetails: TransitDetails?
        let polyline: Polyline?
    }

    struct TransitDetails: Codable {
        let stopDetails: StopDetails?
        let headsign: String?
        let stopCount: Int?
        let transitLine: TransitLine?
    }

    struct StopDetails: Codable {
        let arrivalStop: Stop?
        let arrivalTime: String?
        let departureStop: Stop?
        let departureTime: String?
    }

    struct Stop: Codable { let name: String?; let location: LatLngWrapper? }
    struct LatLngWrapper: Codable { let latLng: LatLngValue? }
    struct LatLngValue: Codable { let latitude: Double?; let longitude: Double? }

    struct TransitLine: Codable {
        let name: String?
        let nameShort: String?
        let color: String?
        let vehicle: Vehicle?
        /// Who runs the line. Already inside `routes.legs.steps.transitDetails`, so reading it
        /// costs nothing extra.
        let agencies: [Agency]?
    }

    struct Agency: Codable { let name: String? }

    struct Vehicle: Codable { let type: String?; let name: LocalizedName? }
    struct LocalizedName: Codable { let text: String? }
}

/// Cache-friendly flattening of a route — the app's `RouteOption` isn't `Codable` (it holds
/// MapKit types), so the decoded shape is what gets persisted and rehydrated.
private struct ParsedRoute: Codable {
    var seconds: TimeInterval
    var distanceMeters: Double
    var summary: String
    var encodedPolyline: String
    var fare: String?
    var steps: [ParsedTransitStep]
    /// Every step's own geometry, in trip order. Optional so a cache file written before this
    /// existed still decodes — those entries just fall back to the single-colour whole-route
    /// line until their 3-minute TTL expires.
    var stepGeometry: [ParsedStepGeometry]?

    init(_ route: RoutesResponse.Route) {
        seconds = ParsedRoute.parseDuration(route.duration)
        distanceMeters = Double(route.distanceMeters ?? 0)
        encodedPolyline = route.polyline?.encodedPolyline ?? ""

        let allSteps = (route.legs ?? []).flatMap { $0.steps ?? [] }
        steps = allSteps.compactMap { step in
            guard let details = step.transitDetails else { return nil }
            return ParsedTransitStep(details)
        }
        // Walk the steps once more to pair each stretch of geometry with the ride it belongs to.
        // `transitStepIndex` points back into `steps`, which only holds the rides, so the walks
        // in between carry no index and draw grey.
        var transitStepIndex = 0
        stepGeometry = allSteps.map { step in
            let index: Int?
            if step.transitDetails != nil {
                index = transitStepIndex
                transitStepIndex += 1
            } else {
                index = nil
            }
            return ParsedStepGeometry(
                encodedPolyline: step.polyline?.encodedPolyline ?? "",
                isWalk: step.travelMode == "WALK" || step.transitDetails == nil,
                transitStepIndex: index,
                seconds: ParsedRoute.parseDuration(step.staticDuration)
            )
        }

        summary = steps.first.map { "via \($0.displayLine)" } ?? route.description ?? "Transit"

        if let fareValue = route.travelAdvisory?.transitFare {
            fare = GoogleTransitService.fareText(
                currencyCode: fareValue.currencyCode, units: fareValue.units, nanos: fareValue.nanos
            )
        }
    }

    /// Google returns durations as e.g. "1234s".
    static func parseDuration(_ raw: String?) -> TimeInterval {
        guard let raw, let value = Double(raw.replacingOccurrences(of: "s", with: "")) else { return 0 }
        return value
    }

    var routeOption: RouteOption {
        let transitSteps = steps.map(\.transitStep)
        let split = Self.split(stepGeometry, rides: transitSteps)
        var option = RouteOption(
            // When every step came back with geometry, the route's coordinates *are* the legs
            // stitched together — which keeps the indices `TransitSegment.range` refers to and
            // the ones navigation tracks progress with as the same numbers. Otherwise fall back
            // to the whole-route polyline and let the map draw one tinted line.
            coordinates: split.isEmpty ? PolylineDecoder.decode(encodedPolyline) : split.coordinates,
            travelTime: seconds,
            distanceMeters: distanceMeters,
            summary: summary,
            transitSteps: transitSteps
        )
        option.transitSegments = split.segments
        option.fare = fare
        option.transitStops = steps.flatMap(\.namedStops)
        // Walks and rides in the order they're travelled, each walk's instruction steps added
        // up, the walk to the destination included. A cache entry written before per-step
        // geometry was kept has no order to go by, so it lists the rides alone.
        option.transitLegs = TransitItinerary.legs(
            steps: (stepGeometry ?? []).map {
                TransitItinerary.RawStep(isWalk: $0.isWalk, rideIndex: $0.transitStepIndex, seconds: $0.seconds)
            },
            rides: transitSteps
        )
        option.departureText = steps.first?.departureText
        return option
    }
}

/// One step's raw geometry plus which ride (if any) it belongs to.
private struct ParsedStepGeometry: Codable {
    var encodedPolyline: String
    var isWalk: Bool
    var transitStepIndex: Int?
    /// Google's own estimate for this step alone. Optional so cache files written before this
    /// existed still decode; navigation falls back to distance-proportional timing without it.
    var seconds: Double?
}

extension ParsedRoute {
    /// Stitches the per-step polylines into one coordinate array and records which slice of it
    /// each leg occupies.
    ///
    /// Returns empty when any step is missing geometry — a partially-coloured route would draw
    /// with gaps where the missing steps were, which is worse than one honest solid line.
    static func split(
        _ geometry: [ParsedStepGeometry]?,
        rides: [TransitStep]
    ) -> (coordinates: [CLLocationCoordinate2D], segments: [TransitSegment], isEmpty: Bool) {
        guard let geometry, !geometry.isEmpty,
              geometry.allSatisfy({ !$0.encodedPolyline.isEmpty }) else {
            return ([], [], true)
        }

        var merged: [CLLocationCoordinate2D] = []
        var segments: [TransitSegment] = []

        for step in geometry {
            var coordinates = PolylineDecoder.decode(step.encodedPolyline)
            // Consecutive steps repeat the coordinate they meet at; keeping both would leave a
            // zero-length hop between legs.
            if let tail = merged.last, let head = coordinates.first, isSamePoint(tail, head) {
                coordinates.removeFirst()
            }
            guard !coordinates.isEmpty else { continue }

            let start = merged.count
            merged.append(contentsOf: coordinates)
            let ride = step.transitStepIndex.flatMap { rides.indices.contains($0) ? rides[$0] : nil }
            segments.append(
                TransitSegment(
                    // Reach back one point into the previous leg so the colours butt up against
                    // each other instead of leaving a hairline gap at the transfer.
                    coordinates: Array(merged[max(0, start - 1)..<merged.count]),
                    range: start..<merged.count,
                    isWalk: ride == nil,
                    lineLabel: ride?.displayLine,
                    providerColor: ride?.color,
                    // MTA colours and track geometry only apply to rides that board in New York.
                    isSubway: (ride?.isSubway ?? false) && (ride?.usesMTAData ?? false),
                    rideIndex: ride == nil ? nil : step.transitStepIndex,
                    seconds: step.seconds
                )
            )
        }

        guard merged.count > 1, !segments.isEmpty else { return ([], [], true) }
        return (merged, segments, false)
    }

    /// ~1cm at NYC latitudes — tight enough that only a genuinely repeated joint matches.
    private static func isSamePoint(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Bool {
        abs(a.latitude - b.latitude) < 1e-7 && abs(a.longitude - b.longitude) < 1e-7
    }
}

private struct ParsedTransitStep: Codable {
    var lineName: String
    var lineShortName: String?
    var vehicle: String
    var departureStop: String
    var arrivalStop: String
    var numStops: Int?
    var headsign: String?
    var color: String?
    var departureISO: String?
    var arrivalISO: String?
    var agency: String?
    var vehicleName: String?
    var departureLat: Double?
    var departureLng: Double?
    var arrivalLat: Double?
    var arrivalLng: Double?

    init(_ details: RoutesResponse.TransitDetails) {
        let line = details.transitLine
        lineName = line?.name ?? line?.vehicle?.name?.text ?? "Transit"
        lineShortName = line?.nameShort
        vehicle = line?.vehicle?.type ?? "TRANSIT"
        departureStop = details.stopDetails?.departureStop?.name ?? ""
        arrivalStop = details.stopDetails?.arrivalStop?.name ?? ""
        numStops = details.stopCount
        headsign = details.headsign
        color = line?.color
        agency = line?.agencies?.lazy.compactMap(\.name).first { !$0.isEmpty }
        vehicleName = line?.vehicle?.name?.text
        departureISO = details.stopDetails?.departureTime
        arrivalISO = details.stopDetails?.arrivalTime
        departureLat = details.stopDetails?.departureStop?.location?.latLng?.latitude
        departureLng = details.stopDetails?.departureStop?.location?.latLng?.longitude
        arrivalLat = details.stopDetails?.arrivalStop?.location?.latLng?.latitude
        arrivalLng = details.stopDetails?.arrivalStop?.location?.latLng?.longitude
    }

    var displayLine: String { lineShortName ?? lineName }

    var transitStep: TransitStep {
        TransitStep(
            lineName: lineName,
            lineShortName: lineShortName,
            vehicle: vehicle,
            departureStop: departureStop,
            arrivalStop: arrivalStop,
            numStops: numStops,
            headsign: headsign,
            color: color,
            departureISO: departureISO,
            arrivalISO: arrivalISO,
            departureCoordinate: departureLat.flatMap { lat in
                departureLng.map { CLLocationCoordinate2D(latitude: lat, longitude: $0) }
            },
            agency: agency,
            vehicleName: vehicleName,
            arrivalCoordinate: arrivalLat.flatMap { lat in
                arrivalLng.map { CLLocationCoordinate2D(latitude: lat, longitude: $0) }
            }
        )
    }

    var namedStops: [NamedStop] {
        var stops: [NamedStop] = []
        if let lat = departureLat, let lng = departureLng, !departureStop.isEmpty {
            stops.append(NamedStop(name: departureStop, coordinate: .init(latitude: lat, longitude: lng)))
        }
        if let lat = arrivalLat, let lng = arrivalLng, !arrivalStop.isEmpty {
            stops.append(NamedStop(name: arrivalStop, coordinate: .init(latitude: lat, longitude: lng)))
        }
        return stops
    }

    /// "Departs 7:49 PM" — only when Google actually gave a departure time.
    var departureText: String? {
        guard let departureISO, let date = Formatters.iso8601.date(from: departureISO) else { return nil }
        return "Departs \(Formatters.clockTime.string(from: date))"
    }
}

private struct CachedRoutes: Codable {
    let routes: [ParsedRoute]
}

/// Google encodes route geometry with its own polyline algorithm.
enum PolylineDecoder {
    static func decode(_ encoded: String) -> [CLLocationCoordinate2D] {
        var coordinates: [CLLocationCoordinate2D] = []
        var index = encoded.startIndex
        var lat = 0, lng = 0

        while index < encoded.endIndex {
            func nextValue() -> Int? {
                var result = 0, shift = 0, byte = 0
                repeat {
                    guard index < encoded.endIndex,
                          let ascii = encoded[index].asciiValue else { return nil }
                    byte = Int(ascii) - 63
                    result |= (byte & 0x1F) << shift
                    shift += 5
                    index = encoded.index(after: index)
                } while byte >= 0x20
                return (result & 1) != 0 ? ~(result >> 1) : (result >> 1)
            }
            guard let dLat = nextValue(), let dLng = nextValue() else { break }
            lat += dLat
            lng += dLng
            coordinates.append(.init(latitude: Double(lat) / 1e5, longitude: Double(lng) / 1e5))
        }
        return coordinates
    }
}
