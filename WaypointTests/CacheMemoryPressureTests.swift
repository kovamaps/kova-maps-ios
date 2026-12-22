import CoreLocation
import XCTest
@testable import Waypoint

/// Backgrounding flushes every cache open this launch, and a memory warning should give memory
/// back without writing anything. Both lean on one fact: whether memory holds anything the file
/// doesn't.
final class DiskCacheDirtyTrackingTests: XCTestCase {
    private var names: [String] = []

    override func tearDown() {
        for name in names {
            if let url = Self.fileURL(name) { try? FileManager.default.removeItem(at: url) }
        }
        names = []
        super.tearDown()
    }

    private func makeName() -> String {
        let name = "test-dirty-\(UUID().uuidString)"
        names.append(name)
        return name
    }

    private static func fileURL(_ name: String) -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(DiskCache<String>.fileName(for: name))
    }

    private static let sentinel = Data("untouched".utf8)

    /// A second flush with nothing new doesn't rewrite the file; a change after it does.
    func testFlushingACleanCacheLeavesTheFileAlone() async throws {
        let name = makeName()
        let url = try XCTUnwrap(Self.fileURL(name))
        let cache = DiskCache<String>(name: name, ttl: 3600)
        await cache.store("a", forKey: "k")
        await cache.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        try Self.sentinel.write(to: url)
        await cache.flush()
        XCTAssertEqual(try Data(contentsOf: url), Self.sentinel, "nothing changed, nothing written")

        await cache.store("b", forKey: "k2")
        await cache.flush()
        XCTAssertNotEqual(try Data(contentsOf: url), Self.sentinel, "a change is written")
        let reopened = DiskCache<String>(name: name, ttl: 3600)
        let a = await reopened.value(forKey: "k")
        let b = await reopened.value(forKey: "k2")
        XCTAssertEqual(a, "a")
        XCTAssertEqual(b, "b")
    }

    /// A cache that was only read from disk this launch has nothing to write back.
    func testACacheOnlyReadThisLaunchIsNotRewritten() async throws {
        let name = makeName()
        let url = try XCTUnwrap(Self.fileURL(name))
        let writer = DiskCache<String>(name: name, ttl: 3600)
        await writer.store("a", forKey: "k")
        await writer.flush()

        let reader = DiskCache<String>(name: name, ttl: 3600)
        let read = await reader.value(forKey: "k")
        XCTAssertEqual(read, "a")
        try Self.sentinel.write(to: url)
        await reader.flush()
        XCTAssertEqual(try Data(contentsOf: url), Self.sentinel)
    }

    /// Removing an entry is a change like any other.
    func testRemovingAnEntryIsWritten() async throws {
        let name = makeName()
        let cache = DiskCache<String>(name: name, ttl: 3600)
        await cache.store("a", forKey: "k")
        await cache.store("b", forKey: "k2")
        await cache.flush()
        await cache.remove(forKey: "k")
        await cache.flush()

        let reopened = DiskCache<String>(name: name, ttl: 3600)
        let gone = await reopened.value(forKey: "k")
        let kept = await reopened.value(forKey: "k2")
        XCTAssertNil(gone)
        XCTAssertEqual(kept, "b")
    }

    /// A failed write leaves the cache dirty, so the next flush tries again.
    func testAFailedWriteIsRetriedByTheNextFlush() async throws {
        let name = makeName()
        let url = try XCTUnwrap(Self.fileURL(name))
        // A folder where the file goes, with something in it: the write can't replace it.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url.appendingPathComponent("blocker"))

        let cache = DiskCache<String>(name: name, ttl: 3600)
        await cache.store("a", forKey: "k")
        await cache.flush()
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue, "precondition: the write failed")

        try FileManager.default.removeItem(at: url)
        await cache.flush()
        let reopened = DiskCache<String>(name: name, ttl: 3600)
        let read = await reopened.value(forKey: "k")
        XCTAssertEqual(read, "a", "the retry wrote what the failed write couldn't")
    }

    /// Clear Cache followed by a flush leaves no file, and doesn't bring the entries back.
    func testClearThenFlushLeavesNoFile() async throws {
        let name = makeName()
        let url = try XCTUnwrap(Self.fileURL(name))
        let cache = DiskCache<String>(name: name, ttl: 3600)
        await cache.store("a", forKey: "k")
        await cache.flush()
        let removed = await cache.removeAll()
        XCTAssertTrue(removed)
        await cache.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// An account change under the same cache epoch still empties this owner's file at the next
    /// flush, as it did before a clean cache could skip its flush.
    func testAnAccountChangeUnderTheSameEpochStillEmptiesTheFile() async throws {
        let name = makeName()
        let url = try XCTUnwrap(Self.fileURL(name))
        let epoch = UUID()
        let cache = DiskCache<String>(name: name, ttl: 3600, accountBound: true, cacheEpoch: { epoch })
        await cache.store("first account", forKey: "k")
        await cache.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        AccountSession.advance()
        await cache.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Memory warnings

    /// A saved cache lets go of its entries and reads them back from disk when next asked.
    func testAMemoryWarningUnloadsASavedCacheAndItReloads() async {
        let cache = DiskCache<String>(name: makeName(), ttl: 3600)
        await cache.store("a", forKey: "k")
        await cache.flush()

        await cache.unloadIfClean(idleFor: .zero)
        let unloaded = await cache.isLoaded
        XCTAssertFalse(unloaded)
        let read = await cache.value(forKey: "k")
        XCTAssertEqual(read, "a")
        let reloaded = await cache.isLoaded
        XCTAssertTrue(reloaded)
    }

    /// Changes not yet on disk are kept, and nothing is written to keep them.
    func testAMemoryWarningKeepsUnsavedChangesAndWritesNothing() async throws {
        let name = makeName()
        let url = try XCTUnwrap(Self.fileURL(name))
        let cache = DiskCache<String>(name: name, ttl: 3600)
        await cache.store("a", forKey: "k")

        await cache.unloadIfClean(idleFor: .zero)
        let loaded = await cache.isLoaded
        XCTAssertTrue(loaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "a warning never writes")
        let read = await cache.value(forKey: "k")
        XCTAssertEqual(read, "a")
    }

    /// Entries that exist only in memory are never dropped: there's nothing to read them back from.
    func testAMemoryOnlyCacheKeepsItsEntries() async {
        let cache = DiskCache<String>(name: makeName(), ttl: 3600, persistent: false)
        await cache.store("a", forKey: "k")
        await cache.flush()

        await cache.unloadIfClean(idleFor: .zero)
        let read = await cache.value(forKey: "k")
        XCTAssertEqual(read, "a")
    }

    /// The reload is held to the same owner check as any load: a new epoch reads nothing back.
    func testAReloadAfterAnUnloadStillChecksTheEpoch() async {
        let box = EpochBox(UUID())
        let cache = DiskCache<String>(name: makeName(), ttl: 3600, accountBound: true,
                                      cacheEpoch: { box.value })
        await cache.store("first account", forKey: "k")
        await cache.flush()
        await cache.unloadIfClean(idleFor: .zero)

        let same = await cache.value(forKey: "k")
        XCTAssertEqual(same, "first account")
        await cache.unloadIfClean(idleFor: .zero)
        box.value = UUID()
        let other = await cache.value(forKey: "k")
        XCTAssertNil(other, "another owner's entries aren't read back")
    }

    /// A cache in use keeps its entries: it would only be read straight back. Once it's been
    /// idle for the window, it lets go.
    func testACacheInUseIsNotUnloaded() async {
        let cache = DiskCache<String>(name: makeName(), ttl: 3600)
        await cache.store("a", forKey: "k")
        await cache.flush()
        _ = await cache.value(forKey: "k")

        await cache.unloadIfClean()
        let kept = await cache.isLoaded
        XCTAssertTrue(kept, "used just now")
        await cache.unloadIfClean(now: .now + .seconds(61))
        let unloaded = await cache.isLoaded
        XCTAssertFalse(unloaded, "idle past the window")
    }

    /// The app's memory-warning hook reaches every registered cache, holding to the idle window.
    func testTheRegistryUnloadsRegisteredCaches() async {
        let cache = DiskCache<String>(name: makeName(), ttl: 3600)
        await cache.store("a", forKey: "k")
        await cache.flush()

        await DiskCacheRegistry.unloadClean()
        let recent = await cache.isLoaded
        XCTAssertTrue(recent, "used under a minute ago")
        await cache.unloadIfClean(now: .now + .seconds(61))
        let loaded = await cache.isLoaded
        XCTAssertFalse(loaded)
        let read = await cache.value(forKey: "k")
        XCTAssertEqual(read, "a")
    }
}

private final class EpochBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: UUID
    init(_ value: UUID) { stored = value }
    var value: UUID {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// The trip file is written off the main thread, so its order is all that keeps a cleared trip
/// cleared.
@MainActor
final class ActiveTripDiskOrderTests: XCTestCase {
    private var file: URL!
    private var store: ActiveTripStore!

    override func setUp() {
        super.setUp()
        file = FileManager.default.temporaryDirectory
            .appendingPathComponent("ActiveTripDiskOrderTests-\(UUID().uuidString).json")
        store = ActiveTripStore(fileURL: file)
    }

    override func tearDown() {
        store.waitForDisk()
        try? FileManager.default.removeItem(at: file)
        super.tearDown()
    }

    /// A write still queued when the trip ends lands before the delete, not after it.
    func testAWriteQueuedBeforeAClearCannotBringTheTripBack() {
        for name in ["A", "B", "C"] {
            store.save(route: drivingRoute(), destinationName: name,
                       destinationCoordinate: destination, stops: [], force: true, owner: "guest")
        }
        store.clear()
        store.waitForDisk()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(store.resumableTrip(for: "guest"))
    }

    /// A save after a clear is a new trip, and it's kept.
    func testASaveAfterAClearIsKept() throws {
        store.save(route: drivingRoute(), destinationName: "Old",
                   destinationCoordinate: destination, stops: [], force: true, owner: "guest")
        store.clear()
        store.save(route: drivingRoute(), destinationName: "New",
                   destinationCoordinate: destination, stops: [], force: true, owner: "guest")
        XCTAssertEqual(try XCTUnwrap(store.resumableTrip(for: "guest")).destinationName, "New")
    }

    /// Reading straight after a save sees it: the read waits for writes asked for before it.
    func testAReadRightAfterASaveSeesIt() throws {
        store.save(route: drivingRoute(), destinationName: "First",
                   destinationCoordinate: destination, stops: [], force: true, owner: "guest")
        store.save(route: drivingRoute(), destinationName: "Rerouted",
                   destinationCoordinate: destination, stops: [], force: true, owner: "guest")
        XCTAssertEqual(try XCTUnwrap(store.resumableTrip(for: "guest")).destinationName, "Rerouted")
    }

    /// Still offered inside two hours, not after.
    func testATripIsOfferedForTwoHoursOnly() throws {
        try writeTrip(savedAt: Date().addingTimeInterval(-ActiveTripStore.resumeWindow + 60))
        XCTAssertNotNil(store.resumableTrip(for: "guest"))

        try writeTrip(savedAt: Date().addingTimeInterval(-ActiveTripStore.resumeWindow - 60))
        XCTAssertNil(store.resumableTrip(for: "guest"))
        store.waitForDisk()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "a stale trip is deleted")
    }

    /// The throttle still holds: an unforced save inside 15 seconds of the last one is dropped.
    func testAnUnforcedSaveInsideTheIntervalIsDropped() throws {
        store.save(route: drivingRoute(), destinationName: "First",
                   destinationCoordinate: destination, stops: [], force: true, owner: "guest")
        store.save(route: drivingRoute(), destinationName: "Second",
                   destinationCoordinate: destination, stops: [], owner: "guest")
        XCTAssertEqual(try XCTUnwrap(store.resumableTrip(for: "guest")).destinationName, "First")
    }

    private let destination = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9)

    private func writeTrip(savedAt: Date) throws {
        store.waitForDisk()
        let trip = ActiveTripStore.SavedTrip(
            destinationName: "Park", destination: .init(destination), stops: [],
            coordinates: drivingRoute().coordinates.map(ActiveTripStore.SavedTrip.Point.init),
            steps: [], travelTime: 600, distanceMeters: 1_000, summary: "", savedAt: savedAt,
            travelMode: "automobile", stopIndices: [], owner: "guest")
        try JSONEncoder().encode(trip).write(to: file)
    }

    private func drivingRoute() -> RouteOption {
        RouteOption(
            coordinates: (0..<10).map {
                CLLocationCoordinate2D(latitude: 40.700 + Double($0) * 0.001, longitude: -73.950)
            },
            travelTime: 720, distanceMeters: 1_100, summary: "via Bushwick Ave",
            transitSteps: [], steps: [])
    }
}

/// The dashboard card follows the car map's rate, so a hot phone eases off on both.
final class CarPlayDashboardFrameRateTests: XCTestCase {
    @MainActor
    func testTheDashboardRateFollowsThermalState() {
        let nominal = CarPlayDashboardMapViewController.frameRateRange(lowPowerMode: false, thermalState: .nominal)
        XCTAssertEqual(nominal.preferred, 30)
        XCTAssertEqual(nominal.maximum, 30)
        XCTAssertEqual(nominal.minimum, 15)

        XCTAssertEqual(CarPlayDashboardMapViewController.frameRateRange(lowPowerMode: false, thermalState: .fair).preferred, 30)
        for hot in [ProcessInfo.ThermalState.serious, .critical] {
            let range = CarPlayDashboardMapViewController.frameRateRange(lowPowerMode: false, thermalState: hot)
            XCTAssertEqual(range.preferred, 20)
            XCTAssertEqual(range.maximum, 20)
            XCTAssertLessThanOrEqual(range.minimum, range.preferred ?? 0)
        }
        let lowPower = CarPlayDashboardMapViewController.frameRateRange(lowPowerMode: true, thermalState: .nominal)
        XCTAssertLessThanOrEqual(lowPower.preferred ?? .infinity, 30)
    }
}
