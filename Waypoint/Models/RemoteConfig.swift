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
        // Added in Tower's Nov 11 2026 controls. A key Tower doesn't send means on.
        var speedLimits = true
        var trafficColoring = true
        var transit = true
        var voiceGuidance = true
        var carPlay = true
        /// Our own 3D trees on the map (build 19). Off here if they ever cost too much to draw.
        var mapTrees = true
        /// Driving routes put onto the map's own roads (build 53), so a divided highway's line
        /// is on the carriageway the car is on. Off here falls back to Apple's line as it comes.
        var routeRoadMatching = true
        /// Toll points and NYC DOT traffic cameras (build 77): markers and toll warnings, on the
        /// phone and the car. Off hides both; speed and red-light cameras are not affected.
        var tollTrafficCameras = true

        enum CodingKeys: String, CodingKey {
            case indoorMaps = "indoor_maps", trafficReports = "traffic_reports", feedback
            case incidentFeeds = "incident_feeds", sync
            case speedLimits = "speed_limits", trafficColoring = "traffic_coloring", transit
            case voiceGuidance = "voice_guidance"
            // Builds 7 to 14 read "carplay" and crash on a CarPlay trip; from build 15 the car
            // screen answers to its own key, so Tower can keep the old builds off the car
            // (carplay = false) while the fixed ones stay on.
            case carPlay = "carplay_b17"
            case mapTrees = "map_trees"
            case routeRoadMatching = "route_road_matching"
            case tollTrafficCameras = "toll_traffic_cameras"
        }

        /// The stored key for each switch, as Tower names it (also what a platform override uses).
        static func key(for feature: RemoteConfig.Feature) -> String {
            switch feature {
            case .indoorMaps: CodingKeys.indoorMaps.rawValue
            case .trafficReports: CodingKeys.trafficReports.rawValue
            case .feedback: CodingKeys.feedback.rawValue
            case .incidentFeeds: CodingKeys.incidentFeeds.rawValue
            case .sync: CodingKeys.sync.rawValue
            case .speedLimits: CodingKeys.speedLimits.rawValue
            case .trafficColoring: CodingKeys.trafficColoring.rawValue
            case .transit: CodingKeys.transit.rawValue
            case .voiceGuidance: CodingKeys.voiceGuidance.rawValue
            case .carPlay: CodingKeys.carPlay.rawValue
            case .mapTrees: CodingKeys.mapTrees.rawValue
            case .routeRoadMatching: CodingKeys.routeRoadMatching.rawValue
            case .tollTrafficCameras: CodingKeys.tollTrafficCameras.rawValue
            }
        }

        func isOn(_ feature: RemoteConfig.Feature) -> Bool {
            switch feature {
            case .indoorMaps: indoorMaps
            case .trafficReports: trafficReports
            case .feedback: feedback
            case .incidentFeeds: incidentFeeds
            case .sync: sync
            case .speedLimits: speedLimits
            case .trafficColoring: trafficColoring
            case .transit: transit
            case .voiceGuidance: voiceGuidance
            case .carPlay: carPlay
            case .mapTrees: mapTrees
            case .routeRoadMatching: routeRoadMatching
            case .tollTrafficCameras: tollTrafficCameras
            }
        }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            indoorMaps = (try? c.decodeIfPresent(Bool.self, forKey: .indoorMaps)) ?? true
            trafficReports = (try? c.decodeIfPresent(Bool.self, forKey: .trafficReports)) ?? true
            feedback = (try? c.decodeIfPresent(Bool.self, forKey: .feedback)) ?? true
            incidentFeeds = (try? c.decodeIfPresent(Bool.self, forKey: .incidentFeeds)) ?? true
            sync = (try? c.decodeIfPresent(Bool.self, forKey: .sync)) ?? true
            speedLimits = (try? c.decodeIfPresent(Bool.self, forKey: .speedLimits)) ?? true
            trafficColoring = (try? c.decodeIfPresent(Bool.self, forKey: .trafficColoring)) ?? true
            transit = (try? c.decodeIfPresent(Bool.self, forKey: .transit)) ?? true
            voiceGuidance = (try? c.decodeIfPresent(Bool.self, forKey: .voiceGuidance)) ?? true
            carPlay = (try? c.decodeIfPresent(Bool.self, forKey: .carPlay)) ?? true
            mapTrees = (try? c.decodeIfPresent(Bool.self, forKey: .mapTrees)) ?? true
            routeRoadMatching = (try? c.decodeIfPresent(Bool.self, forKey: .routeRoadMatching)) ?? true
            tollTrafficCameras = (try? c.decodeIfPresent(Bool.self, forKey: .tollTrafficCameras)) ?? true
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

    /// Tower's switches for this platform alone (`platform_overrides.ios`). They can only take
    /// more away: a feature runs when neither the global switch nor this one says false, and
    /// the app is in maintenance when either says so.
    struct PlatformOverride: Codable, Equatable, Sendable {
        /// Only the switches stored as false; a missing key follows the global switch.
        var disabledFeatures: Set<String> = []
        var maintenance = Maintenance()
        var announcement = Announcement()
    }

    /// Tower's Google Maps Platform spend controls (`app_config` key `google`):
    /// `{"enabled": true, "daily_budget": 300, "daily_photo_budget": 800}`. `enabled: false` is
    /// the kill switch; the budgets are billed calls per device per local day. See `GoogleCallGate`.
    struct GoogleSpend: Codable, Equatable, Sendable {
        var enabled = true
        var dailyBudget = GoogleCallGate.defaultDailyBudget
        var dailyPhotoBudget = GoogleCallGate.defaultDailyPhotoBudget
        var dailyLookupBudget = GoogleCallGate.defaultDailyLookupBudget
        var dailyFallbackPhotoBudget = GoogleCallGate.defaultDailyFallbackPhotoBudget
        /// Read photos through the shared cached endpoint (`/places/photo-cached`) first. Off by
        /// default: the route isn't deployed, and Google's terms don't allow a shared photo cache
        /// today (kova-web docs/photo-cache.md). Switch on in Tower once both change.
        var photoEndpoint = false
        /// When that endpoint fails (or is switched off), fetch from Google directly, at most
        /// `dailyFallbackPhotoBudget` a day. Off means a failed endpoint shows placeholders
        /// instead of spending from this device.
        var photoDirectFallback = true
        /// How long a photo stays on the phone. Clamped to 0...30 days (`photoCacheDaysRange`); 0
        /// keeps nothing on disk and deletes what is there.
        var photoCacheDays = PhotoCache.defaultDays

        static let photoCacheDaysRange = 0...30

        init(enabled: Bool = true, dailyBudget: Int = GoogleCallGate.defaultDailyBudget,
             dailyPhotoBudget: Int = GoogleCallGate.defaultDailyPhotoBudget,
             dailyLookupBudget: Int = GoogleCallGate.defaultDailyLookupBudget,
             dailyFallbackPhotoBudget: Int = GoogleCallGate.defaultDailyFallbackPhotoBudget,
             photoEndpoint: Bool = false, photoDirectFallback: Bool = true,
             photoCacheDays: Int = PhotoCache.defaultDays) {
            self.enabled = enabled
            self.dailyBudget = dailyBudget
            self.dailyPhotoBudget = dailyPhotoBudget
            self.dailyLookupBudget = dailyLookupBudget
            self.dailyFallbackPhotoBudget = dailyFallbackPhotoBudget
            self.photoEndpoint = photoEndpoint
            self.photoDirectFallback = photoDirectFallback
            self.photoCacheDays = photoCacheDays
        }

        /// Every key optional, so a config cached by any earlier build still reads back.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
            dailyBudget = (try? c.decodeIfPresent(Int.self, forKey: .dailyBudget)) ?? GoogleCallGate.defaultDailyBudget
            dailyPhotoBudget = (try? c.decodeIfPresent(Int.self, forKey: .dailyPhotoBudget)) ?? GoogleCallGate.defaultDailyPhotoBudget
            dailyLookupBudget = (try? c.decodeIfPresent(Int.self, forKey: .dailyLookupBudget)) ?? GoogleCallGate.defaultDailyLookupBudget
            dailyFallbackPhotoBudget = (try? c.decodeIfPresent(Int.self, forKey: .dailyFallbackPhotoBudget)) ?? GoogleCallGate.defaultDailyFallbackPhotoBudget
            photoEndpoint = (try? c.decodeIfPresent(Bool.self, forKey: .photoEndpoint)) ?? false
            photoDirectFallback = (try? c.decodeIfPresent(Bool.self, forKey: .photoDirectFallback)) ?? true
            photoCacheDays = (try? c.decodeIfPresent(Int.self, forKey: .photoCacheDays)) ?? PhotoCache.defaultDays
        }

        func budget(for bucket: GoogleCallGate.Bucket) -> Int {
            switch bucket {
            case .data: dailyBudget
            case .photos: dailyPhotoBudget
            case .lookups: dailyLookupBudget
            case .fallbackPhotos: dailyFallbackPhotoBudget
            }
        }

        /// The on-phone photo lifetime in seconds, never past 30 days. 0: no disk cache.
        var photoCacheLifetime: TimeInterval {
            TimeInterval(min(max(photoCacheDays, Self.photoCacheDaysRange.lowerBound), Self.photoCacheDaysRange.upperBound)) * 86_400
        }
    }

    /// Nil when Tower sends no `google` row (and in configs cached by older builds).
    var googleSpend: GoogleSpend?
    var googleSpendOrDefault: GoogleSpend { googleSpend ?? GoogleSpend() }

    /// The global maintenance switch as Tower sent it. Use `maintenance` to act on.
    var globalMaintenance = Maintenance()
    var globalAnnouncement = Announcement()
    /// Nil when Tower sends no entry for iOS, or a malformed one.
    var platformOverride: PlatformOverride?

    /// Maintenance as it applies to this app: the platform's own when that is on (with its
    /// message, or the global one if it has none), otherwise the global one.
    var maintenance: Maintenance {
        get {
            guard let own = platformOverride?.maintenance, own.enabled else { return globalMaintenance }
            return Maintenance(enabled: true, message: own.message.isEmpty ? globalMaintenance.message : own.message)
        }
        set { globalMaintenance = newValue }
    }

    /// The platform's announcement when it is live, otherwise the global one.
    var announcement: Announcement {
        get {
            if let own = platformOverride?.announcement, own.isLive(at: Date()) { return own }
            return globalAnnouncement
        }
        set { globalAnnouncement = newValue }
    }

    enum CodingKeys: String, CodingKey {
        case globalMaintenance = "maintenance", globalAnnouncement = "announcement"
        case minimumVersion, latestVersion, features, platformOverride, googleSpend
    }

    var minimumVersion = MinimumVersion()
    var latestVersion = LatestVersion()
    var features = Features()

    static let normal = RemoteConfig()

    /// A Tower switch typed as a JSON bool, a 0/1 number or the string "true"/"false". Anything
    /// else is nil, so the default stays.
    static func flag(_ value: Any?) -> Bool? {
        switch value {
        case let b as Bool: return b
        case let n as NSNumber: return n.intValue != 0
        case let s as String:
            switch s.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true", "yes", "on", "1": return true
            case "false", "no", "off", "0": return false
            default: return nil
            }
        default: return nil
        }
    }

    /// A Tower number typed as a JSON number or a string ("1"). Anything else is nil.
    static func number(_ value: Any?) -> Int? {
        switch value {
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): return n.intValue
        case let s as String: return Int(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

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
            case "platform_overrides":
                // Only our own platform's entry; anything malformed in it is ignored piece by piece.
                guard let own = (value as? [String: Any])?["ios"] as? [String: Any] else { continue }
                var override = PlatformOverride()
                if let switches = own["features"] as? [String: Any] {
                    override.disabledFeatures = Set(switches.compactMap { ($0.value as? Bool) == false ? $0.key : nil })
                }
                if let m = own["maintenance"] as? [String: Any] {
                    override.maintenance.enabled = m["enabled"] as? Bool ?? false
                    override.maintenance.message = m["message"] as? String ?? ""
                }
                if let a = own["announcement"], JSONSerialization.isValidJSONObject(a),
                   let data = try? JSONSerialization.data(withJSONObject: a),
                   let announcement = try? decoder.decode(Announcement.self, from: data) {
                    override.announcement = announcement
                }
                config.platformOverride = override
            case "google":
                if let v = value as? [String: Any] {
                    var spend = GoogleSpend()
                    spend.enabled = Self.flag(v["enabled"]) ?? true
                    // A missing, zero-or-less or non-number budget keeps the default: a typo
                    // in Tower must not switch Google off for everyone.
                    if let budget = Self.number(v["daily_budget"]), budget > 0 { spend.dailyBudget = budget }
                    if let budget = Self.number(v["daily_photo_budget"]), budget > 0 { spend.dailyPhotoBudget = budget }
                    if let budget = Self.number(v["daily_lookup_budget"]), budget > 0 { spend.dailyLookupBudget = budget }
                    if let budget = Self.number(v["daily_fallback_photo_budget"]), budget > 0 { spend.dailyFallbackPhotoBudget = budget }
                    spend.photoEndpoint = Self.flag(v["photo_endpoint"]) ?? false
                    spend.photoDirectFallback = Self.flag(v["photo_direct_fallback"]) ?? true
                    if let days = Self.number(v["photo_cache_days"]), days >= 0 { spend.photoCacheDays = days }
                    config.googleSpend = spend
                }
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
    var storeURL: URL { latestVersion.storeURL ?? Self.defaultStoreURL }
    static let defaultStoreURL = URL(string: "https://apps.apple.com/app/id6827830148")!

    static func isVersion(_ current: String, below target: String) -> Bool {
        guard let t = versionParts(target), let c = versionParts(current) else { return false }
        for i in 0..<max(t.count, c.count) {
            let a = i < c.count ? c[i] : 0, b = i < t.count ? t[i] : 0
            if a != b { return a < b }
        }
        return false
    }

    /// Whether a feature may run: neither Tower's global switch nor its iOS one says false.
    ///
    /// Maintenance pauses the features that talk to our servers. It does not silence the
    /// voice, hide the speed limit or blank the car screen: those follow only their own
    /// switch, so a maintenance flag can never take guidance away from someone mid-drive.
    func allows(_ feature: Feature) -> Bool {
        if maintenance.enabled, feature.pausesInMaintenance { return false }
        guard features.isOn(feature) else { return false }
        return !(platformOverride?.disabledFeatures.contains(Features.key(for: feature)) ?? false)
    }

    enum Feature: CaseIterable, Sendable {
        case indoorMaps, trafficReports, feedback, incidentFeeds, sync
        case speedLimits, trafficColoring, transit, voiceGuidance, carPlay, mapTrees, routeRoadMatching
        case tollTrafficCameras

        var pausesInMaintenance: Bool {
            switch self {
            case .indoorMaps, .trafficReports, .feedback, .incidentFeeds, .sync, .transit: true
            case .speedLimits, .trafficColoring, .voiceGuidance, .carPlay, .mapTrees, .routeRoadMatching, .tollTrafficCameras: false
            }
        }
    }

    static func versionParts(_ s: String) -> [Int]? {
        let parts = s.trimmingCharacters(in: .whitespaces).split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }
    }

    static func date(_ s: String) -> Date? {
        Formatters.iso8601FractionalSeconds.date(from: s) ?? Formatters.iso8601.date(from: s)
    }

    /// A link from Tower (announcement, message, store URL) the app may open: https only, on
    /// Kova's own hosts or Apple's App Store/TestFlight, with no credentials or odd port. Anything
    /// else is dropped when the config is read, so a mistyped or hijacked switch can't send people
    /// to a phishing page, a plain-http one or another app's URL scheme.
    static func webURL(_ s: String) -> URL? { webURL(s, purpose: .tower) }

    enum LinkPurpose { case tower, place, phone }

    static func webURL(_ s: String, purpose: LinkPurpose) -> URL? {
        if purpose == .phone {
            // Permit common extension notation without passing arbitrary dial strings.
            let compact = s.lowercased().filter { !$0.isWhitespace && !"()-.".contains($0) }
            guard let match = compact.wholeMatch(of: /([+]?[0-9]{1,20})(?:(?:ext(?:ension)?|x|;ext=|,)([0-9]{1,10}))?/) else { return nil }
            let suffix = match.2.map { "," + String($0) } ?? ""
            return URL(string: "tel:\(match.1)\(suffix)")
        }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || (purpose == .place && scheme == "http"),
              components.user == nil, components.password == nil,
              components.port == nil || components.port == (scheme == "https" ? 443 : 80),
              let host = components.host?.lowercased(), !host.isEmpty,
              purpose == .place || isAllowedLinkHost(host),
              let url = components.url
        else { return nil }
        return url
    }

    static let allowedLinkHosts = ["apps.apple.com", "testflight.apple.com"]
    static let allowedLinkDomains = ["kovamaps.com"]

    static func isAllowedLinkHost(_ host: String) -> Bool {
        let host = host.hasSuffix(".") ? String(host.dropLast()) : host
        if allowedLinkHosts.contains(host) { return true }
        return allowedLinkDomains.contains { host == $0 || host.hasSuffix("." + $0) }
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

/// What this build tells Tower about itself at check-in (`report_client`, contract section 3).
enum ClientCheckIn {
    /// UI tests launch the app with this argument (`XCUIApplication.underTest()`).
    static let uiTestArgument = "-UITests"

    /// A test run rather than a person at the screen: unit tests hosting the app (channel
    /// `test`) or UI tests driving it (channel `dev`, marked by `uiTestArgument`). Paid work
    /// nobody looks at, such as the Discover prefetch, is skipped.
    static var isAutomatedRun: Bool {
        channel == "test" || ProcessInfo.processInfo.arguments.contains(uiTestArgument)
    }

    /// Every `app_config` key and feature switch this build honours, so Tower can show which
    /// builds a switch actually reaches before someone flips it. One entry per `Feature` case:
    /// a switch added to the app has to be named here or the test fails.
    static let configKeys: [String] = ["maintenance", "min_version", "latest_version", "announcement", "platform_overrides", "google"]
        + RemoteConfig.Feature.allCases.map { "features." + key(for: $0) }

    static func key(for feature: RemoteConfig.Feature) -> String {
        switch feature {
        case .indoorMaps: "indoor_maps"
        case .trafficReports: "traffic_reports"
        case .feedback: "feedback"
        case .incidentFeeds: "incident_feeds"
        case .sync: "sync"
        case .speedLimits: "speed_limits"
        case .trafficColoring: "traffic_coloring"
        case .transit: "transit"
        case .voiceGuidance: "voice_guidance"
        case .carPlay: "carplay_b17"
        case .mapTrees: "map_trees"
        case .routeRoadMatching: "route_road_matching"
        case .tollTrafficCameras: "toll_traffic_cameras"
        }
    }

    /// Only `production` and `beta` count as installs in Tower. A test run is `test`, a build
    /// from Xcode or on a simulator is `dev`, TestFlight (a sandbox receipt) is `beta`.
    static func channel(isDebugBuild: Bool, isSimulator: Bool, isRunningTests: Bool, receiptName: String?) -> String {
        if isRunningTests { return "test" }
        if isDebugBuild || isSimulator { return "dev" }
        return receiptName == "sandboxReceipt" ? "beta" : "production"
    }

    static var channel: String {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        // UI tests launch the app as its own process: a debug build on a simulator, so `dev`.
        let testing = NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        return channel(isDebugBuild: debug, isSimulator: simulator, isRunningTests: testing,
                       receiptName: Bundle.main.appStoreReceiptURL?.lastPathComponent)
    }
}
