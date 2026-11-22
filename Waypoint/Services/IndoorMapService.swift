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
    private var inFlight: [Cell: Task<Fetched?, Never>] = [:]

    /// A fetched cell, and whether it answers the landside query (Overpass asked with it) rather
    /// than coming from a CDN copy that may predate it.
    private struct Fetched { let features: [IndoorFeature]; let hasLandside: Bool }
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func cachedFeatures(in cells: [Cell]) -> [IndoorFeature] {
        cells.flatMap { cache[$0] ?? [] }
    }

    func hasLoaded(_ cell: Cell, includesLandside: Bool = false) -> Bool {
        cache[cell] != nil && (!includesLandside || landsideCells.contains(cell) || landsideFailures[cell, default: 0] >= 2)
    }

    private func remember(_ features: [IndoorFeature], for cell: Cell, askedForLandside: Bool) {
        cache[cell] = features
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
        if cache[cell] == nil, let stored = Self.stored(cell) {
            remember(stored.features, for: cell, askedForLandside: stored.answersLandside)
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
            remember(stored.features, for: cell, askedForLandside: stored.answersLandside)
            if hasLoaded(cell, includesLandside: includesLandside) { return true }
        }
        if let running = inFlight[cell] {
            _ = await running.value
            return hasLoaded(cell, includesLandside: includesLandside)
        }
        // Already have the indoor plan and only need the airport's surroundings: straight to
        // Overpass, since the CDN copy is the one that lacked them.
        let upgrading = cache[cell] != nil
        let task = Task { () -> Fetched? in
            if upgrading {
                return await self.fetchFromOverpass(cell, includesLandside: true)
                    .map { Fetched(features: $0, hasLandside: true) }
            }
            return await self.fetch(cell, includesLandside: includesLandside)
        }
        inFlight[cell] = task
        let result = await task.value
        inFlight[cell] = nil
        guard let result else {
            if upgrading { landsideFailures[cell, default: 0] += 1 }
            return hasLoaded(cell, includesLandside: includesLandside)
        }
        // An upgrade adds to what was there for this session. The `_L` copy saved for next time
        // is Overpass's own answer, which is complete (partial answers, with a remark, are never
        // returned here).
        let merged: [IndoorFeature]
        if upgrading, let existing = cache[cell] {
            let fresh = Set(result.features.map(\.id))
            merged = result.features + existing.filter { !fresh.contains($0.id) }
        } else {
            merged = result.features
        }
        remember(merged, for: cell, askedForLandside: result.hasLandside)
        return hasLoaded(cell, includesLandside: includesLandside)
    }

    /// Plans built ahead of time for the venues in the directory (a nightly job in the
    /// waypoint-site repo runs the same query and publishes the cells), served from GitHub
    /// Pages' CDN: fast, keyless, and not at the mercy of the public Overpass servers.
    static let publishedPlansBaseURL = URL(string: "https://kovamaps.com/indoor/")!

    private func fetch(_ cell: Cell, includesLandside: Bool) async -> Fetched? {
        // The CDN copy is returned at once, even at an airport: if it predates the landside query,
        // the next load upgrades it from Overpass while this one is already on screen.
        if let published = await fetchPublished(cell) {
            return Fetched(features: published.features, hasLandside: published.answersLandside)
        }
        return await fetchFromOverpass(cell, includesLandside: includesLandside)
            .map { Fetched(features: $0, hasLandside: includesLandside) }
    }

    private func fetchPublished(_ cell: Cell) async -> Stored? {
        let url = Self.publishedPlansBaseURL.appendingPathComponent("indoor_\(cell.row)_\(cell.column).json")
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data),
              response.remark == nil else { return nil }
        let features = response.features
        Logger.navigation.info("Indoor map cell \(cell.row, privacy: .public),\(cell.column, privacy: .public): \(features.count, privacy: .public) published features")
        Self.save(data, for: cell, answersLandside: response.landside == true)
        return Stored(features: features, answersLandside: response.landside == true)
    }

    private func fetchFromOverpass(_ cell: Cell, includesLandside: Bool) async -> [IndoorFeature]? {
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
                Self.save(data, for: cell, answersLandside: includesLandside)
                return features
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
        rel[aeroway=terminal](\(b));rel[building=train_station](\(b));rel[building=transportation](\(b));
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
    struct Stored { let features: [IndoorFeature]; let answersLandside: Bool }

    static func stored(_ cell: Cell) -> Stored? {
        let name = "indoor_\(cell.row)_\(cell.column)"
        let bundled = Bundle.main.url(forResource: name, withExtension: "json")
        func fresh(_ url: URL?) -> URL? {
            guard let url, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) < 14 * 24 * 3600 else { return nil }
            return url
        }
        func read(_ url: URL?) -> OverpassIndoorResponse? {
            guard let url, let data = try? Data(contentsOf: url),
                  let response = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data),
                  response.remark == nil else { return nil }
            return response
        }
        // The indoor base: a saved copy, else the bundle's.
        let landside = read(fresh(cacheURL(for: cell, answersLandside: true)))
        // The plain copy is re-dated whenever a landside copy is laid over it (`save`), so the
        // two age together; an expired one stays expired.
        let base = read(fresh(cacheURL(for: cell, answersLandside: false))) ?? read(bundled)
        // A saved landside answer is laid over the base, as the upgrade was in memory: its
        // features win, and anything only the base had (a CDN-only room) is kept.
        if let landside {
            let fresh = landside.features
            let ids = Set(fresh.map(\.id))
            return Stored(features: fresh + (base?.features ?? []).filter { !ids.contains($0.id) }, answersLandside: true)
        }
        guard let base else { return nil }
        return Stored(features: base.features, answersLandside: base.landside == true)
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

    /// Cells saved from a landside query get their own name (`_L`), so the answer is known to be
    /// complete next time even when the cell has no garage or station in it.
    static func cacheURL(for cell: Cell, answersLandside: Bool) -> URL? {
        _ = clearedForThisBuild
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("IndoorMaps/\(cell.row)_\(cell.column)\(answersLandside ? "_L" : "").json")
    }

    private static func save(_ data: Data, for cell: Cell, answersLandside: Bool) {
        guard let url = cacheURL(for: cell, answersLandside: answersLandside) else { return }
        // A landside copy is laid over the plain one: they age together, so the plain copy's rooms
        // can't expire from under a landside copy that still counts as complete.
        // Only a copy that's still fresh (the base the upgrade was laid over): an expired one is
        // not revived by a standalone landside download. Re-dated after the write succeeds.
        let plain = answersLandside ? cacheURL(for: cell, answersLandside: false) : nil
        let plainIsFresh = plain.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
            .map { Date().timeIntervalSince($0) < 14 * 24 * 3600 } ?? false
        defer {
            if plainIsFresh, let plain, FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: plain.path)
            }
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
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
