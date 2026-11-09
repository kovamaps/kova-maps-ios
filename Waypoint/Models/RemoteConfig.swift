import Foundation

/// The switches Kova Tower controls, read from the public `app_config` table (see the kova-admin
/// repo's README for the contract). Everything here is plain values so the decisions made from it
/// are easy to test; fetching and caching live in `RemoteConfigService`.
///
/// Every field defaults to "the app works normally". A missing row, a missing key, a malformed
/// value or no network at all must never turn a feature off or lock anyone out — the remote config
/// can only take things away deliberately.
struct RemoteConfig: Codable, Equatable, Sendable {
    struct Maintenance: Codable, Equatable, Sendable {
        var enabled = false
        var message = ""
    }

    struct MinimumVersion: Codable, Equatable, Sendable {
        var ios: String?
        var message = ""
    }

    /// The newest release. Below it the app shows a dismissible nudge; it never blocks.
    struct LatestVersion: Codable, Equatable, Sendable {
        var ios: String?
        var message = ""
        var storeURL: URL?
    }

    struct Features: Codable, Equatable, Sendable {
        var indoorMaps = true
        var trafficReports = true
        var feedback = true
        var incidentFeeds = true
        var sync = true

        enum CodingKeys: String, CodingKey {
            case indoorMaps = "indoor_maps", trafficReports = "traffic_reports", feedback
            case incidentFeeds = "incident_feeds", sync
        }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            indoorMaps = (try? c.decodeIfPresent(Bool.self, forKey: .indoorMaps)) ?? true
            trafficReports = (try? c.decodeIfPresent(Bool.self, forKey: .trafficReports)) ?? true
            feedback = (try? c.decodeIfPresent(Bool.self, forKey: .feedback)) ?? true
            incidentFeeds = (try? c.decodeIfPresent(Bool.self, forKey: .incidentFeeds)) ?? true
            sync = (try? c.decodeIfPresent(Bool.self, forKey: .sync)) ?? true
        }
    }

    struct Announcement: Codable, Equatable, Sendable {
        enum Level: String, Codable, Sendable { case info, warning, critical }
        var enabled = false
        var title = ""
        var body = ""
        var level: Level = .info
        var url: URL?
        var startsAt: Date?
        var endsAt: Date?

        enum CodingKeys: String, CodingKey { case enabled, title, body, level, url, startsAt = "starts_at", endsAt = "ends_at" }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
            title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
            body = (try? c.decodeIfPresent(String.self, forKey: .body)) ?? ""
            level = (try? c.decodeIfPresent(Level.self, forKey: .level)) ?? .info
            url = (try? c.decodeIfPresent(String.self, forKey: .url)).flatMap { $0 }.flatMap(RemoteConfig.webURL)
            startsAt = (try? c.decodeIfPresent(String.self, forKey: .startsAt)).flatMap { $0 }.flatMap(RemoteConfig.date)
            endsAt = (try? c.decodeIfPresent(String.self, forKey: .endsAt)).flatMap { $0 }.flatMap(RemoteConfig.date)
        }

        /// Mirrors the decoder (ISO strings for dates), so the on-disk cache reads back exactly.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(enabled, forKey: .enabled)
            try c.encode(title, forKey: .title)
            try c.encode(body, forKey: .body)
            try c.encode(level, forKey: .level)
            try c.encodeIfPresent(url?.absoluteString, forKey: .url)
            try c.encodeIfPresent(startsAt.map { Formatters.iso8601.string(from: $0) }, forKey: .startsAt)
            try c.encodeIfPresent(endsAt.map { Formatters.iso8601.string(from: $0) }, forKey: .endsAt)
        }

        /// A stable identity for "the user dismissed this one": editing the text shows it again.
        var dismissalKey: String { "\(title)|\(body)|\(startsAt?.timeIntervalSince1970 ?? 0)" }

        func isLive(at now: Date) -> Bool {
            guard enabled, !(title.isEmpty && body.isEmpty) else { return false }
            if let startsAt, now < startsAt { return false }
            if let endsAt, now >= endsAt { return false }
            return true
        }
    }

    var maintenance = Maintenance()
    var minimumVersion = MinimumVersion()
    var latestVersion = LatestVersion()
    var features = Features()
    var announcement = Announcement()

    static let normal = RemoteConfig()

    /// Builds a config from the REST response: an array of `{key, value}` rows. Unknown keys are
    /// ignored and each known key is decoded on its own, so one bad value can't spoil the rest.
    static func parse(_ data: Data) -> RemoteConfig? {
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        var config = RemoteConfig()
        for row in rows {
            guard let key = row["key"] as? String, let value = row["value"],
                  JSONSerialization.isValidJSONObject(value),
                  let json = try? JSONSerialization.data(withJSONObject: value) else { continue }
            let decoder = JSONDecoder()
            switch key {
            case "maintenance":
                if let v = value as? [String: Any] {
                    config.maintenance.enabled = v["enabled"] as? Bool ?? false
                    config.maintenance.message = v["message"] as? String ?? ""
                }
            case "min_version":
                if let v = value as? [String: Any] {
                    config.minimumVersion.ios = (v["ios"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    config.minimumVersion.message = v["message"] as? String ?? ""
                }
            case "latest_version":
                if let v = value as? [String: Any] {
                    config.latestVersion.ios = (v["ios"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    config.latestVersion.message = v["message"] as? String ?? ""
                    config.latestVersion.storeURL = ((v["store_urls"] as? [String: Any])?["ios"] as? String).flatMap(webURL)
                }
            case "features":
                if let f = try? decoder.decode(Features.self, from: json) { config.features = f }
            case "announcement":
                if let a = try? decoder.decode(Announcement.self, from: json) { config.announcement = a }
            default:
                continue
            }
        }
        return config
    }

    /// True when `current` is older than the configured minimum. An unparseable minimum never
    /// blocks: locking every user out over a typo in Tower would be far worse than not blocking.
    func requiresUpdate(currentVersion: String) -> Bool {
        guard let minimum = minimumVersion.ios else { return false }
        return Self.isVersion(currentVersion, below: minimum)
    }

    /// True when a newer release exists but this build is still allowed to run.
    func updateAvailable(currentVersion: String) -> Bool {
        guard let latest = latestVersion.ios, !requiresUpdate(currentVersion: currentVersion) else { return false }
        return Self.isVersion(currentVersion, below: latest)
    }

    /// Where the update buttons go: the configured App Store link, or the known listing.
    var storeURL: URL { latestVersion.storeURL ?? URL(string: "https://apps.apple.com/app/id6827830148")! }

    static func isVersion(_ current: String, below target: String) -> Bool {
        guard let t = versionParts(target), let c = versionParts(current) else { return false }
        for i in 0..<max(t.count, c.count) {
            let a = i < c.count ? c[i] : 0, b = i < t.count ? t[i] : 0
            if a != b { return a < b }
        }
        return false
    }

    /// Whether a network feature may run. Maintenance mode pauses all of them.
    func allows(_ feature: Feature) -> Bool {
        if maintenance.enabled { return false }
        switch feature {
        case .indoorMaps: return features.indoorMaps
        case .trafficReports: return features.trafficReports
        case .feedback: return features.feedback
        case .incidentFeeds: return features.incidentFeeds
        case .sync: return features.sync
        }
    }

    enum Feature: Sendable { case indoorMaps, trafficReports, feedback, incidentFeeds, sync }

    static func versionParts(_ s: String) -> [Int]? {
        let parts = s.trimmingCharacters(in: .whitespaces).split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }
    }

    static func date(_ s: String) -> Date? {
        Formatters.iso8601FractionalSeconds.date(from: s) ?? Formatters.iso8601.date(from: s)
    }

    static func webURL(_ s: String) -> URL? {
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return url
    }
}

/// A message sent from Tower to everyone or to this user. Row-level security already limits the
/// rows to live ones, so the app only has to remember which it has shown.
struct RemoteMessage: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let body: String
    let level: RemoteConfig.Announcement.Level
    let url: URL?
    let createdAt: Date

    static func parse(_ data: Data) -> [RemoteMessage] {
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let idString = row["id"] as? String, let id = UUID(uuidString: idString),
                  let title = row["title"] as? String, let body = row["body"] as? String else { return nil }
            return RemoteMessage(
                id: id, title: title, body: body,
                level: (row["level"] as? String).flatMap(RemoteConfig.Announcement.Level.init(rawValue:)) ?? .info,
                url: (row["url"] as? String).flatMap(RemoteConfig.webURL),
                createdAt: (row["created_at"] as? String).flatMap(RemoteConfig.date) ?? .distantPast
            )
        }
        .sorted { $0.createdAt < $1.createdAt }
    }
}
