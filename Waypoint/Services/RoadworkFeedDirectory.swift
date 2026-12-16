import CoreLocation
import Foundation
import Observation
import OSLog

/// Public table rows extend coverage without a release; the bundle and disk copy cover offline launches.
@MainActor @Observable
final class RoadworkFeedDirectory {
    struct Feed: Codable, Sendable {
        let state: String
        let name: String
        let url: String
        let format: String
        let enabled: Bool

        /// Unknown states remain eligible so adding a table row never requires a new bounding box release.
        func covers(_ coordinate: CLLocationCoordinate2D) -> Bool {
            let bounds: (Double, Double, Double, Double)? = switch state.uppercased() {
            case "MN": (43.49, 49.39, -97.24, -89.48)
            case "NJ": (38.92, 41.36, -75.57, -73.89)
            case "WA": (45.54, 49.01, -124.85, -116.91)
            case "AZ": (31.33, 37.01, -114.82, -109.04)
            case "FL": (24.40, 31.01, -87.65, -79.90)
            default: nil
            }
            guard let (south, north, west, east) = bounds else { return true }
            return (south...north).contains(coordinate.latitude) && (west...east).contains(coordinate.longitude)
        }
    }

    static let shared = RoadworkFeedDirectory()
    static let bundled: [Feed] = [
        Feed(state: "MN", name: "Minnesota DOT", url: "https://mn.carsprogram.org/carsapi_v1/api/wzdx", format: "wzdx", enabled: true),
        Feed(state: "NJ", name: "New Jersey NJIT", url: "https://smartworkzones.njit.edu/nj/wzdx", format: "wzdx", enabled: true),
        Feed(state: "WA", name: "Washington DOT", url: "https://wzdx.wsdot.wa.gov/api/v4/WorkZoneFeed", format: "wzdx", enabled: true),
        Feed(state: "AZ", name: "Arizona Maricopa County", url: "https://wzdxapi.aztech.org/construction", format: "wzdx", enabled: true),
        Feed(state: "FL", name: "Florida DOT", url: "https://api.depot.fdot.gov/wzdx-latest", format: "wzdx", enabled: true)
    ]
    private(set) var feeds = bundled
    private var refreshTask: Task<Void, Never>?
    private static var storeURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("incident-feeds.json")
    }

    private init() {
        if let url = Self.storeURL, let data = try? Data(contentsOf: url),
           let rows = try? JSONDecoder().decode([Feed].self, from: data) { merge(rows) }
    }

    private var retryAfter = Date.distantPast

    /// All callers await the same refresh, including retries after an offline launch.

    func refreshIfNeeded() async {
        if let refreshTask { await refreshTask.value; return }
        guard Date() >= retryAfter else { return }
        let task = Task { await refresh() }
        refreshTask = task
        await task.value
    }

    private func refresh() async {
        guard let rawURL = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String,
              let key = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_ANON_KEY") as? String,
              !key.isEmpty, key != "YOUR_SUPABASE_ANON_KEY",
              let base = SupabaseBackend.projectURL(from: rawURL),
              let url = URL(string: base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/rest/v1/incident_feeds?select=state,name,url,format,enabled&enabled=eq.true") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(key, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
            let rows = try JSONDecoder().decode([Feed].self, from: data)
            merge(rows)
            if let url = Self.storeURL { try? FileProtection.write(data, to: url) }
            Logger.roadwork.info("Feed directory: \(self.feeds.count) feeds")
        } catch {
            refreshTask = nil
            retryAfter = Date().addingTimeInterval(30)
            Logger.roadwork.error("Feed directory failed: \(error.localizedDescription)")
        }
    }

    private func merge(_ rows: [Feed]) {
        var merged = Dictionary(uniqueKeysWithValues: Self.bundled.map { ($0.url, $0) })
        for row in rows where row.format == "wzdx" && URL(string: row.url)?.scheme == "https" { merged[row.url] = row }
        feeds = merged.values.filter(\.enabled).sorted { $0.url < $1.url }
    }
}
