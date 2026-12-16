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

/// Belongs to the account that drove: each account (and the guest) has its own pin, under
/// `UserDataScope` keys, and the shared store follows sign-in and sign-out. Signing out or
/// deleting the account removes that account's pin from this device with its other places
/// (`UserDataVault.clearAccount`, `SyncCoordinator.clearDeviceCopy`), and a drive that was
/// started under another account session never leaves one (`tripEnded(startedUnder:)`).
@Observable
@MainActor
final class ParkedCarStore {
    static let shared = ParkedCarStore(store: UserDefaults.standard, scope: .current, followsAccount: true)

    /// The base key; each scope stores under `scope.key(storageKey)`. Before build 85 the pin
    /// sat under this key itself, for whoever was signed in: that copy is dropped, not adopted.
    static let storageKey = UserDataVault.parkedCarKey
    /// Settings toggle; on unless the person turns it off.
    static let rememberParkingKey = "waypoint.rememberParking"

    private var confirmedCar: ParkedCar?
    private var tentativeCar: ParkedCar?
    var parkedCar: ParkedCar? { tentativeCar ?? confirmedCar }

    /// Keep the sheet alive for gate selection after the parking decision is resolved.
    private(set) var airportArrival: AirportArrival?
    private var pendingKey: String { scope.key(UserDataVault.pendingArrivalKey) }
    private(set) var scope: UserDataScope
    private let store: KeyValueStore
    private let defaults: UserDefaults
    @ObservationIgnored private var scopeObserver: NSObjectProtocol?

    /// One fixed scope, not following the account (tests).
    convenience init(store: KeyValueStore = UserDefaults.standard, defaults: UserDefaults = .standard) {
        self.init(store: store, defaults: defaults, scope: .guest, followsAccount: false)
    }

    init(store: KeyValueStore, defaults: UserDefaults = .standard, scope: UserDataScope, followsAccount: Bool,
         notifications: NotificationCenter = .default) {
        self.store = store
        self.defaults = defaults
        self.scope = scope
        // The unscoped pin older builds kept: whose drive it was isn't known.
        if store.data(forKey: Self.storageKey) != nil { store.removeObject(forKey: Self.storageKey) }
        load()
        if followsAccount {
            scopeObserver = notifications.addObserver(forName: UserDataScope.didChange, object: nil,
                                                        queue: .main) { [weak self] note in
                guard let next = note.object as? UserDataScope else { return }
                MainActor.assumeIsolated { self?.switchScope(to: next) }
            }
        }
    }

    /// Opens another account's pin (or the guest's). Nothing is carried across.
    func switchScope(to next: UserDataScope) {
        dismissArrival()
        guard next != scope else { return }
        scope = next
        load()
    }

    private func load() {
        confirmedCar = store.data(forKey: scope.key(Self.storageKey)).flatMap { try? JSONDecoder().decode(ParkedCar.self, from: $0) }
        guard let data = store.data(forKey: pendingKey) else { return }
        guard Self.remembersParking(defaults),
              let arrival = try? JSONDecoder().decode(AirportArrival.Pending.self, from: data).restore() else {
            clearPending()
            return
        }
        airportArrival = arrival
        tentativeCar = arrival.tentativePin
    }

    func capture(_ arrival: AirportArrival) {
        guard arrival.session == AccountSession.generation else { return }
        dismissArrival()
        airportArrival = arrival
        guard Self.remembersParking(defaults) else { return }
        tentativeCar = arrival.tentativePin
        store.set(try? JSONEncoder().encode(AirportArrival.Pending(arrival)), forKey: pendingKey)
    }

    @discardableResult
    func resolve(_ arrival: AirportArrival, parked: Bool) -> Bool {
        guard airportArrival?.id == arrival.id else { return false }
        let saved = parked && tentativeCar != nil && arrival.saveParking(in: self)
        clearPending()
        return saved
    }

    func dismissArrival() {
        guard airportArrival != nil else { return }
        clearPending()
        airportArrival = nil
    }

    private func clearPending() {
        tentativeCar = nil
        store.removeObject(forKey: pendingKey)
    }

    static func remembersParking(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: rememberParkingKey) == nil || defaults.bool(forKey: rememberParkingKey)
    }

    /// Called when a trip ends. Only a drive with a usable fix leaves a car behind, and only
    /// while the account session the trip started under (`AccountSession.generation` at its
    /// start) is still the one open: a drive ended by a sign-out or an account switch leaves
    /// no pin, for the outgoing account or the incoming one.
    @discardableResult
    func tripEnded(mode: DirectionsViewModel.Mode, at location: CLLocation?, startedUnder session: Int,
                   now: Date = Date(), currentSession: Int = AccountSession.generation) -> Bool {
        guard session == currentSession,
              mode == .automobile, Self.remembersParking(defaults),
              let location, location.horizontalAccuracy >= 0, location.horizontalAccuracy <= 100,
              now.timeIntervalSince(location.timestamp) < 5 * 60 else { return false }
        park(at: location.coordinate, on: now)
        return true
    }

    func park(at coordinate: CLLocationCoordinate2D, on date: Date = Date()) {
        let car = ParkedCar(latitude: coordinate.latitude, longitude: coordinate.longitude, parkedAt: date)
        confirmedCar = car
        store.set(try? JSONEncoder().encode(car), forKey: scope.key(Self.storageKey))
    }

    func forget() {
        dismissArrival()
        confirmedCar = nil
        store.removeObject(forKey: scope.key(Self.storageKey))
    }
}
