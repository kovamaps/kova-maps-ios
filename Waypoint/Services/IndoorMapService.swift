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
    private var inFlight: [Cell: Task<[IndoorFeature]?, Never>] = [:]
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func cachedFeatures(in cells: [Cell]) -> [IndoorFeature] {
        cells.flatMap { cache[$0] ?? [] }
    }

    func hasLoaded(_ cell: Cell) -> Bool { cache[cell] != nil }

    /// The eight cells around `cell` — a terminal often spills over a cell edge.
    nonisolated static func neighbours(of cell: Cell) -> [Cell] {
        (-1...1).flatMap { dr in (-1...1).compactMap { dc in
            dr == 0 && dc == 0 ? nil : Cell(row: cell.row + dr, column: cell.column + dc)
        } }
    }

    /// Loads a cell only from what's bundled or already on disk — never the network, so
    /// neighbouring cells cost nothing.
    func loadStoredOnly(_ cell: Cell) {
        if cache[cell] == nil, let stored = Self.stored(cell) { cache[cell] = stored }
    }

    /// Loads a cell once. A failed request isn't cached, so the next camera move retries it.
    /// `includesLandside`: also ask for parking, rental cars, taxis and stations. Only near an
    /// airport, the one place they're drawn; a downtown cell would download every lot for nothing.
    func load(_ cell: Cell, includesLandside: Bool = false) async -> Bool {
        // Switched off from Kova Tower: nothing new is fetched. Plans already on screen stay.
        guard RemoteFlags.allows(.indoorMaps) else { return cache[cell] != nil }
        if cache[cell] != nil { return true }
        if let stored = Self.stored(cell) {
            cache[cell] = stored
            return true
        }
        if let running = inFlight[cell] { return await running.value != nil }
        let task = Task { await self.fetch(cell, includesLandside: includesLandside) }
        inFlight[cell] = task
        let result = await task.value
        inFlight[cell] = nil
        guard let result else { return false }
        cache[cell] = result
        return true
    }

    /// Plans built ahead of time for the venues in the directory (a nightly job in the
    /// waypoint-site repo runs the same query and publishes the cells), served from GitHub
    /// Pages' CDN: fast, keyless, and not at the mercy of the public Overpass servers.
    static let publishedPlansBaseURL = URL(string: "https://kovamaps.com/indoor/")!

    private func fetch(_ cell: Cell, includesLandside: Bool) async -> [IndoorFeature]? {
        if let published = await fetchPublished(cell) { return published }
        return await fetchFromOverpass(cell, includesLandside: includesLandside)
    }

    private func fetchPublished(_ cell: Cell) async -> [IndoorFeature]? {
        let url = Self.publishedPlansBaseURL.appendingPathComponent("indoor_\(cell.row)_\(cell.column).json")
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let features = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data).features else { return nil }
        Logger.navigation.info("Indoor map cell \(cell.row, privacy: .public),\(cell.column, privacy: .public): \(features.count, privacy: .public) published features")
        Self.save(data, for: cell)
        return features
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
            if let data = await request(query, endpoint: endpoint),
               let features = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data).features {
                Logger.navigation.info("Indoor map cell \(cell.row, privacy: .public),\(cell.column, privacy: .public): \(features.count, privacy: .public) features")
                Self.save(data, for: cell)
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
    private static func stored(_ cell: Cell) -> [IndoorFeature]? {
        let name = "indoor_\(cell.row)_\(cell.column)"
        let bundled = Bundle.main.url(forResource: name, withExtension: "json")
        let cached = cacheURL(for: cell).flatMap { url -> URL? in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) < 14 * 24 * 3600 else { return nil }
            return url
        }
        // A cell this build ships wins over one saved before it: an update that rebuilt an
        // airport's cells mustn't wait out a two-week-old copy fetched with the old query.
        let bundledDate = bundled.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        let cachedDate = cached.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        let cacheIsStale = bundledDate != nil && (cachedDate ?? .distantPast) < bundledDate!
        for url in (cacheIsStale ? [bundled] : [cached, bundled]).compactMap({ $0 }) {
            if let data = try? Data(contentsOf: url),
               let features = try? JSONDecoder().decode(OverpassIndoorResponse.self, from: data).features {
                return features
            }
        }
        return nil
    }

    private static func cacheURL(for cell: Cell) -> URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("IndoorMaps/\(cell.row)_\(cell.column).json")
    }

    private static func save(_ data: Data, for cell: Cell) {
        guard let url = cacheURL(for: cell) else { return }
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
