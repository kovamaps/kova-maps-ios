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
    /// Loads running, and whether each asked for the airport's surroundings.
    private var inFlight: [Cell: (task: Task<Void, Never>, includesLandside: Bool)] = [:]

    /// A fetched cell, and whether it answers the landside query (Overpass asked with it) rather
    /// than coming from a CDN copy that may predate it.
    private struct Fetched { let features: [IndoorFeature]; let hasLandside: Bool; let data: Data; let savedTo: URL? }
    /// Bumped each time a cell's contents change, so a neighbourhood worked out from them is
    /// known to be stale.
    private var revisions: [Cell: Int] = [:]
    private var revisionCounter = 0
    /// Where each cell still owed its airport surroundings was drawn from, so its upgrade merges
    /// into exactly that: the file it was read from (the bundle, or a saved copy whatever its
    /// age by now), or the answer itself when saving it failed. Nothing is held for complete cells.
    enum Source: Sendable { case file(URL), data(Data) }
    private var sources: [Cell: Source] = [:]
    /// Cells answered from the empty-cell index whose R2 check is due (none in the last
    /// `emptyCellRecheckInterval`): drawn empty at once, then asked about once this session.
    private var pendingRecheck: Set<Cell> = []
    /// CDN-only loads of neighbouring cells running now, so a load of the same cell waits for one.
    private var publishedInFlight: [Cell: Task<Void, Never>] = [:]
    private var lastNeighbourhood: (key: [Cell: Int], cells: [Cell], value: IndoorViewModel.Neighbourhood)?
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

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

    func hasLoaded(_ cell: Cell, includesLandside: Bool = false) -> Bool {
        cache[cell] != nil && !pendingRecheck.contains(cell) && (!includesLandside || landsideCells.contains(cell) || landsideFailures[cell, default: 0] >= 2)
    }

    /// A stored answer: from the empty-cell index, it is drawn now and checked against R2 when due.
    private func remember(_ stored: Stored, for cell: Cell) {
        remember(stored.features, for: cell, askedForLandside: stored.answersLandside, source: stored.source)
        if stored.fromIndex, Self.emptyCellCheckIsDue(cell) { pendingRecheck.insert(cell) }
    }

    private func remember(_ features: [IndoorFeature], for cell: Cell, askedForLandside: Bool, source: Source?) {
        cache[cell] = features
        sources[cell] = askedForLandside ? nil : source
        revisionCounter += 1
        revisions[cell] = revisionCounter
        // Only provenance counts: a stray parking deck in an indoor-only answer doesn't make the
        // cell complete for an airport.
        if askedForLandside { landsideCells.insert(cell) }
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

    /// Loads neighbouring cells the way the camera's own cell loads, but from the CDN only (never
    /// Overpass: eight cells of it per pan would swamp it), a few at a time. A venue outside the
    /// bundled core spills over cell edges; without this its other halves stay blank on a cold cache.
    func loadNeighboursFromCDN(_ cells: [Cell], maxConcurrent: Int = 3) async {
        guard RemoteFlags.allows(.indoorMaps) else { return }
        let wanted = cells.filter { !hasLoaded($0) }
        await withTaskGroup(of: Void.self) { group in
            var next = wanted.makeIterator()
            for _ in 0..<maxConcurrent { if let cell = next.next() { group.addTask { await self.loadFromCDN(cell) } } }
            while await group.next() != nil {
                if Task.isCancelled { group.cancelAll(); return }
                if let cell = next.next() { group.addTask { await self.loadFromCDN(cell) } }
            }
        }
    }

    private func loadFromCDN(_ cell: Cell) async {
        if cache[cell] == nil, let stored = Self.stored(cell) { remember(stored, for: cell) }
        if hasLoaded(cell) || Task.isCancelled { return }
        if let running = publishedInFlight[cell] { await running.value; return }
        if inFlight[cell] != nil { return }
        let task = Task { await self.fetchFromCDNAndRemember(cell) }
        publishedInFlight[cell] = task
        await task.value
    }

    private func fetchFromCDNAndRemember(_ cell: Cell) async {
        defer { publishedInFlight[cell] = nil }
        if pendingRecheck.contains(cell) { await recheckEmptyCell(cell); return }
        if case .hit(let stored) = await fetchPublished(cell), cache[cell] == nil {
            remember(stored.features, for: cell, askedForLandside: stored.answersLandside, source: stored.source)
        }
    }

    /// An indexed empty cell is asked about on R2 once its last check is old: a venue mapped since
    /// the build shows up without waiting for an app update. Offline it stays empty, asked again
    /// next session; a 404 (or an empty copy) is the index confirmed, and not asked again for a while.
    private func recheckEmptyCell(_ cell: Cell) async {
        let result = await fetchPublished(cell)
        pendingRecheck.remove(cell)
        switch result {
        case .hit(let stored) where !stored.features.isEmpty:
            Self.clearEmptyCellCheck(cell)
            remember(stored.features, for: cell, askedForLandside: stored.answersLandside, source: stored.source)
        case .hit, .missing:
            Self.markEmptyCellChecked(cell)
            revisionCounter += 1
            revisions[cell] = revisionCounter
        case .failed:
            break
        }
    }

    /// Loads a cell once. A failed request isn't cached, so the next camera move retries it.
    /// `includesLandside`: also ask for parking, rental cars, taxis and stations. Only near an
    /// airport, the one place they're drawn; a downtown cell would download every lot for nothing.
    func load(_ cell: Cell, includesLandside: Bool = false) async -> Bool {
        // Switched off from Kova Tower: nothing new is fetched. Plans already on screen stay.
        guard RemoteFlags.allows(.indoorMaps) else { return cache[cell] != nil }
        if hasLoaded(cell, includesLandside: includesLandside) { return true }
        if cache[cell] == nil, let stored = Self.stored(cell) {
            remember(stored, for: cell)
            if hasLoaded(cell, includesLandside: includesLandside) { return true }
        }
        // Another load of this cell is running: wait for it to finish, cache written and all. If it
        // asked for as much as this one (the airport's surroundings, or just the indoor plan this
        // one wants too), its outcome is this one's; if it asked for less, go on and ask for more.
        if let running = publishedInFlight[cell] {
            await running.value
            if hasLoaded(cell, includesLandside: includesLandside) { return true }
        }
        if pendingRecheck.contains(cell) {
            await recheckEmptyCell(cell)
            if hasLoaded(cell, includesLandside: includesLandside) { return true }
        }
        while let running = inFlight[cell] {
            await running.task.value
            if hasLoaded(cell, includesLandside: includesLandside) { return true }
            if running.includesLandside || !includesLandside { return false }
        }
        // Already have the indoor plan and only need the airport's surroundings: straight to
        // Overpass, since the CDN copy is the one that lacked them.
        let upgrading = cache[cell] != nil
        // The shared task fetches and commits to the cache, so whoever waits on it sees the result.
        let task = Task { await self.fetchAndRemember(cell, includesLandside: includesLandside, upgrading: upgrading) }
        inFlight[cell] = (task, includesLandside || upgrading)
        await task.value
        return hasLoaded(cell, includesLandside: includesLandside)
    }

    /// One fetch of a cell and what it leaves in the cache: the shared work of `load`.
    private func fetchAndRemember(_ cell: Cell, includesLandside: Bool, upgrading: Bool) async {
        // Done (cache written or not) once this returns: no longer in flight.
        defer { inFlight[cell] = nil }
        let fetched: Fetched?
        if upgrading {
            // Not saved here: the merged cell is, below, in one write.
            fetched = await fetchFromOverpass(cell, includesLandside: true, persist: false)
                .map { Fetched(features: $0.features, hasLandside: true, data: $0.data, savedTo: nil) }
        } else {
            fetched = await fetch(cell, includesLandside: includesLandside)
        }
        guard let result = fetched else {
            if upgrading { landsideFailures[cell, default: 0] += 1 }
            return
        }
        // An upgrade adds to what was there: Overpass's elements win, and anything only the copy on
        // hand had (a CDN-only room) is kept. The merged cell is what's drawn now and what's saved
        // as the `_L` copy, in one write, so the next launch sees exactly this.
        // The base is exactly what this cell was drawn from (`sources`).
        let base: Data? = switch upgrading ? sources[cell] : nil {
        case .file(let url)?: (try? Data(contentsOf: url)) ?? Self.storedUpgradeBase(cell)
        case .data(let data)?: data
        case nil: upgrading ? Self.storedUpgradeBase(cell) : nil
        }
        if upgrading, let base, let mergedData = Self.mergeElements(new: result.data, base: base),
           let merged = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: mergedData) {
            Self.save(mergedData, for: cell, answersLandside: true)
            remember(merged.features, for: cell, askedForLandside: true, source: nil)
        } else {
            // No base to merge with, or the merge failed: Overpass's own answer is complete.
            if upgrading { Self.save(result.data, for: cell, answersLandside: true) }
            // When its save failed, the answer itself is held: any cell can turn out to be at an
            // airport as the camera moves (an indoor-only load first, a landside upgrade later),
            // and the upgrade must merge into what's drawn. Saves seldom fail, so this seldom costs.
            remember(result.features, for: cell, askedForLandside: result.hasLandside,
                     source: result.savedTo.map(Source.file) ?? .data(result.data))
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

    private func fetch(_ cell: Cell, includesLandside: Bool) async -> Fetched? {
        // The CDN copy is returned at once, even at an airport: if it predates the landside query,
        // the next load upgrades it from Overpass while this one is already on screen.
        if case .hit(let published) = await fetchPublished(cell) {
            return Fetched(features: published.features, hasLandside: published.answersLandside, data: published.data,
                           savedTo: published.url)
        }
        return await fetchFromOverpass(cell, includesLandside: includesLandside)
            .map { Fetched(features: $0.features, hasLandside: includesLandside, data: $0.data, savedTo: $0.savedTo) }
    }

    /// A CDN answer: a copy, "no such cell" (404: R2 carries every cell the build script made, so
    /// there is nothing to publish and Pages is skipped), or no answer at all.
    enum Published: Sendable { case hit(Stored), missing, failed }

    /// One deadline for both CDNs, so a slow R2 and then Pages can't hold Overpass back for long.
    nonisolated(unsafe) static var publishedDeadline: TimeInterval = 6
    /// How long R2 has before the Pages copy is asked as well (or at once, when R2 fails sooner).
    nonisolated(unsafe) static var pagesHedgeDelay: TimeInterval = 1.5

    func fetchPublished(_ cell: Cell) async -> Published {
        let start = Date()
        let deadline = Self.publishedDeadline
        func remaining() -> TimeInterval { max(0.5, deadline - Date().timeIntervalSince(start)) }
        // nil: the hedge timer.
        return await withTaskGroup(of: (fromR2: Bool, result: Published)?.self) { group in
            group.addTask { (true, await self.fetchPublished(cell, from: Self.r2PlansBaseURL, timeout: deadline)) }
            group.addTask { try? await Task.sleep(for: .seconds(Self.pagesHedgeDelay)); return nil }
            var pagesStarted = false
            var r2Missing = false
            func startPages() {
                guard !pagesStarted else { return }
                pagesStarted = true
                let timeout = remaining()
                group.addTask { (false, await self.fetchPublished(cell, from: Self.publishedPlansBaseURL, timeout: timeout)) }
            }
            while let item = await group.next() {
                guard let item else {
                    if !r2Missing { startPages() }
                    continue
                }
                if case .hit = item.result { group.cancelAll(); return item.result }
                if item.fromR2 {
                    if case .missing = item.result {
                        r2Missing = true
                        if !pagesStarted { group.cancelAll(); return .missing }
                    } else if !Task.isCancelled {
                        startPages()
                    }
                }
            }
            return r2Missing ? .missing : .failed
        }
    }

    private func fetchPublished(_ cell: Cell, from base: URL, timeout: TimeInterval) async -> Published {
        let url = base.appendingPathComponent("indoor_\(cell.row)_\(cell.column).json")
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return .failed }
        if http.statusCode == 404 { return .missing }
        guard http.statusCode == 200,
              let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data),
              response.remark == nil else { return .failed }
        let features = response.features
        Logger.navigation.info("Indoor map cell \(cell.row, privacy: .public),\(cell.column, privacy: .public): \(features.count, privacy: .public) published features")
        let saved = Self.save(data, for: cell, answersLandside: response.landside == true)
        return .hit(Stored(features: features, answersLandside: response.landside == true, data: data, url: saved))
    }

    private func fetchFromOverpass(_ cell: Cell, includesLandside: Bool, persist: Bool = true) async
        -> (features: [IndoorFeature], data: Data, savedTo: URL?)? {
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
                let saved = persist ? Self.save(data, for: cell, answersLandside: includesLandside) : nil
                return (features, data, saved)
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
        var source: Source { url.map(Source.file) ?? .data(data) }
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
    nonisolated static let emptyCells: Set<String> = Set(emptyIndex.filter { !$0.hasSuffix("/i") })
    nonisolated static let emptyIndoorOnlyCells: Set<String> = Set(emptyIndex.filter { $0.hasSuffix("/i") }.map { String($0.dropLast(2)) })
    private nonisolated static let emptyIndex: [String] = {
        guard let url = Bundle.main.url(forResource: "IndoorEmptyCells", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let names = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return names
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
        guard let url = emptyCellCheckURL(for: cell),
              let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        else { return true }
        return Date().timeIntervalSince(modified) >= emptyCellRecheckInterval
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
        func fresh(_ url: URL?) -> URL? {
            guard let url, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) < 14 * 24 * 3600 else { return nil }
            return url
        }
        func read(_ url: URL?) -> (OverpassIndoorResponse, Data, URL)? {
            guard let url, let data = try? Data(contentsOf: url),
                  let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data),
                  response.remark == nil else { return nil }
            return (response, data, url)
        }
        // A saved landside copy is complete on its own (an upgrade is saved merged, in one
        // write); then the bundle's when it has the airport's surroundings and the saved copy
        // doesn't (offline, an indoor-only download must not hide the bundled garages and
        // stations); then a saved indoor-only copy; then the bundle's.
        if let (response, data, url) = read(fresh(cacheURL(for: cell, answersLandside: true))) {
            return Stored(features: response.features, answersLandside: true, data: data, url: url)
        }
        let saved = read(fresh(cacheURL(for: cell, answersLandside: false)))
        let bundle = saved == nil || saved?.0.landside != true ? read(bundled) : nil
        let pick = bundle?.0.landside == true && saved?.0.landside != true ? bundle : (saved ?? bundle)
        guard let (response, data, url) = pick else {
            let key = "\(cell.row)_\(cell.column)"
            if emptyCells.contains(key) { return Stored(features: [], answersLandside: true, data: emptyCellData, fromIndex: true) }
            if emptyIndoorOnlyCells.contains(key) {
                return Stored(features: [], answersLandside: false, data: emptyIndoorOnlyCellData, fromIndex: true)
            }
            return nil
        }
        return Stored(features: response.features, answersLandside: response.landside == true, data: data, url: url)
    }

    /// What an upgrade merges into when the cell's source is unknown or unreadable: the saved
    /// plain copy, however old, else the bundle's.
    static func storedUpgradeBase(_ cell: Cell) -> Data? {
        let plain = cacheURL(for: cell, answersLandside: false).flatMap { try? Data(contentsOf: $0) }
        let bundled = bundledURL(for: cell).flatMap { try? Data(contentsOf: $0) }
        return plain ?? bundled
    }

    /// Cells saved by an earlier build were fetched with its query; an update that rebuilt an
    /// airport's cells mustn't wait out a two-week-old copy of the old ones. Once per build, the
    /// saved cells go and the bundle (or a fresh fetch) takes over.
    private static let clearedForThisBuild: Void = {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let key = "IndoorMapsCacheBuild"
        guard UserDefaults.standard.string(forKey: key) != build,
              let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.removeItem(at: base.appendingPathComponent("IndoorMaps"))
        UserDefaults.standard.set(build, forKey: key)
    }()

    /// Tests point the saved cells at a folder of their own, so neither a copy the app saved on the
    /// same simulator nor another test's can decide what they read. Set only from tests, which run
    /// one at a time.
    nonisolated(unsafe) static var cacheDirectoryOverride: URL?

    /// Cells saved from a landside query get their own name (`_L`), so the answer is known to be
    /// complete next time even when the cell has no garage or station in it.
    static func cacheURL(for cell: Cell, answersLandside: Bool) -> URL? {
        let base: URL
        if let override = cacheDirectoryOverride {
            base = override
        } else {
            _ = clearedForThisBuild
            guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
            base = caches
        }
        return base.appendingPathComponent("IndoorMaps/\(cell.row)_\(cell.column)\(answersLandside ? "_L" : "").json")
    }

    /// Where it was saved, or nil when it couldn't be.
    @discardableResult
    private static func save(_ data: Data, for cell: Cell, answersLandside: Bool) -> URL? {
        guard let url = cacheURL(for: cell, answersLandside: answersLandside) else { return nil }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: url, options: .atomic)) != nil ? url : nil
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
