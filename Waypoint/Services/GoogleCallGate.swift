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
/// - that API (Places or Routes) answered 429 (a Cloud Console quota) within the last hour.
///
/// A "no" throws `GooglePlacesError.disabled`, which every caller already treats like Google
/// being unreachable: the shelves, search-along-route and place cards fall back to MapKit, and
/// transit/bike fall back to Apple/Mapbox routing. Cache hits never reach the gate, so they are
/// neither blocked nor counted.
enum GoogleCallGate {
    enum Kind: String, CaseIterable, Sendable {
        case textSearch, details, reviews, nearby, photo, transitRoute, bicycleRoute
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
            case .transitRoute, .bicycleRoute: .routes
            case .textSearch, .details, .reviews, .nearby, .photo, .photoLookup, .photoFallback: .places
            }
        }
    }

    enum Bucket: String, CaseIterable, Sendable { case data, photos, lookups, fallbackPhotos }
    enum API: String, Sendable { case places, routes }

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

    @discardableResult
    static func spend(_ kind: Kind) throws -> Reservation {
        if isPaused(kind.api) { throw GooglePlacesError.disabled }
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

    private static func isPaused(_ api: API) -> Bool {
        Date().timeIntervalSince1970 < pausedUntil.withLock { $0[api] ?? 0 }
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
