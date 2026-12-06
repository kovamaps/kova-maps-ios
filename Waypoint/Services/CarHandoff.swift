import CoreLocation
import Foundation
import Observation

/// A place chosen on the phone, handed to the car screen so the driver need not type it again.
///
/// The phone's search card and Directions post here; the car screen, when connected, watches
/// `latest` and puts the trip to it up as a preview (Go starts it). A drive started on the
/// phone needs none of this: the car already adopts the shared trip in `NavigationViewModel`.
@Observable
@MainActor
final class CarHandoff {
    static let shared = CarHandoff()

    struct Destination: Equatable {
        let name: String
        let latitude: Double
        let longitude: Double
        /// Counts handoffs, so the same place chosen again later is still news.
        let sequence: Int
        let postedAt: Date
        /// The account session it was chosen in (`AccountSession`).
        var session = AccountSession.generation

        var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
    }

    private(set) var latest: Destination?
    private var sequence = 0

    /// Within this, the same place again (the card, then its Directions) is one handoff.
    nonisolated static let repeatWindow: TimeInterval = 120
    nonisolated static let samePlaceMetres: CLLocationDistance = 30

    /// Places that are not places someone means to drive to.
    nonisolated static func isHandoffWorthy(name: String, coordinate: CLLocationCoordinate2D) -> Bool {
        guard CLLocationCoordinate2DIsValid(coordinate), !(coordinate.latitude == 0 && coordinate.longitude == 0) else { return false }
        return !["Unknown Location", "Dropped Pin"].contains(name)
    }

    /// Returns whether the car will be told.
    @discardableResult
    func post(name: String, coordinate: CLLocationCoordinate2D, now: Date = Date()) -> Bool {
        guard Self.isHandoffWorthy(name: name, coordinate: coordinate) else { return false }
        if let latest, now.timeIntervalSince(latest.postedAt) < Self.repeatWindow,
           CLLocation(latitude: latest.latitude, longitude: latest.longitude)
               .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)) < Self.samePlaceMetres {
            return false
        }
        sequence += 1
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        latest = Destination(name: trimmed.isEmpty ? "Destination" : trimmed,
                             latitude: coordinate.latitude, longitude: coordinate.longitude,
                             sequence: sequence, postedAt: now)
        return true
    }

    /// The place still waiting for the car, if it was chosen in the account session open now:
    /// one browsed before a sign-in or sign-out is never shown on the car.
    var current: Destination? {
        latest.flatMap { $0.session == AccountSession.generation ? $0 : nil }
    }

    /// For tests.
    func reset() {
        latest = nil
    }
}
