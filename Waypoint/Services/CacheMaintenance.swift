import Foundation
import MapboxMaps

/// Settings' Storage rows: how much re-fetchable data the app holds, and clearing it.
///
/// Only caches go: place details and photos, building shapes and Mapbox's temporary tiles.
/// Offline map downloads live in Mapbox's tile store, which `MapboxMap.clearData` leaves alone;
/// favorites, recents and settings are not caches at all.
enum CacheMaintenance {
    /// What Clear Cache would remove: the app's own cache files, the shared URL cache and the
    /// building tiles' cache, and Mapbox's temporary map data. Other files in Caches (venue and
    /// feed lists, indoor maps) are small and stay, so they aren't counted.
    static func size() async -> Int64 {
        await Task.detached(priority: .utility) {
            clearedLocations().reduce(Int64(0)) { $0 + directorySize($1) }
        }.value
    }

    @MainActor
    static func clear() async {
        // Caches already open this launch forget their entries too, not just their files.
        await DiskCacheRegistry.clearAll()
        await PhotoCache.shared.removeAll()
        URLCache.shared.removeAllCachedResponses()
        BuildingFootprintService.tileSession.configuration.urlCache?.removeAllCachedResponses()
        await Task.detached(priority: .utility) {
            let files = FileManager.default
            guard let caches = cachesDirectory else { return }
            // Caches not opened this launch: their files, by the name `DiskCache` gives them.
            let names = (try? files.contentsOfDirectory(atPath: caches.path)) ?? []
            for name in names where isOwnCache(name) {
                try? files.removeItem(at: caches.appendingPathComponent(name))
            }
        }.value
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            MapboxMap.clearData { _ in done.resume() }
        }
    }

    /// The files and folders in Caches that are this app's own re-fetchable data.
    static func isOwnCache(_ name: String) -> Bool {
        (name.hasPrefix("waypoint-cache-") && name.hasSuffix(".json"))
            || name == "waypoint-photos"
    }

    private static var cachesDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    }

    private static func clearedLocations() -> [URL] {
        let files = FileManager.default
        var urls: [URL] = []
        if let caches = cachesDirectory {
            let names = (try? files.contentsOfDirectory(atPath: caches.path)) ?? []
            urls += names.filter(isOwnCache).map { caches.appendingPathComponent($0) }
            urls.append(caches.appendingPathComponent("building-tiles"))
            // `URLCache.shared` keeps its files in a folder named after the bundle.
            if let bundle = Bundle.main.bundleIdentifier { urls.append(caches.appendingPathComponent(bundle)) }
        }
        // Mapbox's ambient tile cache (`MapboxMap.clearData`); offline downloads are in
        // `tile_store` beside it and are not touched or counted.
        if let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            urls.append(support.appendingPathComponent(".mapbox/map_data"))
        }
        return urls
    }

    static func directorySize(_ url: URL) -> Int64 {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        if !isDirectory.boolValue {
            return Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
