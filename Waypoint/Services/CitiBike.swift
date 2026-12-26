import CoreLocation
import Foundation

// GBFS 1.1 requests are system-wide. Keep map coordinates out of requests and caches.
private struct CitiBikeFeed<Row: Decodable & Sendable>: Decodable, Sendable {
    struct Payload: Decodable, Sendable {
        // Consume one whole element even if a field in that station is malformed.
        private struct Entry: Decodable {
            let row: Row?
            init(from decoder: Decoder) { row = try? Row(from: decoder) }
        }

        let stations: [Row]
        private enum CodingKeys: CodingKey { case stations }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            stations = try container.decode([Entry].self, forKey: .stations).compactMap(\.row)
            guard !stations.isEmpty else { throw URLError(.cannotParseResponse) }
        }
    }

    let last_updated: TimeInterval
    let ttl: Int
    let data: Payload
}

struct CitiBikeSite: Decodable, Sendable {
    let station_id, name: String
    let lat, lon: Double
}

struct CitiBikeReport: Decodable, Sendable {
    let station_id: String
    let num_bikes_available, num_docks_available: Int
    let num_ebikes_available: Int?
    let is_installed, is_renting, is_returning: Int
    let last_reported: TimeInterval

    var installed: Bool {
        // Some removed stations still have a status row dated January 1970.
        is_installed == 1 && last_reported >= 31_536_000
    }
}

struct CitiBikeStation: Identifiable, Sendable {
    let site: CitiBikeSite
    let report: CitiBikeReport?
    let feedUpdated: Date?
    let updated: Date?
    let distance: Double
    var id: String { site.station_id }

    enum Availability: Equatable {
        case unknown, stale, closed
        case active(bikes: Int?, ebikes: Int?, docks: Int?)
    }

    func availability(at now: Date) -> Availability {
        guard let report, let feedUpdated, let updated else { return .unknown }
        guard now.timeIntervalSince(feedUpdated) <= 300, now.timeIntervalSince(updated) <= 1_200 else {
            return .stale
        }
        guard report.is_renting == 1 || report.is_returning == 1 else { return .closed }
        let renting = report.is_renting == 1
        // GBFS includes e-bikes in the total. Without a breakdown, show just the total.
        let ebikes = report.num_ebikes_available.map { min(max(0, $0), report.num_bikes_available) }
        return .active(bikes: renting ? report.num_bikes_available - (ebikes ?? 0) : nil,
                       ebikes: renting ? ebikes : nil,
                       docks: report.is_returning == 1 ? report.num_docks_available : nil)
    }
}

private struct BikeDiscovery: Decodable {
    struct Language: Decodable {
        struct Feed: Decodable { let name, url: String }
        let feeds: [Feed]
    }
    let data: [String: Language]

    func url(for name: String) -> URL? {
        guard let feed = data["en"]?.feeds.first(where: { $0.name == name }),
              let url = URL(string: feed.url), url.scheme == "https", url.host != nil else { return nil }
        return url
    }
}

actor CitiBikeService {
    static let shared = CitiBikeService(cacheURL: URL.cachesDirectory.appending(path: "bike-stations.plist"))
    static let discoveryURL = URL(string: "https://gbfs.citibikenyc.com/gbfs/gbfs.json")!
    static let pollInterval: TimeInterval = 180
    fileprivate typealias Fetch = @Sendable (URL) async throws -> (Data, HTTPURLResponse)

    private let sites: BikeFeedCache<CitiBikeSite>
    private let reports = BikeFeedCache<CitiBikeReport>(interval: pollInterval)
    private let fetch: Fetch
    private var discovery: Task<BikeDiscovery?, Never>?
    private var rediscoverAt = Date.distantPast

    init(cacheURL: URL? = nil, fetch: @escaping @Sendable (URL) async throws -> (Data, HTTPURLResponse) = { url in
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }) {
        sites = BikeFeedCache(interval: 86_400, cacheURL: cacheURL)
        self.fetch = fetch
    }

    private func endpoints(at now: Date) async -> BikeDiscovery? {
        if let discovery, now < rediscoverAt { return await discovery.value }
        let task = Task { [fetch] () -> BikeDiscovery? in
            guard let (data, response) = try? await fetch(Self.discoveryURL), response.statusCode == 200 else {
                return nil
            }
            return try? JSONDecoder().decode(BikeDiscovery.self, from: data)
        }
        discovery = task
        rediscoverAt = now.addingTimeInterval(86_400)
        return await task.value
    }

    struct Result: Sendable {
        let stations: [CitiBikeStation]
        let failed: Bool
        /// For a caller that was cancelled, which shows nothing of it.
        fileprivate static let calledOff = Result(stations: [], failed: true)
    }

    /// A cancelled caller (the phone locked, the section closed) starts no download. One already
    /// out is left to finish: other callers may be waiting for it too.
    func nearby(_ center: CLLocationCoordinate2D, now: Date = .now) async -> Result {
        guard !Task.isCancelled else { return .calledOff }
        let discovery = await endpoints(at: now)
        // Waiting for a shared task doesn't end with the caller's own cancellation.
        guard !Task.isCancelled else { return .calledOff }
        let base = URL(string: "https://gbfs.lyft.com/gbfs/1.1/bkn/en/")!
        let infoURL = discovery?.url(for: "station_information") ?? base.appending(path: "station_information.json")
        let statusURL = discovery?.url(for: "station_status") ?? base.appending(path: "station_status.json")
        async let info = sites.load(infoURL, at: now, fetch: fetch)
        async let status = reports.load(statusURL, at: now, fetch: fetch)
        let (metadata, availability) = await (info, status)
        let byID = Dictionary((availability.feed?.data.stations ?? []).map { ($0.station_id, $0) },
                              uniquingKeysWith: { $0.last_reported > $1.last_reported ? $0 : $1 })
        let origin = CLLocation(latitude: center.latitude, longitude: center.longitude)
        var nearest: [CitiBikeStation] = []
        for site in metadata.feed?.data.stations ?? [] {
            let report = byID[site.station_id]
            guard report?.installed != false else { continue }
            let distance = origin.distance(from: CLLocation(latitude: site.lat, longitude: site.lon))
            guard distance <= 5000 else { continue }
            // Compare server timestamps to one another, then anchor that age to our fetch.
            let updated = report.flatMap { report in
                availability.feed.map { feed in
                    availability.updated.addingTimeInterval(-max(0, feed.last_updated - report.last_reported))
                }
            }
            nearest.append(.init(site: site, report: report, feedUpdated: availability.updated,
                                 updated: updated, distance: distance))
        }
        return Result(stations: Array(nearest.sorted { $0.distance < $1.distance }.prefix(6)),
                      failed: metadata.failed || availability.failed)
    }
}

// An independent flight per feed lets a failed download retry without refetching its sibling.
// The task owns the cache update, so cancelling a view doesn't cancel other callers' work.
private actor BikeFeedCache<Row: Decodable & Sendable> {
    struct Snapshot: Sendable {
        let feed: CitiBikeFeed<Row>?
        let updated: Date
        var failed = false
    }

    private struct DiskEntry: Codable {
        let fetched: Date
        let data: Data
    }

    private let interval: TimeInterval
    private let cacheURL: URL?
    private var snapshot = Snapshot(feed: nil, updated: .distantPast)
    private var expires = Date.distantPast
    private var inFlight: Task<Snapshot, Never>?

    init(interval: TimeInterval, cacheURL: URL? = nil) {
        self.interval = interval
        self.cacheURL = cacheURL
    }

    func load(_ url: URL, at now: Date, fetch: @escaping CitiBikeService.Fetch) async -> Snapshot {
        if let inFlight { return await inFlight.value }
        if snapshot.feed == nil, let cacheURL,
           let data = try? Data(contentsOf: cacheURL),
           let entry = try? PropertyListDecoder().decode(DiskEntry.self, from: data),
           entry.fetched <= now,
           let feed = try? JSONDecoder().decode(CitiBikeFeed<Row>.self, from: entry.data) {
            snapshot = Snapshot(feed: feed, updated: entry.fetched)
            expires = entry.fetched.addingTimeInterval(max(interval, Double(feed.ttl)))
        }
        if now < expires { return snapshot }
        // The download is a task of its own, so nothing would stop it once made.
        guard !Task.isCancelled else { return snapshot }

        let task = Task {
            defer { inFlight = nil }
            do {
                let (data, response) = try await fetch(url)
                guard response.statusCode == 200 else { throw URLError(.badServerResponse) }
                let feed = try JSONDecoder().decode(CitiBikeFeed<Row>.self, from: data)
                let age = Self.feedAge(feed.last_updated, response: response)
                snapshot = Snapshot(feed: feed, updated: now.addingTimeInterval(-age))
                expires = now.addingTimeInterval(max(interval, Double(feed.ttl)))
                if let cacheURL {
                    let entry = DiskEntry(fetched: now, data: data)
                    try? PropertyListEncoder().encode(entry).write(to: cacheURL, options: .atomic)
                }
            } catch {
                snapshot.failed = true
            }
            return snapshot
        }
        inFlight = task
        return await task.value
    }

    private static func feedAge(_ timestamp: TimeInterval, response: HTTPURLResponse) -> TimeInterval {
        guard let date = response.value(forHTTPHeaderField: "Date") else { return 0 }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let server = format.date(from: date) else { return 0 }
        let age = TimeInterval(response.value(forHTTPHeaderField: "Age") ?? "") ?? 0
        return max(0, server.timeIntervalSince1970 + age - timestamp)
    }
}
