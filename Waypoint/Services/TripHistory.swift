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
}

@MainActor @Observable
final class TripHistory: NSObject {
    static let shared = TripHistory(scope: .current, directory: .cachesDirectory, defaults: .standard)
    private let directory: URL
    private let defaults: UserDefaults
    private var scope: UserDataScope
    private var file: URL { directory.appendingPathComponent(scope.key("recentTrips")) }
    private var preference: String { scope.key("rememberTrips") }
    private(set) var trips: [RecentTrip] = []
    private(set) var enabled = false
    private(set) var session = UUID()

    init(scope: UserDataScope, directory: URL, defaults: UserDefaults) {
        self.scope = scope
        self.directory = directory
        self.defaults = defaults
        super.init()
        load()
        NotificationCenter.default.addObserver(self, selector: #selector(changeAccount),
                                               name: UserDataScope.didChange, object: nil)
    }

    @objc private func changeAccount(_ note: Notification) {
        guard let next = note.object as? UserDataScope, next != scope else { return }
        if case .account = scope { setEnabled(false) }
        scope = next
        load()
    }

    private func load() {
        session = UUID()
        enabled = defaults.bool(forKey: preference)
        trips = []
        guard enabled, let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([RecentTrip].self, from: data) else { return }
        trips = Array(saved.filter(\.valid).prefix(10))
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
        save()
    }

    func remove(_ id: UUID) {
        trips.removeAll { $0.id == id }
        save()
    }

    func record(session started: UUID?, name: String, destination: CLLocationCoordinate2D,
                stops: [CLLocationCoordinate2D], mode: DirectionsViewModel.Mode) {
        guard enabled, started == session else { return }
        let trip = RecentTrip(id: UUID(), name: String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120)),
                              destination: .init(destination), stops: stops.map(RecentTrip.Point.init),
                              travelMode: mode.rawValue)
        guard trip.valid else { return }
        trips.removeAll { $0.destination == trip.destination && $0.stops == trip.stops && $0.mode == mode }
        trips = [trip] + trips.prefix(9)
        save()
    }

    // Caches is device-local, excluded from backup and disposable under storage pressure.
    private func save() {
        guard !trips.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        try? JSONEncoder().encode(trips).write(to: file, options: [.atomic, .completeFileProtection])
    }
}
