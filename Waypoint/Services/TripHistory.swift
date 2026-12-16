import MapKit
import Observation

struct RecentTrip: Codable, Identifiable {
    struct Point: Codable, Equatable {
        let latitude: Double
        let longitude: Double

        init(_ coordinate: CLLocationCoordinate2D) {
            latitude = coordinate.latitude
            longitude = coordinate.longitude
        }

        var valid: Bool {
            CLLocationCoordinate2DIsValid(.init(latitude: latitude, longitude: longitude))
                && (latitude != 0 || longitude != 0)
        }

        func item(named name: String? = nil) -> MKMapItem {
            let item = MKMapItem(location: CLLocation(latitude: latitude, longitude: longitude), address: nil)
            item.name = name
            return item
        }
    }

    let id: UUID
    let name: String
    let destination: Point
    let stops: [Point]
    let travelMode: String
    var mode: DirectionsViewModel.Mode? { .init(rawValue: travelMode) }
    var valid: Bool {
        mode?.startsNavigation == true && destination.valid && stops.count <= 25
            && stops.allSatisfy(\.valid) && !name.isEmpty
    }

    /// What VoiceOver reads for the row: the name, the mode and the stops, without the
    /// separator dot the subtitle shows.
    var accessibilityLabel: String {
        var parts = [name]
        if let mode { parts.append(Bundle.main.localizedString(forKey: mode.label, value: nil, table: nil)) }
        switch stops.count {
        case 0: break
        case 1: parts.append(String(localized: "1 stop"))
        default: parts.append(String(localized: "\(stops.count) stops"))
        }
        return parts.joined(separator: ", ")
    }
}

/// Completed trips the person chose to keep (Settings > Privacy & Data), newest first, at most
/// ten. Only the destination's name and coordinate, the confirmed stops and the travel mode:
/// never the origin, the path or a time. One file per scope (the guest, each account) in
/// Caches, so it stays on this device, is left out of backups and may be purged by iOS.
///
/// Leaving an account turns recording off for it and deletes its trips; deleting or expiring an
/// account's device copy deletes them too (`UserDataVault.clearAccount` → `erase(account:)`).
/// A trip is saved only under the `session` it started in, which changes with the account, the
/// switch and Clear, so a trip in progress never lands in the next person's list.
@MainActor @Observable
final class TripHistory {
    static let shared = TripHistory(scope: .current, directory: .cachesDirectory, defaults: .standard,
                                    followsAccount: true)
    nonisolated static let limit = 10
    nonisolated static let fileBase = "recentTrips"
    nonisolated static let preferenceBase = "rememberTrips"

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let defaults: UserDefaults
    private(set) var scope: UserDataScope
    @ObservationIgnored private var scopeObserver: NSObjectProtocol?
    private var file: URL { directory.appendingPathComponent(scope.key(Self.fileBase)) }
    private var preference: String { scope.key(Self.preferenceBase) }
    private(set) var trips: [RecentTrip] = []
    private(set) var enabled = false
    private(set) var session = UUID()
    /// False while the file exists but can't be read (before the first unlock after a restart):
    /// writing then would replace every saved trip with the one being added.
    @ObservationIgnored private var loaded = true

    init(scope: UserDataScope, directory: URL, defaults: UserDefaults, followsAccount: Bool = false) {
        self.scope = scope
        self.directory = directory
        self.defaults = defaults
        load()
        if followsAccount {
            scopeObserver = NotificationCenter.default.addObserver(forName: UserDataScope.didChange, object: nil,
                                                                   queue: .main) { [weak self] note in
                guard let next = note.object as? UserDataScope else { return }
                MainActor.assumeIsolated { self?.switchScope(to: next) }
            }
        }
    }

    /// Signing in, out or across: the departing account's trips go and its recording turns off
    /// (the guest's stay, as its favorites do). Then the next scope's own list opens.
    func switchScope(to next: UserDataScope) {
        guard next != scope else { return }
        if case .account = scope { setEnabled(false) }
        scope = next
        load()
    }

    /// Removes an account's trips and its setting from this device, whether or not it is open.
    /// `defaults`: where the setting lives (the live store is `UserDefaults.standard`, the same
    /// one account copies use).
    nonisolated static func erase(account id: String, directory: URL = .cachesDirectory,
                                  defaults: KeyValueStore = UserDefaults.standard) {
        let scope = UserDataScope.account(id)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(scope.key(fileBase)))
        defaults.removeObject(forKey: scope.key(preferenceBase))
    }

    private func load() {
        session = UUID()
        enabled = defaults.bool(forKey: preference)
        trips = []
        loaded = true
        guard enabled, FileManager.default.fileExists(atPath: file.path) else { return }
        loaded = readFile()
    }

    /// True when the file was read (a corrupt one reads as empty, and is replaced at the next
    /// save); false when it couldn't be opened at all.
    private func readFile() -> Bool {
        guard let data = try? Data(contentsOf: file) else { return false }
        let saved = (try? JSONDecoder().decode([RecentTrip].self, from: data)) ?? []
        trips = Array(saved.filter(\.valid).prefix(Self.limit))
        return true
    }

    /// Before changing the list: a file that couldn't be read at launch is tried again.
    private func ready() -> Bool {
        if !loaded { loaded = readFile() }
        return loaded
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: preference)
        session = UUID()
        if !value { clear() }
    }

    func clear() {
        session = UUID()
        trips = []
        loaded = true
        save()
    }

    func remove(_ id: UUID) {
        guard ready() else { return }
        trips.removeAll { $0.id == id }
        save()
    }

    func record(session started: UUID?, name: String, destination: CLLocationCoordinate2D,
                stops: [CLLocationCoordinate2D], mode: DirectionsViewModel.Mode) {
        guard enabled, started == session, ready() else { return }
        let trip = RecentTrip(id: UUID(), name: String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120)),
                              destination: .init(destination), stops: stops.map(RecentTrip.Point.init),
                              travelMode: mode.rawValue)
        guard trip.valid else { return }
        trips.removeAll { $0.destination == trip.destination && $0.stops == trip.stops && $0.mode == mode }
        trips = [trip] + trips.prefix(Self.limit - 1)
        save()
    }

    // Caches is device-local, excluded from backup and disposable under storage pressure. The
    // app's usual protection class (`FileProtection`), not `complete`, and set on every write
    // rather than kept from the file it replaces: arrival is often recorded with the phone
    // locked (CarPlay, a walk with the phone in a pocket), and a `complete` file can't be
    // created or read then.
    private func save() {
        guard !trips.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard let data = try? JSONEncoder().encode(trips) else { return }
        try? data.write(to: file, options: FileProtection.writeOptions)
    }
}
