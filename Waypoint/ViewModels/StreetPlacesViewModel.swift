import CoreLocation
import Foundation
import Observation

/// Names every shop, restaurant and attraction on the street you're looking at, anywhere, once
/// the map is close enough to read storefronts: what Apple Maps and Google Maps do, and what the
/// base map's own place labels only do for a handful of the best-known names.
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
    /// MapKit allows an app roughly 50 searches a minute, and search and routing need theirs.
    nonisolated static let minimumGap: TimeInterval = 1.2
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
        didSet {
            let now = Date()
            var arrived = false
            for place in places where arrivals[place.id] == nil {
                arrivals[place.id] = now
                arrived = true
            }
            if arrived { baseMapReadRequests += 1 }
            refreshFillIns()
        }
    }
    /// Goes up whenever new places come in, asking the map for a fresh read of its own labels so
    /// they can be drawn (the map doesn't otherwise know to look again once the camera is still).
    private(set) var baseMapReadRequests = 0
    /// What's drawn: `places` less those the base map is already naming (`StreetPlaceStyle.fillIns`).
    private(set) var fillIns: [IndoorPOI] = []
    /// Every base-map place label seen on this stretch of street, oldest first. Kept rather than
    /// replaced on each read: the map only reports labels it is drawing, and one that loses a
    /// collision (to a fill-in, or a late tile) must not come back as an Apple duplicate.
    @ObservationIgnored private var baseMap: [StreetPlaceStyle.BasePlace] = []
    @ObservationIgnored private var baseMapKeys: Set<String> = []
    /// When each place first turned up, and when the latest base-map read began. A place is drawn
    /// only once a read that began after it came in has returned: the fill-ins sit above the base
    /// map's labels and would win any collision, so the base map has to be read first, even when
    /// the street search answers at once from its disk cache.
    @ObservationIgnored private var arrivals: [String: Date] = [:]
    @ObservationIgnored private var lastBaseReadStart = Date.distantPast
    @ObservationIgnored private var cameraDistance = StreetPlacesViewModel.maxCameraDistance
    nonisolated static let baseMapMemory = 800

    /// The base map's own place labels on screen, read each time the camera settles, and when
    /// that read began. Its names come first; the street search only adds what it lacks.
    func baseMapPlacesChanged(_ labels: [(name: String, coordinate: CLLocationCoordinate2D)], startedAt: Date = Date()) {
        // A read that lands after the street search turned off belongs to no street.
        guard shown != nil else { return }
        lastBaseReadStart = max(lastBaseReadStart, startedAt)
        for label in labels {
            let key = "\(label.name)|\(Int((label.coordinate.latitude * 10_000).rounded()))|\(Int((label.coordinate.longitude * 10_000).rounded()))"
            guard baseMapKeys.insert(key).inserted else { continue }
            baseMap.append(StreetPlaceStyle.BasePlace(name: label.name, coordinate: label.coordinate, key: key))
        }
        if baseMap.count > Self.baseMapMemory {
            let dropped = baseMap.prefix(baseMap.count - Self.baseMapMemory)
            dropped.forEach { baseMapKeys.remove($0.key) }
            baseMap.removeFirst(dropped.count)
        }
        refreshFillIns()
    }

    private func refreshFillIns() {
        let seen = places.filter { (arrivals[$0.id] ?? .distantFuture) < lastBaseReadStart }
        let next = seen.isEmpty ? [] : StreetPlaceStyle.fillIns(
            seen, baseMap: baseMap, clearance: StreetPlaceStyle.clearance(cameraDistance: cameraDistance))
        if next.map(\.id) != fillIns.map(\.id) { fillIns = next }
    }

    @ObservationIgnored private var cells: [Cell: [IndoorPOI]] = [:]
    @ObservationIgnored private var order: [Cell] = []
    @ObservationIgnored private var loading: Set<Cell> = []
    @ObservationIgnored private var lastRequest = Date.distantPast
    @ObservationIgnored private var shown: Cell?
    @ObservationIgnored private var retry: Task<Void, Never>?
    private let search: @Sendable (CLLocationCoordinate2D, Double) async -> [IndoorPOI]
    private let cache: DiskCache<[SavedPlace]>?

    /// A place as kept on disk between launches.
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

    static let sharedCache = DiskCache<[SavedPlace]>(name: "street-places", ttl: 14 * 24 * 3600, retention: 60 * 24 * 3600)

    /// Tests pass their own `search` and get no disk cache unless they ask for one.
    init(search: (@Sendable (CLLocationCoordinate2D, Double) async -> [IndoorPOI])? = nil,
         cache: DiskCache<[SavedPlace]>? = nil) {
        self.search = search ?? { await AppleIndoorPlacesService.places(around: $0, radius: $1) }
        self.cache = cache ?? (search == nil ? Self.sharedCache : nil)
    }

    /// Call on every camera change. `enabled` is false in a venue, on a route, on a trip, or
    /// on a map mode that has no place labels.
    func cameraChanged(center: CLLocationCoordinate2D, distance: Double, enabled: Bool) {
        guard enabled, distance <= Self.maxCameraDistance else {
            shown = nil
            retry?.cancel()
            retry = nil
            if !places.isEmpty { places = [] }
            baseMap = []
            baseMapKeys = []
            arrivals = [:]
            lastBaseReadStart = .distantPast
            return
        }
        cameraDistance = distance
        let cell = Cell(center)
        if cell != shown {
            shown = cell
            publish(around: cell)
        }
        fill(around: cell)
    }

    /// Loads the square under the map first, then its neighbours one at a time as the
    /// allowance permits, so a map left standing still fills in to its edges.
    private func fill(around cell: Cell) {
        guard loading.isEmpty,
              let next = cell.block.sorted(by: { ($0 == cell ? 0 : 1) < ($1 == cell ? 0 : 1) })
                .first(where: { cells[$0] == nil }) else { return }
        let wait = Self.minimumGap - Date().timeIntervalSince(lastRequest)
        if wait <= 0 {
            load(next)
        } else if retry == nil {
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard let self, !Task.isCancelled else { return }
                self.retry = nil
                if let shown = self.shown { self.fill(around: shown) }
            }
        }
    }

    private func publish(around cell: Cell) {
        let all = Self.merged(cell.block.flatMap { cells[$0] ?? [] })
        if all.map(\.id) != places.map(\.id) { places = all }
    }

    /// Neighbouring searches overlap, and the same shop can come back from two of them a few
    /// metres apart: one label per name per spot.
    nonisolated static func merged(_ found: [IndoorPOI]) -> [IndoorPOI] {
        var kept: [IndoorPOI] = []
        var byName: [String: [CLLocation]] = [:]
        for poi in found {
            let name = poi.name.lowercased()
            let here = CLLocation(latitude: poi.coordinate.latitude, longitude: poi.coordinate.longitude)
            if byName[name, default: []].contains(where: { $0.distance(from: here) < 60 }) { continue }
            byName[name, default: []].append(here)
            kept.append(poi)
        }
        return kept
    }

    private func load(_ cell: Cell) {
        loading.insert(cell)
        Task {
            let key = "\(cell.row),\(cell.column)"
            let found: [IndoorPOI]
            if let saved = await cache?.value(forKey: key) {
                // A street's shops change over months. A square already looked at costs no
                // search, so it draws at once and leaves the allowance for new ground.
                found = saved.map(\.poi)
            } else {
                lastRequest = Date()
                found = await search(cell.center, Self.searchRadius)
                // An empty answer may be a refused or failed search: not worth remembering.
                if !found.isEmpty { await cache?.store(found.map(SavedPlace.init), forKey: key) }
            }
            loading.remove(cell)
            cells[cell] = found
            order.append(cell)
            if order.count > Self.cellLimit { cells[order.removeFirst()] = nil }
            if let shown {
                if shown.block.contains(cell) { publish(around: shown) }
                fill(around: shown)
            }
        }
    }

    /// Reaches the corners of a square from its middle.
    nonisolated static var searchRadius: Double { cellSize * 111_320 * 0.72 }
}
