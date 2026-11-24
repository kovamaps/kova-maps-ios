import CoreLocation
import Foundation
import MapboxMaps
import Observation

/// Uses an unwrapped eastern longitude so a trip across the date line stays a small area.
struct OfflineMapBounds: Codable, Equatable, Sendable {
    var south: Double
    var west: Double
    var north: Double
    var east: Double

    static func enclosing(_ coordinates: [CLLocationCoordinate2D]) -> Self? {
        guard let first = coordinates.first, coordinates.allSatisfy(CLLocationCoordinate2DIsValid) else { return nil }
        let longitudes = coordinates.map { first.longitude + Self.longitude($0.longitude - first.longitude) }
        return Self(south: coordinates.map(\.latitude).min()!, west: longitudes.min()!,
                    north: coordinates.map(\.latitude).max()!, east: longitudes.max()!)
    }

    /// The box around a view's projected corners. Longitudes are unwrapped around the camera's
    /// centre, which is always inside the view: a world-wide view through Greenwich stays there,
    /// and one across the antimeridian gives a box running past ±180, put on the west side,
    /// where `geometry` splits it in two.
    static func visible(corners: [CLLocationCoordinate2D], center: CLLocationCoordinate2D) -> Self? {
        guard !corners.isEmpty, corners.allSatisfy(CLLocationCoordinate2DIsValid), CLLocationCoordinate2DIsValid(center)
        else { return nil }
        let longitudes = corners.map { center.longitude + longitude($0.longitude - center.longitude) }
        var box = Self(south: corners.map(\.latitude).min()!, west: longitudes.min()!,
                       north: corners.map(\.latitude).max()!, east: longitudes.max()!)
        // Shifted whole, so a wide view (say -5° to 195°) keeps its width: `clamped` cuts it to
        // the download size around its middle, and `geometry` splits what crosses ±180.
        if box.east > 180 { box.west -= 360; box.east -= 360 }
        return box.isValid ? box : nil
    }

    static func longitude(_ value: Double) -> Double {
        (value + 540).truncatingRemainder(dividingBy: 360) - 180
    }

    var isValid: Bool {
        [south, west, north, east].allSatisfy(\.isFinite) && south >= -90 && north <= 90 && south <= north && east >= west && east - west <= 360
    }
    private var longitudeScale: Double { 111.32 * max(0.01, cos((south + north) / 2 * .pi / 180)) }
    var widthKilometers: Double { (east - west) * longitudeScale }
    var heightKilometers: Double { (north - south) * 111.32 }

    func padded(kilometers: Double = 5) -> Self {
        let padding = max(0, kilometers)
        return Self(south: max(-85, south - padding / 111.32), west: west - padding / longitudeScale,
                    north: min(85, north + padding / 111.32), east: east + padding / longitudeScale)
    }

    /// Bounds are capped before making geometry, so a continent-sized viewport cannot fill the disk.
    var clamped: Self {
        let latitude = min(84, max(-84, (south + north) / 2))
        let longitude = Self.longitude((west + east) / 2)
        let halfHeight = min(max((north - south) / 2, 0.001), 75 / 111.32)
        let scale = 111.32 * max(0.01, cos(latitude * .pi / 180))
        let halfWidth = min(max((east - west) / 2, 0.001), 75 / scale)
        return Self(south: latitude - halfHeight, west: longitude - halfWidth,
                    north: latitude + halfHeight, east: longitude + halfWidth)
    }

    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        let longitude = (west + east) / 2 + Self.longitude(coordinate.longitude - (west + east) / 2)
        return (south...north).contains(coordinate.latitude) && (west...east).contains(longitude)
    }

    var geometry: Geometry {
        func polygon(_ west: Double, _ east: Double) -> Polygon {
            Polygon([[.init(latitude: south, longitude: west), .init(latitude: south, longitude: east),
                      .init(latitude: north, longitude: east), .init(latitude: north, longitude: west),
                      .init(latitude: south, longitude: west)]])
        }
        if east > 180 { return .multiPolygon(MultiPolygon([polygon(west, 180), polygon(-180, east - 360)])) }
        if west < -180 { return .multiPolygon(MultiPolygon([polygon(west + 360, 180), polygon(-180, east)])) }
        return .polygon(polygon(west, east))
    }
}

struct OfflineMapMetadata: Codable, Equatable, Sendable {
    let name: String
    let bounds: OfflineMapBounds
}

struct OfflineMapRegion: Identifiable, Sendable {
    let id: String
    let metadata: OfflineMapMetadata
    var size: UInt64 = 0
    var completedDate: Date?
    var progress: Double?
    var name: String { metadata.name }
    var bounds: OfflineMapBounds { metadata.bounds }
    var formattedSize: String { ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file) }
}

/// Shares the renderer's TileStore so downloaded maps are available without changing map views.
/// Only completed regions count as coverage; interrupted downloads remain visible for deletion.
@MainActor @Observable
final class OfflineMapsService {
    static let shared = OfflineMapsService()
    nonisolated static let zoomRange: ClosedRange<UInt8> = 6...16
    private(set) var regions: [OfflineMapRegion] = []
    private(set) var isDownloading = false
    var errorMessage: String?
    /// The area the map last settled on, so Settings → Offline Maps can offer to download it
    /// wherever the sheet was opened from. Not observed: it changes with every pan.
    @ObservationIgnored var lastMapBounds: OfflineMapBounds?
    private let manager = OfflineManager()
    private let store = TileStore.default
    private var styleReady = false
    private var didLoad = false
    private var revision = 0

    /// This is a geographic estimate, not a promise of bytes: tile density varies by location.
    nonisolated static func estimate(for bounds: OfflineMapBounds) -> String {
        let area = bounds.clamped
        let size = "About \(Int(area.widthKilometers.rounded())) × \(Int(area.heightKilometers.rounded())) km"
        return size + (bounds.widthKilometers > 150 || bounds.heightKilometers > 150 ? " · Limited to part of this area" : "")
    }

    func regionCovering(coordinate: CLLocationCoordinate2D) -> OfflineMapRegion? {
        regions.first { $0.completedDate != nil && $0.bounds.contains(coordinate) }
    }

    func refresh() async {
        guard !isDownloading else { return }
        let version = revision
        do {
            let tiles: [TileRegion] = try await withCheckedThrowingContinuation { continuation in
                store.allTileRegions { continuation.resume(with: $0) }
            }
            var loaded: [OfflineMapRegion] = []
            for tile in tiles where tile.id.hasPrefix("waypoint-offline-") {
                let metadata: OfflineMapMetadata? = await withCheckedContinuation { continuation in
                    store.tileRegionMetadata(forId: tile.id) { result in
                        guard case .success(let value) = result,
                              let data = try? JSONSerialization.data(withJSONObject: value) else {
                            continuation.resume(returning: nil); return
                        }
                        continuation.resume(returning: try? JSONDecoder().decode(OfflineMapMetadata.self, from: data))
                    }
                }
                guard let metadata, metadata.bounds.isValid else { continue }
                let date = UserDefaults.standard.object(forKey: tile.id) as? Date
                loaded.append(OfflineMapRegion(id: tile.id, metadata: metadata, size: tile.completedResourceSize,
                    completedDate: tile.completedResourceCount == tile.requiredResourceCount ? date : nil))
            }
            guard version == revision, !isDownloading else { return }
            regions = loaded.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            didLoad = true
        } catch { errorMessage = error.localizedDescription }
    }

    @discardableResult
    func download(name: String, bounds: OfflineMapBounds) async -> String? {
        guard !isDownloading else { errorMessage = "Wait for the current download to finish."; return nil }
        guard bounds.isValid else { errorMessage = "This area can't be downloaded."; return nil }
        if !didLoad { await refresh() }
        guard !isDownloading else { return nil }
        revision += 1
        isDownloading = true
        errorMessage = nil
        let id = "waypoint-offline-" + UUID().uuidString
        let metadata = OfflineMapMetadata(name: name.isEmpty ? "Downloaded area" : name, bounds: bounds.clamped)
        regions.append(OfflineMapRegion(id: id, metadata: metadata, progress: 0))
        defer { isDownloading = false }
        do {
            if !styleReady {
                let options = StylePackLoadOptions(glyphsRasterizationMode: .ideographsRasterizedLocally, acceptExpired: true)!
                let _: StylePack = try await withCheckedThrowingContinuation { continuation in
                    manager.loadStylePack(for: .standard, loadOptions: options) { continuation.resume(with: $0) }
                }
                styleReady = true
            }
            let descriptor = manager.createTilesetDescriptor(for: TilesetDescriptorOptions(
                styleURI: .standard, zoomRange: Self.zoomRange, tilesets: nil))
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(metadata))
            let options = TileRegionLoadOptions(geometry: metadata.bounds.geometry, descriptors: [descriptor], metadata: json, acceptExpired: true)!
            let tile: TileRegion = try await withCheckedThrowingContinuation { continuation in
                store.loadTileRegion(forId: id, loadOptions: options, progress: { [weak self] progress in
                    let fraction = Double(progress.completedResourceCount) / Double(max(1, progress.requiredResourceCount))
                    let bytes = progress.completedResourceSize
                    Task { @MainActor in
                        guard let self, let index = self.regions.firstIndex(where: { $0.id == id }), self.regions[index].progress != nil else { return }
                        self.regions[index].progress = min(0.99, fraction)
                        self.regions[index].size = bytes
                    }
                }, completion: { continuation.resume(with: $0) })
            }
            let date = Date()
            UserDefaults.standard.set(date, forKey: id)
            if let index = regions.firstIndex(where: { $0.id == id }) {
                regions[index].size = tile.completedResourceSize
                regions[index].completedDate = date
                regions[index].progress = nil
            }
            return id
        } catch {
            errorMessage = "Couldn't download \(metadata.name). \(error.localizedDescription)"
            // A style failure may never create a tile region. Remove both kinds of partial
            // download so a failed request cannot leave an undeletable placeholder in Settings.
            store.removeTileRegion(forId: id)
            regions.removeAll { $0.id == id }
            return nil
        }
    }

    func remove(id: String) async {
        guard regions.first(where: { $0.id == id })?.progress == nil else { return }
        do {
            let _: TileRegion = try await withCheckedThrowingContinuation { continuation in
                store.removeRegion(forId: id) { continuation.resume(with: $0) }
            }
            revision += 1
            regions.removeAll { $0.id == id }
            UserDefaults.standard.removeObject(forKey: id)
        } catch { errorMessage = error.localizedDescription }
    }
}
