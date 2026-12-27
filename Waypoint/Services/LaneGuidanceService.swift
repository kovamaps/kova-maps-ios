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
    /// One lookup for the phone's screen and the car's: the same junction is asked about once,
    /// and both screens show the same row at the same moment.
    static let shared = LaneGuidanceService()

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

        func opposes(right: Bool) -> Bool {
            switch self {
            case .left, .slightLeft, .sharpLeft, .mergeLeft: right
            case .right, .slightRight, .sharpRight, .mergeRight: !right
            case .reverse: true
            case .through, .none: false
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
            // A plain left or right arrow is not lit for a slight turn: at a fork the slight
            // turn is usually the lane carrying on, and the left arrow is the turn off.
            case .left: ["TURN_LEFT", "TURN_SHARP_LEFT"]
            case .slightLeft: ["TURN_SLIGHT_LEFT", "TURN_LEFT"]
            case .sharpLeft: ["TURN_SHARP_LEFT", "TURN_LEFT"]
            case .right: ["TURN_RIGHT", "TURN_SHARP_RIGHT"]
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
    /// The junction being approached within lookup distance, if any: until it has its answer,
    /// OpenStreetMap's slot is not spent on prefetching.
    private var liveKey: Key?
    /// The junction being approached whose lookup failed and is waiting to retry.
    private var liveWaiting: Key?
    /// When the junction being approached may be asked again after its lookup (or its stale
    /// strip's refresh) failed.
    private var liveRetry: (key: Key, at: TimeInterval)?
    /// Nothing about to ask OpenStreetMap for the junction being approached: it has its answer,
    /// or its lookup failed and waits (a Mapbox outage, when OSM matters most for the next).
    /// A wait that is over counts as about to ask, whether or not the retry has started yet:
    /// the live load reads the disk before it claims the slot, and a prefetch scheduled on the
    /// same fix must not take OpenStreetMap's slot in that gap.
    /// Unless the junction has since been answered with nothing left to refresh (a fresh row
    /// on disk, an answer from a load that no longer owned the slot, no trace to ask about):
    /// that retry never runs, and must not hold the prefetch off for the rest of the step.
    private var liveSettled: Bool {
        guard let liveKey else { return true }
        if loaded == liveKey, staleRetry != liveKey { return true }
        if let retry = liveRetry, retry.key == liveKey, clock.now() >= retry.at { return false }
        return loaded == liveKey || liveWaiting == liveKey
    }

    /// The lanes, only if they are the ones loaded for this trip and step: a lookup still
    /// out for the junction just passed must not label the next one.
    func lanes(forTrip trip: UUID?, step: Int) -> [Lane]? {
        guard let trip, loaded == Key(trip: trip, step: step), !lanes.isEmpty else { return nil }
        return lanes
    }

    struct Key: Equatable {
        let trip: UUID
        let step: Int
    }
    /// Seconds on a clock that never steps backwards (uptime), for the Overpass gap: a wall
    /// clock set back mid-drive must not block lookups until it catches up. Mapbox has no gap.
    private var lastOverpassRequest: TimeInterval = -.infinity
    /// The last Overpass request actually sent, and the slots reserved by waits still under
    /// way: a cancelled wait hands its slot back to whichever of these is latest.
    private var lastOverpassSent: TimeInterval = -.infinity
    private var overpassReservations: [UUID: TimeInterval] = [:]
    /// The trip and step whose row is on show. Latched: on once the junction is close enough,
    /// off only past 850 m or at another step, so slowing for the exit (below the highway
    /// speed that set the 800 m range) does not take the arrows away when they matter.
    private(set) var shownKey: Key?
    /// The upcoming junctions already warmed into the disk cache this session.
    private var prefetchSignature: String?
    private var prefetchTask: Task<Void, Never>?
    /// Prefetches let go at a new step, still finishing (tests wait for them).
    private var retiredPrefetchTasks: [UUID: Task<Void, Never>] = [:]
    /// Steps of this signature already queued or skipped, and the junctions still to warm.
    /// Steps already looked at for prefetching (duplicates included).
    private var prefetchQueued: Set<Int> = []
    /// Junctions ahead whose OSM prefetch waits for a free slot.
    private var osmPending: [Junction] = []
    /// The distinct junctions queued for this step: only these count toward the two.
    /// (Metres left to the end of the route at each.)
    private var prefetchJunctions: [Double] = []
    private var prefetchQueue: [Junction] = []
    private var prefetchToken: UUID?
    /// Mapbox requests under way, by junction, each with the token of the call that owns it.
    private var mapboxRequests: [String: (token: UUID, task: Task<MapboxResult, Never>)] = [:]
    /// Mapbox answers already in, for ten minutes (the trip's junctions just ahead).
    private var mapboxAnswers: [String: (result: MapboxResult, at: TimeInterval)] = [:]
    /// Seconds on a clock that never steps backwards (uptime), and sleeping on it: the
    /// four-second Overpass gap and the retry waits. Given at init, so tests run both on a
    /// clock of their own.
    struct Clock {
        var now: @MainActor () -> TimeInterval
        var sleep: @MainActor (TimeInterval) async -> Void

        static var uptime: Clock {
            Clock(now: { ProcessInfo.processInfo.systemUptime }, sleep: { try? await Task.sleep(for: .seconds($0)) })
        }
    }
    private let clock: Clock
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
    private var traceMemo: (key: Key, geometry: Int, junction: Junction?)?
    private var inFlight: Task<Void, Never>?

    /// Lane paint is as static as a speed limit sign — the arrows on the tarmac at a junction are
    /// the same next week. Cached by junction and approach direction, so a road driven once puts
    /// its arrows up instantly on every later drive instead of waiting on Overpass.
    /// Fresh for 30 days, kept for 90, so an expired junction's arrows can go up immediately
    /// while the current markings are fetched underneath them.
    private static let laneCache = DiskCache<CachedLanes>(
        name: "lane-guidance-mapbox-v6",
        ttl: 30 * 24 * 3600,
        retention: 90 * 24 * 3600,
        // Junction keys trace the roads someone drove: cleared at sign-out with the place data.
        accountBound: true
    )
    /// Arms Mapbox could not match to the route's junction (the trace matched elsewhere, or the
    /// junction's ways disagreed with the route's): not asked again for a week, so an unmatched
    /// arm is not billed on every drive, but not written off for a month either.
    /// A Mapbox row that lights nothing this turn uses: not asked again for a day (keyed on the
    /// junction, the arms and the turn), so a junction whose row never fits is not billed on
    /// every drive past it.
    private static let rowFailsTurnCache = DiskCache<Bool>(
        name: "lane-guidance-row-fails-turn-v1",
        ttl: 24 * 3600,
        retention: 24 * 3600,
        accountBound: true
    )
    private static let notMatchedCache = DiskCache<Bool>(
        name: "lane-guidance-unmatched-v1",
        ttl: 7 * 24 * 3600,
        retention: 7 * 24 * 3600,
        accountBound: true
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
        case answered(String?, cacheOnDisk: Bool = true)
        case failed

        var summary: String {
            switch self {
            case .answered(let raw, _): raw ?? "none"
            case .failed: "failed"
            }
        }
    }

    /// ~11m of latitude, and 15° of approach. Fine enough that the two directions through a
    /// junction stay separate answers, coarse enough that arriving a few metres off the last
    /// drive's line still hits.
    /// The stored-answer key: the junction, the way in, the way out near and far, where the
    /// way out is 150 m on, and the turn as worked out — so two turns there never share one.
    nonisolated static func storeKey(at coordinate: CLLocationCoordinate2D, bearing: CLLocationDirection?,
                                     maneuver: String?, trace: Trace?) -> String {
        // Recheck gentle turns whose cached rows may belong to an earlier fork.
        let split = trace.map { angleDifference($0.inBearing, $0.exitBearing) <= 45 } ?? false
        return (split ? "branch-v4:" : "") + cacheKey(at: coordinate, bearing: trace?.inBearing ?? bearing)
            + "|out:" + (trace.map { String(Int(($0.outBearing / 10).rounded()) * 10 % 360) } ?? "-")
            + "|near:" + (trace.map { String(Int(($0.sideBearing / 10).rounded()) * 10 % 360) } ?? "-")
            + "|arm:" + (trace?.armSignature ?? "-")
            + "|" + (effectiveManeuver(maneuver, trace: trace) ?? "-")
            // A worked-out KEEP or SLIGHT now asks OSM too (a fork told apart by its geometry):
            // a "no lanes" stored before that, from Mapbox alone, is not reused.
            + (osmCanPaint(effectiveManeuver(maneuver, trace: trace)) ? "" : "|fork")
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

    init(session: URLSession = MapMatchingSession.shared, clock: Clock = .uptime) {
        self.session = session
        self.clock = clock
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
        prefetchTask?.cancel()
        prefetchTask = nil
        for task in retiredPrefetchTasks.values { task.cancel() }
        retiredPrefetchTasks = [:]
        prefetchSignature = nil
        liveKey = nil
        liveWaiting = nil
        liveRetry = nil
        prefetchQueued = []
        prefetchJunctions = []
        prefetchQueue = []
        osmPending = []
        for request in mapboxRequests.values { request.task.cancel() }
        mapboxRequests = [:]
        mapboxAnswers = [:]
        lanes = []
        loaded = nil
        shownKey = nil
    }

    // MARK: One call per fix, for both screens

    /// Everything per fix, from the trip itself: which row may show (`visibleLanes`), the lookup
    /// for the junction ahead, and warming the two after it. Off the route, or with a fix that
    /// says a turn may have been missed, nothing shows and nothing is looked up: the junction
    /// ahead on the old route is not where the car is going.
    func refresh(for navigation: NavigationViewModel, course: CLLocationDirection?) async {
        let trip = navigation.route?.id
        let step = navigation.currentStepIndex + 1
        guard updateVisibility(for: navigation) else {
            // Off the route (or a turn maybe missed): the old route's junctions are not where the
            // car is going. Lookups and prefetches for them stop; the row is already down.
            suspend()
            return
        }
        // One doubtful fix: what is shown stays, but nothing new is asked until a clean one.
        guard navigation.isCleanlyOnRoute else { return }
        prefetchUpcoming(for: navigation)
        await refreshIfNeeded(
            tripID: trip, stepIndex: step,
            // Both halves describe the same junction: the point where the step being driven
            // ends (the next step's start), and the turn made there (this step's instruction).
            maneuver: navigation.currentStep?.maneuver,
            maneuverCoordinate: navigation.nextStep?.startCoordinate,
            approachBearing: navigation.matchedCourse ?? course,
            distanceToManeuver: navigation.distanceToNextManeuver,
            route: navigation.route?.coordinates ?? [],
            pivotIndex: navigation.nextManeuverRouteIndex)
    }

    /// Stops the work under way for the route's junctions, keeping what is cached.
    private func suspend() {
        guard inFlight != nil || prefetchTask != nil || !retiredPrefetchTasks.isEmpty || !mapboxRequests.isEmpty || !lanes.isEmpty || loaded != nil else { return }
        inFlight?.cancel(); inFlight = nil; inFlightKey = nil; inFlightToken = nil
        prefetchTask?.cancel(); prefetchTask = nil
        for task in retiredPrefetchTasks.values { task.cancel() }
        retiredPrefetchTasks = [:]
        // The network requests themselves, not only the tasks waiting on them.
        for request in mapboxRequests.values { request.task.cancel() }
        mapboxRequests = [:]
        prefetchQueue = []; prefetchQueued = []; prefetchJunctions = []; osmPending = []; prefetchSignature = nil
        liveKey = nil; liveWaiting = nil; liveRetry = nil
        activeLoad = nil
        lanes = []; loaded = nil; staleRetry = nil
    }

    /// The latch for this fix, synchronously, before any lookup is awaited. Returns false when
    /// lanes do not apply at all (off the route, a turn maybe missed, not a drive).
    @discardableResult
    func updateVisibility(for navigation: NavigationViewModel) -> Bool {
        let suppressed = !navigation.isOnRouteForGuidance || navigation.travelMode != .automobile
        updateVisibility(tripID: navigation.route?.id, step: navigation.currentStepIndex + 1,
                         distance: navigation.distanceToNextManeuver, speed: navigation.currentSpeed, suppressed: suppressed)
        return !suppressed
    }

    /// Latches the row on or off for this trip and step. See `shownKey`.
    func updateVisibility(tripID: UUID?, step: Int, distance: Double?, speed: Double?, suppressed: Bool) {
        guard !suppressed, let tripID, let distance else {
            if shownKey != nil { shownKey = nil }
            return
        }
        let key = Key(trip: tripID, step: step)
        let on = shownKey == key ? distance <= Self.hideBeyondMetres : distance <= Self.showWithinMetres(metresPerSecond: speed)
        let wanted = on ? key : nil
        if shownKey != wanted { shownKey = wanted }
    }

    /// The row to draw now: loaded for this trip and step, and latched on.
    func visibleLanes(forTrip trip: UUID?, step: Int) -> [Lane]? {
        guard let trip, shownKey == Key(trip: trip, step: step) else { return nil }
        return lanes(forTrip: trip, step: step)
    }

    /// Past this the latched row comes down.
    nonisolated static let hideBeyondMetres: Double = 850

    /// Warms the disk cache for the next two distinct junctions within 1,200 m after the one
    /// being looked up, once per trip, route and step: a close pair (an exit, then a fork 300 m
    /// on) has its second row ready the moment the first is passed.
    private func prefetchUpcoming(for navigation: NavigationViewModel) {
        guard let route = navigation.route else { return }
        let signature = "\(route.id)|\(navigation.currentStepIndex)|\(navigation.geometryRevision)"
        if signature != prefetchSignature {
            // A new step, route or line: what was queued for the old one is moot.
            prefetchSignature = signature
            prefetchQueued = []
            prefetchJunctions = []
            prefetchQueue = []
            osmPending = []
            // A prefetch still running for the old one is let go, not cancelled: the Mapbox
            // request it waits on may be the new step's own lookup, shared. Its junction takes
            // no OpenStreetMap slot and queues nothing (it no longer holds the token); one
            // still ahead is queued afresh below, and Mapbox's answer is reused.
            if let running = prefetchTask, let old = prefetchToken { retiredPrefetchTasks[old] = running }
            prefetchToken = nil
            prefetchTask = nil
        }
        // (Two junctions queued stops only the search below: a pending OSM retry still runs.)
        var j = navigation.currentStepIndex + 2
        // Junctions further than 1,200 m now are looked at again on later fixes as they close.
        while prefetchJunctions.count < 2, route.steps.indices.contains(j) {
            defer { j += 1 }
            guard !prefetchQueued.contains(j) else { continue }
            guard let distance = navigation.distanceToStep(j) else { continue }
            if distance > fetchWithinMetres { break }
            guard let coordinate = route.steps[j].startCoordinate,
                  let pivot = navigation.routeIndex(ofStep: j) else { continue }
            // Distinct junctions only: two steps at one node are one row.
            // A duplicate step (of the junction being looked up, or of one already queued) is
            // marked seen without using up one of the two. Duplicate by place along the route
            // (within 5 m), not distance alone: a slip-lane fork 15 m on is a junction of its own.
            // Kept as metres left to the end of the route at each junction, which do not change
            // as the car drives on.
            let leftAt = navigation.remainingDistance - distance
            let lookedUp = navigation.distanceToStep(navigation.currentStepIndex + 1).map { navigation.remainingDistance - $0 }
            let seen = [lookedUp].compactMap { $0 } + prefetchJunctions
            if seen.contains(where: { abs($0 - leftAt) < 5 }) { prefetchQueued.insert(j); continue }
            guard let junction = Self.junction(route: route.coordinates, pivot: pivot, at: coordinate,
                                               maneuver: route.steps[j - 1].maneuver, bearing: nil) else { continue }
            prefetchQueued.insert(j)
            prefetchJunctions.append(leftAt)
            prefetchQueue.append(junction)
        }
        // A junction whose OSM fallback found the slot busy: tried again once it is free and
        // the junction being approached has nothing running (Mapbox's answer is reused).
        if !osmPending.isEmpty, prefetchTask == nil, inFlight == nil, liveSettled,
           clock.now() >= lastOverpassRequest + 4 {
            prefetchQueue.append(contentsOf: osmPending)
            osmPending = []
        }
        guard !prefetchQueue.isEmpty, prefetchTask == nil else { return }
        let token = UUID()
        prefetchToken = token
        prefetchTask = Task { @MainActor [weak self] in
            while let service = self, !Task.isCancelled, service.prefetchToken == token, !service.prefetchQueue.isEmpty {
                let junction = service.prefetchQueue.removeFirst()
                await service.warm(junction, token: token)
            }
            guard let service = self else { return }
            if service.prefetchToken == token { service.prefetchTask = nil }
            // Let go at a new step: off that list once done.
            service.retiredPrefetchTasks[token] = nil
        }
    }

    /// Puts one junction's row in the disk cache, unless it is there or known unmatched.
    private func warm(_ junction: Junction, token: UUID) async {
        let generation = AccountSession.generation
        if let cached = await Self.laneCache.cached(forKey: junction.cacheKey), cached.isFresh { return }
        if await Self.notMatchedCache.cached(forKey: junction.unmatchedKey)?.isFresh == true { return }
        if await Self.rowFailsTurnCache.cached(forKey: junction.cacheKey)?.isFresh == true { return }
        // Let go (a new step, route or line) during the disk reads: no Mapbox request is
        // bought for the old junction. One still ahead is queued afresh.
        guard !Task.isCancelled, prefetchToken == token else { return }
        // Mapbox only: OpenStreetMap's four-second slot is kept for the junction being
        // approached, which asks it itself if Mapbox has nothing. Only a usable row is stored:
        // Mapbox's "no lanes" alone is not the final answer for a turn OSM may paint.
        let result = await mapboxShared(junction)
        guard !Task.isCancelled else { return }
        guard case .lanes(let raw) = result, Self.isRenderable(raw),
              !Self.parse(raw, for: junction.maneuver, bend: junction.bend).isEmpty else {
            // Nothing usable from Mapbox: the lane tile for the junction is fetched now (one file
            // off a CDN, no request gap), so the live lookup answers from memory on the run-in
            // instead of spending its first seconds on the download.
            guard !Task.isCancelled else { return }
            let tile = await LaneTileService.shared.ways(near: junction.coordinate)
            guard !Task.isCancelled else { return }
            // The tile lights this turn's lanes: the live lookup answers from it in memory.
            // Overpass is not asked, and nothing goes on disk to outlive a newer tile.
            if let tile, let raw = Self.osmRow(in: tile, for: junction, allRoads: false),
               !Self.parse(raw, for: junction.maneuver, bend: junction.bend).isEmpty { return }
            // Where a covered tile shows no paint on the way in at all, the live lookup would
            // not ask Overpass either (`lookUp`'s `pointless`): nor does the prefetch.
            if Self.overpassIsPointless(for: junction, tile: tile) { return }
            // A tile covers the junction: an Overpass row written to disk here would hide the
            // tile's (and every later tile's) answer for a month. The live lookup asks Overpass
            // itself if it must.
            guard tile == nil else { return }
            // Covered, but the CDN didn't answer for the tile: the same, so no Overpass row goes
            // on disk to outlive the tile once it loads.
            guard await !LaneTileService.shared.covers(junction.coordinate) else { return }
            await warmFromOSM(junction, token: token)
            return
        }
        await Self.laneCache.store(CachedLanes(raw: raw, arm: [junction.trace.armPoint.latitude, junction.trace.armPoint.longitude]),
                                   forKey: junction.cacheKey, since: generation)
        SpeedLimitService.diag("lanes prefetched \(junction.cacheKey) -> \(raw)")
    }

    /// No usable Mapbox row for a junction ahead: OpenStreetMap's paint fetched now, so a turn
    /// close behind the current one has it ready. Only when the four-second slot is free at
    /// once and the junction being approached has no lookup running (it keeps priority); a
    /// usable row is stored as the live lookup would store it.
    private func warmFromOSM(_ junction: Junction, token: UUID) async {
        let generation = AccountSession.generation
        // A prefetch cancelled (off the route) or let go (a new step, route or line) takes no
        // slot and queues nothing.
        guard Self.osmCanPaint(junction.maneuver), !Task.isCancelled, prefetchToken == token else { return }
        guard inFlight == nil, liveSettled, clock.now() >= lastOverpassRequest + 4 else {
            // Busy: kept for a later fix, not dropped.
            if !osmPending.contains(where: { $0.cacheKey == junction.cacheKey }) { osmPending.append(junction) }
            return
        }
        lastOverpassRequest = clock.now()
        lastOverpassSent = lastOverpassRequest
        let osm = await fetch(for: junction)
        guard !Task.isCancelled, case .answered(let raw?, _) = osm,
              !Self.parse(raw, for: junction.maneuver, bend: junction.bend).isEmpty else { return }
        await Self.laneCache.store(CachedLanes(raw: raw, arm: [junction.trace.armPoint.latitude, junction.trace.armPoint.longitude]),
                                   forKey: junction.cacheKey, since: generation)
        SpeedLimitService.diag("lanes prefetched from osm \(junction.cacheKey) -> \(raw)")
    }

    /// An unnamed step whose covered tile shows no paint on the way in: Overpass's roads would
    /// unlock nothing there, so the shared server is not asked.
    private static func overpassIsPointless(for junction: Junction, tile: [OverpassResponse.Element]?) -> Bool {
        !osmCanPaint(junction.maneuver) && tile.map {
            approachLanes(in: $0, at: junction.coordinate, travelling: junction.trace.inBearing,
                          approach: junction.trace.approach) == nil
        } == true
    }

    /// One junction's lookup, worked out once: where it is, the route around it, the turn.
    struct Junction {
        let coordinate: CLLocationCoordinate2D
        let trace: Trace
        let maneuver: String?
        let bearing: CLLocationDirection?
        let cacheKey: String
        // Retry old misses under the wider split check without discarding successful rows.
        var unmatchedKey: String { "split-v2:" + cacheKey }

        /// Degrees the route bends at the junction: negative left, positive right. The larger of
        /// the bend 60 m on and 200 m on, so a tapered exit (a few degrees at first) reads as
        /// the turn it becomes.
        var bend: Double {
            let near = Self.signedBend(from: trace.inBearing, to: trace.sideBearing)
            let far = Self.signedBend(from: trace.inBearing, to: trace.outBearing)
            return abs(far) > abs(near) ? far : near
        }

        static func signedBend(from a: Double, to b: Double) -> Double {
            var bend = b - a
            if bend > 180 { bend -= 360 } else if bend < -180 { bend += 360 }
            return bend
        }
    }

    nonisolated static func junction(route: [CLLocationCoordinate2D], pivot: Int?, at coordinate: CLLocationCoordinate2D,
                                     maneuver: String?, bearing: CLLocationDirection?) -> Junction? {
        guard var trace = junctionTrace(route, pivot: pivot, around: coordinate) else { return nil }
        trace.announcedManeuver = maneuver
        return Junction(coordinate: coordinate, trace: trace, maneuver: effectiveManeuver(maneuver, trace: trace),
                        bearing: trace.inBearing,
                        cacheKey: storeKey(at: coordinate, bearing: bearing, maneuver: maneuver, trace: trace))
    }

    /// Mapbox first (no request gap; it bills per request and answers fast), then OpenStreetMap
    /// for a named turn when Mapbox has nothing usable. A Mapbox row is checked against the
    /// turn before it counts: one that lights nothing this turn uses is no answer, so OSM is
    /// still asked and the row is not stored.
    /// One lookup per junction at a time, shared by the live load and the prefetch, so a
    /// junction is never billed twice because a step advanced while it was being warmed.
    private func lookUpShared(_ junction: Junction, allowOverpass: Bool) async -> Lookup {
        await lookUp(junction, allowOverpass: allowOverpass)
    }

    /// The Mapbox request for a junction, one at a time and shared by the live load and the
    /// prefetch, so it is never billed twice. Each caller then does its own fallback. The slot
    /// is owned by a token: a request cancelled by a reset cannot clear its replacement.
    private func mapboxShared(_ junction: Junction) async -> MapboxResult {
        // A prefetch that finished a moment before the junction became current: its answer is
        // used, not bought again.
        if let done = mapboxAnswers[junction.cacheKey], clock.now() - done.at < 600 { return done.result }
        if let running = mapboxRequests[junction.cacheKey] { return await running.task.value }
        let token = UUID()
        let session = session
        let task = Task { @MainActor () -> MapboxResult in
            await Self.fetchMapbox(at: junction.coordinate, trace: junction.trace, session: session)
        }
        mapboxRequests[junction.cacheKey] = (token, task)
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if mapboxRequests[junction.cacheKey]?.token == token {
            mapboxRequests[junction.cacheKey] = nil
            if case .failed = result {} else if !Task.isCancelled {
                mapboxAnswers = mapboxAnswers.filter { clock.now() - $0.value.at < 600 }
                mapboxAnswers[junction.cacheKey] = (result, clock.now())
            }
        }
        return result
    }

    private func lookUp(_ junction: Junction, allowOverpass: Bool = true) async -> Lookup {
        // The account open when the lookup began: a write after a sign-out is dropped.
        let generation = AccountSession.generation
        var lookup: Lookup = .failed
        var mapboxUnmatched = false
        var mapboxRowWrong = false
        var unmatchedFromCache = false
        if await Self.notMatchedCache.cached(forKey: junction.unmatchedKey)?.isFresh == true {
            mapboxUnmatched = true
            unmatchedFromCache = true
        } else if await Self.rowFailsTurnCache.cached(forKey: junction.cacheKey)?.isFresh == true {
            mapboxRowWrong = true
        } else {
            switch await mapboxShared(junction) {
            case .lanes(let raw) where Self.isRenderable(raw) && !Self.parse(raw, for: junction.maneuver, bend: junction.bend).isEmpty:
                lookup = .answered(raw)
            case .lanes(let raw):
                // A row that lights nothing this turn uses: not stored, OSM asked, and retried
                // on the short backoff rather than written off for a week.
                SpeedLimitService.diag("lanes mapbox row fails the turn \(junction.maneuver ?? "-"): \(raw)")
                mapboxRowWrong = true
                await Self.rowFailsTurnCache.store(true, forKey: junction.cacheKey, since: generation)
            case .noLanes:
                lookup = .answered(nil)
            case .armMismatch:
                // Mapbox followed the fork's other arm: OSM is asked, and Mapbox is left alone
                // here for a day.
                mapboxRowWrong = true
                await Self.rowFailsTurnCache.store(true, forKey: junction.cacheKey, since: generation)
            case .notMatched:
                mapboxUnmatched = true
            case .failed, .displaced:
                lookup = .failed
            }
            SpeedLimitService.diag("lanes mapbox \(junction.cacheKey) unmatched=\(mapboxUnmatched) -> \(lookup.summary)")
        }
        let usable: Bool = { if case .answered(.some, _) = lookup { true } else { false } }()
        if !usable, allowOverpass, !Task.isCancelled {
            let tile = await LaneTileService.shared.ways(near: junction.coordinate)
            if let tile, !Task.isCancelled,
               let raw = Self.osmRow(in: tile, for: junction, allRoads: false),
               !Self.parse(raw, for: junction.maneuver, bend: junction.bend).isEmpty {
                return .answered(raw, cacheOnDisk: false)
            }
            // An unnamed step (a possible fork) needs the roads around it, which only Overpass
            // has; but where a covered tile shows no paint on the way in at all, there is
            // nothing for those roads to unlock, and the shared server is not asked: the step
            // stands as it did before OSM could answer unnamed steps.
            let pointless = Self.overpassIsPointless(for: junction, tile: tile)
            if !pointless {
                await waitForOverpassSlot()
                // Left the route while waiting for the slot: nothing is sent.
                guard !Task.isCancelled else { return .failed }
                let osm = await fetch(for: junction)
                SpeedLimitService.diag("lanes osm \(junction.cacheKey) -> \(osm.summary)")
                switch (lookup, osm) {
                case (_, .answered(.some, _)): lookup = osm
                // Mapbox's own "no lanes here" stands only once OSM has answered too: a timed-out
                // Overpass leaves the question open, retried, never a month of "no lanes".
                case (_, .failed): lookup = .failed
                // If Mapbox failed, OSM's "nothing" is not proof either (OSM rarely tags lanes).
                case (.failed, _) where !mapboxUnmatched: lookup = .failed
                default: break
                }
                if case .answered(let raw?, _) = lookup, Self.parse(raw, for: junction.maneuver, bend: junction.bend).isEmpty {
                    // OSM's paint lights nothing for this turn either: no strip, not stored.
                    lookup = .failed
                }
            }
        }
        let answeredWithLanes: Bool = { if case .answered(.some, _) = lookup { true } else { false } }()
        if mapboxRowWrong, !answeredWithLanes { return .failed }
        if mapboxUnmatched, !usable {
            // Not matched (or a row for another turn) and nothing from OSM: remembered for a
            // week, never stored as "no lanes" for a month.
            if case .answered(.some, _) = lookup {} else {
                // Written only when Mapbox itself said so: re-writing it from the cached entry
                // pushed the week's retry back on every commute, for ever.
                if !unmatchedFromCache { await Self.notMatchedCache.store(true, forKey: junction.unmatchedKey, since: generation) }
                return .failed
            }
        }
        return lookup
    }

    /// One Overpass request every four seconds at most: a free, shared, community-run server.
    private func waitForOverpassSlot() async {
        // The slot is reserved before waiting for it, so the live lookup and a prefetch that
        // both wait cannot wake together and send two requests at once.
        let start = max(clock.now(), lastOverpassRequest + 4)
        lastOverpassRequest = start
        let reservation = UUID()
        overpassReservations[reservation] = start
        let wait = start - clock.now()
        if wait > 0 { await clock.sleep(wait) }
        overpassReservations[reservation] = nil
        if Task.isCancelled {
            // Cancelled while waiting (left the route, a new step): nothing is sent, so the
            // slot is handed back to the latest request sent or still waiting. Two overlapping
            // cancellations do not restore each other's abandoned slots.
            lastOverpassRequest = max(lastOverpassSent, overpassReservations.values.max() ?? -.infinity)
        } else {
            lastOverpassSent = max(lastOverpassSent, start)
        }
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
            liveKey = nil
            clearIfShowing()
            return
        }
        liveKey = key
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
        // A junction driven before answers from disk on this very fix — no request, and the
        // arrows are up before the run-in rather than partway through it. The turn taken is
        // part of the answer (which lanes are lit), so the key holds the way in and the way
        // out, both from the route at the junction.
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
        // Worked out once per maneuver: through a backoff, later fixes reuse it instead of
        // walking the route again.
        let junction: Junction?
        if let held = traceMemo, held.key == key, held.geometry == loadedGeometry {
            junction = held.junction
        } else {
            junction = Self.junction(route: route, pivot: pivotIndex, at: coordinate, maneuver: maneuver, bearing: bearing)
            // Only an answer from navigation's own index is kept; a guess is redone next fix.
            if pivotIndex != nil, junction != nil { traceMemo = (key, loadedGeometry ?? 0, junction) }
        }
        // No trace (navigation and the geometry disagree, or too little route): no lanes from
        // any source. OSM alone, with the car's course from a kilometre out, is a guess.
        guard let junction else {
            lanes = []; loaded = key
            if staleRetry == key { staleRetry = nil }
            if liveRetry?.key == key { liveRetry = nil }
            return
        }
        let cacheKey = junction.cacheKey
        if staleRetry == key {
            // Only the refresh is due; the stale strip is already up.
            if let until = retryAfter[cacheKey], clock.now() < until { holdForRetry(key, until: until); return }
        }
        var showingStale = staleRetry == key
        let cached = staleRetry != key ? await Self.laneCache.cached(forKey: cacheKey) : nil
        guard activeLoad == load, loadedGeometry == geometry, !Task.isCancelled else { return }
        if let cached, let stored = cached.value.arm, stored.count == 2,
           Self.metres(stored, junction.trace.armPoint) > 6 {
            // Same key, different arm: treated as never stored.
        } else if let cached {
            loaded = key
            lanes = cached.value.raw.map { Self.parse($0, for: junction.maneuver, bend: junction.bend) } ?? []
            // Fresh is the whole answer. An expired entry still goes up straight away — junctions
            // get repainted far less often than they get driven — but it's refreshed underneath.
            // A failed lookup's retry for this junction is moot once it is answered from disk.
            if cached.isFresh {
                if liveRetry?.key == key { liveRetry = nil }
                return
            }
            showingStale = true
            // Due a refresh from now on.
            staleRetry = key
        }
        // Checked after the disk: a junction whose refresh failed still shows what is stored.
        if let until = retryAfter[cacheKey], clock.now() < until { holdForRetry(key, until: until); return }

        loaded = key
        if !showingStale {
            // The previous junction's arrows come down the moment a new one is being looked up.
            // Arrows already up from an expired entry stay put: blanking them to re-fetch what
            // they probably still say would be a flicker for nothing.
            lanes = []
        }

        // One refresh per junction at a time: a slow one is not cancelled and restarted by
        // the next fix.
        if inFlightKey == key, inFlight != nil { return }
        inFlight?.cancel()
        inFlightKey = key
        let token = UUID()
        inFlightToken = token
        let generation = AccountSession.generation
        let task = Task { @MainActor [weak self] in
            // Cleared only by the request that holds the slot, never an older one.
            defer { if self?.inFlightToken == token { self?.inFlight = nil; self?.inFlightKey = nil } }
            guard let self else { return }
            let lookup = await self.lookUpShared(junction, allowOverpass: true)
            // Only a real answer gets written down. A timed-out Overpass isn't evidence that a
            // junction has no lane markings.
            guard case .answered(let raw, let cacheOnDisk) = lookup else {
                if Task.isCancelled { return }
                if self.loaded == key, self.lanes.isEmpty { self.loaded = nil }
                // A stale strip stays up, and its refresh is retried after the wait.
                if self.loaded == key, !self.lanes.isEmpty { self.staleRetry = key }
                self.liveWaiting = key
                // Mapbox bills each request: a junction that failed waits 8 s, then 5 min.
                let wait: TimeInterval = self.retryAfter[cacheKey] == nil ? 8 : 300
                self.retryAfter[cacheKey] = self.clock.now() + wait
                self.liveRetry = (key, self.clock.now() + wait)
                return
            }
            // Only the request that still owns the slot, for the line still on show, publishes.
            let owns = !Task.isCancelled && self.inFlightToken == token && self.loadedGeometry == geometry
            if owns, self.liveRetry?.key == key { self.liveRetry = nil }
            if owns, self.staleRetry == key, self.loaded == key { self.staleRetry = nil }
            // An answer for a line no longer on show is not written down either.
            if owns, cacheOnDisk {
                await Self.laneCache.store(CachedLanes(raw: raw, arm: [junction.trace.armPoint.latitude, junction.trace.armPoint.longitude]),
                                           forKey: cacheKey, since: generation)
            }
            guard owns, !Task.isCancelled, self.inFlightToken == token, self.loaded == key else { return }
            self.lanes = raw.map { Self.parse($0, for: junction.maneuver, bend: junction.bend) } ?? []
            SpeedLimitService.diag("lanes shown step=\(key.step) count=\(self.lanes.count)")
        }
        inFlight = task
        await task.value
    }

    /// The junction being approached is waiting out a failed lookup's backoff, perhaps one
    /// recorded before a suspension (off the route and back) or for the same junction under an
    /// earlier step's key (a reroute): marked waiting, with its retry due when the backoff ends,
    /// so the prefetch ahead is not held off meanwhile and does not take the slot as it ends.
    private func holdForRetry(_ key: Key, until: TimeInterval) {
        liveWaiting = key
        liveRetry = (key, until)
    }

    private func fetch(for junction: Junction) async -> Lookup {
        let coordinate = junction.coordinate
        // Every way within 30m of the junction carrying any flavour of turn:lanes, with its
        // geometry — the geometry is what says whether it's the road being driven or the one
        // crossing it — and every road there a car drives, lane-tagged or not, whose arms tell
        // which side of a fork the route takes (one missing would make a middle arm an edge
        // one). No count limit: Overpass returns ways by id, and a cut could drop that arm.
        let around = "around:30,\(coordinate.latitude),\(coordinate.longitude)"
        let query = """
        [out:json][timeout:5];(way(\(around))[~"^turn:lanes"~"."];way(\(around))[highway~"^(motorway|trunk|primary|secondary|tertiary|unclassified|residential)(_link)?$"];);out geom;
        """
        let body = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
            .data(using: .utf8)
        // The camera service's servers, tried in turn with an app name, so one full server or a
        // block on anonymous clients doesn't leave every junction without lanes. Short in all:
        // a junction a few hundred metres off is no use answered after it.
        let started = Date()
        for endpoint in SpeedCameraService.overpassEndpoints {
            let left = Self.overpassBudget - Date().timeIntervalSince(started)
            guard left > 1, !Task.isCancelled, let url = URL(string: endpoint) else { break }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = min(4, left)
            request.setValue("KovaMaps/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
            request.httpBody = body
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { continue }
            guard !Task.isCancelled else { return .failed }
            guard let decoded = try? JSONDecoder().decode(OverpassResponse.self, from: data) else { continue }
            // A 200 that says the query ran out of time or memory is no answer: not written
            // down for 30 days as "no lanes here".
            if let remark = decoded.remark, remark.localizedCaseInsensitiveContains("error")
                || remark.localizedCaseInsensitiveContains("timed out") || remark.localizedCaseInsensitiveContains("runtime") {
                continue
            }
            return .answered(Self.osmRow(in: decoded.elements, for: junction, allRoads: true))
        }
        return .failed
    }

    /// The longest the lane lookup may take across every Overpass server.
    nonisolated static let overpassBudget: TimeInterval = 8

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
        /// The last 40 m of the route into the junction, oldest first, ending at it.
        var approach: [CLLocationCoordinate2D] = []
        /// Metres along `path` to the junction, to find the junction among Mapbox's
        /// intersections by its place in the trace, not only by distance.
        var pivotAlong: Double = 0
        /// The way out 20 m on: what a node's own exit bearing is compared against (a ramp
        /// that curls within 60 m has already turned away from its first 20).
        var exitBearing: Double = 0
        /// The route 60 m past the junction: which arm of a fork it is on.
        var nearPoint: CLLocationCoordinate2D?
        /// The route 120 m past the junction, where a fork's arms have pulled further apart.
        var farPoint: CLLocationCoordinate2D?
        var turnAngle: Double?
        var announcedManeuver: String?

        // The matched line can differ from Apple's original step. Never use a
        // branch when the announcement and the local turn disagree.
        nonisolated var splitBend: Double? {
            guard let turnAngle else { return nil }
            if let name = announcedManeuver {
                guard name.hasPrefix("TURN_"),
                      (name.hasSuffix("_RIGHT") && turnAngle > 4)
                      || (name.hasSuffix("_LEFT") && turnAngle < -4) else { return nil }
            }
            return turnAngle
        }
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
        // Probes every 30 m along the window as well as the vertices, so a long straight segment
        // past the junction still gives Mapbox (and the arm check) points to match.
        do {
            // Clipped to 250 m before and 300 m after the junction (a 3 km straight past it is not
            // sent whole), and never more than Mapbox's limit.
            let low = max(0, pivotAlong - 250), high = min(along[along.count - 1], pivotAlong + 300)
            // Vertices thinned to 10 m apart (a curvy ramp drawn every metre or two would
            // otherwise fill the 90-point budget around the junction alone).
            var vertices: [Double] = []
            for value in along where value >= low && value <= high {
                if let last = vertices.last, value - last < 10 { continue }
                vertices.append(value)
            }
            // Probes 30 m apart, none within 5 m of a vertex (duplicate points only add noise).
            var marks = Set(stride(from: low, through: high, by: 30).filter { probe in !vertices.contains { abs($0 - probe) < 5 } })
            marks.insert(low); marks.insert(high)
            for value in vertices { marks.insert(value) }
            marks.insert(pivotAlong)
            if marks.count > 90 {
                // Keep the junction and the probes nearest it.
                marks = Set(marks.sorted { abs($0 - pivotAlong) < abs($1 - pivotAlong) }.prefix(90))
            }
            path = marks.sorted().map { metres in
                let target = min(max(metres, 0), along[along.count - 1])
                guard let j = (1..<along.count).first(where: { along[$0] >= target }) else { return route[end] }
                let a = route[start + j - 1], b = route[start + j]
                let span = along[j] - along[j - 1]
                let t = span > 0 ? (target - along[j - 1]) / span : 0
                return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                              longitude: a.longitude + (b.longitude - a.longitude) * t)
            }
        }
        let before = point(at: -40), after = point(at: 200), near = point(at: 60)
        guard distance(before, route[nearest]) > 5, distance(route[nearest], after) > 5, distance(route[nearest], near) > 5 else { return nil }
        let arm = point(at: 150)
        var pathAlong = 0.0
        for (a, b) in zip(path, path.dropFirst()) {
            if distance(a, route[nearest]) < 0.5 { break }
            pathAlong += distance(a, b)
        }
        return Trace(path: path, inBearing: bearing(before, route[nearest]), outBearing: bearing(route[nearest], after),
                     sideBearing: bearing(route[nearest], near),
                     armSignature: String(format: "%.4f,%.4f", arm.latitude, arm.longitude), armPoint: arm,
                     approach: [before, point(at: -20), route[nearest]], pivotAlong: pathAlong,
                     exitBearing: distance(route[nearest], point(at: 20)) > 2 ? bearing(route[nearest], point(at: 20)) : bearing(route[nearest], near),
                     nearPoint: near, farPoint: point(at: 120),
                     turnAngle: AppleRoutesService.turnAngle(approaching: Array(route[start...nearest]),
                                                              leaving: Array(route[nearest...end])))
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
            /// Bearings of every road at the node, pointing away from it.
            var bearings: [Double]? = nil
            /// Index into `bearings` of the road the route arrives on and leaves by.
            var incoming: Int? = nil
            var outgoing: Int? = nil
            /// Which of the roads at the node may be entered (a one-way's far side may not).
            var entry: [Bool]? = nil

            enum CodingKeys: String, CodingKey { case location, lanes, bearings, incoming = "in", outgoing = "out", entry }
        }
        struct LaneInfo: Decodable {
            let valid: Bool
            let active: Bool?
            let indications: [String]
            let validIndication: String?
            enum CodingKeys: String, CodingKey {
                case valid, active, indications
                case validIndication = "valid_indication"
            }
        }
        struct Tracepoint: Decodable {
            let location: [Double]
            /// Which matching the point fell in: a trace Mapbox split in two is two matchings,
            /// and a point in the other one says nothing about this junction's arm.
            var matchingsIndex: Int? = nil
            enum CodingKeys: String, CodingKey { case location, matchingsIndex = "matchings_index" }
        }
        let code: String
        let matchings: [Matching]?
        /// Where each trace point was matched, in trace order (nil for points dropped).
        var tracepoints: [Tracepoint?]? = nil
    }

    /// Why a Mapbox answer is not an answer.
    enum MapboxLaneError: Error, Equatable {
        /// The trace did not match, or the junction Mapbox reports is not the route's (no node
        /// at the junction, or its ways in and out are not the route's). Remembered for a week.
        case notMatched
        /// Something is there but not usable now (no lit lane, lanes on a node nearby but not on
        /// this one): retried later, never stored as "no lanes".
        case inconclusive
        /// The match past the junction moved away from the route's arm: Mapbox followed the
        /// other arm of a fork. Not asked again for a day (it would follow it again).
        case armMismatch
        /// The node found sits along the road from the maneuver and is no split (a signal on
        /// past a gentle maneuver): the same answer each time, so held for ten minutes.
        case displaced
    }

    /// The lanes Mapbox gives for the intersection at the junction, encoded for the cache as
    /// `mapbox:left|straight*|straight;right*` (a star marks a lane that serves the route).
    /// Farthest apart the entry node and the junction node of one divided junction can be,
    /// when Mapbox gives no bearings to judge by.
    nonisolated static let entryNodeMetres: Double = 15
    /// How far back along the same approach an entry node may lend its lanes, when the bearings
    /// show it is the same divided junction.
    nonisolated static let entryLookBackMetres: Double = 25

    nonisolated static func mapboxRaw(from data: Data, at coordinate: CLLocationCoordinate2D) throws -> String? {
        try mapboxRaw(from: data, at: coordinate, trace: nil)
    }

    /// At a displaced split, following the right road past an earlier fork can
    /// still pass the trace checks. Require the selected branch to actually turn
    /// toward the route's bend and fit it better than the other way out.
    nonisolated private static func matchesExitBranch(_ node: MapboxMatching.Intersection, trace: Trace) -> Bool {
        guard let bearings = node.bearings, let entry = node.entry, entry.count == bearings.count,
              let incoming = node.incoming, bearings.indices.contains(incoming),
              let outgoing = node.outgoing, bearings.indices.contains(outgoing), entry[outgoing] else { return false }
        let ahead = (bearings[incoming] + 180).truncatingRemainder(dividingBy: 360)
        let branches = bearings.indices.filter { $0 != incoming && entry[$0] && angleDifference(ahead, bearings[$0]) <= 45 }
        guard branches.count == 2, branches.contains(outgoing),
              let other = branches.first(where: { $0 != outgoing }) else { return false }
        guard let bend = trace.splitBend else { return false }
        let turn = Junction.signedBend(from: ahead, to: bearings[outgoing])
        let alternative = Junction.signedBend(from: ahead, to: bearings[other])
        // Same four-degree dead band as effectiveManeuver. A tie gives no evidence.
        return abs(bend) > 4 && abs(turn) > 4 && bend.sign == turn.sign
            && (bend > 0 ? turn > alternative : turn < alternative)
            && abs(turn - bend) < abs(alternative - bend)
    }

    /// With a trace, the node is the one at the junction's place in the trace (so a node on a
    /// road crossing nearby, or the other pass of the junction, is never taken), and its ways in
    /// and out must run as the route does.
    nonisolated static func mapboxRaw(from data: Data, at coordinate: CLLocationCoordinate2D, trace: Trace?) throws -> String? {
        let decoded = try JSONDecoder().decode(MapboxMatching.self, from: data)
        // NoMatch / NoSegment say the trace could not be matched, not that there are no lanes.
        guard decoded.code == "Ok" else {
            throw ["NoMatch", "NoSegment"].contains(decoded.code) ? MapboxLaneError.notMatched : URLError(.cannotParseResponse)
        }
        let target = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        struct Node {
            let distance: Double
            let location: CLLocation
            let intersection: MapboxMatching.Intersection
            let along: Double?
            let matching: Int
        }
        let path = trace?.path ?? []
        // Built once, not for every intersection node.
        let pathGeometry = path.count > 1 ? RouteGeometry(path) : nil
        func along(_ c: CLLocationCoordinate2D) -> Double? {
            guard let geometry = pathGeometry else { return nil }
            guard let candidate = geometry.bestCandidate(for: c), candidate.offset < 25 else { return nil }
            return candidate.along
        }
        // In trace order, so "before the junction" means something.
        var all: [Node] = []
        for (matchingIndex, matching) in (decoded.matchings ?? []).enumerated() {
            for leg in matching.legs {
                for step in leg.steps {
                    for intersection in step.intersections ?? [] where intersection.location.count == 2 {
                        let here = CLLocation(latitude: intersection.location[1], longitude: intersection.location[0])
                        all.append(Node(distance: here.distance(from: target), location: here, intersection: intersection,
                                        along: along(here.coordinate), matching: matchingIndex))
                    }
                }
            }
        }
        // The node at the junction itself, chosen before looking at lanes: picking the nearest
        // one *with* lanes let a junction 20 m on lend its arrows to this turn.
        let near = all.indices.filter { all[$0].distance <= 20 }
        let k: Int?
        if let pivot = trace?.pivotAlong, near.contains(where: { all[$0].along != nil }) {
            k = near.filter { all[$0].along != nil }.min { abs(all[$0].along! - pivot) < abs(all[$1].along! - pivot) }
        } else if near.isEmpty, let trace, angleDifference(trace.inBearing, trace.exitBearing) <= 45 {
            // Belt Parkway exit 7: Apple's pivot is 23 m beyond Mapbox's split. Only
            // extend the search along this road, with a single unambiguous candidate.
            let candidates = all.indices.filter { all[$0].distance <= 30 }
            guard candidates.count == 1, let index = candidates.first,
                  let position = pathGeometry?.bestCandidate(for: all[index].location.coordinate),
                  position.offset <= 6, abs(position.along - trace.pivotAlong) <= 30,
                  matchesExitBranch(all[index].intersection, trace: trace) else {
                throw MapboxLaneError.notMatched
            }
            k = index
        } else {
            k = near.min { all[$0].distance < all[$1].distance }
        }
        guard let k else { throw MapboxLaneError.notMatched }
        // A gentle maneuver on a straight road: the bearings cannot tell this junction from a
        // signal 15 m on along the same road. A node displaced more than 12 m along the route
        // from the maneuver point (the junction itself missing from Mapbox's list) is not
        // taken, unless it is itself a split: a second way out within 45 degrees of straight on
        // (a fork or exit node, whose gore two maps often place 12-30 m apart). A signal's other
        // ways are at right angles. Remembered for ten minutes, not asked again on each fix.
        if let trace, let along = all[k].along, angleDifference(trace.inBearing, trace.exitBearing) <= 45,
           all[k].distance > 20 || abs(along - trace.pivotAlong) > 12 {
            let node = all[k].intersection
            var isSplit = false
            if let bearings = node.bearings, let incoming = node.incoming, bearings.indices.contains(incoming) {
                let ahead = (bearings[incoming] + 180).truncatingRemainder(dividingBy: 360)
                // Only ways the car may take (a one-way feeder coming in is no way out).
                isSplit = bearings.indices.filter { i in
                    let enterable = node.entry.map { $0.indices.contains(i) && $0[i] } ?? false
                    return i != incoming && angleDifference(bearings[i], ahead) <= 45 && enterable
                }.count >= 2
            }
            if !isSplit { throw MapboxLaneError.displaced }
        }
        // Past the junction, every trace point must have been matched onto the route's own arm:
        // at a shallow fork both arms fit the bearing check, and a point snapped more than 12 m
        // from where it was sent means Mapbox followed the other one (whose lanes these are).
        if let trace {
            // Sent with the route's own trace, the arm is verified or nothing is shown: an answer
            // without tracepoints cannot be checked.
            guard let points = decoded.tracepoints, points.count == trace.path.count else { throw MapboxLaneError.inconclusive }
            let junctionMatching = all[k].matching
            let geometry = RouteGeometry(trace.path)
            // How far, and to which side, each point was moved when matched. The route's own line
            // can sit 8-15 m from Mapbox's road all along a wide road, so the test is relative and
            // signed: past the junction, points moved more than 10 m further (or to the other
            // side) than before it mean Mapbox followed the other arm of a fork. Retried, not
            // written off for a week.
            var before: [Double] = [], after: [Double] = [], early: [(index: Int, value: Double)] = []
            // A shallow fork's arms may still be within the match radius of each other at 170 m
            // (a 3-degree split is 9 m apart there): its later points are judged too, on a
            // longer run.
            var late: [(index: Int, value: Double)] = []
            let gentle = angleDifference(trace.inBearing, trace.sideBearing) <= 45
            // The late run ends where the route itself turns away (onto the next road, drawn
            // as one line by one map and two carriageways by the other).
            var lateEnded = false
            var earlyAlong: [Int: Double] = [:]
            var sentAfter = 0
            // Probes sent where the arms part (the window the arm is judged over), whatever came
            // back for them.
            let earlyFrom = angleDifference(trace.inBearing, trace.sideBearing) > 45 ? 35.0 : 20.0
            var sentEarly = 0
            for (index, sent) in trace.path.enumerated() {
                guard let candidate = geometry.bestCandidate(for: sent) else { continue }
                if candidate.along > trace.pivotAlong + 20 { sentAfter += 1 }
                if candidate.along > trace.pivotAlong + earlyFrom, candidate.along <= trace.pivotAlong + 170 { sentEarly += 1 }
                // A point in another matching (Mapbox split the trace) is as good as dropped; with
                // more than one matching, so is a point that does not say which it is in.
                let split = (decoded.matchings?.count ?? 0) > 1
                guard let matched = points[index], matched.location.count == 2,
                      (matched.matchingsIndex ?? (split ? -1 : junctionMatching)) == junctionMatching else { continue }
                let snapped = CLLocationCoordinate2D(latitude: matched.location[1], longitude: matched.location[0])
                let moved = CLLocation(latitude: snapped.latitude, longitude: snapped.longitude)
                    .distance(from: CLLocation(latitude: sent.latitude, longitude: sent.longitude))
                // Positive to the right of the route's direction there.
                let side = angleDifference(RouteGeometry.bearing(sent, snapped), (candidate.course + 90).truncatingRemainder(dividingBy: 360)) < 90 ? 1.0 : -1.0
                let signed = moved < 0.5 ? 0 : moved * side
                if candidate.along < trace.pivotAlong - 10 {
                    before.append(signed)
                } else if candidate.along > trace.pivotAlong + 20 {
                    after.append(signed)
                    // A sharp turn's corner is cut by the route's line at a wide junction: judged
                    // from 35 m on there.
                    let from = earlyFrom
                    if candidate.along > trace.pivotAlong + from, candidate.along <= trace.pivotAlong + 170 {
                        early.append((index, signed))
                        earlyAlong[index] = candidate.along
                    } else if gentle, candidate.along > trace.pivotAlong + 170, !lateEnded {
                        if angleDifference(candidate.course, trace.exitBearing) > 30 {
                            lateEnded = true
                        } else {
                            late.append((index, signed))
                            earlyAlong[index] = candidate.along
                        }
                    }
                }
            }
            // Points dropped where the arms part prove nothing either way; a junction just before
            // the route ends (fewer than two points sent past it) is judged on the node alone.
            if sentAfter >= 2, after.count < 2 { throw MapboxLaneError.inconclusive }
            // And where the arms part: points matched only further on (after the arms rejoin, or
            // past a gap) say nothing about which arm Mapbox took.
            if sentEarly >= 2, early.count < 2 { throw MapboxLaneError.inconclusive }
            // Judged over the first 150 m past the junction, where the arms part, and only on two
            // points in a row: one noisy match on a curve is not the other arm.
            let baseline = before.isEmpty ? 0 : before.sorted()[before.count / 2]
            // Two adjacent probes (by their place in the trace, so a dropped one between two
            // outliers does not join them) both off the arm.
            // A run of probes off the arm, adjacent in the trace (a dropped probe breaks the run),
            // spanning at least 20 m of road: not one noisy point, nor two a few metres apart.
            // Past a shallow fork the run may go on beyond 170 m: one run across the cutoff. A
            // run that starts within the first 170 m needs 20 m; one wholly further on, 40 m.
            let offIndices = Set(early.filter { abs($0.value - baseline) > 10 }.map(\.index))
            let lateOff = Set(late.filter { abs($0.value - baseline) > 10 }.map(\.index))
            let anyOff = offIndices.union(lateOff)
            for start in anyOff.sorted() where !anyOff.contains(start - 1) {
                var end = start
                while anyOff.contains(end + 1) { end += 1 }
                let needed = offIndices.contains(start) ? 20.0 : 40.0
                if let a = earlyAlong[start], let b = earlyAlong[end], b - a >= needed { throw MapboxLaneError.armMismatch }
            }
        }
        let node = all[k].intersection
        // The ways in and out must be the route's: a node on the other carriageway, or the
        // other arm of a fork, has its own lanes.
        if let trace {
            // With the route to check against, the node must show its way in and its way out,
            // and both must be the route's; a node that cannot be verified is not used.
            guard let bearings = node.bearings, let incoming = node.incoming, let outgoing = node.outgoing,
                  bearings.indices.contains(incoming), bearings.indices.contains(outgoing) else {
                throw MapboxLaneError.notMatched
            }
            let arriving = (bearings[incoming] + 180).truncatingRemainder(dividingBy: 360)
            guard angleDifference(arriving, trace.inBearing) <= 40, angleDifference(bearings[outgoing], trace.exitBearing) <= 45 else {
                throw MapboxLaneError.notMatched
            }
        }
        let slight = trace?.announcedManeuver?.hasPrefix("TURN_SLIGHT_") == true
        if slight, trace?.splitBend == nil { throw MapboxLaneError.notMatched }
        var chosen = k
        if node.lanes == nil, all[k].distance <= 20 {
            // Only from the junction's own matching: a node at the end of the matching before a
            // split is a different stretch of the drive, whatever its bearings say.
            let same = all.indices.filter { all[$0].matching == all[k].matching }
            if let at = same.firstIndex(of: k),
               let lender = entryNode(before: at, in: same.map { (all[$0].location, all[$0].intersection) }, verified: trace != nil) {
                chosen = same[lender]
            }
        }
        guard let lanes = all[chosen].intersection.lanes, lanes.count >= 2 else {
            // Lanes on a node nearby but not on this one: the data is there and was not
            // matched to this junction, which is not proof of no lanes. Retried, not stored.
            if all.contains(where: { ($0.intersection.lanes?.count ?? 0) >= 2 && $0.distance <= 60 }) {
                throw MapboxLaneError.inconclusive
            }
            return nil
        }
        // Mapbox's preferred lanes (`active`) when it names them, else every lane that works.
        let preferred = lanes.contains { $0.active == true }
        let lit = lanes.map { preferred ? ($0.active == true) : $0.valid }
        // No lane lit is no answer: it goes to the fallback instead of being cached as blank.
        guard lit.contains(true) else { throw MapboxLaneError.inconclusive }
        if all[k].distance > 20, let trace {
            guard let bend = trace.splitBend else { throw MapboxLaneError.notMatched }
            let right = bend > 0
            let allowed: Set<String> = right ? ["slight right", "right"] : ["slight left", "left"]
            guard !lit.allSatisfy({ $0 }), lanes.indices.filter({ lit[$0] }).allSatisfy({ index in
                let lane = lanes[index]
                // A shared arrow may be active for straight travel only.
                if let movement = lane.validIndication { return allowed.contains(movement) }
                return !allowed.isDisjoint(with: lane.indications)
            }) else { throw MapboxLaneError.inconclusive }
        }
        return try mapboxPrefix + zip(lanes, lit).map { lane, on in
            guard on else { return lane.indications.joined(separator: ";") }
            // Cache the selected movement if the painted arrows contradict it.
            // Otherwise preserve shared arrows, including straight city lanes.
            if let movement = lane.validIndication {
                guard let direction = Indication(mapbox: movement) else { throw MapboxLaneError.inconclusive }
                if slight, let bend = trace?.splitBend, direction.opposes(right: bend > 0) {
                    throw MapboxLaneError.inconclusive
                }
                if !lane.indications.contains(movement) {
                    // With conflicting fields, only a confirmed turn can resolve the side.
                    guard let bend = trace?.splitBend, abs(bend) > 4,
                          direction != .through, direction != .none,
                          !direction.opposes(right: bend > 0) else { throw MapboxLaneError.inconclusive }
                    return movement + "*"
                }
            }
            return lane.indications.joined(separator: ";") + "*"
        }.joined(separator: "|")
    }

    /// A divided junction has several nodes, and Mapbox puts the lanes on the entry node, a
    /// little before the turn node. Borrowed only from the same junction: a node no more than
    /// 40 m back, reached on the same approach (its way out is the turn node's way in), whose
    /// cross road runs parallel to the turn node's (the two carriageways of one divided road).
    /// Among several, the one with most lanes. Without bearings to judge by, only the node just
    /// before, within 15 m.
    nonisolated static func entryNode(before k: Int, in nodes: [(location: CLLocation, intersection: MapboxMatching.Intersection)],
                                      verified: Bool = false) -> Int? {
        let turn = nodes[k]
        guard let bearings = turn.intersection.bearings, let incoming = turn.intersection.incoming,
              bearings.indices.contains(incoming) else {
            // Checked against the route, a node without bearings lends nothing.
            guard !verified, k > 0, nodes[k - 1].intersection.lanes != nil,
                  nodes[k - 1].location.distance(from: turn.location) <= entryNodeMetres else { return nil }
            return k - 1
        }
        let arriving = (bearings[incoming] + 180).truncatingRemainder(dividingBy: 360)
        let turnCross = bearings.indices.filter { $0 != incoming && $0 != turn.intersection.outgoing }.map { bearings[$0] }
        // A node of the same divided crossing crosses one carriageway of the road the turn
        // node crosses the other of: a one-way, enterable in one direction only, running the
        // opposite way to the turn node's. Two ordinary streets 25 m apart are two-way (both
        // directions enterable) and are separate junctions. Without entry flags, no telling:
        // nothing is borrowed.
        func enterableCross(_ node: MapboxMatching.Intersection) -> [Double]? {
            guard let nodeBearings = node.bearings, let entry = node.entry, entry.count == nodeBearings.count else { return nil }
            return nodeBearings.indices.filter { $0 != node.incoming && $0 != node.outgoing && entry[$0] }.map { nodeBearings[$0] }
        }
        // The turn node's carriageway, in the direction it may be entered (other than the way
        // in): the way the route leaves along it.
        let turnEnterable: [Double]? = {
            guard let entry = turn.intersection.entry, entry.count == bearings.count,
                  let outgoing = turn.intersection.outgoing, bearings.indices.contains(outgoing) else { return nil }
            // The turn node's cross road must be one-way too: the way out is its only enterable
            // direction (besides the way in), and the opposite direction is there but closed. A
            // two-way street after a one-way one is two separate junctions.
            // Straight on (across the far carriageway, a normal four-leg divided crossing) is the
            // continuation of the way in, not a cross-road leg.
            let arriving = (bearings[incoming] + 180).truncatingRemainder(dividingBy: 360)
            let crossLegs = bearings.indices.filter { $0 != incoming && angleDifference(bearings[$0], arriving) > 30 }
            let enterable = crossLegs.filter { entry[$0] }
            let closedOpposite = crossLegs.contains { !entry[$0] && angleDifference(bearings[$0], bearings[outgoing] + 180) <= 30 }
            guard enterable == [outgoing], closedOpposite else { return nil }
            return [bearings[outgoing]]
        }()
        func crossesTheSameRoad(_ node: MapboxMatching.Intersection) -> Bool {
            guard let nodeBearings = node.bearings else { return false }
            let cross = nodeBearings.indices.filter { $0 != node.outgoing && $0 != node.incoming }.map { nodeBearings[$0] }
            let parallel = cross.contains { a in turnCross.contains { b in min(angleDifference(a, b), angleDifference(a, b + 180)) <= 15 } }
            guard parallel, let mine = enterableCross(node), mine.count == 1, let theirs = turnEnterable, !theirs.isEmpty else { return false }
            // One way only here, and the turn node's carriageway runs the opposite way.
            return theirs.contains { angleDifference($0, mine[0] + 180) <= 30 }
        }
        var best: (index: Int, lanes: Int)?
        var j = k - 1
        while j >= 0, nodes[j].location.distance(from: turn.location) <= entryLookBackMetres {
            defer { j -= 1 }
            // Every node between this one and the turn must belong to the same crossing (the
            // median's node, say): a separate street in between makes this a separate junction.
            if j < k - 1, !(j + 1..<k).allSatisfy({ crossesTheSameRoad(nodes[$0].intersection) }) { break }
            let entry = nodes[j].intersection
            guard let lanes = entry.lanes, lanes.count >= 2, let entryBearings = entry.bearings,
                  let out = entry.outgoing, entryBearings.indices.contains(out),
                  angleDifference(entryBearings[out], arriving) <= 30 else { continue }
            guard crossesTheSameRoad(entry) else { continue }
            // A borrowed row must point only the turn's way where it is lit: a shared lane lit
            // for going straight through is the earlier street's own row.
            let preferred = lanes.contains { $0.active == true }
            let lit = lanes.filter { preferred ? $0.active == true : $0.valid }
            guard let turnBearing = turn.intersection.outgoing.flatMap({ bearings.indices.contains($0) ? bearings[$0] : nil }) else { continue }
            let turnSide = (turnBearing - arriving + 360).truncatingRemainder(dividingBy: 360) < 180 ? "right" : "left"
            // Every lit lane only the turn's way: a shared left-or-straight lane lit there is as
            // likely the earlier street's own row for going straight through it, and a wrong
            // strip is worse than none.
            guard lit.allSatisfy({ $0.indications.allSatisfy { $0.contains(turnSide) || $0 == "uturn" } }) else { continue }
            if best == nil || lanes.count > best!.lanes { best = (j, lanes.count) }
        }
        return best?.index
    }

    /// A Mapbox row worth drawing and storing: every lane names an arrow Kova knows (Mapbox's
    /// own "none" is a real answer, an unmarked lane), and at least one is lit. An empty or unknown indication would draw a
    /// meaningless lit lane and block OpenStreetMap for a month.
    nonisolated static func isRenderable(_ raw: String) -> Bool {
        guard raw.hasPrefix(mapboxPrefix) else { return true }
        let fields = raw.dropFirst(mapboxPrefix.count).components(separatedBy: "|")
        var litDirection = false
        for field in fields {
            let lit = field.hasSuffix("*")
            let names = (lit ? String(field.dropLast()) : field).components(separatedBy: ";").filter { !$0.isEmpty }
            let known = names.compactMap(Indication.init(mapbox:))
            guard !known.isEmpty, known.count == names.count else { return false }
            if lit { litDirection = true }
        }
        return litDirection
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

    enum MapboxResult {
        case lanes(String)
        case noLanes
        case notMatched
        case armMismatch
        /// See `MapboxLaneError.displaced`: not usable, but remembered (unlike `failed`).
        case displaced
        case failed
    }

    private static func fetchMapbox(at coordinate: CLLocationCoordinate2D, trace: Trace, session: URLSession) async -> MapboxResult {
        guard let url = mapboxURL(for: trace.path, token: mapboxToken) else { return .failed }
        var request = URLRequest(url: url)
        // Short: the junction is coming up, and a retry after eight seconds beats a long wait.
        request.timeoutInterval = 4
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return .failed }
            return try mapboxRaw(from: data, at: coordinate, trace: trace).map { .lanes($0) } ?? .noLanes
        } catch MapboxLaneError.notMatched {
            return .notMatched
        } catch MapboxLaneError.armMismatch {
            return .armMismatch
        } catch MapboxLaneError.displaced {
            return .displaced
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
        travelling bearing: CLLocationDirection?,
        approach: [CLLocationCoordinate2D] = []
    ) -> String? {
        let junction = MKMapPoint(coordinate)
        var candidates: [(score: Double, value: String)] = []
        let decoded: [(tags: [String: String], points: [MKMapPoint])] = elements.compactMap { element in
            guard let tags = element.tags, let geometry = element.geometry, geometry.count > 1 else { return nil }
            return (tags, geometry.map { MKMapPoint(CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)) })
        }
        func laneTags(_ tags: [String: String]) -> [String: String] {
            tags.filter { $0.key.hasPrefix("turn:lanes") || $0.key == "oneway" }
        }

        for (index, (tags, points)) in decoded.enumerated() {

            // Direction the way runs where it meets the junction.
            guard let nearest = points.indices.min(by: {
                junction.distance(to: points[$0]) < junction.distance(to: points[$1])
            }) else { continue }
            // The approach meets the junction (a node within 8 m): a road that only passes within
            // the query radius (a frontage road alongside) has its own lanes, and a way ending
            // short of it (a side street 20 m before the turn) has its own junction's paint. A
            // divided road's near carriageway, 15-30 m back, is left to Mapbox, which can see the
            // crossing.
            // A motorway's diverge node sits at the painted gore, which the route's own corner can
            // miss by a lane or two at that scale; there is no cross street there to mistake.
            let tolerance = ["motorway", "motorway_link"].contains(tags["highway"] ?? "") ? 20.0 : 8.0
            let gap = junction.distance(to: points[nearest])
            guard gap <= tolerance else { continue }
            let ahead = min(nearest + 1, points.count - 1)
            let behind = max(nearest - 1, 0)
            guard ahead != behind else { continue }
            let wayBearing = AppleRoutesService.bearing(
                from: points[behind].coordinate, to: points[ahead].coordinate
            )

            let oneway = tags["oneway"] ?? ""
            let forwardOnly = ["yes", "true", "1"].contains(oneway)
            // Drawn against the direction of traffic.
            let backwardOnly = ["-1", "reverse"].contains(oneway)
            let alignment = bearing.map { Self.angleDifference($0, wayBearing) }
            // Without a heading there's nothing to align against, so a one-way's own direction is
            // the only assumption available and a two-way is ambiguous — skipped rather than
            // guessed at, since a backwards lane strip is a wrong instruction, not a missing one.
            let runsForward: Bool
            if let alignment {
                guard alignment < 60 || alignment > 120 else { continue }  // cross street
                runsForward = alignment < 60
            } else if forwardOnly || backwardOnly {
                runsForward = forwardOnly
            } else {
                continue
            }
            if forwardOnly, !runsForward { continue }
            if backwardOnly, runsForward { continue }

            let value: String?
            if forwardOnly || backwardOnly {
                // One direction of traffic: plain `turn:lanes` is that direction's.
                value = tags["turn:lanes"] ?? tags[runsForward ? "turn:lanes:forward" : "turn:lanes:backward"]
            } else if runsForward {
                value = tags["turn:lanes:forward"]
                    ?? (tags["turn:lanes:backward"] == nil ? tags["turn:lanes"] : nil)
            } else {
                // A two-way road driven against its drawing: only lanes tagged for this way.
                value = tags["turn:lanes:backward"]
            }
            guard let value, !value.isEmpty else { continue }

            // The way in the direction of travel.
            var directed = runsForward ? points : Array(points.reversed())
            // How far the junction is from where this way finishes in the direction of travel.
            // The approach ends at the junction; the road out of it starts there and runs away.
            let score = junction.distance(to: directed[directed.count - 1])
            // OSM's turn:lanes apply where the way ends (in the direction of travel): it must end
            // at this junction. One that passes through it and ends 20 m on, at the next
            // junction, carries that junction's paint; one that ends well away from it is the
            // road out (or another road).
            guard score <= tolerance else { continue }
            // The wider motorway reach is for a way ending short of the corner only: one ending
            // past it is the stretch beyond the diverge, with the next junction's paint.
            if tolerance > 8, directed.count > 1 {
                let end = directed[directed.count - 1], before = directed[directed.count - 2]
                let span = max(before.distance(to: end), 1e-6)
                let pointsPerMetre = 1 / MKMetersPerMapPointAtLatitude(coordinate.latitude)
                let past = ((end.x - junction.x) * (end.x - before.x) + (end.y - junction.y) * (end.y - before.y))
                    / (span * pointsPerMetre * pointsPerMetre)
                if past > 8 { continue }
            }
            // One stretch of paint split across ways (at a bridge, a lane count change on the
            // far side, a speed limit): the ways ending where this one starts with the very same
            // lane tags are its earlier part, joined on so its length and its last 40 m are the
            // road's, not a 15 m stub's. A median link's way in is another road, tagged
            // otherwise, so it is never joined.
            var length = zip(directed, directed.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
            let own = laneTags(tags)
            // An earlier part is drawn the same way as this one, or its tags (`:forward`, a
            // one-way's direction) would mean the other direction of traffic: so it ends where
            // this one starts when this one is drawn with the traffic, and starts there when
            // drawn against it. A way that only leaves the same node is another road.
            let joinsAtEnd = runsForward
            var used: Set<Int> = [index]
            // At most three earlier parts.
            while length < 60, used.count < 4, let head = directed.first,
                  let next = decoded.indices.first(where: { other in
                      guard !used.contains(other), laneTags(decoded[other].tags) == own else { return false }
                      let way = decoded[other].points
                      let atEnd = way[way.count - 1].distance(to: head) <= 2, atStart = way[0].distance(to: head) <= 2
                      return joinsAtEnd ? atEnd : atStart
                  }) {
                used.insert(next)
                let way = decoded[next].points
                // Oriented to end where the joined stretch starts.
                let ordered = joinsAtEnd ? way : Array(way.reversed())
                length += zip(ordered, ordered.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
                directed = Array(ordered.dropLast()) + directed
            }
            // A short link across a divided road's median (a few metres between the two
            // carriageways) carries its own arrows for the second half of the turn: not the
            // approach.
            guard length >= 30 else { continue }
            // The last 40 m of it must be the route's last 40 m into the junction: the same
            // way, the same direction, within a lane or two.
            if approach.count >= 2, !Self.matchesApproach(directed, junction: junction, approach: approach) { continue }
            candidates.append((score, value))
        }
        candidates.sort { $0.score < $1.score }
        guard let best = candidates.first else { return nil }
        // Two ways ending at the junction about as close, painted differently: no telling
        // which the car is on, so no strip.
        if candidates.count > 1, candidates[1].score - best.score < 3, candidates[1].value != best.value { return nil }
        return best.value
    }

    /// OSM's row for one junction, ready for `parse`. A named turn takes the approach's paint as
    /// it is. A step Apple named nothing (a motorway exit or a fork, where MapKit's route bends
    /// under 15 degrees) has only a side worked out from the route's bend, which alone could
    /// light an exit lane on a main road curving past it; so its paint is used only when the
    /// roads themselves show a fork there and which arm of it the route is on, and the row
    /// carries that side with it (`forkPrefix`), through the disk cache and back.
    /// `allRoads`: whether `elements` holds every road at the junction (Overpass's answer), not
    /// only lane-tagged ways (a lane tile): only then can it show a fork.
    static func osmRow(in elements: [OverpassResponse.Element], for junction: Junction, allRoads: Bool) -> String? {
        guard let raw = approachLanes(in: elements, at: junction.coordinate,
                                      travelling: junction.trace.inBearing, approach: junction.trace.approach) else { return nil }
        if osmCanPaint(junction.maneuver) { return raw }
        guard allRoads, let side = forkSide(in: elements, at: junction.coordinate, trace: junction.trace) else { return nil }
        return forkPrefix + (side == .right ? "R:" : "L:") + raw
    }

    nonisolated static let forkPrefix = "osmfork:"

    enum ForkSide { case left, right }

    /// Which arm of a fork the route takes, from the roads leaving the junction: where each one
    /// is 60 m and 120 m from it, against where the route is. Nil unless, at 60 m, there are
    /// two or more arms, the route is on one of them (within 12 m, and at least 4 m nearer it
    /// than to any other, so Apple's line running a few metres off cannot pick the wrong arm),
    /// and that arm is clear of every other to one side by 3 m or more; and, where the arms
    /// and the route reach 120 m too, the same holds there with the same answer. A three-way
    /// split with the route in the middle has no side.
    /// Only for a complete set of the roads there (Overpass's), never a lane tile's lane-tagged
    /// ways alone: a missing arm would make a middle arm look like an edge one.
    nonisolated static func forkSide(in elements: [OverpassResponse.Element], at coordinate: CLLocationCoordinate2D,
                                     trace: Trace) -> ForkSide? {
        guard let near = trace.nearPoint else { return nil }
        let junction = MKMapPoint(coordinate)
        let pointsPerMetre = 1 / MKMetersPerMapPointAtLatitude(coordinate.latitude)
        let heading = trace.inBearing * .pi / 180
        // Map points grow east in x and south in y.
        let ahead = (x: sin(heading), y: -cos(heading))
        func forward(_ p: MKMapPoint) -> Double { ((p.x - junction.x) * ahead.x + (p.y - junction.y) * ahead.y) / pointsPerMetre }
        /// Metres right of the line in.
        func lateral(_ p: MKMapPoint) -> Double { ((p.x - junction.x) * -ahead.y + (p.y - junction.y) * ahead.x) / pointsPerMetre }
        /// Where a branch first gets `radius` metres from the junction (straight line, the
        /// same measure as the route's own point), so a way whose node sits a few metres off
        /// the junction is not measured short.
        func point(atRadius radius: Double, along line: ArraySlice<MKMapPoint>) -> MKMapPoint? {
            for (a, b) in zip(line, line.dropFirst()) {
                let da = junction.distance(to: a), db = junction.distance(to: b)
                guard da < radius, db >= radius else { continue }
                let t = (radius - da) / max(db - da, 1e-6)
                return MKMapPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            return nil
        }
        // Every road a car drives, with the ways it may carry on into.
        let roads: [(points: [MKMapPoint], forward: Bool, backward: Bool, highway: String)] = elements.compactMap { element in
            guard let tags = element.tags, let highway = tags["highway"], let geometry = element.geometry, geometry.count > 1,
                  !nonVehicleHighways.contains(highway) else { return nil }
            let oneway = tags["oneway"] ?? ""
            let reverse = ["-1", "reverse"].contains(oneway)
            let onlyForward = ["yes", "true", "1"].contains(oneway) || ((highway == "motorway" || highway == "motorway_link") && !reverse)
            return (geometry.map { MKMapPoint(CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)) }, !reverse, !onlyForward, highway)
        }
        /// A branch carried on through the ways it runs into (up to three), until it is 120 m
        /// from the junction: OSM often splits a motorway just past a gore. Nil when it ends
        /// short of 60 m with nothing to carry on into: an arm that cannot be placed, so no side.
        func extended(_ start: ArraySlice<MKMapPoint>, from road: Int) -> [MKMapPoint]? {
            var line = Array(start), used: Set<Int> = [road]
            while let end = line.last, junction.distance(to: end) < 120, used.count < 4 {
                // Each way that carries on from here, oriented away from it; the straightest one,
                // so a second split before 120 m is followed the same way every time.
                let onward: [(index: Int, points: [MKMapPoint])] = roads.indices.compactMap { i in
                    guard !used.contains(i) else { return nil }
                    let way = roads[i].points
                    if roads[i].forward, way[0].distance(to: end) <= 2 { return (i, way) }
                    if roads[i].backward, way[way.count - 1].distance(to: end) <= 2 { return (i, way.reversed()) }
                    return nil
                }
                let heading = line.count > 1 ? RouteGeometry.bearing(line[line.count - 2].coordinate, end.coordinate) : nil
                func turn(_ way: [MKMapPoint]) -> Double {
                    guard let heading, way.count > 1 else { return 0 }
                    return angleDifference(heading, RouteGeometry.bearing(way[0].coordinate, way[1].coordinate))
                }
                guard let next = onward.min(by: { turn($0.points) < turn($1.points) }) else { break }
                used.insert(next.index)
                line += next.points.dropFirst()
            }
            return point(atRadius: 60, along: line[...]) == nil ? nil : line
        }
        var arms: [(near: MKMapPoint, far: MKMapPoint?)] = []
        for (index, road) in roads.enumerated() {
            let points = road.points, highway = road.highway
            let impliedOneway = highway == "motorway" || highway == "motorway_link"
            guard let n = points.indices.min(by: { junction.distance(to: points[$0]) < junction.distance(to: points[$1]) }),
                  junction.distance(to: points[n]) <= (impliedOneway ? 20 : 10) else { continue }
            var branches: [ArraySlice<MKMapPoint>] = []
            if road.forward { branches.append(points[n...]) }
            if road.backward { branches.append(ArraySlice(points[...n].reversed())) }
            for branch in branches {
                // A way that ends at the junction has no branch on that side (its continuations
                // are roads of their own here); one going back the way the car came is no arm.
                guard let last = branch.last, branch.count > 1, junction.distance(to: last) > 5 else { continue }
                guard let line = extended(branch, from: index) else {
                    // Heading ahead but ending under 60 m with nowhere to go: not placeable.
                    if forward(last) > 0 { return nil }
                    continue
                }
                guard let arm = point(atRadius: 60, along: line[...]), forward(arm) > 25 else { continue }
                // The same road drawn twice (or two ways sharing their first 60 m) is one arm.
                if !arms.contains(where: { $0.near.distance(to: arm) < 3 }) {
                    arms.append((arm, point(atRadius: 120, along: line[...])))
                }
            }
        }
        /// The route's arm (its index) and its side, among the arms' points at one radius.
        func side(route: MKMapPoint, among points: [MKMapPoint?]) -> (arm: Int, side: ForkSide)? {
            let placed = points.indices.filter { points[$0] != nil }
            guard placed.count >= 2 else { return nil }
            let sorted = placed.sorted { points[$0]!.distance(to: route) < points[$1]!.distance(to: route) }
            let mine = points[sorted[0]]!
            guard mine.distance(to: route) <= 12, points[sorted[1]]!.distance(to: route) - mine.distance(to: route) >= 4 else { return nil }
            let others = sorted.dropFirst().map { points[$0]! }
            let offset = lateral(mine)
            if others.allSatisfy({ lateral($0) <= offset - 3 }) { return (sorted[0], .right) }
            if others.allSatisfy({ lateral($0) >= offset + 3 }) { return (sorted[0], .left) }
            return nil
        }
        guard let first = side(route: MKMapPoint(near), among: arms.map(\.near)) else { return nil }
        // Checked again at 120 m wherever the arms reach it: the route on the same arm (which
        // must reach it too), on the same side.
        if let far = trace.farPoint, arms.contains(where: { $0.far != nil }) {
            guard arms[first.arm].far != nil, let again = side(route: MKMapPoint(far), among: arms.map(\.far)),
                  again.arm == first.arm, again.side == first.side else { return nil }
        }
        return first.side
    }

    nonisolated private static let nonVehicleHighways: Set<String> = [
        "footway", "cycleway", "path", "steps", "pedestrian", "bridleway", "corridor", "elevator", "platform", "construction", "proposed"
    ]

    /// Whether the last ~40 m of a way (in the direction of travel, up to where it meets the
    /// junction) runs along the route's own approach: within 15 m of it on average, and the
    /// same way to within 30 degrees.
    nonisolated static func matchesApproach(_ directed: [MKMapPoint], junction: MKMapPoint, approach: [CLLocationCoordinate2D]) -> Bool {
        guard directed.count > 1, let first = approach.first, let last = approach.last else { return false }
        let end = directed.indices.min { junction.distance(to: directed[$0]) < junction.distance(to: directed[$1]) } ?? directed.count - 1
        guard end > 0 else { return false }
        var tail = [directed[end]]
        var travelled = 0.0
        var i = end
        while i > 0, travelled < 40 {
            travelled += directed[i].distance(to: directed[i - 1])
            tail.insert(directed[i - 1], at: 0)
            i -= 1
        }
        let wayBearing = RouteGeometry.bearing(tail[0].coordinate, tail[tail.count - 1].coordinate)
        guard angleDifference(wayBearing, RouteGeometry.bearing(first, last)) <= 30 else { return false }
        let line = RouteGeometry(tail.map(\.coordinate))
        let offsets = approach.compactMap { line.bestCandidate(for: $0)?.offset }
        guard !offsets.isEmpty else { return false }
        return offsets.reduce(0, +) / Double(offsets.count) <= 15
    }

    /// Smallest angle between two bearings, 0–180.
    nonisolated private static func angleDifference(_ a: CLLocationDirection, _ b: CLLocationDirection) -> Double {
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

    /// `bend`: how far the route turns at the junction (negative left), from the route itself,
    /// for OSM slight turns with no slight-turn lane painted.
    static func parse(_ raw: String, for maneuver: String?, bend: Double? = nil) -> [Lane] {
        if raw.hasPrefix(forkPrefix) { return parseFork(raw) }
        // OSM with a name worked out from the geometry (Apple named no maneuver): OSM's lit
        // lanes would come from that guess alone, with nothing to check it against (a main
        // road curving right past an exit-only lane would light the exit). No strip: these
        // steps get lanes from Mapbox, whose lit lanes come from matching the actual arm.
        if !raw.hasPrefix(mapboxPrefix), let derived = maneuver, ["KEEP", "SLIGHT_LEFT", "SLIGHT_RIGHT"].contains(derived) {
            return []
        }
        if raw.hasPrefix(mapboxPrefix) {
            let lanes = parseMapbox(raw)
            guard let wanted = maneuver, wanted.hasPrefix("TURN_") else { return lanes }
            // A slight turn may follow a through lane, but never an opposing arrow.
            if wanted.hasPrefix("TURN_SLIGHT_") {
                let right = wanted.hasSuffix("_RIGHT")
                guard !lanes.contains(where: { lane in
                    lane.isRecommended && lane.indications.allSatisfy { $0.opposes(right: right) }
                }) else { return [] }
                return lanes
            }
            let leftish: Set<Indication> = [.left, .slightLeft, .sharpLeft, .mergeLeft]
            let rightish: Set<Indication> = [.right, .slightRight, .sharpRight, .mergeRight]
            let gentle = wanted.contains("FORK") || wanted.contains("RAMP")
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
            // An unmarked lane ("none") lit for a named turn counts when it sits on the turn's
            // side of every lane painted another way: the left of the road for a left turn.
            let isLeft = wanted.contains("LEFT")
            func unmarkedOnTheTurnSide(_ index: Int) -> Bool {
                guard lanes[index].indications.allSatisfy({ $0 == .none }), wanted.contains("LEFT") || wanted.contains("RIGHT") else { return false }
                let otherSide = isLeft ? lanes[..<index] : lanes[(index + 1)...]
                let against: Set<Indication> = isLeft ? [.through, .right, .slightRight, .sharpRight, .mergeRight]
                                                      : [.through, .left, .slightLeft, .sharpLeft, .mergeLeft]
                return !otherSide.contains { $0.indications.contains(where: against.contains) }
            }
            let checked = lanes.enumerated().map { index, lane in
                Lane(id: lane.id, indications: lane.indications,
                     isRecommended: lane.isRecommended && (lane.indications.contains(where: serves) || unmarkedOnTheTurnSide(index)))
            }
            return checked.contains(where: \.isRecommended) ? checked : []
        }
        let wanted = maneuver ?? "STRAIGHT"
        let parsed = raw.components(separatedBy: "|").map { field in
            field.components(separatedBy: ";").compactMap(Indication.init(osm:))
        }
        guard !parsed.isEmpty, parsed.count <= 12 else { return [] }

        // A slight turn lights the lanes painted for it; with none painted, the slight turn
        // is the road carrying on, so the lanes going through. Never a plain left or right
        // arrow: at a fork that is the turn off.
        // With no slight-turn lane painted, no strip: a gentle bend is as likely a fork (where
        // the lanes painted "through" split between the arms) as the road carrying on, and a
        // plain turn arrow may be a sharper slip lane's. Plain arrows stay with plain turns.
        let slight: Indication? = wanted == "TURN_SLIGHT_LEFT" ? .slightLeft : wanted == "TURN_SLIGHT_RIGHT" ? .slightRight : nil
        if let slight, !parsed.contains(where: { $0.contains(slight) }) { return [] }
        let lanes = parsed.enumerated().map { index, indications in
            let filled = indications.isEmpty ? [Indication.none] : indications
            let recommended: Bool
            if let slight {
                recommended = filled.contains(slight)
            } else {
                recommended = filled.contains { $0.servedManeuvers.contains(wanted) }
            }
            return Lane(id: index, indications: filled, isRecommended: recommended)
        }
        // Nothing matching means the paint here doesn't describe this turn — showing a strip with
        // no lane highlighted asks the driver a question instead of answering one.
        return lanes.contains(where: \.isRecommended) ? lanes : []
    }

    /// OSM paint at a fork whose side is known (`osmRow`). Lanes with an arrow into the
    /// route's arm are the ones to be in. With none painted that way, the arrows into the other
    /// arm are what the paint says: every lane not given over to them alone carries on into
    /// the route's. Paint that points neither way says nothing about this fork: no strip.
    static func parseFork(_ raw: String) -> [Lane] {
        let body = raw.dropFirst(forkPrefix.count)
        guard let side = body.first, ["L", "R"].contains(side), body.dropFirst().first == ":" else { return [] }
        let right = side == "R"
        let parsed = body.dropFirst(2).components(separatedBy: "|").map { field in
            field.components(separatedBy: ";").compactMap(Indication.init(osm:))
        }.map { $0.isEmpty ? [Indication.none] : $0 }
        guard (2...12).contains(parsed.count) else { return [] }
        let towards: Set<Indication> = right ? [.slightRight, .right] : [.slightLeft, .left]
        let away: Set<Indication> = right ? [.slightLeft, .left, .sharpLeft] : [.slightRight, .right, .sharpRight]
        let lit: [Bool]
        if parsed.contains(where: { $0.contains(where: towards.contains) }) {
            lit = parsed.map { $0.contains(where: towards.contains) }
        } else if parsed.contains(where: { $0.contains(where: away.contains) }) {
            lit = parsed.map { lane in !lane.allSatisfy(away.contains) && lane.contains { $0 == .through || $0 == .none } }
        } else {
            return []
        }
        guard lit.contains(true) else { return [] }
        return parsed.enumerated().map { Lane(id: $0.offset, indications: $0.element, isRecommended: lit[$0.offset]) }
    }

    struct OverpassResponse: Decodable, Sendable {
        let elements: [Element]
        /// Overpass reports a query that ran out of time or memory here, with a 200.
        let remark: String?
        struct Element: Decodable, Sendable {
            let tags: [String: String]?
            let geometry: [Point]?
            struct Point: Decodable, Sendable {
                let lat: Double
                let lon: Double
            }
        }
    }
}

#if DEBUG
/// For the retry tests only, never in a release build: how many junctions ahead wait for
/// OpenStreetMap's slot, the prefetch scheduled on its own (as it is at the start of each fix,
/// before the live load claims anything), and waiting for the prefetch to finish.
extension LaneGuidanceService {
    var pendingOSMPrefetchCount: Int { osmPending.count }

    /// Whether each lane-guidance disk cache is cleared with the account, by cache name.
    static var accountBoundCaches: [String: Bool] {
        ["lane-guidance-mapbox-v6": laneCache.isAccountBound,
         "lane-guidance-row-fails-turn-v1": rowFailsTurnCache.isAccountBound,
         "lane-guidance-unmatched-v1": notMatchedCache.isAccountBound]
    }

    /// Stores a fresh "no lanes" row on disk for the junction being approached (as a prefetch
    /// or another trip would have), and returns its key for `removeRow` afterwards.
    func storeFreshRowForLiveJunction() async -> String? {
        guard let junction = traceMemo?.junction else { return nil }
        await Self.laneCache.store(CachedLanes(raw: nil, arm: [junction.trace.armPoint.latitude, junction.trace.armPoint.longitude]),
                                   forKey: junction.cacheKey)
        return junction.cacheKey
    }

    /// Removes it again, written to disk at once: a row left behind would answer the same
    /// junction in every later test run.
    func removeRow(forKey key: String) async {
        await Self.laneCache.remove(forKey: key)
        await Self.laneCache.flush()
    }

    func schedulePrefetch(for navigation: NavigationViewModel) {
        prefetchUpcoming(for: navigation)
    }

    func prefetchFinished() async {
        while let task = prefetchTask ?? retiredPrefetchTasks.values.first {
            await task.value
            // A task let go is taken off its list as it ends; one still current clears itself.
            if prefetchTask == task { prefetchTask = nil }
            retiredPrefetchTasks = retiredPrefetchTasks.filter { $0.value != task }
        }
    }
}
#endif
