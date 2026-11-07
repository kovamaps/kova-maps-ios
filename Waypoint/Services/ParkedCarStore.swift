import CoreLocation
import Foundation
import Observation

/// Where the car was left, dropped automatically when a drive ends.
///
/// Apple Maps marks a parked car only when a CarPlay or Bluetooth connection drops, which most
/// phones never see. Waypoint already knows the one moment that matters — the end of a driving
/// trip, on the phone or in the car — so the pin is set there instead and shows up at the front
/// of the Places row until the next drive replaces it or the person forgets it. A walking or
/// transit trip never parks a car.
///
/// Stored in `UserDefaults`, not iCloud: the car is wherever this phone was, and syncing a stale
/// spot onto an iPad would be worse than nothing.
struct ParkedCar: Codable, Equatable {
    var latitude: Double
    var longitude: Double
    var parkedAt: Date

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// "Parked 5 min ago" — relative, because the exact time matters less than how long ago.
    var parkedText: String {
        let elapsed = Date().timeIntervalSince(parkedAt)
        guard elapsed >= 60 else { return "Parked just now" }
        return "Parked " + parkedAt.formatted(.relative(presentation: .named))
    }
}

@Observable
@MainActor
final class ParkedCarStore {
    static let shared = ParkedCarStore()

    static let storageKey = "waypoint.parkedCar"
    /// Settings toggle; on unless the person turns it off.
    static let rememberParkingKey = "waypoint.rememberParking"

    private(set) var parkedCar: ParkedCar?
    private let store: KeyValueStore
    private let defaults: UserDefaults

    init(store: KeyValueStore = UserDefaults.standard, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        if let data = store.data(forKey: Self.storageKey) {
            parkedCar = try? JSONDecoder().decode(ParkedCar.self, from: data)
        }
    }

    static func remembersParking(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: rememberParkingKey) == nil || defaults.bool(forKey: rememberParkingKey)
    }

    /// Called when a trip ends. Only a drive with a usable fix leaves a car behind.
    @discardableResult
    func tripEnded(mode: DirectionsViewModel.Mode, at location: CLLocation?, now: Date = Date()) -> Bool {
        guard mode == .automobile, Self.remembersParking(defaults),
              let location, location.horizontalAccuracy >= 0, location.horizontalAccuracy <= 100,
              now.timeIntervalSince(location.timestamp) < 5 * 60 else { return false }
        park(at: location.coordinate, on: now)
        return true
    }

    func park(at coordinate: CLLocationCoordinate2D, on date: Date = Date()) {
        let car = ParkedCar(latitude: coordinate.latitude, longitude: coordinate.longitude, parkedAt: date)
        parkedCar = car
        store.set(try? JSONEncoder().encode(car), forKey: Self.storageKey)
    }

    func forget() {
        parkedCar = nil
        store.set(nil, forKey: Self.storageKey)
    }
}
