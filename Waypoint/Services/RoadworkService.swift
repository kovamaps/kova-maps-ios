import CoreLocation
import Foundation
import Observation
import OSLog

/// Statewide payloads are fetched and parsed on a worker actor so multi-megabyte feeds cannot stall the map.
@MainActor @Observable
final class RoadworkService {
    private var snapshots: [RoadworkSnapshot] = []
    var events: [RoadworkEvent] { snapshots.flatMap { $0.active(at: Date()) } }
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
        // Assigned only when something actually changes. This runs on every fix, and every
        // assignment to an observed property tells everything reading `events` (the map's
        // roadwork pins, the spoken warnings) that it changed, even when it's the same list again.
        guard RemoteFlags.allows(.incidentFeeds) else {
            if !snapshots.isEmpty { snapshots = [] }
            return
        }
        if let inFlight {
            await inFlight.value
            return
        }
        if let refiltered = Self.refiltered(snapshots, near: coordinate) { snapshots = refiltered }
        if let lastCentre, Date().timeIntervalSince(lastRefresh) < 30,
           Self.distance(lastCentre, coordinate) <= 3_000 { return }
        lastCentre = coordinate
        lastRefresh = Date()
        let task = Task {
            await RoadworkFeedDirectory.shared.refreshIfNeeded()
            let feeds = RoadworkFeedDirectory.shared.feeds.filter { $0.enabled && $0.format == "wzdx" && $0.covers(coordinate) }
            var nearby: [RoadworkSnapshot] = []
            for feed in feeds {
                let latest = await worker.events(for: feed)
                let snapshot = latest ?? snapshots.first { $0.url == feed.url }
                if let filtered = snapshot?.near(coordinate) { nearby.append(filtered) }
            }
            guard RemoteFlags.allows(.incidentFeeds) else { snapshots = []; return }
            // Only a real change is published: `MapScreen` draws `events`, so assigning the same
            // list every 30 s redrew the screen and its pins for nothing.
            if !Self.isSameList(nearby, snapshots) { snapshots = nearby }
            Logger.roadwork.info("Roadwork: \(self.events.count) nearby events from \(feeds.count) feeds")
        }
        inFlight = task
        await task.value
        inFlight = nil
    }

    /// `snapshots` cut down to what's near `coordinate` and still current, or nil if that's all of
    /// them already. `near` only ever removes events (and drops a snapshot left with none), keeping
    /// each one's `url` and `fetchedAt`, so the same snapshots with the same event counts are the
    /// same list.
    nonisolated static func refiltered(_ snapshots: [RoadworkSnapshot], near coordinate: CLLocationCoordinate2D,
                                       now: Date = Date()) -> [RoadworkSnapshot]? {
        let kept = snapshots.compactMap { $0.near(coordinate, now: now) }
        let unchanged = kept.count == snapshots.count && zip(kept, snapshots).allSatisfy {
            $0.url == $1.url && $0.fetchedAt == $1.fetchedAt && $0.events.count == $1.events.count
        }
        return unchanged ? nil : kept
    }

    /// Whether two lists hold the same events of the same downloads. By id, not by count: driving
    /// on can bring one closure into range as another leaves it.
    nonisolated static func isSameList(_ a: [RoadworkSnapshot], _ b: [RoadworkSnapshot]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy {
            $0.url == $1.url && $0.fetchedAt == $1.fetchedAt && $0.events.map(\.id) == $1.events.map(\.id)
        }
    }

    /// Tests: the snapshots a refresh would have left.
    func replaceSnapshots(_ replacement: [RoadworkSnapshot]) {
        snapshots = replacement
    }

    fileprivate nonisolated static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }
}

/// Keep the original success time even when a retry serves the disk copy.
struct RoadworkSnapshot: Sendable {
    static let retention: TimeInterval = 86_400
    let url: String
    let fetchedAt: Date
    let events: [RoadworkEvent]

    func active(at now: Date) -> [RoadworkEvent] {
        guard now.timeIntervalSince(fetchedAt) < Self.retention else { return [] }
        return events.filter { $0.isActive(now: now) }
    }

    func near(_ coordinate: CLLocationCoordinate2D, now: Date = Date()) -> Self? {
        let nearby = active(at: now).filter { RoadworkService.distance($0.coordinate, coordinate) <= 40_000 }
        return nearby.isEmpty ? nil : Self(url: url, fetchedAt: fetchedAt, events: nearby)
    }
}

/// The feeds already parsed, each for one stored download, so asking again within a download's
/// ten minutes doesn't parse the whole state again. Bounded: few feeds cover any one place.
struct RoadworkParsedFeeds: Sendable {
    static let maximumFeeds = 4
    static let maximumEvents = 20_000
    /// Oldest use first.
    private(set) var feeds: [RoadworkSnapshot] = []

    /// The parsed feed, if it is of the download stored at `storedAt`.
    mutating func feed(_ url: String, storedAt: Date) -> RoadworkSnapshot? {
        guard let index = feeds.firstIndex(where: { $0.url == url }) else { return nil }
        let found = feeds.remove(at: index)
        guard found.fetchedAt == storedAt else { return nil }
        feeds.append(found)
        return found
    }

    mutating func keep(_ feed: RoadworkSnapshot) {
        feeds.removeAll { $0.url == feed.url }
        feeds.append(feed)
        while feeds.count > Self.maximumFeeds || feeds.reduce(0, { $0 + $1.events.count }) > Self.maximumEvents {
            feeds.removeFirst()
        }
    }
}

/// Cache raw snapshots, not filtered points, so moving into another part of a state costs no download.
private actor RoadworkFeedWorker {
    private let cache = DiskCache<Data>(name: "roadwork-wzdx", ttl: 600, retention: RoadworkSnapshot.retention)
    private var retries: [String: RoadworkRetry] = [:]
    private var parsedFeeds = RoadworkParsedFeeds()

    func events(for feed: RoadworkFeedDirectory.Feed) async -> RoadworkSnapshot? {
        let cached = await cache.cached(forKey: feed.url)
        func fallback() -> RoadworkSnapshot? {
            guard let cached else { return nil }
            if let kept = parsedFeeds.feed(feed.url, storedAt: cached.cachedAt) { return kept }
            guard let parsed = try? RoadworkEvent.parse(cached.value, source: feed.name, sourceID: feed.url)
            else { return nil }
            let snapshot = RoadworkSnapshot(url: feed.url, fetchedAt: cached.cachedAt, events: parsed)
            parsedFeeds.keep(snapshot)
            return snapshot
        }
        let throttled = Date() < (retries[feed.url]?.nextAttempt ?? .distantPast)
        if cached?.isFresh == true || throttled {
            return fallback()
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
            // Under the time it was stored at, which is what the next ask compares. Not kept if
            // the store refused it (too big): there would be nothing to compare with.
            let storedAt = await cache.cached(forKey: feed.url).flatMap { $0.isFresh ? $0.cachedAt : nil }
            let snapshot = RoadworkSnapshot(url: feed.url, fetchedAt: storedAt ?? Date(), events: parsed)
            if storedAt != nil { parsedFeeds.keep(snapshot) }
            return snapshot
        } catch {
            retries[feed.url, default: RoadworkRetry()].failed(at: Date())
            Logger.roadwork.error("\(feed.name, privacy: .public) failed: \(error.localizedDescription)")
            return fallback()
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
