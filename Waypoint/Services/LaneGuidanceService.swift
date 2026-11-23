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
    /// Seconds on a clock that never steps backwards (uptime), for the request gaps: a wall
    /// clock set back mid-drive must not block lookups until it catches up.
    private var lastRequest: TimeInterval = -.infinity
    private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    /// Junctions whose lookup failed, and when they may be asked again.
    private var retryAfter: [String: TimeInterval] = [:]
    private var staleRetry: Key?
    private var inFlightKey: Key?
    private var loadedGeometry: Int?
    private var inFlightToken: UUID?
    private var activeLoad: UUID?

    /// Cheap identity for a route's line and the maneuver's place on it.
    nonisolated static func fingerprint(_ route: [CLLocationCoordinate2D], pivot: Int?) -> Int {
        // The stretch the trace reads (well past 250 m back and 300 m on at any point
        // spacing) and the pivot's place in it: a match swapped in 30 km ahead must not blank
        // the strip on show. Without a pivot, the whole line.
        var hasher = Hasher()
        hasher.combine(pivot == nil)
        guard !route.isEmpty else { return hasher.finalize() }
        // By distance, not point count: 400 m back and 500 m on, more than the trace reads,
        // however sparse the line.
        var window = 0...(route.count - 1)
        if let pivot, route.indices.contains(pivot) {
            let cosLat = cos(route[pivot].latitude * .pi / 180)
            func step(_ a: Int, _ b: Int) -> Double {
                let dy = (route[a].latitude - route[b].latitude) * 111_320
                let dx = (route[a].longitude - route[b].longitude) * 111_320 * cosLat
                return (dx * dx + dy * dy).squareRoot()
            }
            var lo = pivot, back = 0.0
            while lo > 0, back < 400 { back += step(lo - 1, lo); lo -= 1 }
            var hi = pivot, ahead = 0.0
            while hi < route.count - 1, ahead < 500 { ahead += step(hi, hi + 1); hi += 1 }
            window = lo...hi
            // The pivot's place within the window, so a match behind it that shifts indices
            // does not count as a change here.
            hasher.combine(pivot - lo)
        }
        for index in window where route.indices.contains(index) {
            hasher.combine(route[index].latitude); hasher.combine(route[index].longitude)
        }
        return hasher.finalize()
    }
    /// Keyed by the geometry fingerprint too, so new geometry for the same trip is re-traced.
    private var traceMemo: (key: Key, geometry: Int, trace: Trace?, cacheKey: String)?
    private var inFlight: Task<Void, Never>?

    /// Lane paint is as static as a speed limit sign — the arrows on the tarmac at a junction are
    /// the same next week. Cached by junction and approach direction, so a road driven once puts
    /// its arrows up instantly on every later drive instead of waiting on Overpass.
    /// Fresh for 30 days, kept for 90, so an expired junction's arrows can go up immediately
    /// while the current markings are fetched underneath them.
    private static let laneCache = DiskCache<CachedLanes>(
        name: "lane-guidance-mapbox-v4",
        ttl: 30 * 24 * 3600,
        retention: 90 * 24 * 3600
    )

    /// `raw` is nil when the junction genuinely carries no lane tags — a real answer, worth
    /// remembering so it isn't re-asked every drive. Failures aren't stored at all.
    private struct CachedLanes: Codable {
        let raw: String?
        /// Where the way out was 150 m on when this was stored. A hit only counts if today's
        /// route leaves the same way to within 6 m, so rounding never lets a shallow fork's
        /// other arm reuse these lanes.
        var arm: [Double]? = nil
    }

    private enum Lookup {
        case answered(String?)
        case failed
    }

    /// ~11m of latitude, and 15° of approach. Fine enough that the two directions through a
    /// junction stay separate answers, coarse enough that arriving a few metres off the last
    /// drive's line still hits.
    /// The stored-answer key: the junction, the way in, the way out near and far, where the
    /// way out is 150 m on, and the turn as worked out — so two turns there never share one.
    nonisolated static func storeKey(at coordinate: CLLocationCoordinate2D, bearing: CLLocationDirection?,
                                     maneuver: String?, trace: Trace?) -> String {
        cacheKey(at: coordinate, bearing: trace?.inBearing ?? bearing)
            + "|out:" + (trace.map { String(Int(($0.outBearing / 10).rounded()) * 10 % 360) } ?? "-")
            + "|near:" + (trace.map { String(Int(($0.sideBearing / 10).rounded()) * 10 % 360) } ?? "-")
            + "|arm:" + (trace?.armSignature ?? "-")
            + "|" + (effectiveManeuver(maneuver, trace: trace) ?? "-")
    }

    nonisolated private static func cacheKey(at coordinate: CLLocationCoordinate2D, bearing: CLLocationDirection?) -> String {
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
        staleRetry = nil
        traceMemo = nil
        inFlightKey = nil
        inFlightToken = nil
        activeLoad = nil
        loadedGeometry = nil
        inFlight?.cancel()
        inFlight = nil
        lanes = []
        loaded = nil
        lastRequest = -.infinity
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
        // The whole route (not copied: arrays share storage) and where on it the maneuver is.
        route: [CLLocationCoordinate2D],
        pivotIndex: Int?
    ) async {
        // Lane Guidance off in Settings: nothing fetched, nothing shown.
        guard Preferences.laneGuidance(), let tripID, let maneuverCoordinate, let distanceToManeuver else {
            clearIfShowing()
            return
        }
        let key = Key(trip: tripID, step: stepIndex)

        // Far enough out that this junction isn't the one being driven into yet.
        guard distanceToManeuver <= fetchWithinMetres else {
            clearIfShowing()
            return
        }
        // New geometry for the same step (road matching landed): what was worked out for the
        // old line goes, shown arrows included.
        let geometry = Self.fingerprint(route, pivot: pivotIndex)
        if loadedGeometry != geometry, loaded == key || inFlightKey == key {
            // Whatever was asked about the old line is void: its answer must not land.
            lanes = []; loaded = nil; staleRetry = nil; traceMemo = nil
            inFlight?.cancel(); inFlight = nil; inFlightKey = nil; inFlightToken = nil; activeLoad = nil
        }
        loadedGeometry = geometry
        // A shown stale strip whose refresh failed may try again once its wait is over.
        guard loaded != key || staleRetry == key else { return }
        await load(key: key, maneuver: maneuver, at: maneuverCoordinate, bearing: approachBearing,
                   pivotIndex: pivotIndex, route: route)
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
        // Off in Settings: no arrows on the phone or the car.
        guard Preferences.laneGuidance(), let distanceToManeuver else { return false }
        return distanceToManeuver <= Self.showWithinMetres(metresPerSecond: speed)
    }

    private func clearIfShowing() {
        // A disk read still out must not put lanes up after the car left the range.
        activeLoad = nil
        guard !lanes.isEmpty || loaded != nil else { return }
        lanes = []
        loaded = nil
        staleRetry = nil
        activeLoad = nil
    }

    private func load(
        key: Key,
        maneuver: String?,
        at coordinate: CLLocationCoordinate2D,
        bearing: CLLocationDirection?,
        pivotIndex: Int?,
        route: [CLLocationCoordinate2D]
    ) async {
        // A junction driven before answers from disk on this very fix — no four-second wait, no
        // request, and the arrows are up before the run-in rather than partway through it.
        // The turn taken is part of the answer (which lanes are lit), so the key holds the way
        // in and the way out, both from the route at the junction: drive straight once and turn
        // left from the same approach later, and the two must not share an entry.
        // This load's identity, taken first: geometry changes, resets and clears void it,
        // and nothing this load does after an await (hit or miss) happens unless it still
        // holds it. A newer load that returns early still supersedes an older one.
        let load = UUID()
        activeLoad = load
        // The line this load is about; anything it publishes later must still match it.
        let geometry = loadedGeometry
        // Arrows for another junction come down first, before any wait or backoff below can
        // leave them over this one.
        if let loaded, loaded != key { lanes = []; self.loaded = nil; staleRetry = nil }
        // Worked out once per maneuver: through a backoff or the 4 s gap, later fixes reuse it
        // instead of walking the route again.
        let memo: (trace: Trace?, cacheKey: String)
        if let held = traceMemo, held.key == key, held.geometry == loadedGeometry {
            memo = (held.trace, held.cacheKey)
        } else {
            let trace = Self.junctionTrace(route, pivot: pivotIndex, around: coordinate)
            // The way out both near (60 m) and far (200 m), and the turn as worked out, so two
            // fork arms that run side by side further on still get separate entries.
            let cacheKey = Self.storeKey(at: coordinate, bearing: bearing, maneuver: maneuver, trace: trace)
            // Only an answer from navigation's own index is kept; a guess is redone next fix.
            if pivotIndex != nil, trace != nil { traceMemo = (key, loadedGeometry ?? 0, trace, cacheKey) }
            memo = (trace, cacheKey)
        }
        let trace = memo.trace, cacheKey = memo.cacheKey
        // Navigation named the place and the geometry disagrees: no lanes from any source,
        // not a fallback guess from OSM.
        // No trace (navigation and the geometry disagree, or too little route): no lanes from
        // any source. OSM alone, with the car's course from a kilometre out, is a guess.
        if trace == nil { lanes = []; loaded = key; return }
        let path = trace?.path ?? []
        // Apple's steps only say TURN_* or U-turn; a gentle exit or fork comes with no maneuver
        // at all. Which way the road actually bends here comes from the route itself.
        let maneuver = Self.effectiveManeuver(maneuver, trace: trace)
        if staleRetry == key {
            // Only the refresh is due; the stale strip is already up.
            if let until = retryAfter[cacheKey], Self.uptime < until { return }
        }
        var showingStale = staleRetry == key
        let cached = staleRetry != key ? await Self.laneCache.cached(forKey: cacheKey) : nil
        guard activeLoad == load, loadedGeometry == geometry, !Task.isCancelled else { return }
        if let cached, let stored = cached.value.arm, let trace, stored.count == 2,
           Self.metres(stored, trace.armPoint) > 6 {
            // Same key, different arm: treated as never stored.
        } else if let cached {
            loaded = key
            lanes = cached.value.raw.map { Self.parse($0, for: maneuver) } ?? []
            // Fresh is the whole answer. An expired entry still goes up straight away — junctions
            // get repainted far less often than they get driven — but it's refreshed underneath
            // instead of being trusted forever, which is what reading it as stale amounted to.
            if cached.isFresh { return }
            showingStale = true
            // Due a refresh from now on, even if the gap below makes this fix skip it.
            staleRetry = key
        }
        // Checked after the disk: a junction whose refresh failed still shows what is stored.
        if let until = retryAfter[cacheKey], Self.uptime < until { return }

        // Overpass is a free, shared, community-run endpoint; this keeps to one request every few
        // seconds the same way the speed limit lookup does.
        guard Self.uptime - lastRequest >= 4 else { return }
        lastRequest = Self.uptime
        loaded = key
        if !showingStale {
            // The previous junction's arrows come down the moment a new one is being looked up,
            // rather than hanging over the banner until the answer lands. Arrows already up from
            // an expired entry stay put: blanking them to re-fetch what they probably still say
            // would be a flicker for nothing.
            lanes = []
        }

        // One refresh per junction at a time: a slow one is not cancelled and restarted by
        // the next fix.
        if inFlightKey == key, inFlight != nil { return }
        inFlight?.cancel()
        inFlightKey = key
        let token = UUID()
        inFlightToken = token
        let task = Task { @MainActor [weak self] in
            // Cleared only by the request that holds the slot, never an older one.
            defer { if self?.inFlightToken == token { self?.inFlight = nil; self?.inFlightKey = nil } }
            guard let self else { return }
            // Mapbox first: its lanes come with the road network Kova already pays for, and it
            // answered when the free OpenStreetMap server did not (2026-11-19). OSM is the
            // fallback for named turns only.
            var lookup = await Self.fetchMapbox(at: coordinate, path: path, session: session)
            // One fallback, whichever way Mapbox came up empty.
            let usable: Bool = { if case .answered(.some) = lookup { true } else { false } }()
            // OSM paints only named turns now; for a derived one it would only be stored as
            // an empty answer that blocks Mapbox for a month. A Mapbox failure there stays a
            // failure, retried after 30 s and then 5 min.
            if !usable, Self.osmCanPaint(maneuver), !Task.isCancelled {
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
                    // A stale strip stays up, and its refresh is retried after the wait.
                    if self.loaded == key, !self.lanes.isEmpty { self.staleRetry = key }
                    // Mapbox bills each request: a junction that failed waits 30 s, then 5 min.
                    let wait: TimeInterval = self.retryAfter[cacheKey] == nil ? 30 : 300
                    self.retryAfter[cacheKey] = Self.uptime + wait
                }
                return
            }
            // Only the request that still owns the slot, for the line still on show, publishes.
            let owns = !Task.isCancelled && self.inFlightToken == token && self.loadedGeometry == geometry
            if owns, staleRetry == key, loaded == key { staleRetry = nil }
            // An answer for a line no longer on show is not written down either.
            if owns, let trace {
                await Self.laneCache.store(CachedLanes(raw: raw, arm: [trace.armPoint.latitude, trace.armPoint.longitude]), forKey: cacheKey)
            }
            guard owns, !Task.isCancelled, self.inFlightToken == token, loaded == key else { return }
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
        /// The way out ~60 m on: which side the road leaves to. The 200 m chord can flip on a
        /// jughandle or an S-curve ramp, so it is kept for the cache key only.
        let sideBearing: Double
        /// Where the way out is 150 m on, to ~11 m: two arms of a shallow fork that point the
        /// same way by then are still metres apart, so they never share a stored answer.
        let armSignature: String
        let armPoint: CLLocationCoordinate2D
    }

    nonisolated static func metres(_ a: [Double], _ b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a[0], longitude: a[1]).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    /// The route around the maneuver at `pivot` (its index on the route, from navigation),
    /// so the right pass of a junction is used even when the route goes through it twice.
    /// Without an index, the first route point within 20 m stands in. The window stops where
    /// the route comes back to the junction after leaving it, so another pass is never in
    /// the trace sent to Mapbox.
    nonisolated static func junctionTrace(_ route: [CLLocationCoordinate2D], pivot: Int?,
                                          around coordinate: CLLocationCoordinate2D) -> Trace? {
        guard route.count > 2 else { return nil }
        // Flat-earth metres: plenty at these distances, and no allocation per point.
        let metresPerDegree = 111_320.0
        let cosLat = cos(coordinate.latitude * .pi / 180)
        func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
            let dy = (a.latitude - b.latitude) * metresPerDegree
            let dx = (a.longitude - b.longitude) * metresPerDegree * cosLat
            return (dx * dx + dy * dy).squareRoot()
        }
        var nearest: Int
        if let pivot {
            // Navigation's index is the answer; if it does not land near the junction, the
            // two disagree, and no guess is better than the wrong pass.
            guard route.indices.contains(pivot), distance(route[pivot], coordinate) < 30 else { return nil }
            nearest = pivot
        } else if let first = route.firstIndex(where: { distance($0, coordinate) < 20 }) {
            nearest = first
        } else {
            return nil
        }
        // The corner itself: the closest point to the junction near the pivot.
        var probe = nearest
        while probe + 1 < route.count, distance(route[probe + 1], coordinate) < distance(route[probe], coordinate) { probe += 1 }
        nearest = probe
        // Back at the junction after having left it (more than 40 m away) is another pass:
        // the window stops short of it. Judged on segments, so a long segment that crosses the
        // junction without a point near it is caught too.
        func segmentDistance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
            let ax = (a.longitude - coordinate.longitude) * metresPerDegree * cosLat, ay = (a.latitude - coordinate.latitude) * metresPerDegree
            let bx = (b.longitude - coordinate.longitude) * metresPerDegree * cosLat, by = (b.latitude - coordinate.latitude) * metresPerDegree
            let dx = bx - ax, dy = by - ay
            let t = max(0, min(1, -(ax * dx + ay * dy) / max(dx * dx + dy * dy, 1e-9)))
            let px = ax + t * dx, py = ay + t * dy
            return (px * px + py * py).squareRoot()
        }
        var start = nearest, back = 0.0, left = false
        while start > 0, back < 250 {
            if distance(route[start], coordinate) > 40 { left = true }
            if left, segmentDistance(route[start - 1], route[start]) < 30 { break }
            back += distance(route[start - 1], route[start]); start -= 1
        }
        var end = nearest, ahead = 0.0
        left = false
        while end < route.count - 1, ahead < 300 {
            if distance(route[end], coordinate) > 40 { left = true }
            if left, segmentDistance(route[end], route[end + 1]) < 30 { break }
            ahead += distance(route[end], route[end + 1]); end += 1
        }
        var along = [Double](repeating: 0, count: end - start + 1)
        for i in 1..<along.count { along[i] = along[i - 1] + distance(route[start + i - 1], route[start + i]) }
        let pivotAlong = along[nearest - start]
        var path = [route[start]]
        var last = 0.0
        for i in 1..<along.count where along[i] - last >= 25 || start + i == end || start + i == nearest {
            path.append(route[start + i]); last = along[i]
        }
        // Interpolated at exactly that distance along the route (clamped to the window), not
        // the next vertex past it, which on a sparse ramp can be beyond an S-bend.
        func point(at metres: Double) -> CLLocationCoordinate2D {
            let target = min(max(pivotAlong + metres, 0), along[along.count - 1])
            guard let j = (1..<along.count).first(where: { along[$0] >= target }) else { return route[end] }
            let a = route[start + j - 1], b = route[start + j]
            let span = along[j] - along[j - 1]
            let t = span > 0 ? (target - along[j - 1]) / span : 0
            return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                          longitude: a.longitude + (b.longitude - a.longitude) * t)
        }
        let before = point(at: -40), after = point(at: 200), near = point(at: 60)
        guard distance(before, route[nearest]) > 5, distance(route[nearest], after) > 5, distance(route[nearest], near) > 5 else { return nil }
        let arm = point(at: 150)
        return Trace(path: path, inBearing: bearing(before, route[nearest]), outBearing: bearing(route[nearest], after),
                     sideBearing: bearing(route[nearest], near),
                     armSignature: String(format: "%.4f,%.4f", arm.latitude, arm.longitude), armPoint: arm)
    }

    nonisolated static func approachPath(_ route: [CLLocationCoordinate2D], around coordinate: CLLocationCoordinate2D,
                                         pivot: Int? = nil) -> [CLLocationCoordinate2D] {
        junctionTrace(route, pivot: pivot, around: coordinate)?.path ?? []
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
    /// Farthest apart the entry node and the junction node of one divided junction can be.
    nonisolated static let entryNodeMetres: Double = 15

    nonisolated static func mapboxRaw(from data: Data, at coordinate: CLLocationCoordinate2D) throws -> String? {
        let decoded = try JSONDecoder().decode(MapboxMatching.self, from: data)
        // NoMatch / NoSegment say the trace could not be matched, not that there are no lanes.
        guard decoded.code == "Ok" else { throw URLError(.cannotParseResponse) }
        let target = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        // The intersection at the junction itself, chosen before looking at lanes: picking the
        // nearest one *with* lanes let a junction 20 m on lend its arrows to this turn.
        // In trace order, so "before the junction" means something.
        var all: [(distance: Double, location: CLLocation, lanes: [MapboxMatching.LaneInfo]?)] = []
        for matching in decoded.matchings ?? [] {
            for leg in matching.legs {
                for step in leg.steps {
                    for intersection in step.intersections ?? [] where intersection.location.count == 2 {
                        let here = CLLocation(latitude: intersection.location[1], longitude: intersection.location[0])
                        all.append((here.distance(from: target), here, intersection.lanes))
                    }
                }
            }
        }
        guard let k = all.indices.min(by: { all[$0].distance < all[$1].distance }), all[k].distance <= 20 else {
            throw URLError(.cannotParseResponse)
        }
        // A divided junction has several nodes: the lanes sit on the entry node, which can be
        // a little before the nearest one. Never one after it.
        // Only the node just before it, and only as close as the two halves of one divided road
        // (`entryNodeMetres`): a junction 20 m back is a separate junction whose lanes were lit
        // for going through it, not for this turn.
        let chosen: Int
        if all[k].lanes != nil {
            chosen = k
        } else if k > 0, all[k - 1].lanes != nil, all[k - 1].distance <= 30,
                  all[k - 1].location.distance(from: all[k].location) <= entryNodeMetres {
            chosen = k - 1
        } else {
            chosen = k
        }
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
            // The approach meets the junction: a road that only passes within the query radius
            // (a frontage road alongside) has its own lanes, not these.
            guard junction.distance(to: points[nearest]) <= 8 else { continue }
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
            // A way that ends well away from the junction is the road out of it (or another
            // road), and its markings are for the next junction, not this one.
            guard score <= 25 else { continue }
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
    /// Whether OSM's lanes can be used for this maneuver: not for one worked out from the
    /// geometry, where nothing would check its guessed side.
    nonisolated static func osmCanPaint(_ maneuver: String?) -> Bool {
        !["KEEP", "SLIGHT_LEFT", "SLIGHT_RIGHT"].contains(maneuver ?? "")
    }

    /// The step's maneuver when it names a real turn; otherwise one from the route's bend at
    /// the junction, 60 m on: SLIGHT_LEFT / SLIGHT_RIGHT past 4 degrees, KEEP under that.
    nonisolated static func effectiveManeuver(_ maneuver: String?, trace: Trace?) -> String? {
        if let maneuver, maneuver.hasPrefix("TURN_") || maneuver.hasPrefix("UTURN") || maneuver.hasPrefix("ROUNDABOUT") {
            return maneuver
        }
        guard let trace else { return maneuver }
        var bend = trace.sideBearing - trace.inBearing
        if bend > 180 { bend -= 360 } else if bend < -180 { bend += 360 }
        if bend < -4 { return "SLIGHT_LEFT" }
        if bend > 4 { return "SLIGHT_RIGHT" }
        return "KEEP"
    }

    static func parse(_ raw: String, for maneuver: String?) -> [Lane] {
        // OSM with a name worked out from the geometry (Apple named no maneuver): OSM's lit
        // lanes would come from that guess alone, with nothing to check it against (a main
        // road curving right past an exit-only lane would light the exit). No strip: these
        // steps get lanes from Mapbox, whose lit lanes come from matching the actual arm.
        if !raw.hasPrefix(mapboxPrefix), let derived = maneuver, ["KEEP", "SLIGHT_LEFT", "SLIGHT_RIGHT"].contains(derived) {
            return []
        }
        if raw.hasPrefix(mapboxPrefix) {
            let lanes = parseMapbox(raw)
            // The lit lanes must actually point the maneuver's way, or they were matched to
            // another turn (a node before the junction, the other arm): no strip beats a wrong
            // one. Roundabouts and U-turns are left alone; their paint is its own thing.
            let wanted = maneuver ?? "STRAIGHT"
            guard !wanted.hasPrefix("ROUNDABOUT"), !wanted.hasPrefix("UTURN") else { return lanes }
            let leftish: Set<Indication> = [.left, .slightLeft, .sharpLeft, .mergeLeft]
            let rightish: Set<Indication> = [.right, .slightRight, .sharpRight, .mergeRight]
            let gentle = wanted.contains("SLIGHT") || wanted.contains("FORK") || wanted.contains("RAMP")
                || wanted.contains("MERGE")
            let keepOn = wanted == "KEEP"
            // Each lit lane on its own: a lane lit for a movement this maneuver is not making is
            // not lit here. If that leaves none, the strip was for another turn: none at all.
            func serves(_ indication: Indication) -> Bool {
                if indication.servedManeuvers.contains(wanted) { return true }
                if wanted.contains("LEFT"), leftish.contains(indication) { return true }
                if wanted.contains("RIGHT"), rightish.contains(indication) { return true }
                if (gentle || keepOn || wanted == "STRAIGHT"), indication == .through || indication == .none { return true }
                // Keeping on, with no side to go by: only lanes that carry on.
                return false
            }
            let checked = lanes.map { lane in
                Lane(id: lane.id, indications: lane.indications,
                     isRecommended: lane.isRecommended && lane.indications.contains(where: serves))
            }
            return checked.contains(where: \.isRecommended) ? checked : []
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
