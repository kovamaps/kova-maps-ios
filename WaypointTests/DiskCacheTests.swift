import UIKit
import XCTest
@testable import Waypoint

/// The whole point of this cache is surviving a relaunch, so the test writes with one instance
/// and reads with a separate one — an in-memory-only cache passes a same-instance test and still
/// re-bills every call on the next launch, which is the bug this replaced.
final class DiskCacheTests: XCTestCase {
    /// A cache of what a person looked up empties itself the first time it's touched after an
    /// account change, before it answers: no window in which the next person is served the
    /// previous one's entries. Other caches keep theirs.
    func testAnAccountBoundCacheEmptiesOnAnAccountChange() async {
        let bound = DiskCache<String>(name: "test-bound-\(UUID().uuidString)", ttl: 3600, accountBound: true)
        let shared = DiskCache<String>(name: "test-shared-\(UUID().uuidString)", ttl: 3600)
        await bound.store("A's place", forKey: "k")
        await shared.store("road data", forKey: "k")
        let before = AccountSession.generation
        AccountSession.advance()
        let read = await bound.value(forKey: "k")
        XCTAssertNil(read, "the previous account's entry is gone")
        let kept = await shared.value(forKey: "k")
        XCTAssertEqual(kept, "road data")

        // A write from a lookup started before the change is dropped; one after it is kept.
        await bound.store("late", forKey: "late", since: before)
        let late = await bound.value(forKey: "late")
        XCTAssertNil(late)
        await bound.store("B's place", forKey: "k", since: AccountSession.generation)
        let fresh = await bound.value(forKey: "k")
        XCTAssertEqual(fresh, "B's place")
    }

    func testPlaceCacheRejectsLegacyAndPreviousEpochFilesOnReopen() async {
        let name = "test-scoped-\(UUID().uuidString)"
        let legacy = DiskCache<String>(name: name, ttl: 3600)
        await legacy.store("unscoped", forKey: "k")
        await legacy.flush()

        let firstEpoch = UUID()
        let first = DiskCache<String>(name: name, ttl: 3600, accountBound: true, cacheEpoch: { firstEpoch })
        let legacyHit = await first.value(forKey: "k")
        XCTAssertNil(legacyHit)
        await first.store("first account", forKey: "k")
        await first.flush()

        let reopened = DiskCache<String>(name: name, ttl: 3600, accountBound: true, cacheEpoch: { firstEpoch })
        let sameEpochHit = await reopened.value(forKey: "k")
        XCTAssertEqual(sameEpochHit, "first account")
        let nextEpoch = UUID()
        let next = DiskCache<String>(name: name, ttl: 3600, accountBound: true, cacheEpoch: { nextEpoch })
        let previousEpochHit = await next.value(forKey: "k")
        XCTAssertNil(previousEpochHit)
        _ = await next.removeAll()
    }

    @MainActor
    func testPhotoCacheRejectsPreviousEpochAfterReopen() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/\(UUID().uuidString)"))
        let bitmap = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let data = try XCTUnwrap(bitmap.pngData())
        let firstEpoch = UUID()
        let first = PhotoCache(cacheEpoch: { firstEpoch })
        await first.store(data, image: bitmap, for: url)

        let reopened = PhotoCache(cacheEpoch: { firstEpoch })
        let sameEpochHit = await reopened.image(for: url)
        XCTAssertNotNil(sameEpochHit)
        let nextEpoch = UUID()
        let next = PhotoCache(cacheEpoch: { nextEpoch })
        let previousEpochHit = await next.image(for: url)
        XCTAssertNil(previousEpochHit)
        _ = await next.removeAll()
    }

    func testPhotoLoaderDropsCacheHitFromPreviousGeneration() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/photo"))
        let started = AccountSession.generation
        let result = await GooglePhotoLoader.cached(url, since: started) { _ in
            AccountSession.advance()
            return UIImage()
        }
        XCTAssertNil(result)
    }

    @MainActor
    func testFailedPurgeRemainsPendingAcrossAccountStoreReopen() async {
        let backing = MemoryKV()
        let store = AccountStore(store: backing)
        await store.purgePlaceCaches { true }
        XCTAssertFalse(store.purgePending)
        let guestEpoch = AccountStore.persistedCacheEpoch(in: backing)

        let account = Account(id: UUID().uuidString, provider: .apple)
        store.signIn(account)
        let accountEpoch = AccountStore.persistedCacheEpoch(in: backing)
        XCTAssertNotEqual(guestEpoch, accountEpoch)
        await store.purgePlaceCaches { false }

        let reopened = AccountStore(store: backing)
        XCTAssertEqual(reopened.account, account)
        XCTAssertTrue(reopened.purgePending)
        await reopened.purgePlaceCaches { true }
        XCTAssertFalse(AccountStore(store: backing).purgePending)
        XCTAssertEqual(AccountStore.persistedCacheEpoch(in: backing), accountEpoch)
    }

    func testValueSurvivesANewCacheInstance() async {
        let name = "test-\(UUID().uuidString)"
        let writer = DiskCache<[String]>(name: name, ttl: 3600)
        await writer.store(["a", "b"], forKey: "k")
        // Writes are debounced to coalesce bursts, so durability is guaranteed as of a flush —
        // which is what the app does when it backgrounds.
        await writer.flush()

        let reader = DiskCache<[String]>(name: name, ttl: 3600)
        let value = await reader.value(forKey: "k")
        XCTAssertEqual(value, ["a", "b"], "Cache must survive a relaunch, not just the session")
    }

    /// Clear Cache empties every open cache, and the background flush that follows must not
    /// write each one back as a `{}` file that Cached Data would count.
    func testClearedCacheLeavesNoFileBehind() async throws {
        let name = "test-\(UUID().uuidString)"
        let cache = DiskCache<[String]>(name: name, ttl: 3600)
        await cache.store(["a"], forKey: "k")
        await cache.flush()
        let caches = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let file = caches.appendingPathComponent(DiskCache<[String]>.fileName(for: name))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        let removed = await cache.removeAll()
        XCTAssertTrue(removed)
        await cache.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "An empty cache has no file")
        let value = await DiskCache<[String]>(name: name, ttl: 3600).value(forKey: "k")
        XCTAssertNil(value)
    }

    func testExpiredEntriesAreNotReturned() async {
        let name = "test-\(UUID().uuidString)"
        let writer = DiskCache<[String]>(name: name, ttl: 3600)
        await writer.store(["stale"], forKey: "k")
        await writer.flush()

        // Same file, zero TTL — anything written is already expired.
        let reader = DiskCache<[String]>(name: name, ttl: 0)
        let value = await reader.value(forKey: "k")
        XCTAssertNil(value, "Expired entries must not be served")
    }

    /// Static infrastructure — speed limits, lane markings — used to be read with
    /// `allowingStale: true`, which meant a 30-day TTL that nothing ever acted on: the expired
    /// copy was served indefinitely and never refreshed. `cached(forKey:)` hands back both halves
    /// so a caller can show the old answer *and* go get a new one.
    func testCachedReportsWhetherAnEntryIsStillFresh() async {
        let name = "test-\(UUID().uuidString)"
        let writer = DiskCache<[String]>(name: name, ttl: 3600)
        await writer.store(["arrows"], forKey: "k")
        await writer.flush()

        let fresh = await DiskCache<[String]>(name: name, ttl: 3600).cached(forKey: "k")
        XCTAssertEqual(fresh?.value, ["arrows"])
        XCTAssertEqual(fresh?.isFresh, true)

        // Same file, zero TTL — still usable, but due for a refresh.
        let expired = await DiskCache<[String]>(name: name, ttl: 0).cached(forKey: "k")
        XCTAssertEqual(expired?.value, ["arrows"], "An expired entry is still worth showing")
        XCTAssertEqual(expired?.isFresh, false, "...but it must not claim to be current")
    }

    /// Retention and the TTL are different axes, and a cache where they're equal has no offline
    /// fallback at all — the entry stops being fresh and stops existing at the same instant. Both
    /// 30-day infrastructure caches were shaped exactly that way, so the stale paths written for
    /// them could never run.
    func testRetentionOutlivingTheTTLIsWhatMakesAnOfflineFallbackPossible() async {
        let name = "test-\(UUID().uuidString)"
        let writer = DiskCache<[String]>(name: name, ttl: 3600)
        await writer.store(["45"], forKey: "k")
        await writer.flush()

        // Expired, but well inside retention — the shape the speed limit and lane caches now use.
        let withFallback = DiskCache<[String]>(name: name, ttl: 0, retention: 3600)
        let cached = await withFallback.cached(forKey: "k")
        XCTAssertEqual(cached?.value, ["45"])
        XCTAssertEqual(cached?.isFresh, false)
        let staleRead = await withFallback.value(forKey: "k", allowingStale: true)
        XCTAssertEqual(staleRead, ["45"], "An expired entry inside retention has to still be there")
        let freshRead = await withFallback.value(forKey: "k")
        XCTAssertNil(freshRead, "...without a plain read mistaking it for current")

        // Retention collapsed onto the TTL: nothing to fall back to.
        let noFallback = DiskCache<[String]>(name: name, ttl: 0, retention: 0)
        let nothing = await noFallback.value(forKey: "k", allowingStale: true)
        XCTAssertNil(nothing, "Equal TTL and retention leave a fallback window of zero")
    }

    /// The debounce must still land on its own, without anyone calling `flush()` — otherwise a
    /// session that never backgrounds cleanly would silently cache nothing to disk.
    func testDebouncedWriteLandsWithoutAnExplicitFlush() async throws {
        let name = "test-\(UUID().uuidString)"
        let writer = DiskCache<[String]>(name: name, ttl: 3600)
        await writer.store(["x"], forKey: "k")

        try await Task.sleep(for: .milliseconds(900))

        let reader = DiskCache<[String]>(name: name, ttl: 3600)
        let value = await reader.value(forKey: "k")
        XCTAssertEqual(value, ["x"], "A debounced write must still reach disk on its own")
    }

    /// A burst of stores must all survive — the debounce cancels the *pending write*, not the
    /// accumulated entries.
    func testBurstOfWritesAllSurvive() async {
        let name = "test-\(UUID().uuidString)"
        let writer = DiskCache<[String]>(name: name, ttl: 3600)
        for i in 0..<20 {
            await writer.store(["v\(i)"], forKey: "k\(i)")
        }
        await writer.flush()

        let reader = DiskCache<[String]>(name: name, ttl: 3600)
        for i in 0..<20 {
            let value = await reader.value(forKey: "k\(i)")
            XCTAssertEqual(value, ["v\(i)"], "Entry k\(i) was lost by write coalescing")
        }
    }

    func testFlushingAnUnreadCachePreservesStoredValues() async {
        let name = "test-\(UUID().uuidString)"
        let writer = DiskCache<[String]>(name: name, ttl: 3600)
        await writer.store(["saved"], forKey: "k")
        await writer.flush()

        let untouched = DiskCache<[String]>(name: name, ttl: 3600)
        await untouched.flush()

        let reader = DiskCache<[String]>(name: name, ttl: 3600)
        let value = await reader.value(forKey: "k")
        XCTAssertEqual(value, ["saved"])
    }

    /// Apple's MapKit places may only be held while the app runs: a memory-only cache serves
    /// values, never writes a file, deletes a file an older build left, and starts empty next launch.
    func testMemoryOnlyCacheNeverTouchesDisk() async throws {
        let name = "memory-only-test-\(UUID().uuidString)"
        let caches = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let file = caches.appendingPathComponent(DiskCache<[String]>.fileName(for: name))
        try Data("{}".utf8).write(to: file)

        let cache = DiskCache<[String]>(name: name, ttl: 3600, persistent: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "old file is deleted")

        await cache.store(["Joe's Pizza"], forKey: "k")
        await cache.flush()
        let served = await cache.value(forKey: "k")
        XCTAssertEqual(served, ["Joe's Pizza"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing written")

        let nextLaunch = DiskCache<[String]>(name: name, ttl: 3600, persistent: false)
        let reread = await nextLaunch.value(forKey: "k")
        XCTAssertNil(reread)
    }

    func testMissingKeyReturnsNil() async {
        let cache = DiskCache<[String]>(name: "test-\(UUID().uuidString)", ttl: 3600)
        let value = await cache.value(forKey: "absent")
        XCTAssertNil(value)
    }
}
