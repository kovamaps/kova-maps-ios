import CoreLocation
import Foundation
import Observation
import OSLog

/// A traffic light or stop sign on the road, as OpenStreetMap maps it.
struct TrafficSignal: Identifiable, Codable, Equatable {
    enum Kind: String, Codable { case light, stop }
    let id: Int64
    let latitude: Double
    let longitude: Double
    let kind: Kind
    /// An all-way stop (OSM `stop=all`), shown with the ALL WAY plate. Optional so signals cached
    /// before this existed still decode.
    var isAllWay: Bool? = nil
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}

/// Traffic lights and stop signs along the drive, drawn on the map the way Google's driving view
/// shows them: something to count down to ("left at the second light") that the base map lacks.
///
/// From OpenStreetMap through Overpass, the same free endpoint the speed cameras use, fetched a
/// 3×3 block of tiles at a time and kept on disk for a month, since lights move about as often
/// as roads do. Only the ones on the route are offered: a light on a side street is noise.
@Observable
@MainActor
final class TrafficSignalService {
    /// Lights and stop signs on the current route, in no particular order.
    private(set) var onRoute: [TrafficSignal] = []

    private let session: URLSession
    private var areas: [(key: String, signals: [TrafficSignal])] = []
    private var inFlightKey: String?
    /// When a tile's fetch last failed. The public servers are often full; asking again on
    /// every GPS fix would only add to the queue that turned us away.
    private var failedAt: [String: Date] = [:]
    nonisolated static let retryAfter: TimeInterval = 90
    private var routeID: UUID?
    private var routeMeasure: RouteLineMeasure?

    private static let cache = DiskCache<[TrafficSignal]>(name: "traffic-signals", ttl: 30 * 24 * 3600)
    static let tileDegrees = 0.03
    private static let maxRememberedAreas = 3
    /// A light is mapped on the junction's node, so on the route it is within a road's width.
    /// A stop sign sits on the approach, a little before the line.
    nonisolated static let onRouteMetres = 18.0

    init(session: URLSession = .shared) {
        self.session = session
    }

    static func tileKey(for coordinate: CLLocationCoordinate2D) -> String {
        "\(Int((coordinate.latitude / tileDegrees).rounded(.down))),\(Int((coordinate.longitude / tileDegrees).rounded(.down)))"
    }

    /// The route being driven. Cheap to call on every fix: the same route is a comparison.
    private var routeCoordinates: [CLLocationCoordinate2D] = []

    func setRoute(id: UUID?, coordinates: [CLLocationCoordinate2D]) {
        // Same id and same line is the same route; a line swapped onto the map's roads keeps
        // its id, so the line is compared too.
        guard id != routeID || coordinates.count != routeCoordinates.count
                || !zip(coordinates, routeCoordinates).allSatisfy({ $0.latitude == $1.latitude && $0.longitude == $1.longitude })
        else { return }
        routeCoordinates = coordinates
        routeID = id
        routeMeasure = id == nil || coordinates.count < 2 ? nil : RouteLineMeasure(coordinates)
        publish()
    }

    func refresh(around coordinate: CLLocationCoordinate2D) {
        let key = Self.tileKey(for: coordinate)
        if areas.first?.key == key || inFlightKey == key { return }
        if let index = areas.firstIndex(where: { $0.key == key }) {
            areas.insert(areas.remove(at: index), at: 0)
            publish()
            return
        }
        if let failed = failedAt[key], Date().timeIntervalSince(failed) < Self.retryAfter { return }
        inFlightKey = key
        Task { [weak self] in await self?.load(key: key) }
    }

    private func load(key: String) async {
        defer { if inFlightKey == key { inFlightKey = nil } }
        if let cached = await Self.cache.cached(forKey: key), cached.isFresh {
            remember(cached.value, for: key)
            return
        }
        if let fetched = await fetch(aroundTile: key) {
            await Self.cache.store(fetched, forKey: key)
            remember(fetched, for: key)
            failedAt[key] = nil
        } else if let stale = await Self.cache.cached(forKey: key) {
            remember(stale.value, for: key)
        } else {
            failedAt[key] = Date()
        }
    }

    private func remember(_ signals: [TrafficSignal], for key: String) {
        areas.removeAll { $0.key == key }
        areas.insert((key, signals), at: 0)
        if areas.count > Self.maxRememberedAreas { areas.removeLast(areas.count - Self.maxRememberedAreas) }
        publish()
    }

    private func publish() {
        guard let routeMeasure else {
            if !onRoute.isEmpty { onRoute = [] }
            return
        }
        var seen = Set<Int64>()
        let all = areas.flatMap(\.signals).filter { seen.insert($0.id).inserted }
        let next = Self.signals(all, on: routeMeasure)
        if next != onRoute { onRoute = next }
    }

    nonisolated static func signals(_ all: [TrafficSignal], on route: RouteLineMeasure) -> [TrafficSignal] {
        all.filter { (route.match($0.coordinate)?.metresOff ?? .infinity) <= onRouteMetres }
    }

    /// The few nearest the driver, so the map carries a handful of markers, not a city's worth.
    nonisolated static func nearest(_ signals: [TrafficSignal], to coordinate: CLLocationCoordinate2D,
                                    within metres: Double = 1_500, limit: Int = 12) -> [TrafficSignal] {
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return signals
            .map { ($0, here.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))) }
            .filter { $0.1 <= metres }
            .sorted { $0.1 < $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    private func fetch(aroundTile key: String) async -> [TrafficSignal]? {
        let parts = key.split(separator: ",").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        let south = Double(parts[0] - 1) * Self.tileDegrees, west = Double(parts[1] - 1) * Self.tileDegrees
        let north = Double(parts[0] + 2) * Self.tileDegrees, east = Double(parts[1] + 2) * Self.tileDegrees
        let query = "[out:json][timeout:25];node[\"highway\"~\"^(traffic_signals|stop)$\"](\(south),\(west),\(north),\(east));out body 6000;"
        let body = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")".data(using: .utf8)
        // The main server first, then two mirrors: it answers "at capacity" most evenings.
        for endpoint in Self.endpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.httpBody = body
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let signals = Self.parseOverpass(data) else { continue }
            return signals
        }
        return nil
    }

    private static let endpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.private.coffee/api/interpreter"
    ]

    /// Turns Overpass's reply into lights and stop signs. Nil when it isn't Overpass's shape.
    nonisolated static func parseOverpass(_ data: Data) -> [TrafficSignal]? {
        struct Reply: Decodable {
            struct Node: Decodable { let id: Int64; let lat: Double?; let lon: Double?; let tags: [String: String]? }
            let elements: [Node]
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }
        return reply.elements.compactMap { node in
            guard let lat = node.lat, let lon = node.lon else { return nil }
            let kind: TrafficSignal.Kind = node.tags?["highway"] == "stop" ? .stop : .light
            return TrafficSignal(id: node.id, latitude: lat, longitude: lon, kind: kind,
                                 isAllWay: kind == .stop && node.tags?["stop"] == "all" ? true : nil)
        }
    }
}
