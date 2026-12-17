import CoreLocation
import Foundation
import Observation

/// Apple's place search for the street you're looking at, anywhere, once the map is close
/// enough to read storefronts (up to ~50 places a square): the shops and services the base
/// map's own labels leave out, drawn among them where they fit.
///
/// Listed venues (malls, airports, parks) are handled by `IndoorViewModel`, which searches the
/// whole venue at once. This is everywhere else, a small square at a time.
@MainActor
@Observable
final class StreetPlacesViewModel {
    /// Close enough that a block fills the screen. Further out there are more places than
    /// labels would fit, and the base map's selection reads better.
    nonisolated static let maxCameraDistance = 450.0
    /// About 330 m a side: one search (which returns at most ~50 places) covers a square.
    nonisolated static let cellSize = 0.003
    /// MapKit allows an app roughly 50 searches a minute, and search and routing need theirs:
    /// the ground on screen goes at this pace, the squares round it (off screen) at the slower,
    /// so a fresh block in Midtown never takes more than about half the allowance for long.
    nonisolated static let minimumGap: TimeInterval = 1.2
    nonisolated static let offScreenGap: TimeInterval = 2.5
    nonisolated static let cellLimit = 40

    struct Cell: Hashable {
        let row: Int
        let column: Int

        init(row: Int, column: Int) { self.row = row; self.column = column }

        init(_ coordinate: CLLocationCoordinate2D) {
            row = Int((coordinate.latitude / StreetPlacesViewModel.cellSize).rounded(.down))
            column = Int((coordinate.longitude / StreetPlacesViewModel.cellSize).rounded(.down))
        }

        var center: CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: (Double(row) + 0.5) * StreetPlacesViewModel.cellSize,
                                   longitude: (Double(column) + 0.5) * StreetPlacesViewModel.cellSize)
        }

        /// This square and the eight around it.
        var block: [Cell] {
            (-1...1).flatMap { dr in (-1...1).map { dc in Cell(row: row + dr, column: column + dc) } }
        }
    }

    private(set) var places: [IndoorPOI] = [] {
        didSet { refreshFillIns() }
    }
    /// What's drawn: the `places` the base map isn't naming (`StreetPlaceStyle.fillIns`), on
    /// ground whose labels have been read close enough in (`covered`).
    private(set) var fillIns: [IndoorPOI] = [] {
        didSet { fillInsRevision += 1 }
    }
    /// A base-map label, and the latest read that saw it.
    struct Sighting {
        let label: StreetPlaceStyle.BaseLabel
        let read: StreetPlaceStyle.Coverage
    }

    /// Every base-map label seen, by square, with the read that saw it. Each read replaces what
    /// earlier reads drawn the same way saw on the ground it read over; elsewhere a sighting
    /// counts while its read still speaks for the map (`Coverage.speaks(for:)`).
    @ObservationIgnored private var seen: [Cell: [String: Sighting]] = [:]
    /// The latest stretches of map whose labels were read, newest last.
    @ObservationIgnored private var covered: [StreetPlaceStyle.Coverage] = []
    /// The latest read, even one that failed: what the others are measured against.
    @ObservationIgnored private var latest: StreetPlaceStyle.Coverage?
    @ObservationIgnored private var stoppedAt: TimeInterval = 0
    /// Put away while the map is turned or tilted past what the latest read speaks for; back
    /// with the next read.
    private(set) var fillInsSuspended = false

    func setFillInsSuspended(_ suspended: Bool) {
        if fillInsSuspended != suspended { fillInsSuspended = suspended }
    }

    /// The zooms the fill-ins may show at: from a level out (Standard names fewer places there)
    /// but never past the street search's reach, to a quarter level in (it names more). The
    /// layer draws only inside it, so a pinch past it hides them at once, natively, until the
    /// map settles and is read again.
    private(set) var zoomBand: ClosedRange<Double> = 0...24
    nonisolated static let coverageLimit = 24
    @ObservationIgnored private var fillInsRevision = 0
    /// How many times `layerContent` has built the layer, for tests.
    @ObservationIgnored private(set) var layerBuilds = 0
    @ObservationIgnored private var layerMemo: (revision: Int, dark: Bool, content: StreetPlaceLayers.Content)?

    /// The base map's own place labels on screen, read each time the map settles, and the
    /// ground they were read over. Its names come first; the street search only adds what it
    /// lacks, and only on ground already read, so a pan never names a shop twice. A read that
    /// failed comes with no corners: it holds no ground, but still says how the map is drawn.
    func baseMapPlacesChanged(_ labels: [StreetPlaceStyle.BaseLabel], over area: StreetPlaceStyle.Coverage) {
        // Stopped, or sent before the last stop: a read from before says nothing about the
        // street to come.
        guard shown != nil, area.readAt > stoppedAt else { return }
        // Back from a turn or tilt only with ground that vouches: not after a failed read, nor
        // one tilted past where any ground is held.
        if area.corners.count >= 3 { setFillInsSuspended(false) }
        if area.style != latest?.style {
            // Another mode draws another set of places: what the last one showed says nothing.
            seen = [:]
            covered = []
        }
        latest = area
        // Zooming out Standard names fewer places, so the fill-ins can stay; zooming in it names
        // more, so past a quarter level they wait for the next read.
        let band = min(max(area.zoom - 1, area.reachZoom), area.zoom)...(area.zoom + 0.25)
        if zoomBand != band { zoomBand = band }
        // What this read saw replaces what an earlier read drawn the same way saw on the same
        // ground (all of it read, not just the part vouching for fill-ins): a label Standard has
        // since dropped no longer names its shop.
        if area.viewed.count >= 3 {
            let drawn = fillInsPlacedFirst ? fillIns.map(\.coordinate) : []
            for cell in Array(seen.keys) {
                seen[cell] = seen[cell]?.filter { entry in
                    let sighting = entry.value
                    // A landmark is only retired by a read that read the landmarks; and where
                    // fill-ins are placed first, not while one is drawn close enough to have
                    // crowded the label out (it's still Standard's shop, not a gap).
                    let retired = sighting.read.speaks(for: area) && area.viewed(sighting.label.coordinate)
                        && (!sighting.label.isLandmark || area.landmarksRead)
                        && !(fillInsPlacedFirst && crowded(sighting.label.coordinate, at: area, near: drawn))
                    return !retired
                }
            }
        }
        for label in labels {
            guard let key = StreetPlaceStyle.labelKey(label) else { continue }
            seen[Cell(label.coordinate), default: [:]][key] = Sighting(label: label, read: area)
        }
        covered.removeAll { $0 == area }
        if area.corners.count >= 3 { covered.append(area) }
        if covered.count > Self.coverageLimit { covered.removeFirst(covered.count - Self.coverageLimit) }
        // Labels go with their square: forgotten when the search forgets it, and any seen
        // outside the searched squares once there are many.
        if seen.count > Self.cellLimit {
            let around = Set(shown.map(Self.surroundings) ?? [])
            // Unsearched squares (a tilted view's far field): no place there leans on them.
            forget(seen.keys.filter { cells[$0] == nil && !around.contains($0) }, withReads: false)
        }
        refreshFillIns()
        // New ground on screen may bring a full neighbour's quarter searches into reach.
        if let shown { fill(around: shown) }
    }

    /// Whether a fill-in now drawn sits close enough to this spot to have pushed a label there out:
    /// within about 60 pt at the read's zoom.
    private func crowded(_ spot: CLLocationCoordinate2D, at area: StreetPlaceStyle.Coverage,
                         near drawn: [CLLocationCoordinate2D]) -> Bool {
        // Flat-earth metres: plenty at 60 pt, and no allocation per pair (a dense block checks
        // hundreds of labels against hundreds of fill-ins at every read).
        let lonScale = 111_320 * cos(spot.latitude * .pi / 180)
        let reach = 60 * lonScale / (512 * pow(2, area.zoom)) * 360
        let reachSquared = reach * reach
        return drawn.contains { other in
            let dy = (other.latitude - spot.latitude) * 111_320
            let dx = (other.longitude - spot.longitude) * lonScale
            return dx * dx + dy * dy <= reachSquared
        }
    }

    /// Drops what was seen in these squares and, for a searched square the search forgets,
    /// every read that could have leant on it (any whose ground comes within matching distance):
    /// a read whose labels are gone would vouch for ground with nothing to compare against, and
    /// let twins in when the square's places come back from the disk cache.
    private func forget(_ gone: [Cell], withReads: Bool) {
        guard !gone.isEmpty else { return }
        for cell in gone { seen[cell] = nil }
        if withReads { covered.removeAll { area in gone.contains { Self.overlaps(area, $0) } } }
    }

    /// Whether a read's ground comes within matching distance of a square.
    nonisolated static func overlaps(_ area: StreetPlaceStyle.Coverage, _ cell: Cell) -> Bool {
        let margin = StreetPlaceStyle.matchRadius / 111_320
        let south = Double(cell.row) * cellSize, west = Double(cell.column) * cellSize
        let stretch = margin / max(cos(cell.center.latitude * .pi / 180), 0.1)
        return area.meets(south: south - margin, west: west - stretch,
                          north: south + cellSize + margin, east: west + cellSize + stretch)
    }
    /// The squares whose labels can name a place in `cell.block`: the block and one more ring,
    /// so a shop on the block's edge meets the label just across it.
    private static func surroundings(_ cell: Cell) -> [Cell] {
        (-2...2).flatMap { dr in (-2...2).map { dc in Cell(row: cell.row + dr, column: cell.column + dc) } }
    }

    private func refreshFillIns() {
        // Tilted past where any ground vouches (`MapboxBaseMapQuery.maxHeldPitch`), nothing is
        // drawn, whatever earlier reads within the tilt band said.
        guard !places.isEmpty, let latest, let shown, latest.pitch <= MapboxBaseMapQuery.maxHeldPitch else {
            if !fillIns.isEmpty { fillIns = [] }
            return
        }
        let counted = covered.filter { $0.speaks(for: latest) }
        guard !counted.isEmpty else {
            if !fillIns.isEmpty { fillIns = [] }
            return
        }
        // Every loaded place is matched first, so a label pairs with its own shop even where
        // that shop's ground hasn't been read; only then is what's left limited to read ground.
        let base = Self.surroundings(shown).flatMap { cell in
            (seen[cell].map { Array($0.values) } ?? []).filter { $0.read.speaks(for: latest) }.map(\.label)
        }
        let next = StreetPlaceStyle.fillIns(places, baseMap: base)
            .filter { poi in counted.contains { $0.contains(poi.coordinate) } }
            // Landmark icons not read this time: a museum or library may be named there already.
            .filter { latest.landmarksRead || !StreetPlaceStyle.isLandmarkLike(hint: $0.hint) }
        // By content, not id alone: a place back from a fresh search may have moved or been renamed.
        if Set(next.map(Self.drawnKey)) != Set(fillIns.map(Self.drawnKey)) { fillIns = next }
    }

    private nonisolated static func drawnKey(_ poi: IndoorPOI) -> String {
        "\(poi.id)|\(poi.name)|\(poi.coordinate.latitude)|\(poi.coordinate.longitude)|\(poi.hint ?? "")"
    }

    /// The fill-ins as the map layer draws them, built again only when they or the map's light
    /// change: the map screen's body runs on every camera move.
    func layerContent(dark: Bool) -> StreetPlaceLayers.Content {
        // Read on every call, memo or not, so the screen is always watching for new fill-ins.
        _ = fillIns
        // Put away: the features go, the disc images stay (no churn on every turn).
        if fillInsSuspended {
            return StreetPlaceLayers.Content(features: [], images: layerMemo?.content.images ?? [], isDark: dark)
        }
        if let memo = layerMemo, memo.revision == fillInsRevision, memo.dark == dark { return memo.content }
        let content = StreetPlaceLayers.content(fillIns, isDark: dark)
        layerMemo = (fillInsRevision, dark, content)
        layerBuilds += 1
        return content
    }

    /// One search: a whole square, or a quarter of one whose whole-square search came back full.
    struct Job: Hashable {
        let cell: Cell
        let quarter: Int?

        var center: CLLocationCoordinate2D {
            guard let quarter else { return cell.center }
            let step = StreetPlacesViewModel.cellSize / 4
            return CLLocationCoordinate2D(latitude: cell.center.latitude + (quarter < 2 ? step : -step),
                                          longitude: cell.center.longitude + (quarter % 2 == 0 ? -step : step))
        }

        var radius: Double { quarter == nil ? StreetPlacesViewModel.searchRadius : StreetPlacesViewModel.searchRadius / 2 }
        var cacheKey: String { "\(cell.row),\(cell.column)" + (quarter.map { ",q\($0)" } ?? "") }
    }

    /// A search with this many answers or more hit MapKit's cap (about 50): there's more in the
    /// square than it said, so its quarters are searched too.
    nonisolated static let saturation = 45

    @ObservationIgnored private var cells: [Cell: [IndoorPOI]] = [:]
    /// Quarters still to search in squares that came back full.
    @ObservationIgnored private var quarters: [Cell: Set<Int>] = [:]
    /// Searches that failed, and when each may be tried again.
    @ObservationIgnored private var failures: [Job: (count: Int, retryAt: Date)] = [:]
    /// Searches not on disk that must wait their turn (pacing, pause, budget), and until when:
    /// skipped meanwhile, so squares on disk behind them draw at once.
    @ObservationIgnored private var deferred: [Job: Date] = [:]
    /// Searches that came back empty, and when that answer goes stale: a square (or quarter)
    /// held in memory is searched again then, as it would be once off disk.
    @ObservationIgnored private var emptyUntil: [Job: Date] = [:]
    private let emptyLifetime: TimeInterval
    /// After a failed search, no street search at all until then: a refusal is usually the
    /// whole allowance spent (or no network), not one square's.
    @ObservationIgnored private var pausedUntil = Date.distantPast
    @ObservationIgnored private var failuresInARow = 0
    /// When each recent real search was made (not disk hits), for `budget`.
    @ObservationIgnored private var searchTimes: [Date] = []
    /// At most this many street searches in any `window` seconds, so search and routing keep
    /// the rest of MapKit's ~50 a minute.
    private let budget: (count: Int, window: TimeInterval)
    @ObservationIgnored private var order: [Cell] = []
    @ObservationIgnored private var loading: Set<Job> = []
    @ObservationIgnored private var lastRequest = Date.distantPast
    @ObservationIgnored private var shown: Cell?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var retryDeadline: Date?
    private let search: @Sendable (CLLocationCoordinate2D, Double) async -> [IndoorPOI]?
    private let cache: DiskCache<[SavedPlace]>?
    private let gaps: (onScreen: TimeInterval, offScreen: TimeInterval)
    private let fillInsPlacedFirst: Bool
    /// Squares a search found empty: kept a day, not two weeks, in case "nothing here" was a
    /// bad moment rather than a park.
    /// Holds when each empty answer goes stale, so a square read back from disk keeps the
    /// expiry it was given rather than starting a fresh day.
    private let emptyCache: DiskCache<Date>?
    static let sharedEmptyCache = DiskCache<Date>(name: "street-places-empty-until", ttl: 24 * 3600, persistent: false, accountBound: true)

    /// A place as kept in memory for this launch (Apple's places are never written to disk).
    struct SavedPlace: Codable, Sendable {
        let id: String
        let name: String
        let category: String
        let latitude: Double
        let longitude: Double
        let hint: String?

        init(_ poi: IndoorPOI) {
            id = poi.id; name = poi.name; category = poi.category.rawValue
            latitude = poi.coordinate.latitude; longitude = poi.coordinate.longitude; hint = poi.hint
        }

        var poi: IndoorPOI {
            IndoorPOI(id: id, name: name, category: IndoorPOI.Category(rawValue: category) ?? .other, level: nil,
                      coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude), hint: hint)
        }
    }

    /// Apple's MapKit places may not be stored: memory only, for this launch (the old file is deleted).
    static let sharedCache = DiskCache<[SavedPlace]>(name: "street-places", ttl: 14 * 24 * 3600, persistent: false, accountBound: true)

    /// Tests pass their own `search` (nil for a failed search) and get no disk cache unless
    /// they ask for one.
    init(search: (@Sendable (CLLocationCoordinate2D, Double) async -> [IndoorPOI]?)? = nil,
         cache: DiskCache<[SavedPlace]>? = nil,
         gaps: (onScreen: TimeInterval, offScreen: TimeInterval) = (minimumGap, offScreenGap),
         budget: (count: Int, window: TimeInterval) = (24, 60),
         fillInsPlacedFirst: Bool = StreetPlaceLayers.fillInsPlacedFirst,
         emptyCache: DiskCache<Date>? = nil,
         emptyLifetime: TimeInterval = 24 * 3600) {
        self.emptyLifetime = emptyLifetime
        self.gaps = gaps
        self.fillInsPlacedFirst = fillInsPlacedFirst
        self.emptyCache = emptyCache ?? (search == nil ? Self.sharedEmptyCache : nil)
        self.budget = budget
        self.search = search ?? { await AppleIndoorPlacesService.places(around: $0, radius: $1) }
        self.cache = cache ?? (search == nil ? Self.sharedCache : nil)
    }

    private var loadGeneration = 0

    /// Street places are off (or the map too far out): nothing is searched or drawn, and what the
    /// map showed before (a route, a venue, further out) says nothing about the street when it
    /// comes back, so it's read afresh. Reads still arriving from before are ignored.
    func stop() {
        loadGeneration += 1
        loading.removeAll()
        stoppedAt = ProcessInfo.processInfo.systemUptime
        shown = nil
        retry?.cancel()
        retry = nil
        retryDeadline = nil
        latest = nil
        covered = []
        seen = [:]
        if !places.isEmpty { places = [] }
        if !fillIns.isEmpty { fillIns = [] }
        setFillInsSuspended(false)
    }

    /// Call on every camera change. `enabled` is false in a venue, on a route, on a trip, or
    /// on a map mode that has no place labels.
    func cameraChanged(center: CLLocationCoordinate2D, distance: Double, enabled: Bool) {
        guard enabled, distance <= Self.maxCameraDistance else {
            stop()
            return
        }
        let cell = Cell(center)
        if cell != shown {
            shown = cell
            // A new view: what's wanted is chosen afresh (a deferred search is only skipped
            // until its time, so clearing just lets it ask again).
            deferred = [:]
            publish(around: cell)
        }
        fill(around: cell)
    }

    /// Loads the square under the map first (and its quarters, if it came back full), then its
    /// neighbours one at a time as the allowance permits, so a map left standing still fills in
    /// to its edges. A failed search waits its turn to be tried again.
    private func fill(around cell: Cell) {
        guard loading.isEmpty else { return }
        let now = Date()
        // Empty answers gone stale are asked again.
        for (job, until) in emptyUntil where until <= now {
            emptyUntil[job] = nil
            if let quarter = job.quarter {
                if cells[job.cell] != nil { quarters[job.cell, default: []].insert(quarter) }
            } else if cells[job.cell]?.isEmpty == true {
                cells[job.cell] = nil
                order.removeAll { $0 == job.cell }
            }
        }
        let latest = self.latest
        let (next, soonest) = Self.nextJob(around: cell, done: { self.cells[$0] != nil },
                                           quarters: { self.quarters[$0] ?? [] },
                                           onScreen: { other in latest.map { Self.overlaps($0, other) } ?? false },
                                           retryAt: { job in
                                               [self.failures[job]?.retryAt, self.deferred[job]].compactMap { $0 }.max()
                                           }, now: now)
        // Started at once: a square on disk costs no search and draws straight away; only a
        // real search waits its turn (`load`).
        if let next {
            let visible = next.cell == cell || (latest.map { Self.overlaps($0, next.cell) } ?? false)
            load(next, gap: visible ? gaps.onScreen : gaps.offScreen)
            return
        }
        if let soonest { wake(at: soonest) }
    }

    /// Looks for work again at `deadline`. One wake-up at a time, but an earlier one replaces a
    /// later: a long backoff left behind on the last street mustn't hold up the next search here.
    private func wake(at deadline: Date) {
        let deadline = max(deadline, Date().addingTimeInterval(0.05))
        if retry != nil, let pending = retryDeadline, pending <= deadline { return }
        retry?.cancel()
        retryDeadline = deadline
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(deadline.timeIntervalSinceNow))
            guard let self, !Task.isCancelled else { return }
            self.retry = nil
            self.retryDeadline = nil
            if let shown = self.shown { self.fill(around: shown) }
        }
    }

    /// What to search next around `cell`: the square under the map, its quarters, then the
    /// squares round it, then the quarters of those still on screen (one off screen gets its
    /// whole-square search only: quarters there would spend the allowance on ground nobody sees);
    /// skipping searches that failed until they may be tried again (and saying when the soonest
    /// of those is).
    nonisolated static func nextJob(around cell: Cell, done: (Cell) -> Bool, quarters: (Cell) -> Set<Int>,
                                    onScreen: (Cell) -> Bool = { _ in true },
                                    retryAt: (Job) -> Date?, now: Date) -> (job: Job?, soonest: Date?) {
        var soonest: Date?
        func ready(_ job: Job) -> Bool {
            guard let at = retryAt(job), at > now else { return true }
            soonest = min(soonest ?? at, at)
            return false
        }
        let around = cell.block.filter { $0 != cell }
        var jobs: [Job] = done(cell) ? [] : [Job(cell: cell, quarter: nil)]
        jobs += quarters(cell).sorted().map { Job(cell: cell, quarter: $0) }
        jobs += around.filter { !done($0) }.map { Job(cell: $0, quarter: nil) }
        jobs += around.filter(onScreen).flatMap { other in quarters(other).sorted().map { Job(cell: other, quarter: $0) } }
        return (jobs.first(where: ready), soonest)
    }

    private func publish(around cell: Cell) {
        // The squares round the map are the most recently used.
        let block = Set(cell.block)
        order = order.filter { !block.contains($0) } + order.filter { block.contains($0) }
        let all = Self.merged(cell.block.flatMap { cells[$0] ?? [] })
        // By content, not id alone; and the same places from a new square still meet a new set
        // of labels around it.
        if all.map(Self.drawnKey) != places.map(Self.drawnKey) { places = all } else { refreshFillIns() }
    }

    /// Neighbouring searches overlap, and the same shop comes back from both (the same id, or
    /// the same name a few metres apart): one label for it. Two branches of one name further
    /// apart than that both stay, for the base map to match one by one.
    nonisolated static func merged(_ found: [IndoorPOI]) -> [IndoorPOI] {
        var kept: [IndoorPOI] = []
        var ids = Set<String>()
        var byName: [String: [CLLocation]] = [:]
        for poi in found {
            guard ids.insert(poi.id).inserted else { continue }
            let name = StreetPlaceStyle.normalized(poi.name)
            let here = CLLocation(latitude: poi.coordinate.latitude, longitude: poi.coordinate.longitude)
            if byName[name, default: []].contains(where: { $0.distance(from: here) < 15 }) { continue }
            byName[name, default: []].append(here)
            kept.append(poi)
        }
        return kept
    }

    private func load(_ job: Job, gap: TimeInterval) {
        loading.insert(job)
        let generation = loadGeneration
        let started = AccountSession.generation
        Task {
            defer {
                if generation == loadGeneration, started != AccountSession.generation {
                    loading.remove(job)
                }
            }
            let cell = job.cell
            let found: [IndoorPOI]?
            if let saved = await cache?.value(forKey: job.cacheKey) {
                // A street's shops change over months. A square already looked at costs no
                // search, so it draws at once and leaves the allowance for new ground.
                found = saved.map(\.poi)
            } else if let until = await emptyCache?.value(forKey: job.cacheKey), until > Date() {
                found = []
                guard generation == loadGeneration, started == AccountSession.generation else { return }
                emptyUntil[job] = until
            } else {
                guard generation == loadGeneration, started == AccountSession.generation else { return }
                // A real search: spaced from the last (closer for ground on screen), and held
                // back while searches are paused after a failure.
                searchTimes.removeAll { Date().timeIntervalSince($0) >= budget.window }
                let budgetStart = searchTimes.count >= budget.count
                    ? searchTimes[searchTimes.count - budget.count].addingTimeInterval(budget.window) : .distantPast
                let start = max(pausedUntil, lastRequest.addingTimeInterval(gap), budgetStart)
                // Not yet: the slot is given back rather than slept on, so a move to ground on
                // disk draws at once, and whatever is wanted then is chosen afresh.
                guard start <= Date(), let shown, shown.block.contains(cell) else {
                    loading.remove(job)
                    if start > Date() { deferred[job] = start }
                    if let shown { fill(around: shown) }
                    return
                }
                deferred[job] = nil
                lastRequest = Date()
                searchTimes.append(lastRequest)
                found = await search(job.center, job.radius)
                // A failed search isn't remembered; an empty square (a park, the river) is, for
                // a day, so it costs no search next time.
                if let found {
                    if found.isEmpty { await emptyCache?.store(Date().addingTimeInterval(emptyLifetime), forKey: job.cacheKey, since: started) }
                    else { await cache?.store(found.map(SavedPlace.init), forKey: job.cacheKey, since: started) }
                }
            }
            guard generation == loadGeneration, started == AccountSession.generation else { return }
            loading.remove(job)
            guard let found else {
                // Refused, offline or throttled: tried again later, backing off, rather than
                // taken for a street with nothing on it.
                let count = (failures[job]?.count ?? 0) + 1
                failures[job] = (count, Date().addingTimeInterval(min(120, 5 * pow(2, Double(count - 1)))))
                failuresInARow += 1
                pausedUntil = Date().addingTimeInterval(min(60, gaps.onScreen * 2 * pow(2, Double(failuresInARow - 1))))
                if let shown { fill(around: shown) }
                return
            }
            failures[job] = nil
            failuresInARow = 0
            if !found.isEmpty { emptyUntil[job] = nil }
            else if emptyUntil[job] == nil { emptyUntil[job] = Date().addingTimeInterval(emptyLifetime) }
            if let quarter = job.quarter {
                // The square was forgotten meanwhile: nothing to add to, but the search goes on.
                guard cells[cell] != nil else {
                    if let shown { fill(around: shown) }
                    return
                }
                cells[cell, default: []] += found
                quarters[cell]?.remove(quarter)
            } else {
                cells[cell] = found
                if found.count >= Self.saturation { quarters[cell] = [0, 1, 2, 3] }
                order.append(cell)
                // The oldest square goes, but never one round the map.
                let kept = Set(shown?.block ?? [])
                if order.count > Self.cellLimit, let index = order.firstIndex(where: { !kept.contains($0) }) {
                    let gone = order.remove(at: index)
                    cells[gone] = nil
                    quarters[gone] = nil
                    failures = failures.filter { $0.key.cell != gone }
                    emptyUntil = emptyUntil.filter { $0.key.cell != gone }
                    forget([gone], withReads: true)
                    refreshFillIns()
                }
            }
            if let shown {
                if shown.block.contains(cell) { publish(around: shown) }
                fill(around: shown)
            }
        }
    }

    /// Reaches the corners of a square from its middle.
    nonisolated static var searchRadius: Double { cellSize * 111_320 * 0.72 }
}
