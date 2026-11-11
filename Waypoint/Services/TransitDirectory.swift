import CoreLocation
import Foundation
import OSLog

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

    @ObservationIgnored private var railCells: [TransitNetwork.Cell: (stops: [TransitStop], lines: [TransitLine])] = [:]
    @ObservationIgnored private var busCells: [TransitNetwork.Cell: [TransitStop]] = [:]
    @ObservationIgnored private var busCellOrder: [TransitNetwork.Cell] = []
    @ObservationIgnored private var loading: Set<TransitNetwork.Cell> = []
    @ObservationIgnored private var failedAt: [TransitNetwork.Cell: Date] = [:]
    @ObservationIgnored private var shownRailCell: TransitNetwork.Cell?
    @ObservationIgnored private var shownBusCell: TransitNetwork.Cell?
    private let session: URLSession

    /// Bus-stop squares kept in memory; a drive across a city would otherwise hold them all.
    private static let busCellLimit = 24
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
        if distance <= TransitNetwork.lineMaxCameraDistance {
            let cell = TransitNetwork.Cell(center, size: TransitNetwork.railCellSize)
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
            railCells[cell] = (loadedStops, loadedLines)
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
            busCells[cell] = stops
            busCellOrder.append(cell)
            if busCellOrder.count > Self.busCellLimit { busCells[busCellOrder.removeFirst()] = nil }
            shownBusCell = cell
            busStops = stops
        }
    }

    private func fetch<Row: Decodable>(_ table: String, _ query: [URLQueryItem]) async -> [Row]? {
        guard let rawURL = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String,
              let anonKey = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_ANON_KEY") as? String,
              !anonKey.isEmpty, anonKey != "YOUR_SUPABASE_ANON_KEY",
              let base = SupabaseBackend.projectURL(from: rawURL),
              var components = URLComponents(
                string: base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/rest/v1/" + table)
        else { return nil }
        components.queryItems = query
        guard let url = components.url else { return nil }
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
            return try JSONDecoder().decode([Row].self, from: data)
        } catch {
            Logger.navigation.error("Transit \(table, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
