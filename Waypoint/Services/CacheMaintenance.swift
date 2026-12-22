import Foundation
import Observation
import MapboxMaps

/// Settings' Storage rows: how much re-fetchable data the app holds, and clearing it.
///
/// Only caches go: place details and photos, indoor floor plans, building shapes and Mapbox's
/// temporary tiles. Offline map downloads live in Mapbox's tile store, which
/// `MapboxMap.clearData` leaves alone; favorites, recents and settings are not caches at all.
enum CacheMaintenance {
    /// The app's own cached place data and photos, which Clear Cache deletes outright, so the
    /// number falls to zero after it. Mapbox's temporary tiles and the URL caches are emptied
    /// too, but they are SQLite stores that keep their file size once emptied, and Mapbox's also
    /// holds the style of any offline map, which no clear removes; counted, they would show a
    /// clear that looked like it failed. The Storage footer says they are emptied as well.
    static func size() async -> Int64 {
        await Task.detached(priority: .utility) {
            deletedLocations().reduce(Int64(0)) { $0 + directorySize($1) }
        }.value
    }

    /// Clears every cache. Returns what went wrong, if anything, so Settings never finishes as
    /// if all were cleared: app cache files still there afterwards, and Mapbox's own error.
    @MainActor
    static func clear() async -> String? {
        // Unopened caches' files go first, then every cache open by then empties itself. In
        // that order a cache opened mid-clear either registered before `clearAll` (and is
        // cleared with the rest) or finds its file already gone; it can't load the old file
        // after the open ones were cleared and write it back.
        let opened = DiskCacheRegistry.registeredFileNames
        let clearedIndoorMaps = await Task.detached(priority: .utility) {
            guard let caches = cachesDirectory else { return false }
            // Caches not opened this launch: their files, by the name `DiskCache` gives them.
            // The photo folder is `PhotoCache`'s, removed by it below.
            let names = (try? FileManager.default.contentsOfDirectory(atPath: caches.path)) ?? []
            for name in names where isOwnCache(name) && name != photosFolder && !opened.contains(name) {
                _ = remove(caches.appendingPathComponent(name))
            }
            // Indoor floor plans fetched from OpenStreetMap; the ones already drawn this launch
            // stay in memory, the rest load again when the map comes back to them.
            return remove(caches.appendingPathComponent(indoorMapsFolder))
        }.value
        // Caches open this launch forget their entries too, and each deletes its own file, so a
        // write one makes after clearing is its own and isn't swept away.
        _ = await DiskCacheRegistry.clearAll()
        _ = await PhotoCache.shared.removeAll()
        _ = await PlaceIDStore.shared.removeAll()
        URLCache.shared.removeAllCachedResponses()
        BuildingFootprintService.tileSession.configuration.urlCache?.removeAllCachedResponses()
        // Checked on disk straight after the app's own deletes, not after Mapbox's clear below:
        // a photo look-up finishing in that longer wait could write a fresh entry that would
        // count as a delete that failed. Anything left with something in it is one that did.
        // An emptied cache can write back "{}", and the photo folder is made again empty on
        // the next look-up; neither holds anything.
        let leftover = await Task.detached(priority: .utility) {
            deletedLocations().filter { !isEmptyRemnant($0) }.count
        }.value
        let mapboxError = await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
            MapboxMap.clearData { error in done.resume(returning: error?.localizedDescription) }
        }
        var problems: [String] = []
        if !clearedIndoorMaps { problems.append("Downloaded indoor floor plans couldn't be cleared") }
        if leftover > 0 { problems.append("\(leftover) cached file\(leftover == 1 ? "" : "s") couldn't be removed") }
        if let mapboxError { problems.append("Mapbox's map tiles couldn't be cleared: \(mapboxError)") }
        return problems.isEmpty ? nil : problems.joined(separator: ". ") + "."
    }

    /// The caches that hold places someone looked at: place cards, nearby lists, transit and bike
    /// routes, menu-photo verdicts and Kova's street places. Speed-limit tile and trace keys
    /// can reveal the route from the trip origin, and lane-guidance junction keys the roads driven.
    static let placeDataCaches: Set<String> = [
        "details-v2", "details-by-id-v2", "details-ids-v1", "details-misses-v1", "nearby", "nearby-longlived",
        "transit-routes", "bicycle-routes", "menu-photo-verdicts",
        "speed-limits", "mapbox-speed-limits-v1",
        "street-places", "street-places-empty-until",
        "lane-guidance-mapbox-v6", "lane-guidance-row-fails-turn-v1", "lane-guidance-unmatched-v1",
    ]

    /// At sign-out (and account deletion or a session that ended): the place data and photos
    /// looked up while that account was open, so the next person on the phone doesn't inherit
    /// them. Unopened caches' files go first, then the open ones empty themselves (the same
    /// order as `clear()`), then the photos and the URL cache that photo responses pass through.
    @discardableResult
    static func clearPlaceData() async -> Bool {
        await SpeedCameraService.shared.clearReports()
        let files = Set(placeDataCaches.map { DiskCache<Int>.fileName(for: $0) })
        let opened = DiskCacheRegistry.registeredFileNames
        let clearedUnopened = await Task.detached(priority: .utility) {
            guard let caches = cachesDirectory else { return false }
            return files.subtracting(opened).map { remove(caches.appendingPathComponent($0)) }.allSatisfy { $0 }
        }.value
        let clearedOpened = await DiskCacheRegistry.clear(fileNames: files)
        let clearedPhotos = await PhotoCache.shared.removeAll()
        // Google ids found for the list rows this account saw.
        let clearedPlaceIDs = await PlaceIDStore.shared.removeAll()
        URLCache.shared.removeAllCachedResponses()
        return clearedUnopened && clearedOpened && clearedPhotos && clearedPlaceIDs
    }

    /// Removes a file or folder; true if it's gone, including when it was never there.
    nonisolated static func remove(_ url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch let error as CocoaError {
            return error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
        } catch {
            return false
        }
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
            || name == photosFolder
    }

    static let photosFolder = "waypoint-photos"
    /// `IndoorMapService`'s folder of fetched floor plans.
    static let indoorMapsFolder = "IndoorMaps"

    private static var cachesDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    }

    private static func deletedLocations() -> [URL] {
        guard let caches = cachesDirectory else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: caches.path)) ?? []
        return names.filter(isOwnCache).map { caches.appendingPathComponent($0) }
    }

    /// Always read from disk: a `URL` keeps the resource values it has read, so a URL measured
    /// before a clear would otherwise report the old size after it.
    private static func allocatedSize(_ file: URL) -> Int64 {
        var file = file
        file.removeAllCachedResourceValues()
        return Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
    }

    static func directorySize(_ url: URL) -> Int64 {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        if !isDirectory.boolValue { return allocatedSize(url) }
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

/// Clear Cache in progress, for the whole app: leaving Privacy & Data and coming back mid-clear
/// still shows it running, and can't start a second one.
@Observable
@MainActor
final class CacheClearing {
    static let shared = CacheClearing()
    private(set) var isRunning = false
    /// What the last clear couldn't do, in words, or nil if it all went.
    private(set) var problem: String?

    /// Clears, unless a clear is already running. Returns once it's done.
    func run() async {
        guard !isRunning else { return }
        isRunning = true
        problem = await CacheMaintenance.clear()
        isRunning = false
    }
}
