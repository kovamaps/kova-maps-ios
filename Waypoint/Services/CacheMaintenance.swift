import Foundation
import MapboxMaps

/// Settings' Storage rows: how much re-fetchable data the app holds, and clearing it.
///
/// Only caches go: place details and photos, building shapes and Mapbox's temporary tiles.
/// Offline map downloads live in Mapbox's tile store, which `MapboxMap.clearData` leaves alone;
/// favorites, recents and settings are not caches at all.
enum CacheMaintenance {
    /// The app's own cached place data and photos, which Clear Cache deletes outright, so the
    /// number falls to zero after it. Mapbox's temporary tiles and the URL caches are emptied
    /// too, but they are SQLite stores that keep their file size once emptied (measured on the
    /// simulator: 30 MB of `map_data.db` before and after), so counting them would show a clear
    /// that looked like it failed. The Storage footer says they are emptied as well.
    static func size() async -> Int64 {
        await Task.detached(priority: .utility) {
            deletedLocations().reduce(Int64(0)) { $0 + directorySize($1) }
        }.value
    }

    /// Returns what went wrong, if anything, so Settings never finishes as if all were cleared:
    /// app cache files that are still there afterwards, and Mapbox's own error.
    @MainActor @discardableResult
    static func clear() async -> String? {
        // Caches already open this launch forget their entries too, not just their files.
        await DiskCacheRegistry.clearAll()
        await PhotoCache.shared.removeAll()
        URLCache.shared.removeAllCachedResponses()
        BuildingFootprintService.tileSession.configuration.urlCache?.removeAllCachedResponses()
        // Every cache file on disk, opened this launch or not (by the name `DiskCache` gives
        // them), deleted here. Failures are counted from the deletes themselves, not from a
        // later look at the disk: a photo look-up finishing just after would write a fresh
        // entry that a scan counted as a delete that failed.
        let leftover = await Task.detached(priority: .utility) { () -> Int in
            let files = FileManager.default
            guard let caches = cachesDirectory else { return 0 }
            let names = (try? files.contentsOfDirectory(atPath: caches.path)) ?? []
            var failed = 0
            for name in names where isOwnCache(name) {
                do {
                    try files.removeItem(at: caches.appendingPathComponent(name))
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // Gone already (an open cache removed it first): nothing to clear.
                } catch {
                    failed += 1
                }
            }
            return failed
        }.value
        let mapboxError = await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
            MapboxMap.clearData { error in done.resume(returning: error?.localizedDescription) }
        }
        var problems: [String] = []
        if leftover > 0 { problems.append("\(leftover) cached file\(leftover == 1 ? "" : "s") couldn't be removed") }
        if let mapboxError { problems.append("Mapbox's map tiles couldn't be cleared: \(mapboxError)") }
        return problems.isEmpty ? nil : problems.joined(separator: ". ") + "."
    }

    /// An empty folder, or a cache file holding no entries (`{}` or nothing), judged by its
    /// contents rather than the disk blocks it takes up.
    static func isEmptyRemnant(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return true }
        if isDirectory.boolValue {
            return ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).isEmpty
        }
        guard let data = try? Data(contentsOf: url) else { return false }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text == "{}"
    }

    /// The files and folders in Caches that are this app's own re-fetchable data.
    static func isOwnCache(_ name: String) -> Bool {
        (name.hasPrefix("waypoint-cache-") && name.hasSuffix(".json"))
            || name == "waypoint-photos"
    }

    private static var cachesDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    }

    private static func deletedLocations() -> [URL] {
        guard let caches = cachesDirectory else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: caches.path)) ?? []
        return names.filter(isOwnCache).map { caches.appendingPathComponent($0) }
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
