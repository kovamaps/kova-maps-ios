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

// Whole-file budgets. Road geometry and canopy bitmaps need more bytes than
// short-lived routes. Boolean misses and ID lookups need more keys than bytes.
struct DiskCacheBudget {
    let entries: Int
    let bytes: Int

    static func budget(for name: String) -> Self {
        let mib = 1024 * 1024
        switch name {
        case "speed-limits": return .init(entries: 12_000, bytes: 48 * mib)
        case "mapbox-speed-limits-v1": return .init(entries: 1_500, bytes: 24 * mib)
        case "tree-cover-2": return .init(entries: 4_096, bytes: 32 * mib)
        case "roadwork-wzdx": return .init(entries: 64, bytes: 32 * mib)
        case "transit-squares": return .init(entries: 512, bytes: 16 * mib)
        case "transit-routes", "bicycle-routes": return .init(entries: 256, bytes: 8 * mib)
        case "traffic-signals-v2", "speed-cameras-v4", "official-cameras-v2", "nyc-traffic-cameras":
            return .init(entries: 3_000, bytes: 8 * mib)
        case "lane-guidance-mapbox-v6": return .init(entries: 4_096, bytes: 12 * mib)
        case "details-ids-v1", "details-misses-v1", "menu-photo-verdicts", "street-places-empty-until",
             "lane-guidance-row-fails-turn-v1", "lane-guidance-unmatched-v1":
            return .init(entries: 8_192, bytes: 2 * mib)
        case "nearby", "nearby-longlived": return .init(entries: 512, bytes: 12 * mib)
        case "street-places": return .init(entries: 512, bytes: 4 * mib)
        case "details-v2", "details-by-id-v2": return .init(entries: 1_024, bytes: 8 * mib)
        default: return .init(entries: 512, bytes: 8 * mib)
        }
    }
}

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
    // Keep each encoded JSON member for the next flush. Links give constant-time
    // eviction and replacement without sorting the dictionary on each write.
    private struct Member {
        let json: Data
        var previous: String?
        var next: String?
    }
    private var members: [String: Member] = [:]
    private var oldest: String?
    private var newest: String?
    private var bytes = 0
    private var loaded = false
    /// Memory holds something the file doesn't: set by every change to the entries, cleared only
    /// when a write (or, for an empty cache, removing the file) succeeds. Backgrounding flushes
    /// every cache open this launch, and rewriting a 48 MB road cache that nothing touched was
    /// most of that flush's work; a clean cache now skips it. A failed write keeps the flag, so
    /// the next flush tries again.
    private var dirty = false
    /// One encoder for every entry: a cold load re-encodes each entry it restores, and building a
    /// fresh `JSONEncoder` per entry was a measurable part of loading a big cache.
    private let encoder = JSONEncoder()
    /// When anything last read or wrote the entries; see `unloadIfClean(idleFor:now:)`.
    private var lastUse: ContinuousClock.Instant?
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
    /// Whether the cache belongs to the open account. For tests.
    nonisolated var isAccountBound: Bool { accountBound }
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
         entryLimit: Int? = nil, byteLimit: Int? = nil,
         cacheEpoch: @escaping @Sendable () -> UUID? = { AccountStore.persistedCacheEpoch() }) {
        let budget = DiskCacheBudget.budget(for: name)
        self.entryLimit = max(1, entryLimit ?? budget.entries)
        self.byteLimit = max(1, byteLimit ?? budget.bytes)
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
                                   unload: { [weak self] in await self?.unloadIfClean() },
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
        guard let diskLocation else {
            dirty = true
            return false
        }
        let removed = CacheMaintenance.remove(diskLocation)
        // A file that stayed still holds the old entries; the next flush tries to delete it again.
        dirty = !removed
        return removed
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
    func cached(forKey key: String) -> (value: Value, isFresh: Bool, cachedAt: Date)? {
        followAccount()
        loadIfNeeded()
        guard let entry = memory[key], isWorthKeeping(entry) else { return nil }
        return (entry.value, isFresh(entry), entry.cachedAt)
    }

    func store(_ value: Value, forKey key: String) {
        followAccount()
        storeCurrent(value, forKey: key)
    }

    private func resetEntries() {
        memory.removeAll()
        members.removeAll()
        oldest = nil
        newest = nil
        bytes = 0
    }

    private func discard(_ key: String) {
        guard let member = members.removeValue(forKey: key) else { return }
        memory.removeValue(forKey: key)
        bytes -= member.json.count + 1
        if let previous = member.previous { members[previous]?.next = member.next }
        else { oldest = member.next }
        if let next = member.next { members[next]?.previous = member.previous }
        else { newest = member.previous }
    }

    private func insert(_ entry: Entry, forKey key: String) {
        discard(key)
        guard let object = try? encoder.encode([key: entry]) else { return }
        // Strip the singleton's outer braces. The encoder handles all escaping.
        let json = object.dropFirst().dropLast()
        let size = json.count + 1
        let envelope = entriesEpoch == nil ? 2 : 80
        guard size + envelope <= byteLimit else { return }
        while let first = oldest, memory.count >= entryLimit || bytes + size + envelope > byteLimit {
            discard(first)
        }
        if let newest { members[newest]?.next = key } else { oldest = key }
        members[key] = Member(json: json, previous: newest)
        newest = key
        memory[key] = entry
        bytes += size
    }

    private func restore(_ entries: [String: Entry]) {
        // Order only on cold load. Oversized old files keep the newest entries that fit.
        for (key, entry) in entries.sorted(by: { $0.value.cachedAt < $1.value.cachedAt })
            where isWorthKeeping(entry) {
            insert(entry, forKey: key)
        }
        if memory.count < entries.count {
            dirty = true
            schedulePersist()
        }
    }

    private func storeCurrent(_ value: Value, forKey key: String) {
        loadIfNeeded()
        insert(Entry(value: value, cachedAt: Date()), forKey: key)
        dirty = true
        schedulePersist()
    }

    func remove(forKey key: String) {
        followAccount()
        loadIfNeeded()
        guard members[key] != nil else { return }
        discard(key)
        dirty = true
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
            await self?.persistScheduled()
        }
    }

    /// The timer's write. Lets go of the finished task so `unloadIfClean()` can tell that
    /// nothing is waiting.
    private func persistScheduled() {
        pendingWrite = nil
        persist()
    }

    /// Flushes any debounced write immediately — for app backgrounding, where the 500ms window
    /// might otherwise be cut short by suspension.
    func flush() {
        followAccount()
        // An untouched cache has no pending data; do not overwrite its on-disk contents. Nor does
        // one whose file already says what memory does.
        guard loaded, dirty else { return }
        pendingWrite?.cancel()
        pendingWrite = nil
        persist()
    }

    /// Under memory pressure: lets go of the entries if the file already holds every one of
    /// them, and reads the file again the next time it's asked. Never writes: a cache with
    /// changes not yet on disk, a write waiting on its timer, or entries that exist only in
    /// memory (`persistent: false`) keeps everything. Doesn't touch the account epoch or
    /// generation, so the reload is held to the same owner check as any other load.
    ///
    /// A cache used in the last `idle` keeps its entries too. One in use (the speed-limit cache
    /// mid-drive) would be read straight back, and decoding a large file holds the file, the
    /// decoded entries and their re-encoded copies at once: more memory than it freed, at the
    /// moment there's least to spare.
    func unloadIfClean(idleFor idle: Duration = .seconds(60), now: ContinuousClock.Instant = .now) {
        guard persistent, loaded, !dirty, pendingWrite == nil else { return }
        if let lastUse, now - lastUse < idle { return }
        resetEntries()
        loaded = false
    }

    /// Tests: whether the entries are in memory right now.
    var isLoaded: Bool { loaded }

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
        // Same epoch: the file is this owner's, and the next flush has to empty it, as before.
        dirty = sameEpoch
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
        // Every read and write comes through here.
        lastUse = .now
        guard !loaded else { return }
        loaded = true
        guard let fileURL else { return }
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return }
        if accountBound {
            guard let entriesEpoch else { return }
            if let scoped = try? JSONDecoder().decode(ScopedEntries.self, from: data) {
                guard scoped.epoch == entriesEpoch else { return }
                restore(scoped.entries)
            } else {
                // Older builds kept road traces across sign-outs. Their owner is unknowable.
                try? FileManager.default.removeItem(at: fileURL)
            }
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
        guard dirty, let fileURL else { return }
        if accountBound, (entriesEpoch == nil || entriesEpoch != cacheEpoch() || entriesGeneration != AccountSession.generation) { return }
        // Nothing to keep (after Clear Cache, or every entry expired): no file, rather than a
        // `{}` that Place Data & Photos would count and the next launch would read for nothing.
        if memory.isEmpty {
            dirty = !CacheMaintenance.remove(fileURL)
            return
        }
        var data = Data()
        data.reserveCapacity(bytes + 80)
        if let entriesEpoch {
            data.append(contentsOf: #"{"epoch":"\#(entriesEpoch.uuidString)","entries":"#.utf8)
        }
        data.append(0x7B) // {
        var cursor = oldest
        while let key = cursor, let member = members[key] {
            data.append(member.json)
            cursor = member.next
            if cursor != nil { data.append(0x2C) } // ,
        }
        data.append(0x7D) // }
        if entriesEpoch != nil { data.append(0x7D) }
        do {
            try FileProtection.write(data, to: fileURL)
            dirty = false
        } catch {
            // Still dirty: the next flush or store tries again.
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
    nonisolated(unsafe) private static var unloaders: [@Sendable () async -> Void] = []
    nonisolated(unsafe) private static var clearers: [(fileName: String, clear: @Sendable () async -> Bool)] = []
    nonisolated(unsafe) private static var fileNames: Set<String> = []

    static func register(fileName: String, flush: @escaping @Sendable () async -> Void,
                         unload: @escaping @Sendable () async -> Void = {},
                         clear: @escaping @Sendable () async -> Bool) {
        lock.withLock {
            flushers.append(flush)
            unloaders.append(unload)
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

    /// A memory warning: every cache whose file is up to date drops its entries from memory, to
    /// be read back when next asked. Writes nothing (see `DiskCache.unloadIfClean()`).
    static func unloadClean() async {
        let all = lock.withLock { unloaders }
        for unload in all { await unload() }
    }

    static func flushAll() async {
        // The snapshot is taken synchronously and the awaits happen outside the lock — holding a
        // lock across a suspension point is what the compiler rejects, and rightly so.
        let all = lock.withLock { flushers }
        for flush in all { await flush() }
    }
}
