import CoreLocation
import Foundation
import OSLog

/// Keeps the trip in progress on disk so it survives the app going away mid-drive.
///
/// A phone that runs out of memory behind a navigation app, a crash, or a driver who swipes the
/// app away at a set of lights all end the same way today: the route is gone, and getting it back
/// needs signal the car may not have. The route itself is just geometry and a list of turns — a
/// few tens of kilobytes — so there's no good reason for it to only exist in memory.
///
/// This is also the part of "offline navigation" that's actually achievable on MapKit. Apple's map
/// *tiles* can't be pre-downloaded by a third-party app: there's no public API for it, and the
/// data isn't ours to cache. So the honest offline story is that a trip you've already started
/// keeps working — the line, the turns, the distances, the voice — over whatever the map manages
/// to draw, rather than a promise of full offline maps that MapKit can't keep.
///
/// Lives in Application Support rather than Caches: the system is free to evict a cache under
/// storage pressure, and evicting the trip someone is driving is exactly the wrong moment.
@MainActor
final class ActiveTripStore {
    static let shared = ActiveTripStore()

    /// A trip older than this isn't one anybody is still driving.
    nonisolated static let resumeWindow: TimeInterval = 2 * 60 * 60
    /// Writing on every GPS fix would rewrite the whole route several times a second for a number
    /// that only matters if the app dies.
    private static let saveInterval: TimeInterval = 15

    private let url: URL?
    private var lastSave: Date = .distantPast
    /// Every write and delete of the file, in the order they were asked for, off the main thread.
    ///
    /// Encoding a long drive's geometry and writing it atomically took a few milliseconds of
    /// main-thread time every 15 seconds, right in the middle of the follow camera's frames. A
    /// serial queue keeps the order exact: a save asked for before `clear()` lands before the
    /// delete, so a write still waiting can't bring a cleared trip back, and `resumableTrip`
    /// reads only after everything asked for before it is done.
    private let disk = DispatchQueue(label: "app.kova.active-trip", qos: .utility)

    /// Tests: a trip file of their own, so they never touch the app's.
    init(fileURL: URL) {
        url = fileURL
    }

    private init() {
        let directory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        guard let directory else {
            url = nil
            return
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtection.level])
        url = directory.appendingPathComponent("active-trip.json")
    }

    /// The trip in progress, as little of it as is needed to pick it back up.
    struct SavedTrip: Codable, Sendable {
        struct Point: Codable, Sendable {
            let latitude: Double
            let longitude: Double

            init(_ coordinate: CLLocationCoordinate2D) {
                latitude = coordinate.latitude
                longitude = coordinate.longitude
            }

            var coordinate: CLLocationCoordinate2D {
                CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            }
        }

        struct Step: Codable, Sendable {
            let instruction: String
            let distanceMeters: Double
            let start: Point?
            let maneuver: String?
        }

        let destinationName: String
        let destination: Point
        let stops: [Point]
        let coordinates: [Point]
        let steps: [Step]
        let travelTime: TimeInterval
        let distanceMeters: Double
        let summary: String
        let savedAt: Date
        /// Which travel mode the trip was started in, as `DirectionsViewModel.Mode`'s raw value.
        /// Optional so trips saved before this existed still decode; those resume as driving.
        var travelMode: String? = nil
        /// Where the rider's stops fall in `coordinates`.
        ///
        /// Without these a resumed trip can't tell a stop already reached from one still ahead:
        /// `NavigationViewModel.markPassedStops` has nothing to compare progress against, so a
        /// reroute after a relaunch routes back through a stop visited since. Optional so trips
        /// saved before this existed still decode.
        var stopIndices: [Int]? = nil
        /// Whose trip it is (`UserDataScope.widgetOwner`: the guest or one account). Only that
        /// owner is offered it; a trip saved before this was recorded is offered to nobody.
        var owner: String? = nil

        var isResumable: Bool {
            Date().timeIntervalSince(savedAt) < ActiveTripStore.resumeWindow && coordinates.count > 1
        }

        var route: RouteOption {
            RouteOption(
                coordinates: coordinates.map(\.coordinate),
                travelTime: travelTime,
                distanceMeters: distanceMeters,
                summary: summary,
                transitSteps: [],
                steps: steps.map {
                    RouteStep(
                        instruction: $0.instruction,
                        distanceMeters: $0.distanceMeters,
                        startCoordinate: $0.start?.coordinate,
                        maneuver: $0.maneuver
                    )
                },
                stopIndices: stopIndices ?? []
            )
        }
    }

    /// Writes the trip, at most every few seconds.
    ///
    /// Transit trips aren't saved: their value is in departure times and live arrivals, and
    /// resuming one from twenty minutes ago would put a rider on a train that's long gone. Driving
    /// directions don't go off in the same way — the road is still the road.
    func save(
        route: RouteOption,
        destinationName: String,
        destinationCoordinate: CLLocationCoordinate2D,
        stops: [CLLocationCoordinate2D],
        force: Bool = false,
        travelMode: String = "automobile",
        owner: String = UserDataScope.current.widgetOwner
    ) {
        guard route.transitSegments.isEmpty, route.transitSteps.isEmpty else { return }
        guard force || Date().timeIntervalSince(lastSave) >= Self.saveInterval else { return }
        lastSave = Date()

        let trip = SavedTrip(
            destinationName: destinationName,
            destination: .init(destinationCoordinate),
            stops: stops.map(SavedTrip.Point.init),
            coordinates: route.coordinates.map(SavedTrip.Point.init),
            steps: route.steps.map {
                .init(
                    instruction: $0.instruction,
                    distanceMeters: $0.distanceMeters,
                    start: $0.startCoordinate.map(SavedTrip.Point.init),
                    maneuver: $0.maneuver
                )
            },
            travelTime: route.travelTime,
            distanceMeters: route.distanceMeters,
            summary: route.summary,
            savedAt: Date(),
            travelMode: travelMode,
            // `stops` is what's *left* — mid-drive it's `remainingStops`, while the route still
            // carries an index for every stop the trip started with. Taking the tail lines the two
            // up: the last N indices belong to the last N stops. Handing over the whole list would
            // be worse than saving nothing, because on resume the first index would sit behind the
            // driver, and the stop still ahead would be marked as already visited.
            stopIndices: Array(route.stopIndices.suffix(stops.count)),
            owner: owner
        )
        write(trip)
    }

    /// The saved trip, if there is one, it's recent enough to still be the one being driven, and
    /// `owner` (the guest or the account open now) saved it. Anyone else's is deleted.
    func resumableTrip(for owner: String = UserDataScope.current.widgetOwner) -> SavedTrip? {
        guard let url else { return nil }
        // After every write and delete already asked for: the answer is the file as the calls
        // before this one left it. Asked once at launch and on a few rare paths, so waiting out
        // a write in flight here is cheaper than ever answering from a file that's about to change.
        guard let data = disk.sync(execute: { try? Data(contentsOf: url) }) else { return nil }
        guard let trip = try? JSONDecoder().decode(SavedTrip.self, from: data) else {
            clear()
            return nil
        }
        guard trip.isResumable, trip.owner == owner else {
            clear()
            return nil
        }
        return trip
    }

    /// A saved trip offered for resuming, bound to the account session it was read under
    /// (`AccountSession.generation`): after a sign-in, sign-out or switch, the offer answers
    /// nothing, so the Resume button can't start the outgoing person's trip.
    struct ResumeOffer {
        let trip: SavedTrip
        let session: Int

        init(trip: SavedTrip, session: Int = AccountSession.generation) {
            self.trip = trip
            self.session = session
        }

        /// The trip, only while the session it was offered in is still the one open.
        func tripIfCurrent(session now: Int = AccountSession.generation) -> SavedTrip? {
            now == session ? trip : nil
        }
    }

    func clear() {
        lastSave = .distantPast
        guard let url else { return }
        disk.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Tests: returns once every write and delete asked for so far is done.
    func waitForDisk() {
        disk.sync {}
    }

    private func write(_ trip: SavedTrip) {
        guard let url else { return }
        disk.async {
            guard let data = try? JSONEncoder().encode(trip) else { return }
            do {
                try FileProtection.write(data, to: url)
            } catch {
                Logger.navigation.error("Couldn't save the active trip: \(error.localizedDescription)")
            }
        }
    }
}
