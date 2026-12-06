import Foundation
import OSLog
import Synchronization

/// The one place every billed Google Maps Platform request asks before it goes out.
///
/// It says no when:
/// - the process is a test run (unit-test host or UI-test app), always, with no override;
/// - the build is a Debug build (Xcode runs, simulators) unless the scheme sets
///   `KOVA_ENABLE_GOOGLE=1` — dev runs were most of the bill;
/// - `KOVA_DISABLE_GOOGLE=1`, `-KovaDisableGoogle YES`, or any `-WaypointDebug…` launch flag is set;
/// - Tower's `google.enabled` is false (the remote kill switch);
/// - this device has already spent today's budget for that kind of call (`google.daily_budget`
///   for data calls, `google.daily_photo_budget` for photos — separate, so a day of browsing
///   photos can't take place cards or transit away);
/// - that API (Places or Routes) answered 429 (a Cloud Console quota) within the last hour.
///
/// A "no" throws `GooglePlacesError.disabled`, which every caller already treats like Google
/// being unreachable: the shelves, search-along-route and place cards fall back to MapKit, and
/// transit/bike fall back to Apple/Mapbox routing. Cache hits never reach the gate, so they are
/// neither blocked nor counted.
enum GoogleCallGate {
    enum Kind: String, CaseIterable, Sendable {
        case textSearch, details, reviews, nearby, photo, transitRoute, bicycleRoute

        /// Which daily allowance this call draws on.
        var bucket: Bucket { self == .photo ? .photos : .data }
        /// Which Cloud Console API (and so which quota) it hits.
        var api: API {
            switch self {
            case .transitRoute, .bicycleRoute: .routes
            case .textSearch, .details, .reviews, .nearby, .photo: .places
            }
        }
    }

    enum Bucket: String, Sendable { case data, photos }
    enum API: String, Sendable { case places, routes }

    /// Data calls (details, nearby, routes) per device per local day when Tower doesn't say.
    /// A heavy real user opens ~15 cards and a few dozen shelf searches a day.
    static let defaultDailyBudget = 300
    /// Photo requests per device per local day. A cold home screen in a new area is ~50.
    static let defaultDailyPhotoBudget = 800

    struct Environment: Sendable {
        var isRunningTests: Bool
        var isDebugBuild: Bool
        var forceEnabled: Bool
        var forceDisabled: Bool

        static var current: Environment {
            let env = ProcessInfo.processInfo.environment
            let args = ProcessInfo.processInfo.arguments
            #if DEBUG
            let debug = true
            #else
            let debug = false
            #endif
            let testing = NSClassFromString("XCTestCase") != nil
                || env["XCTestConfigurationFilePath"] != nil
                || env["XCTestSessionIdentifier"] != nil
                || env["XCTestBundlePath"] != nil
                || args.contains("-KovaUITesting")
            let disabled = env["KOVA_DISABLE_GOOGLE"] == "1"
                || UserDefaults.standard.bool(forKey: "KovaDisableGoogle")
                || args.contains { $0.hasPrefix("-WaypointDebug") }
            return Environment(isRunningTests: testing, isDebugBuild: debug,
                               forceEnabled: env["KOVA_ENABLE_GOOGLE"] == "1", forceDisabled: disabled)
        }
    }

    private static let environment = Environment.current

    /// Pure decision, for tests.
    static func allows(environment: Environment, config: RemoteConfig.GoogleSpend,
                       bucket: Bucket = .data, usedToday: Int) -> Bool {
        if environment.isRunningTests || environment.forceDisabled { return false }
        if environment.isDebugBuild && !environment.forceEnabled { return false }
        guard config.enabled else { return false }
        return usedToday < config.budget(for: bucket)
    }

    /// Checks and spends one call of the budget. Throws `.disabled` when the call may not go.
    /// `signedIn`: the call goes with a user token, so pauses for the proxy's anonymous budgets
    /// don't apply to it.
    static func spend(_ kind: Kind, signedIn: Bool = false) throws {
        if isPaused(kind, signedIn: signedIn) { throw GooglePlacesError.disabled }
        let config = RemoteFlags.config.googleSpendOrDefault
        let env = environment
        let bucket = kind.bucket
        let (ok, used) = counters.withLock { state -> (Bool, Int) in
            let day = today()
            let used = state[bucket, default: Counter()].used(on: day)
            guard allows(environment: env, config: config, bucket: bucket, usedToday: used) else { return (false, used) }
            state[bucket, default: Counter()].record(on: day, bucket: bucket)
            return (true, used + 1)
        }
        guard ok else {
            if used >= config.budget(for: bucket), used > 0, loggedBudgetHit.withLock({ $0.insert("\(bucket.rawValue)|\(today())").inserted }) {
                Logger.googleGate.notice("Daily Google \(bucket.rawValue, privacy: .public) budget reached (\(used, privacy: .public)); using free fallbacks")
            }
            throw GooglePlacesError.disabled
        }
    }

    /// One budget-hit log line per bucket per day, not one per refused call.
    private static let loggedBudgetHit = Mutex<Set<String>>([])

    // MARK: - Quota errors

    /// Google's answer when a Cloud Console quota is used up: 429 RESOURCE_EXHAUSTED.
    static func isQuotaError(status: Int) -> Bool { status == 429 }

    /// How long to stay off an API after a quota error. Console quotas reset at midnight
    /// Pacific; an hour keeps a quota-capped day from turning into a retry storm while still
    /// picking back up the same day if the cap was per-minute.
    static let quotaBackoff: TimeInterval = 3600
    /// Who a pause holds back. The proxy's daily budgets differ by caller: its anonymous share
    /// (`limit: anon`) and anonymous allowance of expensive calls (`anonx`) say nothing about a
    /// signed-in caller, and the per-user budget (`user`) nothing about a signed-out one.
    enum PauseScope: Hashable, Sendable {
        case everyone
        case signedOut
        /// `anonx`: only this kind of call, signed out. A place card's details run out while the
        /// cheaper calls (shelves, photos, the id lookup) carry on.
        case signedOutKind(Kind)
        case signedIn
    }

    private static func pauseKey(_ api: API, _ scope: PauseScope) -> String {
        let base = "googleCallGate.pausedUntil.\(api.rawValue)"
        switch scope {
        case .everyone: return base
        case .signedOut: return base + ".signedOut"
        case .signedOutKind(let kind): return base + ".signedOut.\(kind.rawValue)"
        case .signedIn: return base + ".signedIn"
        }
    }

    /// Pause deadlines by key, read through from `UserDefaults` so a pause outlives a relaunch.
    private static let pausedUntil = Mutex<[String: Double]>([:])

    private static func deadline(_ key: String) -> Double {
        pausedUntil.withLock { cache in
            if let known = cache[key] { return known }
            let stored = UserDefaults.standard.double(forKey: key)
            cache[key] = stored
            return stored
        }
    }

    private static var allScopes: [PauseScope] {
        [.everyone, .signedOut, .signedIn] + Kind.allCases.map { .signedOutKind($0) }
    }

    /// Pauses for the budget the proxy named. `retryAfter` is the server's `Retry-After` (Kova's
    /// proxy sends the seconds until its budget resets); without one, an hour. `global`, `ip`,
    /// `install` and a per-minute cap (no `limit`) hold back every call to that API.
    static func reportQuotaExceeded(_ api: API, kind: Kind? = nil, limit: String? = nil,
                                    retryAfter: TimeInterval? = nil, now: Date = Date()) {
        let scope: PauseScope = switch limit {
        case "anon": .signedOut
        case "anonx": kind.map { .signedOutKind($0) } ?? .signedOut
        case "user": .signedIn
        default: .everyone
        }
        pause(api, scope: scope, for: retryAfter ?? quotaBackoff, reason: "429 \(limit ?? "rate")", now: now)
    }

    /// Stays off one API for a while (clamped to a minute … a day), after the proxy refused it.
    static func pause(_ api: API, scope: PauseScope = .everyone, for seconds: TimeInterval, reason: String, now: Date = Date()) {
        let clamped = pauseDuration(seconds)
        let until = now.addingTimeInterval(clamped).timeIntervalSince1970
        let key = pauseKey(api, scope)
        let kept = max(deadline(key), until)
        pausedUntil.withLock { $0[key] = kept }
        UserDefaults.standard.set(kept, forKey: key)
        Logger.googleGate.notice("Google \(api.rawValue, privacy: .public) refused (\(reason, privacy: .public)); pausing for \(Int(clamped), privacy: .public) s")
    }

    /// A server's Retry-After, kept within a minute and a day: never a retry storm, never an
    /// API switched off for good by one bad header.
    static func pauseDuration(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return quotaBackoff }
        return min(24 * 3600, max(60, seconds))
    }

    private static func isActive(_ api: API, _ scope: PauseScope, now: Date) -> Bool {
        now.timeIntervalSince1970 < deadline(pauseKey(api, scope))
    }

    /// Whether every call to an API is paused right now (for tests and diagnostics).
    static func isPaused(_ api: API, now: Date = Date()) -> Bool {
        isActive(api, .everyone, now: now)
    }

    /// Whether this kind of call, made signed in or not, is held back right now.
    static func isPaused(_ kind: Kind, signedIn: Bool, now: Date = Date()) -> Bool {
        let api = kind.api
        if isActive(api, .everyone, now: now) { return true }
        if signedIn { return isActive(api, .signedIn, now: now) }
        return isActive(api, .signedOut, now: now) || isActive(api, .signedOutKind(kind), now: now)
    }

    /// Held back only because the caller is signed out: signing in would bring it back, which is
    /// what the place card's "sign in for more" hint says.
    static func signingInWouldLift(_ kind: Kind, now: Date = Date()) -> Bool {
        isPaused(kind, signedIn: false, now: now) && !isPaused(kind, signedIn: true, now: now)
    }

    /// Lifts the pauses for the anonymous budgets: the caller just signed in.
    static func liftSignedOutPauses() {
        clear(allScopes.filter { if case .everyone = $0 { false } else if case .signedIn = $0 { false } else { true } })
    }

    /// Lifts every pause (tests).
    static func resetPauses() {
        clear(allScopes)
    }

    private static func clear(_ scopes: [PauseScope]) {
        for api in [API.places, .routes] {
            for scope in scopes {
                let key = pauseKey(api, scope)
                pausedUntil.withLock { $0[key] = 0 }
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    // MARK: - Per-device daily counters

    private struct Counter {
        var day = ""
        var count = 0
        func used(on d: String) -> Int { d == day ? count : 0 }
        mutating func record(on d: String, bucket: Bucket) {
            if d != day { day = d; count = 0 }
            count += 1
            UserDefaults.standard.set(day, forKey: GoogleCallGate.dayKey(bucket))
            UserDefaults.standard.set(count, forKey: GoogleCallGate.countKey(bucket))
        }
    }

    private static func dayKey(_ b: Bucket) -> String { "googleCallGate.day.\(b.rawValue)" }
    private static func countKey(_ b: Bucket) -> String { "googleCallGate.count.\(b.rawValue)" }
    private static let counters = Mutex<[Bucket: Counter]>(Dictionary(uniqueKeysWithValues: [Bucket.data, .photos].map {
        ($0, Counter(day: UserDefaults.standard.string(forKey: dayKey($0)) ?? "",
                     count: UserDefaults.standard.integer(forKey: countKey($0))))
    }))

    private static func today() -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }
}

extension Logger {
    static let googleGate = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.danielguzman.waypoint", category: "google-gate")
}
