import Foundation
import OSLog

/// The one way the app talks to the OpenStreetMap Overpass API, so speed limits, lane guidance
/// and indoor maps all share the same manners.
///
/// Overpass runs on donated servers with a [usage policy](https://dev.overpass-api.de/overpass-doc/en/preface/commons.html):
/// identify yourself, and back off when told to. Each service used to send its own unlabelled
/// requests and retry straight into a 429. Here every request carries a User-Agent, a busy
/// server is left alone for a while (longer each time it says no), and when one server is busy
/// the next mirror is tried. When every server is cooling down, requests fail straight away
/// without touching the network. The callers already treat a failure as "ask again later" and
/// read from their disk caches meanwhile.
actor OverpassClient {
    static let shared = OverpassClient()

    static let endpoints = [
        URL(string: "https://overpass-api.de/api/interpreter")!,
        URL(string: "https://maps.mail.ru/osm/tools/overpass/api/interpreter")!,
        URL(string: "https://overpass.private.coffee/api/interpreter")!,
    ]

    /// First back-off after a refusal; doubles on each refusal in a row, up to `maximumCooldown`.
    static let initialCooldown: TimeInterval = 60
    static let maximumCooldown: TimeInterval = 15 * 60

    private struct Cooldown {
        var until: Date
        var length: TimeInterval
    }

    private var cooldowns: [URL: Cooldown] = [:]
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
    }

    private static let userAgent: String = {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        return "Waypoint-iOS/\(version) (+https://xdaniel1.github.io/waypoint/support)"
    }()

    /// The response body for `query`, or nil if no server answered successfully.
    func data(for query: String, timeout: TimeInterval, session: URLSession = .shared) async -> Data? {
        for endpoint in Self.endpoints where !isCoolingDown(endpoint) {
            guard !Task.isCancelled else { return nil }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = timeout
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
                .data(using: .utf8)

            let status: Int
            let body: Data
            do {
                let (data, response) = try await session.data(for: request)
                status = (response as? HTTPURLResponse)?.statusCode ?? -1
                body = data
            } catch {
                // A timeout or a dropped connection says as little about the next server as a
                // dead network does, so it isn't worth spending a second request finding out.
                return nil
            }

            if (200..<300).contains(status) {
                cooldowns[endpoint] = nil
                return body
            }
            if Self.isRefusal(status) {
                backOff(endpoint, status: status)
                continue
            }
            // Anything else (a 400 for a bad query, say) would fail the same way everywhere.
            Logger.overpass.error("Overpass HTTP \(status, privacy: .public) from \(endpoint.host() ?? "?", privacy: .public)")
            return nil
        }
        return nil
    }

    /// Statuses that mean "too busy, come back later", not "that query is wrong".
    nonisolated static func isRefusal(_ status: Int) -> Bool {
        status == 429 || status == 502 || status == 503 || status == 504
    }

    func isCoolingDown(_ endpoint: URL) -> Bool {
        guard let cooldown = cooldowns[endpoint] else { return false }
        return now() < cooldown.until
    }

    private func backOff(_ endpoint: URL, status: Int) {
        let length = cooldowns[endpoint].map { min($0.length * 2, Self.maximumCooldown) } ?? Self.initialCooldown
        cooldowns[endpoint] = Cooldown(until: now().addingTimeInterval(length), length: length)
        Logger.overpass.info("Overpass \(endpoint.host() ?? "?", privacy: .public) refused (\(status, privacy: .public)); backing off \(Int(length), privacy: .public)s")
    }
}
