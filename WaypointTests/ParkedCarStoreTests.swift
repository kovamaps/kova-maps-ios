import CoreLocation
import Foundation
import Testing
@testable import Waypoint

private final class InMemoryStore: KeyValueStore {
    var storage: [String: Data] = [:]
    func data(forKey defaultName: String) -> Data? { storage[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { storage[defaultName] = value as? Data }
}

@MainActor
struct ParkedCarStoreTests {
    private func defaults() -> UserDefaults {
        let suite = UserDefaults(suiteName: "ParkedCarStoreTests-\(UUID().uuidString)")!
        suite.removePersistentDomain(forName: "ParkedCarStoreTests")
        return suite
    }

    private func fix(accuracy: Double = 10, age: TimeInterval = 0) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: 40.75, longitude: -73.99),
                   altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 0,
                   timestamp: Date().addingTimeInterval(-age))
    }

    @Test func airportParkingRequiresExplicitChoiceAndCurrentSession() throws {
        let settings = defaults()
        let store = ParkedCarStore(store: InMemoryStore(), defaults: settings)
        store.park(at: fix().coordinate)
        let previous = store.parkedCar
        let terminal = CLLocation(latitude: 40.6442, longitude: -73.7826)
        func arrival(_ location: CLLocation?, session: Int = AccountSession.generation) throws -> AirportArrival {
            try #require(AirportArrival(destination: terminal.coordinate, fix: location, session: session,
                                        venues: KnownVenue.bundled))
        }
        let parked = try arrival(terminal)
        #expect(store.parkedCar == previous)
        let missing = try arrival(nil)
        let oldAccount = try arrival(terminal, session: -1)
        #expect(!missing.saveParking(in: store))
        #expect(!oldAccount.saveParking(in: store))
        settings.set(false, forKey: ParkedCarStore.rememberParkingKey)
        #expect(!parked.saveParking(in: store))
        #expect(store.parkedCar == previous)
        settings.set(true, forKey: ParkedCarStore.rememberParkingKey)
        #expect(parked.saveParking(in: store))
        #expect(store.parkedCar?.latitude == terminal.coordinate.latitude)
    }

    @Test func delayedAirportChoicePersistsOnlyAFixFreshAtArrival() throws {
        let backing = InMemoryStore()
        let settings = defaults()
        let store = ParkedCarStore(store: backing, defaults: settings)
        let captured = Date().addingTimeInterval(-600)
        let terminal = CLLocationCoordinate2D(latitude: 40.6442, longitude: -73.7826)
        let session = AccountSession.generation
        func arrival(age: TimeInterval) throws -> AirportArrival {
            let location = CLLocation(coordinate: terminal, altitude: 0, horizontalAccuracy: 10,
                                      verticalAccuracy: 0, timestamp: captured.addingTimeInterval(-age))
            return try #require(AirportArrival(destination: terminal, fix: location, session: session,
                                               venues: KnownVenue.bundled, capturedAt: captured))
        }
        let stale = try arrival(age: 300)
        #expect(!stale.saveParking(in: store))
        let valid = try arrival(age: 299)
        #expect(!store.tripEnded(mode: .automobile, at: valid.fix, startedUnder: session))
        #expect(valid.saveParking(in: store))
        let saved = try #require(ParkedCarStore(store: backing, defaults: settings).parkedCar)
        #expect(saved.latitude == terminal.latitude)
        #expect(saved.longitude == terminal.longitude)
        #expect(saved.parkedAt == captured)
    }

    @Test func drivingTripEndParksTheCarAndPersists() {
        let backing = InMemoryStore()
        let store = ParkedCarStore(store: backing, defaults: defaults())
        #expect(store.tripEnded(mode: .automobile, at: fix(), startedUnder: 0, currentSession: 0))
        #expect(store.parkedCar?.latitude == 40.75)
        let reloaded = ParkedCarStore(store: backing, defaults: defaults())
        #expect(reloaded.parkedCar == store.parkedCar)
        reloaded.forget()
        #expect(reloaded.parkedCar == nil)
        #expect(backing.storage[UserDataScope.guest.key(ParkedCarStore.storageKey)] == nil)
    }

    @Test func walkingTransitAndBadFixesNeverPark() {
        let store = ParkedCarStore(store: InMemoryStore(), defaults: defaults())
        #expect(!store.tripEnded(mode: .walking, at: fix(), startedUnder: 0, currentSession: 0))
        #expect(!store.tripEnded(mode: .transit, at: fix(), startedUnder: 0, currentSession: 0))
        #expect(!store.tripEnded(mode: .automobile, at: nil, startedUnder: 0, currentSession: 0))
        #expect(!store.tripEnded(mode: .automobile, at: fix(accuracy: 500), startedUnder: 0, currentSession: 0))
        #expect(!store.tripEnded(mode: .automobile, at: fix(age: 20 * 60), startedUnder: 0, currentSession: 0))
        #expect(store.parkedCar == nil)
    }

    @Test func settingTurnsParkingOff() {
        let suite = defaults()
        suite.set(false, forKey: ParkedCarStore.rememberParkingKey)
        let store = ParkedCarStore(store: InMemoryStore(), defaults: suite)
        #expect(!store.tripEnded(mode: .automobile, at: fix(), startedUnder: 0, currentSession: 0))
        #expect(!ParkedCarStore.remembersParking(suite))
        #expect(ParkedCarStore.remembersParking(defaults()))
    }

    /// A drive ended by a sign-out or account switch (the session moved on since it started)
    /// leaves no pin, for either account.
    @Test func aDriveEndedByAnAccountChangeParksNothing() {
        let store = ParkedCarStore(store: InMemoryStore(), defaults: defaults())
        #expect(!store.tripEnded(mode: .automobile, at: fix(), startedUnder: 4, currentSession: 5))
        #expect(store.parkedCar == nil)
        #expect(store.tripEnded(mode: .automobile, at: fix(), startedUnder: 5, currentSession: 5))
    }

    /// Each account has its own pin; switching shows the other's (or none), never carries one.
    @Test func pinsBelongToTheirAccount() {
        let backing = InMemoryStore()
        let store = ParkedCarStore(store: backing, defaults: defaults(), scope: .account("alice"), followsAccount: false)
        store.park(at: CLLocationCoordinate2D(latitude: 40.75, longitude: -73.99))
        store.switchScope(to: .account("bob"))
        #expect(store.parkedCar == nil)
        store.switchScope(to: .guest)
        #expect(store.parkedCar == nil)
        store.switchScope(to: .account("alice"))
        #expect(store.parkedCar?.latitude == 40.75)
        #expect(backing.storage[UserDataScope.account("alice").key(ParkedCarStore.storageKey)] != nil)
    }

    /// The unscoped pin older builds kept (whoever was signed in) is dropped, not adopted.
    @Test func theOldUnscopedPinIsDropped() throws {
        let backing = InMemoryStore()
        let old = ParkedCar(latitude: 1, longitude: 2, parkedAt: Date())
        backing.storage[ParkedCarStore.storageKey] = try JSONEncoder().encode(old)
        let store = ParkedCarStore(store: backing, defaults: defaults(), scope: .account("bob"), followsAccount: false)
        #expect(store.parkedCar == nil)
        #expect(backing.storage[ParkedCarStore.storageKey] == nil)
    }

    @Test func spokenDistancesReadNaturally() {
        #expect(Units.spokenDistance(meters: 400, usesMiles: true) == "a quarter mile")
        #expect(Units.spokenDistance(meters: 800, usesMiles: true) == "half a mile")
        #expect(Units.spokenDistance(meters: 150, usesMiles: true).hasSuffix("feet"))
        #expect(Units.spokenDistance(meters: 2_400, usesMiles: false).hasSuffix("kilometers"))
        #expect(Units.spokenDistance(meters: 300, usesMiles: false).hasSuffix("meters"))
    }
}
