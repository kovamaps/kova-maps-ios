import Foundation
import OSLog
import Synchronization

/// The one place every billed Google Maps Platform request asks before it goes out.
///
/// It says no when:
/// - the process is a test run (unit-test host or UI-test app), always, with no override;
/// - the build is a Debug build (Xcode runs) or the app is running on any simulator (Release and
///   OTA builds included), unless the scheme sets `KOVA_ENABLE_GOOGLE=1` — dev runs were most of
///   the bill;
/// - `KOVA_DISABLE_GOOGLE=1`, `-KovaDisableGoogle YES`, or any `-WaypointDebug…` launch flag is set;
/// - Tower's `google.enabled` is false (the remote kill switch);
/// - this device has already spent today's budget for that kind of call (`google.daily_budget`
///   for data calls, `google.daily_photo_budget` for photos, `google.daily_lookup_budget` for the
///   free id-only lookups that find a list row's photo — separate, so a day of browsing photos
///   can't take place cards or transit away);
/// - Kova's proxy refused that API (429 for one of its budgets, 401, 503): paused for the
///   server's `Retry-After`, for everyone or only for the caller the refused budget covers
///   (`PauseScope`). A `KOVA_SERVICE_ROUTE = direct` build holds a restricted Google key, and
///   Google's own refusals (401, 429, 503) pause the same way through `GoogleProxy.check`; there
///   is no separate pause for a refused key.
///
/// A "no" throws `GooglePlacesError.disabled`, which every caller already treats like Google
/// being unreachable: the shelves, search-along-route and place cards fall back to MapKit, and
/// transit/bike fall back to Apple/Mapbox routing. Cache hits never reach the gate, so they are
/// neither blocked nor counted.
enum GoogleCallGate {
    enum Kind: String, CaseIterable, Sendable {
        case gemini, textSearch, details, reviews, nearby, photo, transitRoute, bicycleRoute
        /// The id-only Text Search and the photos-only Details call that find a photo for a list
        /// row Apple answered (`PlacePhotoLoader`). Both are Google's free "IDs Only" SKUs; they
        /// are gated (debug, simulator, kill switch) and capped only so a bug can't loop on them.
        case photoLookup
        /// A list photo bought straight from Google because the shared endpoint failed. Spent
        /// together with `.photo`, so it also counts against the photo budget, but capped much
        /// lower on its own: an endpoint outage must not turn every phone into a full-price buyer.
        case photoFallback

        /// Which daily allowance this call draws on.
        var bucket: Bucket {
            switch self {
            case .photo: .photos
            case .photoLookup: .lookups
            case .photoFallback: .fallbackPhotos
            default: .data
            }
        }
        /// Which Cloud Console API (and so which quota) it hits.
        var api: API {
            switch self {
            case .gemini: .gemini
            case .transitRoute, .bicycleRoute: .routes
            case .textSearch, .details, .reviews, .nearby, .photo, .photoLookup, .photoFallback: .places
            }
        }
    }

    enum Bucket: String, CaseIterable, Sendable { case data, photos, lookups, fallbackPhotos }
    enum API: String, Sendable { case places, routes, gemini }

    /// Data calls (details, nearby, routes) per device per local day when Tower doesn't say.
    /// A heavy real user opens ~15 cards and a few dozen shelf searches a day.
    static let defaultDailyBudget = 300
    /// Photo requests per device per local day that missed every cache (the phone's, and the
    /// shared server cache behind `/places/photo-cached`). A cold home screen in a new area is
    /// ~50 and a long browse through search results and guides another ~100, so 300 keeps
    /// photos on screen for normal use; a photo already on the phone never counts.
    static let defaultDailyPhotoBudget = 300
    /// Free id-only lookups per device per local day (one per Apple-answered row the first
    /// time it's seen; one more only on the direct fallback). Not billed; only a backstop
    /// against a runaway loop.
    static let defaultDailyLookupBudget = 600
    /// List photos per device per local day bought from Google directly when the shared endpoint
    /// fails (`google.daily_fallback_photo_budget`).
    static let defaultDailyFallbackPhotoBudget = 60

    struct Environment: Sendable {
        var isRunningTests: Bool
        var isDebugBuild: Bool
        var forceEnabled: Bool
        var forceDisabled: Bool
        /// Any simulator, whatever the build. Release and OTA builds installed on a simulator
        /// (agents' screenshot runs) slipped past the Debug check and spent real money.
        var isSimulator: Bool = false

        static var current: Environment {
            let env = ProcessInfo.processInfo.environment
            let args = ProcessInfo.processInfo.arguments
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
            let testing = NSClassFromString("XCTestCase") != nil
                || env["XCTestConfigurationFilePath"] != nil
                || env["XCTestSessionIdentifier"] != nil
                || env["XCTestBundlePath"] != nil
                || args.contains("-KovaUITesting")
            let disabled = env["KOVA_DISABLE_GOOGLE"] == "1"
                || UserDefaults.standard.bool(forKey: "KovaDisableGoogle")
                || args.contains { $0.hasPrefix("-WaypointDebug") }
            return Environment(isRunningTests: testing, isDebugBuild: debug,
                               forceEnabled: env["KOVA_ENABLE_GOOGLE"] == "1", forceDisabled: disabled,
                               isSimulator: simulator)
        }
    }

    private static let environment = Environment.current

    /// Whether this process may ever make a Google call (tests, Debug, simulator and launch
    /// flags; not the budget or kill switch). Lets callers skip work that only leads to one.
    static var environmentAllowsGoogle: Bool {
        allows(environment: environment, config: RemoteConfig.GoogleSpend(), usedToday: 0)
    }

    /// Pure decision, for tests.
    static func allows(environment: Environment, config: RemoteConfig.GoogleSpend,
                       bucket: Bucket = .data, usedToday: Int) -> Bool {
        if environment.isRunningTests || environment.forceDisabled { return false }
        if (environment.isDebugBuild || environment.isSimulator) && !environment.forceEnabled { return false }
        guard config.enabled else { return false }
        return usedToday < config.budget(for: bucket)
    }

    /// Checks and spends one call of the budget. Throws `.disabled` when the call may not go.
    /// One spent call: what to hand back with `refund` if it turns out not to have cost anything.
    struct Reservation: Sendable, Equatable {
        let kind: Kind
        /// The local day it was spent on. A refund only ever credits that day.
        let day: String
    }

    /// `user`: the account the call goes as (nil signed out); pauses for the proxy's anonymous
    /// budgets don't apply to a signed-in call, nor one account's pause to another.
    @discardableResult
    static func spend(_ kind: Kind, user: String? = nil) throws -> Reservation {
        if isPaused(kind, user: user) { throw GooglePlacesError.disabled }
        let config = RemoteFlags.config.googleSpendOrDefault
        let env = environment
        let bucket = kind.bucket
        let (ok, used, day) = counters.withLock { state -> (Bool, Int, String) in
            let day = today()
            let used = state[bucket, default: Counter()].used(on: day)
            guard allows(environment: env, config: config, bucket: bucket, usedToday: used) else { return (false, used, day) }
            state[bucket, default: Counter()].record(on: day, bucket: bucket)
            return (true, used + 1, day)
        }
        guard ok else {
            if used >= config.budget(for: bucket), used > 0, loggedBudgetHit.withLock({ $0.insert("\(bucket.rawValue)|\(day)").inserted }) {
                Logger.googleGate.notice("Daily Google \(bucket.rawValue, privacy: .public) budget reached (\(used, privacy: .public)); using free fallbacks")
            }
            throw GooglePlacesError.disabled
        }
        return Reservation(kind: kind, day: day)
    }

    /// Gives back one spent call: the request was answered from the server's own cache, or it
    /// never reached Google. Never below zero, and only ever to the day it was spent on: a
    /// refund landing after midnight can't credit the new day.
    static func refund(_ reservation: Reservation) {
        counters.withLock { state in
            state[reservation.kind.bucket, default: Counter()].refund(on: reservation.day, bucket: reservation.kind.bucket)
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
    /// signed-in caller, and one account's own budget (`user`) nothing about anyone else.
    enum PauseScope: Hashable, Sendable {
        case everyone
        case signedOut
        /// `anonx`: only this kind of call, signed out. A place card's details run out while the
        /// cheaper calls (shelves, photos, the id lookup) carry on.
        case signedOutKind(Kind)
        /// One account (the `sub` of its token): another account on this phone isn't held back.
        case user(String)
    }

    static let pauseKeyPrefix = "googleCallGate.pausedUntil."

    private static func pauseKey(_ api: API, _ scope: PauseScope) -> String {
        let base = pauseKeyPrefix + api.rawValue
        switch scope {
        case .everyone: return base
        case .signedOut: return base + ".signedOut"
        case .signedOutKind(let kind): return base + ".signedOut.\(kind.rawValue)"
        case .user(let id): return base + ".user.\(UserDataScope.keyComponent(id))"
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

    /// Pauses for the budget the proxy named. `user`: the account the refused call went as
    /// (nil signed out). `retryAfter` is the server's `Retry-After` (Kova's proxy sends the
    /// seconds until its budget resets); without one, an hour. `global`, `ip`, `install` and a
    /// per-minute cap (no `limit`) hold back every call to that API.
    static func reportQuotaExceeded(_ api: API, kind: Kind? = nil, limit: String? = nil, user: String? = nil,
                                    retryAfter: TimeInterval? = nil, now: Date = Date()) {
        let scope: PauseScope = switch limit {
        case "anon": .signedOut
        case "anonx": kind.map { .signedOutKind($0) } ?? .signedOut
        case "user": user.map { .user($0) } ?? .signedOut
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

    /// `Retry-After` within a minute and a day: never a hammering retry, never a week off.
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

    /// Whether this kind of call, made as `user` (nil: signed out), is held back right now.
    static func isPaused(_ kind: Kind, user: String?, now: Date = Date()) -> Bool {
        let api = kind.api
        if isActive(api, .everyone, now: now) { return true }
        if let user { return isActive(api, .user(user), now: now) }
        return isActive(api, .signedOut, now: now) || isActive(api, .signedOutKind(kind), now: now)
    }

    /// Held back only because the caller is signed out: signing in would bring it back, which is
    /// what the place card's "sign in for more" hint says.
    static func signingInWouldLift(_ kind: Kind, now: Date = Date()) -> Bool {
        isPaused(kind, user: nil, now: now) && !isActive(kind.api, .everyone, now: now)
    }

    /// Lifts every pause (tests).
    static func resetPauses() {
        pausedUntil.withLock { $0 = [:] }
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(pauseKeyPrefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Per-device daily counters

    /// Internal for tests.
    struct Counter {
        var day = ""
        var count = 0
        /// Where the count persists (tests pass their own).
        var defaults: UserDefaults = .standard
        func used(on d: String) -> Int { d == day ? count : 0 }
        mutating func record(on d: String, bucket: Bucket) {
            if d != day { day = d; count = 0 }
            count += 1
            defaults.set(day, forKey: GoogleCallGate.dayKey(bucket))
            defaults.set(count, forKey: GoogleCallGate.countKey(bucket))
        }
        mutating func refund(on d: String, bucket: Bucket) {
            guard d == day, count > 0 else { return }
            count -= 1
            defaults.set(count, forKey: GoogleCallGate.countKey(bucket))
        }
    }

    static func dayKey(_ b: Bucket) -> String { "googleCallGate.day.\(b.rawValue)" }
    static func countKey(_ b: Bucket) -> String { "googleCallGate.count.\(b.rawValue)" }
    private static let counters = Mutex<[Bucket: Counter]>(Dictionary(uniqueKeysWithValues: Bucket.allCases.map {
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
