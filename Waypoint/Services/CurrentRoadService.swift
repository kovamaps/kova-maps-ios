import CoreLocation
import Foundation
import Observation

/// The name of the road being driven, for the pill under the car.
///
/// Route steps only name the roads you turn onto, and our speed limit rows come without names,
/// so the road under the car is asked of Apple's geocoder: at most once every few seconds and
/// only after the car has moved on, which keeps well inside its limits. The last name stays up
/// while the next is looked up, and through a failed lookup, since a road rarely changes
/// without a turn.
@Observable
@MainActor
final class CurrentRoadService {
    private(set) var name: String?

    private let geocoder = CLGeocoder()
    private var askedAt: CLLocation?
    private var askedOn = Date.distantPast
    private var generation = 0
    private var inFlight = false

    nonisolated static let minimumMetres = 70.0
    nonisolated static let minimumSeconds: TimeInterval = 4

    /// Whether a fix is far enough on, in distance and time, to be worth another lookup.
    nonisolated static func isDue(movedMetres: Double?, sinceLast: TimeInterval) -> Bool {
        guard let movedMetres else { return true }
        return movedMetres >= minimumMetres && sinceLast >= minimumSeconds
    }

    /// Cheap to call on every GPS fix.
    func refresh(at coordinate: CLLocationCoordinate2D) {
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard !inFlight, Self.isDue(movedMetres: askedAt.map { here.distance(from: $0) },
                                    sinceLast: Date().timeIntervalSince(askedOn)) else { return }
        let request = generation
        inFlight = true
        askedAt = here
        askedOn = Date()
        Task { [weak self] in
            let road = try? await self?.geocoder.reverseGeocodeLocation(here).first?.thoroughfare
            guard let self, self.generation == request else { return }
            self.inFlight = false
            if let road, let cleaned = Self.cleaned(road), cleaned != self.name { self.name = cleaned }
        }
    }

    /// For a turn just made: ask at the next fix instead of waiting out the distance.
    func roadChanged(instruction: String?, at coordinate: CLLocationCoordinate2D?) {
        // A pre-turn completion must never overwrite the new street.
        cancelLookup()
        guard let instruction, let road = RoadName.turnedOnto(instruction) else { return }
        name = road
        if let coordinate {
            askedAt = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            askedOn = Date()
        }
    }

    func reset() {
        cancelLookup()
        name = nil
    }

    private func cancelLookup() {
        generation += 1
        geocoder.cancelGeocode()
        inFlight = false
        askedAt = nil
        askedOn = .distantPast
    }

    nonisolated static func cleaned(_ road: String) -> String? {
        let trimmed = road.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
