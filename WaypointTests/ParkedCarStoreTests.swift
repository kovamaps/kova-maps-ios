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

    @Test func drivingTripEndParksTheCarAndPersists() {
        let backing = InMemoryStore()
        let store = ParkedCarStore(store: backing, defaults: defaults())
        #expect(store.tripEnded(mode: .automobile, at: fix()))
        #expect(store.parkedCar?.latitude == 40.75)
        let reloaded = ParkedCarStore(store: backing, defaults: defaults())
        #expect(reloaded.parkedCar == store.parkedCar)
        reloaded.forget()
        #expect(reloaded.parkedCar == nil)
        #expect(backing.storage[ParkedCarStore.storageKey] == nil)
    }

    @Test func walkingTransitAndBadFixesNeverPark() {
        let store = ParkedCarStore(store: InMemoryStore(), defaults: defaults())
        #expect(!store.tripEnded(mode: .walking, at: fix()))
        #expect(!store.tripEnded(mode: .transit, at: fix()))
        #expect(!store.tripEnded(mode: .automobile, at: nil))
        #expect(!store.tripEnded(mode: .automobile, at: fix(accuracy: 500)))
        #expect(!store.tripEnded(mode: .automobile, at: fix(age: 20 * 60)))
        #expect(store.parkedCar == nil)
    }

    @Test func settingTurnsParkingOff() {
        let suite = defaults()
        suite.set(false, forKey: ParkedCarStore.rememberParkingKey)
        let store = ParkedCarStore(store: InMemoryStore(), defaults: suite)
        #expect(!store.tripEnded(mode: .automobile, at: fix()))
        #expect(!ParkedCarStore.remembersParking(suite))
        #expect(ParkedCarStore.remembersParking(defaults()))
    }

    @Test func spokenDistancesReadNaturally() {
        #expect(Units.spokenDistance(meters: 400, usesMiles: true) == "a quarter mile")
        #expect(Units.spokenDistance(meters: 800, usesMiles: true) == "half a mile")
        #expect(Units.spokenDistance(meters: 150, usesMiles: true).hasSuffix("feet"))
        #expect(Units.spokenDistance(meters: 2_400, usesMiles: false).hasSuffix("kilometers"))
        #expect(Units.spokenDistance(meters: 300, usesMiles: false).hasSuffix("meters"))
    }
}
