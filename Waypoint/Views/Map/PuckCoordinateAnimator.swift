import CoreLocation
import Observation

/// Interpolates trusted route-matched fixes between Core Location updates.
///
/// GPS and simulator location updates commonly arrive about once a second. The map camera
/// already glides between those fixes, but a coordinate-backed annotation otherwise jumps to
/// each fix. Mapbox's binding-based view annotation lets this single coordinate advance without
/// rebuilding the rest of the map content.
@Observable
@MainActor
final class PuckCoordinateAnimator {
    var coordinate = CLLocationCoordinate2D()

    private var animationTask: Task<Void, Never>?
    private var previousTimestamp: Date?
    private var previousFixWasMatched = false

    func reset(to coordinate: CLLocationCoordinate2D, timestamp: Date? = nil) {
        animationTask?.cancel()
        animationTask = nil
        self.coordinate = coordinate
        previousTimestamp = timestamp
        previousFixWasMatched = false
    }

    func update(
        to target: CLLocationCoordinate2D,
        timestamp: Date,
        isRouteMatched: Bool,
        reduceMotion: Bool
    ) {
        let start = coordinate
        let elapsed = previousTimestamp.map { timestamp.timeIntervalSince($0) } ?? 0
        let distance = CLLocation(latitude: start.latitude, longitude: start.longitude)
            .distance(from: CLLocation(latitude: target.latitude, longitude: target.longitude))

        previousTimestamp = timestamp
        animationTask?.cancel()
        animationTask = nil

        // Never animate an untrusted fix: drawing the dot between a trusted route point and a
        // raw off-route location would imply a position the device did not report. Large jumps,
        // stale timestamps, and the first point after an off-route fix also snap directly.
        guard isRouteMatched,
              previousFixWasMatched,
              !reduceMotion,
              elapsed.isFinite,
              (0.1...2.0).contains(elapsed),
              distance.isFinite,
              distance <= 250,
              distance > 0.5 else {
            coordinate = target
            previousFixWasMatched = isRouteMatched
            return
        }

        previousFixWasMatched = true
        let duration = min(max(elapsed, 0.15), 1.0)
        let startTime = ProcessInfo.processInfo.systemUptime
        animationTask = Task { [weak self] in
            while !Task.isCancelled {
                let progress = min(max(ProcessInfo.processInfo.systemUptime - startTime, 0) / duration, 1)
                self?.coordinate = Self.interpolate(start, target, progress: progress)
                guard progress < 1 else { break }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private static func interpolate(
        _ start: CLLocationCoordinate2D,
        _ end: CLLocationCoordinate2D,
        progress: Double
    ) -> CLLocationCoordinate2D {
        var longitudeDelta = end.longitude - start.longitude
        if longitudeDelta > 180 { longitudeDelta -= 360 }
        if longitudeDelta < -180 { longitudeDelta += 360 }
        return CLLocationCoordinate2D(
            latitude: start.latitude + (end.latitude - start.latitude) * progress,
            longitude: start.longitude + longitudeDelta * progress
        )
    }
}
