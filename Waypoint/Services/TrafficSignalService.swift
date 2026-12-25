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
    /// Areas being fetched now, each once: crossing into the next area and back while one is
    /// still on its way must not start a second fetch of it.
    private var inFlight: Set<String> = []
    /// Areas whose whole box came back at the cap: asked in quarters from the start next time,
    /// not by downloading the cut 6000 elements again first.
    private var overCap: Set<String> = []
    /// When a tile's fetch last failed. The public servers are often full; asking again on
    /// every GPS fix would only add to the queue that turned us away.
    private var failedAt: [String: Date] = [:]
    /// Areas on show from an answer cut short by the cap, to be asked again: when, and how
    /// long the wait after that one is (it doubles, so a part of the city that is always over
    /// the cap is not asked about every minute and a half for the whole drive).
    private var incomplete: [String: (retryAt: Date, wait: TimeInterval)] = [:]
    nonisolated static let retryAfter: TimeInterval = 90
    nonisolated static let incompleteRetry: ClosedRange<TimeInterval> = 600...3_600
    private var routeID: UUID?
    /// The route's segments by area, for matching (see `RouteSegmentIndex`).
    private var routeIndex: RouteSegmentIndex?
    /// When each held area's signals were fetched, newest highest. Deduplication prefers the
    /// newest copy of a light, so the answer doesn't depend on which area was used last.
    private var fetchedOrder: [String: Int] = [:]
    @ObservationIgnored private var fetchCount = 0
    /// Bumped by every route change and every change to what the areas hold. A match finishing
    /// after either has moved on is dropped: a newer one is on its way with the current inputs.
    @ObservationIgnored private(set) var routeGeneration = 0
    @ObservationIgnored private(set) var areaGeneration = 0
    @ObservationIgnored private var matchTask: Task<Void, Never>?
    /// Matches started (not skipped), and the newest one's finish. For tests.
    @ObservationIgnored private(set) var matchesStarted = 0
    @ObservationIgnored private(set) var matchesApplied = 0

    /// v2: answers cut short by Overpass's cap were stored as the whole area under v1; those are
    /// not trusted.
    private static let cache = DiskCache<[TrafficSignal]>(name: "traffic-signals-v2", ttl: 30 * 24 * 3600)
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
    /// `NavigationViewModel.geometryRevision` of `routeCoordinates`, when the caller knows it.
    private var routeRevision: Int?
    /// Times a new route was taken (and matched against). For tests.
    @ObservationIgnored private(set) var routesSet = 0

    /// `revision` is the route's `NavigationViewModel.geometryRevision`: with it the same route
    /// is two integer comparisons, where the line itself (thousands of points on a long drive)
    /// was compared point by point on every fix.
    func setRoute(id: UUID?, revision: Int? = nil, coordinates: @autoclosure () -> [CLLocationCoordinate2D]) {
        if let revision, revision == routeRevision, id == routeID { return }
        let coordinates = coordinates()
        // Same id and same line is the same route; a line swapped onto the map's roads keeps
        // its id, so without a revision the line is compared too.
        guard id != routeID || !MapboxLiveRoute.sameLine(coordinates, routeCoordinates) else {
            routeRevision = revision
            return
        }
        routesSet += 1
        routeCoordinates = coordinates
        routeRevision = revision
        routeID = id
        routeIndex = id == nil || coordinates.count < 2 ? nil : RouteSegmentIndex(coordinates, reach: Self.onRouteMetres)
        routeGeneration += 1
        publish()
    }

    func refresh(around coordinate: CLLocationCoordinate2D) {
        let key = Self.tileKey(for: coordinate)
        if inFlight.contains(key) { return }
        // An area held but cut short by the cap is asked again once its wait is over; what it
        // has stays on show meanwhile.
        if let retry = incomplete[key], areas.contains(where: { $0.key == key }), Date() >= retry.retryAt {
            inFlight.insert(key)
            Task { [weak self] in await self?.load(key: key, skippingCache: true) }
            return
        }
        if areas.first?.key == key { return }
        if let index = areas.firstIndex(where: { $0.key == key }) {
            // Only the eviction order changes (the area used last is let go last); the lights
            // held, and which copy of a shared one wins (`fetchedOrder`), don't. No new match.
            areas.insert(areas.remove(at: index), at: 0)
            return
        }
        if let failed = failedAt[key], Date().timeIntervalSince(failed) < Self.retryAfter { return }
        inFlight.insert(key)
        Task { [weak self] in await self?.load(key: key) }
    }

    private func load(key: String, skippingCache: Bool = false) async {
        defer { inFlight.remove(key) }
        if !skippingCache, let cached = await Self.cache.cached(forKey: key), cached.isFresh {
            remember(cached.value, for: key)
            return
        }
        if let fetched = await fetch(aroundTile: key) {
            if fetched.overCap { overCap.insert(key) }
            var signals = fetched.signals
            if fetched.complete {
                await Self.cache.store(signals, forKey: key)
                failedAt[key] = nil
                incomplete[key] = nil
            } else {
                // Not the whole area: shown, never written down as the whole, and what is held
                // already stays (a retry with a part missing does not take back what an earlier
                // answer had).
                if let held = areas.first(where: { $0.key == key })?.signals {
                    var seen = Set(signals.map(\.id))
                    signals += held.filter { seen.insert($0.id).inserted }
                }
                let wait = incomplete[key]?.wait ?? 0
                if fetched.partFailed {
                    // A part that failed on the network: asked again like any failure, in a
                    // minute and a half, without growing the wait kept for the cap.
                    incomplete[key] = (Date().addingTimeInterval(Self.retryAfter), wait)
                    failedAt[key] = Date()
                } else {
                    // Cut short by Overpass's cap even split up (the middle of Manhattan): asked
                    // again after a growing wait.
                    let next = min(max(wait * 2, Self.incompleteRetry.lowerBound), Self.incompleteRetry.upperBound)
                    incomplete[key] = (Date().addingTimeInterval(next), next)
                }
            }
            remember(signals, for: key)
        } else if skippingCache, areas.contains(where: { $0.key == key }) {
            // A retry of an area already on show that failed: what is held stays (it may be
            // fuller than an old copy on disk), and the next try waits like any failure.
            if let retry = incomplete[key] {
                incomplete[key] = (Date().addingTimeInterval(Self.retryAfter), retry.wait)
            }
            failedAt[key] = Date()
        } else if let stale = await Self.cache.cached(forKey: key) {
            remember(stale.value, for: key)
        } else {
            failedAt[key] = Date()
        }
    }

    /// Holds an area's signals (newest first) and matches again. Internal for tests.
    func remember(_ signals: [TrafficSignal], for key: String) {
        areas.removeAll { $0.key == key }
        areas.insert((key, signals), at: 0)
        if areas.count > Self.maxRememberedAreas { areas.removeLast(areas.count - Self.maxRememberedAreas) }
        fetchCount += 1
        fetchedOrder[key] = fetchCount
        fetchedOrder = fetchedOrder.filter { held in areas.contains { $0.key == held.key } }
        areaGeneration += 1
        // An area let go is asked afresh if the car comes back; its retry plan goes with it.
        for held in incomplete.keys where !areas.contains(where: { $0.key == held }) { incomplete[held] = nil }
        overCap = overCap.filter { held in areas.contains { $0.key == held } }
        publish()
    }

    /// Works out which held lights are on the route, off the main actor: a city's worth of
    /// lights against a long drive was a visible stall on every new area or route. The answer
    /// is applied only if neither the route nor the areas changed while it was worked out.
    private func publish() {
        matchTask?.cancel()
        guard let routeIndex else {
            matchTask = nil
            if !onRoute.isEmpty { onRoute = [] }
            return
        }
        let all = Self.candidates(areas, fetchedOrder: fetchedOrder)
        let route = routeGeneration, area = areaGeneration
        matchesStarted += 1
        matchTask = Task { [weak self] in
            let next = await Task.detached(priority: .utility) { Self.signals(all, on: routeIndex) }.value
            guard let self, !Task.isCancelled else { return }
            self.apply(next, routeGeneration: route, areaGeneration: area)
        }
    }

    /// Takes a finished match, unless the route or the areas have moved on since it started.
    /// Internal for tests.
    func apply(_ next: [TrafficSignal], routeGeneration route: Int, areaGeneration area: Int) {
        guard route == routeGeneration, area == areaGeneration else { return }
        matchesApplied += 1
        if next != onRoute { onRoute = next }
    }

    /// Every held light once. Where areas overlap and hold the same light, the copy from the
    /// newest fetch wins, so the answer depends on what was fetched, not on which area the car
    /// was in last.
    nonisolated static func candidates(_ areas: [(key: String, signals: [TrafficSignal])],
                                       fetchedOrder: [String: Int]) -> [TrafficSignal] {
        var seen = Set<Int64>()
        return areas
            .sorted { (fetchedOrder[$0.key] ?? 0) > (fetchedOrder[$1.key] ?? 0) }
            .flatMap(\.signals)
            .filter { seen.insert($0.id).inserted }
    }

    /// The lights within `onRouteMetres` of the route, by the whole-line measure. The reference
    /// the indexed match below has to agree with.
    nonisolated static func signals(_ all: [TrafficSignal], on route: RouteLineMeasure) -> [TrafficSignal] {
        all.filter { (route.match($0.coordinate)?.metresOff ?? .infinity) <= onRouteMetres }
    }

    /// The same answer, looking only at the segments near each light.
    nonisolated static func signals(_ all: [TrafficSignal], on route: RouteSegmentIndex) -> [TrafficSignal] {
        all.filter { route.metresOff($0.coordinate) <= onRouteMetres }
    }

    nonisolated static let warnedJunctionMetres = 60.0

    /// The few nearest the driver, so the map carries a handful of markers, not a city's worth.
    /// `warned` is the camera a warning is up for: the lights at its junction would cover the pin
    /// and the distance under it, so they wait until it is passed.
    nonisolated static func nearest(_ signals: [TrafficSignal], to coordinate: CLLocationCoordinate2D,
                                    within metres: Double = 1_500, limit: Int = 12,
                                    clearOf warned: CLLocationCoordinate2D? = nil) -> [TrafficSignal] {
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return signals
            .filter { signal in warned.map { RadarGeometry.distance(from: $0, to: signal.coordinate) > warnedJunctionMetres } ?? true }
            .map { ($0, here.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))) }
            .filter { $0.1 <= metres }
            .sorted { $0.1 < $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    /// Overpass's element cap on one answer. A reply this long has probably been cut short:
    /// Overpass truncates silently, and a cut list stored as the area's whole was missing
    /// lights for a month. Judged on the elements Overpass sent, before any are dropped.
    nonisolated static let elementCap = 6000

    /// One Overpass answer: the lights and stop signs in it, and how many elements it had.
    struct Answer: Sendable {
        let signals: [TrafficSignal]
        let elements: Int
    }

    struct Box: Equatable, Sendable {
        let south, west, north, east: Double
        /// The four quarters, for asking again when one answer hit the cap.
        var quarters: [Box] {
            let midLat = (south + north) / 2, midLon = (west + east) / 2
            return [Box(south: south, west: west, north: midLat, east: midLon),
                    Box(south: south, west: midLon, north: midLat, east: east),
                    Box(south: midLat, west: west, north: north, east: midLon),
                    Box(south: midLat, west: midLon, north: north, east: east)]
        }
    }

    private func fetch(aroundTile key: String) async -> Collected? {
        let parts = key.split(separator: ",").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        let box = Box(south: Double(parts[0] - 1) * Self.tileDegrees, west: Double(parts[1] - 1) * Self.tileDegrees,
                      north: Double(parts[0] + 2) * Self.tileDegrees, east: Double(parts[1] + 2) * Self.tileDegrees)
        return await Self.collect(box, cap: Self.elementCap, startSplit: overCap.contains(key)) { [weak self] box in await self?.fetch(box) }
    }

    /// What `collect` gathered. `complete`: the whole area, fit to store. `partFailed`: a part
    /// could not be fetched (asked again soon), as against one still at the cap two splits down
    /// (asked again after a long wait). `overCap`: the whole box came back at the cap.
    struct Collected: Sendable {
        var signals: [TrafficSignal]
        var complete: Bool
        var partFailed = false
        var overCap = false
    }

    /// Everything in `box`, splitting it into quarters (and those once more) when an answer
    /// reaches the cap. Not complete when a part failed or even a sixteenth came back at the
    /// cap: what there is can be shown, but it is not the whole area. Nil when nothing could
    /// be fetched at all. `startSplit`: the box is known to be over the cap, so its quarters
    /// are asked for straight away.
    static func collect(_ box: Box, cap: Int, depth: Int = 0, maxDepth: Int = 2, startSplit: Bool = false,
                        fetch: (Box) async -> Answer?) async -> Collected? {
        let answer: Answer?
        if startSplit {
            answer = nil
        } else {
            guard let whole = await fetch(box) else { return nil }
            guard whole.elements >= cap else { return Collected(signals: whole.signals, complete: true) }
            guard depth < maxDepth else { return Collected(signals: whole.signals, complete: false, overCap: depth == 0) }
            answer = whole
        }
        var merged: [TrafficSignal] = []
        var seen = Set<Int64>()
        var result = Collected(signals: [], complete: true, overCap: depth == 0)
        var gotAny = false
        for quarter in box.quarters {
            guard let part = await collect(quarter, cap: cap, depth: depth + 1, maxDepth: maxDepth, fetch: fetch) else {
                // A quarter that failed: the others are still worth having, with the first
                // answer (cut as it is) for what the failed one would have held. Not the whole.
                result.complete = false
                result.partFailed = true
                continue
            }
            gotAny = true
            result.complete = result.complete && part.complete
            result.partFailed = result.partFailed || part.partFailed
            merged += part.signals.filter { seen.insert($0.id).inserted }
        }
        if let answer, !result.complete { merged += answer.signals.filter { seen.insert($0.id).inserted } }
        guard gotAny || answer != nil else { return nil }
        result.signals = merged
        return result
    }

    private func fetch(_ box: Box) async -> Answer? {
        let query = "[out:json][timeout:25];node[\"highway\"~\"^(traffic_signals|stop)$\"](\(box.south),\(box.west),\(box.north),\(box.east));out body \(Self.elementCap);"
        let body = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")".data(using: .utf8)
        // The main server first, then two mirrors: it answers "at capacity" most evenings.
        for endpoint in Self.endpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.httpBody = body
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { continue }
            // A dense area's reply runs to megabytes: decoded off the main actor.
            guard let answer = await Task.detached(priority: .utility, operation: { Self.parseAnswer(data) }).value else { continue }
            return answer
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
        parseAnswer(data)?.signals
    }

    /// The reply with its element count, as sent. Nil when it isn't Overpass's shape, or when
    /// Overpass says it failed partway (a `remark` with an error, sent with status 200 and
    /// whatever it had found by then): that is a failed fetch, not the area.
    nonisolated static func parseAnswer(_ data: Data) -> Answer? {
        struct Reply: Decodable {
            struct Node: Decodable { let id: Int64; let lat: Double?; let lon: Double?; let tags: [String: String]? }
            let elements: [Node]
            let remark: String?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }
        if let remark = reply.remark?.lowercased(), remark.contains("error") || remark.contains("timed out") || remark.contains("out of memory") {
            return nil
        }
        let signals: [TrafficSignal] = reply.elements.compactMap { node in
            guard let lat = node.lat, let lon = node.lon else { return nil }
            let kind: TrafficSignal.Kind = node.tags?["highway"] == "stop" ? .stop : .light
            return TrafficSignal(id: node.id, latitude: lat, longitude: lon, kind: kind,
                                 isAllWay: kind == .stop && node.tags?["stop"] == "all" ? true : nil)
        }
        return Answer(signals: signals, elements: reply.elements.count)
    }
}
