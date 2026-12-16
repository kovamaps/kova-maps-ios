import Foundation
import OSLog

/// A TTL'd, disk-backed cache for billed Google responses.
///
/// Every cache in this app used to be in-memory only, which meant a cold launch re-billed
/// everything: 2 discover searches + 5 guide shelves + 6 city guides = 13 Nearby Search calls
/// before the user had touched anything, plus a photo request per card. Persisting to disk turns
/// a relaunch into zero calls until the TTL genuinely expires.
///
/// Lives in `Caches/` deliberately — this is all re-fetchable, so the system is free to evict it
/// under storage pressure rather than us holding space the user can't reclaim.
/// Default retention: how long an entry is kept at all, whether or not it's still fresh.
///
/// This is a *different axis* from the TTL. The TTL says "go refresh this"; retention says "throw
/// this away". A cache whose retention equals its TTL has no offline fallback at all — the entry
/// stops being fresh and stops existing at the same instant — which is what the two 30-day
/// infrastructure caches were doing until this was split out. Caches that want a fallback pass a
/// retention longer than their TTL.
private let diskCacheDefaultRetention: TimeInterval = 30 * 24 * 3600

actor DiskCache<Value: Codable> {
    private struct Entry: Codable {
        let value: Value
        let cachedAt: Date
    }

    private struct ScopedEntries: Codable {
        let epoch: UUID
        let entries: [String: Entry]
    }

    private let cacheEpoch: @Sendable () -> UUID?
    private var entriesEpoch: UUID?
    private let name: String
    private let ttl: TimeInterval
    private let retention: TimeInterval
    private var memory: [String: Entry] = [:]
    private let entryLimit: Int
    private let byteLimit: Int
    private var sizes: [String: Int] = [:]
    private var bytes = 0
    private var loaded = false
    /// Coalesces writes — see `schedulePersist()`.
    private var pendingWrite: Task<Void, Never>?
    /// False for data the app may hold only while running (Apple's MapKit places): entries live
    /// in memory for the session and are never read from or written to disk.
    private let persistent: Bool
    /// For what a person looked up (place cards, nearby lists, routes): the entries belong to
    /// the account open when they were written, and the cache empties itself the first time
    /// it's touched after the account changes (`AccountSession.generation`), before it answers.
    /// So a lookup made just after a switch can't be served the previous person's entries in the
    /// moments before `CacheMaintenance.clearPlaceData` gets to them.
    private let accountBound: Bool
    /// The in-process generation the entries belong to.
    private var entriesGeneration = AccountSession.generation

    /// `retention` is how long an entry survives past its TTL to answer offline. Leave it at the
    /// default for anything that's cheap to re-fetch; raise it for data that barely changes and is
    /// wanted in a dead zone. It must be longer than `ttl` to have any effect at all.
    ///
    /// `persistent: false` keeps the same API and TTL but in memory only, and deletes any file an
    /// older build left under this name.
    init(name: String, ttl: TimeInterval, retention: TimeInterval = diskCacheDefaultRetention,
         persistent: Bool = true, accountBound: Bool = false,
         entryLimit: Int = 2048, byteLimit: Int = 16 * 1024 * 1024,
         cacheEpoch: @escaping @Sendable () -> UUID? = { AccountStore.persistedCacheEpoch() }) {
        self.entryLimit = max(1, entryLimit)
        self.byteLimit = max(1, byteLimit)
        self.cacheEpoch = cacheEpoch
        self.entriesEpoch = accountBound ? cacheEpoch() : nil
        self.name = name
        self.ttl = ttl
        self.retention = max(ttl, retention)
        self.persistent = persistent
        self.accountBound = accountBound
        if !persistent, let old = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(Self.fileName(for: name)) {
            try? FileManager.default.removeItem(at: old)
        }
        DiskCacheRegistry.register(fileName: Self.fileName(for: name),
                                   flush: { [weak self] in await self?.flush() },
                                   clear: { [weak self] in
                                       if let self { return await self.removeAll() }
                                       guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return false }
                                       return CacheMaintenance.remove(base.appendingPathComponent(Self.fileName(for: name)))
                                   })
    }

    static func fileName(for name: String) -> String { "waypoint-cache-\(name).json" }

    /// Settings' Clear Cache: forgets every entry here and on disk. A write still pending is
    /// cancelled so it can't put the old entries back. False if the file is there but stayed.
    func removeAll() -> Bool {
        pendingWrite?.cancel()
        pendingWrite = nil
        resetEntries()
        loaded = true
        // Older builds kept some of today's memory-only caches on disk.
        guard let diskLocation else { return false }
        return CacheMaintenance.remove(diskLocation)
    }

    /// `allowingStale` is for the offline case, and only for it.
    ///
    /// Past the TTL a value isn't good enough to serve when we *could* refresh it. With no
    /// network there's nothing to refresh from, and this morning's copy of a place card beats an
    /// empty screen on a subway platform — nothing about a restaurant's address or photos goes
    /// wrong in a few hours. Callers pass the connectivity state; the cache doesn't reach for it
    /// itself, partly to stay testable and partly because `NetworkMonitor` is main-actor-bound
    /// and this is an actor.
    func value(forKey key: String, allowingStale: Bool = false) -> Value? {
        followAccount()
        loadIfNeeded()
        guard let entry = memory[key] else { return nil }
        if isFresh(entry) { return entry.value }
        return allowingStale && isWorthKeeping(entry) ? entry.value : nil
    }

    /// The value together with whether it's still inside the TTL.
    ///
    /// For callers that want both halves of the trade: put the old answer on screen instantly, and
    /// go refresh it anyway. `value(forKey:allowingStale:)` collapses those into one boolean and
    /// so can't express "show this, but it's past due" — which is exactly what lane arrows want,
    /// since a junction whose markings were repainted last month should still draw immediately
    /// while the new ones are fetched.
    func cached(forKey key: String) -> (value: Value, isFresh: Bool)? {
        followAccount()
        loadIfNeeded()
        guard let entry = memory[key], isWorthKeeping(entry) else { return nil }
        return (entry.value, isFresh(entry))
    }

    func store(_ value: Value, forKey key: String) {
        followAccount()
        storeCurrent(value, forKey: key)
    }

    private func resetEntries() {
        memory.removeAll()
        sizes.removeAll()
        bytes = 0
    }

    // One encoded singleton includes the escaped key and separator. Reserve space
    // for the account envelope and evict oldest writes before the next flush.
    private func insert(_ entry: Entry, forKey key: String) {
        guard let size = try? JSONEncoder().encode([key: entry]).count,
              size + 80 <= byteLimit else {
            memory.removeValue(forKey: key)
            bytes -= sizes.removeValue(forKey: key) ?? 0
            return
        }
        bytes -= sizes.updateValue(size, forKey: key) ?? 0
        memory[key] = entry
        bytes += size
        if memory.count > entryLimit || bytes + 80 > byteLimit {
            for old in memory.sorted(by: { $0.value.cachedAt < $1.value.cachedAt }) {
                guard memory.count > entryLimit || bytes + 80 > byteLimit else { break }
                memory.removeValue(forKey: old.key)
                bytes -= sizes.removeValue(forKey: old.key) ?? 0
            }
        }
    }

    private func restore(_ entries: [String: Entry]) {
        for (key, entry) in entries.sorted(by: { $0.value.cachedAt > $1.value.cachedAt }).prefix(entryLimit)
            where isWorthKeeping(entry) {
            insert(entry, forKey: key)
        }
        if memory.count < entries.count { schedulePersist() }
    }

    private func storeCurrent(_ value: Value, forKey key: String) {
        loadIfNeeded()
        insert(Entry(value: value, cachedAt: Date()), forKey: key)
        schedulePersist()
    }

    func remove(forKey key: String) {
        followAccount()
        loadIfNeeded()
        guard memory.removeValue(forKey: key) != nil else { return }
        bytes -= sizes.removeValue(forKey: key) ?? 0
        schedulePersist()
    }

    /// For data looked up for a person (place cards, nearby lists, routes): stored only while
    /// the account open when the lookup began (`AccountSession.generation`) is still open.
    /// Checked here, inside the cache, at the moment of the write: the account change advances
    /// the generation before `CacheMaintenance.clearPlaceData` empties this cache, so a write
    /// either lands before the clear (and is cleared) or after the advance (and is dropped).
    func store(_ value: Value, forKey key: String, since generation: Int) {
        guard AccountSession.generation == generation else { return }
        followAccount(generation)
        guard AccountSession.generation == generation else { return }
        storeCurrent(value, forKey: key)
    }

    /// Writing on every `store` meant re-encoding *the whole cache* and rewriting the whole file
    /// once per entry. Loading the search page stores ~13 nearby results back to back, so that
    /// was 13 full re-encodes of a growing file in a burst. Debouncing collapses a burst into one
    /// write without changing what ends up on disk — reads are served from `memory` regardless,
    /// so a slightly later write costs nothing.
    private func schedulePersist() {
        pendingWrite?.cancel()
        pendingWrite = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await self?.persist()
        }
    }

    /// Flushes any debounced write immediately — for app backgrounding, where the 500ms window
    /// might otherwise be cut short by suspension.
    func flush() {
        followAccount()
        // An untouched cache has no pending data; do not overwrite its on-disk contents.
        guard loaded else { return }
        pendingWrite?.cancel()
        pendingWrite = nil
        persist()
    }

    /// An account-bound cache discards in-memory entries when the generation changes.
    /// Disk entries are read only when their saved epoch matches the current one.
    private func followAccount(_ current: Int = AccountSession.generation) {
        guard accountBound else { return }
        let epoch = cacheEpoch()
        guard current != entriesGeneration || epoch != entriesEpoch else { return }
        let sameEpoch = epoch == entriesEpoch
        entriesGeneration = current
        entriesEpoch = epoch
        pendingWrite?.cancel()
        pendingWrite = nil
        resetEntries()
        loaded = sameEpoch
    }

    private func isFresh(_ entry: Entry) -> Bool {
        Date().timeIntervalSince(entry.cachedAt) < ttl
    }

    private func isWorthKeeping(_ entry: Entry) -> Bool {
        Date().timeIntervalSince(entry.cachedAt) < retention
    }

    // MARK: Disk

    private var fileURL: URL? { persistent ? diskLocation : nil }

    private var diskLocation: URL? {
        FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(Self.fileName(for: name))
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let fileURL else { return }
        if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > byteLimit {
            _ = CacheMaintenance.remove(fileURL)
            return
        }
        guard let data = try? Data(contentsOf: fileURL) else { return }
        if accountBound {
            guard let entriesEpoch,
                  let scoped = try? JSONDecoder().decode(ScopedEntries.self, from: data),
                  scoped.epoch == entriesEpoch else { return }
            restore(scoped.entries)
            return
        }
        guard let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            // A schema change makes old entries undecodable; drop them rather than wedging
            // the cache permanently.
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        // Keep expired-but-recent entries: they're no longer fresh enough to serve while the
        // network is up, but they're what makes the app work at all without one. Dropping them
        // at the TTL meant a relaunch threw away every place card the user had already opened.
        restore(decoded)
    }

    private func persist() {
        guard let fileURL else { return }
        if accountBound, (entriesEpoch == nil || entriesEpoch != cacheEpoch() || entriesGeneration != AccountSession.generation) { return }
        // Nothing to keep (after Clear Cache, or every entry expired): no file, rather than a
        // `{}` that Place Data & Photos would count and the next launch would read for nothing.
        if memory.isEmpty {
            _ = CacheMaintenance.remove(fileURL)
            return
        }
        let encoder = JSONEncoder()
        let data: Data?
        if let entriesEpoch {
            data = try? encoder.encode(ScopedEntries(epoch: entriesEpoch, entries: memory))
        } else {
            data = try? encoder.encode(memory)
        }
        guard let data else { return }
        do {
            try FileProtection.write(data, to: fileURL)
        } catch {
            Logger.places.error("Cache write failed for \(self.name): \(error.localizedDescription)")
        }
    }
}

/// Lets the app flush every cache's debounced write when it goes to the background.
///
/// `DiskCache` coalesces writes on a 500ms timer, which is invisible in normal use but could
/// otherwise lose the last write if the process is suspended inside that window.
enum DiskCacheRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var flushers: [@Sendable () async -> Void] = []
    nonisolated(unsafe) private static var clearers: [(fileName: String, clear: @Sendable () async -> Bool)] = []
    nonisolated(unsafe) private static var fileNames: Set<String> = []

    static func register(fileName: String, flush: @escaping @Sendable () async -> Void,
                         clear: @escaping @Sendable () async -> Bool) {
        lock.withLock {
            flushers.append(flush)
            clearers.append((fileName, clear))
            fileNames.insert(fileName)
        }
    }

    /// The files of caches open this launch. Clear Cache sweeps every other cache file first,
    /// then `clearAll()` has each of these delete its own (see `CacheMaintenance.clear()`).
    static var registeredFileNames: Set<String> { lock.withLock { fileNames } }

    /// Empties every cache open this launch, in memory and on disk. False if any file stayed.
    static func clearAll() async -> Bool {
        await clear(where: { _ in true })
    }

    /// Empties the caches open this launch whose file is one of `fileNames`. False if any stayed.
    static func clear(fileNames names: Set<String>) async -> Bool {
        await clear(where: names.contains)
    }

    private static func clear(where included: (String) -> Bool) async -> Bool {
        let chosen = lock.withLock { clearers.filter { included($0.fileName) }.map(\.clear) }
        var cleared = true
        for clear in chosen {
            if !(await clear()) { cleared = false }
        }
        return cleared
    }

    static func flushAll() async {
        // The snapshot is taken synchronously and the awaits happen outside the lock — holding a
        // lock across a suspension point is what the compiler rejects, and rightly so.
        let all = lock.withLock { flushers }
        for flush in all { await flush() }
    }
}
