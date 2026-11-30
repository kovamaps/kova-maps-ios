import CryptoKit
import Foundation
import UIKit

/// Disk cache for Google Places photos.
///
/// Photos are billed per request and are by far the highest-volume call this app makes — the
/// search page alone shows dozens of cards, and every one was re-fetched on each cold launch
/// because `URLSession.shared`'s default cache doesn't reliably hold these (the media endpoint
/// redirects, and the URL carries an API key). Storing the decoded bytes ourselves makes a
/// relaunch cost nothing.
///
/// Entries age out after `lifetime` (Tower's `google.photo_cache_days`, 14 by default, never past
/// 30) and expired files are deleted, not just skipped: see "Caching limits" in
/// docs/google-cost.md for why the cap is 30 days.
actor PhotoCache {
    static let shared = PhotoCache()

    /// Days a photo stays on the phone when Tower doesn't say.
    static let defaultDays = 14

    private let folderName: String
    private let lifetime: @Sendable () -> TimeInterval
    /// Expired files are swept once per launch, the first time the cache is read.
    private var swept = false
    /// When each decoded image in memory must go, so a long session can't show a photo past its
    /// lifetime or its source's `max-age`. With a lifetime of 0 (no disk cache), memory still
    /// holds photos for up to an hour.
    private var memoryExpires: [String: Date] = [:]
    static let minimumMemoryLifetime: TimeInterval = 3600

    private func memoryHit(_ key: String) -> UIImage? {
        guard let hit = memory.object(forKey: key as NSString) else { return nil }
        guard Date() < (memoryExpires[key] ?? .distantFuture) else {
            memory.removeObject(forKey: key as NSString)
            memoryExpires[key] = nil
            return nil
        }
        return hit
    }

    private func remember(_ image: UIImage, key: String, keepFor: TimeInterval? = nil) {
        memory.setObject(image, forKey: key as NSString, cost: Self.cost(of: image))
        let limit = max(lifetime(), Self.minimumMemoryLifetime)
        memoryExpires[key] = Date().addingTimeInterval(min(keepFor ?? limit, limit))
    }

    init(folderName: String = "waypoint-photos",
         lifetime: @escaping @Sendable () -> TimeInterval = { RemoteFlags.config.googleSpendOrDefault.photoCacheLifetime }) {
        self.folderName = folderName
        self.lifetime = lifetime
    }
    private let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        // Unbounded, an NSCache of decoded bitmaps will happily sit on tens of MB of thumbnails
        // after a long scroll and then get purged all at once under pressure — which shows up as
        // every card reloading at the same moment. A explicit byte budget keeps eviction gradual.
        cache.countLimit = 250
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    /// Forces the bitmap decode now, off the main thread.
    ///
    /// `UIImage(data:)` doesn't actually decode — it defers that until the image is first drawn,
    /// which happens on the main thread mid-scroll. That's a per-image hitch on a list of photo
    /// cards, and it's the single biggest cause of the scrolling not feeling like Apple's.
    ///
    /// Deliberately not `byPreparingThumbnail(ofSize:)`. That scales to *fit* the box in both
    /// directions, so it upsizes as readily as it downsizes — measured, a 200x150 shelf photo
    /// comes back as 800x600, sixteen times the pixels and sixteen times the RAM. There is
    /// nothing to downsample anyway: every photo is already capped server-side by the
    /// `maxWidthPx` each call site asks for (200 for shelf thumbnails, up to 1600 for the
    /// place-detail hero, which needs all 1600 on a 3x screen).
    private static func decoded(_ image: UIImage) async -> UIImage {
        await image.byPreparingForDisplay() ?? image
    }

    /// Rough byte cost of a decoded bitmap, so `totalCostLimit` is in real memory rather than
    /// counting every image as 1 regardless of size.
    private static func cost(of image: UIImage) -> Int {
        let size = image.cgImage.map { $0.bytesPerRow * $0.height }
        return size ?? Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    }

    private var directory: URL? {
        guard let base = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent(folderName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// The URL carries the API key as a query item, so it's hashed rather than used verbatim —
    /// that keeps the key out of the filesystem and gives a fixed-length filename.
    private func filename(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Bumped by Clear Cache. A load or store that was decoding across a clear finds it changed
    /// and keeps its photo out of the cache, so nothing from before the clear comes back.
    private(set) var generation = 0

    /// Settings' Clear Cache: every photo, decoded and on disk. False if the folder stayed.
    func removeAll() -> Bool {
        generation += 1
        memory.removeAllObjects()
        memoryExpires = [:]
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return true }
        return CacheMaintenance.remove(base.appendingPathComponent(folderName, isDirectory: true))
    }

    /// Deletes every file older than the lifetime. Google's terms allow only temporary caching,
    /// so an expired photo must leave the disk, not merely stop being shown.
    func sweepExpired(now: Date = Date()) {
        swept = true
        guard let directory else { return }
        Self.sweep(directory, ttl: lifetime(), now: now)
    }

    private nonisolated static func sweep(_ directory: URL, ttl: TimeInterval, now: Date) {
        guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            // Read just before deleting: a photo rewritten since the folder was listed is fresh.
            if let modified, now.timeIntervalSince(modified) < ttl { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Whether a photo is on disk and still fresh, without decoding it. Costs nothing.
    func contains(_ url: URL) -> Bool {
        let key = filename(for: url)
        if memoryHit(key) != nil { return true }
        guard let file = directory?.appendingPathComponent(key),
              let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        else { return false }
        return Date().timeIntervalSince(modified) < lifetime()
    }

    func image(for url: URL) async -> UIImage? {
        let key = filename(for: url)
        // A memory hit is already decoded, so it can go straight back without another pass.
        if let hit = memoryHit(key) { return hit }
        if !swept {
            // Off the actor and the first photo's path: listing a full folder takes a moment.
            swept = true
            if let directory {
                let ttl = lifetime()
                Task.detached(priority: .utility) { Self.sweep(directory, ttl: ttl, now: Date()) }
            }
        }
        guard let directory else { return nil }
        let file = directory.appendingPathComponent(key)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        guard Date().timeIntervalSince(modified) < lifetime() else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        guard let data = try? Data(contentsOf: file),
              let image = UIImage(data: data) else { return nil }
        let started = generation
        let ready = await Self.decoded(image)
        guard generation == started else { return ready }
        // A copy read back from disk keeps what's left of its file's lifetime.
        remember(ready, key: key, keepFor: max(lifetime() - Date().timeIntervalSince(modified), 0))
        return ready
    }

    /// Returns the decoded image so the caller renders the same bitmap that got cached, rather
    /// than handing SwiftUI an undecoded one and paying for the decode on the main thread anyway.
    /// `startedAt`: the `generation` when the photo was asked for, so one fetched across a clear
    /// isn't kept. Defaults to now.
    @discardableResult
    /// `maxAge`: how long the source allows this copy (a `Cache-Control: max-age`). Kept no longer
    /// than that nor than the cache's own lifetime: the file is dated back so it ages out on time.
    func store(_ data: Data, image: UIImage, for url: URL, startedAt: Int? = nil, maxAge: TimeInterval? = nil) async -> UIImage {
        let key = filename(for: url)
        let started = startedAt ?? generation
        let ready = await Self.decoded(image)
        guard generation == started else { return ready }
        let ttl = lifetime()
        let backdate = maxAge.map { max(ttl - $0, 0) } ?? 0
        remember(ready, key: key, keepFor: maxAge)
        guard let directory else { return ready }
        // Tower's `photo_cache_days: 0`, or a source allowing no time at all: nothing on disk
        // (the sweep clears what's there).
        guard ttl > 0, maxAge.map({ $0 > 0 }) ?? true else { return ready }
        let file = directory.appendingPathComponent(key)
        try? data.write(to: file, options: .atomic)
        if backdate > 0 {
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-backdate)], ofItemAtPath: file.path)
        }
        return ready
    }
}
