import CoreLocation
import Foundation
import Observation
import OSLog

/// Statewide payloads are fetched and parsed on a worker actor so multi-megabyte feeds cannot stall the map.
@MainActor @Observable
final class RoadworkService {
    private(set) var events: [RoadworkEvent] = []
    private let worker = RoadworkFeedWorker()
    private var lastRefresh = Date.distantPast
    private var lastCentre: CLLocationCoordinate2D?
    private var inFlight: Task<Void, Never>?

    var blockedCoordinates: [CLLocationCoordinate2D] {
        events.filter { $0.kind == .closure && $0.isActive() }.map(\.coordinate)
    }

    /// Movement re-filters cached statewide data; it does not bypass the per-feed download throttle.
    func refreshIfNeeded(near coordinate: CLLocationCoordinate2D) async {
        // Switched off from Kova Tower: drop what's showing rather than keep stale closures.
        guard RemoteFlags.allows(.incidentFeeds) else {
            events = []
            return
        }
        if let inFlight {
            await inFlight.value
            return
        }
        events = events.filter { $0.isActive() && Self.distance($0.coordinate, coordinate) <= 40_000 }
        if let lastCentre, Date().timeIntervalSince(lastRefresh) < 30,
           Self.distance(lastCentre, coordinate) <= 3_000 { return }
        lastCentre = coordinate
        lastRefresh = Date()
        let task = Task {
            await RoadworkFeedDirectory.shared.refreshIfNeeded()
            let feeds = RoadworkFeedDirectory.shared.feeds.filter { $0.enabled && $0.format == "wzdx" && $0.covers(coordinate) }
            var nearby: [RoadworkEvent] = []
            for feed in feeds {
                let parsed = await worker.events(for: feed) ?? events.filter { $0.id.hasPrefix(feed.url + ":") }
                nearby += parsed.filter { $0.isActive() && Self.distance($0.coordinate, coordinate) <= 40_000 }
            }
            guard RemoteFlags.allows(.incidentFeeds) else { events = []; return }
            events = nearby
            Logger.roadwork.info("Roadwork: \(nearby.count) nearby events from \(feeds.count) feeds")
        }
        inFlight = task
        await task.value
        inFlight = nil
    }

    private static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }
}

/// Cache raw snapshots, not filtered points, so moving into another part of a state costs no download.
private actor RoadworkFeedWorker {
    private let cache = DiskCache<Data>(name: "roadwork-wzdx", ttl: 600, retention: 86_400)
    private var retries: [String: RoadworkRetry] = [:]

    func events(for feed: RoadworkFeedDirectory.Feed) async -> [RoadworkEvent]? {
        let cached = await cache.cached(forKey: feed.url)
        let throttled = Date() < (retries[feed.url]?.nextAttempt ?? .distantPast)
        if cached?.isFresh == true || throttled {
            return cached.flatMap { try? RoadworkEvent.parse($0.value, source: feed.name, sourceID: feed.url) }
        }
        do {
            guard let url = URL(string: feed.url) else { throw URLError(.badURL) }
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
            let parsed = try RoadworkEvent.parse(data, source: feed.name, sourceID: feed.url)
            retries[feed.url] = nil
            await cache.store(data, forKey: feed.url)
            Logger.roadwork.info("\(feed.name, privacy: .public): parsed \(parsed.count) events")
            return parsed
        } catch {
            retries[feed.url, default: RoadworkRetry()].failed(at: Date())
            Logger.roadwork.error("\(feed.name, privacy: .public) failed: \(error.localizedDescription)")
            return cached.flatMap { try? RoadworkEvent.parse($0.value, source: feed.name, sourceID: feed.url) }
        }
    }
}

/// Allow a quick recovery after a dropped connection, then back off to the feed TTL.
struct RoadworkRetry: Sendable {
    private(set) var nextAttempt = Date.distantPast
    private var delay: TimeInterval = 30

    mutating func failed(at now: Date) {
        nextAttempt = now.addingTimeInterval(delay)
        delay = min(600, delay * 2)
    }
}
