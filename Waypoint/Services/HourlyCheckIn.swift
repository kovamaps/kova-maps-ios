import Foundation
import OSLog

enum ClientCheckInError: Error, Equatable {
    /// The database has no `report_client_hour` yet (PostgREST `PGRST202`).
    case hourlyRPCMissing
}

/// Tells Tower this install is in use, at most once per UTC clock hour: at launch and each
/// time the app comes back to the foreground. An app left open counts in the hour it was
/// opened; one opened again later in the day counts again.
///
/// The hour is marked only once Tower has taken the check-in, so a failed one is tried again
/// at the next foreground. Settings → Privacy & Data → Share Install Count turns it off.
@MainActor
final class HourlyCheckIn {
    /// Which RPC a check-in goes to.
    enum Route: Equatable, Sendable {
        /// `report_client_hour`, with the phone's offset from UTC in minutes east.
        case hourly(utcOffsetMinutes: Int)
        /// `report_client`, for a database without `report_client_hour`.
        case legacy
    }

    /// Sends one check-in; throws `ClientCheckInError.hourlyRPCMissing` when Tower has no
    /// `report_client_hour`.
    typealias Send = @MainActor (Route) async throws -> Void

    static let lastHourKey = "clientCheckIn.lastUTCHour"

    private let defaults: UserDefaults
    private let send: Send
    private let now: () -> Date
    private let timeZone: () -> TimeZone
    private var inFlight: Task<Void, Never>?
    /// Tower answered that `report_client_hour` doesn't exist: `report_client` for the rest of
    /// this run, instead of asking again at every foreground.
    private(set) var usesLegacyRPC = false

    init(defaults: UserDefaults, now: @escaping () -> Date = Date.init,
         timeZone: @escaping () -> TimeZone = HourlyCheckIn.systemTimeZone, send: @escaping Send) {
        self.defaults = defaults
        self.now = now
        self.timeZone = timeZone
        self.send = send
    }

    /// The phone's time zone as it is now. The cached zone is dropped first: one changed while
    /// the app sat in the background (a flight, a border) would otherwise give a stale offset.
    nonisolated static func systemTimeZone() -> TimeZone {
        NSTimeZone.resetSystemTimeZone()
        return .autoupdatingCurrent
    }

    /// The UTC clock hour `date` falls in, counted from 1970.
    nonisolated static func utcHour(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 / 3600).rounded(.down))
    }

    /// Minutes east of UTC in `zone` at `date` (New York in winter: -300, Tokyo: 540).
    nonisolated static func utcOffsetMinutes(_ zone: TimeZone, at date: Date) -> Int {
        zone.secondsFromGMT(for: date) / 60
    }

    /// The last hour Tower took a check-in for.
    var lastHour: Int? { defaults.object(forKey: Self.lastHourKey) as? Int }

    /// Checks in unless this hour already has one, one is already out, or the person turned
    /// the install count off. Returns the check-in it started or joined (tests wait on it).
    @discardableResult
    func checkInIfDue() -> Task<Void, Never>? {
        guard Preferences.sharesUsageCount(defaults) else { return nil }
        if let inFlight { return inFlight }
        let date = now()
        let hour = Self.utcHour(date)
        guard lastHour != hour else { return nil }
        let route: Route = usesLegacyRPC ? .legacy : .hourly(utcOffsetMinutes: Self.utcOffsetMinutes(timeZone(), at: date))
        let task = Task { await self.perform(route, hour: hour) }
        inFlight = task
        return task
    }

    private func perform(_ route: Route, hour: Int) async {
        defer { inFlight = nil }
        do {
            try await send(route)
            defaults.set(hour, forKey: Self.lastHourKey)
        } catch ClientCheckInError.hourlyRPCMissing where route != .legacy {
            usesLegacyRPC = true
            Logger.remoteConfig.notice("report_client_hour missing on the server; checking in with report_client")
            do {
                try await send(.legacy)
                defaults.set(hour, forKey: Self.lastHourKey)
            } catch {
                Logger.remoteConfig.notice("Check-in failed: \(error.localizedDescription, privacy: .public)")
            }
        } catch {
            Logger.remoteConfig.notice("Check-in failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
