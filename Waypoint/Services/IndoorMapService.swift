import CoreLocation
import Foundation
import OSLog

/// Fetches OpenStreetMap indoor geometry for the map cell you're looking at.
///
/// Cells are ~660m so panning around a terminal reuses what's already loaded, and one Overpass
/// request covers a whole building rather than one per move.
actor IndoorMapService {
    static let cellSize = 0.006

    struct Cell: Hashable {
        let row: Int
        let column: Int

        init(row: Int, column: Int) { self.row = row; self.column = column }

        init(_ coordinate: CLLocationCoordinate2D) {
            row = Int((coordinate.latitude / IndoorMapService.cellSize).rounded(.down))
            column = Int((coordinate.longitude / IndoorMapService.cellSize).rounded(.down))
        }
    }

    private var cache: [Cell: [IndoorFeature]] = [:]
    /// Cells whose loaded data answers the airport (landside) query too: a cell first loaded
    /// indoor-only, or from a CDN copy built with the older query, is fetched again once the
    /// camera turns out to be at an airport.
    private var landsideCells: Set<Cell> = []
    /// Failed attempts to add an airport's surroundings to a cell; after two, the indoor plan
    /// alone is accepted for this session rather than asking a busy Overpass on every pan.
    private var landsideFailures: [Cell: Int] = [:]
    /// After a failed upgrade, when the next may start (`retryDelay`): a pan straight after a
    /// failure doesn't ask Overpass again at once and use up the second attempt.
    private var landsideRetryAfter: [Cell: Date] = [:]

    /// What a cell's one running operation does. Every fetch of a cell goes through one, so two
    /// answers never race into memory and disk: the operation commits its winner once.
    private enum Work: Equatable {
        /// A neighbour: the CDN only (or the empty-cell recheck), and cancelled once nothing waits.
        case neighbour
        /// The empty-cell index checked against R2.
        case recheck
        /// The camera's cell: CDN, then Overpass; `landside` when it asked for the surroundings.
        case full(landside: Bool)
    }
    private struct Operation {
        let id: UUID
        let work: Work
        let task: Task<Void, Never>
        /// Everyone waiting, resumed when it finishes (or as each one is cancelled).
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        /// Set when the last waiter left: the operation is cancelled `abandonGrace` later unless
        /// someone joins meanwhile (a drag back and forth over a cell edge keeps its download).
        var idleToken: UUID?
        /// The manifest (by its save time) on hand when it started: what its decisions were made
        /// against, so its answer is recorded as checked against that list, not one that arrived
        /// while it was in flight (`decidedAgainst`).
        let manifestStamp: Date?
        /// That manifest's revision (`listRevs`).
        let manifestRev: String?
    }
    private var operations: [Cell: Operation] = [:]
    /// Every operation's task until it has finished, registered or not (an abandoned one winds
    /// down outside the registry): what `shutdown` cancels and waits for.
    private var tasks: [UUID: Task<Void, Never>] = [:]
    /// After `shutdown`: nothing new starts, and nothing still running lands.
    private var stopped = false
    /// How long an operation nobody waits for keeps running before it is cancelled.
    nonisolated(unsafe) static var abandonGrace: TimeInterval = 1

    /// A fetched cell and whether it answers the landside query.
    private struct Fetched {
        let features: [IndoorFeature]; let hasLandside: Bool; let data: Data
    }
    /// What a full fetch came to: an answer to commit, a Pages copy already landed, or nothing.
    /// `kept`: a failed refresh that keeps what's drawn, asked again at the given time.
    /// `landed`: already committed.
    private enum Outcome { case answer(Fetched), landed, kept(until: Date), nothing }
    /// Bumped each time a cell's contents change, so a neighbourhood worked out from them is
    /// known to be stale.
    private var revisions: [Cell: Int] = [:]
    private var revisionCounter = 0
    /// Where each cell was drawn from, so an upgrade or replacement can merge into the right
    /// copy. Holds the file reference or, for an unsaved copy, the answer itself.
    enum Source: Sendable { case file(URL), snapshot, data(Data) }
    private var sources: [Cell: Source] = [:]
    /// Cells answered from the empty-cell index, and when their R2 check falls due. Looked at on
    /// every visit, so a session that outlives the interval checks again.
    private var indexRecheckAt: [Cell: Date] = [:]
    /// Downloaded copies, and when they go stale. A stale copy stays drawn (the offline fallback)
    /// while a fresh one is fetched.
    private var expiresAt: [Cell: Date] = [:]
    /// A recheck, refresh or load that failed (offline, a timeout): not tried again until then.
    /// With nothing drawn, `load` returns at once meanwhile, so a drag can't re-ask every 0.3 s.
    private var retryAfter: [Cell: Date] = [:]
    /// A neighbour's CDN request that failed with nothing drawn: neither CDN is asked about the
    /// cell again until then (the camera's own load goes straight on to Overpass).
    private var cdnRetryAfter: [Cell: Date] = [:]
    /// Consecutive failures with nothing drawn, for the back-off (`backoff`).
    private var failureCounts: [Cell: Int] = [:]
    /// R2 answered 404: R2 isn't asked about these again for a while (Pages may still have it:
    /// the nightly job builds venues R2 doesn't carry).
    private var misses: [Cell: Date] = [:]
    /// Pages answered 404 too: nothing on either CDN, not asked again for `pagesMissLifetime`.
    private var pagesMisses: [Cell: Date] = [:]
    /// R2 failed, or lost to the Pages hedge: until then Pages is asked alongside R2 at once, and
    /// a neighbour takes the Pages copy without holding its slot for R2.
    private var r2SlowUntil: Date?
    /// Bumped each time R2 is marked slow. An answer clears the mark only when its request started
    /// after it: a 404 that was already under way when another cell's request failed says nothing
    /// about R2 since, so overlapping answers leave the same mark whatever order they land in.
    private var r2SlowGeneration = 0
    /// The manifest (by its save time) an empty copy was last fetched against: a manifest that
    /// lists the cell as having something asks again once per manifest, not every visit.
    private var emptyCheckedAgainst: [Cell: Date] = [:]
    /// Neighbour requests running, across every load, and those queued for a slot.
    private var neighbourRequests = 0
    private var slotQueue: [(id: UUID, operation: UUID?, resume: CheckedContinuation<Bool, Never>)] = []
    /// Cells drawn from a Pages copy while R2 is still asked: not saved yet, and dropped if R2
    /// turns out to have no such cell.
    /// Each provisional copy and the operation that drew it.
    private var provisionalOwners: [Cell: UUID?] = [:]
    private var provisionalCells: Set<Cell> { Set(provisionalOwners.keys) }
    /// The Pages copy each provisional cell draws, so it can still be saved (as a stand-in) once
    /// its own operation is gone and the next one gets no CDN answer.
    private var standIns: [Cell: Stored] = [:]
    /// The raw stand-in displaced by a temporary Pages copy, including when saving it failed.
    private var displacedStandIns: [Cell: Stored] = [:]
    /// Cells whose copy is a stand-in (Pages' copy of an R2 cell, or Overpass's raw answer while
    /// the CDN was down), or a landside upgrade of one: it keeps its CDN retry deadline rather
    /// than being stamped fresh.
    private var pagesSourced: Set<Cell> = []
    /// When the drawn copy's plan was fetched (saved in its snapshot as `fetched`; carried through
    /// a landside upgrade, which adds surroundings but not a fresher plan). How old a raw Overpass
    /// stand-in is (`planIsOld`), and what a promoted one's 14 days count from.
    private var fetchedAt: [Cell: Date] = [:]
    /// Cells whose (final) copy is Pages' because R2 didn't carry them, saved as such: once R2's
    /// list names the cell, R2's copy is fetched rather than the Pages one kept for its 14 days.
    private var pagesFinal: Set<Cell> = []
    /// The manifest a Pages-final copy was last fetched against (as `emptyCheckedAgainst`): R2's
    /// edge may 404 for a while after the list names a cell, so it is asked once per manifest.
    private var pagesCheckedAgainst: [Cell: Date] = [:]
    /// The revision of R2's list (`Manifest.rev`, new at every publish) each downloaded copy was fetched
    /// under, saved in its snapshot. Once a list of another revision names the cell, the copy is asked for
    /// again: a raw OpenStreetMap copy saved before the venue was published gives way to its plan, and a
    /// published cell that has changed is replaced, instead of either being kept for its 14 days (#199).
    private var listRevs: [Cell: String] = [:]
    /// Called with cells a refreshed manifest now answers differently, so the map asks again.
    private var retry: (@Sendable (Set<Cell>) -> Void)?
    /// Cells the manifest was asked about since it was last refreshed, and what it said.
    private var manifestAnswers: [Cell: ManifestEntry] = [:]
    /// Called whenever a cell's contents change, so the map can redraw as each one lands.
    private var changed: (@Sendable () -> Void)?
    /// R2's list of the cells it carries (`indoor/v1/index.json`): "row_column" → has anything in it.
    private var manifest: [String: Bool]?
    /// Empty cells in the manifest built without the airport query (`indoorOnly`).
    private var manifestIndoorOnly: Set<String> = []
    private var manifestSavedAt: Date?
    private var manifestRev: String?
    private var manifestReadFromDisk = false
    private var manifestFetch: Task<Void, Never>?
    private var manifestRetryAfter: Date?
    /// When each cell was last asked for, by `useCounter`: the order they are let go in.
    private var lastUsed: [Cell: Int] = [:]
    private var useCounter = 0
    /// The cells the map is showing (`keepOnScreen`): never let go.
    private var onScreen: Set<Cell> = []
    private var onScreenOrder = 0
    private var lastNeighbourhood: (key: [Cell: Int], cells: [Cell], value: IndoorViewModel.Neighbourhood)?
    private let session: URLSession

    /// How many neighbour requests run at once, for the whole service.
    static let neighbourRequestLimit = 3
    /// How long a failed recheck or refresh waits, and how long an R2 404 is believed.
    static let retryDelay: TimeInterval = 60
    static let missLifetime: TimeInterval = 10 * 60
    static let pagesMissLifetime: TimeInterval = 6 * 3600
    /// A downloaded copy is fetched again once it is this old.
    static let downloadLifetime: TimeInterval = 14 * 24 * 3600
    /// The wait after the nth consecutive failure of a cell with nothing drawn.
    static func backoff(_ failures: Int) -> TimeInterval {
        [2, 5, 20, 60][min(max(failures, 1), 4) - 1]
    }
    /// The wall clock for rechecks, refreshes and misses; tests move it.
    nonisolated(unsafe) static var now: () -> Date = Date.init

    init(session: URLSession = .shared) {
        self.session = session
    }

    func onChange(_ handler: @escaping @Sendable () -> Void) { changed = handler }
    func onRetry(_ handler: @escaping @Sendable (Set<Cell>) -> Void) { retry = handler }

    func cachedFeatures(in cells: [Cell]) -> [IndoorFeature] {
        cells.flatMap { cache[$0] ?? [] }
    }

    // MARK: Letting go

    /// Cells kept that aren't on screen: several venues' worth, so going back to one is instant.
    static let offScreenLimit = 64

    /// The cells the map is showing or about to load; the last ones may be let go from here on.
    /// Said before they are loaded. `order`: calls can arrive out of order, and an older
    /// camera's cells never replace a newer one's.
    func keepOnScreen(_ cells: Set<Cell>, order: Int) {
        guard order > onScreenOrder else { return }
        onScreenOrder = order
        // In use until now, however long ago they were loaded.
        touch(onScreen)
        touch(cells)
        onScreen = cells
        trim()
    }

    /// iOS is short of memory: only what's on screen, or being fetched, stays.
    func releaseMemory() { trim(to: 0) }

    private func touch(_ cells: some Sequence<Cell>) {
        useCounter += 1
        for cell in cells { lastUsed[cell] = useCounter }
    }

    /// Lets the longest unused cells go until `limit` are left off screen. Never one with an
    /// operation running, which is about to land in it. Called once a cell is wholly loaded, not
    /// from inside `remember`, so none goes half written.
    private func trim(to limit: Int = offScreenLimit) {
        let idle = lastUsed.filter { !onScreen.contains($0.key) && operations[$0.key] == nil }
        guard idle.count > limit else { return }
        let oldestFirst = idle.sorted { ($0.value, $0.key.row, $0.key.column) < ($1.value, $1.key.row, $1.key.column) }
        for (cell, _) in oldestFirst.prefix(idle.count - limit) { forget(cell) }
    }

    /// The one place a cell is let go, from every table at once: afterwards it is a cell never
    /// visited since launch, and loads again from the bundle or disk. A copy that couldn't be saved
    /// is asked for again, as it would be at the next launch; so is one waiting out a failure, which
    /// takes leaving the venue first, so a pan never re-asks a busy Overpass early. A table added
    /// for cells is cleared here too (`IndoorCellEvictionTests` finds any that isn't).
    private func forget(_ cell: Cell) {
        lastUsed[cell] = nil
        cache[cell] = nil
        sources[cell] = nil
        revisions[cell] = nil
        fetchedAt[cell] = nil
        expiresAt[cell] = nil
        indexRecheckAt[cell] = nil
        landsideCells.remove(cell)
        landsideFailures[cell] = nil
        landsideRetryAfter[cell] = nil
        retryAfter[cell] = nil
        cdnRetryAfter[cell] = nil
        failureCounts[cell] = nil
        misses[cell] = nil
        pagesMisses[cell] = nil
        emptyCheckedAgainst[cell] = nil
        provisionalOwners[cell] = nil
        standIns[cell] = nil
        displacedStandIns[cell] = nil
        pagesSourced.remove(cell)
        pagesFinal.remove(cell)
        pagesCheckedAgainst[cell] = nil
        listRevs[cell] = nil
        manifestAnswers[cell] = nil
        // The pictures worked out from it hold its features too.
        if lastNeighbourhood?.key[cell] != nil { lastNeighbourhood = nil }
        if lastAirport?.key[cell] != nil { lastAirport = nil }
    }

    /// The camera-independent picture of these cells (see `IndoorViewModel.Neighbourhood`), worked
    /// out here, off the main thread, and reused until one of the cells changes.
    func neighbourhood(in cells: [Cell]) -> IndoorViewModel.Neighbourhood {
        touch(cells.filter { lastUsed[$0] != nil })   // reading a cell that was never loaded holds nothing
        let key = Dictionary(cells.map { ($0, revisions[$0] ?? 0) }, uniquingKeysWith: { a, _ in a })
        if let last = lastNeighbourhood, last.cells == cells, last.key == key { return last.value }
        revisionCounter += 1
        let value = IndoorViewModel.makeNeighbourhood(from: cachedFeatures(in: cells), revision: revisionCounter)
        lastNeighbourhood = (key, cells, value)
        return value
    }

    /// The same for a whole airport (`cells(around:)`), whatever the camera is over: for its
    /// directory. Kept apart from the camera's, so neither pushes the other out.
    func airportNeighbourhood(in cells: [Cell]) -> IndoorViewModel.Neighbourhood {
        touch(cells.filter { lastUsed[$0] != nil })   // reading a cell that was never loaded holds nothing
        let key = Dictionary(cells.map { ($0, revisions[$0] ?? 0) }, uniquingKeysWith: { a, _ in a })
        if let last = lastAirport, last.key == key { return last.value }
        revisionCounter += 1
        let value = IndoorViewModel.makeNeighbourhood(from: cachedFeatures(in: cells), revision: revisionCounter)
        lastAirport = (key, value)
        return value
    }
    private var lastAirport: (key: [Cell: Int], value: IndoorViewModel.Neighbourhood)?

    /// The cells within `metres` of a point, by their box.
    nonisolated static func cells(around center: CLLocationCoordinate2D, within metres: Double) -> [Cell] {
        let lat = metres / 111_000, lon = lat / max(0.2, cos(center.latitude * .pi / 180))
        let first = Cell(.init(latitude: center.latitude - lat, longitude: center.longitude - lon))
        let last = Cell(.init(latitude: center.latitude + lat, longitude: center.longitude + lon))
        return (first.row...last.row).flatMap { row in (first.column...last.column).map { Cell(row: row, column: $0) } }
    }

    private enum Refresh { case recheck, download }

    /// What this cell's copy still owes: an R2 check of an index answer, or a fresh download of a
    /// stale copy. Nothing while a failed attempt waits out its retry delay.
    private func refreshDue(_ cell: Cell) -> Refresh? {
        let now = Self.now()
        if let retry = retryAfter[cell], now < retry { return nil }
        if let due = indexRecheckAt[cell], now >= due { return .recheck }
        if let stale = expiresAt[cell], now >= stale { return .download }
        // Drawn empty (the index's answer, or an empty download) while R2's current list says the
        // cell now has something: asked at once, not after the index's 30 days or the copy's 14.
        if cache[cell]?.isEmpty == true, manifestNowLists(cell) {
            return indexRecheckAt[cell] != nil ? .recheck : .download
        }
        // Pages' copy, taken because R2 lacked the cell, while R2's list now names it.
        if pagesFinal.contains(cell), manifestEntry(cell) == .listed, let stamp = manifestSavedAt,
           pagesCheckedAgainst[cell] != stamp {
            return .download
        }
        return listHasMovedOn(from: cell) ? .download : nil
    }

    /// Whether R2's list names the cell and has been published again since this downloaded copy was fetched.
    /// A copy that landed before the first list did (a new install) counts as fetched under it.
    private func listHasMovedOn(from cell: Cell) -> Bool {
        guard expiresAt[cell] != nil, manifestEntry(cell) == .listed, let rev = manifestRev, listRevs[cell] != rev else { return false }
        if listRevs[cell] == nil, let fetched = fetchedAt[cell], let listed = manifestSavedAt,
           listed.timeIntervalSince(fetched) < Self.firstListGrace { return false }
        return true
    }

    /// How long after a copy landed the first list may arrive and still be the one it came with.
    static let firstListGrace: TimeInterval = 5 * 60

    /// The current manifest lists the cell as having something, and no empty copy has been
    /// fetched against this manifest yet (R2's edge may still serve the old empty one for a day).
    private func manifestNowLists(_ cell: Cell) -> Bool {
        guard manifestEntry(cell) == .listed, let stamp = manifestSavedAt else { return false }
        return emptyCheckedAgainst[cell] != stamp
    }

    func hasLoaded(_ cell: Cell, includesLandside: Bool = false) -> Bool {
        // A provisional Pages copy is drawn, but its operation is still running: join it.
        cache[cell] != nil && refreshDue(cell) == nil && !provisionalCells.contains(cell)
            && (!includesLandside || landsideCells.contains(cell) || landsideFailures[cell, default: 0] >= 2)
    }

    /// Whether the code running now may change this cell: outside any operation (loading from
    /// disk), or as the cell's registered operation, not cancelled. An operation that was
    /// abandoned (the camera moved on) or shut down never lands over its replacement.
    private func owns(_ cell: Cell) -> Bool {
        guard !stopped else { return false }
        guard let operation = Self.currentOperation else { return true }
        return operations[cell]?.id == operation && !Task.isCancelled
    }

    /// A stored answer: from the empty-cell index, it is drawn now and checked against R2 when
    /// due; a saved download is drawn however old, and fetched again once stale.
    private func remember(_ stored: Stored, for cell: Cell) {
        remember(stored.features, for: cell, askedForLandside: stored.answersLandside, source: stored.source)
        if stored.fromIndex { indexRecheckAt[cell] = Self.emptyCellRecheckDate(cell) }
        expiresAt[cell] = stored.expires
        // A saved Pages stand-in keeps that origin across launches: an upgrade of it stays stale.
        if stored.provisional { pagesSourced.insert(cell) } else { pagesSourced.remove(cell) }
        if stored.fromPages, !stored.provisional { pagesFinal.insert(cell) } else { pagesFinal.remove(cell) }
        fetchedAt[cell] = stored.fetched
        listRevs[cell] = stored.listRev
    }

    private func remember(_ features: [IndoorFeature], for cell: Cell, askedForLandside: Bool, source: Source?) {
        cache[cell] = features
        sources[cell] = source
        indexRecheckAt[cell] = nil
        expiresAt[cell] = nil
        retryAfter[cell] = nil
        cdnRetryAfter[cell] = nil
        failureCounts[cell] = nil
        provisionalOwners[cell] = nil
        standIns[cell] = nil
        fetchedAt[cell] = nil
        listRevs[cell] = nil
        revisionCounter += 1
        revisions[cell] = revisionCounter
        changed?()
        // Only provenance counts: a stray parking deck in an indoor-only answer doesn't make the
        // cell complete for an airport, and an indoor-only copy replacing an index answer isn't.
        if askedForLandside { landsideCells.insert(cell) } else { landsideCells.remove(cell) }
    }

    /// The one place a fetched answer lands: saved, then drawn, so the two always match. Only by
    /// the cell's own operation (`owns`).
    /// `expires`: when it goes stale (14 days from now unless given). `retryAt`: a retry already
    /// owed that stays owed. `provisional`: a Pages stand-in for R2's copy, saved as such.
    /// `fromPages`: Pages' final copy of a cell R2 lacked, saved as such (`pagesFinal`).
    /// `fetched`: when its plan was fetched, if earlier than now (`fetchedAt`).
    /// `upgraded`: only the airport's surroundings were added, so the plan keeps the list revision it came under.
    @discardableResult
    private func commit(_ data: Data, features: [IndoorFeature], answersLandside: Bool, for cell: Cell,
                        expires: Date? = nil, retryAt: Date? = nil, provisional: Bool = false,
                        fromPages: Bool = false, fetched: Date? = nil, upgraded: Bool = false) -> Bool {
        guard owns(cell) else { return false }
        let listRev = upgraded ? listRevs[cell] : decidedAgainstRev(cell)
        // The copy a stand-in was drawn over is kept until a final copy lands (or it's restored).
        if !provisional { displacedStandIns[cell] = nil }
        let expires = expires ?? Self.now().addingTimeInterval(Self.downloadLifetime)
        let fetched = fetched ?? Self.now()
        let fromPages = fromPages && !provisional
        let saved = Self.save(data, for: cell, answersLandside: answersLandside, expires: expires, provisional: provisional,
                              fromPages: fromPages, fetched: fetched, listRev: listRev)
        remember(features, for: cell, askedForLandside: answersLandside, source: saved ? .snapshot : .data(data))
        fetchedAt[cell] = fetched
        listRevs[cell] = listRev
        expiresAt[cell] = expires
        retryAfter[cell] = retryAt
        if provisional { pagesSourced.insert(cell) } else { pagesSourced.remove(cell) }
        if features.isEmpty, let stamp = decidedAgainst(cell) { emptyCheckedAgainst[cell] = stamp }
        if fromPages {
            pagesFinal.insert(cell)
            if let stamp = decidedAgainst(cell) { pagesCheckedAgainst[cell] = stamp }
        } else {
            pagesFinal.remove(cell)
        }
        return true
    }

    /// A Pages copy, drawn while R2 is still asked. Only for a cell with nothing real drawn: a
    /// stale copy on hand stays until there's a final answer.
    private func drawProvisional(_ stored: Stored, for cell: Cell) {
        guard owns(cell), cache[cell] == nil || provisionalCells.contains(cell) || drawsRawStandIn(cell) else { return }
        noteDisplaced(cell)
        let displaced = displacedStandIns[cell]
        let stored = keepingSurroundings(stored, for: cell)
        remember(stored.features, for: cell, askedForLandside: stored.answersLandside, source: .data(stored.data))
        provisionalOwners[cell] = .some(Self.currentOperation)
        standIns[cell] = stored
        displacedStandIns[cell] = displaced
    }

    /// Before a stand-in replaces a saved copy (an Overpass stand-in), that copy is kept, so it can
    /// be drawn again if the stand-in is dropped, or made final if neither CDN has the cell.
    private func noteDisplaced(_ cell: Cell) {
        guard displacedStandIns[cell] == nil, let features = cache[cell], !provisionalCells.contains(cell),
              let data = drawnData(cell) else { return }
        displacedStandIns[cell] = Stored(features: features, answersLandside: landsideCells.contains(cell), data: data,
                                         provisional: true, expires: expiresAt[cell], fetched: fetchedAt[cell])
    }

    /// The final answer, when it is a Pages copy (R2 didn't answer in time): saved already stale,
    /// so it is drawn offline but fetched again on the next visit after `retryDelay` and next launch.
    @discardableResult
    private func commitProvisional(_ stored: Stored, for cell: Cell) -> Bool {
        commit(stored.data, features: stored.features, answersLandside: stored.answersLandside, for: cell,
               expires: Date(timeIntervalSince1970: 0), retryAt: Self.now().addingTimeInterval(Self.retryDelay),
               provisional: true)
    }

    /// Nothing on either CDN: a Pages copy drawn meanwhile isn't accepted. Its own operation's, or
    /// one left behind by an operation that was abandoned.
    private func dropProvisional(_ cell: Cell) {
        guard owns(cell), let owner = provisionalOwners[cell], owner == nil || owner == Self.currentOperation else { return }
        if restoreDisplaced(cell) { return }
        provisionalOwners[cell] = nil
        standIns[cell] = nil
        cache[cell] = nil
        sources[cell] = nil
        landsideCells.remove(cell)
        pagesSourced.remove(cell)
        pagesFinal.remove(cell)
        revisionCounter += 1
        revisions[cell] = revisionCounter
        changed?()
    }

    /// Draws (and saves again) the copy a stand-in displaced. Whether there was one. The retry and
    /// back-off times are cleared; the caller re-arms them (noteFailure / noteUnpublished, or the
    /// `.kept` outcome) after this.
    @discardableResult
    private func restoreDisplaced(_ cell: Cell) -> Bool {
        guard let displaced = displacedStandIns[cell] else { return false }
        guard commit(displaced.data, features: displaced.features, answersLandside: displaced.answersLandside, for: cell,
                     expires: displaced.expires, provisional: displaced.provisional, fetched: displaced.fetched)
        else { return false }
        retryAfter[cell] = nil
        displacedStandIns[cell] = nil
        return true
    }

    /// A stand-in about to replace a drawn copy that has the airport's surroundings (an Overpass
    /// stand-in upgraded at an airport) keeps them: they're added to it as an upgrade would, so
    /// parking and stations don't vanish until the next upgrade.
    private func keepingSurroundings(_ stored: Stored, for cell: Cell) -> Stored {
        // Merged even into a copy built with the airport query: OSM may carry a garage it lacks.
        // Only elements it lacks are added, so it is complete if either was.
        guard cache[cell] != nil, landsideCells.contains(cell),
              let drawn = drawnData(cell),
              let merged = Self.mergeSurroundings(drawn, into: stored.data, landsideOnly: true),
              let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: merged) else { return stored }
        // Everything but the contents is the incoming copy's; it is no longer that file's bytes.
        var kept = Stored(features: response.features, answersLandside: true, data: merged)
        kept.fromIndex = stored.fromIndex
        kept.provisional = stored.provisional
        kept.fromPages = stored.fromPages
        kept.expires = stored.expires
        kept.fetched = stored.fetched
        return kept
    }

    /// An operation that ends without landing (abandoned, shut down) leaves its provisional copy
    /// drawn but unowned: the next operation replaces or drops it.
    private func orphanProvisional(_ cell: Cell, _ id: UUID) {
        if case .some(.some(let owner)) = provisionalOwners[cell], owner == id { provisionalOwners[cell] = .some(nil) }
    }

    /// Whether the plan drawn stays rather than a final Pages copy, and until when R2 isn't asked again. R2's edge can 404 a
    /// cell its own list names, for a while after a publish or for good; that is a refresh that failed, not word that R2
    /// has dropped the cell, and Pages' nightly copy may be older than the plan on hand (#251). Only for a built plan of
    /// something: Pages' is better than raw OpenStreetMap, an empty copy, or a stand-in or older answer of its own. An
    /// expired list still counts: the next one settles it.
    ///
    /// Not for ever: once the plan is as old as any download may get (`planIsOld`) and R2 is still missing the cell, Pages'
    /// copy is taken if it was published after the plan was fetched, or doesn't say when (#255). R2 is still asked, once per
    /// list, and its copy replaces that one.
    private func keepsOverPages(_ stored: Stored, for cell: Cell) -> Date? {
        guard stored.fromPages, !stored.provisional, Self.usesManifest,
              manifest.map({ Self.entry(in: $0, for: cell) }) == .listed,
              cache[cell]?.isEmpty == false, !provisionalCells.contains(cell), !pagesSourced.contains(cell), !pagesFinal.contains(cell),
              drawnData(cell).map(Self.isBuilt) == true else { return nil }
        if planIsOld(cell), stored.published.flatMap({ published in fetchedAt[cell].map { published > $0 } }) ?? true { return nil }
        return misses[cell] ?? Self.now().addingTimeInterval(Self.missLifetime)
    }

    /// Lands a CDN answer: R2's (or Pages', for a cell R2 doesn't carry) is final, a Pages
    /// stand-in provisional. Whether it landed: a stand-in never replaces a real (stale) copy
    /// already drawn; that is a failed refresh, and what's on screen stays.
    @discardableResult
    private func land(_ stored: Stored, for cell: Cell) -> Bool {
        if stored.provisional {
            if cache[cell] != nil, !provisionalCells.contains(cell), !drawsRawStandIn(cell) { return false }
            if drawsRawStandIn(cell) { noteDisplaced(cell) }
            return commitProvisional(keepingSurroundings(stored, for: cell), for: cell)
        }
        // A final copy is saved as it came, fresh for 14 days. The stand-in's surroundings (fetched
        // with the stand-in, perhaps days ago) are only kept on screen: the cell still owes its
        // own upgrade, so they aren't saved, and re-dated, as part of a fresh copy.
        // A final built with the airport query owes no upgrade: what's drawn is what's saved.
        let replacesStandIn = !stored.answersLandside && (provisionalCells.contains(cell) || pagesSourced.contains(cell))
        let shown = replacesStandIn ? keepingSurroundings(stored, for: cell) : stored
        guard commit(stored.data, features: stored.features, answersLandside: stored.answersLandside, for: cell,
                     fromPages: stored.fromPages) else { return false }
        if shown.features.count != stored.features.count {
            cache[cell] = shown.features
            revisionCounter += 1
            revisions[cell] = revisionCounter
            changed?()
        }
        return true
    }

    /// The cell draws a saved stand-in that is Overpass's raw answer (the CDN was down): a Pages
    /// stand-in, built, replaces it, and once neither CDN has the cell it becomes final as it is.
    private func drawsRawStandIn(_ cell: Cell) -> Bool {
        cache[cell] != nil && pagesSourced.contains(cell) && !provisionalCells.contains(cell)
            && drawnData(cell).map(Self.isBuilt) == false
    }

    /// A copy whose plan was fetched longer ago than a download lasts (`fetchedAt`): for a raw
    /// Overpass stand-in with the CDN still out of reach (a network that blocks it, say), it is
    /// refreshed from Overpass rather than aging forever, and never made final as it is.
    private func planIsOld(_ cell: Cell) -> Bool {
        guard let fetched = fetchedAt[cell] else { return false }
        return Self.now().timeIntervalSince(min(fetched, Self.now())) >= Self.downloadLifetime
    }

    /// A raw Overpass stand-in for a cell neither CDN has after all becomes the final copy as it
    /// is, without asking Overpass again. Its 14 days count from when it was fetched.
    private func promoteRawStandIn(_ cell: Cell) -> Bool {
        guard let data = drawnData(cell), let features = cache[cell] else { return false }
        // Never later than now (a clock moved back): 14 days at most.
        let fetched = min(fetchedAt[cell] ?? Self.now(), Self.now())
        return commit(data, features: features, answersLandside: landsideCells.contains(cell), for: cell,
                      expires: fetched.addingTimeInterval(Self.downloadLifetime), fetched: fetched)
    }

    /// After an old stand-in's Overpass refresh failed, with the CDN still out of reach: the stand-in
    /// stays, and Overpass isn't asked again for this long (not every `retryDelay`).
    static let oldStandInRetryDelay: TimeInterval = 15 * 60

    /// The manifest the running code decided against: its operation's (`Operation.manifestStamp`),
    /// or the current one outside any operation. A list that arrived meanwhile is still unchecked.
    private func decidedAgainst(_ cell: Cell) -> Date? {
        guard let operation = Self.currentOperation else { return manifestSavedAt }
        guard let running = operations[cell], running.id == operation else { return nil }
        return running.manifestStamp
    }

    /// The same manifest's revision.
    private func decidedAgainstRev(_ cell: Cell) -> String? {
        guard let operation = Self.currentOperation else { return manifestRev }
        guard let running = operations[cell], running.id == operation else { return nil }
        return running.manifestRev
    }

    /// An attempt that got no answer (not one that was cancelled): with a copy drawn, it stays
    /// and is tried again after `retryDelay`; with nothing drawn, after a growing back-off.
    /// `cdnOnly`: a neighbour's CDN request, which holds back the CDN only.
    private func noteFailure(_ cell: Cell, cdnOnly: Bool = false) {
        guard owns(cell) else { return }
        let now = Self.now()
        if cache[cell] != nil, !provisionalCells.contains(cell) {
            // A longer wait already owed (an old stand-in's 15 minutes) isn't cut short.
            retryAfter[cell] = max(retryAfter[cell] ?? now, now.addingTimeInterval(Self.retryDelay))
            return
        }
        let count = failureCounts[cell, default: 0] + 1
        failureCounts[cell] = count
        let until = now.addingTimeInterval(Self.backoff(count))
        cdnRetryAfter[cell] = until
        if !cdnOnly { retryAfter[cell] = until }
    }

    /// Neither CDN has the cell: a stale copy on hand stays drawn, not asked about again meanwhile.
    private func noteUnpublished(_ cell: Cell) {
        guard owns(cell), cache[cell] != nil, !provisionalCells.contains(cell) else { return }
        retryAfter[cell] = Self.now().addingTimeInterval(Self.missLifetime)
    }

    private func r2MissIsKnown(_ cell: Cell) -> Bool {
        misses[cell].map { Self.now() < $0 } ?? false
    }

    private func pagesMissIsKnown(_ cell: Cell) -> Bool {
        pagesMisses[cell].map { Self.now() < $0 } ?? false
    }

    /// Neither CDN can have it: R2 doesn't (its list, or a recent 404) and Pages said 404 lately.
    private func unpublishedIsKnown(_ cell: Cell) -> Bool {
        (r2MissIsKnown(cell) || manifestEntry(cell) == .absent) && pagesMissIsKnown(cell)
    }

    private func cdnBackingOff(_ cell: Cell) -> Bool {
        cdnRetryAfter[cell].map { Self.now() < $0 } ?? false
    }

    /// The eight cells around `cell` — a terminal often spills over a cell edge.
    nonisolated static func neighbours(of cell: Cell) -> [Cell] {
        (-1...1).flatMap { dr in (-1...1).compactMap { dc in
            dr == 0 && dc == 0 ? nil : Cell(row: cell.row + dr, column: cell.column + dc)
        } }
    }

    /// What is stored for these cells (memory, bundle or disk), never the network.
    func storedFeatures(in cells: [Cell]) -> [IndoorFeature] {
        for cell in cells { rememberStored(cell) }
        defer { trim() }
        return cachedFeatures(in: cells)
    }

    /// Loads a cell only from what's bundled or already on disk — never the network, so
    /// neighbouring cells cost nothing.
    func loadStoredOnly(_ cell: Cell) {
        rememberStored(cell)
        trim()
    }

    private func rememberStored(_ cell: Cell) {
        touch([cell])
        if cache[cell] == nil, let stored = Self.stored(cell) { remember(stored, for: cell) }
    }

    // MARK: Operations

    /// Starts a cell's operation, registered before anything suspends, and joins it.
    /// The operation the running code belongs to, so it only lands (or undoes) its own work.
    @TaskLocal static var currentOperation: UUID?

    private func start(_ work: Work, for cell: Cell, _ body: @escaping @Sendable (isolated IndoorMapService) async -> Void) -> UUID {
        let id = UUID()
        let task = Task {
            await Self.$currentOperation.withValue(id) { await body(self) }
            self.finished(cell, id)
        }
        if Self.usesManifest { refreshManifestIfDue() }
        operations[cell] = Operation(id: id, work: work, task: task, manifestStamp: manifestSavedAt, manifestRev: manifestRev)
        // Let go as its last load ended, while a waiter was about to ask again: what lands now must
        // be there to let go too.
        if lastUsed[cell] == nil { touch([cell]) }
        tasks[id] = task
        return id
    }

    /// Stops every operation (registered, or abandoned and still winding down) and the manifest
    /// fetch, and waits for them; nothing starts or lands afterwards (what's drawn stays).
    func shutdown() async {
        stopped = true
        let all = Array(tasks.values) + [manifestFetch].compactMap { $0 }
        for task in all { task.cancel() }
        for task in all { await task.value }
    }

    private func finished(_ cell: Cell, _ id: UUID) {
        tasks[id] = nil
        orphanProvisional(cell, id)
        guard let operation = operations[cell], operation.id == id else { return }
        operations[cell] = nil
        for waiter in operation.waiters.values { waiter.resume() }
        trim()
    }

    /// Waits for a cell's operation; returns at once when the waiter is cancelled. An operation
    /// nobody waits for any more is cancelled after `abandonGrace`.
    private func join(_ cell: Cell, _ id: UUID) async {
        guard operations[cell]?.id == id else { return }
        guard !Task.isCancelled else {
            if operations[cell]?.waiters.isEmpty == true { armAbandon(cell, id) }
            return
        }
        let waiter = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation {
                // Nothing suspends between the guard above and here today; should that change, a
                // finished operation resumes the waiter rather than dropping it.
                guard operations[cell]?.id == id else { $0.resume(); return }
                operations[cell]?.waiters[waiter] = $0
                operations[cell]?.idleToken = nil
            }
        } onCancel: {
            Task { await self.leave(cell, id, waiter) }
        }
    }

    private func leave(_ cell: Cell, _ id: UUID, _ waiter: UUID) {
        guard var operation = operations[cell], operation.id == id,
              let continuation = operation.waiters.removeValue(forKey: waiter) else { return }
        operations[cell] = operation
        continuation.resume()
        if operation.waiters.isEmpty { armAbandon(cell, id) }
    }

    /// Nobody waits: unless someone joins within the grace, the operation is cancelled and leaves
    /// the registry, so the next load starts afresh rather than joining work winding down. Its
    /// requests are cancelled; being cancelled, it never lands, and it isn't a failure.
    private func armAbandon(_ cell: Cell, _ id: UUID) {
        let token = UUID()
        operations[cell]?.idleToken = token
        Task {
            try? await Task.sleep(for: .seconds(Self.abandonGrace))
            await self.abandon(cell, id, token)
        }
    }

    private func abandon(_ cell: Cell, _ id: UUID, _ token: UUID) {
        guard let operation = operations[cell], operation.id == id, operation.idleToken == token,
              operation.waiters.isEmpty else { return }
        operation.task.cancel()
        operations[cell] = nil
        orphanProvisional(cell, id)
        trim()
    }

    /// A slot for one neighbour cell's CDN work (R2 and its Pages hedge together); false when
    /// cancelled while waiting.
    private func acquireNeighbourSlot() async -> Bool {
        if Task.isCancelled { return false }
        if neighbourRequests < Self.neighbourRequestLimit { neighbourRequests += 1; return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { slotQueue.append((id, Self.currentOperation, $0)) }
        } onCancel: {
            Task { await self.dropSlotWaiter(id) }
        }
    }

    private func releaseNeighbourSlot() {
        // Over the limit (a promoted cell went ahead): the slot isn't handed on.
        if slotQueue.isEmpty || neighbourRequests > Self.neighbourRequestLimit {
            neighbourRequests -= 1
        } else {
            slotQueue.removeFirst().resume.resume(returning: true)
        }
    }

    /// The camera moved onto a neighbour whose operation still waits for a slot: it goes ahead at
    /// once (over the limit), rather than the camera's cell queueing behind the other neighbours.
    private func promoteQueuedNeighbour(_ operation: UUID) {
        guard let index = slotQueue.firstIndex(where: { $0.operation == operation }) else { return }
        neighbourRequests += 1
        slotQueue.remove(at: index).resume.resume(returning: true)
    }

    private func dropSlotWaiter(_ id: UUID) {
        if let index = slotQueue.firstIndex(where: { $0.id == id }) { slotQueue.remove(at: index).resume.resume(returning: false) }
    }

    /// Loads neighbouring cells the way the camera's own cell loads, but from the CDN only (never
    /// Overpass: eight cells of it per pan would swamp it), at most `neighbourRequestLimit` cells
    /// at a time across the service. A venue outside the bundled core spills over cell edges;
    /// without this its other halves stay blank on a cold cache. Each is drawn as it lands (`onChange`).
    func loadNeighboursFromCDN(_ cells: [Cell]) async {
        guard RemoteFlags.allows(.indoorMaps), !stopped, !Task.isCancelled else { return }
        defer { trim() }
        var joins: [(Cell, UUID)] = []
        for cell in cells {
            rememberStored(cell)
            if hasLoaded(cell) { continue }
            if let running = operations[cell] { joins.append((cell, running.id)); continue }
            let due = refreshDue(cell)
            if due != .recheck {
                // Nothing drawn and a recent failure: backing off. Nowhere to ask: a stale copy stays.
                if cache[cell] == nil, cdnBackingOff(cell) { continue }
                if unpublishedIsKnown(cell) { continue }
                // A saved stand-in waits out its retry. One only drawn, its operation gone (abandoned,
                // orphaned), has no retry owed: it is asked again here, or it would never be replaced.
                if cache[cell] != nil, due == nil, !provisionalCells.contains(cell) { continue }
            }
            joins.append((cell, start(.neighbour, for: cell) { await $0.fetchNeighbour(cell) }))
        }
        await withTaskGroup(of: Void.self) { group in
            for (cell, id) in joins { group.addTask { await self.join(cell, id) } }
        }
    }

    private func fetchNeighbour(_ cell: Cell) async {
        if refreshDue(cell) == .recheck { await recheckEmptyCell(cell, limited: true); return }
        if manifestEntry(cell) == .empty {
            // R2 carries it, empty: nothing to draw. Recorded (as an empty download), so the next
            // settle doesn't start the cell again; a list that later names it asks again.
            let empty = manifestEmptyData(cell)
            commit(empty.data, features: [], answersLandside: empty.landside, for: cell)
            return
        }
        let skipR2 = r2MissIsKnown(cell) || manifestEntry(cell) == .absent
        let listBefore = manifestSavedAt
        let answer = await fetchPublished(cell, limited: true, skipR2: skipR2, early: { self.drawProvisional($0, for: cell) })
        guard owns(cell) else { return }   // abandoned meanwhile: it leaves nothing behind
        switch answer {
        case .hit(let stored):
            // A list that arrived meanwhile says empty: that, not the older copy, is recorded.
            // (Over a Pages copy only: R2's own copy may be newer than the edge's list.)
            if stored.fromPages || stored.provisional, manifestSavedAt != listBefore, manifestEntry(cell) == .empty {
                dropProvisional(cell)
                let empty = manifestEmptyData(cell)
                commit(empty.data, features: [], answersLandside: empty.landside, for: cell)
                return
            }
            if let until = keepsOverPages(stored, for: cell) { retryAfter[cell] = until; return }
            if !land(stored, for: cell) { noteFailure(cell, cdnOnly: true) }
        case .missing:
            // A list that arrived meanwhile may say it's empty: recorded as such.
            if manifestEntry(cell) == .empty {
                let empty = manifestEmptyData(cell)
                commit(empty.data, features: [], answersLandside: empty.landside, for: cell)
                return
            }
            dropProvisional(cell)
            // A saved Pages stand-in over a kept Overpass copy: that copy is drawn again (as the
            // camera's own load does), then made final below like any Overpass stand-in.
            if manifestEntry(cell) != .listed, !provisionalCells.contains(cell), pagesSourced.contains(cell) {
                restoreDisplaced(cell)
            }
            // Overpass's stand-in for a cell neither CDN has (and R2's list doesn't name): final.
            if manifestEntry(cell) != .listed, drawsRawStandIn(cell), !planIsOld(cell), promoteRawStandIn(cell) { return }
            noteUnpublished(cell)
        case .failed:
            // No answer: an orphaned stand-in on screen is saved as one (R2 still owed), not dropped.
            if provisionalCells.contains(cell), let standIn = standIns[cell], commitProvisional(standIn, for: cell) { return }
            dropProvisional(cell)
            noteFailure(cell, cdnOnly: true)
        }
    }

    /// An indexed empty cell is asked about on R2 once its last check is old (or the manifest
    /// now lists it): a venue mapped since the build shows up without waiting for an app update.
    /// Pages is asked only when R2 doesn't carry the cell (the nightly job may build a venue
    /// there); an old empty Pages copy of an R2 cell says nothing new. A 404 everywhere (or an
    /// empty copy) is the index confirmed, not asked again for a while; with no answer it stays
    /// empty and the check stays due, after a short wait.
    private func recheckEmptyCell(_ cell: Cell, limited: Bool = false) async {
        let answer: Published = switch manifestEntry(cell) {
        // R2's own list answers without asking R2 about the cell.
        case .absent: await fetchPublished(cell, limited: limited, skipR2: true)
        case .empty: .hit(Stored(features: [], answersLandside: manifestEmptyData(cell).landside, data: manifestEmptyData(cell).data))
        case .listed, .unknown: await fetchPublished(cell, limited: limited, pagesOnlyIfR2Lacks: true)
        }
        guard owns(cell) else { return }
        switch answer {
        case .hit(let stored) where !stored.features.isEmpty:
            Self.clearEmptyCellCheck(cell)
            commit(stored.data, features: stored.features, answersLandside: stored.answersLandside, for: cell,
                   fromPages: stored.fromPages)
        case .hit, .missing:
            Self.markEmptyCellChecked(cell)
            indexRecheckAt[cell] = Self.now().addingTimeInterval(Self.emptyCellRecheckInterval)
            if let stamp = decidedAgainst(cell) { emptyCheckedAgainst[cell] = stamp }
        case .failed:
            noteFailure(cell, cdnOnly: limited)
        }
    }

    /// Loads a cell once. A failed request isn't cached, so the next camera move retries it
    /// (after the back-off: until then this returns at once).
    /// `includesLandside`: also ask for parking, rental cars, taxis and stations. Only near an
    /// airport, the one place they're drawn; a downtown cell would download every lot for nothing.
    func load(_ cell: Cell, includesLandside: Bool = false) async -> Bool {
        // Switched off from Kova Tower: nothing new is fetched. Plans already on screen stay.
        guard RemoteFlags.allows(.indoorMaps), !stopped else { return cache[cell] != nil }
        defer { trim() }
        rememberStored(cell)
        // At most: someone else's operation, a recheck, a download, then the landside upgrade.
        for _ in 0..<5 {
            if hasLoaded(cell, includesLandside: includesLandside) { return true }
            // Cancelled (the camera moved on), or shut down meanwhile: nothing new is started or promoted.
            if Task.isCancelled || stopped { return false }
            // Another operation on this cell: its outcome is this one's when it asked for as much
            // (the airport's surroundings, or just the indoor plan this one wants too).
            if let running = operations[cell] {
                if running.work == .neighbour { promoteQueuedNeighbour(running.id) }
                await join(cell, running.id)
                if hasLoaded(cell, includesLandside: includesLandside) { return true }
                if case .full(let landside) = running.work, landside || !includesLandside { return false }
                continue
            }
            // Nothing drawn and the last attempt failed moments ago: not asked again yet.
            if cache[cell] == nil || provisionalCells.contains(cell),
               let until = retryAfter[cell], Self.now() < until { return false }
            let refresh = refreshDue(cell)
            if refresh == .recheck {
                await join(cell, start(.recheck, for: cell) { await $0.recheckEmptyCell(cell) })
                continue
            }
            // Already have a current indoor plan and only need the airport's surroundings: straight
            // to Overpass, since the CDN copy is the one that lacked them.
            let upgrading = cache[cell] != nil && !provisionalCells.contains(cell) && refresh == nil
            // A failed upgrade waits out its delay like any other failure; the indoor plan stays.
            if upgrading, let until = landsideRetryAfter[cell], Self.now() < until { return false }
            let id = start(.full(landside: includesLandside || upgrading), for: cell) {
                await $0.fetchAndRemember(cell, includesLandside: includesLandside, upgrading: upgrading)
            }
            await join(cell, id)
            if hasLoaded(cell, includesLandside: includesLandside) { return true }
            // A stale copy refreshed into one still owing its surroundings goes round again.
            if refresh == nil || cache[cell] == nil { return false }
        }
        return hasLoaded(cell, includesLandside: includesLandside)
    }

    /// One fetch of a cell and what it leaves in the cache: the shared work of `load`.
    private func fetchAndRemember(_ cell: Cell, includesLandside: Bool, upgrading: Bool) async {
        let outcome: Outcome
        if upgrading {
            outcome = await fetchFromOverpass(cell, includesLandside: true)
                .map { .answer(Fetched(features: $0.features, hasLandside: true, data: $0.data)) } ?? .nothing
        } else {
            outcome = await fetch(cell, includesLandside: includesLandside)
        }
        guard owns(cell) else { return }   // cancelled or abandoned: neither an answer nor a failure
        let result: Fetched
        switch outcome {
        case .answer(let fetched): result = fetched
        case .landed: return   // committed already (a stand-in is the answer for now)
        case .kept(let until): retryAfter[cell] = until; return
        case .nothing:
            if upgrading {
                landsideFailures[cell, default: 0] += 1
                landsideRetryAfter[cell] = Self.now().addingTimeInterval(Self.retryDelay)
            }
            // Every real failure waits out its delay; a stale copy stays drawn meanwhile.
            noteFailure(cell)
            return
        }
        guard upgrading else {
            commit(result.data, features: result.features, answersLandside: result.hasLandside, for: cell)
            return
        }
        // An upgrade adds the airport's surroundings to the copy on hand (`mergeSurroundings`): a
        // built cell keeps its own (pruned, enriched) elements. The merged cell is what's drawn now
        // and what's saved, in one write, so the next launch sees exactly this. The base is exactly
        // what this cell was drawn from (`sources`).
        let base = drawnData(cell)
        // The upgrade is only as current as its base: a downloaded copy keeps its expiry (a stale
        // one stays stale), its pending retry and its Pages origin; only a bundled or index base
        // starts a fresh 14 days.
        let expires = expiresAt[cell], retryAt = retryAfter[cell], provisional = pagesSourced.contains(cell)
        // The upgraded stand-in is newer than the copy it displaced: that copy isn't restored over it.
        displacedStandIns[cell] = nil
        // A built base keeps its plan (only surroundings are added), so its fetch time stays; an
        // unbuilt one takes Overpass's elements over its own, a fresh plan.
        let fromPages = pagesFinal.contains(cell)
        let fetched = base.map(Self.isBuilt) == true ? fetchedAt[cell] : nil
        if let base, let mergedData = Self.mergeSurroundings(result.data, into: base),
           let merged = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: mergedData) {
            commit(mergedData, features: merged.features, answersLandside: true, for: cell,
                   expires: expires, retryAt: retryAt, provisional: provisional, fromPages: fromPages, fetched: fetched, upgraded: true)
        } else {
            // No base to merge with, or the merge failed: the answer itself is complete. When its
            // save fails the answer is held (`commit`): any cell can turn out to be at an airport
            // as the camera moves, and the upgrade must merge into what's drawn.
            commit(result.data, features: result.features, answersLandside: true, for: cell,
                   expires: expires, retryAt: retryAt, provisional: provisional, fromPages: fromPages, upgraded: true)
        }
    }

    /// The data the cell's drawn copy came from (`sources`).
    private func drawnData(_ cell: Cell) -> Data? {
        switch sources[cell] {
        case .file(let url)?: (try? Data(contentsOf: url)) ?? Self.storedUpgradeBase(cell)
        case .snapshot?: Self.readSnapshot(cell)?.data ?? Self.storedUpgradeBase(cell)
        case .data(let data)?: data
        case nil: Self.storedUpgradeBase(cell)
        }
    }

    /// A built cell (the bundle's, R2's or Pages'): its `generator` is the build script, not
    /// Overpass, whose raw answers name themselves there.
    static func isBuilt(_ data: Data) -> Bool {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]).map(isBuilt) ?? false
    }

    static func isBuilt(_ top: [String: Any]) -> Bool {
        guard let generator = top["generator"] as? String else { return false }
        return !generator.hasPrefix("Overpass")
    }

    /// Plans built ahead of time for the venues in the directory (a nightly job in the
    /// waypoint-site repo runs the same query, enrichment and pruning, and publishes the cells),
    /// served from GitHub Pages' CDN: fast, keyless, and not at the mercy of the public Overpass
    /// servers. It builds venues R2 doesn't carry, so a cell R2 lacks is asked here.
    static let publishedPlansBaseURL = URL(string: "https://kovamaps.com/indoor/")!
    /// Every cell `Scripts/fetch_indoor_venues.py` builds (`IndoorCells/`), on Cloudflare R2 via
    /// `supabase/imports/publish_indoor.py`: the venues no longer bundled come from here first,
    /// then from the Pages copy above, then Overpass. Older builds read only the Pages copy.
    static let r2PlansBaseURL = URL(string: "https://tiles.kovamaps.com/indoor/v1/")!

    private func fetch(_ cell: Cell, includesLandside: Bool) async -> Outcome {
        // The CDN copy is returned at once, even at an airport: if it predates the landside query,
        // the next load upgrades it from Overpass while this one is already on screen. A cell
        // neither CDN has goes straight to Overpass. A neighbour's CDN back-off doesn't hold this
        // back: the camera's own cell asks the CDN once itself.
        // R2's list says it's empty: the list is the answer (as for a neighbour), not R2's copy
        // or, should R2 not answer, raw OpenStreetMap.
        if manifestEntry(cell) == .empty {
            let empty = manifestEmptyData(cell)
            return .answer(Fetched(features: [], hasLandside: empty.landside, data: empty.data))
        }
        var cdnFailed = false, cdnLacks = true
        if !unpublishedIsKnown(cell) {
            cdnLacks = false
            let skipR2 = r2MissIsKnown(cell) || manifestEntry(cell) == .absent
            let listBefore = manifestSavedAt
            let answer = await fetchPublished(cell, skipR2: skipR2, early: { self.drawProvisional($0, for: cell) })
            guard owns(cell) else { return .nothing }   // abandoned meanwhile: it leaves nothing behind
            switch answer {
            case .hit(let published):
                // A list that arrived while the CDN was asked says empty: it beats a Pages copy. Not
                // R2's own copy: the list can be an hour behind R2 at the edge (a just-published cell).
                if published.fromPages || published.provisional, manifestSavedAt != listBefore, manifestEntry(cell) == .empty {
                    dropProvisional(cell)
                    let empty = manifestEmptyData(cell)
                    return .answer(Fetched(features: [], hasLandside: empty.landside, data: empty.data))
                }
                if let until = keepsOverPages(published, for: cell) { return .kept(until: until) }
                return land(published, for: cell) ? .landed : .nothing
            case .missing:
                // Neither CDN has it: a Pages copy drawn meanwhile goes before Overpass is asked.
                dropProvisional(cell)
                cdnLacks = true
            case .failed: cdnFailed = true
            }
        }
        if Task.isCancelled { return .nothing }
        // A list that arrived while the CDN was asked may say the cell is empty now: that is the
        // answer, before Overpass is asked or a stand-in made final.
        let entry = manifestEntry(cell)
        if entry == .empty {
            let empty = manifestEmptyData(cell)
            return .answer(Fetched(features: [], hasLandside: empty.landside, data: empty.data))
        }
        // R2's list names the cell, yet neither CDN served it: R2's edge lags its list for a while.
        // (Decided from the list now on hand; answers are stamped with the one the load started under.)
        let listedButMissing = cdnLacks && entry == .listed
        // Neither CDN has it after all, while a saved Pages stand-in is drawn over an Overpass copy:
        // that copy (kept since) is drawn again, and handled below as any Overpass stand-in.
        if cdnLacks, !listedButMissing, !provisionalCells.contains(cell), pagesSourced.contains(cell) {
            restoreDisplaced(cell)
        }
        // What's drawn, read once: a raw Overpass stand-in (and how old), or a built copy.
        let rawStandIn = drawsRawStandIn(cell)
        let rawOld = rawStandIn && planIsOld(cell)
        // Overpass's stand-in (saved when the CDN was down) for a cell neither CDN has after all:
        // the final answer as it is, without asking Overpass a second time. Unless it is old.
        if cdnLacks, !listedButMissing, rawStandIn, !rawOld {
            return promoteRawStandIn(cell) ? .landed : .nothing
        }
        if cdnFailed || listedButMissing {
            // No CDN answer, but a Pages stand-in on screen (an abandoned load's): it is saved as
            // one (stale, R2 owed) rather than dropped or replaced by raw OpenStreetMap.
            if provisionalCells.contains(cell), let standIn = standIns[cell] {
                return commitProvisional(standIn, for: cell) ? .landed : .nothing
            }
            // A built copy on screen: this is a failed refresh, and the copy stays rather than being
            // overwritten by Overpass's raw answer as a fresh final copy. An Overpass answer saved
            // earlier (an older build's file, say) is refreshed from Overpass as before.
            // A saved stand-in stays too (its CDN retry is still owed): Overpass isn't asked again.
            // Asked again after `retryDelay`, or once a 404 is old enough to ask about again.
            // (An Overpass stand-in older than a download lasts is refreshed from Overpass.)
            // An Overpass copy still within its 14 days, asked about only because R2's list has changed,
            // stays too: Overpass would only answer the same again.
            let isCurrent = expiresAt[cell].map { Self.now() < $0 } ?? false
            if cache[cell] != nil, !rawOld,
               pagesSourced.contains(cell) || isCurrent || drawnData(cell).map(Self.isBuilt) == true {
                let now = Self.now()
                // R2 not asked yet (the list named the cell only once this load was under way): soon.
                if cdnFailed || !r2MissIsKnown(cell) { return .kept(until: now.addingTimeInterval(Self.retryDelay)) }
                let missExpires = [misses[cell], pagesMisses[cell]].compactMap { $0 }.filter { $0 > now }.min()
                return .kept(until: missExpires ?? now.addingTimeInterval(Self.missLifetime))
            }
        }
        guard let answer = await fetchFromOverpass(cell, includesLandside: includesLandside) else {
            if Task.isCancelled { return .nothing }
            // An old stand-in's refresh failed too: it stays, asked about again in a while.
            if rawOld, cache[cell] != nil { return .kept(until: Self.now().addingTimeInterval(Self.oldStandInRetryDelay)) }
            dropProvisional(cell)
            return .nothing
        }
        // A CDN may carry the cell but didn't answer (R2's list names it, or there's no list yet to
        // say otherwise, or Pages, which builds what R2 lacks, failed), or R2 lists it and its edge
        // still says 404: Overpass's copy is drawn and saved as a stand-in (stale; the CDN asked
        // again after `retryDelay`, or `missLifetime` after a 404, and next launch), not as a final
        // 14-day copy.
        if cdnFailed || listedButMissing {
            let retry = cdnFailed || !r2MissIsKnown(cell) ? Self.retryDelay : Self.missLifetime
            let landed = commit(answer.data, features: answer.features, answersLandside: includesLandside, for: cell,
                                expires: Date(timeIntervalSince1970: 0), retryAt: Self.now().addingTimeInterval(retry),
                                provisional: true)
            return landed ? .landed : .nothing
        }
        return .answer(Fetched(features: answer.features, hasLandside: includesLandside, data: answer.data))
    }

    /// A CDN answer: a copy, "no such cell" on either CDN, or no answer at all.
    enum Published: Sendable { case hit(Stored), missing, failed }

    /// One deadline for both CDNs, on a monotonic clock, so a slow or trickling R2 and then Pages
    /// can't hold Overpass back for long.
    nonisolated(unsafe) static var publishedDeadline: TimeInterval = 6
    /// How long R2 has before the Pages copy is asked as well (or at once, when R2 fails sooner).
    nonisolated(unsafe) static var pagesHedgeDelay: TimeInterval = 1.5
    /// How long R2 counts as slow after it failed or lost to the hedge.
    static let r2SlowLifetime: TimeInterval = 60

    /// R2, hedged with Pages, inside one deadline that cancels whatever is still running.
    /// - R2's copy is final. A Pages copy is final when R2 doesn't carry the cell (`skipR2`, or
    ///   R2's 404), and otherwise a stand-in (marked provisional): handed to `early` to draw, and
    ///   returned only when R2 fails or the deadline passes.
    /// - `pagesOnlyIfR2Lacks`: Pages is asked only after R2's 404 (the empty-cell check: an old
    ///   empty Pages copy of an R2 cell says nothing).
    /// - `limited`: the cell's work takes one neighbour slot, for R2 and Pages together, one request
    ///   at a time. With R2 slow (failed or beaten by the hedge in the last minute) a neighbour asks
    ///   Pages alone and takes its stand-in at once, rather than holding its slot for R2.
    func fetchPublished(_ cell: Cell, r2Only: Bool = false, limited: Bool = false, skipR2: Bool = false,
                        pagesOnlyIfR2Lacks: Bool = false, early: (Stored) -> Void = { _ in }) async -> Published {
        if limited {
            guard await acquireNeighbourSlot() else { return .failed }
        }
        defer { if limited { releaseNeighbourSlot() } }
        let deadline = ContinuousClock.now + .seconds(Self.publishedDeadline)
        let r2Slow = r2SlowUntil.map { Self.now() < $0 } ?? false
        let generation = r2SlowGeneration
        func r2Answered() { if r2SlowGeneration == generation { r2SlowUntil = nil } }
        let pagesAllowed = !r2Only && !pagesMissIsKnown(cell)
        let hedge: TimeInterval? = skipR2 || pagesOnlyIfR2Lacks || !pagesAllowed ? nil : (r2Slow ? 0 : Self.pagesHedgeDelay)
        if skipR2 && !pagesAllowed { return .missing }
        let pagesFirst = limited && r2Slow && hedge != nil
        let r2Asked = !skipR2 && !pagesFirst
        enum Event: Sendable { case r2(Published), pages(Published), hedge, deadline }
        return await withTaskGroup(of: Event.self) { group in
            if r2Asked { group.addTask { .r2(await self.fetchEndpoint(cell, from: Self.r2PlansBaseURL)) } }
            group.addTask { try? await Task.sleep(until: deadline, clock: .continuous); return .deadline }
            if let hedge { group.addTask { try? await Task.sleep(for: .seconds(hedge)); return .hedge } }
            var pagesStarted = false, pagesDone = false, pagesMissing = false
            var r2: Published? = skipR2 ? .missing : nil
            var pagesCopy: Stored?
            func r2Lacks() -> Bool { if case .missing? = r2 { true } else { false } }
            func fallback() -> Published { pagesCopy.map { .hit($0) } ?? .failed }
            func startPages() {
                guard pagesAllowed, !pagesStarted else { return }
                pagesStarted = true
                group.addTask { .pages(await self.fetchEndpoint(cell, from: Self.publishedPlansBaseURL)) }
            }
            defer { group.cancelAll() }
            if !r2Asked { startPages() }
            while let event = await group.next() {
                // Cancelled: whatever was drawn stays drawn, and the caller lands nothing.
                if Task.isCancelled { return fallback() }
                switch event {
                case .deadline:
                    if r2Asked, r2 == nil { markR2Slow() }
                    return fallback()
                case .hedge: if r2 == nil { startPages() }
                case .r2(let result):
                    r2 = result
                    switch result {
                    case .hit: r2Answered(); return result
                    case .missing:
                        r2Answered()
                        misses[cell] = Self.now().addingTimeInterval(Self.missLifetime)
                        // R2 doesn't carry it: a Pages copy (on hand, or still coming) is final.
                        if var copy = pagesCopy { copy.provisional = false; return .hit(copy) }
                        if pagesMissing { pagesMisses[cell] = Self.now().addingTimeInterval(Self.pagesMissLifetime) }
                        if !pagesAllowed { return .missing }
                        if pagesDone { return pagesMissing ? .missing : .failed }   // Pages unreachable: unknown
                        startPages()
                    case .failed:
                        markR2Slow()
                        if pagesOnlyIfR2Lacks || !pagesAllowed || pagesDone { return fallback() }
                        startPages()
                    }
                case .pages(let result):
                    pagesDone = true
                    switch result {
                    case .hit(var copy):
                        copy.fromPages = true
                        copy.provisional = !r2Lacks()
                        if !copy.provisional { return .hit(copy) }
                        pagesCopy = copy
                        if r2 != nil || !r2Asked { return fallback() }   // R2 failed, or slow and not asked
                        // The hedge beat R2. With R2 already slow the hedge started at once, so Pages
                        // winning says nothing new: the mark isn't renewed (R2's answer may clear it).
                        if !r2Slow { markR2Slow() }
                        if limited { return fallback() }
                        early(copy)
                    case .missing:
                        // Only R2's own 404 says the cell is nowhere: a stand-in's 404 says nothing.
                        pagesMissing = true
                        if r2Lacks() {
                            pagesMisses[cell] = Self.now().addingTimeInterval(Self.pagesMissLifetime)
                            return .missing
                        }
                        if r2 != nil || !r2Asked { return .failed }
                    case .failed:
                        if r2 != nil || !r2Asked { return .failed }
                    }
                }
            }
            return fallback()
        }
    }

    private func markR2Slow() {
        r2SlowUntil = Self.now().addingTimeInterval(Self.r2SlowLifetime)
        r2SlowGeneration += 1
    }

    // MARK: Manifest

    /// R2's list of its cells, written by `publish_indoor.py`. Cells not in it are never asked about.
    static let manifestURL = r2PlansBaseURL.appendingPathComponent("index.json")
    static let manifestLifetime: TimeInterval = 24 * 3600
    /// Tests that count requests turn the manifest off.
    nonisolated(unsafe) static var usesManifest = !runningTests
    nonisolated static let runningTests = NSClassFromString("XCTestCase") != nil
    /// The manifest format this build reads; any other is ignored.
    static let manifestVersion = 1
    private struct Manifest: Decodable { let version: Int; let cells: [String: Bool]; var indoorOnly: [String]? = nil; var rev: String? = nil }
    private enum ManifestEntry { case unknown, absent, empty, listed }

    private static func decodeManifest(_ data: Data) -> (cells: [String: Bool], indoorOnly: Set<String>, rev: String?)? {
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.version == manifestVersion else { return nil }
        return (manifest.cells, Set(manifest.indoorOnly ?? []), manifest.rev)
    }

    /// The empty copy R2's list stands for: one answering the airport query unless the list says
    /// the cell was built without it (then an airport's surroundings are still asked of Overpass).
    private func manifestEmptyData(_ cell: Cell) -> (data: Data, landside: Bool) {
        manifestIndoorOnly.contains("\(cell.row)_\(cell.column)") ? (Self.emptyIndoorOnlyCellData, false) : (Self.emptyCellData, true)
    }

    static func manifestFileURL() -> URL? {
        let base = cacheDirectoryOverride ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        return base?.appendingPathComponent("IndoorMapsManifest.json")
    }

    /// What R2's list says of a cell; `unknown` until a list is on hand (then each cell is asked,
    /// and a 404 remembered for a while instead).
    private func manifestEntry(_ cell: Cell) -> ManifestEntry {
        guard Self.usesManifest else { return .unknown }
        refreshManifestIfDue()
        guard let manifest else { return .unknown }
        let entry = Self.entry(in: manifest, for: cell)
        manifestAnswers[cell] = entry
        // Expired (its refresh failed, or is still running): "not there" and "empty" may be out of
        // date, so the cell is asked about instead. In particular no empty-cell check is recorded.
        let current = manifestSavedAt.map { Self.now().timeIntervalSince($0) < Self.manifestLifetime } ?? false
        return current ? entry : .unknown
    }

    private static func entry(in manifest: [String: Bool], for cell: Cell) -> ManifestEntry {
        switch manifest["\(cell.row)_\(cell.column)"] {
        case nil: .absent
        case false?: .empty
        case true?: .listed
        }
    }

    /// Reads the saved list once, and fetches a new one in the background about once a day.
    private func refreshManifestIfDue() {
        let now = Self.now()
        if !manifestReadFromDisk {
            manifestReadFromDisk = true
            if let url = Self.manifestFileURL(), let data = try? Data(contentsOf: url),
               let saved = Self.decodeManifest(data) {
                manifest = saved.cells
                manifestIndoorOnly = saved.indoorOnly
                manifestRev = saved.rev
                manifestSavedAt = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            }
        }
        let due = manifestSavedAt.map { now.timeIntervalSince($0) >= Self.manifestLifetime } ?? true
        guard due, !stopped, RemoteFlags.allows(.indoorMaps), manifestFetch == nil,
              manifestRetryAfter.map({ now >= $0 }) ?? true else { return }
        // Not part of whichever cell's operation happened to ask (`currentOperation`).
        manifestFetch = Self.$currentOperation.withValue(nil) { Task { await self.fetchManifest() } }
    }

    private func fetchManifest() async {
        defer { manifestFetch = nil }
        var request = URLRequest(url: Self.manifestURL)
        request.timeoutInterval = 15
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let fetched = Self.decodeManifest(data) else {
            if !Task.isCancelled { manifestRetryAfter = Self.now().addingTimeInterval(10 * 60) }
            return
        }
        manifest = fetched.cells
        manifestIndoorOnly = fetched.indoorOnly
        manifestRev = fetched.rev
        manifestSavedAt = Self.now()
        // Cells it was asked about that it now answers differently: their misses are forgotten and
        // the map asks again (a venue published since the last list shows without a pan).
        // So are those on screen whose copy is from before this list.
        let changedCells = Set(manifestAnswers.filter { Self.entry(in: fetched.cells, for: $0.key) != $0.value }.keys)
            .union(onScreen.filter { listHasMovedOn(from: $0) })
        manifestAnswers = [:]
        // Every changed cell is asked at once: its back-offs (drawn or not) were about the old list.
        for cell in changedCells { misses[cell] = nil; retryAfter[cell] = nil; cdnRetryAfter[cell] = nil; failureCounts[cell] = nil }
        if !changedCells.isEmpty { retry?(changedCells) }
        if let url = Self.manifestFileURL() {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                     attributes: [.protectionKey: FileProtection.level])
            try? FileProtection.write(data, to: url)
        }
    }

    /// Waits for a manifest fetch running now (tests).
    func manifestSettled() async {
        refreshManifestIfDue()
        await manifestFetch?.value
    }

    /// One CDN request: the answer only. Saving and drawing it is the cell's operation's job.
    private func fetchEndpoint(_ cell: Cell, from base: URL) async -> Published {
        let url = base.appendingPathComponent("indoor_\(cell.row)_\(cell.column).json")
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.publishedDeadline
        // Asked only when there is no current copy, so the system's own cache, which may hold a cell for a day,
        // checks with the server first.
        request.cachePolicy = .reloadRevalidatingCacheData
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, !Task.isCancelled else { return .failed }
        if http.statusCode == 404 { return .missing }
        guard http.statusCode == 200,
              let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data),
              response.remark == nil else { return .failed }
        let features = response.features
        Logger.navigation.info("Indoor map cell \(cell.row, privacy: .private),\(cell.column, privacy: .private): \(features.count, privacy: .private) published features")
        var stored = Stored(features: features, answersLandside: response.landside == true, data: data)
        stored.published = http.value(forHTTPHeaderField: "Last-Modified").flatMap(Self.httpDate.date(from:))
        return .hit(stored)
    }

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    private func fetchFromOverpass(_ cell: Cell, includesLandside: Bool) async -> (features: [IndoorFeature], data: Data)? {
        // Wide enough that a terminal straddling a cell edge still comes back whole in one request.
        let margin = 0.002
        let south = Double(cell.row) * Self.cellSize - margin
        let west = Double(cell.column) * Self.cellSize - margin
        let north = south + Self.cellSize + margin * 2
        let east = west + Self.cellSize + margin * 2
        let box = "\(south),\(west),\(north),\(east)"
        let query = Self.overpassQuery(box: box, includesLandside: includesLandside)
        // The main Overpass server times out under load (504s); a second instance answers instead.
        for endpoint in Self.endpoints {
            // A remark means Overpass ran out of time or memory and the answer is partial: not
            // something to draw, or to save over a complete copy.
            if let data = await request(query, endpoint: endpoint),
               let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data),
               response.remark == nil {
                let features = response.features
                Logger.navigation.info("Indoor map cell \(cell.row, privacy: .private),\(cell.column, privacy: .private): \(features.count, privacy: .private) features")
                return (features, data)
            }
            if Task.isCancelled { return nil }
        }
        return nil
    }

    /// Everything a floor plan and an airport's surroundings are drawn from. Keep in step with
    /// `query` in Scripts/fetch_indoor_venues.py (the bundled cells) and the nightly
    /// `indoor-plans.yml` job in the waypoint-site repo (the CDN cells); `AirportIndoorTests`
    /// checks the script against this.
    nonisolated static func overpassQuery(box: String, includesLandside: Bool = true) -> String {
        let b = box
        let indoor = """
        way[aeroway=jet_bridge][level](\(b));\
        node[indoor~\"^(room|area|yes)$\"][name~\"^Baggage (Claim|Reclaim)$\"](\(b));\
        node[indoor][description=\"Airport security checkpoint\"](\(b));\
        nwr[aeroway~\"^(security_check|security_checkpoint|baggage_claim|baggage_reclaim)$\"](\(b));\
        nwr[amenity~\"^(security_check|security_checkpoint|baggage_claim|baggage_reclaim)$\"](\(b));\
        nwr[room~\"^(security_check|security_checkpoint|baggage_claim|baggage_reclaim)$\"](\(b));\
        way[indoor](\(b));rel[indoor](\(b));nwr[level][room](\(b));nwr[repeat_on][room](\(b));\
        way[room][!level][!repeat_on](\(b));rel[room][!level][!repeat_on](\(b));way[unit](\(b));rel[unit](\(b));\
        way[amenity~"^(restaurant|cafe|fast_food|bar|pub|food_court|ice_cream|biergarten|cinema|toilets)$"](\(b));\
        rel[amenity~"^(restaurant|cafe|fast_food|bar|pub|food_court|ice_cream|biergarten|cinema|toilets)$"](\(b));\
        nwr[level][shop](\(b));nwr[level][amenity](\(b));\
        nwr[repeat_on][shop](\(b));nwr[repeat_on][amenity](\(b));\
        way[highway=steps][level](\(b));node[highway=elevator][level](\(b));nwr[aeroway=gate](\(b));\
        way[highway=elevator][level](\(b));node[indoor=yes][craft=electronics_repair][name][level](\(b));\
        way[aeroway=terminal](\(b));way[building=train_station](\(b));way[building=transportation](\(b));\
        rel[aeroway=terminal](\(b));rel[building=train_station](\(b));rel[building=transportation](\(b));\
        way[shop](\(b));rel[shop](\(b));\
        way[leisure=stadium](\(b));way[building=stadium](\(b));rel[leisure=stadium](\(b));\
        way[amenity~"^(conference_centre|exhibition_centre)$"](\(b));
        """
        let landside = """
        nwr[amenity~"^(parking|car_rental|taxi|bus_station)$"](\(b));nwr[aeroway=passenger_pickup](\(b));\
        nwr[railway=station](\(b));nwr[public_transport=station](\(b));
        """
        return "[out:json][timeout:25];(" + indoor + (includesLandside ? landside : "") + ");out body geom;"
    }

    // MARK: Stored floor plans

    /// Major NYC venues ship inside the app (see `scripts/fetch_indoor_venues.py`), so the
    /// terminals people actually open load instantly and don't depend on a busy public server.
    /// Anywhere else is kept on disk after its first successful load.
    /// A cell from disk or the bundle, and whether it answers the landside query (so an airport
    /// with no garages in this cell doesn't ask Overpass again every session).
    struct Stored: Sendable {
        let features: [IndoorFeature]; let answersLandside: Bool; let data: Data
        /// The file it was read from or saved to; nil when saving it failed.
        var url: URL? = nil
        /// Answered by the empty-cell index rather than a file.
        var fromIndex = false
        /// A stand-in for a CDN copy: Pages' for a cell R2 carries (R2 didn't answer in time), or
        /// Overpass's raw answer when the CDN didn't answer (`drawsRawStandIn`). Drawn, saved stale
        /// with this flag, and the CDN asked again. Pages' copy of a cell R2 lacks is final, not this.
        var provisional = false
        /// Pages' copy (final when not `provisional`: R2 didn't carry the cell when it was fetched).
        var fromPages = false
        /// When the server says a downloaded copy was put there (`Last-Modified`). Not saved.
        var published: Date? = nil
        /// When a downloaded copy goes stale; nil for the bundle's and the index's, which don't.
        var expires: Date? = nil
        /// Read from the cell's snapshot (whose file isn't plain JSON).
        var fromSnapshot = false
        /// When a saved copy's plan was fetched (`IndoorMapService.fetchedAt`).
        var fetched: Date? = nil
        /// The revision of R2's list it was fetched under (`IndoorMapService.listRevs`).
        var listRev: String? = nil
        var source: Source { fromSnapshot ? .snapshot : url.map(Source.file) ?? .data(data) }
    }

    /// The airport's surroundings (an Overpass answer to the landside query) added to the copy a
    /// cell was drawn from. A built cell (the bundle's, R2's or Pages', whose `generator` is the
    /// build script; a raw Overpass answer names Overpass there: `isBuilt`)
    /// was enriched and pruned (`Scripts/indoor_enrich.py`, `indoor_prune.py`: named units, store
    /// points, floors with nothing named taken off), so it keeps every element it has, and gains
    /// only Overpass's landside elements (parking, rental cars, taxis, bus and rail stations,
    /// pick-up) it lacks: raw OSM must not put back the floors and stairs the build removed. An
    /// unbuilt base (an Overpass answer saved earlier) is merged as `mergeElements`.
    static func mergeSurroundings(_ overpass: Data, into base: Data, landsideOnly: Bool = false) -> Data? {
        guard var top = (try? JSONSerialization.jsonObject(with: base)) as? [String: Any],
              let kept = readableElements(base), let fresh = readableElements(overpass)
        else { return nil }
        guard landsideOnly || isBuilt(top) else { return mergeElements(new: overpass, base: base) }
        let have = Set(kept.map(\.key))
        top["elements"] = (kept + fresh.filter { !have.contains($0.key) && isLandsideElement($0.json) }).map(\.json)
        top["landside"] = true
        return try? JSONSerialization.data(withJSONObject: top)
    }

    /// An element only the landside clauses of `overpassQuery` ask for.
    static func isLandsideElement(_ element: [String: Any]) -> Bool {
        guard let tags = element["tags"] as? [String: Any] else { return false }
        if let amenity = tags["amenity"] as? String, ["parking", "car_rental", "taxi", "bus_station"].contains(amenity) { return true }
        return tags["aeroway"] as? String == "passenger_pickup" || tags["railway"] as? String == "station"
            || tags["public_transport"] as? String == "station"
    }

    /// An answer's elements as JSON, without those that can't be read (a `null`, a way with a
    /// `null` corner). `intact` is false for one that reads but has lost its place or part of its outline.
    private static func readableElements(_ data: Data) -> [(key: String, json: [String: Any], intact: Bool)]? {
        guard let all = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["elements"] as? [Any],
              let conditions = OverpassIndoorResponse.conditions(in: data), conditions.count == all.count else { return nil }
        return zip(all, conditions).compactMap { element, condition in
            guard condition != .unreadable, let json = element as? [String: Any] else { return nil }
            return ("\(json["type"] ?? "")/\(json["id"] ?? "")", json, condition == .intact)
        }
    }

    /// Overpass JSON with `new`'s elements plus those only `base` had (same type and id: `new`
    /// wins, unless it is damaged and `base`'s is intact), keeping `new`'s other keys.
    static func mergeElements(new: Data, base: Data) -> Data? {
        guard var top = (try? JSONSerialization.jsonObject(with: new)) as? [String: Any],
              let answered = readableElements(new), let old = readableElements(base)
        else { return nil }
        let intactOld = Set(old.filter(\.intact).map(\.key))
        let fresh = answered.filter { $0.intact || !intactOld.contains($0.key) }
        let have = Set(fresh.map(\.key))
        top["elements"] = (fresh + old.filter { !have.contains($0.key) }).map(\.json)
        return try? JSONSerialization.data(withJSONObject: top)
    }

    /// The bundled copy of a cell. The app ships only the core venues (`Scripts/indoor_bundle_core.py`);
    /// a test bundle carries every cell (`IndoorCells/`), so tests see the whole set.
    nonisolated static func bundledURL(for cell: Cell) -> URL? {
        let name = "indoor_\(cell.row)_\(cell.column)"
        if let url = Bundle.main.url(forResource: name, withExtension: "json") { return url }
        if bundledFromAppOnly { return nil }
        return testBundles.lazy.compactMap { $0.url(forResource: name, withExtension: "json") }.first
    }

    /// Tests set this to see only what the app bundles (the core), as on a phone.
    nonisolated(unsafe) static var bundledFromAppOnly = false

    private nonisolated static let testBundles = Bundle.allBundles.filter { $0.bundlePath.hasSuffix(".xctest") }

    /// Cells the bundle script found empty ("we asked, nothing here"), as "row_column": answered
    /// from this list rather than shipped as files, so Overpass isn't asked about them again.
    /// Entries ending "/i" were asked the indoor query only (outside an airport): empty, but an
    /// airport there would still ask Overpass for its surroundings.
    nonisolated static var emptyCells: Set<String> { emptyIndexOverride?.complete ?? bundledEmptyIndex.complete }
    nonisolated static var emptyIndoorOnlyCells: Set<String> { emptyIndexOverride?.indoorOnly ?? bundledEmptyIndex.indoorOnly }
    /// Tests stand in an index of their own (entries as in the file).
    nonisolated(unsafe) static var emptyIndexOverride: EmptyIndex?
    /// When the index was built: the first R2 check of a cell is due `emptyCellRecheckInterval`
    /// after it, so a fresh install doesn't ask about every indexed cell.
    nonisolated static var emptyIndexBuilt: Date? { emptyIndexOverride.map(\.built) ?? bundledEmptyIndex.built }

    struct EmptyIndex: Sendable {
        var complete: Set<String>; var indoorOnly: Set<String>; var built: Date?
        init(_ names: [String], built: Date?) {
            complete = Set(names.filter { !$0.hasSuffix("/i") })
            indoorOnly = Set(names.filter { $0.hasSuffix("/i") }.map { String($0.dropLast(2)) })
            self.built = built
        }
    }
    /// `{"built": "YYYY-MM-DD", "cells": [...]}`.
    private struct EmptyIndexFile: Decodable { let built: String?; let cells: [String] }
    private nonisolated static let bundledEmptyIndex: EmptyIndex = {
        guard let url = Bundle.main.url(forResource: "IndoorEmptyCells", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(EmptyIndexFile.self, from: data) else { return EmptyIndex([], built: nil) }
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd"
        format.timeZone = TimeZone(identifier: "UTC")
        format.locale = Locale(identifier: "en_US_POSIX")
        return EmptyIndex(file.cells, built: file.built.flatMap(format.date(from:)))
    }()

    /// The answer an indexed empty cell stands for: an airport-query answer with nothing in it.
    /// Empty cells the build (the index, R2's list) vouches for: marked built (`generator`), so an
    /// airport upgrade adds only surroundings to them, never the floors the build left out.
    static let emptyCellData = Data(#"{"version":0.6,"generator":"Kova empty cell","landside":true,"elements":[]}"#.utf8)
    static let emptyIndoorOnlyCellData = Data(#"{"version":0.6,"generator":"Kova empty cell","elements":[]}"#.utf8)

    /// The index is the build's answer; R2 is asked again once this long has passed since the last check.
    static let emptyCellRecheckInterval: TimeInterval = 30 * 24 * 3600

    /// When each indexed empty cell was last confirmed on R2: a file's date, kept apart from the
    /// saved cells so the once-per-build clear doesn't reset it.
    static func emptyCellCheckURL(for cell: Cell) -> URL? {
        let base = cacheDirectoryOverride ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        return base?.appendingPathComponent("IndoorMapsChecked/\(cell.row)_\(cell.column)")
    }

    static func emptyCellCheckIsDue(_ cell: Cell) -> Bool {
        now() >= emptyCellRecheckDate(cell)
    }

    /// When an indexed empty cell's R2 check falls due: the interval after its last one, or now.
    static func emptyCellRecheckDate(_ cell: Cell) -> Date {
        let checked = emptyCellCheckURL(for: cell).flatMap {
            (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        }
        guard let last = [checked, emptyIndexBuilt].compactMap({ $0 }).max() else { return .distantPast }
        return last.addingTimeInterval(emptyCellRecheckInterval)
    }

    static func markEmptyCellChecked(_ cell: Cell) {
        guard let url = emptyCellCheckURL(for: cell) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtection.level])
        try? FileProtection.write(Data(), to: url)
    }

    static func clearEmptyCellCheck(_ cell: Cell) {
        if let url = emptyCellCheckURL(for: cell) { try? FileManager.default.removeItem(at: url) }
    }

    static func stored(_ cell: Cell) -> Stored? {
        let bundled = bundledURL(for: cell)
        func decode(_ data: Data) -> OverpassIndoorResponse? {
            guard let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data),
                  response.remark == nil else { return nil }
            return response
        }
        let snapshot = readSnapshot(cell).flatMap { snap in
            decode(snap.data).map {
                Stored(features: $0.features, answersLandside: snap.landside, data: snap.data,
                       url: snapshotURL(for: cell), provisional: snap.provisional, fromPages: snap.fromPages,
                       expires: snap.expires, fromSnapshot: true, fetched: snap.fetched, listRev: snap.listRev)
            }
        }
        let bundle = bundled.flatMap { url in
            (try? Data(contentsOf: url)).flatMap { data in
                decode(data).map { Stored(features: $0.features, answersLandside: $0.landside == true, data: data, url: url) }
            }
        }
        let fresh = snapshot.flatMap { ($0.expires ?? .distantPast) > now() ? $0 : nil }
        // The one saved copy when it is current and complete; then the bundle's when it has the
        // airport's surroundings and the saved copy doesn't (offline, an indoor-only download must
        // not hide the bundled garages and stations); then a current indoor-only copy; then the
        // bundle's; then a stale copy (an earlier build's, or one not refreshed in time), drawn,
        // offline too, while a fresh one is fetched; it knows more than the index's "empty".
        if let fresh, fresh.answersLandside { return fresh }
        if let bundle, bundle.answersLandside { return bundle }
        if let pick = fresh ?? bundle ?? snapshot ?? legacyStored(cell) { return pick }
        let key = "\(cell.row)_\(cell.column)"
        if emptyCells.contains(key) { return Stored(features: [], answersLandside: true, data: emptyCellData, fromIndex: true) }
        if emptyIndoorOnlyCells.contains(key) {
            return Stored(features: [], answersLandside: false, data: emptyIndoorOnlyCellData, fromIndex: true)
        }
        return nil
    }

    /// A copy saved by a build before snapshots (`row_col.json` / `row_col_L.json`), drawn stale
    /// until a fresh copy replaces it (which deletes both files). The `_L` copy answered the
    /// airport query and holds the indoor plan too, so it is read when it is as new as the plain
    /// one (a tie included). A newer plain copy is read with what only the `_L` copy had (its
    /// garages and stations) added, so neither the newer plan nor the surroundings are lost.
    static func legacyStored(_ cell: Cell) -> Stored? {
        func read(_ landside: Bool) -> (modified: Date, data: Data, response: OverpassIndoorResponse)? {
            guard let url = cacheURL(for: cell, answersLandside: landside), let data = try? Data(contentsOf: url),
                  let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data), response.remark == nil
            else { return nil }
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            return (modified ?? .distantPast, data, response)
        }
        let stale = Date(timeIntervalSince1970: 0)
        let full = read(true), plain = read(false)
        if let full, plain.map({ full.modified >= $0.modified }) ?? true {
            return Stored(features: full.response.features, answersLandside: true, data: full.data,
                          url: cacheURL(for: cell, answersLandside: true), expires: stale)
        }
        guard let plain else { return nil }
        if let full, let merged = mergeElements(new: plain.data, base: full.data),
           let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: merged) {
            return Stored(features: response.features, answersLandside: true, data: merged, expires: stale)
        }
        return Stored(features: plain.response.features, answersLandside: plain.response.landside == true,
                      data: plain.data, url: cacheURL(for: cell, answersLandside: false), expires: stale)
    }

    /// What an upgrade merges into when the cell's source is unknown or unreadable: the saved
    /// copy, however old, else the bundle's.
    static func storedUpgradeBase(_ cell: Cell) -> Data? {
        if let snapshot = readSnapshot(cell) { return snapshot.data }
        if let legacy = legacyStored(cell) { return legacy.data }
        return bundledURL(for: cell).flatMap { try? Data(contentsOf: $0) }
    }

    /// Tests point the saved cells at a folder of their own, so neither a copy the app saved on the
    /// same simulator nor another test's can decide what they read. Set only from tests, which run
    /// one at a time.
    nonisolated(unsafe) static var cacheDirectoryOverride: URL?

    private static var cacheBase: URL? {
        cacheDirectoryOverride ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    }

    /// Where builds before snapshots saved a cell (`_L`: from a landside query). Read only, as a
    /// stale fallback.
    static func cacheURL(for cell: Cell, answersLandside: Bool) -> URL? {
        cacheBase?.appendingPathComponent("IndoorMaps/\(cell.row)_\(cell.column)\(answersLandside ? "_L" : "").json")
    }

    // MARK: Snapshots

    /// One saved copy per cell: a line of metadata (format, whether it answers the landside query,
    /// when it goes stale, the build that saved it), then the Overpass JSON. One file, written
    /// atomically, so a relaunch can't pair an old copy with newer metadata or pick between two.
    static func snapshotURL(for cell: Cell) -> URL? {
        cacheBase?.appendingPathComponent("IndoorMaps/\(cell.row)_\(cell.column).snapshot")
    }

    struct Snapshot {
        let data: Data; let landside: Bool; let expires: Date; var provisional = false; var fromPages = false
        var fetched: Date? = nil
        var listRev: String? = nil
    }
    /// `provisional`: a stand-in (Pages' copy of an R2 cell, or Overpass's while the CDN was down);
    /// `pages`: Pages' final copy of a cell R2 lacked; `fetched`: when the plan was fetched (all
    /// absent in snapshots saved before they existed; `fetched` then falls back to the file's date).
    private struct SnapshotMeta: Codable {
        let v: Int; let landside: Bool; let expires: Double; let build: String; var provisional: Bool? = nil
        var pages: Bool? = nil
        var fetched: Double? = nil
        /// The revision of R2's list it was fetched under.
        var list: String? = nil
    }
    private static let currentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"

    /// A snapshot saved by another build is stale: its query may predate this one's.
    static func readSnapshot(_ cell: Cell) -> Snapshot? {
        guard let url = snapshotURL(for: cell), let raw = try? Data(contentsOf: url),
              let newline = raw.firstIndex(of: 0x0A),
              let meta = try? JSONDecoder().decode(SnapshotMeta.self, from: raw[..<newline]), meta.v == 1 else { return nil }
        let expires = meta.build == currentBuild ? Date(timeIntervalSince1970: meta.expires) : Date(timeIntervalSince1970: 0)
        let fetched = meta.fetched.map { Date(timeIntervalSince1970: $0) }
            ?? (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        return Snapshot(data: Data(raw[raw.index(after: newline)...]), landside: meta.landside, expires: expires,
                        provisional: meta.provisional ?? false, fromPages: meta.pages ?? false, fetched: fetched, listRev: meta.list)
    }

    /// Whether it was saved.
    @discardableResult
    private static func save(_ data: Data, for cell: Cell, answersLandside: Bool, expires: Date, provisional: Bool = false,
                             fromPages: Bool = false, fetched: Date? = nil, listRev: String? = nil) -> Bool {
        guard let url = snapshotURL(for: cell),
              let meta = try? JSONEncoder().encode(SnapshotMeta(v: 1, landside: answersLandside,
                                                                 expires: expires.timeIntervalSince1970, build: currentBuild,
                                                                 provisional: provisional, pages: fromPages ? true : nil,
                                                                 fetched: (fetched ?? now()).timeIntervalSince1970, list: listRev))
        else { return false }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtection.level])
        guard (try? FileProtection.write(meta + Data([0x0A]) + data, to: url)) != nil else { return false }
        // The snapshot supersedes any file from before snapshots: nothing can read those again.
        for landside in [true, false] {
            if let legacy = cacheURL(for: cell, answersLandside: landside) { try? FileManager.default.removeItem(at: legacy) }
        }
        return true
    }

    private static let endpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
    ]

    private func request(_ query: String, endpoint: String) async -> Data? {
        guard let url = URL(string: endpoint) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        // Overpass answers 406 to requests that don't identify themselves.
        request.setValue("Waypoint-iOS/1.0 (indoor maps)", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")".data(using: .utf8)
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                Logger.navigation.error("Indoor map fetch got HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1, privacy: .public)")
                return nil
            }
            return data
        } catch {
            Logger.navigation.error("Indoor map fetch failed: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }
}
