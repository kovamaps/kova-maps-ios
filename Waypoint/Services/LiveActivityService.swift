// ActivityKit's `Activity<Attributes>` isn't `Sendable` in this SDK yet, which trips Swift 6
// strict concurrency when handing it to `update`/`end` (both effectively run off the calling
// actor). `@preconcurrency` defers that specific check to a warning, matching how Apple's own
// system frameworks are treated until they're fully audited for Swift 6.
@preconcurrency import ActivityKit
import Foundation
import UserNotifications

/// Starts, updates, and ends the Lock Screen / Dynamic Island Live Activity for an active trip.
/// A no-op wherever Live Activities aren't supported or the user hasn't allowed them —
/// `ActivityAuthorizationInfo` reports that directly, so this never needs to prompt for
/// permission itself; there's simply no activity to show.
@MainActor
final class LiveActivityService {
    private var activity: Activity<NavigationActivityAttributes>?

    private var alerts = RideAlerts()
    private var pendingUpdate: Task<Void, Never>?

    private var scheduled: ExitSchedule?
    private static let reminderID = "navigation.scheduledExit"

    // Local notifications survive process suspension. Once due, reserve the leg
    // before processing any later GPS fix, even if iOS delayed delivery.
    func refreshReminder(_ plan: ExitSchedule?, fix: Date?) async {
        if scheduled != plan { schedule(nil, fix: fix) }
        guard let plan, scheduled == nil, plan.warning > Date(),
              Preferences.turnNotifications(), activity != nil,
              !alerts.contains(plan.estimate, index: plan.index) else {
            schedule(plan, fix: fix)
            return
        }
        let permission = await NavigationNotificationService.authorizationStatus()
        guard !Task.isCancelled else { return }
        switch permission {
        case .authorized, .provisional, .ephemeral: schedule(plan, fix: fix)
        default: break
        }
    }

    private func schedule(_ next: ExitSchedule?, fix: Date?, now: Date = Date()) {
        if let old = scheduled, old.warning <= now {
            _ = alerts.consume(old.estimate, index: old.index)
            scheduled = nil
        }
        var candidate: ExitSchedule?
        if let next, next.warning > now, next.isDue(at: next.warning, fix: fix),
           !alerts.contains(next.estimate, index: next.index),
           Preferences.turnNotifications(), activity != nil {
            candidate = next
        }
        guard candidate != scheduled else { return }
        cancelReminder()
        guard let candidate else { return }
        scheduled = candidate
        let content = UNMutableNotificationContent()
        content.title = "Scheduled exit soon"
        content.body = "Based on the timetable. Check your stop."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, candidate.warning.timeIntervalSince(now)), repeats: false)
        UNUserNotificationCenter.current().add(.init(identifier: Self.reminderID, content: content, trigger: trigger))
    }

    private func cancelReminder() {
        scheduled = nil
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.reminderID])
    }

    func start(
        destinationName: String,
        instruction: String,
        remainingMinutes: Int,
        remainingDistanceText: String,
        arrivalDate: Date,
        ride: TransitRideStatus? = nil, rideIndex: Int? = nil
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
                   ride: ride, rideIndex: rideIndex)
        }
    }

    /// Live Activity updates are rate-limited by the system, so the caller throttles how often
    /// this is invoked (e.g. per maneuver step, not per GPS fix) rather than this doing it.
    func update(instruction: String, remainingMinutes: Int, remainingDistanceText: String, arrivalDate: Date,
                ride: TransitRideStatus? = nil, rideIndex: Int? = nil) {
        guard let activity else { return }
        let state = NavigationActivityAttributes.ContentState(
            currentInstruction: instruction,
            remainingMinutes: remainingMinutes,
            remainingDistanceText: remainingDistanceText,
            arrivalDate: arrivalDate, ride: ride
        )
        if let plan = scheduled {
            if plan.warning <= Date() { _ = alerts.consume(plan.estimate, index: plan.index) }
            if plan.index != rideIndex || plan.line != ride?.line || plan.exit != ride?.exit || ride?.getOffNext == true {
                cancelReminder()
            }
        }
        let alert = alerts.consume(ride, index: rideIndex)
        let estimated = ride?.estimatedExit != nil
        let previous = pendingUpdate
        pendingUpdate = Task {
            await previous?.value
            guard self.activity?.id == activity.id else { return }
            // Keep station names out of notifications mirrored to a paired watch.
            var configuration: AlertConfiguration?
            if alert {
                if estimated {
                    configuration = AlertConfiguration(title: "Scheduled exit soon",
                        body: "Based on the timetable. Check your stop.", sound: .default)
                } else {
                    configuration = AlertConfiguration(title: "Get off next", body: "Your stop is next.", sound: .default)
                }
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
        alerts = RideAlerts()
        pendingUpdate = nil
        guard let activity else { return }
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
        self.activity = nil
    }
}

/// Rebuilt routes can give the same ride a fresh UUID. Deduplicate by itinerary
/// position and service instead, including across brief GPS regressions.
struct RideAlerts {
    private struct Leg: Hashable {
        let index: Int
        let line: String
        let exit: String
    }
    private var alerted: Set<Leg> = []

    func contains(_ ride: TransitRideStatus, index: Int) -> Bool {
        alerted.contains(Leg(index: index, line: ride.line, exit: ride.exit))
    }

    mutating func consume(_ ride: TransitRideStatus?, index: Int?) -> Bool {
        guard let ride, ride.getOffNext || ride.estimatedExit != nil, let index else { return false }
        return alerted.insert(Leg(index: index, line: ride.line, exit: ride.exit)).inserted
    }
}

struct ExitSchedule: Equatable {
    let index: Int
    let line: String
    let exit: String
    let departure: Date
    let arrival: Date

    var warning: Date { max(departure, arrival.addingTimeInterval(-90)) }
    var estimate: TransitRideStatus {
        .init(line: line, exit: exit, stops: nil, estimatedExit: arrival)
    }

    func isDue(at now: Date, fix: Date?) -> Bool {
        warning <= now && now < arrival && (fix.map { now.timeIntervalSince($0) >= 45 } ?? true)
    }
}
