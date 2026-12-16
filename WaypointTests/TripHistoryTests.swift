import XCTest
import MapKit
@testable import Waypoint

@MainActor
final class TripHistoryTests: XCTestCase {
    func testPrivacyBoundAndRepeat() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = URL.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let history = TripHistory(scope: .guest, directory: dir, defaults: defaults)
        func add(_ latitude: Double, session: UUID? = nil) {
            history.record(session: session ?? history.session, name: "Museum",
                           destination: .init(latitude: latitude, longitude: -73),
                           stops: [.init(latitude: 41, longitude: -74), .init(latitude: 42, longitude: -74)],
                           mode: .walking)
        }
        add(40)
        XCTAssertTrue(history.trips.isEmpty)
        history.setEnabled(true)
        add(91)
        XCTAssertTrue(history.trips.isEmpty)
        for n in 1...12 { add(Double(n)) }
        add(12)
        XCTAssertEqual(history.trips.map(\.destination.latitude), (3...12).reversed().map(Double.init))
        let saved = TripHistory(scope: .guest, directory: dir, defaults: defaults)
        let trip = try XCTUnwrap(saved.trips.first)
        let directions = DirectionsViewModel(defaults: defaults)
        directions.calculatesRoutes = false
        directions.repeatTrip(trip, from: nil)
        XCTAssertEqual(directions.mode, .walking)
        XCTAssertEqual(directions.stops.map(\.coordinate.latitude), [41, 42])
        XCTAssertEqual(directions.stops.map(\.title), ["Stop 1", "Stop 2"], "numbered, not two rows called Stop")
        XCTAssertNil(directions.originCoordinate)
        directions.updateOrigin(CLLocation(latitude: 38, longitude: -76))
        XCTAssertEqual(directions.originCoordinate?.latitude, 38)
        directions.stop()
        directions.repeatTrip(trip, from: CLLocation(latitude: 35, longitude: -80))
        XCTAssertEqual(directions.originCoordinate?.latitude, 35)
        directions.stop()
        XCTAssertTrue(directions.stops.isEmpty)
        history.remove(trip.id)
        XCTAssertEqual(history.trips.count, 9)
        let old = history.session
        history.clear()
        add(40, session: old)
        XCTAssertTrue(history.trips.isEmpty)
        add(40)
        let other = TripHistory(scope: .account("other"), directory: dir, defaults: defaults)
        XCTAssertFalse(other.enabled)
        other.setEnabled(true)
        XCTAssertTrue(other.trips.isEmpty)
        other.record(session: history.session, name: "Wrong session", destination: trip.destination.item().location.coordinate,
                     stops: [], mode: .walking)
        XCTAssertTrue(other.trips.isEmpty)
        other.clear()
        XCTAssertEqual(TripHistory(scope: .guest, directory: dir, defaults: defaults).trips.count, 1)
        history.setEnabled(false)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    // MARK: Isolated storage

    private var defaults: UserDefaults!
    private var suite = ""
    private var dir: URL!

    override func setUp() async throws {
        suite = UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        dir = URL.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    private func history(_ scope: UserDataScope) -> TripHistory {
        TripHistory(scope: scope, directory: dir, defaults: defaults)
    }

    private func add(_ name: String, latitude: Double, to history: TripHistory, session: UUID? = nil) {
        history.record(session: session ?? history.session, name: name,
                       destination: .init(latitude: latitude, longitude: -73), stops: [], mode: .automobile)
    }

    private func file(_ scope: UserDataScope) -> URL { dir.appendingPathComponent(scope.key(TripHistory.fileBase)) }

    /// Leaving an account deletes its trips and turns its recording off; a trip that started
    /// under it is not saved under the next scope. The guest's own list survives the round trip.
    func testLeavingAnAccountClearsItsTripsAndDropsTheTripInProgress() {
        let guest = history(.guest)
        guest.setEnabled(true)
        add("Guest place", latitude: 40, to: guest)

        let store = history(.account("a"))
        store.setEnabled(true)
        add("Gym", latitude: 41, to: store)
        let inProgress = store.session
        XCTAssertTrue(FileManager.default.fileExists(atPath: file(.account("a")).path))

        store.switchScope(to: .guest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(.account("a")).path), "the departing account's trips go")
        XCTAssertFalse(defaults.bool(forKey: UserDataScope.account("a").key(TripHistory.preferenceBase)))
        XCTAssertEqual(store.trips.map(\.name), ["Guest place"])
        add("Arrived after sign-out", latitude: 42, to: store, session: inProgress)
        XCTAssertEqual(store.trips.map(\.name), ["Guest place"], "a trip started under the account is not saved as the guest")

        store.switchScope(to: .account("a"))
        XCTAssertFalse(store.enabled, "signing back in does not turn recording back on")
        XCTAssertTrue(store.trips.isEmpty)
        // Guest to account: the guest's trips stay for the guest.
        XCTAssertEqual(history(.guest).trips.map(\.name), ["Guest place"])
    }

    /// Account deletion (or a held copy expiring) while another account is open: the deleted
    /// account's trips and setting go through `UserDataVault.clearAccount`'s eraser.
    func testEraseRemovesAnAccountsTripsWithoutOpeningIt() {
        let store = history(.account("gone"))
        store.setEnabled(true)
        add("Clinic", latitude: 41, to: store)
        let other = history(.account("kept"))
        other.setEnabled(true)
        add("Park", latitude: 43, to: other)

        TripHistory.erase(account: "gone", directory: dir, defaults: defaults)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(.account("gone")).path))
        XCTAssertNil(defaults.object(forKey: UserDataScope.account("gone").key(TripHistory.preferenceBase)))
        XCTAssertEqual(history(.account("kept")).trips.map(\.name), ["Park"])
    }

    /// A file that exists but can't be read (protected before the first unlock) is never
    /// replaced by a list holding only the newest trip; once it reads, the new trip joins it.
    func testUnreadableFileIsNotOverwritten() throws {
        let writer = history(.guest)
        writer.setEnabled(true)
        for n in 1...3 { add("Place \(n)", latitude: Double(n), to: writer) }
        let saved = try Data(contentsOf: file(.guest))

        // Stands in for a locked file: present, but reading it fails.
        try FileManager.default.removeItem(at: file(.guest))
        try FileManager.default.createDirectory(at: file(.guest), withIntermediateDirectories: false)
        let locked = history(.guest)
        XCTAssertTrue(locked.trips.isEmpty)
        add("While locked", latitude: 10, to: locked)
        XCTAssertTrue(locked.trips.isEmpty, "not recorded over trips it couldn't read")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: file(.guest).path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue, "nothing was written over it")

        // Unlocked: the next trip reads the saved ones first.
        try FileManager.default.removeItem(at: file(.guest))
        try saved.write(to: file(.guest))
        add("After unlock", latitude: 11, to: locked)
        XCTAssertEqual(locked.trips.map(\.name), ["After unlock", "Place 3", "Place 2", "Place 1"])
    }

    func testAccessibilityLabelReadsWithoutTheSeparator() {
        func trip(stops: Int) -> RecentTrip {
            RecentTrip(id: UUID(), name: "Museum", destination: .init(.init(latitude: 40, longitude: -73)),
                       stops: Array(repeating: .init(.init(latitude: 41, longitude: -73)), count: stops),
                       travelMode: DirectionsViewModel.Mode.walking.rawValue)
        }
        XCTAssertEqual(trip(stops: 0).accessibilityLabel, "Museum, Walk")
        XCTAssertEqual(trip(stops: 1).accessibilityLabel, "Museum, Walk, 1 stop")
        XCTAssertEqual(trip(stops: 2).accessibilityLabel, "Museum, Walk, 2 stops")
    }
}
