import CoreLocation
import Foundation
import MapKit
import Observation

/// Which lane to be in for the upcoming turn, from OpenStreetMap's `turn:lanes` tags.
///
/// Apple shows this as the arrow strip under the maneuver banner on the run-in to a junction, and
/// it's the single most useful thing on the screen at a five-lane intersection. It isn't available
/// from MapKit at any price: `MKRoute.Step` carries an instruction string, a distance and a
/// polyline, and nothing about lanes. Google's public Routes API doesn't expose it either — lane
/// guidance is a Navigation SDK feature there, which is a different (licensed) product.
///
/// So it comes from the same place the speed limits do: OSM, via the free Overpass endpoint. That
/// means real coverage on the roads where lanes are actually painted and marked up — motorway
/// approaches, big arterials — and nothing on a residential corner, which is also where nobody
/// needs it. When there's no data the strip simply doesn't appear; it never invents a lane count.
///
/// The junction *artwork* Apple draws over the top of this (the 3D sign-and-slip-road picture) is
/// licensed imagery with no public equivalent, so that part stays undone rather than approximated.
@Observable
@MainActor
final class LaneGuidanceService {
    /// The lanes across the road at the upcoming maneuver, left to right. Empty when there's
    /// nothing to show — no data for this junction, or nothing close enough to matter yet.
    private(set) var lanes: [Lane] = []

    /// One painted lane on the approach.
    struct Lane: Identifiable {
        let id: Int
        /// Everything painted in this lane, in the order OSM lists it.
        let indications: [Indication]
        /// Whether this lane leads where the route is going.
        let isRecommended: Bool
    }

    enum Indication: String {
        case left, slightLeft, sharpLeft, through, right, slightRight, sharpRight
        case reverse, mergeLeft, mergeRight, none

        /// OSM writes these with underscores and a couple of names of its own.
        init?(osm: String) {
            switch osm.trimmingCharacters(in: .whitespaces) {
            case "left": self = .left
            case "slight_left": self = .slightLeft
            case "sharp_left": self = .sharpLeft
            case "through": self = .through
            case "right": self = .right
            case "slight_right": self = .slightRight
            case "sharp_right": self = .sharpRight
            case "reverse": self = .reverse
            case "merge_to_left": self = .mergeLeft
            case "merge_to_right": self = .mergeRight
            case "none", "": self = .none
            default: return nil
            }
        }

        /// Mapbox writes these with spaces.
        init?(mapbox: String) {
            switch mapbox {
            case "left": self = .left
            case "slight left": self = .slightLeft
            case "sharp left": self = .sharpLeft
            case "straight": self = .through
            case "right": self = .right
            case "slight right": self = .slightRight
            case "sharp right": self = .sharpRight
            case "uturn": self = .reverse
            case "none": self = .none
            default: return nil
            }
        }

        var symbol: String {
            switch self {
            case .left: "arrow.turn.up.left"
            case .slightLeft: "arrow.up.left"
            case .sharpLeft: "arrow.turn.left.down"
            case .through, .none: "arrow.up"
            case .right: "arrow.turn.up.right"
            case .slightRight: "arrow.up.right"
            case .sharpRight: "arrow.turn.right.down"
            case .reverse: "arrow.uturn.left"
            case .mergeLeft: "arrow.triangle.merge"
            case .mergeRight: "arrow.triangle.merge"
            }
        }

        /// The maneuvers this lane marking gets you through. A lane painted for a plain left also
        /// serves a sharp left — the paint is coarser than the turn classification is.
        var servedManeuvers: Set<String> {
            switch self {
            case .left: ["TURN_LEFT", "TURN_SHARP_LEFT", "TURN_SLIGHT_LEFT"]
            case .slightLeft: ["TURN_SLIGHT_LEFT", "TURN_LEFT"]
            case .sharpLeft: ["TURN_SHARP_LEFT", "TURN_LEFT"]
            case .right: ["TURN_RIGHT", "TURN_SHARP_RIGHT", "TURN_SLIGHT_RIGHT"]
            case .slightRight: ["TURN_SLIGHT_RIGHT", "TURN_RIGHT"]
            case .sharpRight: ["TURN_SHARP_RIGHT", "TURN_RIGHT"]
            case .reverse: ["UTURN_LEFT", "UTURN_RIGHT"]
            case .through, .none, .mergeLeft, .mergeRight: ["STRAIGHT"]
            }
        }
    }

    private let session: URLSession
    /// Which maneuver of which trip the current strip belongs to, so passing one junction clears
    /// the arrows for it rather than leaving them up over the next — and so a second trip that
    /// happens to start at the same step number doesn't inherit the first one's lanes.
    private var loaded: Key?

    /// The lanes, only if they are the ones loaded for this trip and step: a lookup still
    /// out for the junction just passed must not label the next one.
    func lanes(forTrip trip: UUID?, step: Int) -> [Lane]? {
        guard let trip, loaded == Key(trip: trip, step: step), !lanes.isEmpty else { return nil }
        return lanes
    }

    private struct Key: Equatable {
        let trip: UUID
        let step: Int
    }
    private var lastRequest: Date = .distantPast
    /// Junctions whose lookup failed, and when they may be asked again.
    private var retryAfter: [String: Date] = [:]
    private var inFlight: Task<Void, Never>?

    /// Lane paint is as static as a speed limit sign — the arrows on the tarmac at a junction are
    /// the same next week. Cached by junction and approach direction, so a road driven once puts
    /// its arrows up instantly on every later drive instead of waiting on Overpass.
    /// Fresh for 30 days, kept for 90, so an expired junction's arrows can go up immediately
    /// while the current markings are fetched underneath them.
    private static let laneCache = DiskCache<CachedLanes>(
        name: "lane-guidance-mapbox-v2",
        ttl: 30 * 24 * 3600,
        retention: 90 * 24 * 3600
    )

    /// `raw` is nil when the junction genuinely carries no lane tags — a real answer, worth
    /// remembering so it isn't re-asked every drive. Failures aren't stored at all.
    private struct CachedLanes: Codable {
        let raw: String?
    }

    private enum Lookup {
        case answered(String?)
        case failed
    }

    /// ~11m of latitude, and 15° of approach. Fine enough that the two directions through a
    /// junction stay separate answers, coarse enough that arriving a few metres off the last
    /// drive's line still hits.
    private static func cacheKey(at coordinate: CLLocationCoordinate2D, bearing: CLLocationDirection?) -> String {
        let latitude = (coordinate.latitude * 10_000).rounded() / 10_000
        let longitude = (coordinate.longitude * 10_000).rounded() / 10_000
        let heading = bearing.map { Int(($0 / 15).rounded()) * 15 % 360 } ?? -1
        return "\(latitude),\(longitude)|\(heading)"
    }

    /// Far enough out to fetch and have an answer before it's needed, close enough that a motorway
    /// stretch isn't querying Overpass for a junction three minutes away.
    private let fetchWithinMetres: Double = 1200
    /// About a quarter mile out on town roads, as Apple does. At highway speed that is under
    /// 15 seconds, too late to cross lanes calmly, so from 45 mph the arrows go up half a mile
    /// out, as Google's do.
    static func showWithinMetres(metresPerSecond speed: Double?) -> Double {
        (speed ?? 0) >= 20 ? 800 : 400
    }

    init(session: URLSession = .shared) {
        self.session = session
    }

    func reset() {
        retryAfter = [:]
        inFlight?.cancel()
        inFlight = nil
        lanes = []
        loaded = nil
        lastRequest = .distantPast
    }

    /// Called on each fix during a drive. Everything it needs about the trip is passed in so this
    /// stays a lookup service rather than another thing that knows how navigation works.
    func refreshIfNeeded(
        tripID: UUID?,
        stepIndex: Int,
        maneuver: String?,
        maneuverCoordinate: CLLocationCoordinate2D?,
        approachBearing: CLLocationDirection?,
        distanceToManeuver: Double?,
        // Only read when a junction is actually looked up, not on every fix.
        route: @autoclosure () -> [CLLocationCoordinate2D]
    ) async {
        guard let tripID, let maneuverCoordinate, let distanceToManeuver else {
            clearIfShowing()
            return
        }
        let key = Key(trip: tripID, step: stepIndex)

        // Far enough out that this junction isn't the one being driven into yet.
        guard distanceToManeuver <= fetchWithinMetres else {
            clearIfShowing()
            return
        }
        guard loaded != key else { return }
        await load(key: key, maneuver: maneuver, at: maneuverCoordinate, bearing: approachBearing,
                   alongMetres: distanceToManeuver, route: route)
    }

    /// Whether the arrows should actually be on screen — fetched early so the answer is ready,
    /// shown only once the junction is close enough for "which lane" to be the live question.
    /// Changes whenever the arrows themselves change, not just how many there are.
    ///
    /// The bar animated on `lanes.count`, so approaching a three-lane junction straight after
    /// another three-lane junction swapped every arrow with no transition at all — and now that
    /// cached junctions answer instantly, that swap lands sooner and reads more like a glitch.
    var signature: String {
        lanes.map { lane in
            "\(lane.id):\(lane.indications.map(\.rawValue).joined(separator: "-")):\(lane.isRecommended)"
        }.joined(separator: "|")
    }

    func isVisible(distanceToManeuver: Double?, metresPerSecond speed: Double? = nil) -> Bool {
        guard let distanceToManeuver else { return false }
        return distanceToManeuver <= Self.showWithinMetres(metresPerSecond: speed)
    }

    private func clearIfShowing() {
        guard !lanes.isEmpty || loaded != nil else { return }
        lanes = []
        loaded = nil
    }

    private func load(
        key: Key,
        maneuver: String?,
        at coordinate: CLLocationCoordinate2D,
        bearing: CLLocationDirection?,
        alongMetres: Double,
        route: () -> [CLLocationCoordinate2D]
    ) async {
        // A junction driven before answers from disk on this very fix — no four-second wait, no
        // request, and the arrows are up before the run-in rather than partway through it.
        // The turn taken is part of the answer (which lanes are lit), so the key holds the way
        // in and the way out, both from the route at the junction: drive straight once and turn
        // left from the same approach later, and the two must not share an entry.
        // Arrows for another junction come down first, before any wait or backoff below can
        // leave them over this one.
        if let loaded, loaded != key { lanes = []; self.loaded = nil }
        let trace = Self.junctionTrace(route(), around: coordinate, alongMetres: alongMetres)
        let path = trace?.path ?? []
        let cacheKey = Self.cacheKey(at: coordinate, bearing: trace?.inBearing ?? bearing)
            + "|out:" + (trace.map { String(Int(($0.outBearing / 10).rounded()) * 10 % 360) } ?? "-")
            + "|" + (maneuver ?? "-")
        // Without the turn's geometry the key cannot tell this route's turn from another's, so
        // an answer is shown but never written down.
        var showingStale = false
        if let cached = await Self.laneCache.cached(forKey: cacheKey) {
            loaded = key
            lanes = cached.value.raw.map { Self.parse($0, for: maneuver) } ?? []
            // Fresh is the whole answer. An expired entry still goes up straight away — junctions
            // get repainted far less often than they get driven — but it's refreshed underneath
            // instead of being trusted forever, which is what reading it as stale amounted to.
            if cached.isFresh { return }
            showingStale = true
        }
        // Checked after the disk: a junction whose refresh failed still shows what is stored.
        if let until = retryAfter[cacheKey], Date() < until { return }

        // Overpass is a free, shared, community-run endpoint; this keeps to one request every few
        // seconds the same way the speed limit lookup does.
        guard Date().timeIntervalSince(lastRequest) >= 4 else { return }
        lastRequest = Date()
        loaded = key
        if !showingStale {
            // The previous junction's arrows come down the moment a new one is being looked up,
            // rather than hanging over the banner until the answer lands. Arrows already up from
            // an expired entry stay put: blanking them to re-fetch what they probably still say
            // would be a flicker for nothing.
            lanes = []
        }

        inFlight?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            // Mapbox first: its lanes come with the road network Kova already pays for, and it
            // answered when the free OpenStreetMap server did not (2026-11-19). OSM stays as the
            // fallback for a build with no token or a junction Mapbox says nothing about.
            var lookup = await Self.fetchMapbox(at: coordinate, path: path, session: session)
            // One fallback, whichever way Mapbox came up empty.
            let usable: Bool = { if case .answered(.some) = lookup { true } else { false } }()
            if !usable, !Task.isCancelled {
                let osm = await fetch(at: coordinate, bearing: trace?.inBearing ?? bearing)
                switch (lookup, osm) {
                case (_, .answered(.some)): lookup = osm
                // Mapbox's own "no lanes here" stands. If Mapbox failed, OSM's "nothing" is not
                // proof either (OSM rarely tags lanes): a failure, so it is not stored.
                case (.failed, _): lookup = .failed
                default: break
                }
            }
            // Only a real answer gets written down. A timed-out Overpass isn't evidence that a
            // junction has no lane markings.
            guard case .answered(let raw) = lookup else {
                // Refused or timed out (the phone and the car may both be asking): forget this
                // junction was looked up, so the next fix tries it again after the 4 s gap.
                // Arrows already up from an expired entry stay: dropping them on a refused
                // refresh made the row blink every few seconds through the run-in.
                if Task.isCancelled { return }
                await MainActor.run {
                    if self.loaded == key, self.lanes.isEmpty { self.loaded = nil }
                    // Mapbox bills each request: a junction that failed waits 30 s, then 2 min.
                    let wait: TimeInterval = self.retryAfter[cacheKey] == nil ? 30 : 120
                    self.retryAfter[cacheKey] = Date().addingTimeInterval(wait)
                }
                return
            }
            if trace != nil { await Self.laneCache.store(CachedLanes(raw: raw), forKey: cacheKey) }
            guard !Task.isCancelled, loaded == key else { return }
            lanes = raw.map { Self.parse($0, for: maneuver) } ?? []
        }
        inFlight = task
        await task.value
    }

    private func fetch(
        at coordinate: CLLocationCoordinate2D,
        bearing: CLLocationDirection?
    ) async -> Lookup {
        // Every way within 30m of the junction carrying any flavour of turn:lanes, with its
        // geometry — the geometry is what says whether it's the road being driven or the one
        // crossing it.
        let query = """
        [out:json][timeout:10];way(around:30,\(coordinate.latitude),\(coordinate.longitude))[~"^turn:lanes"~"."];out geom 12;
        """
        guard let url = URL(string: "https://overpass-api.de/api/interpreter") else { return .failed }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
            .data(using: .utf8)

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return .failed }
            guard !Task.isCancelled else { return .failed }
            let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
            // A 200 that says the query ran out of time or memory is no answer: not written
            // down for 30 days as "no lanes here".
            if let remark = decoded.remark, remark.localizedCaseInsensitiveContains("error")
                || remark.localizedCaseInsensitiveContains("timed out") || remark.localizedCaseInsensitiveContains("runtime") {
                return .failed
            }
            return .answered(Self.approachLanes(
                in: decoded.elements, at: coordinate, travelling: bearing
            ))
        } catch {
            return .failed
        }
    }

    // MARK: Mapbox lanes

    nonisolated static let mapboxPrefix = "mapbox:"
    nonisolated private static let mapboxToken: String = Bundle.main.object(forInfoDictionaryKey: "MBXAccessToken") as? String ?? ""

    /// The route around one junction: a thinned trace for Mapbox, and the ways in and out.
    struct Trace {
        let path: [CLLocationCoordinate2D]
        let inBearing: Double
        /// Measured to the route ~200 m past the junction, where the two arms of a highway
        /// fork have pulled apart; 50 m on, they rounded to the same bucket.
        let outBearing: Double
    }

    /// Finds this visit of the junction by distance along the route, not by proximity alone:
    /// `alongMetres` is how far ahead navigation says the turn is. Among route points within
    /// 20 m of the junction, the one nearest that distance wins, so a route that passes
    /// straight through first (a jughandle, a U-turn) or loops back later picks the right pass.
    nonisolated static func junctionTrace(_ route: [CLLocationCoordinate2D], around coordinate: CLLocationCoordinate2D,
                                          alongMetres: Double?) -> Trace? {
        guard route.count > 2 else { return nil }
        func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
            CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        }
        var along = [0.0]
        for index in 1..<route.count { along.append(along[index - 1] + distance(route[index - 1], route[index])) }
        var nearest = -1
        var score = Double.infinity
        for index in route.indices {
            let d = distance(route[index], coordinate)
            guard d < 20 else { continue }
            let s = alongMetres.map { abs(along[index] - $0) } ?? Double(index)
            if s < score { score = s; nearest = index }
        }
        guard nearest >= 0 else { return nil }
        var start = nearest
        while start > 0, along[nearest] - along[start] < 250 { start -= 1 }
        var end = nearest
        while end < route.count - 1, along[end] - along[nearest] < 300 { end += 1 }
        // Every 25 m or so, capped well under Mapbox's 100; the junction itself always kept.
        var path = [route[start]]
        var last = along[start]
        for index in (start + 1)...end where along[index] - last >= 25 || index == end || index == nearest {
            path.append(route[index]); last = along[index]
        }
        func point(at metres: Double) -> CLLocationCoordinate2D {
            let target = along[nearest] + metres
            let index = metres < 0
                ? (start...nearest).last { along[$0] <= target } ?? start
                : (nearest...end).first { along[$0] >= target } ?? end
            return route[index]
        }
        let before = point(at: -40), after = point(at: 200)
        guard distance(before, route[nearest]) > 5, distance(route[nearest], after) > 5 else { return nil }
        return Trace(path: path, inBearing: bearing(before, route[nearest]), outBearing: bearing(route[nearest], after))
    }

    nonisolated static func approachPath(_ route: [CLLocationCoordinate2D], around coordinate: CLLocationCoordinate2D,
                                         alongMetres: Double? = nil) -> [CLLocationCoordinate2D] {
        junctionTrace(route, around: coordinate, alongMetres: alongMetres)?.path ?? []
    }

    nonisolated static func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let la1 = a.latitude * .pi / 180, la2 = b.latitude * .pi / 180
        let dl = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dl) * cos(la2), x = cos(la1) * sin(la2) - sin(la1) * cos(la2) * cos(dl)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    nonisolated static func mapboxURL(for path: [CLLocationCoordinate2D], token: String) -> URL? {
        guard path.count >= 2, !token.isEmpty, !token.hasPrefix("$(") else { return nil }
        let coords = path.map { String(format: "%.6f,%.6f", $0.longitude, $0.latitude) }.joined(separator: ";")
        var components = URLComponents(string: "https://api.mapbox.com/matching/v5/mapbox/driving/\(coords)")
        components?.queryItems = [
            URLQueryItem(name: "steps", value: "true"),
            URLQueryItem(name: "overview", value: "false"),
            URLQueryItem(name: "tidy", value: "true"),
            URLQueryItem(name: "radiuses", value: path.map { _ in "20" }.joined(separator: ";")),
            // Only the two ends are stops; every point between is just the trace. Without this
            // each sample was its own leg, and the junction could fall on a leg boundary.
            URLQueryItem(name: "waypoints", value: "0;\(path.count - 1)"),
            URLQueryItem(name: "access_token", value: token),
        ]
        return components?.url
    }

    struct MapboxMatching: Decodable {
        struct Matching: Decodable { let legs: [Leg] }
        struct Leg: Decodable { let steps: [Step] }
        struct Step: Decodable { let intersections: [Intersection]? }
        struct Intersection: Decodable {
            let location: [Double]
            let lanes: [LaneInfo]?
        }
        struct LaneInfo: Decodable {
            let valid: Bool
            let active: Bool?
            let indications: [String]
        }
        let code: String
        let matchings: [Matching]?
    }

    /// The lanes Mapbox gives for the intersection at the junction, encoded for the cache as
    /// `mapbox:left|straight*|straight;right*` (a star marks a lane that serves the route).
    nonisolated static func mapboxRaw(from data: Data, at coordinate: CLLocationCoordinate2D) throws -> String? {
        let decoded = try JSONDecoder().decode(MapboxMatching.self, from: data)
        // NoMatch / NoSegment say the trace could not be matched, not that there are no lanes.
        guard decoded.code == "Ok" else { throw URLError(.cannotParseResponse) }
        let target = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        // The intersection at the junction itself, chosen before looking at lanes: picking the
        // nearest one *with* lanes let a junction 20 m on lend its arrows to this turn.
        // In trace order, so "before the junction" means something.
        var all: [(distance: Double, lanes: [MapboxMatching.LaneInfo]?)] = []
        for matching in decoded.matchings ?? [] {
            for leg in matching.legs {
                for step in leg.steps {
                    for intersection in step.intersections ?? [] where intersection.location.count == 2 {
                        let d = CLLocation(latitude: intersection.location[1], longitude: intersection.location[0]).distance(from: target)
                        all.append((d, intersection.lanes))
                    }
                }
            }
        }
        guard let k = all.indices.min(by: { all[$0].distance < all[$1].distance }), all[k].distance <= 20 else {
            throw URLError(.cannotParseResponse)
        }
        // A divided junction has several nodes: the lanes sit on the entry node, which can be
        // a little before the nearest one. Never one after it.
        let chosen = all[k].lanes != nil ? k
            : (all[..<k].indices.reversed().first { all[$0].lanes != nil && all[$0].distance <= 30 } ?? k)
        guard let lanes = all[chosen].lanes, lanes.count >= 2 else { return nil }
        // Mapbox's preferred lanes (`active`) when it names them, else every lane that works.
        let preferred = lanes.contains { $0.active == true }
        let lit = lanes.map { preferred ? ($0.active == true) : $0.valid }
        // No lane lit is no answer: it goes to the fallback instead of being cached as blank.
        guard lit.contains(true) else { throw URLError(.cannotParseResponse) }
        return mapboxPrefix + zip(lanes, lit).map { lane, on in
            lane.indications.joined(separator: ";") + (on ? "*" : "")
        }.joined(separator: "|")
    }

    nonisolated static func parseMapbox(_ raw: String) -> [Lane] {
        let fields = raw.dropFirst(mapboxPrefix.count).components(separatedBy: "|")
        guard fields.count >= 2, fields.count <= 12 else { return [] }
        let lanes = fields.enumerated().map { index, field -> Lane in
            let recommended = field.hasSuffix("*")
            let names = (recommended ? String(field.dropLast()) : field).components(separatedBy: ";")
            let indications = names.compactMap(Indication.init(mapbox:))
            return Lane(id: index, indications: indications.isEmpty ? [.none] : indications, isRecommended: recommended)
        }
        return lanes.contains(where: \.isRecommended) ? lanes : []
    }

    private static func fetchMapbox(at coordinate: CLLocationCoordinate2D, path: [CLLocationCoordinate2D], session: URLSession) async -> Lookup {
        guard let url = mapboxURL(for: path, token: mapboxToken) else { return .failed }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return .failed }
            return .answered(try mapboxRaw(from: data, at: coordinate))
        } catch {
            return .failed
        }
    }

    // MARK: Picking the road you're actually on

    /// The `turn:lanes` value for the road being driven into this junction, or nil when none of
    /// the tagged ways nearby is one you're on.
    ///
    /// A junction has several tagged ways around it — the approach, the road out the far side, and
    /// the cross street, which frequently has lanes marked up too. Painting the cross street's
    /// arrows on the banner would be worse than showing nothing, so a way only counts when it runs
    /// roughly the way the car is going, and the closest one that *ends* at the junction wins,
    /// because that's the stretch with the paint on it.
    static func approachLanes(
        in elements: [OverpassResponse.Element],
        at coordinate: CLLocationCoordinate2D,
        travelling bearing: CLLocationDirection?
    ) -> String? {
        let junction = MKMapPoint(coordinate)
        var best: (score: Double, value: String)?

        for element in elements {
            guard let tags = element.tags, let geometry = element.geometry, geometry.count > 1 else { continue }
            let points = geometry.map { MKMapPoint(CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)) }

            // Direction the way runs where it meets the junction.
            guard let nearest = points.indices.min(by: {
                junction.distance(to: points[$0]) < junction.distance(to: points[$1])
            }) else { continue }
            let ahead = min(nearest + 1, points.count - 1)
            let behind = max(nearest - 1, 0)
            guard ahead != behind else { continue }
            let wayBearing = AppleRoutesService.bearing(
                from: points[behind].coordinate, to: points[ahead].coordinate
            )

            let isOneWay = tags["oneway"] == "yes"
            let alignment = bearing.map { Self.angleDifference($0, wayBearing) }
            // Without a heading there's nothing to align against, so a one-way's own direction is
            // the only assumption available and a two-way is ambiguous — skipped rather than
            // guessed at, since a backwards lane strip is a wrong instruction, not a missing one.
            let runsForward: Bool
            if let alignment {
                guard alignment < 60 || alignment > 120 else { continue }  // cross street
                runsForward = alignment < 60
            } else if isOneWay {
                runsForward = true
            } else {
                continue
            }
            if isOneWay, !runsForward { continue }

            guard let value = tags[runsForward ? "turn:lanes:forward" : "turn:lanes:backward"]
                ?? (isOneWay || tags["turn:lanes:forward"] == nil ? tags["turn:lanes"] : nil),
                  !value.isEmpty else { continue }

            // How far the junction is from where this way finishes in the direction of travel.
            // The approach ends at the junction; the road out of it starts there and runs away.
            let terminal = runsForward ? points[points.count - 1] : points[0]
            let score = junction.distance(to: terminal)
            if best == nil || score < best!.score {
                best = (score, value)
            }
        }
        return best?.value
    }

    /// Smallest angle between two bearings, 0–180.
    private static func angleDifference(_ a: CLLocationDirection, _ b: CLLocationDirection) -> Double {
        let raw = abs(a - b).truncatingRemainder(dividingBy: 360)
        return raw > 180 ? 360 - raw : raw
    }

    // MARK: Parsing

    /// Turns OSM's `left|through|through;right` into lanes, marking the ones that get you through
    /// the upcoming maneuver.
    static func parse(_ raw: String, for maneuver: String?) -> [Lane] {
        if raw.hasPrefix(mapboxPrefix) {
            let lanes = parseMapbox(raw)
            // Lit lanes that only turn the other way from this maneuver were matched to a
            // different turn: no strip beats a wrong one.
            let wanted = maneuver ?? ""
            let leftish: Set<Indication> = [.left, .slightLeft, .sharpLeft, .reverse]
            let rightish: Set<Indication> = [.right, .slightRight, .sharpRight]
            let lit = lanes.filter(\.isRecommended).flatMap(\.indications)
            if wanted.contains("LEFT"), !lit.isEmpty, lit.allSatisfy(rightish.contains) { return [] }
            if wanted.contains("RIGHT"), !lit.isEmpty, lit.allSatisfy(leftish.contains) { return [] }
            return lanes
        }
        let wanted = maneuver ?? "STRAIGHT"
        let parsed = raw.components(separatedBy: "|").map { field in
            field.components(separatedBy: ";").compactMap(Indication.init(osm:))
        }
        guard !parsed.isEmpty, parsed.count <= 12 else { return [] }

        let lanes = parsed.enumerated().map { index, indications in
            let filled = indications.isEmpty ? [Indication.none] : indications
            return Lane(
                id: index,
                indications: filled,
                isRecommended: filled.contains { $0.servedManeuvers.contains(wanted) }
            )
        }
        // Nothing matching means the paint here doesn't describe this turn — showing a strip with
        // no lane highlighted asks the driver a question instead of answering one.
        return lanes.contains(where: \.isRecommended) ? lanes : []
    }

    struct OverpassResponse: Decodable {
        let elements: [Element]
        /// Overpass reports a query that ran out of time or memory here, with a 200.
        let remark: String?
        struct Element: Decodable {
            let tags: [String: String]?
            let geometry: [Point]?
            struct Point: Decodable {
                let lat: Double
                let lon: Double
            }
        }
    }
}
