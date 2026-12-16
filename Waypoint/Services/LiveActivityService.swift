// ActivityKit's `Activity<Attributes>` isn't `Sendable` in this SDK yet, which trips Swift 6
// strict concurrency when handing it to `update`/`end` (both effectively run off the calling
// actor). `@preconcurrency` defers that specific check to a warning, matching how Apple's own
// system frameworks are treated until they're fully audited for Swift 6.
@preconcurrency import ActivityKit
import Foundation
import UserNotifications

/// Where the scheduled-exit reminder is posted. The system's notification center in the app;
/// a recording stand-in in tests.
@MainActor
protocol ExitReminderCenter {
    /// The notification permission, or nil when iOS didn't answer in time.
    func authorizationStatus() async -> UNAuthorizationStatus?
    func add(_ request: UNNotificationRequest)
    func removePending(_ identifier: String)
    func removeDelivered(_ identifier: String)
}

@MainActor
struct SystemExitReminderCenter: ExitReminderCenter {
    func authorizationStatus() async -> UNAuthorizationStatus? {
        await NavigationNotificationService.authorizationStatus()
    }
    func add(_ request: UNNotificationRequest) { UNUserNotificationCenter.current().add(request) }
    func removePending(_ identifier: String) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
    }
    func removeDelivered(_ identifier: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}

/// Starts, updates, and ends the Lock Screen / Dynamic Island Live Activity for an active trip.
/// A no-op wherever Live Activities aren't supported or the user hasn't allowed them —
/// `ActivityAuthorizationInfo` reports that directly, so this never needs to prompt for
/// permission itself; there's simply no activity to show.
///
/// It also owns the scheduled-exit reminder for subway rides: a local notification set for the
/// timetable's warning time, which fires even with the app suspended underground. The reminder
/// does not need the Live Activity; it needs only notifications allowed and Settings → Turn
/// Notifications on, which also gates the Live Activity's own alerts.
@MainActor
final class LiveActivityService {
    private var activity: Activity<NavigationActivityAttributes>?

    private var alerts = RideAlerts()
    private var pendingUpdate: Task<Void, Never>?

    private let center: any ExitReminderCenter
    private let notificationsEnabled: () -> Bool
    /// The reminder pending with the system, if any.
    private(set) var scheduled: ExitSchedule?
    /// Bumped by every cancel, so a permission answer that comes back after one never schedules.
    private var reminderGeneration = 0
    /// The plan iOS last refused (notifications off or not yet asked), so the 5 s refresh doesn't
    /// ask again for the same ride; a new plan asks once more.
    private var refusedPlan: ExitSchedule?

    init(center: any ExitReminderCenter = SystemExitReminderCenter(),
         notificationsEnabled: @escaping () -> Bool = { Preferences.turnNotifications() }) {
        self.center = center
        self.notificationsEnabled = notificationsEnabled
    }

    /// Keeps the reminder in step with the ride the rider is on. Called every few seconds while a
    /// transit trip runs. The permission is looked up only when a new reminder is about to be
    /// set, not on every call; no answer in time sets it anyway (iOS drops it if not allowed).
    func refreshReminder(_ plan: ExitSchedule?, lastFix: Date?, now: Date = Date()) async {
        settleFiredReminder(now: now)
        let candidate = eligible(plan, lastFix: lastFix, now: now)
        guard candidate != scheduled else { return }
        if candidate != nil, candidate == refusedPlan { return }
        cancelReminder()
        guard let candidate else { return }
        let generation = reminderGeneration
        let permission = await center.authorizationStatus()
        switch permission {
        case .denied, .notDetermined:
            if generation == reminderGeneration { refusedPlan = candidate }
            return
        default: break
        }
        // Nothing cancelled or set meanwhile, and still worth setting by the time iOS answered.
        guard generation == reminderGeneration, scheduled == nil,
              eligible(candidate, lastFix: lastFix, now: Date()) == candidate else { return }
        scheduled = candidate
        let content = UNMutableNotificationContent()
        content.title = "Scheduled exit soon"
        content.body = "Based on the timetable. Check your stop."
        content.sound = .default
        // Breaks through a Focus only with the Time Sensitive entitlement; without it iOS treats
        // this as an ordinary (active) notification.
        content.interruptionLevel = .timeSensitive
        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: max(1, candidate.warning.timeIntervalSince(Date())), repeats: false)
        center.add(.init(identifier: NavigationNotificationService.scheduledExitIdentifier,
                         content: content, trigger: trigger))
    }

    /// Worth a reminder: the warning is still ahead, by then usable fixes will have stopped for
    /// long enough that the timetable is all there is, and no alert has covered this ride yet.
    private func eligible(_ plan: ExitSchedule?, lastFix: Date?, now: Date) -> ExitSchedule? {
        guard let plan, plan.warning > now, plan.isDue(at: plan.warning, fix: lastFix),
              notificationsEnabled(), !alerts.hasAlerted(plan.key) else { return nil }
        return plan
    }

    /// A reminder whose time has come has been delivered (or will be, if iOS is late): its ride
    /// counts as alerted for the estimate, so the Live Activity doesn't repeat it.
    private func settleFiredReminder(now: Date) {
        guard let plan = scheduled, plan.warning <= now else { return }
        alerts.record(plan.key, kind: .estimated)
        scheduled = nil
    }

    private func cancelReminder() {
        reminderGeneration += 1
        scheduled = nil
        center.removePending(NavigationNotificationService.scheduledExitIdentifier)
    }

    func start(
        destinationName: String,
        instruction: String,
        remainingMinutes: Int,
        remainingDistanceText: String,
        arrivalDate: Date,
        ride: TransitRideStatus? = nil, rideKey: RideKey? = nil
    ) {
        end()
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        // Activities from a run that was killed or crashed outlive the process; this service's
        // `activity` doesn't know them, so without this a second trip banner stacks on the old one.
        for orphan in Activity<NavigationActivityAttributes>.activities {
            Task { await orphan.end(nil, dismissalPolicy: .immediate) }
        }
        let attributes = NavigationActivityAttributes(destinationName: destinationName)
        // Activity.request cannot carry an alert. Publish the first warning
        // once, in the alert-bearing update, instead of sending it twice.
        let warnsImmediately = ride?.getOffNext == true || ride?.estimatedExit != nil
        let state = NavigationActivityAttributes.ContentState(
            currentInstruction: instruction,
            remainingMinutes: remainingMinutes,
            remainingDistanceText: remainingDistanceText,
            arrivalDate: arrivalDate, ride: warnsImmediately ? nil : ride
        )
        activity = try? Activity.request(attributes: attributes, content: .init(state: state, staleDate: Self.staleDate(arrival: arrivalDate)))
        if warnsImmediately {
            update(instruction: instruction, remainingMinutes: remainingMinutes,
                   remainingDistanceText: remainingDistanceText, arrivalDate: arrivalDate,
                   ride: ride, rideKey: rideKey)
        }
    }

    /// Whether this update of the ride should carry an alert, and which. Consumes it: each ride
    /// gets at most one estimated and one observed alert. The estimated one never silences a
    /// later observed "Get off next". A reminder that has fired counts as the estimated alert;
    /// a pending one for another ride, or one overtaken by "Get off next", is cancelled.
    func alert(for ride: TransitRideStatus?, key: RideKey?, now: Date = Date()) -> RideAlerts.Kind? {
        settleFiredReminder(now: now)
        if let plan = scheduled, plan.key != key || ride?.getOffNext == true { cancelReminder() }
        guard notificationsEnabled() else { return nil }
        return alerts.consume(ride, key: key)
    }

    /// Live Activity updates are rate-limited by the system, so the caller throttles how often
    /// this is invoked (e.g. per maneuver step, not per GPS fix) rather than this doing it.
    func update(instruction: String, remainingMinutes: Int, remainingDistanceText: String, arrivalDate: Date,
                ride: TransitRideStatus? = nil, rideKey: RideKey? = nil) {
        guard let activity else {
            // No banner to alert on, but a ride ending still cancels its pending reminder.
            if let plan = scheduled, plan.key != rideKey { cancelReminder() }
            return
        }
        let state = NavigationActivityAttributes.ContentState(
            currentInstruction: instruction,
            remainingMinutes: remainingMinutes,
            remainingDistanceText: remainingDistanceText,
            arrivalDate: arrivalDate, ride: ride
        )
        let alert = alert(for: ride, key: rideKey)
        let previous = pendingUpdate
        pendingUpdate = Task {
            await previous?.value
            guard self.activity?.id == activity.id else { return }
            // Keep station names out of notifications mirrored to a paired watch.
            let configuration: AlertConfiguration? = switch alert {
            case .estimated:
                AlertConfiguration(title: "Scheduled exit soon",
                                   body: "Based on the timetable. Check your stop.", sound: .default)
            case .observed:
                AlertConfiguration(title: "Get off next", body: "Your stop is next.", sound: .default)
            case nil: nil
            }
            await activity.update(.init(state: state, staleDate: Self.staleDate(arrival: arrivalDate)),
                                  alertConfiguration: configuration)
        }
    }

    /// If updates stop (app killed mid-trip), the system greys the banner out past arrival
    /// instead of showing a frozen ETA as if it were live.
    private static func staleDate(arrival: Date) -> Date { arrival.addingTimeInterval(30 * 60) }

    func end() {
        cancelReminder()
        center.removeDelivered(NavigationNotificationService.scheduledExitIdentifier)
        refusedPlan = nil
        alerts = RideAlerts()
        pendingUpdate = nil
        guard let activity else { return }
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
        self.activity = nil
    }
}

/// A ride by service rather than by its place in the itinerary: a reroute renumbers the legs
/// (and may give the ride a fresh UUID), but the same train keeps its line, exit station and,
/// within `RideAlerts.sameRideWindow`, its scheduled arrival.
struct RideKey: Hashable, Sendable {
    let line: String
    let exit: String
    let arrival: Date?

    /// Same line to the same exit, arriving within the window (a reroute's fresh timetable moves
    /// it a little). A missing time matches any: the provider doesn't always send one.
    func isSameRide(as other: RideKey) -> Bool {
        guard line == other.line, exit == other.exit else { return false }
        guard let arrival, let otherArrival = other.arrival else { return true }
        return abs(arrival.timeIntervalSince(otherArrival)) < RideAlerts.sameRideWindow
    }
}

/// Which rides have had which exit alert this trip. Kept for the whole trip, across reroutes
/// and brief GPS regressions, and keyed by `RideKey`, so neither repeats an alert.
struct RideAlerts {
    enum Kind: Hashable, Sendable {
        /// "Scheduled exit soon", from the timetable without fixes (Live Activity or reminder).
        case estimated
        /// "Get off next", from measured progress.
        case observed
    }

    static let sameRideWindow: TimeInterval = 15 * 60

    private var alerted: [Kind: [RideKey]] = [:]

    func contains(_ key: RideKey, kind: Kind) -> Bool {
        alerted[kind, default: []].contains { $0.isSameRide(as: key) }
    }

    /// Any exit alert for this ride already: no estimated one is worth adding after it.
    func hasAlerted(_ key: RideKey) -> Bool {
        contains(key, kind: .estimated) || contains(key, kind: .observed)
    }

    mutating func record(_ key: RideKey, kind: Kind) {
        guard !contains(key, kind: kind) else { return }
        alerted[kind, default: []].append(key)
    }

    /// The alert this ride status calls for, once per ride and kind. An estimate after any alert
    /// for the ride is quiet; an observed "Get off next" after an estimate still alerts.
    mutating func consume(_ ride: TransitRideStatus?, key: RideKey?) -> Kind? {
        guard let ride, let key else { return nil }
        let kind: Kind
        if ride.estimatedExit != nil {
            guard !hasAlerted(key) else { return nil }
            kind = .estimated
        } else if ride.getOffNext {
            guard !contains(key, kind: .observed) else { return nil }
            kind = .observed
        } else {
            return nil
        }
        alerted[kind, default: []].append(key)
        return kind
    }
}

struct ExitSchedule: Equatable, Hashable, Sendable {
    let line: String
    let exit: String
    let departure: Date
    let arrival: Date

    var key: RideKey { RideKey(line: line, exit: exit, arrival: arrival) }
    var warning: Date { max(departure, arrival.addingTimeInterval(-90)) }
    var estimate: TransitRideStatus {
        .init(line: line, exit: exit, stops: nil, estimatedExit: arrival)
    }

    /// The estimated warning applies at `now` only once usable fixes have stopped for
    /// `NavigationViewModel.freshFixSeconds`; while they come, measured progress decides.
    func isDue(at now: Date, fix: Date?) -> Bool {
        warning <= now && now < arrival
            && (fix.map { now.timeIntervalSince($0) >= NavigationViewModel.freshFixSeconds } ?? true)
    }
}
