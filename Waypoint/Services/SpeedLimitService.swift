import CoreLocation
import Foundation
import MapKit
import Observation

/// Posted speed limits, from two real sources — never inferred.
///
/// Why not Google: the Roads API's `speedLimits` method is gated behind an Asset Tracking
/// licence — with billing fully active it still returns `API_KEY_SERVICE_BLOCKED` for
/// `ListSpeedLimits` specifically, so no amount of normal spend unlocks it. MapKit exposes no
/// speed limit API to third-party apps at all.
///
/// 1. **OpenStreetMap** (Overpass API) — worldwide, free, keyless. Good coverage on highways and
///    arterials, but frequently blank on residential streets. Measured directly: McKibbin St in
///    Brooklyn carries no `maxspeed` tag at all, which is why the sign never appeared there.
/// 2. **NYC DOT** (`VZV Speed Limits` on NYC Open Data) — the city's own posted-limit centreline
///    data, which *does* cover those residential streets. Only queried inside NYC's bounding box.
///
/// Both are real posted limits. When neither has data the sign simply doesn't appear — it never
/// guesses or falls back to a default.
///
/// Starting a trip pulls the limits for the road ahead in one go (`prefetch(along:from:)`) and
/// keeps them in a local table. That's what makes the sign survive a tunnel, a dead zone, or a
/// tetchy Overpass — three places where a lookup-per-fix design goes blank exactly when the number
/// matters. Live lookups still run for anything the table missed.
@Observable
@MainActor
final class SpeedLimitService {
    private(set) var speedLimitKph: Int?
    /// Metres driven this session, from accepted fixes, and how far along that count the limit
    /// on show was last confirmed. A number nobody has confirmed for 400 m of driving is taken
    /// down: the airport road's 15 stayed up for miles of a 60 mph 528 when every lookup failed
    /// (build 64, 2026-11-19). Driven distance, not straight-line, so a loop still counts.
    @ObservationIgnored private var travelled: Double = 0
    @ObservationIgnored private var confirmedTravel: Double = 0
    @ObservationIgnored private var lastFix: CLLocation?
    @ObservationIgnored private var confirmedAt: Date = .distantPast
    @ObservationIgnored private var lastJumpReask: Date = .distantPast
    @ObservationIgnored private var jumpReaskPending = false
    /// Bumped whenever a newer answer lands, so a slow lookup cannot overwrite it.
    @ObservationIgnored private var answerGeneration = 0

    /// The clock, injectable so tests can step time.
    @ObservationIgnored var now: () -> Date = Date.init
    /// When a fix was last judged (taken or not). The expiry timer takes the sign down when
    /// fixes stop coming at all, which no per-fix check can do.
    @ObservationIgnored private var lastJudgedAt: Date = .distantPast
    @ObservationIgnored private var expiryTimer: Task<Void, Never>?
    /// Told when the timer takes the sign down, for a screen that copies the limit (the car).
    @ObservationIgnored var onExpire: (() -> Void)?
    /// A live lookup is running. One at a time, for every caller: answers arriving out of order
    /// could put a limit back after the trip had cleared it (the car used to keep this itself).
    @ObservationIgnored private var refreshInProgress = false
    /// Live lookups started, for tests and diagnostics.
    @ObservationIgnored private(set) var lookupsStarted = 0

    /// Counts driven distance and takes down a limit nobody has confirmed for a while. Cheap
    /// and synchronous, for every fix, so a lookup that hangs cannot hold an old number up.
    /// Stale means over 400 m and 25 s unconfirmed, or over 60 s and 200 m (see `isStale`).
    /// Returns whether the fix was taken: only a taken fix may confirm a limit or start a
    /// lookup. The very fix taken last counts as taken again (the car hands the same fix to
    /// this and then to `refreshIfNeeded`).
    @discardableResult
    func expireIfUnconfirmed(at location: CLLocation) -> Bool {
        // A fix not fit to judge by still counts the clock: a stream of poor or oddly stamped
        // fixes (a long tunnel, a simulated route) otherwise held the first limit up for the
        // whole drive, since nothing ever confirmed or expired it.
        func reject() -> Bool {
            Self.diag("reject acc=\(location.horizontalAccuracy) age=\(now().timeIntervalSince(location.timestamp)) lim=\(speedLimitKph ?? -1)")
            if speedLimitKph != nil, now().timeIntervalSince(max(lastJudgedAt, confirmedAt)) > Self.unjudgedFixExpiry { expire() }
            return false
        }
        // Vague fixes (a tunnel's cell fixes) neither confirm nor keep the sign up: their clock is
        // the last fix fit to judge by.
        guard location.horizontalAccuracy >= 0, location.horizontalAccuracy <= 65 else { return reject() }
        // Over 10 s old or 5 s in the future by the clock: not about where the car is now.
        let age = now().timeIntervalSince(location.timestamp)
        guard age < 10, age > -5 else { return reject() }
        if let lastFix {
            if location.timestamp == lastFix.timestamp, location.coordinate.latitude == lastFix.coordinate.latitude,
               location.coordinate.longitude == lastFix.coordinate.longitude { return true }
            let seconds = location.timestamp.timeIntervalSince(lastFix.timestamp)
            // The last fix was stamped in the future (a clock fault): start again from this
            // one, and nothing asked for since then stands.
            if seconds < -5, lastFix.timestamp > now().addingTimeInterval(5) {
                self.lastFix = location
                answerGeneration += 1
                lastFetch = .distantPast
                lastCoordinate = nil
                lastJumpReask = .distantPast
                // Dates set under the faulty clock must not hold the sign up past its time.
                confirmedAt = min(confirmedAt, now())
                return true
            }
            // Not newer, or too close in time to judge (a raw and a matched copy of one fix,
            // or fixes handled out of order): ignored, apart from the clock.
            guard seconds >= 0.2 else { return reject() }
            let step = location.distance(from: lastFix)
            let pace = step / seconds
            // Standing still, the matched point jitters along the road; that is not driving.
            // A fix's own speed decides when it has one; otherwise the step must be more than
            // either fix's uncertainty.
            let moving = location.speed >= 0
                ? location.speed > 1
                : step > max(location.horizontalAccuracy, lastFix.horizontalAccuracy)
            if pace < 70 {
                if moving { travelled += step }
            } else if step > max(30, location.horizontalAccuracy, lastFix.horizontalAccuracy) {
                // A jump (GPS, or snapping to a new route): the distance is not counted, and
                // answers asked for before it describe a road the car may not be on.
                answerGeneration += 1
                // Ask about the new road at once, at most once every 10 s: GPS bouncing in a
                // city canyon must not cancel every lookup before it can answer.
                // Owed a fresh lookup either way; inside the cooldown it is paid when that ends.
                jumpReaskPending = true
            }
        }
        if jumpReaskPending, now().timeIntervalSince(lastJumpReask) >= 10 {
            jumpReaskPending = false
            lastJumpReask = now()
            inFlight?.cancel()
            lastFetch = .distantPast
            lastCoordinate = nil
        }
        lastFix = location
        lastJudgedAt = now()
        if speedLimitKph != nil, isStale(askedAt: confirmedTravel, at: confirmedAt) { expire() }
        return true
    }

    /// Field diagnostics, on only with the `KovaSpeedDiag` launch argument: one line per event
    /// in Documents/speed-diag.log, pulled off a test phone after a drive.
    nonisolated static let diagnosticsOn = UserDefaults.standard.bool(forKey: "KovaSpeedDiag") || ProcessInfo.processInfo.environment["KOVA_SPEED_DIAG"] == "1"
    nonisolated static func diag(_ line: @autoclosure () -> String) {
        guard diagnosticsOn else { return }
        let text = "\(Date().timeIntervalSince1970) \(line())\n"
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("speed-diag.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(text.utf8)); try? handle.close()
        } else {
            try? FileProtection.write(Data(text.utf8), to: url)
        }
    }

    /// How long a limit stands while every fix is unfit to judge it by.
    nonisolated static let unjudgedFixExpiry: TimeInterval = 45

    /// Checks the sign on a clock while one is up: with no fix judged for 45 s (GPS lost, the
    /// app starved of updates) or a limit stale by time and distance, it comes down without
    /// waiting for a fix that may never arrive.
    private func startExpiryTimer() {
        guard expiryTimer == nil else { return }
        expiryTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                guard self.speedLimitKph != nil else { self.expiryTimer = nil; return }
                self.expireByClock()
            }
        }
    }

    /// The timer's check, callable directly from tests.
    func expireByClock() {
        guard speedLimitKph != nil else { return }
        let unjudged = now().timeIntervalSince(max(lastJudgedAt, confirmedAt)) > Self.unjudgedFixExpiry
        if unjudged || isStale(askedAt: confirmedTravel, at: confirmedAt) {
            Self.diag("expire by clock unjudged=\(unjudged) lim=\(speedLimitKph ?? -1)")
            expire()
            onExpire?()
        }
    }

    /// Over 400 m and 25 s since the limit was asked for, or over 60 s and 200 m: by time as
    /// well as distance, so braking for an exit does not clear the sign, a crawl still clears
    /// it eventually, and two lookups (80 m apart) get their chance first. And past
    /// `confirmationCeiling` once the car has moved at all (more than `stillMetres`): one
    /// crawling onto another road while every lookup fails does not keep the old number. A car
    /// that has not moved since is still on the road that was confirmed.
    private func isStale(askedAt travel: Double, at time: Date) -> Bool {
        let seconds = now().timeIntervalSince(time)
        let metres = travelled - travel
        return (metres > 400 && seconds > 25) || (seconds > 60 && metres > 200)
            || (seconds > Self.confirmationCeiling && metres > Self.stillMetres)
    }

    /// The longest a limit stands unconfirmed once the car has moved, however little.
    nonisolated static let confirmationCeiling: TimeInterval = 150
    /// Past this, a car that has moved (but less than 80 m) is looked up again, so a crawl is
    /// confirmed before the ceiling takes its sign down. A car standing still is not: it asks
    /// nothing of the shared servers while it waits.
    nonisolated static let reconfirmAfter: TimeInterval = 60
    /// Within this of where the limit was confirmed, the car has not left that road.
    nonisolated static let stillMetres: Double = 30

    #if DEBUG
    var jumpReaskPendingForTesting: Bool { jumpReaskPending }

    func localLimitForTesting(table: [RoadSegment], at coordinate: CLLocationCoordinate2D) -> Int? {
        self.table = table
        return localLimit(at: coordinate)
    }

    /// Puts a limit up as confirmed now, for tests.
    func setLimitForTesting(_ kph: Int) {
        accept(kph, askedAt: travelled, askedTime: now(), generation: answerGeneration)
    }
    #endif

    /// Confirms the limit from the prefetched table, synchronously: the car calls this every
    /// fix, so a hanging live lookup cannot let a road the table knows go blank.
    /// `onTrustedRoad`: the position is the car matched onto its route. Off it (or not yet
    /// snapped), the fix may be on the road beside the one in the table, so the table is not
    /// asked; the clock still runs.
    func confirmFromTable(at location: CLLocation, onTrustedRoad: Bool = true) {
        guard RemoteFlags.allows(.speedLimits), expireIfUnconfirmed(at: location), onTrustedRoad else { return }
        let known = localLimit(at: location.coordinate)
        Self.diag("table at \(location.coordinate.latitude),\(location.coordinate.longitude) rows=\(table.count) -> \(known ?? -1)")
        guard let known else { return }
        accept(known, askedAt: travelled, askedTime: now(), generation: answerGeneration, source: "table")
    }

    /// Takes the sign down without disturbing answers already on their way: one asked for
    /// recently enough can still put the limit back (see `accept`).
    private func expire() {
        speedLimitKph = nil
        confirmedTravel = travelled
        confirmedAt = now()
    }

    /// Puts a limit up (or down) as confirmed when and where it was asked for, judged by the
    /// same rule as the sign on show: a late answer neither restarts the clock nor comes back
    /// once it would already be stale.
    private func accept(_ kph: Int?, askedAt travel: Double, askedTime: Date, generation: Int, source: String = "?") {
        guard generation == answerGeneration, !Task.isCancelled else { Self.diag("accept-dropped gen \(source) \(kph ?? -1)"); return }
        guard !isStale(askedAt: travel, at: askedTime) else { Self.diag("accept-dropped stale \(source) \(kph ?? -1)"); return }
        Self.diag("accept \(source) \(kph ?? -1) was \(speedLimitKph ?? -1) travelled=\(Int(travelled))")
        answerGeneration += 1
        // Unchanged values are not reassigned, so observers do not redraw every fix.
        if speedLimitKph != kph { speedLimitKph = kph }
        confirmedTravel = travel
        confirmedAt = askedTime
        if kph != nil { startExpiryTimer() }
    }

    private let session: URLSession
    private let matchingCache: DiskCache<Data>
    private let matchingToken: String
    private var lastFetch: Date = .distantPast
    private var lastCoordinate: CLLocationCoordinate2D?
    private var inFlight: Task<Void, Never>?

    /// Posted limits for the stretch of route already pulled down, so the common case costs no
    /// network at all.
    private var table: [RoadSegment] = []
    /// Where the prefetched stretch runs out, as metres-remaining on the route it was built for.
    /// Once the driver is close to that, the next stretch is pulled.
    private var tableValidUntilMetresRemaining: Double?
    private var prefetchTask: Task<Void, Never>?
    /// The table reaches the end of the route: nothing further to pull on this geometry.
    /// Without it the last 2 km asked again on every fix (`tableValidUntilMetresRemaining`
    /// clamps to zero there, so "still inside the stretch" was never true), as did a whole
    /// drive shorter than that.
    @ObservationIgnored private var prefetchCoversDestination = false
    /// No prefetch before this: a stretch that came back empty waits, longer each time.
    @ObservationIgnored private var prefetchRetryAt: Date = .distantPast
    @ObservationIgnored private var prefetchFailures = 0
    /// `NavigationViewModel.geometryRevision` of the route the table was built for. A new line
    /// (reroute, a swap onto the map's roads) starts the bookkeeping over.
    @ObservationIgnored private var prefetchRevision: Int?
    /// Which prefetch holds `prefetchTask`, so a cancelled one finishing can't clear its
    /// successor's slot.
    @ObservationIgnored private var prefetchGeneration = 0
    /// Prefetches actually started (not skipped). For tests.
    @ObservationIgnored private(set) var prefetchesStarted = 0

    /// One road with a posted limit, kept as its own geometry so a lookup is "which road am I on",
    /// not "what was the answer near here last time".
    struct RoadSegment {
        let coordinates: [CLLocationCoordinate2D]
        let kph: Int
        /// City data beats OSM where both cover the same street — it's the authority that put the
        /// sign up, and it's the one with the residential coverage.
        let isAuthoritative: Bool
        /// Which source to believe when roads overlap: city data (2) beats Mapbox's matched
        /// limits (1), which beat raw OSM tags (0).
        let tier: Int
        /// Precomputed so the per-fix lookup can reject a road that's nowhere near the car with
        /// four comparisons instead of walking its geometry. A city block of NYC centrelines is
        /// thousands of segments; projecting onto every one of them, on the main actor, several
        /// times a second, is the kind of thing that quietly costs a frame.
        let bounds: MKMapRect

        init(coordinates: [CLLocationCoordinate2D], kph: Int, isAuthoritative: Bool, tier: Int? = nil) {
            self.coordinates = coordinates
            self.kph = kph
            self.isAuthoritative = isAuthoritative
            self.tier = tier ?? (isAuthoritative ? 2 : 0)
            self.bounds = coordinates.reduce(MKMapRect.null) { rect, coordinate in
                rect.union(MKMapRect(origin: MKMapPoint(coordinate), size: MKMapSize()))
            }
        }
    }

    /// A posted speed limit is painted on a sign — it is the same tomorrow as it is today. So
    /// unlike the route caches, this one is keyed by *place* rather than by trip: once a tile has
    /// been driven, its limits are on disk and every later drive through it costs no network at
    /// all. That's the difference between a daily commute re-querying Overpass every morning and
    /// it querying nothing, and it's what lets the sign keep working in a dead zone on a road
    /// already driven once.
    ///
    /// Fresh for 30 days, kept for 90. The gap is the point: past 30 days a tile goes back to the
    /// network like one never seen, but the old copy stays on disk so a dead zone on a road driven
    /// two months ago still shows a sign instead of a blank.
    private static let segmentCache = DiskCache<[CachedSegment]>(
        name: "speed-limits",
        ttl: 30 * 24 * 3600,
        retention: 90 * 24 * 3600, accountBound: true
    )

    /// ~1.1km of latitude. Small enough that a short trip doesn't drag in half a borough, big
    /// enough that a commute is a handful of keys rather than hundreds.
    nonisolated private static let tileDegrees = 0.01

    nonisolated private static func tile(for coordinate: CLLocationCoordinate2D) -> String {
        let latitude = Int((coordinate.latitude / tileDegrees).rounded(.down))
        let longitude = Int((coordinate.longitude / tileDegrees).rounded(.down))
        return "\(latitude),\(longitude)"
    }

    /// The square of ground a tile key stands for.
    private struct TileBounds {
        let south: Double
        let west: Double
        let north: Double
        let east: Double

        var corners: [CLLocationCoordinate2D] {
            [(south, west), (south, east), (north, west), (north, east)]
                .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        }
    }

    private static func bounds(forTile key: String) -> TileBounds? {
        let parts = key.split(separator: ",")
        guard parts.count == 2, let latitude = Int(parts[0]), let longitude = Int(parts[1]) else {
            return nil
        }
        let south = Double(latitude) * tileDegrees
        let west = Double(longitude) * tileDegrees
        return TileBounds(south: south, west: west, north: south + tileDegrees, east: west + tileDegrees)
    }

    /// Where a cached tile's roads came from.
    ///
    /// Each source is filed under its own key, because they fail independently. Filing the union
    /// under one key meant a flaky Overpass threw away a perfectly good NYC DOT reply for the same
    /// ground — safe, but it re-asked both sources on every drive through the city, which is
    /// exactly where Overpass rate-limits hardest and where DOT has the residential streets OSM
    /// leaves blank. Entries written before this split are keyed differently and simply age out.
    private enum Source: String {
        case openStreetMap = "osm"
        case nycDOT = "nyc"
        /// Limits held in our own database: Florida DOT's roadway inventory so far.
        case kova = "kova"

        func key(forTile tile: String) -> String { "\(rawValue):\(tile)" }
    }

    /// One source's reply for a batch of tiles, and whether it can be trusted as the whole reply.
    private struct Answer {
        let segments: [RoadSegment]
        /// False when the query failed outright, and — just as importantly — when the response
        /// came back sitting exactly on its element cap. A clipped reply is indistinguishable from
        /// a complete one, so writing it down would rebuild the parallel-street bug inside a
        /// single dense tile: an entry that claims to hold everything while holding a prefix.
        let isComplete: Bool

        static let failed = Answer(segments: [], isComplete: false)
        static let nothingToAsk = Answer(segments: [], isComplete: true)
    }

    /// Tiles per request. Small enough that a batch over dense city stays well under the element
    /// caps, so a saturated reply — which can't be cached — stays rare and stays local to one
    /// batch instead of throwing away a whole prefetch.
    private static let tileBatchSize = 4
    nonisolated static let overpassElementCap = 4_000
    nonisolated static let nycFeatureCap = 5_000

    /// The most roads asked for in one go; a batch of four tiles over dense Miami holds about
    /// 3,600. The function itself stops at 8,000.
    static let kovaRowCap = 6_000

    static func tileTouchesFlorida(_ key: String) -> Bool {
        guard let box = bounds(forTile: key) else { return false }
        return box.corners.contains(where: ServiceRegion.isWithinFlorida)
    }

    /// The tile is somewhere our own database holds posted limits (anywhere in the United States).
    static func tileHasKovaLimits(_ key: String) -> Bool {
        guard let box = bounds(forTile: key) else { return false }
        return box.corners.contains(where: ServiceRegion.hasKovaSpeedLimits)
    }

    static func tileTouchesNYC(_ key: String) -> Bool {
        guard let box = bounds(forTile: key) else { return false }
        return box.corners.contains(where: isWithinNYC)
    }

    /// Disk form of `RoadSegment`. Coordinates ride as two flat arrays rather than an array of
    /// pairs — same numbers, a fraction of the JSON, and this file gets big.
    private struct CachedSegment: Codable {
        let latitudes: [Double]
        let longitudes: [Double]
        let kph: Int
        let isAuthoritative: Bool

        init(_ segment: RoadSegment) {
            latitudes = segment.coordinates.map(\.latitude)
            longitudes = segment.coordinates.map(\.longitude)
            kph = segment.kph
            isAuthoritative = segment.isAuthoritative
        }

        var roadSegment: RoadSegment {
            RoadSegment(
                coordinates: zip(latitudes, longitudes).map {
                    CLLocationCoordinate2D(latitude: $0, longitude: $1)
                },
                kph: kph,
                isAuthoritative: isAuthoritative
            )
        }
    }

    /// Road ahead pulled per prefetch. Long enough to cover a motorway stretch between towns,
    /// short enough that one Overpass query answers it.
    private let prefetchWindowMetres: Double = 15_000
    /// Spacing of the sample points the prefetch asks about. Tighter than a city block, so a turn
    /// onto a side street lands on a road the table already knows.
    private let prefetchSampleSpacingMetres: Double = 200

    init(
        session: URLSession = MapMatchingSession.shared,
        matchingCache: DiskCache<Data>? = nil,
        matchingToken: String? = nil
    ) {
        self.session = session
        self.matchingCache = matchingCache ?? Self.mapboxCache
        self.matchingToken = matchingToken ?? Self.mapboxToken
    }

    /// Converted for display in the device's own units.
    var display: (value: Int, unit: String)? {
        // Switched off from Kova Tower: no sign, and (below) nothing fetched.
        guard RemoteFlags.allows(.speedLimits), let speedLimitKph else { return nil }
        if usesMiles {
            return (Int((Double(speedLimitKph) * 0.621371).rounded()), "mph")
        }
        return (speedLimitKph, "km/h")
    }

    private var usesMiles: Bool {
        Preferences.usesMiles()
    }

    func reset() {
        inFlight?.cancel()
        inFlight = nil
        refreshInProgress = false
        expiryTimer?.cancel()
        expiryTimer = nil
        lastJudgedAt = .distantPast
        prefetchTask?.cancel()
        prefetchTask = nil
        table = []
        tableValidUntilMetresRemaining = nil
        resetPrefetchSchedule()
        prefetchRevision = nil
        speedLimitKph = nil
        answerGeneration += 1
        travelled = 0
        confirmedTravel = 0
        confirmedAt = .distantPast
        lastJumpReask = .distantPast
        jumpReaskPending = false
        lastFix = nil
        lastFetch = .distantPast
        lastCoordinate = nil
    }

    /// Overpass is a free, shared, community-run endpoint, so this is deliberately gentle with
    /// it: at most one request every 10s, and only after moving 80m — about one city block, so a
    /// turn onto a new street resolves quickly without firing on every GPS tick.
    /// `mayLookUp`: false while a trip draws the car on its route but this fix did not match
    /// it (a frontage road beside a held puck): the sign's clock runs, but no source (the table
    /// or a live lookup from the fix) may confirm a limit from it.
    func refreshIfNeeded(at location: CLLocation, onTrustedRoad: Bool = true, mayLookUp: Bool = true) async {
        guard RemoteFlags.allows(.speedLimits) else { return }
        // A rejected fix (older, or poor) neither confirms a limit nor starts a lookup.
        guard expireIfUnconfirmed(at: location), mayLookUp else { return }
        // The prefetched table answers instantly and works with no signal, so it goes first and
        // short-circuits everything below — including the throttle, since there's nothing to be
        // gentle with. Only for a car matched onto its route: a raw fix beside it may be on the
        // service road, whose limit is not the table's.
        if onTrustedRoad, let known = localLimit(at: location.coordinate) {
            accept(known, askedAt: travelled, askedTime: now(), generation: answerGeneration, source: "refresh-table")
            lastCoordinate = location.coordinate
            return
        }
        // One live lookup at a time, whoever asks (the phone and the car both do).
        guard !refreshInProgress else { return }

        let current = self.now()
        guard current.timeIntervalSince(lastFetch) >= 10 else { return }
        if let last = lastCoordinate {
            let moved = location.distance(from: CLLocation(latitude: last.latitude, longitude: last.longitude))
            guard moved >= 80 || (speedLimitKph != nil && current.timeIntervalSince(confirmedAt) >= Self.reconfirmAfter
                                  && travelled - confirmedTravel > Self.stillMetres) else { return }
        }
        lastFetch = current
        lookupsStarted += 1
        // A lookup from where the car is now pays any re-ask a jump was owed.
        jumpReaskPending = false
        lastCoordinate = location.coordinate

        inFlight?.cancel()
        let askedAt = travelled
        let askedTime = current
        // A new request supersedes the one it replaces at dispatch, not when either answers.
        answerGeneration += 1
        let generation = answerGeneration
        inFlight = Task { [weak self] in
            await self?.fetch(around: location.coordinate, askedAt: askedAt, askedTime: askedTime, generation: generation)
        }
        refreshInProgress = true
        let task = inFlight
        await task?.value
        // Only the lookup that holds the slot frees it; a reset may have handed it on.
        if inFlight == task { refreshInProgress = false }
    }

    // MARK: Prefetching the road ahead

    /// Pulls the posted limits for the next stretch of a trip in one request, ahead of needing
    /// them.
    ///
    /// Called when a trip starts and again on every fix as the driver eats through what's
    /// already been pulled. `metresRemaining` is what navigation already tracks, so "have I run
    /// out of prefetched road" is a comparison rather than another geometry walk, and it is made
    /// before `coordinates` is evaluated: the caller's slice of the route ahead is only built
    /// when a prefetch is actually due. `geometryRevision` is the route's
    /// `NavigationViewModel.geometryRevision`; a new one starts the bookkeeping over.
    func prefetch(along coordinates: @autoclosure () -> [CLLocationCoordinate2D], metresRemaining: Double,
                  geometryRevision: Int? = nil) {
        guard RemoteFlags.allows(.speedLimits) else { return }
        if let geometryRevision, geometryRevision != prefetchRevision {
            // A new line (the car's own reroute, which doesn't go through `invalidatePrefetch`,
            // or a swap onto the map's roads): what was pulled is measured against the old one.
            // The table stays on the sign until the new stretch replaces it.
            if prefetchRevision != nil {
                prefetchTask?.cancel()
                prefetchTask = nil
                tableValidUntilMetresRemaining = nil
                resetPrefetchSchedule()
            }
            prefetchRevision = geometryRevision
        }
        guard Self.prefetchDue(metresRemaining: metresRemaining, validUntil: tableValidUntilMetresRemaining,
                               coversDestination: prefetchCoversDestination, retryAt: prefetchRetryAt, now: Date()),
              prefetchTask == nil || prefetchTask?.isCancelled == true else { return }
        let coordinates = coordinates()
        guard coordinates.count > 1 else { return }

        let samples = Self.sample(
            coordinates,
            everyMetres: prefetchSampleSpacingMetres,
            upToMetres: prefetchWindowMetres
        )
        guard !samples.isEmpty else { return }

        prefetchesStarted += 1
        prefetchGeneration += 1
        let generation = prefetchGeneration
        let window = prefetchWindowMetres
        // The window reaches the end of the route: once answered, nothing is left to pull. With
        // a kilometre to spare: the slice starts at the route point behind the car, which on a
        // highway can be a few hundred metres back, so the window ends that much short.
        let reachesDestination = metresRemaining + 1_000 <= window
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            async let tiled = loadSegments(around: samples)
            // Mapbox answers in about a second. The OpenStreetMap tiles come from a shared,
            // rate-limited server that can take a minute per batch on a phone that has never
            // driven this road (and so has nothing cached). Waiting for both before showing
            // either left the sign blank for the first miles on one phone while another, with
            // the tiles already on disk, showed it at once — so the fast answer goes up first.
            let matched = await mapboxSegments(along: samples)
            if !Task.isCancelled, !matched.isEmpty {
                table = matched
                tableValidUntilMetresRemaining = metresRemaining - window
            }
            let segments = await tiled + matched
            // Superseded (a reroute, a reset): the successor owns the slot and the schedule.
            guard !Task.isCancelled, generation == prefetchGeneration else { return }
            prefetchTask = nil
            guard !segments.isEmpty else {
                // Nothing known about this stretch (a rural road, or no signal). Without this the
                // next GPS fix asked again, a billed request a second for as long as it lasted;
                // now it waits until the car is a kilometre further on, and for a while longer
                // after each empty answer in a row.
                tableValidUntilMetresRemaining = metresRemaining - 3_000
                prefetchRetryAt = Date().addingTimeInterval(Self.prefetchRetryDelay(afterFailures: prefetchFailures))
                prefetchFailures += 1
                return
            }
            table = segments
            tableValidUntilMetresRemaining = metresRemaining - window
            prefetchCoversDestination = reachesDestination
            prefetchFailures = 0
            prefetchRetryAt = .distantPast
        }
    }

    /// Whether the road ahead needs pulling. Not once the table reaches the destination, not
    /// while an empty answer's wait runs, and not while more than 2 km of the pulled stretch is
    /// still ahead. `validUntil` is unclamped: near the end it goes negative rather than
    /// sticking at zero, where "still inside the stretch" could never be true again.
    nonisolated static func prefetchDue(metresRemaining: Double, validUntil: Double?, coversDestination: Bool,
                                        retryAt: Date, now: Date) -> Bool {
        if coversDestination { return false }
        if now < retryAt { return false }
        if let validUntil, metresRemaining > validUntil + 2_000 { return false }
        return true
    }

    /// The wait after `failures` empty answers in a row before the next: 30 s, doubling, at
    /// most five minutes.
    nonisolated static func prefetchRetryDelay(afterFailures failures: Int) -> TimeInterval {
        min(30 * pow(2, Double(min(failures, 4))), 300)
    }

    private func resetPrefetchSchedule() {
        prefetchCoversDestination = false
        prefetchRetryAt = .distantPast
        prefetchFailures = 0
    }

    /// Builds the road table for a stretch tile by tile: anything a previous drive already put on
    /// disk costs nothing, and only tiles never seen before go to the network.
    private func loadSegments(around samples: [CLLocationCoordinate2D]) async -> [RoadSegment] {
        // Group the samples by tile first, so a tile the route crosses twenty times is one lookup
        // and one cache entry rather than twenty of each.
        var order: [String] = []
        var seen: Set<String> = []
        for sample in samples {
            let key = Self.tile(for: sample)
            if seen.insert(key).inserted { order.append(key) }
        }

        var known: [RoadSegment] = []
        let generation = AccountSession.generation
        var needed: [Source: [String]] = [:]
        var cacheHits = 0
        var requested = 0

        // Spans the cache reads as well as the network, because the reads aren't free either —
        // the first one decodes the whole cache file off disk.
        let state = Signposts.speedLimit.beginInterval("prefetch tiles")
        defer {
            Signposts.speedLimit.endInterval(
                "prefetch tiles", state,
                "tiles=\(order.count) hits=\(cacheHits) fetched=\(requested)"
            )
        }

        for tile in order {
            // OSM covers everywhere; DOT only answers for NYC, so only NYC tiles wait on it.
            var sources: [Source] = Self.tileTouchesNYC(tile) ? [.openStreetMap, .nycDOT] : [.openStreetMap]
            if Self.tileHasKovaLimits(tile) { sources.append(.kova) }
            for source in sources {
                // Fresh only. A limit doesn't rot the way an ETA does, but signs do get re-posted,
                // and an entry past its TTL that we *could* refresh shouldn't be the one on the
                // dash. The expired copy isn't discarded — if the network can't answer, it comes
                // back below.
                if let hit = await Self.segmentCache.value(forKey: source.key(forTile: tile)) {
                    known += await Self.roads(in: hit)
                    cacheHits += 1
                } else {
                    needed[source, default: []].append(tile)
                    requested += 1
                }
            }
        }

        var fetched: [RoadSegment] = []
        for (source, tiles) in needed {
            for batch in Self.batches(of: tiles) {
                guard !Task.isCancelled else { return known + fetched }
                let answer = await segments(from: source, coveringTiles: batch)
                fetched += answer.segments

                // A timeout is not an answer, and neither is a truncated one. Recording either as
                // "these are the limits here" would blank signs on real roads for a month, so the
                // partial result is used for this trip and thrown away rather than written down —
                // and any expired copy still on disk is put back, because in a dead zone a
                // two-month-old limit beats no limit at all.
                if answer.isComplete {
                    await Self.store(answer.segments, forTiles: batch, from: source, since: generation)
                } else {
                    fetched += await Self.staleSegments(forTiles: batch, from: source)
                }
            }
        }
        return known + fetched
    }

    private func segments(from source: Source, coveringTiles tiles: [String]) async -> Answer {
        let state = Signposts.speedLimit.beginInterval("speed limit batch")
        let answer: Answer
        switch source {
        case .openStreetMap: answer = await openStreetMapSegments(coveringTiles: tiles)
        case .nycDOT: answer = await nycSegments(coveringTiles: tiles)
        case .kova: answer = await kovaSegments(coveringTiles: tiles)
        }
        Signposts.speedLimit.endInterval(
            "speed limit batch", state,
            "source=\(source.rawValue) tiles=\(tiles.count) roads=\(answer.segments.count) complete=\(answer.isComplete)"
        )
        return answer
    }

    /// The expired copies for tiles the network couldn't refresh.
    ///
    /// Only ever called for tiles that missed a fresh read, so nothing here duplicates what
    /// `loadSegments` already has.
    private static func staleSegments(forTiles tiles: [String], from source: Source) async -> [RoadSegment] {
        var segments: [RoadSegment] = []
        for tile in tiles {
            guard let hit = await segmentCache.value(forKey: source.key(forTile: tile), allowingStale: true) else {
                continue
            }
            segments += await Self.roads(in: hit)
        }
        return segments
    }

    private static func batches(of tiles: [String]) -> [[String]] {
        stride(from: 0, to: tiles.count, by: tileBatchSize).map {
            Array(tiles[$0..<min($0 + tileBatchSize, tiles.count)])
        }
    }

    /// Files fetched roads under every tile they touch, and writes an empty entry for tiles that
    /// came back with nothing.
    ///
    /// The empty entries matter: a stretch with no posted limit in either source is a real answer,
    /// and without recording it, that stretch re-asks Overpass on every single drive — the exact
    /// cost this cache exists to remove.
    private static func store(_ segments: [RoadSegment], forTiles tiles: [String], from source: Source, since generation: Int) async {
        for (key, value) in await filed(segments, underTiles: tiles) {
            await segmentCache.store(value, forKey: source.key(forTile: key), since: generation)
        }
    }

    /// Roads out of the cache's form. Off the main thread, like `filed`: a city stretch is tens
    /// of thousands of points, and unpacked on it they cost the map frames as a trip set off.
    @concurrent nonisolated private static func roads(in cached: [CachedSegment]) async -> [RoadSegment] {
        cached.map(\.roadSegment)
    }

    @concurrent nonisolated private static func filed(_ segments: [RoadSegment], underTiles tiles: [String]) async -> [String: [CachedSegment]] {
        var byTile: [String: [CachedSegment]] = [:]
        for key in tiles { byTile[key] = [] }

        for segment in segments {
            let cacheable = CachedSegment(segment)
            var touched: Set<String> = []
            for coordinate in segment.coordinates { touched.insert(tile(for: coordinate)) }
            // Only tiles we actually asked about get written. A road running off into a tile the
            // query never covered would otherwise leave a half-filled entry there that later reads
            // would trust as complete.
            for key in touched where byTile[key] != nil { byTile[key]?.append(cacheable) }
        }
        return byTile
    }

    /// Throws away the prefetched table without clearing the sign.
    ///
    /// Used on a reroute: the table describes roads that are no longer being driven, but the
    /// number currently on screen is still the limit for the road under the car right now, and
    /// blinking it off for a second is worse than a moment of staleness.
    func invalidatePrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        table = []
        tableValidUntilMetresRemaining = nil
        resetPrefetchSchedule()
    }

    /// The posted limit for the road the driver is on, from the prefetched table, or nil when the
    /// table has nothing near enough to be about this road.
    /// Two table lines this close in distance from the car are taken to be the same road.
    nonisolated static let sameRoadMetres: Double = 6

    private func localLimit(at coordinate: CLLocationCoordinate2D) -> Int? {
        guard !table.isEmpty else { return nil }
        let point = MKMapPoint(coordinate)
        // Metres-to-map-points varies with latitude; this is the 25m tolerance below, converted
        // once and padded, so the box test can't reject a road the exact test would have matched.
        let padding = 25 / MKMetersPerMapPointAtLatitude(coordinate.latitude)
        let search = MKMapRect(
            x: point.x - padding, y: point.y - padding,
            width: padding * 2, height: padding * 2
        )

        var best: (distance: Double, tier: Int, kph: Int)?
        for segment in table {
            guard segment.bounds.intersects(search) else { continue }
            let distance = Self.distance(from: coordinate, to: segment.coordinates)
            guard distance <= 25 else { continue }
            // City data wins when both lines are the same road (within a few metres of each
            // other); a road clearly farther away is a different road, however good its data, so
            // a highway beside a frontage road never lends the frontage road its limit.
            let beatsCurrent = best.map { current in
                let sameRoad = abs(distance - current.distance) <= Self.sameRoadMetres
                return sameRoad && segment.tier != current.tier ? segment.tier > current.tier : distance < current.distance
            } ?? true
            if beatsCurrent { best = (distance, segment.tier, segment.kph) }
        }
        return best?.kph
    }

    /// Points along a line at a fixed spacing, stopping after a given distance.
    static func sample(
        _ coordinates: [CLLocationCoordinate2D],
        everyMetres spacing: Double,
        upToMetres limit: Double
    ) -> [CLLocationCoordinate2D] {
        guard let first = coordinates.first else { return [] }
        var samples = [first]
        var travelled: Double = 0
        var sinceLastSample: Double = 0
        var previous = first

        for coordinate in coordinates.dropFirst() {
            let step = Self.metres(from: previous, to: coordinate)
            travelled += step
            sinceLastSample += step
            previous = coordinate
            if sinceLastSample >= spacing {
                samples.append(coordinate)
                sinceLastSample = 0
            }
            if travelled >= limit { break }
        }
        return samples
    }

    /// Every OSM way with a `maxspeed` near any of the sample points, in one union query, with
    /// geometry so each answer stays attached to the road it belongs to.
    /// nil means the query itself failed. That's kept distinct from an empty result — "this road
    /// has no posted limit" is an answer worth caching for a month, "Overpass timed out" is not.
    private func openStreetMapSegments(coveringTiles tiles: [String]) async -> Answer {
        // Whole tiles, not small circles around the route's own samples. The tile is what gets
        // written to the cache, so the tile is what has to be asked about: querying 20m of one
        // road and then recording that answer for 1.1km of city meant the next drive down a
        // parallel street in the same tile trusted the entry, found no road near itself in it,
        // and blanked a sign that does have a limit posted.
        let clauses = tiles.compactMap(Self.bounds(forTile:))
            .map { #"way(\#($0.south),\#($0.west),\#($0.north),\#($0.east))["maxspeed"];"# }
            .joined()
        guard !clauses.isEmpty else { return .nothingToAsk }
        // Covering whole tiles pulls in every marked-up road rather than a handful, so the element
        // cap goes up to match what a batch can plausibly contain.
        let query = "[out:json][timeout:40];(\(clauses));out tags geom \(Self.overpassElementCap);"

        // The main Overpass server rate-limits and 504s under load — more so with testers across
        // the country sharing it — so a second instance gets a turn before the tile is given up on.
        for endpoint in Self.overpassEndpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            // Waits rather than giving up early; nothing here is time-critical, and the live
            // lookup covers the meantime.
            request.timeoutInterval = 45
            request.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
                .data(using: .utf8)

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { continue }
                guard !Task.isCancelled else { return .failed }
                // Up to the element cap of ways with their whole geometry: decoded off the main
                // actor, where it held up the map for a beat on every dense batch.
                let answer = try await Self.decodedOffMain { try Self.parseOverpassGeometry(data) }
                // Superseded while it decoded (a reroute, a reset): not wanted any more.
                guard !Task.isCancelled else { return .failed }
                return answer
            } catch {
                if Task.isCancelled { return .failed }
                continue
            }
        }
        return .failed
    }

    private static let overpassEndpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter"
    ]

    // MARK: Mapbox Map Matching

    /// Map Matching takes at most 100 coordinates per request.
    nonisolated static let mapboxMaxCoordinates = 100

    /// Read once: the Info.plist value can't change while the app runs.
    private static let mapboxToken: String =
        Bundle.main.object(forInfoDictionaryKey: "MBXAccessToken") as? String ?? ""

    /// The request that asks Mapbox for the posted limit along a run of route samples, or nil when
    /// there's no token (an unconfigured build) or nothing to match.
    nonisolated static func mapboxMatchingURL(for samples: [CLLocationCoordinate2D], token: String) -> URL? {
        let points = Array(samples.prefix(mapboxMaxCoordinates))
        guard points.count >= 2, !token.isEmpty, !token.hasPrefix("$(") else { return nil }
        let path = points.map { String(format: "%.6f,%.6f", $0.longitude, $0.latitude) }.joined(separator: ";")
        var components = URLComponents(string: "https://api.mapbox.com/matching/v5/mapbox/driving/\(path)")
        components?.queryItems = [
            URLQueryItem(name: "annotations", value: "maxspeed"),
            URLQueryItem(name: "geometries", value: "geojson"),
            URLQueryItem(name: "overview", value: "full"),
            URLQueryItem(name: "tidy", value: "false"),
            URLQueryItem(name: "radiuses", value: points.map { _ in "25" }.joined(separator: ";")),
            URLQueryItem(name: "access_token", value: token)
        ]
        return components?.url
    }

    // Keep the original response so restoring it preserves geometry and source priority through
    // the same parser. Separate from whole-tile OSM/DOT coverage: a match covers only its trace.
    private static let mapboxCache = DiskCache<Data>(
        name: "mapbox-speed-limits-v1", ttl: 30 * 24 * 3600, retention: 90 * 24 * 3600, accountBound: true
    )

    /// Reuse only the exact ordered trace sent to Mapbox, including its six-decimal precision
    /// and 100-point cap. The key contains no access token; v1 identifies the request options.
    nonisolated static func mapboxMatchingCacheKey(for samples: [CLLocationCoordinate2D]) -> String {
        let path = samples.prefix(mapboxMaxCoordinates)
            .map { String(format: "%.6f,%.6f", $0.longitude, $0.latitude) }.joined(separator: ";")
        return "driving-maxspeed-v1:" + path
    }

    /// Fresh matches avoid another request on a repeat trip. Failed refreshes can use retained
    /// matches for up to 90 days, just like the existing posted-limit tile cache.
    func mapboxSegments(along samples: [CLLocationCoordinate2D]) async -> [RoadSegment] {
        guard samples.count >= 2, !Task.isCancelled else { return [] }
        let generation = AccountSession.generation
        let key = Self.mapboxMatchingCacheKey(for: samples)
        let cached = await matchingCache.cached(forKey: key)
        guard !Task.isCancelled else { return [] }
        if let cached, cached.isFresh { return Self.parseMapboxMatching(cached.value) }
        let fallback = cached.map { Self.parseMapboxMatching($0.value) } ?? []
        guard let url = Self.mapboxMatchingURL(for: samples, token: matchingToken) else { return fallback }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled else { return [] }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return fallback
            }
            let segments = Self.parseMapboxMatching(data)
            // Never record an error, malformed reply or unknown limit as month-long coverage.
            // A successful empty response still clears this trip's result, rather than reviving
            // old limits that the provider may have removed.
            if !segments.isEmpty { await matchingCache.store(data, forKey: key, since: generation) }
            return segments
        } catch {
            return Task.isCancelled ? [] : fallback
        }
    }

    /// A line as the map can use it, or nil with a point of it off the globe: one bad row's
    /// longitude of 1e20 has no tile, and working one out for it crashed.
    nonisolated private static func onTheGlobe(_ line: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D]? {
        line.allSatisfy(CLLocationCoordinate2DIsValid) ? line : nil
    }

    /// Turns a Map Matching reply into per-stretch limits. `unknown`/`none` entries (no posted
    /// limit, or the German-autobahn kind) are skipped rather than guessed. If the annotation
    /// count doesn't line up with the geometry the whole matching is dropped, since a misaligned
    /// limit would land on the wrong road.
    nonisolated static func parseMapboxMatching(_ data: Data) -> [RoadSegment] {
        guard let reply = try? JSONDecoder().decode(MapboxMatchingReply.self, from: data) else { return [] }
        return (reply.matchings ?? []).flatMap { matching -> [RoadSegment] in
            let coordinates = matching.geometry?.coordinates ?? []
            let speeds = (matching.legs ?? []).flatMap { $0.annotation?.maxspeed ?? [] }
            guard coordinates.count >= 2, speeds.count == coordinates.count - 1 else { return [] }
            return speeds.enumerated().compactMap { index, entry in
                guard entry.unknown != true, entry.none != true,
                      let speed = entry.speed, postedSpeeds.contains(speed) else { return nil }
                let kph: Int
                switch entry.unit {
                case "mph": kph = Int((speed * 1.60934).rounded())
                case "km/h": kph = Int(speed.rounded())
                default: return nil
                }
                let a = coordinates[index], b = coordinates[index + 1]
                guard a.count == 2, b.count == 2, let line = onTheGlobe([
                    CLLocationCoordinate2D(latitude: a[1], longitude: a[0]),
                    CLLocationCoordinate2D(latitude: b[1], longitude: b[0])
                ]) else { return nil }
                return RoadSegment(
                    coordinates: line,
                    kph: kph, isAuthoritative: false, tier: 1
                )
            }
        }
    }

    private struct MapboxMatchingReply: Decodable {
        let matchings: [Matching]?
        struct Matching: Decodable {
            let geometry: Geometry?
            let legs: [Leg]?
        }
        struct Geometry: Decodable { let coordinates: [[Double]] }
        struct Leg: Decodable { let annotation: Annotation? }
        struct Annotation: Decodable { let maxspeed: [Entry]? }
        struct Entry: Decodable {
            let speed: Double?
            let unit: String?
            let unknown: Bool?
            let none: Bool?
        }
    }

    /// NYC DOT's centrelines for the box the route runs through — the source that actually covers
    /// the residential streets OSM leaves blank.
    private func nycSegments(coveringTiles tiles: [String]) async -> Answer {
        let boxes = tiles.compactMap(Self.bounds(forTile:)).filter { $0.corners.contains(where: Self.isWithinNYC) }
        guard let first = boxes.first else { return .nothingToAsk }
        var minLat = first.south, maxLat = first.north
        var minLon = first.west, maxLon = first.east
        for box in boxes {
            minLat = min(minLat, box.south); maxLat = max(maxLat, box.north)
            minLon = min(minLon, box.west); maxLon = max(maxLon, box.east)
        }
        // A hair wider than the tiles themselves, so a street that only clips a corner comes back.
        let pad = 0.002

        var components = URLComponents(string: "https://data.cityofnewyork.us/resource/5mad-ntua.geojson")
        components?.queryItems = [
            URLQueryItem(
                name: "$where",
                value: "within_box(the_geom, \(maxLat + pad), \(minLon - pad), \(minLat - pad), \(maxLon + pad))"
            ),
            URLQueryItem(name: "$select", value: "postvz_sl,the_geom"),
            URLQueryItem(name: "$limit", value: "\(Self.nycFeatureCap)")
        ]
        guard let url = components?.url else { return .failed }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return .failed }
            guard !Task.isCancelled else { return .failed }
            // Thousands of centreline features in a dense tile: decoded off the main actor.
            let answer = try await Self.decodedOffMain { try Self.parseNYCCentrelines(data) }
            guard !Task.isCancelled else { return .failed }
            return answer
        } catch {
            return .failed
        }
    }

    /// Overpass's ways with a `maxspeed` tag, as roads. Throws when the reply isn't Overpass's
    /// shape.
    nonisolated private static func parseOverpassGeometry(_ data: Data) throws -> Answer {
        let decoded = try JSONDecoder().decode(GeometryResponse.self, from: data)
        let segments = decoded.elements.compactMap { element -> RoadSegment? in
            guard let raw = element.tags?["maxspeed"],
                  let kph = Self.parseMaxspeed(raw),
                  let geometry = element.geometry, geometry.count > 1,
                  let line = onTheGlobe(geometry.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) })
            else { return nil }
            return RoadSegment(
                coordinates: line,
                kph: kph,
                isAuthoritative: false
            )
        }
        // Counted before filtering: the cap applies to what Overpass sent, not to what
        // survived parsing.
        return Answer(segments: segments, isComplete: decoded.elements.count < Self.overpassElementCap)
    }

    /// NYC DOT's posted-limit centrelines, as roads. Throws when the reply isn't the shape.
    nonisolated private static func parseNYCCentrelines(_ data: Data) throws -> Answer {
            let collection = try JSONDecoder().decode(GeoJSONCollection.self, from: data)
            let segments = collection.features.flatMap { feature -> [RoadSegment] in
                guard let mph = Int(feature.properties.postvz_sl ?? ""), postedSpeeds.contains(Double(mph)) else { return [] }
                let kph = Int((Double(mph) * 1.60934).rounded())
                return feature.geometry.lineStrings.compactMap { line in
                    guard line.count > 1, line.allSatisfy({ $0.count >= 2 }),
                          let road = onTheGlobe(line.map { CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) })
                    else { return nil }
                    return RoadSegment(
                        coordinates: road,
                        kph: kph,
                        isAuthoritative: true
                    )
                }
            }
            // Socrata stops at `$limit` without saying so, so a reply sitting on it is a prefix,
            // not an answer, and mustn't be filed as one.
            return Answer(segments: segments, isComplete: collection.features.count < Self.nycFeatureCap)
    }

    /// Runs a large decode on a background thread instead of the main actor. The caller
    /// checks `Task.isCancelled` afterwards, so an answer for a trip that has moved on is
    /// dropped rather than applied.
    nonisolated private static func decodedOffMain<T: Sendable>(_ decode: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .utility, operation: decode).value
    }

    // MARK: Our own database

    /// The request for every stored road whose box overlaps the given one. Nil when the app was
    /// built without a backend, which just means this source has nothing to say.
    ///
    /// Goes through the `speed_limits_in_box` function rather than reading the table: with
    /// neighbourhood streets loaded a city square holds thousands of roads, and the function
    /// answers in one value, state records first, where a table read stops at 1,000 rows.
    static func kovaRequest(south: Double, west: Double, north: Double, east: Double, limit: Int) -> URLRequest? {
        guard let base = SupabaseBackend.configuredProjectURL, let anonKey = SupabaseBackend.configuredAnonKey,
              let url = SupabaseBackend.restURL("rpc/speed_limits_in_box", base: base),
              let body = try? JSONSerialization.data(withJSONObject: [
                "p_south": south, "p_west": west, "p_north": north, "p_east": east, "p_max": limit,
              ]) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        SupabaseBackend.applyPublicKey(anonKey, to: &request)
        return request
    }

    private struct KovaRow: Decodable {
        let mph: Int
        /// [[longitude, latitude], ...]
        let path: [[Double]]
        /// False for county and city street records, which estimate the posted limit. Missing
        /// means a state record.
        let authoritative: Bool?
    }

    /// Turns the table's rows into roads. Separate from the network call so it can be tested
    /// against a saved reply. Returns nil when the reply isn't the table's shape at all.
    nonisolated static func parseKovaRows(_ data: Data) -> (segments: [RoadSegment], rows: Int)? {
        guard let rows = try? JSONDecoder().decode([KovaRow].self, from: data) else { return nil }
        let segments = rows.compactMap { row -> RoadSegment? in
            let line = row.path.filter { $0.count >= 2 }
            guard postedSpeeds.contains(Double(row.mph)), line.count > 1,
                  let road = onTheGlobe(line.map { CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) })
            else { return nil }
            return RoadSegment(
                coordinates: road,
                kph: Int((Double(row.mph) * 1.60934).rounded()),
                isAuthoritative: row.authoritative ?? true
            )
        }
        return (segments, rows.count)
    }

    /// The state's own posted limits for the box the route runs through, from our database.
    private func kovaSegments(coveringTiles tiles: [String]) async -> Answer {
        let boxes = tiles.compactMap(Self.bounds(forTile:))
            .filter { $0.corners.contains(where: ServiceRegion.hasKovaSpeedLimits) }
        guard let first = boxes.first else { return .nothingToAsk }
        var south = first.south, north = first.north, west = first.west, east = first.east
        for box in boxes {
            south = min(south, box.south); north = max(north, box.north)
            west = min(west, box.west); east = max(east, box.east)
        }
        let pad = 0.002
        guard let request = Self.kovaRequest(south: south - pad, west: west - pad, north: north + pad,
                                             east: east + pad, limit: Self.kovaRowCap) else { return .nothingToAsk }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  !Task.isCancelled else { return .failed }
            // Up to the row cap of state records with their paths: decoded off the main actor.
            let parsed = try await Self.decodedOffMain { Self.parseKovaRows(data) }
            guard !Task.isCancelled, let parsed else { return .failed }
            // A reply sitting on the row cap is a prefix, not an answer.
            return Answer(segments: parsed.segments, isComplete: parsed.rows < Self.kovaRowCap)
        } catch {
            return .failed
        }
    }

    /// The single-point version, for driving with no route. The state draws one line down the
    /// middle of a road, so a wide highway's line can be a few lanes from the car: 40m, where
    /// the route table uses 25.
    private func kovaSpeedLimit(around coordinate: CLLocationCoordinate2D) async -> Lookup {
        let pad = 0.0006
        guard let request = Self.kovaRequest(
            south: coordinate.latitude - pad, west: coordinate.longitude - pad,
            north: coordinate.latitude + pad, east: coordinate.longitude + pad, limit: 200) else { return .noData }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  !Task.isCancelled, let parsed = Self.parseKovaRows(data) else { return .failed }
            let near = parsed.segments
                .map { (distance: Self.distance(from: coordinate, to: $0.coordinates), kph: $0.kph, sure: $0.isAuthoritative) }
                .filter { $0.distance <= 40 }
            // The state's record for a road beats a county's estimate of the street beside it.
            let nearest = near.filter(\.sure).min { $0.distance < $1.distance } ?? near.min { $0.distance < $1.distance }
            return nearest.map { .found($0.kph) } ?? .noData
        } catch {
            return .failed
        }
    }

    // MARK: Geometry

    /// Metres from a point to a line, measured to the line rather than to its vertices.
    static func distance(from coordinate: CLLocationCoordinate2D, to line: [CLLocationCoordinate2D]) -> Double {
        guard line.count > 1 else {
            return line.first.map { Self.metres(from: coordinate, to: $0) } ?? .greatestFiniteMagnitude
        }
        let point = MKMapPoint(coordinate)
        var best = Double.greatestFiniteMagnitude
        var previous = MKMapPoint(line[0])
        for next in line.dropFirst().map(MKMapPoint.init) {
            let dx = next.x - previous.x
            let dy = next.y - previous.y
            let lengthSquared = dx * dx + dy * dy
            var t = 0.0
            if lengthSquared > 0 {
                t = ((point.x - previous.x) * dx + (point.y - previous.y) * dy) / lengthSquared
                t = min(max(t, 0), 1)
            }
            let projected = MKMapPoint(x: previous.x + dx * t, y: previous.y + dy * t)
            best = min(best, point.distance(to: projected))
            previous = next
        }
        return best
    }

    private static func metres(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        MKMapPoint(a).distance(to: MKMapPoint(b))
    }

    private struct GeometryResponse: Decodable {
        let elements: [Element]
        struct Element: Decodable {
            let tags: [String: String]?
            let geometry: [Point]?
            struct Point: Decodable {
                let lat: Double
                let lon: Double
            }
        }
    }

    /// Socrata hands back GeoJSON where each street is a LineString or a MultiLineString; both
    /// shapes are flattened to plain lists of lines here.
    private struct GeoJSONCollection: Decodable {
        let features: [Feature]

        struct Feature: Decodable {
            let properties: Properties
            let geometry: Geometry

            struct Properties: Decodable {
                let postvz_sl: String?
            }

            struct Geometry: Decodable {
                let type: String
                let coordinates: Coordinates

                var lineStrings: [[[Double]]] {
                    switch (type, coordinates) {
                    case ("LineString", .line(let line)): [line]
                    case ("MultiLineString", .multiLine(let lines)): lines
                    default: []
                    }
                }

                enum Coordinates: Decodable {
                    case line([[Double]])
                    case multiLine([[[Double]]])

                    init(from decoder: Decoder) throws {
                        let container = try decoder.singleValueContainer()
                        if let multi = try? container.decode([[[Double]]].self) {
                            self = .multiLine(multi)
                        } else {
                            self = .line(try container.decode([[Double]].self))
                        }
                    }
                }
            }
        }
    }

    /// Whether a source answered, so a network failure can leave the previous reading alone
    /// instead of blinking the sign off mid-drive, while a genuine "no data here" clears it.
    private enum Lookup {
        case found(Int)
        case noData
        case failed
    }

    private func fetch(around coordinate: CLLocationCoordinate2D, askedAt: Double, askedTime: Date, generation: Int) async {
        // NYC DOT is authoritative and complete inside the city — including the residential
        // streets OSM leaves untagged — and it answers far faster than Overpass, so it goes
        // first when in range. OSM is the worldwide source everywhere else.
        var results: [Lookup] = []

        if Self.isWithinNYC(coordinate) {
            let city = await nycSpeedLimit(around: coordinate)
            if case .found(let kph) = city {
                accept(kph, askedAt: askedAt, askedTime: askedTime, generation: generation, source: "nyc")
                return
            }
            results.append(city)
        }

        // Florida: the state's own record, from our database, ahead of the shared OSM server.
        if ServiceRegion.hasKovaSpeedLimits(coordinate) {
            let state = await kovaSpeedLimit(around: coordinate)
            if case .found(let kph) = state {
                accept(kph, askedAt: askedAt, askedTime: askedTime, generation: generation, source: "kova")
                return
            }
            // A miss here only means the road isn't a state road; OSM still gets its say, and
            // must be the one to clear the sign.
            if case .failed = state { results.append(state) }
        }

        let osm = await openStreetMapSpeedLimit(around: coordinate)
        if case .found(let kph) = osm {
            accept(kph, askedAt: askedAt, askedTime: askedTime, generation: generation, source: "osm")
            return
        }
        results.append(osm)

        // Only clear once a source actually told us there's nothing here.
        if results.contains(where: { if case .noData = $0 { return true } else { return false } }) {
            accept(nil, askedAt: askedAt, askedTime: askedTime, generation: generation, source: "none")
        }
    }

    /// The road under the car among nearby tagged ways: the nearest one, and only where two are
    /// equally near (an intersection, or one road drawn twice) the higher-class road.
    nonisolated static func pickLiveRoad(_ candidates: [(distance: Double, rank: Int, kph: Int)]) -> (distance: Double, rank: Int, kph: Int)? {
        guard let nearest = candidates.map(\.distance).min() else { return nil }
        return candidates.filter { $0.distance - nearest <= sameRoadMetres }.max { $0.rank < $1.rank }
    }

    private func openStreetMapSpeedLimit(around coordinate: CLLocationCoordinate2D) async -> Lookup {
        // 25m radius keeps this to the road actually being driven rather than pulling in the
        // cross street at an intersection.
        let query = """
        [out:json][timeout:10];way(around:25,\(coordinate.latitude),\(coordinate.longitude))["maxspeed"];out tags geom 10;
        """
        guard let url = URL(string: "https://overpass-api.de/api/interpreter") else { return .failed }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
            .data(using: .utf8)

        do {
            let (data, response) = try await session.data(for: request)
            // Overpass is a busy shared endpoint and answers 429/504 under load. That's a failure
            // to consult it, not evidence the road is untagged — previously this returned early
            // and skipped the city source entirely.
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .failed
            }
            guard !Task.isCancelled else { return .failed }
            let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)

            let candidates = decoded.elements.compactMap { element -> (distance: Double, rank: Int, kph: Int)? in
                guard let raw = element.tags?["maxspeed"], let kph = Self.parseMaxspeed(raw),
                      let geometry = element.geometry, !geometry.isEmpty,
                      let line = Self.onTheGlobe(geometry.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) })
                else { return nil }
                return (Self.distance(from: coordinate, to: line), Self.roadRank(element.tags?["highway"]), kph)
            }
            let best = Self.pickLiveRoad(candidates)

            return best.map { .found($0.kph) } ?? .noData
        } catch {
            return .failed
        }
    }

    /// NYC DOT posts limits per street centreline segment. A 20 m circle reaches the centreline
    /// from a matched position on the road without taking in the next street over (60 m did,
    /// and the lowest limit among them could be another street's).
    private func nycSpeedLimit(around coordinate: CLLocationCoordinate2D) async -> Lookup {
        var components = URLComponents(string: "https://data.cityofnewyork.us/resource/5mad-ntua.json")
        components?.queryItems = [
            URLQueryItem(name: "$where", value: "within_circle(the_geom, \(coordinate.latitude), \(coordinate.longitude), 20)"),
            URLQueryItem(name: "$select", value: "postvz_sl"),
            URLQueryItem(name: "$limit", value: "5")
        ]
        guard let url = components?.url else { return .failed }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .failed
            }
            guard !Task.isCancelled else { return .failed }
            let rows = try JSONDecoder().decode([NYCSpeedLimitRow].self, from: data)
            // Lowest posted limit among overlapping segments is the safe one to show.
            let mph = rows.compactMap { Int($0.postvz_sl ?? "") }.filter { Self.postedSpeeds.contains(Double($0)) }.min()
            guard let mph else { return .noData }
            return .found(Int((Double(mph) * 1.60934).rounded()))
        } catch {
            return .failed
        }
    }

    /// Rough bounding box covering the five boroughs.
    nonisolated static func isWithinNYC(_ coordinate: CLLocationCoordinate2D) -> Bool {
        ServiceRegion.isWithinNYC(coordinate)
    }

    private struct NYCSpeedLimitRow: Decodable {
        let postvz_sl: String?
    }

    /// A number a speed sign could carry, in either unit. Anything else is a typo in the data
    /// (a missing separator, "25252525252525252525"): shown, it was nonsense, and big enough it
    /// crashed the app on the way to km/h.
    nonisolated static let postedSpeeds: ClosedRange<Double> = 1...400

    /// OSM stores this as a free-text tag: "50" (implicitly km/h), "25 mph", "30 knots", or
    /// country presets like "US:urban" that carry no number at all. Only the forms with a real
    /// number are used; anything else is treated as unknown rather than guessed at.
    nonisolated static func parseMaxspeed(_ raw: String) -> Int? {
        let value = raw.trimmingCharacters(in: .whitespaces).lowercased()
        let number = value.prefix { $0.isNumber }
        guard let magnitude = Int(number), postedSpeeds.contains(Double(magnitude)) else { return nil }
        if value.contains("mph") {
            return Int((Double(magnitude) * 1.60934).rounded())
        }
        if value.contains("knot") { return nil }
        return magnitude  // OSM's default unit is km/h.
    }

    /// Rough OSM highway-classification ordering, biggest road first.
    private static func roadRank(_ highway: String?) -> Int {
        switch highway {
        case "motorway", "motorway_link": 6
        case "trunk", "trunk_link": 5
        case "primary", "primary_link": 4
        case "secondary", "secondary_link": 3
        case "tertiary", "tertiary_link": 2
        case "residential", "unclassified", "living_street": 1
        default: 0
        }
    }

    private struct OverpassResponse: Decodable {
        let elements: [Element]
        struct Element: Decodable {
            let tags: [String: String]?
            let geometry: [Point]?
            struct Point: Decodable { let lat: Double; let lon: Double }
        }
    }
}
