import Foundation
import OSLog
import Synchronization

/// What every Google Maps Platform request (through Kova's proxy, `GoogleProxy`) asks before it
/// goes out. The MapKit edition keeps no per-device budget (the proxy enforces Kova's budgets
/// server-side); it only holds back an API the proxy refused (401/429/503) for the time the
/// proxy asked, and never calls out from a test run.
///
/// A "no" throws `GooglePlacesError.disabled`, which every caller treats like Google being
/// unreachable: place cards and shelves fall back to MapKit, transit and bike to Apple routing.
enum GoogleCallGate {
    enum Kind: String, CaseIterable, Sendable {
        case textSearch, details, nearby, photo, transitRoute, bicycleRoute

        /// Which Cloud Console API (and so which proxy budget) it hits.
        var api: API {
            switch self {
            case .transitRoute, .bicycleRoute: .routes
            case .textSearch, .details, .nearby, .photo: .places
            }
        }
    }

    enum API: String, Sendable { case places, routes }

    /// Unit-test hosts never reach the network for Google.
    static let isRunningTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        return NSClassFromString("XCTestCase") != nil || env["XCTestConfigurationFilePath"] != nil
            || env["XCTestSessionIdentifier"] != nil || env["XCTestBundlePath"] != nil
    }()

    /// Throws `.disabled` when the call may not go. `signedIn`: the call goes with a user token,
    /// so pauses for the proxy's anonymous budgets don't apply to it.
    static func spend(_ kind: Kind, signedIn: Bool = false) throws {
        if isRunningTests || isPaused(kind, signedIn: signedIn) { throw GooglePlacesError.disabled }
    }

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
}

extension Logger {
    static let googleGate = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.danielguzman.waypoint", category: "google-gate")
}
