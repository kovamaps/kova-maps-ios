import CoreLocation
import Foundation

// Citi Bike's https://gbfs.citibikenyc.com/gbfs/gbfs.json advertises Lyft bkn GBFS 1.1.
// Both requests are system-wide. Keep map coordinates out of requests and caches.
struct CitiBikeFeed<Row: Decodable & Sendable>: Decodable, Sendable {
    struct Payload: Decodable, Sendable { let stations: [Row] }
    let last_updated: TimeInterval
    let ttl: Int
    let data: Payload

    func expires(after fetch: Date) -> Date {
        fetch.addingTimeInterval(TimeInterval(max(60, ttl)))
    }
}

struct CitiBikeSite: Decodable, Sendable {
    let station_id, name: String
    let lat, lon: Double
}

struct CitiBikeReport: Decodable, Sendable {
    let station_id: String
    let num_bikes_available, num_docks_available: Int
    let is_installed, is_renting, is_returning: Int
    let last_reported: TimeInterval
}

struct CitiBikeStation: Identifiable, Sendable {
    let site: CitiBikeSite
    let report: CitiBikeReport?
    let updated: Date?
    let distance: Double
    var id: String { site.station_id }

    enum Availability: Equatable {
        case unknown, stale, closed
        case active(bikes: Int?, docks: Int?)
    }

    func availability(at now: Date) -> Availability {
        guard let report, let updated, updated <= now.addingTimeInterval(60) else { return .unknown }
        guard now.timeIntervalSince(updated) <= 300 else { return .stale }
        guard report.is_installed == 1, report.is_renting == 1 || report.is_returning == 1 else { return .closed }
        return .active(bikes: report.is_renting == 1 ? report.num_bikes_available : nil,
                       docks: report.is_returning == 1 ? report.num_docks_available : nil)
    }
}

actor CitiBikeService {
    static let shared = CitiBikeService()
    typealias Sites = CitiBikeFeed<CitiBikeSite>
    typealias Reports = CitiBikeFeed<CitiBikeReport>
    private var sites: Sites?
    private var reports: Reports?
    private var sitesExpire = Date.distantPast
    private var reportsExpire = Date.distantPast
    private let fetch: @Sendable (URL) async throws -> Data

    init(fetch: @escaping @Sendable (URL) async throws -> Data = { url in
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 12))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }) {
        self.fetch = fetch
    }

    struct Result: Sendable {
        let stations: [CitiBikeStation]
        let failed: Bool
    }

    func nearby(_ center: CLLocationCoordinate2D, now: Date = .now) async -> Result {
        let base = URL(string: "https://gbfs.lyft.com/gbfs/1.1/bkn/en/")!
        var failed = false
        if now >= sitesExpire {
            do {
                let data = try await fetch(base.appending(path: "station_information.json"))
                let feed = try JSONDecoder().decode(Sites.self, from: data)
                guard !feed.data.stations.isEmpty else { throw URLError(.zeroByteResource) }
                sites = feed
                sitesExpire = max(feed.expires(after: now), now.addingTimeInterval(600))
            } catch { failed = true }
        }
        if now >= reportsExpire {
            do {
                let data = try await fetch(base.appending(path: "station_status.json"))
                let feed = try JSONDecoder().decode(Reports.self, from: data)
                guard !feed.data.stations.isEmpty else { throw URLError(.zeroByteResource) }
                reports = feed
                reportsExpire = feed.expires(after: now)
            } catch { failed = true }
        }
        let byID = Dictionary((reports?.data.stations ?? []).map { ($0.station_id, $0) },
                              uniquingKeysWith: { $0.last_reported > $1.last_reported ? $0 : $1 })
        let origin = CLLocation(latitude: center.latitude, longitude: center.longitude)
        var nearest: [CitiBikeStation] = []
        for site in sites?.data.stations ?? [] {
            let distance = origin.distance(from: CLLocation(latitude: site.lat, longitude: site.lon))
            guard distance <= 5000 else { continue }
            let report = byID[site.station_id]
            let updated = report.map { Date(timeIntervalSince1970: min($0.last_reported, reports?.last_updated ?? 0)) }
            nearest.append(.init(site: site, report: report, updated: updated, distance: distance))
        }
        return Result(stations: Array(nearest.sorted { $0.distance < $1.distance }.prefix(6)), failed: failed)
    }
}
