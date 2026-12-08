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
        /// Everyone waiting, resumed when it finishes (or as each one is cancelled). A waiter is
        /// reserved (nil) in the same actor turn the work is started or found, before anything
        /// suspends, so a caller cancelled before it gets to wait still counts, and leaves.
        var waiters: [UUID: CheckedContinuation<Void, Never>?] = [:]
    }
    private var operations: [Cell: Operation] = [:]
    /// A reserved place among an operation's waiters.
    private struct Ticket: Sendable { let cell: Cell; let op: UUID; let waiter: UUID }
    /// Operations nobody waits for any more: out of the registry, cancelled, kept until they exit
    /// so `shutdown()` drains them too.
    private var retiring: [UUID: (cell: Cell, task: Task<Void, Never>)] = [:]
    /// Set by `shutdown()`: nothing new is started.
    private var isShutDown = false

    /// A fetched cell, and whether it answers the landside query (Overpass asked with it) rather
    /// than coming from a CDN copy that may predate it.
    private struct Fetched { let features: [IndoorFeature]; let hasLandside: Bool; let data: Data }
    /// What a full fetch came to: an answer to commit, a Pages copy already landed, or nothing.
    private enum Outcome { case answer(Fetched), provisionalLanded, nothing }
    /// Bumped each time a cell's contents change, so a neighbourhood worked out from them is
    /// known to be stale.
    private var revisions: [Cell: Int] = [:]
    private var revisionCounter = 0
    /// Where each cell still owed its airport surroundings was drawn from, so its upgrade merges
    /// into exactly that: the file it was read from (the bundle, or a saved copy whatever its
    /// age by now), or the answer itself when saving it failed. Nothing is held for complete cells.
    enum Source: Sendable { case file(URL), snapshot, data(Data) }
    private var sources: [Cell: Source] = [:]
    /// Cells answered from the empty-cell index, and when their R2 check falls due. Looked at on
    /// every visit, so a session that outlives the interval checks again.
    private var indexRecheckAt: [Cell: Date] = [:]
    /// Downloaded copies, and when they go stale. A stale copy stays drawn (the offline fallback)
    /// while a fresh one is fetched.
    private var expiresAt: [Cell: Date] = [:]
    /// A recheck or refresh that failed (offline, a timeout): not tried again until then.
    private var retryAfter: [Cell: Date] = [:]
    /// R2 answered 404 (it carries every built cell): the CDN isn't asked about these again for a while.
    private var misses: [Cell: Date] = [:]
    /// Neighbour requests running, across every load, and those queued for a slot.
    private var neighbourRequests = 0
    private var slotQueue: [(id: UUID, resume: CheckedContinuation<Bool, Never>)] = []
    /// Cells drawn from a Pages copy while R2 is still asked: not saved yet, and dropped if R2
    /// turns out to have no such cell.
    /// Each provisional copy and the operation that drew it.
    private var provisionalOwners: [Cell: UUID?] = [:]
    /// Cells whose copy is a Pages one (provisional, or a landside upgrade of one): it keeps R2's
    /// retry deadline rather than being stamped fresh.
    private var pagesSourced: Set<Cell> = []
    /// Called with cells a refreshed manifest now answers differently, so the map asks again.
    private var retry: (@Sendable (Set<Cell>) -> Void)?
    /// Cells the manifest was asked about since it was last refreshed, and what it said.
    private var manifestAnswers: [Cell: ManifestEntry] = [:]
    /// Called whenever a cell's contents change, so the map can redraw as each one lands.
    private var changed: (@Sendable () -> Void)?
    /// R2's list of the cells it carries (`indoor/v1/index.json`): "row_column" → has anything in it.
    private var manifest: [String: Bool]?
    private var manifestSavedAt: Date?
    private var manifestReadFromDisk = false
    private var manifestFetch: Task<Void, Never>?
    private var manifestRetryAfter: Date?
    private var lastNeighbourhood: (key: [Cell: Int], cells: [Cell], value: IndoorViewModel.Neighbourhood)?
    private let session: URLSession

    /// How many neighbour requests run at once, for the whole service.
    static let neighbourRequestLimit = 3
    /// How long a failed recheck or refresh waits, and how long an R2 404 is believed.
    static let retryDelay: TimeInterval = 60
    static let missLifetime: TimeInterval = 10 * 60
    /// A downloaded copy is fetched again once it is this old.
    static let downloadLifetime: TimeInterval = 14 * 24 * 3600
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

    /// The camera-independent picture of these cells (see `IndoorViewModel.Neighbourhood`), worked
    /// out here, off the main thread, and reused until one of the cells changes.
    func neighbourhood(in cells: [Cell]) -> IndoorViewModel.Neighbourhood {
        let key = Dictionary(cells.map { ($0, revisions[$0] ?? 0) }, uniquingKeysWith: { a, _ in a })
        if let last = lastNeighbourhood, last.cells == cells, last.key == key { return last.value }
        revisionCounter += 1
        let value = IndoorViewModel.makeNeighbourhood(from: cachedFeatures(in: cells), revision: revisionCounter)
        lastNeighbourhood = (key, cells, value)
        return value
    }

    private enum Refresh { case recheck, download }

    /// What this cell's copy still owes: an R2 check of an index answer, or a fresh download of a
    /// stale copy. Nothing while a failed attempt waits out its retry delay.
    private func refreshDue(_ cell: Cell) -> Refresh? {
        let now = Self.now()
        // A wait longer than any this service sets means the clock went back: not believed.
        if let retry = retryAfter[cell], now < retry, retry.timeIntervalSince(now) <= Self.missLifetime { return nil }
        if let due = indexRecheckAt[cell], now >= due { return .recheck }
        if let stale = expiresAt[cell], now >= stale { return .download }
        return nil
    }

    func hasLoaded(_ cell: Cell, includesLandside: Bool = false) -> Bool {
        // A provisional Pages copy is drawn, but its operation is still running: join it.
        cache[cell] != nil && refreshDue(cell) == nil && !isProvisional(cell)
            && (!includesLandside || landsideCells.contains(cell) || landsideFailures[cell, default: 0] >= 2)
    }

    /// A stored answer: from the empty-cell index, it is drawn now and checked against R2 when
    /// due; a saved download is drawn however old, and fetched again once stale.
    private func remember(_ stored: Stored, for cell: Cell) {
        remember(stored.features, for: cell, askedForLandside: stored.answersLandside, source: stored.source)
        // An index answer R2's current list now carries is checked at once.
        if stored.fromIndex { indexRecheckAt[cell] = manifestListsNow(cell) ? Self.now() : Self.emptyCellRecheckDate(cell) }
        expiresAt[cell] = stored.expires
        if stored.fromPages { pagesSourced.insert(cell) } else { pagesSourced.remove(cell) }
    }

    /// Whether the code running may still change this cell: not cancelled, not shut down, and (inside
    /// an operation) that operation is still the cell's registered one. Checked before every
    /// mutation that follows an `await`.
    private func owns(_ cell: Cell) -> Bool {
        guard !Task.isCancelled, !isShutDown else { return false }
        guard let id = Self.currentOperation else { return true }
        return operations[cell]?.id == id
    }

    private func remember(_ features: [IndoorFeature], for cell: Cell, askedForLandside: Bool, source: Source?) {
        cache[cell] = features
        sources[cell] = askedForLandside ? nil : source
        indexRecheckAt[cell] = nil
        expiresAt[cell] = nil
        retryAfter[cell] = nil
        provisionalOwners[cell] = nil
        revisionCounter += 1
        revisions[cell] = revisionCounter
        changed?()
        // Only provenance counts: a stray parking deck in an indoor-only answer doesn't make the
        // cell complete for an airport, and an indoor-only copy replacing an index answer isn't.
        if askedForLandside { landsideCells.insert(cell) } else { landsideCells.remove(cell) }
    }

    /// The one place a fetched answer lands: saved, then drawn, so the two always match.
    /// `pagesRetry`: the copy is (built on) a Pages one: saved stale, R2 asked again then.
    private func commit(_ data: Data, features: [IndoorFeature], answersLandside: Bool, for cell: Cell,
                        pagesRetry: Date? = nil, staleBase: (expires: Date, retry: Date?)? = nil) {
        // A cancelled or replaced operation saves and promotes nothing.
        guard owns(cell) else { return }
        let expires = staleBase?.expires
            ?? (pagesRetry == nil ? Self.now().addingTimeInterval(Self.downloadLifetime) : Date(timeIntervalSince1970: 0))
        let saved = Self.save(data, for: cell, answersLandside: answersLandside, expires: expires, pages: pagesRetry != nil)
        remember(features, for: cell, askedForLandside: answersLandside, source: saved ? .snapshot : .data(data))
        expiresAt[cell] = expires
        if let staleBase, pagesRetry == nil { retryAfter[cell] = staleBase.retry }
        if let pagesRetry {
            retryAfter[cell] = pagesRetry
            pagesSourced.insert(cell)
        } else {
            pagesSourced.remove(cell)
        }
    }

    /// A Pages copy, drawn while R2 is still asked. Only for a cell with nothing drawn: a stale
    /// copy on hand stays until there's a final answer.
    private func drawProvisional(_ stored: Stored, for cell: Cell) {
        guard cache[cell] == nil, owns(cell) else { return }
        remember(stored.features, for: cell, askedForLandside: stored.answersLandside, source: .data(stored.data))
        provisionalOwners[cell] = .some(Self.currentOperation)
    }

    /// The final answer, when it is a Pages copy (R2 didn't answer in time): saved already stale,
    /// so it is drawn offline but fetched again on the next visit after `retryDelay` and next launch.
    private func commitProvisional(_ stored: Stored, for cell: Cell) {
        commit(stored.data, features: stored.features, answersLandside: stored.answersLandside, for: cell,
               pagesRetry: Self.now().addingTimeInterval(Self.retryDelay))
    }

    /// R2 has no such cell: a Pages copy drawn meanwhile isn't accepted.
    private func isProvisional(_ cell: Cell) -> Bool { provisionalOwners.index(forKey: cell) != nil }

    private func dropProvisional(_ cell: Cell) {
        guard let owner = provisionalOwners[cell], owner == Self.currentOperation else { return }
        clearProvisional(cell)
    }

    /// An operation leaving (finished or retired): a Pages copy it drew and never settled goes with it.
    private func dropProvisional(of id: UUID, _ cell: Cell) {
        guard case let owner?? = provisionalOwners[cell], owner == id else { return }
        clearProvisional(cell)
    }

    private func clearProvisional(_ cell: Cell) {
        provisionalOwners[cell] = nil
        cache[cell] = nil
        sources[cell] = nil
        landsideCells.remove(cell)
        revisionCounter += 1
        revisions[cell] = revisionCounter
        changed?()
    }

    /// Lands a CDN answer: R2's is final, a Pages copy provisional.
    /// Whether it landed: a Pages copy never replaces a real (stale) copy already drawn; that is a
    /// failed refresh, and what's on screen stays.
    @discardableResult
    private func land(_ stored: Stored, for cell: Cell) -> Bool {
        if stored.provisional {
            if cache[cell] != nil, !isProvisional(cell) { return false }
            commitProvisional(stored, for: cell)
        } else {
            commit(stored.data, features: stored.features, answersLandside: stored.answersLandside, for: cell)
        }
        return true
    }

    /// A refresh or recheck that got no answer: what's drawn stays, tried again later.
    private func refreshFailed(_ cell: Cell) {
        guard owns(cell) else { return }
        retryAfter[cell] = Self.now().addingTimeInterval(Self.retryDelay)
    }

    /// R2 said 404: not asked again for a while; a stale copy on hand stays drawn until then.
    private func recordMiss(_ cell: Cell) {
        guard owns(cell) else { return }
        // R2 has no such cell: a copy that came from Pages isn't kept, in memory or on disk.
        if pagesSourced.contains(cell) { evictPages(cell) }
        let until = Self.now().addingTimeInterval(Self.missLifetime)
        misses[cell] = until
        if cache[cell] != nil, !isProvisional(cell) { retryAfter[cell] = until }
    }

    /// Removes a Pages-sourced copy R2 says doesn't exist.
    private func evictPages(_ cell: Cell) {
        pagesSourced.remove(cell)
        if let url = Self.snapshotURL(for: cell) { try? FileManager.default.removeItem(at: url) }
        cache[cell] = nil
        sources[cell] = nil
        expiresAt[cell] = nil
        retryAfter[cell] = nil
        provisionalOwners[cell] = nil
        landsideCells.remove(cell)
        revisionCounter += 1
        revisions[cell] = revisionCounter
        changed?()
    }

    private func missIsKnown(_ cell: Cell) -> Bool {
        misses[cell].map { Self.now() < $0 && $0.timeIntervalSince(Self.now()) <= Self.missLifetime } ?? false
    }

    /// The eight cells around `cell` — a terminal often spills over a cell edge.
    nonisolated static func neighbours(of cell: Cell) -> [Cell] {
        (-1...1).flatMap { dr in (-1...1).compactMap { dc in
            dr == 0 && dc == 0 ? nil : Cell(row: cell.row + dr, column: cell.column + dc)
        } }
    }

    /// Loads a cell only from what's bundled or already on disk — never the network, so
    /// neighbouring cells cost nothing.
    func loadStoredOnly(_ cell: Cell) {
        if cache[cell] == nil, let stored = Self.stored(cell) { remember(stored, for: cell) }
    }

    // MARK: Operations

    /// Starts a cell's operation, registered before anything suspends, and joins it.
    /// The operation the running code belongs to, so it only undoes its own provisional copy.
    @TaskLocal static var currentOperation: UUID?

    /// Starts a cell's operation with the caller's place among its waiters already reserved.
    private func start(_ work: Work, for cell: Cell, _ body: @escaping @Sendable (isolated IndoorMapService) async -> Void) -> Ticket {
        let id = UUID(), waiter = UUID()
        // A cancelled operation on this cell still winding down is waited out first.
        let draining = retiring.values.filter { $0.cell == cell }.map(\.task)
        let task = Task {
            for old in draining { await old.value }
            await Self.$currentOperation.withValue(id) { await body(self) }
            self.finished(cell, id)
        }
        var operation = Operation(id: id, work: work, task: task)
        operation.waiters.updateValue(nil, forKey: waiter)
        operations[cell] = operation
        return Ticket(cell: cell, op: id, waiter: waiter)
    }

    /// A place among the waiters of the cell's running operation, if there is one.
    private func reserve(_ cell: Cell) -> Ticket? {
        guard var operation = operations[cell] else { return nil }
        let waiter = UUID()
        operation.waiters.updateValue(nil, forKey: waiter)
        operations[cell] = operation
        return Ticket(cell: cell, op: operation.id, waiter: waiter)
    }

    /// Stops every operation (running or retiring) and the manifest fetch, blocks new ones, and
    /// waits until they have all exited (what's drawn stays, bar unsettled Pages copies).
    func shutdown() async {
        isShutDown = true
        while true {
            let tasks = operations.values.map(\.task) + retiring.values.map(\.task) + [manifestFetch].compactMap { $0 }
            if tasks.isEmpty { return }
            for task in tasks { task.cancel() }
            for task in tasks { await task.value }
        }
    }

    /// Operations still registered or retiring (tests).
    func activeOperationCount() -> Int { operations.count + retiring.count }

    private func finished(_ cell: Cell, _ id: UUID) {
        retiring[id] = nil
        dropProvisional(of: id, cell)
        guard let operation = operations[cell], operation.id == id else { return }
        operations[cell] = nil
        for case let waiter? in operation.waiters.values { waiter.resume() }
    }

    /// Waits for a cell's operation; returns at once when the waiter is cancelled. An operation
    /// nobody waits for any more is cancelled.
    private func join(_ ticket: Ticket) async {
        if Task.isCancelled { leave(ticket); return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard var operation = operations[ticket.cell], operation.id == ticket.op,
                      operation.waiters.index(forKey: ticket.waiter) != nil else { continuation.resume(); return }
                operation.waiters.updateValue(continuation, forKey: ticket.waiter)
                operations[ticket.cell] = operation
            }
        } onCancel: {
            Task { await self.leave(ticket) }
        }
    }

    private func leave(_ ticket: Ticket) {
        guard var operation = operations[ticket.cell], operation.id == ticket.op,
              let continuation = operation.waiters.removeValue(forKey: ticket.waiter) else { return }
        continuation?.resume()
        if !operation.waiters.isEmpty { operations[ticket.cell] = operation; return }
        // Nobody waits: retired in this turn, cancelled, its unsettled Pages copy dropped, and out
        // of the registry, so the next load starts afresh rather than joining work winding down.
        operation.task.cancel()
        operations[ticket.cell] = nil
        retiring[operation.id] = (ticket.cell, operation.task)
        dropProvisional(of: operation.id, ticket.cell)
    }

    /// A slot for one neighbour request; false when cancelled while waiting.
    private func acquireNeighbourSlot() async -> Bool {
        if Task.isCancelled { return false }
        if neighbourRequests < Self.neighbourRequestLimit { neighbourRequests += 1; return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { slotQueue.append((id, $0)) }
        } onCancel: {
            Task { await self.dropSlotWaiter(id) }
        }
    }

    private func releaseNeighbourSlot() {
        if slotQueue.isEmpty { neighbourRequests -= 1 } else { slotQueue.removeFirst().resume.resume(returning: true) }
    }

    private func dropSlotWaiter(_ id: UUID) {
        if let index = slotQueue.firstIndex(where: { $0.id == id }) { slotQueue.remove(at: index).resume.resume(returning: false) }
    }

    /// Loads neighbouring cells the way the camera's own cell loads, but from the CDN only (never
    /// Overpass: eight cells of it per pan would swamp it), at most `neighbourRequestLimit` requests
    /// at a time across the service. A venue outside the bundled core spills over cell edges;
    /// without this its other halves stay blank on a cold cache. Each is drawn as it lands (`onChange`).
    func loadNeighboursFromCDN(_ cells: [Cell]) async {
        guard RemoteFlags.allows(.indoorMaps), !Task.isCancelled, !isShutDown else { return }
        // Every waiter is reserved here, in one actor turn, before any of them suspends.
        var tickets: [Ticket] = []
        for cell in cells {
            if cache[cell] == nil, let stored = Self.stored(cell) { remember(stored, for: cell) }
            if hasLoaded(cell) { continue }
            if let ticket = reserve(cell) { tickets.append(ticket); continue }
            // A recent 404, for a stale copy too (it stays drawn meanwhile).
            if refreshDue(cell) != .recheck, missIsKnown(cell) { continue }
            tickets.append(start(.neighbour, for: cell) { await $0.fetchNeighbour(cell) })
        }
        await withTaskGroup(of: Void.self) { group in
            for ticket in tickets { group.addTask { await self.join(ticket) } }
        }
    }

    private func fetchNeighbour(_ cell: Cell) async {
        if refreshDue(cell) == .recheck { await recheckEmptyCell(cell, limited: true); return }
        switch manifestEntry(cell) {
        case .absent:
            if pagesSourced.contains(cell) { evictPages(cell) }   // R2's list says it isn't there
            return
        case .empty: return   // nothing on R2 to draw
        case .listed, .unknown: break
        }
        switch await fetchPublished(cell, limited: true, early: { self.drawProvisional($0, for: cell) }) {
        case .hit(let stored):
            if !land(stored, for: cell), !Task.isCancelled { refreshFailed(cell) }
        case .missing:
            recordMiss(cell)
            dropProvisional(cell)
        case .failed:
            if !Task.isCancelled { dropProvisional(cell) }
            if cache[cell] != nil, !Task.isCancelled { refreshFailed(cell) }
        }
    }

    /// An indexed empty cell is asked about on R2 (R2 only: an old empty Pages copy says nothing
    /// new) once its last check is old: a venue mapped since the build shows up without waiting
    /// for an app update. A 404 (or an empty copy) is the index confirmed, not asked again for a
    /// while; with no answer it stays empty and the check stays due, after a short wait.
    private func recheckEmptyCell(_ cell: Cell, limited: Bool = false) async {
        let answer: Published = switch manifestEntry(cell) {
        // R2's own list answers without asking about the cell.
        case .absent: .missing
        case .empty: .hit(Stored(features: [], answersLandside: true, data: Self.emptyCellData))
        case .listed, .unknown: await fetchPublished(cell, r2Only: true, limited: limited)
        }
        guard owns(cell) else { return }
        switch answer {
        case .hit(let stored) where !stored.features.isEmpty:
            Self.clearEmptyCellCheck(cell)
            commit(stored.data, features: stored.features, answersLandside: stored.answersLandside, for: cell)
        case .hit, .missing:
            Self.markEmptyCellChecked(cell)
            indexRecheckAt[cell] = Self.now().addingTimeInterval(Self.emptyCellRecheckInterval)
        case .failed:
            if !Task.isCancelled { refreshFailed(cell) }
        }
    }

    /// Loads a cell once. A failed request isn't cached, so the next camera move retries it.
    /// `includesLandside`: also ask for parking, rental cars, taxis and stations. Only near an
    /// airport, the one place they're drawn; a downtown cell would download every lot for nothing.
    func load(_ cell: Cell, includesLandside: Bool = false) async -> Bool {
        // Switched off from Kova Tower: nothing new is fetched. Plans already on screen stay.
        guard RemoteFlags.allows(.indoorMaps), !isShutDown else { return cache[cell] != nil }
        if cache[cell] == nil, let stored = Self.stored(cell) { remember(stored, for: cell) }
        // At most: someone else's operation, a recheck, a download, then the landside upgrade.
        for _ in 0..<5 {
            if hasLoaded(cell, includesLandside: includesLandside) { return true }
            // Cancelled (the camera moved on): nothing new is started or promoted.
            // Shut down (a recheck it waited on was cancelled, say): nothing new is started either.
            if Task.isCancelled || isShutDown { return false }
            // Another operation on this cell: its outcome is this one's when it asked for as much
            // (the airport's surroundings, or just the indoor plan this one wants too).
            if let running = operations[cell], let ticket = reserve(cell) {
                await join(ticket)
                if hasLoaded(cell, includesLandside: includesLandside) { return true }
                if case .full(let landside) = running.work, landside || !includesLandside { return false }
                continue
            }
            let refresh = refreshDue(cell)
            if refresh == .recheck {
                await join(start(.recheck, for: cell) { await $0.recheckEmptyCell(cell) })
                continue
            }
            // Already have a current indoor plan and only need the airport's surroundings: straight
            // to Overpass, since the CDN copy is the one that lacked them.
            let upgrading = cache[cell] != nil && refresh == nil && !isProvisional(cell)
            let ticket = start(.full(landside: includesLandside || upgrading), for: cell) {
                await $0.fetchAndRemember(cell, includesLandside: includesLandside, upgrading: upgrading)
            }
            await join(ticket)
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
        let result: Fetched
        switch outcome {
        case .answer(let fetched): result = fetched
        case .provisionalLanded: return   // a Pages copy is the answer for now
        case .nothing:
            // A cancelled or replaced operation counts nothing.
            if upgrading, owns(cell) { landsideFailures[cell, default: 0] += 1 }
            // Every real failure waits out the retry delay; a stale copy stays drawn meanwhile.
            if cache[cell] != nil, !Task.isCancelled { refreshFailed(cell) }
            return
        }
        // An upgrade adds to what was there: Overpass's elements win, and anything only the copy on
        // hand had (a CDN-only room) is kept. The merged cell is what's drawn now and what's saved
        // as the `_L` copy, in one write, so the next launch sees exactly this.
        // The base is exactly what this cell was drawn from (`sources`).
        let base: Data? = switch upgrading ? sources[cell] : nil {
        case .file(let url)?: (try? Data(contentsOf: url)) ?? Self.storedUpgradeBase(cell)
        case .snapshot?: Self.readSnapshot(cell)?.data ?? Self.storedUpgradeBase(cell)
        case .data(let data)?: data
        case nil: upgrading ? Self.storedUpgradeBase(cell) : nil
        }
        // Built on a Pages copy: R2's retry deadline carries through, not 14 fresh days.
        let pagesRetry = upgrading && pagesSourced.contains(cell) ? retryAfter[cell] ?? Self.now() : nil
        // Built on a stale copy (its refresh waiting out a retry): the merge stays stale, with that retry.
        let staleBase = upgrading ? expiresAt[cell].flatMap { $0 <= Self.now() ? ($0, retryAfter[cell]) : nil } : nil
        if upgrading, let base, let mergedData = Self.mergeElements(new: result.data, base: base),
           let merged = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: mergedData) {
            commit(mergedData, features: merged.features, answersLandside: true, for: cell, pagesRetry: pagesRetry, staleBase: staleBase)
        } else {
            // No base to merge with, or the merge failed: the answer itself is complete. When its
            // save fails the answer is held (`commit`): any cell can turn out to be at an airport
            // as the camera moves, and the upgrade must merge into what's drawn.
            commit(result.data, features: result.features, answersLandside: result.hasLandside, for: cell, pagesRetry: pagesRetry,
                   staleBase: staleBase)
        }
    }

    /// Plans built ahead of time for the venues in the directory (a nightly job in the
    /// waypoint-site repo runs the same query and publishes the cells), served from GitHub
    /// Pages' CDN: fast, keyless, and not at the mercy of the public Overpass servers.
    static let publishedPlansBaseURL = URL(string: "https://kovamaps.com/indoor/")!
    /// Every cell `Scripts/fetch_indoor_venues.py` builds (`IndoorCells/`), on Cloudflare R2 via
    /// `supabase/imports/publish_indoor.py`: the venues no longer bundled come from here first,
    /// then from the Pages copy above, then Overpass. Older builds read only the Pages copy.
    static let r2PlansBaseURL = URL(string: "https://tiles.kovamaps.com/indoor/v1/")!

    private func fetch(_ cell: Cell, includesLandside: Bool) async -> Outcome {
        // The CDN copy is returned at once, even at an airport: if it predates the landside query,
        // the next load upgrades it from Overpass while this one is already on screen.
        let listed = manifestEntry(cell)
        if listed == .absent, pagesSourced.contains(cell) { evictPages(cell) }   // R2's list says it isn't there
        if !missIsKnown(cell), listed != .absent {
            switch await fetchPublished(cell, early: { self.drawProvisional($0, for: cell) }) {
            case .hit(let published):
                if published.provisional { return land(published, for: cell) ? .provisionalLanded : .nothing }
                return .answer(Fetched(features: published.features, hasLandside: published.answersLandside, data: published.data))
            case .missing:
                // R2 has no such cell: a Pages copy drawn meanwhile goes before Overpass is asked.
                recordMiss(cell)
                dropProvisional(cell)
            case .failed: break
            }
        }
        if Task.isCancelled { return .nothing }
        guard let answer = await fetchFromOverpass(cell, includesLandside: includesLandside) else {
            if !Task.isCancelled { dropProvisional(cell) }
            return .nothing
        }
        return .answer(Fetched(features: answer.features, hasLandside: includesLandside, data: answer.data))
    }

    /// A CDN answer: a copy, "no such cell" (404: R2 carries every cell the build script made, so
    /// there is nothing to publish and Pages is skipped), or no answer at all.
    enum Published: Sendable { case hit(Stored), missing, failed }

    /// One deadline for both CDNs, on a monotonic clock, so a slow or trickling R2 and then Pages
    /// can't hold Overpass back for long.
    nonisolated(unsafe) static var publishedDeadline: TimeInterval = 6
    /// How long R2 has before the Pages copy is asked as well (or at once, when R2 fails sooner).
    nonisolated(unsafe) static var pagesHedgeDelay: TimeInterval = 1.5

    /// R2, hedged with Pages, inside one deadline that cancels whatever is still running.
    /// `r2Only`: no Pages (the empty-cell check). `limited`: each request takes a neighbour slot.
    /// A Pages copy is never final while R2 may still answer: it is handed to `early` to draw, and
    /// returned (marked provisional) only when R2 fails or the deadline passes.
    func fetchPublished(_ cell: Cell, r2Only: Bool = false, limited: Bool = false,
                        early: (Stored) -> Void = { _ in }) async -> Published {
        // A neighbour waits for a slot first; its budget starts once it has one.
        if limited {
            guard await acquireNeighbourSlot() else { return .failed }
        }
        // The slot is R2's request's: released as soon as it ends, so a Pages hedge queued behind
        // it gets the slot back (still under the same deadline).
        let deadline = ContinuousClock.now + .seconds(Self.publishedDeadline)
        let hedge = Self.pagesHedgeDelay
        enum Event: Sendable { case r2(Published), pages(Published), hedge, deadline }
        return await withTaskGroup(of: Event.self) { group in
            // R2 uses the slot taken above; the Pages hedge takes one of its own.
            group.addTask { .r2(await self.fetchEndpoint(cell, from: Self.r2PlansBaseURL, limited: false, heldSlot: limited)) }
            group.addTask { try? await Task.sleep(until: deadline, clock: .continuous); return .deadline }
            if !r2Only { group.addTask { try? await Task.sleep(for: .seconds(hedge)); return .hedge } }
            var pagesStarted = false, r2Done = false, pagesDone = false
            var pagesCopy: Stored?
            func fallback() -> Published { pagesCopy.map { .hit($0) } ?? .failed }
            func startPages() {
                guard !r2Only, !pagesStarted else { return }
                pagesStarted = true
                group.addTask { .pages(await self.fetchEndpoint(cell, from: Self.publishedPlansBaseURL, limited: limited)) }
            }
            defer { group.cancelAll() }
            while let event = await group.next() {
                // Cancelled: a Pages copy already drawn is kept (landed provisionally), not lost.
                if Task.isCancelled { return fallback() }
                switch event {
                case .deadline: return fallback()
                case .hedge: if !r2Done { startPages() }
                case .r2(let result):
                    r2Done = true
                    switch result {
                    case .hit, .missing: return result   // a 404 is authoritative: Pages is dropped
                    case .failed: if r2Only || pagesDone { return fallback() }; startPages()
                    }
                case .pages(let result):
                    pagesDone = true
                    if case .hit(var copy) = result {
                        copy.provisional = true
                        pagesCopy = copy
                        if r2Done { return fallback() }
                        early(copy)
                    } else if r2Done {
                        return .failed
                    }
                }
            }
            return fallback()
        }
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
    private struct Manifest: Decodable { let version: Int; let cells: [String: Bool] }
    private struct ManifestVersion: Decodable { let version: Int }
    private enum ManifestEntry { case unknown, absent, empty, listed }

    private static func decodeManifest(_ data: Data) -> [String: Bool]? {
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.version == manifestVersion else { return nil }
        return manifest.cells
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
        return manifestIsCurrent ? entry : .unknown
    }

    /// Saved less than a day ago (and not in the future: a clock gone back doesn't keep it current).
    private var manifestIsCurrent: Bool {
        manifestSavedAt.map { (0..<Self.manifestLifetime).contains(Self.now().timeIntervalSince($0)) } ?? false
    }

    /// Whether R2's current list carries this cell (no side effects).
    private func manifestListsNow(_ cell: Cell) -> Bool {
        guard Self.usesManifest, let manifest, manifestIsCurrent else { return false }
        return Self.entry(in: manifest, for: cell) == .listed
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
        guard !isShutDown else { return }
        let now = Self.now()
        if !manifestReadFromDisk {
            manifestReadFromDisk = true
            if let url = Self.manifestFileURL(), let data = try? Data(contentsOf: url),
               let saved = Self.decodeManifest(data) {
                manifest = saved
                manifestSavedAt = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            }
        }
        let due = !manifestIsCurrent
        guard due, manifestFetch == nil, manifestRetryAfter.map({ now >= $0 }) ?? true else { return }
        manifestFetch = Task { await self.fetchManifest() }
    }

    private func fetchManifest() async {
        defer { manifestFetch = nil }
        var request = URLRequest(url: Self.manifestURL)
        request.timeoutInterval = 15
        let reply = try? await session.data(for: request)
        let data = reply?.0 ?? Data()
        guard (reply?.1 as? HTTPURLResponse)?.statusCode == 200, let fetched = Self.decodeManifest(data) else {
            // A list of a format this build doesn't read won't change soon: a day, not ten minutes.
            let otherVersion = (try? JSONDecoder().decode(ManifestVersion.self, from: data))
                .map { $0.version != Self.manifestVersion } ?? false
            if !Task.isCancelled { manifestRetryAfter = Self.now().addingTimeInterval(otherVersion ? Self.manifestLifetime : 10 * 60) }
            return
        }
        manifest = fetched
        manifestSavedAt = Self.now()
        // Cells it was asked about that it now answers differently: their misses are forgotten and
        // the map asks again (a venue published since the last list shows without a pan).
        var changedCells = Set(manifestAnswers.filter { Self.entry(in: fetched, for: $0.key) != $0.value }.keys)
        // Every indexed empty cell the new list carries is checked at once (and the map told).
        changedCells.formUnion(indexRecheckAt.keys.filter { Self.entry(in: fetched, for: $0) == .listed })
        manifestAnswers = [:]
        for cell in changedCells {
            misses[cell] = nil
            if pagesSourced.contains(cell) || cache[cell] != nil { retryAfter[cell] = nil }
            // An indexed empty cell now listed: its check is due at once, the saved marker with it,
            // so the reload really asks R2.
            if indexRecheckAt[cell] != nil, Self.entry(in: fetched, for: cell) == .listed {
                indexRecheckAt[cell] = Self.now()
                Self.clearEmptyCellCheck(cell)
            }
        }
        if !changedCells.isEmpty { retry?(changedCells) }
        if let url = Self.manifestFileURL() {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Waits for a manifest fetch running now (tests).
    func manifestSettled() async {
        refreshManifestIfDue()
        await manifestFetch?.value
    }

    /// One CDN request: the answer only. Saving and drawing it is the cell's operation's job.
    /// `heldSlot`: a neighbour slot the caller already took, released when this request ends.
    private func fetchEndpoint(_ cell: Cell, from base: URL, limited: Bool, heldSlot: Bool = false) async -> Published {
        if limited {
            guard await acquireNeighbourSlot() else { return .failed }
        }
        defer { if limited || heldSlot { releaseNeighbourSlot() } }
        let url = base.appendingPathComponent("indoor_\(cell.row)_\(cell.column).json")
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.publishedDeadline
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, !Task.isCancelled else { return .failed }
        if http.statusCode == 404 { return .missing }
        guard http.statusCode == 200,
              let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data),
              response.remark == nil else { return .failed }
        let features = response.features
        Logger.navigation.info("Indoor map cell \(cell.row, privacy: .public),\(cell.column, privacy: .public): \(features.count, privacy: .public) published features")
        return .hit(Stored(features: features, answersLandside: response.landside == true, data: data))
    }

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
                Logger.navigation.info("Indoor map cell \(cell.row, privacy: .public),\(cell.column, privacy: .public): \(features.count, privacy: .public) features")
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
        way[indoor](\(b));nwr[level][shop](\(b));nwr[level][amenity](\(b));\
        nwr[repeat_on][shop](\(b));nwr[repeat_on][amenity](\(b));\
        way[highway=steps][level](\(b));node[highway=elevator][level](\(b));nwr[aeroway=gate](\(b));\
        way[aeroway=terminal](\(b));way[building=train_station](\(b));way[building=transportation](\(b));\
        rel[aeroway=terminal](\(b));rel[building=train_station](\(b));rel[building=transportation](\(b));\
        way[shop=mall](\(b));rel[shop=mall](\(b));\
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
        /// A Pages copy: the old query's, so drawn but not kept as final.
        var provisional = false
        /// When a downloaded copy goes stale; nil for the bundle's and the index's, which don't.
        var expires: Date? = nil
        /// Read from the cell's snapshot (whose file isn't plain JSON).
        var fromSnapshot = false
        /// The saved copy came from Pages (or is a landside upgrade of one): it keeps R2's retry.
        var fromPages = false
        var source: Source { fromSnapshot ? .snapshot : url.map(Source.file) ?? .data(data) }
    }

    /// Overpass JSON with `new`'s elements plus those only `base` had (same type and id: `new`
    /// wins), keeping `new`'s other keys.
    static func mergeElements(new: Data, base: Data) -> Data? {
        guard var top = (try? JSONSerialization.jsonObject(with: new)) as? [String: Any],
              let fresh = top["elements"] as? [[String: Any]],
              let old = ((try? JSONSerialization.jsonObject(with: base)) as? [String: Any])?["elements"] as? [[String: Any]]
        else { return nil }
        func key(_ element: [String: Any]) -> String { "\(element["type"] ?? "")/\(element["id"] ?? "")" }
        let have = Set(fresh.map(key))
        top["elements"] = fresh + old.filter { !have.contains(key($0)) }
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
    static let emptyCellData = Data(#"{"version":0.6,"landside":true,"elements":[]}"#.utf8)
    static let emptyIndoorOnlyCellData = Data(#"{"version":0.6,"elements":[]}"#.utf8)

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
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data().write(to: url, options: .atomic)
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
                       url: snapshotURL(for: cell), expires: snap.expires, fromSnapshot: true, fromPages: snap.pages)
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

    /// A copy saved by a build before snapshots (`row_col.json` / `row_col_L.json`): the newer of
    /// the two, drawn stale until a fresh copy replaces it. On equal dates (both stamped the epoch,
    /// say) the plain file wins, the explicit rule: it is the one that then still asks for its
    /// landside upgrade, so nothing is claimed that wasn't checked.
    private static func legacyStored(_ cell: Cell) -> Stored? {
        let candidates = [true, false].compactMap { landside -> (Date, Stored)? in
            guard let url = cacheURL(for: cell, answersLandside: landside), let data = try? Data(contentsOf: url),
                  let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data), response.remark == nil,
                  let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            else { return nil }
            return (modified, Stored(features: response.features, answersLandside: landside || response.landside == true,
                                     data: data, url: url, expires: Date(timeIntervalSince1970: 0)))
        }
        // `[true, false]`: on a tie the later candidate, the plain file, is `max`'s pick; made explicit.
        return candidates.max { a, b in a.0 != b.0 ? a.0 < b.0 : a.1.url?.lastPathComponent.hasSuffix("_L.json") == true }?.1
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

    struct Snapshot { let data: Data; let landside: Bool; let expires: Date; var pages = false }
    /// `pages`: where it came from, Pages (true) or R2/Overpass/bundle (absent or false).
    private struct SnapshotMeta: Codable { let v: Int; let landside: Bool; let expires: Double; let build: String; var pages: Bool? = nil }
    private static let currentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"

    /// A snapshot saved by another build is stale: its query may predate this one's.
    static func readSnapshot(_ cell: Cell) -> Snapshot? {
        guard let url = snapshotURL(for: cell), let raw = try? Data(contentsOf: url),
              let newline = raw.firstIndex(of: 0x0A),
              let meta = try? JSONDecoder().decode(SnapshotMeta.self, from: raw[..<newline]), meta.v == 1 else { return nil }
        let expires = meta.build == currentBuild ? Date(timeIntervalSince1970: meta.expires) : Date(timeIntervalSince1970: 0)
        return Snapshot(data: Data(raw[raw.index(after: newline)...]), landside: meta.landside, expires: expires,
                        pages: meta.pages ?? false)
    }

    /// Whether it was saved.
    @discardableResult
    private static func save(_ data: Data, for cell: Cell, answersLandside: Bool, expires: Date, pages: Bool) -> Bool {
        guard let url = snapshotURL(for: cell),
              let meta = try? JSONEncoder().encode(SnapshotMeta(v: 1, landside: answersLandside,
                                                                 expires: expires.timeIntervalSince1970, build: currentBuild,
                                                                 pages: pages ? true : nil))
        else { return false }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? (meta + Data([0x0A]) + data).write(to: url, options: .atomic)) != nil else { return false }
        // Migrated: the files from before snapshots are no longer read.
        for landside in [true, false] {
            if let old = cacheURL(for: cell, answersLandside: landside) { try? FileManager.default.removeItem(at: old) }
        }
        return true
    }

    private static let endpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://maps.mail.ru/osm/tools/overpass/api/interpreter",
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
            Logger.navigation.error("Indoor map fetch failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
