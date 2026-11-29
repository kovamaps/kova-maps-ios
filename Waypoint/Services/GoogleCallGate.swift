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
/// - that API (Places or Routes) answered 429 (a Cloud Console quota) within the last hour, or
///   refused the key (401/403) within the last 15 minutes.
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
    static func spend(_ kind: Kind) throws {
        _ = try reserve(kind)
    }

    /// One call's slot of the day's budget, taken by `reserve` in the same lock as the check.
    struct Reservation: Sendable, Equatable {
        let bucket: Bucket
        let day: String
    }

    /// `spend`, returning the slot so it can be given back with `release` when the request is
    /// known never to have left the phone (nothing was billed).
    static func reserve(_ kind: Kind) throws -> Reservation {
        if isPaused(kind.api) { throw GooglePlacesError.disabled }
        let config = RemoteFlags.config.googleSpendOrDefault
        let env = environment
        let bucket = kind.bucket
        let (ok, used, reservedDay) = counters.withLock { state -> (Bool, Int, String) in
            let day = today()
            let used = state[bucket, default: Counter()].used(on: day)
            guard allows(environment: env, config: config, bucket: bucket, usedToday: used) else { return (false, used, day) }
            state[bucket, default: Counter()].record(on: day, bucket: bucket)
            return (true, used + 1, day)
        }
        guard ok else {
            if used >= config.budget(for: bucket), used > 0, loggedBudgetHit.withLock({ $0.insert("\(bucket.rawValue)|\(today())").inserted }) {
                Logger.googleGate.notice("Daily Google \(bucket.rawValue, privacy: .public) budget reached (\(used, privacy: .public)); using free fallbacks")
            }
            throw GooglePlacesError.disabled
        }
        return Reservation(bucket: bucket, day: reservedDay)
    }

    /// Gives a slot back: its request never went out. A slot from an earlier day is spent.
    static func release(_ reservation: Reservation) {
        counters.withLock { state in
            state[reservation.bucket, default: Counter()].release(on: reservation.day, bucket: reservation.bucket)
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
    private static func pauseKey(_ api: API) -> String { "googleCallGate.pausedUntil.\(api.rawValue)" }
    private static let pausedUntil = Mutex<[API: Double]>([
        .places: UserDefaults.standard.double(forKey: pauseKey(.places)),
        .routes: UserDefaults.standard.double(forKey: pauseKey(.routes)),
    ])

    /// Pauses only the API that ran out: a Routes quota leaves place cards alone, and vice versa.
    static func reportQuotaExceeded(_ api: API, now: Date = Date()) {
        let until = now.addingTimeInterval(quotaBackoff).timeIntervalSince1970
        pausedUntil.withLock { $0[api] = until }
        UserDefaults.standard.set(until, forKey: pauseKey(api))
        Logger.googleGate.notice("Google \(api.rawValue, privacy: .public) quota exhausted (429); pausing for an hour")
    }

    /// Google's answer when the key itself is refused (401, 403): bad, restricted to another
    /// bundle, or its API switched off. About every request on that API, not the one that got it.
    static func isKeyError(status: Int) -> Bool { status == 401 || status == 403 }

    /// How long to stay off an API after the key was refused. Shorter than a quota pause: a key
    /// is fixed in the Cloud Console without the app knowing, so it should pick up soon after.
    static let keyBackoff: TimeInterval = 900

    /// Key refusals that pause the API, within `keyStrikeWindow`: one 401/403 alone may be a
    /// single request's (a stale photo name, a header lost in a hand-over), not the key's.
    static let keyStrikes = 2
    static let keyStrikeWindow: TimeInterval = 300
    private static let strikes = Mutex<[API: [Date]]>([:])

    /// One pause for the whole API when the key is refused (`keyStrikes` times): every photo and
    /// card on screen would otherwise each buy the same refusal.
    static func reportKeyRejected(_ api: API, now: Date = Date()) {
        let enough = strikes.withLock { strikes -> Bool in
            let recent = (strikes[api] ?? []).filter { now.timeIntervalSince($0) < keyStrikeWindow } + [now]
            strikes[api] = recent.count >= keyStrikes ? [] : recent
            return recent.count >= keyStrikes
        }
        guard enough else { return }
        let until = now.addingTimeInterval(keyBackoff).timeIntervalSince1970
        let longer = pausedUntil.withLock { paused -> Bool in
            // Never shortens a quota pause already running.
            guard until > (paused[api] ?? 0) else { return false }
            paused[api] = until
            return true
        }
        guard longer else { return }
        UserDefaults.standard.set(until, forKey: pauseKey(api))
        Logger.googleGate.notice("Google \(api.rawValue, privacy: .public) key refused (401/403); pausing for 15 minutes")
    }

    /// Whether that API is paused (a quota or a refused key). Costs nothing.
    static func isPaused(_ api: API, now: Date = Date()) -> Bool {
        now.timeIntervalSince1970 < pausedUntil.withLock { $0[api] ?? 0 }
    }

    /// Lifts a pause (tests, and nothing else: a pause ends on its own).
    static func clearPause(_ api: API) {
        strikes.withLock { $0[api] = nil }
        pausedUntil.withLock { $0[api] = 0 }
        UserDefaults.standard.removeObject(forKey: pauseKey(api))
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
        mutating func release(on d: String, bucket: Bucket) {
            guard d == day, count > 0 else { return }
            count -= 1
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
