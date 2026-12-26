import CoreLocation
import Observation

@Observable
@MainActor
final class LocationManager: NSObject {
    private(set) var authorizationStatus: CLAuthorizationStatus {
        didSet { if Self.endsAccess(from: oldValue, to: authorizationStatus) { NotificationCenter.default.post(name: Self.accessDidEnd, object: nil) } }
    }

    /// Location was switched off for the app: no fix will follow to take down what the last one put up.
    nonisolated static let accessDidEnd = Notification.Name("waypoint.locationAccessDidEnd")

    nonisolated static func endsAccess(from old: CLAuthorizationStatus, to new: CLAuthorizationStatus) -> Bool {
        old != new && (new == .denied || new == .restricted)
    }

    private(set) var currentLocation: CLLocation?

    /// Device heading fused from the magnetometer and gyroscope — far more responsive than
    /// GPS course, and (unlike GPS course) works while stationary or turning slowly. This is
    /// what drives the navigation camera's live rotation as the phone turns.
    ///
    /// Low-pass filtered (see `smoothedHeading`): the raw magnetometer wobbles several degrees
    /// at rest and a lot more on a moving train, and feeding that straight to the camera made
    /// the whole map twitch.
    private(set) var currentHeading: CLLocationDirection?

    /// Reported heading uncertainty in degrees; drives how wide the nav puck's cone renders.
    private(set) var currentHeadingAccuracy: CLLocationDirection?

    /// Radius in metres that the current fix is confident to. Drawn as the halo around the blue
    /// dot, the way iOS does — the honest way to show "we're not sure exactly where you are"
    /// in a subway station or an urban canyon, instead of a crisp dot in the wrong place.
    /// Negative means the fix is invalid; we never publish those.
    private(set) var horizontalAccuracy: CLLocationAccuracy = -1

    /// How the OS should be sourcing fixes.
    ///
    /// `.otherNavigation` is the vehicular-but-not-car profile — continuous, highest-accuracy
    /// fixes, no automotive road snapping — which is the right one for a rider on a train or
    /// walking a platform. A driving trip switches to `.automotiveNavigation`, where road
    /// snapping genuinely helps.
    ///
    /// This used to be left at `liveUpdates()`'s default, a low-power profile that coalesces
    /// updates and reports at a coarser accuracy. On a moving train that's what made the dot
    /// arrive in laggy jumps.
    ///
    /// It costs more battery than the default, and that's a deliberate trade rather than an
    /// oversight: `liveUpdates` only delivers while the app is in the foreground (or during a
    /// trip, which is the case that already opts into background updates), so the extra draw
    /// only happens while someone is actually looking at the map.
    enum Profile: Equatable {
        case navigating, driving

        var liveConfiguration: CLLocationUpdate.LiveConfiguration {
            switch self {
            case .navigating: .otherNavigation
            case .driving: .automotiveNavigation
            }
        }
    }

    private(set) var profile: Profile = .navigating

    private let manager = CLLocationManager()
    /// The in-flight `liveUpdates` iteration. Cancelled and re-created when `configuration`
    /// changes, since the configuration is fixed for the lifetime of a stream.
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var isRestartingForConfiguration = false
    /// Counts `startUpdating` calls (and `stop()`s). Only the newest call's loop may run or
    /// rebuild a stream: an older one exits instead of running beside it, and a cancelled
    /// caller only tears the stream down while it is still the newest.
    @ObservationIgnored private(set) var streamGeneration = 0
    /// Streams running right now. Never more than one; for tests.
    @ObservationIgnored private(set) var liveStreamCount = 0
    /// The profile of each stream started, in order (the last 16). For tests.
    @ObservationIgnored private(set) var startedProfiles: [Profile] = []
    private var smoothedHeading: CLLocationDirection?

    /// Runs one stream with the given profile until it ends or is cancelled, handing each
    /// update's location (nil when an update carries none) to the closure. CoreLocation's
    /// `liveUpdates` in the app; a scripted source in tests, where the simulator's stream
    /// can't be relied on to start or to stay running.
    typealias UpdateSource = @MainActor (Profile, @MainActor (CLLocation?) -> Void) async throws -> Void
    @ObservationIgnored private let updateSource: UpdateSource

    override convenience init() {
        self.init(updateSource: { profile, deliver in
            for try await update in CLLocationUpdate.liveUpdates(profile.liveConfiguration) { deliver(update.location) }
        })
    }

    init(updateSource: @escaping UpdateSource) {
        self.updateSource = updateSource
        authorizationStatus = manager.authorizationStatus
        super.init()
        manager.delegate = self
    }

    func requestPermission() {
        manager.requestWhenInUseAuthorization()
    }

    /// Apple rejects apps that ask for Always upfront, so this is only called once the driver
    /// actually starts turn-by-turn navigation — the moment background tracking becomes
    /// something they'd plausibly want, not on first launch. If they'd already said no to
    /// When In Use, iOS just re-shows the same When-In-Use-only state; it can't be upgraded
    /// silently.
    func requestAlwaysPermission() {
        manager.requestAlwaysAuthorization()
    }

    /// Lets location updates continue once the app is backgrounded — only meaningful with
    /// "Always" authorization; with just "When In Use", iOS pauses updates in the background
    /// regardless of this flag. Only turned on while a trip is actually active, and turned back
    /// off when it ends, so the app isn't tracking location in the background for no reason.
    func setBackgroundUpdatesEnabled(_ enabled: Bool) {
        // On a trip the trip screens jumps itself, against one history for the phone and the
        // car together; two filters with two histories disagreed about the same relocation.
        screensJumps = !enabled
        manager.allowsBackgroundLocationUpdates = enabled
        manager.pausesLocationUpdatesAutomatically = !enabled
    }

    /// Swaps the live-updates profile mid-session. The stream has to be torn down and rebuilt
    /// because `liveUpdates(_:)` bakes its configuration in at creation; `startUpdating`'s outer
    /// loop does the rebuilding so callers don't have to re-await anything.
    func setProfile(_ new: Profile) {
        guard new != profile else { return }
        profile = new
        isRestartingForConfiguration = true
        streamTask?.cancel()
    }

    /// Ends the stream `startUpdating` runs, so whoever started it can be let go. Without this
    /// the stream never ended, and held its owner for the life of the app.
    func stop() {
        // Final: a profile change queued before the stop can't bring the stream back.
        streamGeneration += 1
        isRestartingForConfiguration = false
        streamTask?.cancel()
        streamTask = nil
        endHeading()
    }

    /// Whether compass readings are wanted: from a stream starting until it ends for good.
    @ObservationIgnored private(set) var acceptsHeadings = false

    /// The compass off, and nothing kept of where it last pointed: the next stream would blend
    /// its first reading into a direction from before the gap.
    private func endHeading() {
        acceptsHeadings = false
        manager.stopUpdatingHeading()
        smoothedHeading = nil
        if currentHeading != nil { currentHeading = nil }
        if currentHeadingAccuracy != nil { currentHeadingAccuracy = nil }
    }

    /// Streams location updates until permission is revoked, `stop()` is called, a newer call
    /// replaces this one, or the calling task is cancelled.
    ///
    /// One stream at a time. The stream runs in an unstructured task (so `setProfile` can
    /// rebuild it), which a caller's cancellation never reached: the phone's map started a new
    /// stream every time the Explore tab came back, the old ones kept running beside it, and
    /// `setProfile(.driving)` only rebuilt the newest, so an `.otherNavigation` stream ran next
    /// to the `.automotiveNavigation` one for the rest of the drive. Now a call replaces the
    /// stream already running, and cancelling the caller ends its stream unless a later call has
    /// already replaced it.
    func startUpdating(onLocation: @escaping (CLLocation) -> Void) async {
        streamGeneration += 1
        let generation = streamGeneration
        // A stream still running from an earlier call is replaced, not run alongside.
        isRestartingForConfiguration = false
        streamTask?.cancel()
        streamTask = nil
        await withTaskCancellationHandler {
            await runUpdates(generation: generation, onLocation: onLocation)
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelUpdates(generation: generation) }
        }
    }

    /// A cancelled caller's teardown: only while its stream is still the newest. Internal for
    /// tests.
    func cancelUpdates(generation: Int) {
        guard generation == streamGeneration else { return }
        stop()
    }

    private func runUpdates(generation: Int, onLocation: @escaping (CLLocation) -> Void) async {
        acceptsHeadings = true
        if CLLocationManager.headingAvailable() {
            // Default is `kCLHeadingFilterNone`, i.e. every single magnetometer sample. That
            // fires tens of times a second and each one used to schedule a camera animation.
            manager.headingFilter = 2
            manager.startUpdatingHeading()
        }

        while !Task.isCancelled, generation == streamGeneration {
            let profile = profile
            startedProfiles.append(profile)
            if startedProfiles.count > 16 { startedProfiles.removeFirst() }
            let source = updateSource
            let task = Task { @MainActor in
                liveStreamCount += 1
                defer { liveStreamCount -= 1 }
                do {
                    try await source(profile) { [weak self] location in
                        guard let self else { return }
                        if authorizationStatus != manager.authorizationStatus { authorizationStatus = manager.authorizationStatus }
                        guard let location, accept(location) else { return }
                        currentLocation = location
                        if horizontalAccuracy != location.horizontalAccuracy { horizontalAccuracy = location.horizontalAccuracy }
                        onLocation(location)
                    }
                } catch {
                    authorizationStatus = manager.authorizationStatus
                }
            }
            streamTask = task
            await task.value
            // Replaced by a later call (or stopped): the successor owns `streamTask` now.
            guard generation == streamGeneration else { break }
            if streamTask == task { streamTask = nil }
            // The stream only ends on cancellation or on CoreLocation giving up. Restart it
            // only when we cancelled it ourselves to change profile — otherwise looping here
            // would spin hot against a permission denial.
            guard isRestartingForConfiguration, !Task.isCancelled else { break }
            isRestartingForConfiguration = false
        }
        // The stream ended by itself (permission taken away): `stop()` never runs then, and the
        // compass went on without it. A later call that replaced this one still wants it.
        if generation == streamGeneration { endHeading() }
    }

    /// Whether a `liveUpdates` stream is running. For tests.
    var isStreaming: Bool { streamTask != nil }

    /// Screens out fixes that can't be true. CoreLocation documents a negative
    /// `horizontalAccuracy` as "this fix is invalid", and a fix that implies the phone moved
    /// faster than any ground vehicle is a GPS glitch — the kind that throws the dot a block
    /// sideways coming out of a tunnel. Everything else is published as-is; a genuinely
    /// uncertain fix is shown as an uncertain fix (a wide halo), not hidden or smoothed into
    /// a position the phone never actually reported.
    private func accept(_ location: CLLocation) -> Bool {
        let verdict = Self.screen(location, previous: currentLocation, now: Date(), lastRejected: lastRejected, screensJumps: screensJumps)
        lastRejected = verdict == .jump ? location : nil
        return verdict == .accept
    }

    /// The last fix refused as a jump.
    private var lastRejected: CLLocation?
    private var screensJumps = true

    enum Verdict: Equatable { case accept, invalid, stale, outOfOrder, jump }

    /// Off a trip: an airliner's speed, so the dot follows a phone on a plane.
    nonisolated static let maximumScreenedSpeed: Double = 250

    /// The rules a fix has to pass. Stale: over ten seconds old (the cached fix iOS hands out
    /// first after a cold start is often minutes old and miles away, and must not be the first
    /// thing the map believes). Out of order: no newer than the last one taken. A jump: further
    /// than 250 m/s could have carried the phone (off a trip it may be on a plane; the trip
    /// screens its own fixes at a car's 70 m/s), plus both fixes' own doubt; believed anyway when
    /// it agrees with the fix refused just before it (two fixes saying the same thing are the
    /// real position) or after a ten-second outage, so one bad fix can never lock it out.
    nonisolated static func screen(_ location: CLLocation, previous: CLLocation?, now: Date, lastRejected: CLLocation?,
                                   screensJumps: Bool = true) -> Verdict {
        guard location.horizontalAccuracy >= 0 else { return .invalid }
        let age = now.timeIntervalSince(location.timestamp)
        guard age <= 10, age >= -5 else { return .stale }
        guard let previous else { return .accept }
        let elapsed = location.timestamp.timeIntervalSince(previous.timestamp)
        guard elapsed > 0 else { return .outOfOrder }
        func isJump(_ a: CLLocation, from b: CLLocation, seconds: TimeInterval) -> Bool {
            let doubt = max(a.horizontalAccuracy, 0) + max(b.horizontalAccuracy, 0) + 25
            return a.distance(from: b) > maximumScreenedSpeed * max(seconds, 0) + doubt
        }
        guard screensJumps, elapsed < 10, isJump(location, from: previous, seconds: elapsed) else { return .accept }
        // Agreeing means the same new place seen again, not one cached coordinate twice.
        if let lastRejected, !isJump(location, from: lastRejected, seconds: location.timestamp.timeIntervalSince(lastRejected.timestamp)),
           !(lastRejected.coordinate.latitude == location.coordinate.latitude && lastRejected.coordinate.longitude == location.coordinate.longitude) {
            return .accept
        }
        return .jump
    }
}

extension LocationManager: CLLocationManagerDelegate {
    /// Said even when the update stream just goes quiet.
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            if self.authorizationStatus != status { self.authorizationStatus = status }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard newHeading.headingAccuracy >= 0 else { return }
        let heading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        let accuracy = newHeading.headingAccuracy
        Task { @MainActor in self.receiveHeading(heading, accuracy: accuracy) }
    }

    /// One compass reading. One still on its way here when the stream ended is dropped.
    @MainActor
    func receiveHeading(_ heading: CLLocationDirection, accuracy: CLLocationDirection) {
        guard acceptsHeadings else { return }
        // Only real changes are written: an `@Observable` property notifies on every set,
        // equal or not, and the accuracy is the same reading sample after sample.
        let smoothed = smooth(heading)
        if currentHeading != smoothed { currentHeading = smoothed }
        if currentHeadingAccuracy != accuracy { currentHeadingAccuracy = accuracy }
    }

    /// Circular exponential moving average. Plain averaging breaks across the 359°/0° seam, so
    /// the step is taken on the shortest signed arc between old and new and then wrapped back
    /// into 0..<360.
    @MainActor
    private func smooth(_ heading: CLLocationDirection) -> CLLocationDirection {
        guard let previous = smoothedHeading else {
            smoothedHeading = heading
            return heading
        }
        var delta = heading - previous
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        var result = previous + delta * 0.25
        if result < 0 { result += 360 }
        if result >= 360 { result -= 360 }
        smoothedHeading = result
        return result
    }
}
