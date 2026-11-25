import Foundation
import Synchronization

/// The one place every billed Google Maps Platform request asks before it goes out.
///
/// It says no when:
/// - the process is a test run (unit-test host or UI-test app), always, with no override;
/// - the build is a Debug build (Xcode runs, simulators) unless the scheme sets
///   `KOVA_ENABLE_GOOGLE=1` — dev runs were most of the bill;
/// - `KOVA_DISABLE_GOOGLE=1`, `-KovaDisableGoogle YES`, or any `-WaypointDebug…` launch flag is set;
/// - Tower's `google.enabled` is false (the remote kill switch);
/// - this device has already spent `google.daily_budget` billed calls today;
/// - Google answered 429 (a Cloud Console quota) within the last hour.
///
/// A "no" throws `GooglePlacesError.disabled`, which every caller already treats like Google
/// being unreachable: the shelves, search-along-route and place cards fall back to MapKit, and
/// transit/bike fall back to Apple/Mapbox routing. Cache hits never reach the gate, so they are
/// neither blocked nor counted.
enum GoogleCallGate {
    enum Kind: String, CaseIterable, Sendable {
        case textSearch, details, reviews, nearby, photo, transitRoute, bicycleRoute
    }

    /// Calls allowed per device per local day when Tower doesn't say. A heavy real user opens
    /// ~15 cards and ~60 photos a day; this leaves headroom while capping a runaway loop at
    /// roughly $10/device/day worst case.
    static let defaultDailyBudget = 300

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
                // UI-test runs launch the app as its own process; they all pass debug flags or this.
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
    static func allows(environment: Environment, config: RemoteConfig.GoogleSpend, usedToday: Int) -> Bool {
        if environment.isRunningTests || environment.forceDisabled { return false }
        if environment.isDebugBuild && !environment.forceEnabled { return false }
        guard config.enabled else { return false }
        return usedToday < config.dailyBudget
    }

    /// Whether Google may be called at all right now (no spend recorded). For deciding up front
    /// whether to even build a photo URL.
    static var isOpen: Bool {
        !isPausedForQuota && allows(environment: environment, config: RemoteFlags.config.googleSpendOrDefault,
               usedToday: counter.withLock { $0.used(on: today()) })
    }

    /// Checks and spends one call of the budget. Throws `.disabled` when the call may not go.
    static func spend(_ kind: Kind) throws {
        let config = RemoteFlags.config.googleSpendOrDefault
        let env = environment
        if isPausedForQuota { throw GooglePlacesError.disabled }
        let ok = counter.withLock { state -> Bool in
            let day = today()
            guard allows(environment: env, config: config, usedToday: state.used(on: day)) else { return false }
            state.record(on: day)
            return true
        }
        guard ok else { throw GooglePlacesError.disabled }
    }

    // MARK: - Quota errors

    /// Google's answer when a Cloud Console quota is used up: 429 RESOURCE_EXHAUSTED.
    static func isQuotaError(status: Int) -> Bool { status == 429 }

    /// How long to stay off Google after a quota error. Console quotas reset at midnight
    /// Pacific; an hour keeps a quota-capped day from turning into a retry storm while still
    /// picking back up the same day if the cap was per-minute.
    static let quotaBackoff: TimeInterval = 3600
    private static let pausedUntilKey = "googleCallGate.pausedUntil"
    private static let pausedUntil = Mutex(UserDefaults.standard.double(forKey: pausedUntilKey))

    static func reportQuotaExceeded(now: Date = Date()) {
        let until = now.addingTimeInterval(quotaBackoff).timeIntervalSince1970
        pausedUntil.withLock { $0 = until }
        UserDefaults.standard.set(until, forKey: pausedUntilKey)
    }

    private static var isPausedForQuota: Bool {
        Date().timeIntervalSince1970 < pausedUntil.withLock { $0 }
    }

    // MARK: - Per-device daily counter

    private struct Counter {
        var day: String
        var count: Int
        func used(on d: String) -> Int { d == day ? count : 0 }
        mutating func record(on d: String) {
            if d != day { day = d; count = 0 }
            count += 1
            UserDefaults.standard.set(day, forKey: GoogleCallGate.dayKey)
            UserDefaults.standard.set(count, forKey: GoogleCallGate.countKey)
        }
    }

    private static let dayKey = "googleCallGate.day"
    private static let countKey = "googleCallGate.count"
    private static let counter = Mutex(Counter(
        day: UserDefaults.standard.string(forKey: dayKey) ?? "",
        count: UserDefaults.standard.integer(forKey: countKey)))

    private static func today() -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }
}
