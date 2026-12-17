import CoreLocation
import Foundation
import OSLog

/// Bound each layer separately so bus traffic cannot evict all rail coverage.
struct TransitCellCache<Value> {
    private var cells: [TransitNetwork.Cell: Value] = [:]
    private var order: [TransitNetwork.Cell] = []

    subscript(cell: TransitNetwork.Cell) -> Value? { cells[cell] }

    mutating func store(_ value: Value, for cell: TransitNetwork.Cell) {
        if cells.updateValue(value, forKey: cell) == nil { order.append(cell) }
        if order.count > 24 { cells[order.removeFirst()] = nil }
    }
}

/// Transit outside New York, from our own database: stations, bus stops and rail lines for
/// whichever part of the country the Transit map is looking at.
///
/// New York's system is bundled with the app. Everywhere else is a table that grows by adding
/// an agency's public timetable to the import, with no app update: Florida first (SunRail and
/// LYNX in Orlando, then Tampa, Miami, Jacksonville and the rest of the state).
@MainActor
@Observable
final class TransitDirectory {
    private(set) var stations: [TransitStop] = []
    private(set) var busStops: [TransitStop] = []
    private(set) var lines: [TransitLine] = []

    @ObservationIgnored private var railCells = TransitCellCache<(stops: [TransitStop], lines: [TransitLine])>()
    @ObservationIgnored private var busCells = TransitCellCache<[TransitStop]>()
    @ObservationIgnored private var loading: Set<TransitNetwork.Cell> = []
    @ObservationIgnored private var failedAt: [TransitNetwork.Cell: Date] = [:]
    @ObservationIgnored private var shownRailCell: TransitNetwork.Cell?
    @ObservationIgnored private var shownBusCell: TransitNetwork.Cell?
    @ObservationIgnored private var wantedRail: TransitNetwork.Cell?
    @ObservationIgnored private var wantedBus: TransitNetwork.Cell?
    private let session: URLSession

    private static let responseCache = DiskCache<Data>(name: "transit-squares", ttl: 7 * 24 * 3600, retention: 60 * 24 * 3600)

    /// A square that failed to load is left alone this long before the next try.
    private static let retryAfter: TimeInterval = 30

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// Call on every camera change. `enabled` is whether the Transit map is on and browsing.
    func cameraChanged(center: CLLocationCoordinate2D, distance: Double, enabled: Bool) {
        guard enabled, !ServiceRegion.isWithinNYC(center) else {
            clear()
            return
        }
        wantedRail = nil
        wantedBus = nil
        if distance <= TransitNetwork.lineMaxCameraDistance {
            let cell = TransitNetwork.Cell(center, size: TransitNetwork.railCellSize)
            wantedRail = cell
            if let loaded = railCells[cell] {
                if shownRailCell != cell {
                    shownRailCell = cell
                    stations = loaded.stops
                    lines = loaded.lines
                }
            } else {
                loadRail(cell)
            }
        } else if shownRailCell != nil || !stations.isEmpty {
            shownRailCell = nil
            stations = []
            lines = []
        }

        if distance <= TransitNetwork.busStopMaxCameraDistance {
            let cell = TransitNetwork.Cell(center, size: TransitNetwork.busCellSize)
            wantedBus = cell
            if let loaded = busCells[cell] {
                if shownBusCell != cell {
                    shownBusCell = cell
                    busStops = loaded
                }
            } else {
                loadBuses(cell)
            }
        } else if shownBusCell != nil || !busStops.isEmpty {
            shownBusCell = nil
            busStops = []
        }
    }

    private func clear() {
        wantedRail = nil
        wantedBus = nil
        shownRailCell = nil
        shownBusCell = nil
        if !stations.isEmpty { stations = [] }
        if !busStops.isEmpty { busStops = [] }
        if !lines.isEmpty { lines = [] }
    }

    private func canLoad(_ cell: TransitNetwork.Cell) -> Bool {
        guard !loading.contains(cell) else { return false }
        if let failed = failedAt[cell], Date().timeIntervalSince(failed) < Self.retryAfter { return false }
        return true
    }

    private func loadRail(_ cell: TransitNetwork.Cell) {
        guard canLoad(cell) else { return }
        loading.insert(cell)
        Task {
            async let stops: [TransitStop]? = fetch("transit_stops", TransitNetwork.stopsQuery(in: cell, buses: false))
            async let lines: [TransitLine]? = fetch("transit_lines", TransitNetwork.linesQuery(in: cell))
            let (loadedStops, loadedLines) = await (stops, lines)
            loading.remove(cell)
            guard let loadedStops, let loadedLines else {
                failedAt[cell] = Date()
                return
            }
            railCells.store((loadedStops, loadedLines), for: cell)
            guard wantedRail == cell else { return }
            // Shown on the next camera change; nudge it now so a still map fills in too.
            shownRailCell = cell
            self.stations = loadedStops
            self.lines = loadedLines
        }
    }

    private func loadBuses(_ cell: TransitNetwork.Cell) {
        guard canLoad(cell) else { return }
        loading.insert(cell)
        Task {
            let stops: [TransitStop]? = await fetch("transit_stops", TransitNetwork.stopsQuery(in: cell, buses: true))
            loading.remove(cell)
            guard let stops else {
                failedAt[cell] = Date()
                return
            }
            busCells.store(stops, for: cell)
            guard wantedBus == cell else { return }
            shownBusCell = cell
            busStops = stops
        }
    }

    /// Decoded off the main actor: a square of a city's stops or lines runs to hundreds of
    /// kilobytes, and decoding it on the main thread stalled the map it was about to draw on.
    nonisolated private static func decodeRows<Row: Decodable & Sendable>(_ data: Data) async throws -> [Row] {
        try await Task.detached(priority: .userInitiated) { try JSONDecoder().decode([Row].self, from: data) }.value
    }

    private func fetch<Row: Decodable & Sendable>(_ table: String, _ query: [URLQueryItem]) async -> [Row]? {
        guard let rawURL = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String,
              let anonKey = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_ANON_KEY") as? String,
              !anonKey.isEmpty, anonKey != "YOUR_SUPABASE_ANON_KEY",
              let base = SupabaseBackend.projectURL(from: rawURL),
              var components = URLComponents(
                string: base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/rest/v1/" + table)
        else { return nil }
        components.queryItems = query
        guard let url = components.url else { return nil }
        // A square of stops or lines changes when an agency republishes its timetable, a few
        // times a year. Asking the database for it again on every visit was a query per pan;
        // a week on disk makes a city already looked at free, and it still draws with no signal.
        let cacheKey = table + "?" + (components.percentEncodedQuery ?? "")
        if let cached = await Self.responseCache.cached(forKey: cacheKey), cached.isFresh,
           let rows: [Row] = try? await Self.decodeRows(cached.value) {
            return rows
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(anonKey)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                Logger.navigation.error("Transit \(table, privacy: .public) got HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1, privacy: .public)")
                return nil
            }
            let rows: [Row] = try await Self.decodeRows(data)
            await Self.responseCache.store(data, forKey: cacheKey)
            return rows
        } catch {
            Logger.navigation.error("Transit \(table, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            // No signal, or the database is down: last month's stops beat an empty map.
            if let stale = await Self.responseCache.value(forKey: cacheKey, allowingStale: true),
               let rows: [Row] = try? await Self.decodeRows(stale) {
                return rows
            }
            return nil
        }
    }
}
