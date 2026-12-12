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
}
