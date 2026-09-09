import CoreLocation
import MapKit

/// Real bicycle routing with Apple first and Google retained as a coverage fallback.
///
/// The short memory cache removes duplicate route calculations caused by UI state settling or a
/// quick mode switch. Google also keeps its existing 15-minute disk cache, so fallback requests
/// remain cached across launches. A route is cached only after a provider actually returns one.
@MainActor
struct BicycleRoutesService {
    private struct CachedEntry {
        let routes: [RouteOption]
        let storedAt: Date
    }

    private static let ttl: TimeInterval = 15 * 60
    private static var cache: [String: CachedEntry] = [:]
    private static let maxEntries = 32

    private let apple = AppleRoutesService()
    private let google = GoogleBicycleService()

    func routes(
        from origin: CLLocationCoordinate2D,
        to destination: MKMapItem,
        stops: [MKMapItem] = []
    ) async throws -> [RouteOption] {
        let stopCoordinates = stops.map(\.placemark.coordinate)
        let key = Self.cacheKey(
            origin: origin,
            destination: destination.placemark.coordinate,
            stops: stopCoordinates
        )
        if let entry = Self.cache[key], Date().timeIntervalSince(entry.storedAt) < Self.ttl {
            return entry.routes
        }

        do {
            let routes = try await apple.computeRoutes(
                from: origin,
                to: destination,
                stops: stops,
                transportType: .cycling
            )
            if !routes.isEmpty {
                Self.store(routes, for: key)
                return routes
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // MapKit coverage varies by region. Falling through keeps Google's real BICYCLE mode
            // available without showing a car route or claiming Apple supplied a route it didn't.
        }

        let routes = try await google.routes(
            from: origin,
            to: destination.placemark.coordinate,
            stops: stopCoordinates
        )
        if !routes.isEmpty { Self.store(routes, for: key) }
        return routes
    }

    private static func store(_ routes: [RouteOption], for key: String) {
        let now = Date()
        cache = cache.filter { now.timeIntervalSince($0.value.storedAt) < ttl }
        if cache.count >= maxEntries,
           let oldest = cache.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
            cache.removeValue(forKey: oldest)
        }
        cache[key] = CachedEntry(routes: routes, storedAt: now)
    }

    /// About 100 metres: enough to collapse duplicate UI requests without reusing a route after
    /// the rider has materially moved.
    private static func cacheKey(
        origin: CLLocationCoordinate2D,
        destination: CLLocationCoordinate2D,
        stops: [CLLocationCoordinate2D]
    ) -> String {
        func rounded(_ value: Double) -> Double { (value * 1_000).rounded() / 1_000 }
        let points = ([origin] + stops + [destination]).map {
            "\(rounded($0.latitude)),\(rounded($0.longitude))"
        }
        return points.joined(separator: "|")
    }
}
