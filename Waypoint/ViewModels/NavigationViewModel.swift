import CoreLocation
import MapKit
import Observation
import SwiftUI

/// Keep the source alongside the spoken text so both screens can withdraw just the
/// enforcement warnings if the country changes.
enum NavigationAlert: Equatable {
    case road
    case speedTrapReport
    case camera(SpeedCamera.CameraType)

    var isEnforcement: Bool {
        switch self {
        case .road: false
        case .speedTrapReport: true
        case .camera(let type): CameraAlertGroup(type) == .enforcement
        }
    }

    var isAllowed: Bool {
        switch self {
        case .road: true
        case .speedTrapReport: Preferences.showsSpeedTraps()
        case .camera(let type): Preferences.alerts(for: type) && (!type.isToll || RemoteFlags.allows(.tollTrafficCameras))
        }
    }
}

/// Drives in-app turn-by-turn navigation: follow-camera, live ETA countdown,
/// current maneuver banner, step advancement, spoken announcements, and automatic
/// rerouting when the driver drifts off the calculated path.
@Observable
@MainActor
final class NavigationViewModel {
    /// The one trip in progress, shared by the phone screen and the car screen. Each used to
    /// make its own, so a trip started on one was invisible to the other and ending it on one
    /// left the other still guiding. Tests make their own instances.
    static let shared = NavigationViewModel(history: .shared)

    /// Where arrivals are remembered (Settings > Privacy & Data), if anywhere. Tests pass their
    /// own or none.
    private let history: TripHistory?

    /// Which screen started the trip, so the other one knows to set itself up for it.
    enum Origin: Equatable { case phone, carPlay }
    private(set) var origin: Origin = .phone

    /// True for a trip the car screen can show: driving, not walking or transit.
    var isDrivingTrip: Bool { (route.map { $0.transitSteps.isEmpty } ?? false) && !isWalking && travelMode == .automobile }

    /// How this trip is being made, fixed when it starts. Reroutes use it; the mode picker can
    /// be changed mid-trip without changing the trip.
    private(set) var travelMode: DirectionsViewModel.Mode = .automobile

    /// Gets the trip a new route when it leaves its own or a stop is added.
    @ObservationIgnored private(set) lazy var rerouter = TripRerouter(navigation: self)

    /// The clock fixes are judged against. Replaced in tests, so a recorded drive can be replayed
    /// at its own pace.
    @ObservationIgnored var clock: () -> Date = Date.init
    /// Off in tests that step time themselves with `coast(at:)`.
    @ObservationIgnored var coastsAutomatically = true

    // MARK: Matching state
    //
    // The phone and the car each listen to location and both feed this one trip, so fixes are
    // taken as one chronological stream: a fix no newer than the last one taken is the same fix
    // arriving twice, or an old one arriving late, and is dropped.

    /// Timestamp of the last fix taken, good or poor.
    @ObservationIgnored private var lastFixAt: Date?
    /// Timestamp of the last fix good enough to match (accuracy within `poorAccuracy`).
    @ObservationIgnored private var lastUsableFixAt: Date?
    /// Timestamp of the last fix that placed the car on the route.
    @ObservationIgnored private var lastTrustedFixAt: Date?
    /// Fixes refused in a row as jumps; the next one after enough of them is believed.
    @ObservationIgnored private var rejectedJumps = 0
    /// Metres along the route of the last trusted position (a matched fix, or dead reckoning).
    @ObservationIgnored private var trustedAlong: Double = 0
    /// Metres along of the point drawn: the trusted position, or a little ahead of it while a
    /// fix that does not yet count is still within the snap margin.
    @ObservationIgnored private var displayAlong: Double = 0
    /// When that position was true.
    @ObservationIgnored private var trustedAt: Date?
    /// The last position came from dead reckoning or a whole-route search, so the next fix may
    /// pull it back.
    @ObservationIgnored private var progressIsProvisional = false
    /// Metres dead reckoned since the last trusted fix: how far back the next fix may land.
    @ObservationIgnored private var coastedSinceFix: Double = 0
    @ObservationIgnored private var hasTrustedFix = false
    /// Fixes in a row that did not match (any reason: too far, facing another way). Two or
    /// more and route-tied guidance (lanes, the table's speed limit) stops, even while the puck
    /// is still held on the line by the snap margin.
    private(set) var untrustedStreak = 0
    /// The streak before the fix in hand was counted: a re-match of that fix (new geometry)
    /// counts it from here again, not on top of its first count.
    @ObservationIgnored private var untrustedStreakBeforeFix = 0
    /// The last fix good enough to route from, on the route or off it.
    @ObservationIgnored private var lastReliableFix: CLLocation?
    /// Metres along of the last position measured by a fix (not dead reckoned).
    @ObservationIgnored private var measuredAlong: Double = 0
    /// When the last usable fix was received (by this clock, not its own timestamp, which runs
    /// behind by however late fixes are delivered), and the usual gap between fixes.
    @ObservationIgnored private var lastUsableFixReceivedAt: Date?
    @ObservationIgnored private var fixInterval: TimeInterval = 1
    /// The fix interval before the latest update: a gap is judged against the cadence from
    /// before it, not one the gap itself has just raised.
    @ObservationIgnored private var priorFixInterval: TimeInterval = 1
    /// The last fix refused as a jump: a second fix that agrees with it is the real position.
    @ObservationIgnored private var lastRejectedFix: CLLocation?
    /// When fixes came back after an outage (a gap, or a run of vague fixes), and whether the
    /// car was on the route going into it: a parallel offset that appears suddenly then is GPS
    /// bias, one that builds up from a good snap is a road beside the route.
    @ObservationIgnored private var reacquiredAt: Date?
    @ObservationIgnored private var snappedAtReacquire = false
    @ObservationIgnored private var poorFixesSince: Date?
    @ObservationIgnored private var parallelSince: Date?
    /// The parallel offset was taken up as a sudden step just after an outage (GPS bias), not
    /// from a snapped car (which may only ever stay within what accuracy explains).
    @ObservationIgnored private var parallelFromReacquire = false
    /// How far beyond its own doubt each recent fix sat from the route, newest last.
    @ObservationIgnored private var recentExcess: [(time: Date, excess: Double)] = []
    @ObservationIgnored private var recentOffsets: [(time: Date, offset: Double, accuracy: Double)] = []
    /// Since when fixes have sat outside the entry radius (held only by hysteresis).
    @ObservationIgnored private var beyondEntrySince: Date?
    @ObservationIgnored private var beyondEntryAlong: Double = 0
    @ObservationIgnored private var beyondEntryOffset: Double = 0
    @ObservationIgnored private var divergedSinceEntry = false
    /// Vague fixes in a row that sat well behind the dead-reckoned position.
    @ObservationIgnored private var vagueBehind = 0
    /// Vague fixes in a row that read their own movement (≥ 1 m/s).
    @ObservationIgnored private var vagueMoving = 0
    /// Usable fixes of the last six seconds, for a speed over several of them.
    @ObservationIgnored private var speedWindow: [CLLocation] = []
    /// When a fix last measured the speed (its own reading, or movement), as opposed to the
    /// last speed fading or standing through a tunnel's speedless vague fixes.
    @ObservationIgnored private var lastSpeedMeasuredAt: Date?
    /// The last interval between usable fixes was left out of the cadence as a gap; a second
    /// long one in a row is the stream slowing down, and counts.
    @ObservationIgnored private var lastIntervalWasGap = false
    /// Dead reckoning paused by the jam brake: it runs on again only on a fix with its own
    /// reading of movement, not at the speed the car had going in. Entering it drops the speed
    /// (nil): both screens show none, neither the entry speed nor 0, until one is measured.
    @ObservationIgnored private var coastPausedForJam = false
    @ObservationIgnored private var previousVague: CLLocation?
    @ObservationIgnored private var lastFixWasUsable = false
    /// The last credible course, and how much it changed from the one before (a ramp curving).
    @ObservationIgnored private var previousFixCourse: CLLocationDirection?
    @ObservationIgnored private var courseChange: Double = 0
    /// Stale reroute answers in a row; the second waits instead of asking at once.
    @ObservationIgnored private(set) var staleAnswers = 0
    /// Held on the route after a same-route answer: since when, and the gap then.
    @ObservationIgnored private var heldOnRouteSince: Date?
    @ObservationIgnored private var heldBaseline: Double = 0
    @ObservationIgnored private var heldStartAlong: Double = 0
    @ObservationIgnored private var heldAlong: Double = 0
    @ObservationIgnored private var heldAt: Date?
    /// The step whose "In 150 m, ..." the hold said, so a hold that proves wrong can say it again.
    @ObservationIgnored private var heldAnnouncedStep: Int?
    /// A hold that ended at the maneuver, keeping the banner there until a fix matches or this
    /// is a minute old.
    @ObservationIgnored private var heldEndedAtManeuverAt: Date?

    /// A hold that ends without a fix matching: the puck comes off the line, so nothing (dead
    /// reckoning included) carries the trip on past the maneuver it stopped short of.
    private func endHold(atManeuver: Bool = false, at time: Date? = nil) {
        heldOnRouteSince = nil
        isSnapped = false
        matchedCoordinate = nil
        matchedCourse = nil
        // Ended at the maneuver: the banner keeps the held distance (the car is there, not back
        // where trust was frozen). Ended any other way: back to the trip's own position, and a
        // warning the hold gave (perhaps for a road the car is not on) may be given again.
        if atManeuver {
            heldEndedAtManeuverAt = time ?? clock()
        } else {
            distanceToNextManeuver = distanceAlongRoute(from: geometry.total - trustedAlong, toStepAt: currentStepIndex + 1)
            if let step = heldAnnouncedStep, announcedUpcomingForStep == step { announcedUpcomingForStep = nil }
        }
        heldAnnouncedStep = nil
    }

    /// The banner a maneuver-end hold left at the turn, back to the trip's own position once a
    /// minute has passed with no fix matching.
    private func releaseHeldBanner(at now: Date) {
        guard let ended = heldEndedAtManeuverAt, now.timeIntervalSince(ended) > Self.maximumCoastSeconds else { return }
        heldEndedAtManeuverAt = nil
        distanceToNextManeuver = distanceAlongRoute(from: geometry.total - trustedAlong, toStepAt: currentStepIndex + 1)
    }

    /// Draws the held car on the route at its speed since the hold began. False (and the hold
    /// ends) once that would reach the next maneuver.
    @discardableResult
    private func showHeld(at time: Date) -> Bool {
        guard heldOnRouteSince != nil, let route else { return false }
        // Moved on by the speed of each moment since the last update, never back: braking to a
        // stop holds the puck where it is rather than pulling it back.
        let dt = max(0, time.timeIntervalSince(heldAt ?? time))
        heldAlong = min(heldAlong + max(currentSpeed ?? 0, 0) * dt, geometry.total)
        heldAt = max(heldAt ?? time, time)
        let along = heldAlong
        if let next = alongOfStep(currentStepIndex + 1), along >= next - 30 {
            distanceToNextManeuver = max(0, next - along)
            endHold(atManeuver: true, at: time)
            return false
        }
        // The banner keeps counting down to the turn and the warning before it is said, from
        // the held position; the turn itself, the step, stops and lanes wait for a matching fix.
        if let toNext = alongOfStep(currentStepIndex + 1).map({ $0 - along }), route.steps.indices.contains(currentStepIndex + 1) {
            distanceToNextManeuver = max(0, toNext)
            let announcementDistance = isWalking ? 40.0 : max(150, min(800, (currentSpeed ?? 0) * 20))
            if toNext < announcementDistance, announcedUpcomingForStep != currentStepIndex {
                announcedUpcomingForStep = currentStepIndex
                heldAnnouncedStep = currentStepIndex
                onAnnouncement?("In \(Units.spokenDistance(meters: toNext)), \(route.steps[currentStepIndex].instruction)")
            }
        }
        guard let position = geometry.position(atAlong: along) else { return false }
        isSnapped = true
        displayAlong = along
        matchedCoordinate = position.point.coordinate
        matchedCourse = position.course
        estimateTimestamp = time
        redrawIfMoved(to: position.point, newPoint: false)
        return true
    }
    @ObservationIgnored private var lastRerouteFailureSaid = Date.distantPast
    @ObservationIgnored private var muteStepSpeech = false
    /// Same-route answers in a row; each waits longer before the trip asks again.
    @ObservationIgnored private var sameAnswers = 0
    /// Counts geometry swaps, so a cache keyed on the line can be keyed cheaply.
    private(set) var geometryRevision = 0
    /// Search the whole route on the next fix: a new trip, a new route, new geometry.
    @ObservationIgnored private var needsGlobalScan = true
    /// Since when no fix has matched; past five seconds the next fix searches the whole route.
    @ObservationIgnored private var unmatchedSince: Date?
    /// Recent fixes that did not match, for judging a parallel offset or leaving the route.
    @ObservationIgnored private var evidence: [Evidence] = []
    @ObservationIgnored private var parallelBaseline: Double = 0
    @ObservationIgnored private var slowNearEndSince: Date?
    @ObservationIgnored private var slowNearEndLast: Date?
    /// The last time a fix showed the car moving (its own credible speed of 1 m/s or more).
    @ObservationIgnored private var lastMovementAt: Date?
    /// Vague, speedless fixes near the end, for the garage dwell.
    @ObservationIgnored private var garageSamples: [CLLocation] = []
    @ObservationIgnored private var coastTask: Task<Void, Never>?
    /// Called when dead reckoning moves the car between fixes, so the screens can move their
    /// cameras without waiting for a fix that is not coming (a tunnel).
    @ObservationIgnored var estimateHandlers: [UUID: () -> Void] = [:]

    /// The puck is drawn on the route. Entered when a fix lands within `snapRadius`, left only
    /// when fixes sit beyond one and a half times it for two fixes and three seconds, so it does
    /// not hop on and off the line with every wobble.
    private(set) var isSnapped = false
    /// Fixes are a steady distance to the side of the route but keep pace with it (a bridge's
    /// other deck, GPS bias along a river): the car is on the route.
    private(set) var isParallelOffset = false
    /// Consecutive fixes well clear of the route. Above zero, a turn may have been missed.
    private(set) var offRouteStreak = 0
    /// Off-route reroutes asked for this trip.
    private(set) var offRouteRerouteCount = 0
    /// The time the drawn position describes: the fix's own, or now while dead reckoning.
    private(set) var estimateTimestamp: Date?

    private struct Evidence {
        let time: Date
        let offset: Double
        let accuracy: Double
        let radius: Double
        let along: Double
        let angle: Double?
        let speed: Double
        /// Clear of the route by more than doubt plus margin: this fix, or the last few on average.
        var clear = false
        /// The usual gap between fixes when this one arrived (from before any gap it ends).
        var cadence: Double = 1
    }

    /// Fixes older than this describe where the car was, not where it is.
    nonisolated static let maximumFixAge: TimeInterval = 10
    /// Fixes vaguer than this neither move the car along the route nor take it off.
    nonisolated static let poorAccuracy: CLLocationAccuracy = 65
    /// Faster than any car: movement beyond this, plus both fixes' doubt, is a GPS jump.
    nonisolated static let maximumPlausibleSpeed: Double = 70
    /// A gap this long is an outage; the first fix after it is believed wherever it is.
    nonisolated static let outageSeconds: TimeInterval = 10
    /// No fix for this long, dead reckoning carries the car along the route.
    nonisolated static let coastAfterSeconds: TimeInterval = 1.5
    nonisolated static let maximumCoastSeconds: TimeInterval = 60

    /// Three fixes' worth of time at a cadence, three seconds at least, with a tenth to spare
    /// for timestamps a little irregular (0.98 s, 1.02 s): the span a "last three seconds"
    /// window covers, and the gap past which fixes stopped coming.
    nonisolated static func threeFixes(cadence: TimeInterval) -> TimeInterval { max(3, 3 * cadence) * 1.1 }

    /// The usual gap between usable fixes, from before any gap the latest one ended.
    private var cadence: TimeInterval { min(fixInterval, priorFixInterval) }
    /// Metres beyond a fix's own doubt before it counts as clear of the route.
    nonisolated static let offRouteMargin: Double = 40

    /// How far from the route a fix may be and still be drawn on it: twice its stated accuracy,
    /// at least a wide road's width, at most a city block.
    nonisolated static func snapRadius(accuracy: CLLocationAccuracy) -> Double {
        min(max(2 * max(accuracy, 0), 25), 80)
    }

    private(set) var route: RouteOption?
    private(set) var destinationName: String = ""
    private(set) var destinationCoordinate: CLLocationCoordinate2D = CLLocationCoordinate2D()
    /// The stops this trip was started with, in trip order.
    private(set) var intermediateStops: [CLLocationCoordinate2D] = [] { didSet { itineraryRevision += 1 } }
    /// One identity per entry of `intermediateStops`, in the same order, so a stop that has to
    /// come off again is that stop and not another at the same place.
    @ObservationIgnored private var stopIDs: [UUID] = []
    /// Stops already behind the car when a reroute dropped them from `intermediateStops`, in
    /// trip order. Trip history saves these with the rest, so a repeated trip keeps every stop.
    @ObservationIgnored private var passedStops: [CLLocationCoordinate2D] = []
    /// Counts changes to the stops. A route worked out for one set of stops is good only while
    /// this has not moved.
    private(set) var itineraryRevision = 0
    /// How many of those are already behind you. Without this, drifting off course after the
    /// second stop recalculated a route back through the first one — sending you to the pharmacy
    /// you'd just walked out of.
    private var completedStopCount = 0 {
        // Passing a stop changes what is left of the trip as much as adding one does: a route
        // worked out before it still goes through the stop just passed.
        didSet { if completedStopCount != oldValue { itineraryRevision += 1 } }
    }

    /// The stops still ahead, which is what a reroute should actually be routed through.
    var remainingStops: [CLLocationCoordinate2D] {
        Array(intermediateStops.dropFirst(completedStopCount))
    }
    private(set) var currentStepIndex: Int = 0
    private(set) var remainingTime: TimeInterval = 0
    private(set) var remainingDistance: Double = 0
    private(set) var progressIndex: Int = 0

    /// Fired with the exact phrase to speak. Formatting (distance, wording) lives here so the
    /// speech service stays a dumb "speak this string" wrapper.
    var onAnnouncement: ((String) -> Void)?
    var onAlert: ((String, NavigationAlert) -> Void)?
    var isWalking = false {
        // Who draws the line can change with it (`drawsLiveRouteLine`).
        didSet { if isWalking != oldValue { rebuildDrawableSegments() } }
    }
    /// Fired when the driver has drifted far enough from the route that it should be
    /// recalculated, or a stop was added mid-trip via search-along-route. Either way this view
    /// model doesn't know how to compute a new route itself — that's the routing service's job —
    /// so it just signals the need; the caller supplies the new route via `reroute(to:)`.
    /// Which installation the voice callbacks and the reroute callback belong to, one token
    /// each. Whoever installs sets a new token; whoever leaves clears a callback only if the
    /// token is still its own, so nobody clears a replacement.
    /// Counts trips. A route asked for under one trip is only applied while this is unchanged,
    /// so an answer that arrives late cannot land on the trip that replaced it, even one to
    /// the same place.
    private(set) var tripGeneration = 0
    /// `AccountSession.generation` when this trip started: a trip ended after the account
    /// changed leaves no parked car (`ParkedCarStore.tripEnded`).
    private(set) var accountSession = AccountSession.generation
    /// Stops added and not yet routed through. Each comes off again if the request that
    /// carried it finds no route.
    private(set) var pendingStops: [PendingStop] = []

    /// One added stop awaiting a route. The identity is its own: the same place added twice
    /// is two of these, and each is confirmed or taken back on its own.
    struct PendingStop: Identifiable, Sendable {
        var id = UUID()
        let coordinate: CLLocationCoordinate2D
    }
    var voiceOwner: UUID?

    /// Projected copy of `route.coordinates`, built once when a route is set.
    ///
    /// Progress used to be measured by building two `CLLocation` objects per polyline point and
    /// calling `distance(from:)` — over the whole route, twice, on the main actor, on every GPS
    /// fix. A cross-Brooklyn transit route is thousands of points, so that was thousands of
    /// object allocations a second competing with the map for the main thread. `MKMapPoint` is a
    /// struct and its `distance(to:)` is plain arithmetic.
    @ObservationIgnored private var geometry = RouteGeometry.empty
    private var mapPoints: [MKMapPoint] { geometry.points }
    /// Metres from a point to the end of the route, so "how much is left" is a lookup rather
    /// than a fresh walk of the remaining polyline every fix.
    private func metresRemaining(at index: Int) -> Double { geometry.total - geometry.along[index] }
    /// Where each step's maneuver begins, as an index into `mapPoints`. Built from the steps'
    /// own start coordinates where the provider gave them.
    private var stepIndices: [Int] = []
    /// The matched point the drawn line was last split at, so the split can be refreshed when
    /// the rider has actually moved rather than on every fix.
    private var lastDrawPoint: MKMapPoint?
    /// Every station the trip's rides call at, pinned to its point on the route, so "next stop"
    /// and "how many left" are comparisons against progress rather than searches.
    private var rideStops: [Int: [RideStop]] = [:]
    /// Each ride's scheduled departure and arrival, parsed once per route rather than per render.
    @ObservationIgnored private var rideTimes: [Int: (departure: Date?, arrival: Date?)] = [:]

    /// Incidents already spoken for this trip, so a jam doesn't get announced on every fix for
    /// the two minutes it takes to reach it.
    private var warnedIncidents: Set<String> = []

    private var announcedUpcomingForStep: Int?
    private var announcedImmediateForStep = -1
    private var historySession: UUID?
    private(set) var hasAnnouncedArrival = false
    private var lastRerouteRequest: Date = .distantPast

    /// The route as the map should draw it right now: for a drive, the road ahead bright and
    /// the part behind dimmed; for a transit trip, each leg in its own line's colour, split at
    /// wherever you've got to.
    ///
    /// Recomputed only when progress actually moves to a new polyline point, not on every view
    /// evaluation — the arrays here get rebuilt, and the map's content closure runs far more
    /// often than the rider moves 25 metres.
    private(set) var drawableSegments: [DrawableRouteSegment] = []

    /// Whether the map draws this trip's line with `MapboxLiveRouteLine` (cut at the dot every
    /// frame) rather than from `drawableSegments`: any trip on the road, a bicycle's included,
    /// but not a walk or a transit trip (one with transit steps or per-leg segments to colour).
    var drawsLiveRouteLine: Bool { Self.drawsLiveRouteLine(route: route, isWalking: isWalking) }

    nonisolated static func drawsLiveRouteLine(route: RouteOption?, isWalking: Bool) -> Bool {
        guard let route else { return false }
        return route.transitSteps.isEmpty && route.transitSegments.isEmpty && !isWalking && route.coordinates.count > 1
    }

    /// Up to `limit` route points from `behind` points before the car's, sliced straight from
    /// the route: `remainingCoordinates` copies the whole rest of the route, which is a waste
    /// for a caller that wants the next few dozen points on every fix.
    func pathAhead(limit: Int, behind: Int = 0) -> [CLLocationCoordinate2D] {
        guard let coordinates = route?.coordinates, coordinates.indices.contains(progressIndex), limit > 0 else { return [] }
        let start = max(0, progressIndex - max(0, behind))
        return Array(coordinates[start..<min(coordinates.count, start + limit)])
    }

    /// A saved trip or preview can start before GPS answers. Frame its progress without
    /// feeding a synthetic fix into guidance, arrival detection or the location puck.
    func cameraLocation(device: CLLocation?) -> CLLocation? {
        guard isActive else { return nil }
        if let fix = device ?? currentLocation { return fix }
        guard let point = matchedCoordinate ?? pathAhead(limit: 1).first else { return nil }
        return CLLocation(latitude: point.latitude, longitude: point.longitude)
    }

    /// The portion of the route still ahead, drawn bright/thick like Apple Maps.
    var remainingCoordinates: [CLLocationCoordinate2D] {
        guard let route, route.coordinates.indices.contains(progressIndex) else { return route?.coordinates ?? [] }
        return Array(route.coordinates[progressIndex...])
    }

    /// The portion already driven, drawn dimmer/thinner behind the user.
    var traveledCoordinates: [CLLocationCoordinate2D] {
        guard let route, route.coordinates.indices.contains(progressIndex) else { return [] }
        return Array(route.coordinates[0...progressIndex])
    }

    /// The route index of the maneuver being approached (where the next step begins), so the
    /// lane lookup knows which pass of a junction is this one without guessing by distance.
    var nextManeuverRouteIndex: Int? {
        let next = currentStepIndex + 1
        return stepIndices.indices.contains(next) ? stepIndices[next] : nil
    }

    /// The route index where step `index` begins (the maneuver at the end of the step before).
    func routeIndex(ofStep index: Int) -> Int? {
        stepIndices.indices.contains(index) ? stepIndices[index] : nil
    }

    /// Metres along the route from the car to where step `index` begins; nil once it is behind.
    func distanceToStep(_ index: Int) -> Double? {
        guard let metres = signedDistanceAlongRoute(from: remainingDistance, toStepAt: index), metres >= 0 else { return nil }
        return metres
    }

    var isActive: Bool { route != nil }
    /// The step being driven right now — and, because a step's instruction describes the maneuver
    /// at its *end*, also the maneuver being approached. This is what the banner should name and
    /// what `distanceToNextManeuver` is counting down to.
    var currentStep: RouteStep? {
        guard let route, route.steps.indices.contains(currentStepIndex) else { return nil }
        return route.steps[currentStepIndex]
    }
    /// The maneuver after the one being approached — Apple's "Then …" line.
    /// Every maneuver after the one being driven, for the banner's step list.
    var upcomingSteps: [RouteStep] {
        guard let route, currentStepIndex + 1 < route.steps.count else { return [] }
        return Array(route.steps[(currentStepIndex + 1)...])
    }

    var nextStep: RouteStep? {
        guard let route, route.steps.indices.contains(currentStepIndex + 1) else { return nil }
        return route.steps[currentStepIndex + 1]
    }

    private(set) var currentLocation: CLLocation?

    /// A stale first fix can seed routing, but only an accepted fix can place a report.
    func speedTrapLocation(browsing: CLLocation?) -> CLLocation? {
        guard isActive else { return browsing }
        return lastFixAt == nil ? nil : currentLocation
    }

    /// Metres a second, worked out from the fixes when the fix itself has no speed.
    private(set) var currentSpeed: Double?

    /// The fix pulled onto the route — what the puck should be drawn at while a trip is running.
    ///
    /// A raw GPS fix sits a few metres to the side of the road or the track, and it wanders
    /// between fixes even when you're going straight, which is what makes the dot look like it's
    /// stumbling along beside the line instead of down it. Every navigation app matches the fix
    /// to the path it already knows you're on.
    ///
    /// This is only set while the fix's own error bar actually reaches the route (see
    /// `snapRadius`, with hysteresis: see `isSnapped`). Drift wider than that means the phone is saying you're somewhere else,
    /// and drawing you on the line anyway would be inventing a position — so the puck goes back
    /// to the raw fix and the map shows the truth, which is also exactly when a reroute is
    /// about to fire.
    private(set) var matchedCoordinate: CLLocationCoordinate2D?

    /// Which way the route runs where you are. While stopped, this keeps the map and puck aligned
    /// with the planned road; once moving, it also avoids the phone's noisy device orientation.
    private(set) var matchedCourse: CLLocationDirection?

    /// The direction of travel to draw: the route's own course while matched, the fix's course
    /// while actually moving, and otherwise whatever it last was. Held rather than dropped at a
    /// standstill or off the line — the fallback there used to be the compass, which in a car
    /// reports how the phone sits in its mount and left the arrow crooked at every red light.
    private(set) var travelCourse: CLLocationDirection?

    /// The fix's own course counts only while moving at 1.5 m/s or more, and only when its
    /// stated accuracy (where given) is within 45 degrees.
    static func travelCourse(matched: CLLocationDirection?, fixCourse: CLLocationDirection,
                             speed: CLLocationSpeed, previous: CLLocationDirection?,
                             courseAccuracy: CLLocationDirectionAccuracy = -1) -> CLLocationDirection? {
        if let matched, matched.isFinite { return matched }
        if fixCourse.isFinite, fixCourse >= 0, speed.isFinite, speed >= 1.5,
           !(courseAccuracy.isFinite && courseAccuracy > 45) { return fixCourse }
        return previous
    }

    /// The vehicle as both screens draw it: one position, bearing, speed and time, so the phone
    /// and the car never disagree about where the car is or which way it faces.
    struct Vehicle: Equatable {
        let coordinate: CLLocationCoordinate2D
        let course: CLLocationDirection?
        /// Metres a second; -1 when unknown.
        let speed: Double
        let timestamp: Date
        let accuracy: CLLocationAccuracy
        /// Drawn on the route (and so may glide along it between fixes).
        let isSnapped: Bool
        /// The trip has no speed to give (dead reckoning paused for a jam): screens show none
        /// and work none out from the raw fixes either.
        var speedWithheld = false

        static func == (a: Self, b: Self) -> Bool {
            a.coordinate.latitude == b.coordinate.latitude && a.coordinate.longitude == b.coordinate.longitude
                && a.course == b.course && a.speed == b.speed && a.timestamp == b.timestamp
                && a.accuracy == b.accuracy && a.isSnapped == b.isSnapped && a.speedWithheld == b.speedWithheld
        }
    }

    var vehicle: Vehicle? {
        guard let location = currentLocation else { return nil }
        let snapped = isActive ? matchedCoordinate : nil
        return Vehicle(coordinate: snapped ?? location.coordinate,
                       course: travelCourse,
                       // Paused by the jam brake: neither the speed going in nor 0 is known.
                       speed: coastPausedForJam ? -1 : (currentSpeed ?? -1),
                       timestamp: snapped == nil ? location.timestamp : max(estimateTimestamp ?? location.timestamp, location.timestamp),
                       accuracy: location.horizontalAccuracy,
                       isSnapped: snapped != nil,
                       speedWithheld: coastPausedForJam)
    }

    /// Whether guidance tied to the route (lane arrows, the next junction) applies right now:
    /// the car is drawn on the route and no fix says it has left it.
    /// One outlier fix does not take the lane row down (that blinked it); two in a row do. Held
    /// on the route after a same-route answer is not on it for guidance.
    var isOnRouteForGuidance: Bool { isActive && isSnapped && offRouteStreak < 2 && untrustedStreak < 2 && heldOnRouteSince == nil }

    /// The latest fix itself matched the route (not carried by the grace a lane strip gets for
    /// one outlier, a hold, or dead reckoning): what the speed sign may confirm a road's limit
    /// by. A frontage-road fix beside a snapped puck does not renew the highway's limit.
    var isFixMeasuredOnRoute: Bool {
        guard isOnRouteForGuidance, let lastTrustedFixAt, let currentLocation else { return false }
        return lastTrustedFixAt == currentLocation.timestamp && clock().timeIntervalSince(lastTrustedFixAt) <= 5
    }

    /// Where to look up the road's limit for this fix: where the fix itself projects onto the
    /// route when it matched (limits are stored along the centreline, and a fix two lanes over
    /// fell outside the match distance), not the puck, which a late fix carries on for its
    /// delivery time and can put past a limit boundary the car has not reached. Otherwise the
    /// fix as it is.
    func speedLimitPosition(for location: CLLocation) -> CLLocation {
        guard isFixMeasuredOnRoute, let measured = geometry.position(atAlong: measuredAlong) else { return location }
        return CLLocation(coordinate: measured.point.coordinate, altitude: location.altitude, horizontalAccuracy: location.horizontalAccuracy,
                          verticalAccuracy: location.verticalAccuracy, course: location.course, speed: location.speed,
                          timestamp: location.timestamp)
    }

    /// Whether this fix may confirm a speed limit from any source: when it matched the route,
    /// or when the car is not drawn on the route at all (off it, its own road is the fix's).
    /// Drawn on the route by a hold or the snap margin while the fix sits beside it, the fix
    /// may be on the frontage road and the puck on the highway: nothing is confirmed.
    var speedLimitMayLookUp: Bool { isFixMeasuredOnRoute || matchedCoordinate == nil }

    /// Lookups for the junction ahead wait for a clean fix: a single doubtful one pauses them
    /// without taking down what is shown.
    var isCleanlyOnRoute: Bool { isOnRouteForGuidance && offRouteStreak == 0 && untrustedStreak == 0 }

    /// Metres to the upcoming maneuver, measured *along the route* rather than as the crow
    /// flies — the two differ by most of a block on anything but a straight road, and it's the
    /// along-the-road figure that belongs on the banner.
    private(set) var distanceToNextManeuver: Double?

    /// A usable fix this recent places the rider by route progress. Older (underground, where
    /// only vague cell or Wi-Fi fixes come, if any), the timetable places them instead.
    nonisolated static let freshFixSeconds: TimeInterval = 45
    /// How long after a ride's scheduled arrival the timetable still keeps the rider on it: trains
    /// run a little late, and the walk after it is not started early.
    nonisolated static let scheduledArrivalGrace: TimeInterval = 120

    /// When the last fix accurate enough to match arrived (vague fixes never count).
    var lastUsableFix: Date? { lastUsableFixAt }

    /// Whether a usable fix has come within `freshFixSeconds` of `now`.
    func hasFreshFix(at now: Date) -> Bool {
        lastUsableFixAt.map { now.timeIntervalSince($0) < Self.freshFixSeconds } ?? false
    }

    /// Bumped by `refreshTimetablePlacement()` whenever the timetable moves the rider, so views
    /// reading the current leg redraw underground, where no fix arrives to trigger it.
    private(set) var timetablePlacement: Int?

    /// Re-reads where the timetable puts the rider; called on a timer while a transit trip runs.
    func refreshTimetablePlacement() {
        let placement = timetableSegmentPosition(at: clock())
        if placement != timetablePlacement { timetablePlacement = placement }
    }

    /// Without a fresh usable fix, the position in `transitSegments` the timetable puts the rider
    /// at: the latest ride (at or ahead of route progress) whose scheduled departure has passed,
    /// or the walk after it once its scheduled arrival (plus `scheduledArrivalGrace`) has. nil
    /// while fixes come, or when no ride ahead has left yet: then progress decides.
    private func timetableSegmentPosition(at now: Date) -> Int? {
        guard isActive, !hasAnnouncedArrival, let route, !hasFreshFix(at: now) else { return nil }
        let segments = route.transitSegments
        let progressPosition = measuredSegmentPosition ?? 0
        var placement: Int?
        for position in segments.indices where position >= progressPosition {
            guard let rideIndex = segments[position].rideIndex else { continue }
            guard let departure = rideTimes[rideIndex]?.departure, departure <= now else { break }
            if let arrival = rideTimes[rideIndex]?.arrival, now >= arrival.addingTimeInterval(Self.scheduledArrivalGrace),
               segments.indices.contains(position + 1), segments[position + 1].rideIndex == nil {
                placement = position + 1
            } else {
                placement = position
            }
        }
        return placement
    }

    /// The leg of a transit trip the rider is on right now: by route progress while usable fixes
    /// come, by the timetable without them (see `timetableSegmentPosition`), so walking into a
    /// station or changing trains underground still moves the trip on to the next ride.
    var currentTransitSegment: TransitSegment? {
        guard let segments = route?.transitSegments else { return nil }
        // Read so a view showing the leg redraws when the timer moves it.
        _ = timetablePlacement
        if let position = timetableSegmentPosition(at: clock()) { return segments[position] }
        return measuredSegmentPosition.map { segments[$0] }
    }

    /// This far past the point two legs meet at, the rider is on the second: more than GPS noise
    /// on a platform, less than a block.
    nonisolated static let pastLegEndMetres = 15.0

    /// The segment route progress puts the rider on. Progress is the last point passed, and a
    /// segment begins at the point after the one it shares with the segment before, so past the
    /// joint it is the distance that tells: a first walking step off the train is one straight
    /// line, and the rider was still "on the train" for the whole block.
    private var measuredSegmentPosition: Int? {
        guard let segments = route?.transitSegments, let position = segments.firstIndex(where: { $0.range.contains(progressIndex) }) else { return nil }
        // Read so the leg redraws with it: `trustedAlong` itself is not observed.
        _ = remainingDistance
        let joint = segments[position].range.upperBound - 1
        guard progressIndex == joint, segments.indices.contains(position + 1), geometry.along.indices.contains(joint),
              trustedAlong - geometry.along[joint] > Self.pastLegEndMetres else { return position }
        return position + 1
    }

    /// The train or bus you're actually on, or nil while you're walking.
    var currentRide: TransitStep? {
        guard let route, let index = currentTransitSegment?.rideIndex,
              route.transitSteps.indices.contains(index) else { return nil }
        return route.transitSteps[index]
    }

    /// The next ride ahead of you — what the walk you're on is a walk *to*. nil once the last
    /// ride is behind you and all that's left is the walk to the door.
    var upcomingRide: TransitStep? {
        guard let route else { return nil }
        let from = currentTransitSegment?.range.lowerBound ?? progressIndex
        let next = route.transitSegments
            .first { $0.range.lowerBound > from && $0.rideIndex != nil }
        guard let index = next?.rideIndex, route.transitSteps.indices.contains(index) else { return nil }
        return route.transitSteps[index]
    }

    /// The leg under way as a rider counts legs: a ride, or a whole walk. Providers send one
    /// segment per walking instruction ("turn left", "cross the street"), so a walk is every
    /// segment on foot in a row, up to the next ride or the destination.
    private var legUnderWay: (segments: ArraySlice<TransitSegment>, points: ClosedRange<Int>)? {
        guard let route, let current = currentTransitSegment,
              let index = route.transitSegments.firstIndex(where: { $0.id == current.id }) else { return nil }
        let segments = route.transitSegments
        var first = index, last = index
        if current.rideIndex == nil {
            while first > 0, segments[first - 1].rideIndex == nil { first -= 1 }
            while last + 1 < segments.count, segments[last + 1].rideIndex == nil { last += 1 }
        }
        // A leg after the first starts on the last point of the one before it.
        let start = max(0, segments[first].range.lowerBound - 1), end = segments[last].range.upperBound - 1
        guard start <= end, geometry.along.indices.contains(end) else { return nil }
        return (segments[first...last], start...end)
    }

    /// The points of the leg the rider is on that are still ahead, from where they are on the
    /// route. The whole leg when the timetable put them on it without a fix.
    var currentLegAhead: [CLLocationCoordinate2D] {
        guard let route, let leg = legUnderWay else { return [] }
        guard leg.points.contains(progressIndex) else { return Array(route.coordinates[leg.points]) }
        let here = matchedCoordinate ?? route.coordinates[progressIndex]
        return [here] + route.coordinates[(progressIndex + 1)..<max(progressIndex + 1, leg.points.upperBound + 1)]
    }

    /// Where the rider is on their leg, for the transit card. Measured along the route from the
    /// matched position, not from the last point passed: on a straight walk the points are far apart.
    var transitGuidanceLeg: TransitGuidance.Leg {
        guard let leg = legUnderWay else { return .init(ride: currentRide, upcoming: upcomingRide) }
        let total = geometry.along[leg.points.upperBound] - geometry.along[leg.points.lowerBound]
        // Read so the card redraws as the rider moves: `trustedAlong` itself is not observed.
        _ = remainingDistance
        let left = leg.points.contains(progressIndex)
            ? min(max(0, geometry.along[leg.points.upperBound] - trustedAlong), total) : total
        let seconds = leg.segments.reduce(Double?.some(0)) { sum, segment in sum.flatMap { sum in segment.seconds.map { sum + $0 } } }
        let departure = leg.segments.first?.rideIndex.flatMap { rideTimes[$0]?.departure }, now = clock()
        return .init(ride: currentRide, upcoming: upcomingRide, metresLeft: left,
                     secondsLeft: seconds.map { total > 0 ? $0 * left / total : $0 },
                     // Seen at the first stop by a fresh fix the train is still to come, late or not.
                     isBeforeDeparture: total - left < TransitGuidance.atStopMetres
                         && (hasFreshFix(at: now) || departure.map { $0 > now } ?? false),
                     stopsUntilExit: stopsUntilExit, nextStop: nextStopName)
    }

    private var currentRideStops: [RideStop] {
        guard let index = currentTransitSegment?.rideIndex else { return [] }
        return rideStops[index] ?? []
    }

    /// The ride the rider is on, by service rather than by its place in the itinerary: a reroute
    /// renumbers the legs, but the same train keeps its line, exit and scheduled arrival.
    var currentRideKey: RideKey? {
        guard let ride = currentRide else { return nil }
        let arrival = currentTransitSegment?.rideIndex.flatMap { rideTimes[$0]?.arrival }
        return RideKey(line: ride.displayLine, exit: ride.arrivalStop, arrival: arrival)
    }

    /// What the Live Activity shows for the ride. Without a fresh usable fix there is no measured
    /// stop count (progress stopped where fixes did), so `stops` is nil and, once the warning is
    /// due, the timetable's estimated exit is shown instead.
    var activityRide: TransitRideStatus? {
        guard isActive, let ride = currentRide else { return nil }
        let now = clock()
        let schedule = exitSchedule
        let estimate = schedule?.isDue(at: now, fix: lastUsableFixAt) == true
        return TransitRideStatus(line: ride.displayLine, exit: ride.arrivalStop,
                                 stops: estimate ? nil : stopsUntilExit,
                                 estimatedExit: estimate ? schedule?.arrival : nil)
    }

    /// The timetable for the subway ride the rider is on, for the estimated exit warning.
    var exitSchedule: ExitSchedule? {
        guard isActive, !hasAnnouncedArrival, let ride = currentRide,
              ride.vehicle.uppercased() == "SUBWAY",
              let index = currentTransitSegment?.rideIndex,
              let departure = rideTimes[index]?.departure, let arrival = rideTimes[index]?.arrival,
              arrival > departure else { return nil }
        return ExitSchedule(line: ride.displayLine, exit: ride.arrivalStop,
                            departure: departure, arrival: arrival)
    }

    /// The station the train is pulling into next, from the MTA's own stop sequence for the
    /// line. nil off the subway, for a ride whose ends the bundled data couldn't match, or
    /// without a fresh usable fix (underground, progress is where fixes stopped) — an unnamed
    /// next stop is better than a guessed one.
    var nextStopName: String? {
        guard hasFreshFix(at: clock()) else { return nil }
        return currentRideStops.first { $0.index > progressIndex }?.name
    }

    /// Stops between here and where you get off, the one you're pulling into included. nil
    /// without a fresh usable fix: a count from where fixes stopped is not a measured one.
    var stopsUntilExit: Int? {
        guard currentRide != nil, hasFreshFix(at: clock()) else { return nil }
        let ahead = currentRideStops.filter { $0.index > progressIndex }
        return ahead.isEmpty ? nil : ahead.count
    }

    /// A station on one of the trip's rides, pinned to where it falls along the route.
    private struct RideStop {
        let name: String
        let index: Int
    }

    var formattedDistanceToNextStep: String? {
        guard let distance = distanceToNextManeuver, distance > 5 else { return nil }
        return Units.formatDistance(meters: distance)
    }

    /// The same 30m threshold `update(with:)` uses to announce arrival, exposed so CarPlay can
    /// finish its trip on the same condition the voice guidance calls it on.
    /// Also arrived with under 30 m of route left and the car stopped for ten seconds, whatever
    /// the fixes' accuracy: a parking garage at the destination never gets a fix within 50 m.
    var hasArrived: Bool {
        guard isActive, remainingDistance < 30 else { return false }
        let now = clock()
        // Stopped for ten seconds: stopped samples spanning the dwell, the latest recent, so a
        // single slow reading followed by silence does not count.
        if let since = slowNearEndSince, let last = slowNearEndLast,
           last.timeIntervalSince(since) >= 10, now.timeIntervalSince(last) <= 5 { return true }
        // Close to the destination by a fresh fix the matcher trusted: not a raw one on the
        // street alongside, nor an old one.
        guard untrustedStreak == 0, let location = currentLocation, now.timeIntervalSince(location.timestamp) <= 5,
              location.horizontalAccuracy >= 0, location.horizontalAccuracy <= 50 else { return false }
        return location.distance(from: CLLocation(latitude: destinationCoordinate.latitude, longitude: destinationCoordinate.longitude)) < 40
    }

    func resume(_ trip: ActiveTripStore.SavedTrip, location: CLLocation?, startActivity: () -> Void) {
        start(route: trip.route, destinationName: trip.destinationName,
              destinationCoordinate: trip.destination.coordinate,
              intermediateStops: trip.stops.map(\.coordinate), mode: .restoring(trip.travelMode))
        if let location { update(with: location) }
        if isActive { startActivity() }
    }

    /// Shared by Live Activity creation and updates. Arrival steps can name the place too.
    var activityInstruction: String {
        guard let instruction = currentStep?.instruction, !instruction.isEmpty else { return "Follow the route" }
        let name = destinationName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return instruction }

        // Check the characters outside the name so punctuation at either end still matches.
        let literal = NSRegularExpression.escapedPattern(for: name.folding(options: .diacriticInsensitive, locale: nil))
        let pattern = #"(?<!\w)"# + literal + #"(?!\w)"#
        let step = instruction.folding(options: .diacriticInsensitive, locale: nil)
        return step.range(of: pattern, options: [.regularExpression, .caseInsensitive]) == nil
            ? instruction : "Follow the route"
    }

    var formattedArrival: String {
        Date().addingTimeInterval(remainingTime)
            .formatted(date: .omitted, time: .shortened)
    }

    /// Whole minutes left, as every screen and widget is given them.
    var remainingMinutes: Int { TripDuration.minutes(seconds: remainingTime) }

    /// The trip bar's time column: ("45", "min") below an hour, ("1:20", "hr") from one.
    var formattedRemainingDuration: (value: String, label: String) { TripDuration.stat(minutes: remainingMinutes) }

    var formattedRemainingDistance: String {
        Units.formatDistance(meters: remainingDistance)
    }

    func start(
        route: RouteOption,
        destinationName: String,
        destinationCoordinate: CLLocationCoordinate2D,
        intermediateStops: [CLLocationCoordinate2D] = [],
        origin: Origin = .phone,
        mode: DirectionsViewModel.Mode = .automobile
    ) {
        if self === Self.shared { LiveETA.shared.stop() }
        // A Settings voice sample stops as any trip starts, from the phone or the car.
        VoicePreview.cutOff(handingOver: false)
        parking.dismissArrival()
        self.origin = origin
        // Nothing navigates a ride; driving-only behaviour keys on this, so a ride can't land here.
        historySession = history?.session
        travelMode = mode.startsNavigation ? mode : .automobile
        cancelDriveWork()
        rerouter.cancelTrip()
        tripGeneration += 1
        accountSession = AccountSession.generation
        // The trip's one mute state starts here, from Settings' Voice Guidance, once for both
        // screens. Each voice then reads it (`VoiceGuidanceService.adoptTripMute`) rather than
        // the setting, so a tap on one screen before the other has caught up isn't undone.
        CarScreen.shared.isVoiceMuted = UserDefaults.standard.bool(forKey: Preferences.voiceMutedKey)
        pendingStops = []
        resetMatching()
        sameAnswers = 0
        staleAnswers = 0
        lastRerouteFailureSaid = .distantPast
        // The previous trip's last fix is not where this one starts.
        resetTripFixes()
        self.route = route
        self.destinationName = destinationName
        self.destinationCoordinate = destinationCoordinate
        stopIDs = intermediateStops.map { _ in UUID() }
        self.intermediateStops = intermediateStops
        passedStops = []
        completedStopCount = 0
        currentStepIndex = 0
        progressIndex = 0
        remainingTime = route.travelTime
        remainingDistance = route.distanceMeters
        announcedUpcomingForStep = nil
        announcedImmediateForStep = -1
        hasAnnouncedArrival = false
        lastRerouteRequest = .distantPast
        warnedIncidents = []
        matchedCoordinate = nil
        matchedCourse = nil
        travelCourse = nil
        lastDrawPoint = nil
        cacheGeometry(of: route)
        distanceToNextManeuver = alongOfStep(1)
        rebuildDrawableSegments()
        announceFirstStep(of: route)
        startCoasting()
    }

    /// Forgets where on the route the car was: a new trip or a new route is searched afresh.
    /// `keepingFixStream` (a reroute, the same drive): what describes the fixes themselves and
    /// not the route, their cadence and the speed window, carries on, so the first fixes on the
    /// new route are not judged against a 1 Hz guess or start the speed's window over.
    private func resetMatching(keepingFixStream: Bool = false) {
        heldAnnouncedStep = nil
        heldEndedAtManeuverAt = nil
        trustedAlong = 0
        displayAlong = 0
        trustedAt = nil
        progressIsProvisional = false
        coastedSinceFix = 0
        hasTrustedFix = false
        needsGlobalScan = true
        unmatchedSince = nil
        evidence = []
        parallelBaseline = 0
        isParallelOffset = false
        isSnapped = false
        offRouteStreak = 0
        slowNearEndSince = nil
        slowNearEndLast = nil
        lastMovementAt = nil
        garageSamples = []
        estimateTimestamp = nil
        rejectedJumps = 0
        untrustedStreak = 0
        untrustedStreakBeforeFix = 0
        heldOnRouteSince = nil
        heldBaseline = 0
        recentExcess = []
        recentOffsets = []
        beyondEntrySince = nil
        divergedSinceEntry = false
        vagueBehind = 0
        vagueMoving = 0
        previousVague = nil
        coastPausedForJam = false
        previousFixCourse = nil
        courseChange = 0
        measuredAlong = 0
        if !keepingFixStream {
            speedWindow = []
            lastSpeedMeasuredAt = nil
            lastFixWasUsable = false
            lastUsableFixReceivedAt = nil
            fixInterval = 1
            priorFixInterval = 1
            lastIntervalWasGap = false
        }
        lastRejectedFix = nil
        reacquiredAt = nil
        snappedAtReacquire = false
        poorFixesSince = nil
        parallelSince = nil
    }

    /// Dead reckoning between fixes, twice a second while a trip runs.
    // These requests belong to the drive, even when the car ends or replaces it.
    enum DriveWork { case traffic, matching, fasterRoute }
    @ObservationIgnored private var driveTasks: [DriveWork: Task<Void, Never>] = [:]

    func runDriveWork(_ kind: DriveWork, operation: @escaping @MainActor () async -> Void) {
        guard isDrivingTrip else { return }
        driveTasks[kind]?.cancel()
        driveTasks[kind] = Task {
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    private func cancelDriveWork() {
        for task in driveTasks.values { task.cancel() }
        driveTasks.removeAll()
    }

    private func startCoasting() {
        coastTask?.cancel()
        guard coastsAutomatically else { return }
        coastTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.isActive else { return }
                self.coast(at: self.clock())
            }
        }
    }

    /// Walks the completed-stop count forward to wherever progress has reached. Both the stop
    /// list and the route's stop indices run in trip order, so this only ever moves forwards.
    private func markPassedStops(of route: RouteOption, upTo index: Int) {
        while completedStopCount < route.stopIndices.count,
              index >= route.stopIndices[completedStopCount] {
            completedStopCount += 1
        }
    }

    let parking: ParkedCarStore
    var airportArrival: AirportArrival? { parking.airportArrival }

    init(parking: ParkedCarStore = .shared, history: TripHistory? = nil) {
        self.parking = parking
        self.history = history
    }

    /// Phone and CarPlay both end the same drive. An early end at an airport
    /// destination must not replace a return pin with a roadside location.
    func finishParking(at location: CLLocation?, replacingTrip: Bool = false) {
        guard isActive, accountSession == AccountSession.generation else { return }
        if travelMode == .automobile,
           let arrival = AirportArrival(destination: destinationCoordinate, fix: location,
                                        session: accountSession, venues: VenueDirectory.shared.venues) {
            guard !replacingTrip else { return }
            if hasAnnouncedArrival || hasArrived || arrival.fix != nil {
                parking.capture(arrival)
            }
            // A fix too far from the airport for the prompt (an off-site lot such as JFK's
            // Lot 9, or a drive ended early on the way) parks where the car is, as any drive does.
            if arrival.fix == nil { parking.tripEnded(mode: travelMode, at: location, startedUnder: accountSession) }
            return
        }
        parking.tripEnded(mode: travelMode, at: location, startedUnder: accountSession)
    }

    private func resetTripFixes() {
        currentLocation = nil
        lastReliableFix = nil
        lastFixAt = nil
        lastUsableFixAt = nil
        lastTrustedFixAt = nil
        offRouteRerouteCount = 0
        currentSpeed = nil
    }

    func end() {
        if self === Self.shared { LiveETA.shared.stop() }
        cancelDriveWork()
        rerouter.cancelTrip()
        route = nil
        destinationName = ""
        historySession = nil
        stopIDs = []
        intermediateStops = []
        passedStops = []
        // Nothing is waiting on a route once the trip is over.
        pendingStops = []
        completedStopCount = 0
        currentStepIndex = 0
        progressIndex = 0
        remainingTime = 0
        remainingDistance = 0
        geometry = .empty
        coastTask?.cancel()
        coastTask = nil
        resetMatching()
        // The next trip's first fixes may carry no speed: not this trip's last.
        resetTripFixes()
        hasAnnouncedArrival = false
        isWalking = false
        stepIndices = []
        rideStops = [:]
        rideTimes = [:]
        timetablePlacement = nil
        lastDrawPoint = nil
        matchedCoordinate = nil
        matchedCourse = nil
        travelCourse = nil
        distanceToNextManeuver = nil
        drawableSegments = []
    }

    /// Swaps in a freshly-calculated route after drifting off the original path. Unlike
    /// `start`, this doesn't touch destination bookkeeping — it's the same trip, just a new path
    /// to get there.
    func reroute(to newRoute: RouteOption) {
        // The new route was computed through the stops still ahead, so the list we count against
        // has to start from those too — otherwise the next reroute counts the wrong ones as done.
        passedStops += intermediateStops.prefix(completedStopCount)
        stopIDs = Array(stopIDs.dropFirst(completedStopCount))
        intermediateStops = remainingStops
        completedStopCount = 0
        route = newRoute
        currentStepIndex = 0
        progressIndex = 0
        remainingTime = newRoute.travelTime
        remainingDistance = newRoute.distanceMeters
        announcedUpcomingForStep = nil
        announcedImmediateForStep = -1
        matchedCoordinate = nil
        matchedCourse = nil
        lastDrawPoint = nil
        resetMatching(keepingFixStream: true)
        cacheGeometry(of: newRoute)
        distanceToNextManeuver = alongOfStep(1)
        rebuildDrawableSegments()
        SpeedLimitService.diag("reroute adopted points=\(newRoute.coordinates.count) metres=\(Int(newRoute.distanceMeters))")
        // Placed on the new route from the fix in hand first, silently, so the puck does not
        // drop off the line and what is said is the step the car is actually on.
        // Step speech is held during the re-match; an arrival it finds is still said, alone.
        muteStepSpeech = true
        rematchLastFix()
        muteStepSpeech = false
        guard !hasAnnouncedArrival else { return }
        onAnnouncement?("Rerouting")
        if let step = currentStep {
            announcedImmediateForStep = currentStepIndex
            onAnnouncement?(step.instruction)
        }
    }

    /// When a new route could not be found while off the route: said through whichever screen
    /// owns the trip's voice (the car alone included), once, then again only after a minute.
    func sayRerouteFailed() {
        guard isActive, !hasAnnouncedArrival else { return }
        let now = clock()
        guard now.timeIntervalSince(lastRerouteFailureSaid) > 60 else { return }
        lastRerouteFailureSaid = now
        onAnnouncement?(NetworkMonitor.shared.isConnected
            ? "Couldn't find a new route. Continuing on the current one."
            : "You're offline. Continuing on the saved route — head back to it when you can.")
    }

    /// Matches the fix already taken against a new route or new geometry.
    private func rematchLastFix() {
        guard let location = currentLocation, clock().timeIntervalSince(location.timestamp) <= Self.maximumFixAge else { return }
        match(location, now: clock(), rematch: true)
    }

    /// The same route on better geometry (stretches put on the map's roads after the trip
    /// started): guidance carries on where it was, with no "Rerouting".
    func replaceGeometry(of newRoute: RouteOption) {
        guard let route, newRoute.id == route.id else { return }
        guard newRoute.coordinates != route.coordinates else {
            // Nothing moved: only the matching state is taken. Traffic that landed while the
            // matching ran is newer than the copy it started from, so it stays.
            self.route?.roadMatchPending = newRoute.roadMatchPending
            self.route?.roadMatchPendingSpans = newRoute.roadMatchPendingSpans
            return
        }
        // Where the car has got to, carried over by distance along: the new line is about as
        // long as the old, so the same distance along is the same place, and the way back past
        // the same spot cannot be mistaken for the way out.
        let oldCoordinates = route.coordinates
        let oldLength = RouteRoadMatcher.length(oldCoordinates)
        // From the car itself, not the last vertex passed: Apple's vertices on a highway can be
        // kilometres apart.
        // As a share of the line, in the line's own measure (`metresRemaining`), so MapKit's
        // distance and this one's never mix (Fable 5.2, round 20).
        let total = geometry.isEmpty ? oldLength : geometry.total
        let share = total > 0 ? min(1, max(0, 1 - remainingDistance / total)) : 0
        let travelled = share * oldLength
        let scale = oldLength > 0 ? RouteRoadMatcher.length(newRoute.coordinates) / oldLength : 1
        var along = [0.0]
        for (a, b) in zip(newRoute.coordinates, newRoute.coordinates.dropFirst()) {
            along.append(along[along.count - 1] + RouteRoadMatcher.distance(a, b))
        }
        let expected = travelled * scale
        let index = max(0, (along.lastIndex { $0 <= expected } ?? 0))
        self.route = newRoute
        progressIndex = min(index, max(0, newRoute.coordinates.count - 2))
        lastDrawPoint = nil
        let wasTrusted = hasTrustedFix
        cacheGeometry(of: newRoute)
        // The carried-over distance is a starting guess on the new line: the next fix searches
        // the whole of it (with that guess as a prior) and may pull it either way.
        trustedAlong = min(max(0, (geometry.total) * share), geometry.total)
        progressIsProvisional = true
        needsGlobalScan = true
        hasTrustedFix = wasTrusted
        evidence = []
        if let position = geometry.position(atAlong: trustedAlong), matchedCoordinate != nil {
            matchedCoordinate = position.point.coordinate
            matchedCourse = position.course
        }
        rebuildDrawableSegments()
        rematchLastFix()
    }

    /// Replaces the traffic colouring on the route being driven, without touching guidance.
    func updateCongestion(_ spans: [CongestionSpan], forRouteID routeID: RouteOption.ID,
                          on coordinates: [CLLocationCoordinate2D]? = nil) {
        guard route?.id == routeID else { return }
        // Spans index the line they were worked out on; after a geometry swap (same id, new
        // line) they would land in the wrong places.
        if let coordinates, coordinates != route?.coordinates { return }
        route?.congestionSpans = spans
    }

    /// Inserts a stop found via search-along-route and asks the caller to recompute the path
    /// through it. Appended to the end of `intermediateStops` — since results are only ever
    /// surfaced from points ahead of the driver on the remaining route, a new stop is always
    /// further along than any earlier ones.
    func addStop(_ coordinate: CLLocationCoordinate2D) {
        // Only on a trip still under way. Picked from a list opened before arriving and tapped
        // after, a stop went on the trip with nothing left to route it, and stayed there.
        guard isActive, !hasAnnouncedArrival else { return rerouter.reportStopsNotAdded(1) }
        let stop = PendingStop(coordinate: coordinate)
        stopIDs.append(stop.id)
        intermediateStops.append(coordinate)
        pendingStops.append(stop)
        rerouter.request(.stopAdded)
    }

    /// A route through these stops was found: they are part of the trip now.
    func confirm(stops: [PendingStop]) {
        let ids = Set(stops.map(\.id))
        pendingStops.removeAll { ids.contains($0.id) }
    }

    /// No route was found through these stops: each comes off the trip again, once.
    func rollBack(stops: [PendingStop]) {
        for stop in stops where pendingStops.contains(where: { $0.id == stop.id }) {
            pendingStops.removeAll { $0.id == stop.id }
            // That stop, by its identity: the same place may be on the trip twice.
            if let index = stopIDs.firstIndex(of: stop.id), intermediateStops.indices.contains(index) {
                stopIDs.remove(at: index)
                intermediateStops.remove(at: index)
            }
        }
    }

    /// Speaks a warning for a reported incident sitting on the road ahead.
    ///
    /// Only for things actually *on* the route — a crash on the parallel avenue is on the map but
    /// isn't the driver's problem — and only once each, at about the distance a driver could still
    /// do something about it. Reports live in `TrafficReportsService`; this just decides which of
    /// them are worth saying out loud and when.
    func warnAbout(_ incidents: [ReportedIncident]) {
        for incident in incidents {
            warnOnce(id: incident.id.uuidString, coordinate: incident.coordinate, message: incident.kind.spokenWarning,
                     alert: incident.kind == .speedTrap ? .speedTrapReport : .road)
        }
    }

    /// Agency closures share the route proximity gate, but keep their source-qualified warning IDs.
    func warnAbout(_ events: [RoadworkEvent]) {
        for event in events where event.kind == .closure && event.isActive() {
            warnOnce(id: event.id, coordinate: event.coordinate, message: event.kind.spokenWarning)
        }
    }

    private func warnOnce(id: String, coordinate: CLLocationCoordinate2D, message: String, alert: NavigationAlert = .road) {
        guard isActive, !mapPoints.isEmpty, !warnedIncidents.contains(id),
              let along = distanceAlongRouteRemaining(at: coordinate) else { return }
        let metresAhead = remainingDistance - along
        guard metresAhead > 0, metresAhead < 800, alert.isAllowed else { return }
        warnedIncidents.insert(id)
        onAlert?(message, alert)
    }

    /// Metres of route left from the point on the line nearest a coordinate, or nil when that
    /// coordinate isn't near the route at all.
    private func distanceAlongRouteRemaining(at coordinate: CLLocationCoordinate2D) -> Double? {
        // The stretch ahead first, so a place the route passes twice counts at the pass to come.
        let ahead = geometry.bestCandidate(for: coordinate, within: trustedAlong...max(trustedAlong, geometry.total))
        let candidate = (ahead?.offset ?? .infinity) < 60 ? ahead : geometry.bestCandidate(for: coordinate)
        guard let candidate, candidate.offset < 60 else { return nil }
        return geometry.total - candidate.along
    }

    /// Metres ahead along the route still to drive to a point within `lateral` metres of it, or
    /// nil when the point is behind the car, beyond `lookahead`, or not on the route at all. For
    /// warnings that only apply on the road the trip actually takes (a toll on the bridge, not
    /// on the expressway underneath it).
    func metresAheadOnRoute(to coordinate: CLLocationCoordinate2D, within lateral: Double, lookahead: Double) -> Double? {
        pointAheadOnRoute(to: coordinate, within: lateral, lookahead: lookahead)?.metres
    }

    /// The same, with the way the route runs where it passes the point. `heading` picks between
    /// the two streets of a corner the route turns at: the one that runs that way.
    func pointAheadOnRoute(to coordinate: CLLocationCoordinate2D, within lateral: Double,
                           lookahead: Double, heading: CLLocationDirection? = nil) -> (metres: Double, course: CLLocationDirection)? {
        guard isActive, !geometry.isEmpty else { return nil }
        let from = isSnapped ? displayAlong : trustedAlong
        let window = max(0, from - 10)...max(0, min(geometry.total, from + lookahead))
        guard let candidate = geometry.bestCandidate(for: coordinate, within: window, context: .init(course: heading)),
              candidate.offset <= lateral else { return nil }
        return (max(0, candidate.along - from), candidate.course)
    }

    /// Where a new route should start from, and which way the car is facing. The fix itself when
    /// it is fresh and good; otherwise the last place the car was known on the route, carried on
    /// by its speed for the time the answer will take, since a vague fix in a tunnel or a canyon
    /// can sit on another road altogether.
    func rerouteOrigin(latency: TimeInterval = 2) -> (coordinate: CLLocationCoordinate2D, heading: CLLocationDirection?)? {
        guard let location = currentLocation else { return nil }
        let now = clock()
        let confident = location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= Self.poorAccuracy
            && now.timeIntervalSince(location.timestamp) < 5
        let speed = max(currentSpeed ?? 0, 0)
        if confident {
            // Where the car will be when the answer lands: on along its own course at its speed.
            // The fix's course, never the route's: after a U-turn the route's points back the
            // way the car came. No credible course, the fix as it is.
            let fixCourse: CLLocationDirection? = location.course >= 0 && location.course.isFinite
                && !(location.courseAccuracy.isFinite && location.courseAccuracy > 45) ? location.course : nil
            guard speed > 3, let course = fixCourse else { return (location.coordinate, fixCourse ?? travelCourse) }
            // A straight line only goes so far: 30 m at most, and not at all while the course is
            // turning (a curving ramp), where it would land on the road alongside.
            guard courseChange <= 15 else { return (location.coordinate, course) }
            let metres = min(30, speed * (max(0, now.timeIntervalSince(location.timestamp)) + latency))
            return (Self.point(from: location.coordinate, course: course, metres: metres), course)
        }
        if hasTrustedFix, offRouteStreak == 0, !geometry.isEmpty {
            let since = trustedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0
            let ahead = speed * min(since + latency, Self.maximumCoastSeconds)
            if let position = geometry.position(atAlong: trustedAlong + ahead) {
                return (position.point.coordinate, position.course)
            }
        }
        // Off the route (or never on it) with a vague fix now: the last good fix, on or off the
        // route, carried on along its own course. A vague fix may sit on the next road over.
        if let reliable = lastReliableFix, now.timeIntervalSince(reliable.timestamp) <= Self.maximumCoastSeconds {
            let course = reliable.course >= 0 ? reliable.course : travelCourse
            guard let course, speed > 1 else { return (reliable.coordinate, course) }
            let metres = speed * min(now.timeIntervalSince(reliable.timestamp) + latency, Self.maximumCoastSeconds)
            return (Self.point(from: reliable.coordinate, course: course, metres: metres), course)
        }
        return (location.coordinate, travelCourse)
    }

    private static func point(from coordinate: CLLocationCoordinate2D, course: CLLocationDirection, metres: Double) -> CLLocationCoordinate2D {
        let point = MKMapPoint(coordinate)
        let perMetre = MKMapPointsPerMeterAtLatitude(coordinate.latitude)
        let radians = course * .pi / 180
        return MKMapPoint(x: point.x + sin(radians) * metres * perMetre, y: point.y - cos(radians) * metres * perMetre).coordinate
    }

    /// Whether a new route asked for because the car looked off this one is better left alone:
    /// its first 400 m run along the route already being driven (the car was never off it), or
    /// the car is now well away from it (an answer for a place the car has left).
    enum RerouteVerdict: Equatable {
        /// A different way: taken.
        case adopt
        /// The route already being driven: left alone, and the next request waits.
        case same
        /// For a place the car has left (it turned again while the answer was worked out): left
        /// alone, and asked again at once from where the car is now.
        case stale
        /// No good fix to judge it by (a canyon's vague fixes): asked again in five seconds,
        /// not counted against the answer, so an added stop is not dropped for it.
        case noFix
    }

    func shouldKeepCurrentRoute(over candidate: RouteOption) -> Bool { rerouteVerdict(for: candidate) != .adopt }

    /// `origin`: where the request asked to start. An answer that does not start near it was
    /// put on the nearest road the router knows (a car park, a road missing from the map): the
    /// best there is, so taken, never judged stale against the car.
    /// `checkCourse`: false for an added stop, where an answer starting back the way the car
    /// came is the router's real answer (the stop is behind; it takes no heading).
    func rerouteVerdict(for candidate: RouteOption, origin: CLLocationCoordinate2D? = nil, askedAt: Date? = nil,
                        allowSame: Bool = true, checkCourse: Bool = true, offRoute: Bool? = nil) -> RerouteVerdict {
        guard candidate.coordinates.count > 1 else { return .adopt }
        let fresh = RouteGeometry(candidate.coordinates)
        // Every answer, a stop's included, must start near where the car is now (within what it
        // can have driven since asking), facing its way. A stale answer is never taken; after
        // the third in a row the trip keeps its route and says so (see `keptCurrentRoute`). An
        // answer the router moved onto the nearest road while the car is slow and still about
        // where it asked (a car park) is the exception below.
        // The car's place: the fix in hand if it is good, else the last good one (within 20 s).
        // With neither, there is no way to tell where the answer should start: deferred.
        // An off-route answer is judged only by a fix from about when it was asked or later: one
        // from before (the car has turned again since) would approve the road it has just left.
        let judgingOffRoute = offRoute ?? allowSame
        let notBefore = judgingOffRoute ? askedAt?.addingTimeInterval(-2) : nil
        // And no more than five seconds old, whichever fix it is: one from just after asking,
        // followed by a turn under vague fixes, is no better than one from before.
        let maximumAge: TimeInterval = judgingOffRoute ? 5 : 20
        let reference: CLLocation? = {
            if let location = currentLocation, location.horizontalAccuracy >= 0, location.horizontalAccuracy <= Self.poorAccuracy,
               clock().timeIntervalSince(location.timestamp) <= 5, notBefore.map({ location.timestamp >= $0 }) ?? true { return location }
            if let reliable = lastReliableFix, clock().timeIntervalSince(reliable.timestamp) <= maximumAge,
               notBefore.map({ reliable.timestamp >= $0 }) ?? true { return reliable }
            return nil
        }()
        if currentLocation != nil, reference == nil {
            // Only an off-route request waits for a good fix; an added stop or a refresh is
            // taken (its origin was the trusted, dead-reckoned point already).
            if judgingOffRoute { return .noFix }
            return .adopt
        }
        // The router put the start on the nearest road it knows (a car park, a campus road, a
        // road missing from the map), well away from where it was asked: the best there is, so
        // taken while the car is still about where it asked from.
        if let origin, let location = reference {
            let o = CLLocation(latitude: origin.latitude, longitude: origin.longitude)
            let start = CLLocation(latitude: candidate.coordinates[0].latitude, longitude: candidate.coordinates[0].longitude)
            // Bounded (an access road within 300 m, not a carriageway across an interchange) and,
            // with a course to judge by, not starting off back the way the car is coming from.
            let course = credibleCourse(of: location)
            let startCourse = fresh.position(atAlong: min(30, fresh.total))?.course
            let facing = course.flatMap { c in startCourse.map { RouteGeometry.angle(c, $0) < 135 } } ?? true
            if (currentSpeed ?? 0) < 8, start.distance(from: o) > 40, start.distance(from: o) <= 300, facing,
               location.distance(from: o) <= 60 + location.horizontalAccuracy + max(currentSpeed ?? 0, 0) * 2 {
                guard allowSame, !geometry.isEmpty else { return .adopt }
                return sameRouteVerdict(fresh)
            }
        }
        if let location = reference {
            // The car must be near the start of the answer: within what it can have driven
            // since asking (the fetch takes ten seconds at most), facing the way it runs there.
            // A later leg that loops back near the car is no entry to it.
            let age = askedAt.map { max(0, clock().timeIntervalSince($0)) } ?? TripRerouter.fetchTimeout
            let reach = min(fresh.total, max(currentSpeed ?? 0, 5) * (age + 2) + 150)
            let course = checkCourse ? credibleCourse(of: location) : nil
            guard let near = fresh.bestCandidate(for: location.coordinate, within: 0...reach,
                                                 context: RouteGeometry.Context(course: course)),
                  near.offset <= 60 + location.horizontalAccuracy,
                  course.map({ RouteGeometry.angle($0, near.course) < 135 }) ?? true else { return .stale }
        }
        guard allowSame, !geometry.isEmpty else { return .adopt }
        return sameRouteVerdict(fresh)
    }

    /// The same route (its first 400 m, or all of a shorter one, along the route being
    /// driven) or a different one.
    private func sameRouteVerdict(_ fresh: RouteGeometry) -> RerouteVerdict {
        // The first 400 m, or all of a shorter answer (an identical short one is still the same).
        let length = min(400, fresh.total)
        guard length >= 50 else { return .adopt }
        let window = max(0, trustedAlong - 150)...min(geometry.total, trustedAlong + 2_500)
        var metres = 0.0
        while metres <= length {
            guard let sample = fresh.position(atAlong: metres),
                  let match = geometry.bestCandidate(for: sample.point.coordinate, within: window),
                  match.offset <= 20, RouteGeometry.angle(match.course, sample.course) < 35 else { return .adopt }
            metres += 25
        }
        return .same
    }

    /// A reroute answer was left alone. The same route: the car is held on it if it could be
    /// on it, and the next request waits longer each time. A stale one: asked again at once,
    /// then after five seconds; after the third the trip keeps its route and says so.
    func keptCurrentRoute(_ verdict: RerouteVerdict = .same) {
        let now = clock()
        switch verdict {
        case .noFix:
            lastRerouteRequest = now.addingTimeInterval(5 - 15)
        case .stale:
            // Asked again at once the first time, after five seconds the second; after a third
            // the trip keeps its route, says it could not find a new one, and waits the normal
            // fifteen seconds. An answer with no plausible way in is never taken.
            staleAnswers += 1
            switch staleAnswers {
            case 1: lastRerouteRequest = .distantPast
            case 2: lastRerouteRequest = now.addingTimeInterval(5 - 15)
            default:
                lastRerouteRequest = now
                staleAnswers = 0
                sayRerouteFailed()
            }
        case .same, .adopt:
            staleAnswers = 0
            // The router puts the car on this route. That is not evidence enough to trust the
            // fixes beside it (the car may be on a frontage road the router snapped back): the
            // car is held on the route by dead reckoning at its speed, an estimate that passes
            // no stop, for up to a minute, until fixes match on their own or the gap grows. The
            // trip may ask again after eight seconds.
            // The next request waits 8, 16, 32, then 60 seconds over same answers in a row
            // (biased GPS that keeps looking off a route the router keeps confirming).
            sameAnswers += 1
            let wait = min(60, 8 * pow(2, Double(sameAnswers - 1)))
            lastRerouteRequest = now.addingTimeInterval(wait - 15)
            // Held only if the car could be on it: facing its way. After a U-turn the router
            // (which takes no heading) answers with the same route; the car stays off it.
            guard let last = evidence.last, (last.angle ?? 0) < 35, !judgesWrongWay() else { return }
            heldOnRouteSince = last.time
            heldStartAlong = max(trustedAlong, last.along)
            heldAlong = heldStartAlong
            heldAt = last.time
            heldBaseline = evidence.map(\.offset).max() ?? last.offset
            evidence = []
            offRouteStreak = 0
            isSnapped = true
            // Drawn where the car is along the route now, not where trust was last frozen; the
            // trip itself (steps, speech, stops, lanes) waits for fixes that match on their own.
            showHeld(at: now)
        }
    }

    /// A reroute was taken: the run of left-alone answers is over.
    func rerouteAdopted() { staleAnswers = 0 }

    private func announceFirstStep(of route: RouteOption) {
        guard let first = route.steps.first else { return }
        announcedImmediateForStep = 0
        onAnnouncement?(first.instruction)
    }

    /// Takes a new location fix: drops it if it is stale, out of order or an impossible jump,
    /// matches it onto the route with a confidence score, and only when it is trusted moves the
    /// trip along (progress, the step, what is left, stops passed, what is said). A fix that does
    /// not match is kept as evidence: a steady parallel offset keeps the car on the route, a
    /// growing or crossing one takes it off and asks for a new route.
    /// `prescreened`: the fix already passed `LocationManager.screen` (both screens' streams
    /// do), so its jump test is not run twice; the two filters compounding dropped a real
    /// relocation for an extra fix.
    /// What became of a fix: taken, the same one again (from the other screen), or refused
    /// (stale, invalid, a jump). The screens skip whatever else they do with a refused fix
    /// (camera, speed limit, faster-route checks), which would otherwise follow the glitch.
    enum FixVerdict: Equatable { case taken, duplicate, refused }

    @discardableResult
    func update(with location: CLLocation, prescreened: Bool = false) -> FixVerdict {
        let now = clock()
        guard location.horizontalAccuracy >= 0 else { return .refused }
        // One chronological stream: the same fix from the other screen, or an older one late.
        if let lastFixAt, location.timestamp <= lastFixAt {
            return location.timestamp == lastFixAt && currentLocation.map {
                $0.coordinate.latitude == location.coordinate.latitude && $0.coordinate.longitude == location.coordinate.longitude
            } == true ? .duplicate : .refused
        }
        let age = now.timeIntervalSince(location.timestamp)
        guard age <= Self.maximumFixAge, age >= -5 else {
            SpeedLimitService.diag("nav drop stale age=\(Int(age))")
            // Parked at Go, the newest fix may be old. Kept as where the trip starts from (a
            // stop added before moving is routed from it), never matched or trusted.
            if currentLocation == nil, lastFixAt == nil, location.horizontalAccuracy <= Self.poorAccuracy {
                currentLocation = location
            }
            return .refused
        }
        // The other screen's copy of a fix already refused: refused again, not counted again.
        if let rejected = lastRejectedFix, rejected.timestamp == location.timestamp,
           rejected.coordinate.latitude == location.coordinate.latitude, rejected.coordinate.longitude == location.coordinate.longitude {
            return .refused
        }
        let previous = lastFixAt == nil ? nil : currentLocation
        var jumped = false
        if let previous, let lastFixAt, !prescreened {
            let seconds = location.timestamp.timeIntervalSince(lastFixAt)
            if Self.isJump(location, from: previous, seconds: seconds) {
                // A jump. Believed when it agrees with the last fix refused (two fixes saying
                // the same thing are the real position), after an outage, or after two refusals;
                // the route is then searched afresh from it.
                // Agreeing means the same new place seen again, not one cached coordinate twice.
                let agrees = lastRejectedFix.map {
                    !Self.isJump(location, from: $0, seconds: location.timestamp.timeIntervalSince($0.timestamp))
                        && !($0.coordinate.latitude == location.coordinate.latitude && $0.coordinate.longitude == location.coordinate.longitude)
                } ?? false
                if seconds < Self.outageSeconds, rejectedJumps < 2, !agrees {
                    rejectedJumps += 1
                    lastRejectedFix = location
                    SpeedLimitService.diag("nav drop jump \(Int(location.distance(from: previous)))m in \(String(format: "%.1f", seconds))s")
                    return .refused
                }
                needsGlobalScan = true
                jumped = true
            }
        } else if let previous, prescreened, Self.isJump(location, from: previous, seconds: location.timestamp.timeIntervalSince(previous.timestamp)) {
            // The phone's filter believed a relocation: the route is searched afresh from it.
            needsGlobalScan = true
            jumped = true
        }
        rejectedJumps = 0
        lastRejectedFix = nil
        // The usual gap between usable fixes, from this stream only (not re-matches), and only
        // between two usable fixes: a vague stretch is not a fix interval.
        // A gap (over two and a half times the usual interval) is left out: averaged in, one
        // 4.5 s gap at 1 Hz raised the cadence to 1.6 s for ten fixes, and a second gap soon
        // after no longer broke a run of evidence. Two long intervals in a row are the stream
        // itself slowing down, and count.
        if location.horizontalAccuracy <= Self.poorAccuracy {
            if lastFixWasUsable, let received = lastUsableFixReceivedAt {
                let interval = now.timeIntervalSince(received)
                if interval > 0, interval < Self.outageSeconds {
                    let gap = interval > 2.5 * fixInterval
                    if !gap || lastIntervalWasGap {
                        priorFixInterval = fixInterval
                        fixInterval = fixInterval * 0.8 + interval * 0.2
                    }
                    lastIntervalWasGap = gap
                } else {
                    lastIntervalWasGap = false
                }
            }
            lastFixWasUsable = true
        } else {
            // Long intervals count as the stream slowing only back to back: a vague stretch
            // between two gaps does not join them.
            lastFixWasUsable = false
            lastIntervalWasGap = false
        }
        lastFixAt = location.timestamp
        currentLocation = location
        // After a jump the distance from the fix before it is not driving: speed only from the
        // fix's own reading.
        if jumped { speedWindow = [] }
        if location.horizontalAccuracy <= Self.poorAccuracy {
            speedWindow.append(location)
            speedWindow.removeAll { location.timestamp.timeIntervalSince($0.timestamp) > 6 }
        }
        // The fix's own reading, or movement from the fix before beyond both their doubt; else
        // movement over the last few seconds; else the last speed decaying.
        let after = jumped ? nil : previous
        // A usable fix with no speed of its own or from movement, more than `outageSeconds`
        // since any fix measured one (no fix at all, or a tunnel of speedless vague fixes that
        // only let the entry speed stand): the speed going in is too old to stand, or to fade
        // from. This fix's match still looks for the car where that speed carried it (as dead
        // reckoning did through the outage); afterwards it is let go, so no later fix or screen
        // inherits it.
        var speedExpired = false
        if let speed = Self.measuredSpeed(of: location, after: after, last: nil)
            ?? Self.windowSpeed(of: location, window: speedWindow) {
            currentSpeed = speed
            lastSpeedMeasuredAt = location.timestamp
        } else if location.horizontalAccuracy <= Self.poorAccuracy, currentSpeed != nil,
                  lastSpeedMeasuredAt.map({ location.timestamp.timeIntervalSince($0) > Self.outageSeconds }) ?? true {
            speedExpired = true
        } else if let speed = Self.measuredSpeed(of: location, after: after, last: currentSpeed) {
            currentSpeed = speed
        }
        if location.speed >= 1, location.speedAccuracy < 0 || location.speedAccuracy <= max(3, location.speed) {
            lastMovementAt = location.timestamp
        } else if lastMovementAt == nil {
            lastMovementAt = location.timestamp
        }
        if let course = credibleCourse(of: location) {
            courseChange = previousFixCourse.map { RouteGeometry.angle($0, course) } ?? 0
            previousFixCourse = course
        }
        match(location, now: now)
        if speedExpired { currentSpeed = nil }
        return .taken
    }

    /// Further than 70 m/s could have carried the car, plus both fixes' doubt.
    nonisolated static func isJump(_ location: CLLocation, from previous: CLLocation, seconds: TimeInterval) -> Bool {
        let doubt = max(location.horizontalAccuracy, 0) + max(previous.horizontalAccuracy, 0) + 25
        return location.distance(from: previous) > maximumPlausibleSpeed * max(seconds, 0) + doubt
    }

    /// The car's speed from a fix: its own when it gives a credible one, otherwise from the
    /// distance covered since the last, but only when that is more than both fixes' doubt (a
    /// parked car's wander is not speed). With neither, the last speed fades.
    nonisolated static func measuredSpeed(of location: CLLocation, after previous: CLLocation?, last: Double?) -> Double? {
        // A fix too vague to place the car still carries the receiver's own (Doppler) speed,
        // which does not depend on where it thinks it is: believed when it states an accuracy.
        // Its position says nothing about speed, though.
        guard location.horizontalAccuracy <= poorAccuracy else {
            guard location.speed >= 0, location.speed.isFinite,
                  location.speedAccuracy < 0 || location.speedAccuracy <= max(3, location.speed) else {
                // No speed of its own either (a tunnel's cell fix): the last speed stands, so
                // dead reckoning carries on. Stopping is judged from the fixes themselves.
                return nil
            }
            return min(location.speed, 70)
        }
        if location.speed >= 0, location.speed.isFinite,
           location.speedAccuracy < 0 || location.speedAccuracy <= max(3, location.speed) { return min(location.speed, 70) }
        guard let previous else { return nil }
        let seconds = location.timestamp.timeIntervalSince(previous.timestamp)
        guard seconds > 0, seconds <= outageSeconds else { return nil }
        let moved = location.distance(from: previous)
        let doubt = max(location.horizontalAccuracy, 0) + max(previous.horizontalAccuracy, 0)
        // From one pair only over about a second (with the window's fifth of slack): at 5 Hz a
        // single 10 m glitch over 0.2 s would read 50 m/s. Faster streams are measured by the
        // window instead. The fade still runs over any gap: a stalled 10 Hz stream must not
        // hold its old speed.
        // And only from a usable fix before: a 150 m tunnel fix's coordinate can sit 170 m from
        // the exit fix, clear of both doubts, and read 70 m/s from a car that moved 20 m.
        if seconds >= 0.8, moved > doubt, previous.horizontalAccuracy <= poorAccuracy { return min(moved / seconds, 70) }
        return last.map { $0 * pow(0.8, seconds) }
    }

    /// Speed over the last few seconds of usable fixes, for fixes without a credible speed of
    /// their own: at 5 Hz each step can sit inside the fixes' doubt while the movement over two
    /// seconds or more is plain. Worked out here once, for both screens.
    /// Movement is looked for first, so a car creeping on sharp fixes keeps its slow rate; only
    /// without it is the car judged stopped, by every fix of the last two seconds staying put.
    /// Neither (the fixes' doubt hides which): nil, and the last speed fades, until ten seconds
    /// without a measurement let it go (nil: no speed shown).
    /// "Two seconds back" and "a second back" carry a fifth of a second's slack, so a stream a
    /// little faster or slower than 1 Hz (0.98 s) is judged at the same moments as an exact one.
    nonisolated static func windowSpeed(of location: CLLocation, window: [CLLocation]) -> Double? {
        guard location.horizontalAccuracy <= poorAccuracy, !hasCredibleSpeed(location),
              !(location.speed >= 0 && location.speedAccuracy < 0) else { return nil }
        func age(_ fix: CLLocation) -> TimeInterval { location.timestamp.timeIntervalSince(fix.timestamp) }
        // The most recent fix about two seconds back (least lag).
        guard let recent = window.last(where: { age($0) >= 1.8 }) else { return nil }
        if let rate = sustainedRate(of: location, window: window, recent: recent) { return min(rate, 70) }
        // Stopped: every fix since `recent`, a run of about two seconds, within a metre of this
        // one (or 0.3 of the smaller doubt, so a vague fix's wander in place is not motion).
        let still = window.allSatisfy { fix in
            fix.timestamp < recent.timestamp || location.distance(from: fix) <= stillRadius(location, fix)
        }
        return still ? 0 : nil
    }

    /// Below this, a car with no speed of its own is taken as stopped (m/s).
    nonisolated static let stoppedSpeed = 0.5

    /// How far apart two fixes of a car standing still may sit: half a metre a second over the
    /// two seconds judged, or 0.3 of the smaller doubt (a 5 m fix wanders a metre and a half in
    /// place). Movement is looked for first, so this does not swallow a creep on sharp fixes.
    nonisolated static func stillRadius(_ a: CLLocation, _ b: CLLocation) -> Double {
        max(stoppedSpeed * 2, 0.3 * min(max(a.horizontalAccuracy, 0), max(b.horizontalAccuracy, 0)))
    }

    /// The window's rate while the car is plainly moving and still moving at the end. Over the
    /// last two seconds when that is beyond both fixes' doubt; else over the whole window, only
    /// while the last two seconds keep at least half of it. Distance alone is not enough: the
    /// stretch before the last second and the last second itself (from the fix nearest a
    /// second back, whatever the cadence) must each carry on forward at a quarter of the rate
    /// or more, so a car that has just stopped is not given its old rate. Less a tenth of the
    /// fixes' doubt, the wander one fix to the next: on jittery 1 Hz fixes one short step is
    /// not a stop, and the speed does not saw down on it.
    /// At about 4 Hz or faster, the window starts from the fix of the middle rate among those within
    /// half a second of two seconds back: one glitched fix there is not taken as the start,
    /// which read a 10 m/s car at 4.4 for a fix.
    nonisolated static func sustainedRate(of location: CLLocation, window: [CLLocation], recent: CLLocation) -> Double? {
        func age(_ fix: CLLocation) -> TimeInterval { location.timestamp.timeIntervalSince(fix.timestamp) }
        func doubt(_ fix: CLLocation) -> Double { max(location.horizontalAccuracy, 0) + max(fix.horizontalAccuracy, 0) }
        var recent = recent
        let peers = window.filter { $0.timestamp <= recent.timestamp && age($0) <= age(recent) + 0.5 }
        if peers.count >= 3 {
            func rateFrom(_ fix: CLLocation) -> Double { location.distance(from: fix) / age(fix) }
            recent = peers.sorted { rateFrom($0) < rateFrom($1) }[peers.count / 2]
        }
        let recentSeconds = age(recent)
        let recentMoved = location.distance(from: recent)
        let rate: Double
        let from: CLLocation
        if recentMoved > doubt(recent) {
            rate = recentMoved / recentSeconds
            from = recent
        } else {
            // Movement judged from the oldest fix (the longest stretch, so a slow creep on sharp
            // fixes still clears the doubt). The rate from the middle rate of the window's three
            // oldest fixes (any cadence), so one glitched fix at the far end does not set it,
            // but only when that fix is itself clear of the doubt: one from just after a stop
            // would give the car a crawl it does not have.
            let early = window.filter { age($0) >= 1.8 }.prefix(3)
            guard let oldest = early.first else { return nil }
            let moved = location.distance(from: oldest)
            guard moved > doubt(oldest) else { return nil }
            var start = oldest
            if early.count == 3 {
                func rateFrom(_ fix: CLLocation) -> Double { location.distance(from: fix) / age(fix) }
                let middle = early.sorted { rateFrom($0) < rateFrom($1) }[1]
                if location.distance(from: middle) > doubt(middle) { start = middle }
            }
            rate = location.distance(from: start) / age(start)
            // The last two seconds keep half of both rates: from the middle fix, and from the
            // oldest. A car that stopped after the oldest has middle fixes already at the stop,
            // whose tiny rate the wander alone would keep.
            let oldestRate = moved / age(oldest)
            guard recentMoved / recentSeconds >= max(rate, oldestRate) / 2 else { return nil }
            from = start
        }
        let heading = RouteGeometry.bearing(from.coordinate, location.coordinate)
        // With no fix between `recent` and this one (sparse fixes), the stretch is one step,
        // already measured above.
        let latest = window.last(where: { age($0) >= 0.8 && $0.timestamp > recent.timestamp })
        let parts = latest.map { [(recent, $0), ($0, location)] } ?? []
        for (start, end) in parts {
            let seconds = end.timestamp.timeIntervalSince(start.timestamp)
            guard seconds > 0 else { continue }
            let wander = 0.1 * min(max(start.horizontalAccuracy, 0), max(end.horizontalAccuracy, 0))
            if forwardProgress(from: start, to: end, heading: heading) < rate / 4 * seconds - wander { return nil }
        }
        return rate
    }

    /// How far one fix is beyond another along a heading: sideways wander and going back do
    /// not count as progress.
    nonisolated static func forwardProgress(from start: CLLocation, to end: CLLocation, heading: CLLocationDirection) -> Double {
        let moved = end.distance(from: start)
        guard moved > 0 else { return 0 }
        let step = RouteGeometry.bearing(start.coordinate, end.coordinate)
        return moved * cos(RouteGeometry.angle(step, heading) * .pi / 180)
    }

    /// The fix states its own speed and how accurate it is.
    nonisolated static func hasCredibleSpeed(_ location: CLLocation) -> Bool {
        location.speed >= 0 && location.speedAccuracy >= 0 && location.speedAccuracy <= max(3, location.speed)
    }

    /// A course worth scoring candidates by: moving faster than 3 m/s, and stated accurate.
    private func credibleCourse(of location: CLLocation) -> CLLocationDirection? {
        guard (currentSpeed ?? 0) > 3, location.course >= 0, location.course.isFinite,
              !(location.courseAccuracy.isFinite && location.courseAccuracy > 45) else { return nil }
        return location.course
    }

    private func updateTravelCourse(from location: CLLocation) {
        travelCourse = Self.travelCourse(matched: isSnapped ? matchedCourse : nil, fixCourse: location.course,
                                         speed: currentSpeed ?? -1, previous: travelCourse,
                                         courseAccuracy: location.courseAccuracy)
    }

    /// Matches a taken fix onto the route and applies what it says. `rematch`: the fix already
    /// taken, matched again against a new route or new geometry. It is not received again (the
    /// coasting clock keeps its arrival), and what it adds to the recent windows replaces what
    /// it added the first time rather than counting twice.
    private func match(_ location: CLLocation, now: Date, rematch: Bool = false) {
        if !rematch {
            // A run of doubtful fixes ends at a gap in usable fixes, as every run judged here
            // does: one either side of an outage is not two in a row.
            if location.horizontalAccuracy <= Self.poorAccuracy, let last = lastUsableFixAt,
               location.timestamp.timeIntervalSince(last) > Self.threeFixes(cadence: cadence) {
                untrustedStreak = 0
            }
            untrustedStreakBeforeFix = untrustedStreak
        }
        guard let route, !geometry.isEmpty else {
            updateTravelCourse(from: location)
            return
        }
        defer { updateTravelCourse(from: location) }
        let accuracy = max(location.horizontalAccuracy, 0)
        guard location.horizontalAccuracy <= Self.poorAccuracy else {
            // Too vague to place the car on the route or off it: carried along the trusted
            // route instead, and never a reason to reroute.
            if poorFixesSince == nil { poorFixesSince = location.timestamp }
            beyondEntrySince = nil
            divergedSinceEntry = false
            // A jam in the tunnel: vague fixes that sit more than their own doubt behind the
            // dead-reckoned position twice running stop it running on at the entry speed.
            // A re-match of the fix in hand: what it said about the jam and the garage was
            // counted when it came in; only the position (coasting, arrival) is redone.
            let repeated = !rematch && previousVague.map { $0.coordinate.latitude == location.coordinate.latitude && $0.coordinate.longitude == location.coordinate.longitude } ?? false
            if !rematch { previousVague = location }
            let behindBy: Double? = {
                guard hasTrustedFix, coastedSinceFix > 0,
                      let behind = geometry.bestCandidate(for: location.coordinate,
                                                          within: max(0, trustedAlong - coastedSinceFix - accuracy)...trustedAlong)
                else { return nil }
                return trustedAlong - behind.along
            }()
            if rematch {
                // Counted already.
            } else if repeated {
                // The receiver repeating one position: the same coordinate comes from a car
                // stopped in a jam and from a receiver stuck on the tunnel mouth at speed, so it
                // counts only with its own reading of standing still (under 1 m/s), once the
                // estimate is well past it (twice its doubt). Without one it neither brakes nor
                // releases: dead reckoning runs its minute at most.
                if let behindBy, behindBy > 2 * location.horizontalAccuracy,
                   Self.hasCredibleSpeed(location), location.speed < 1 { vagueBehind += 1 }
            } else if let behindBy, behindBy > location.horizontalAccuracy {
                vagueBehind += 1
            } else {
                vagueBehind = 0
                // Released by a fix level with the estimate: runs on again only on a fix's own
                // reading of movement.
                if coastPausedForJam, Self.hasCredibleSpeed(location), location.speed >= 1 { coastPausedForJam = false }
            }
            // The receiver reading movement of its own (Doppler) twice running, whatever the
            // coordinate says (a cached one repeated): traffic is moving again. The brake comes
            // off and dead reckoning resumes from the pause, at the speed read.
            if rematch {
                // Counted already.
            } else if Self.hasCredibleSpeed(location), location.speed >= 1 {
                vagueMoving += 1
                if vagueMoving >= 2 {
                    vagueBehind = 0
                    coastPausedForJam = false
                }
            } else {
                vagueMoving = 0
            }
            coast(at: now, poorFix: true)
            // Arriving in a garage: fixes this vague are all there is. Stopped (by the fix's own
            // speed, which does not depend on its position), or carried right to the end of the
            // route, the ten-second arrival clock starts.
            // Continuous: credible movement (the fix's own speed) clears it again.
            // Only with the car measured near the end (dead reckoning alone never arrives), and
            // stopped: by the fix's own credible speed, or, with fixes that carry none (a
            // garage's Wi-Fi), by ten seconds without any reading of movement.
            if remainingDistance < 30, measuredAlong >= geometry.total - 150 {
                let speed = currentSpeed ?? 0
                if Self.hasCredibleSpeed(location) {
                    if location.speed < 1 {
                        noteStoppedNearEnd(at: location.timestamp)
                    } else {
                        slowNearEndSince = nil
                        slowNearEndLast = nil
                    }
                } else {
                    // No speed reading: stopped only on the evidence of the fixes themselves,
                    // several over ten seconds, none more than half its doubt from the first,
                    // with no gap between them and no reading of movement since the first.
                    // The dwell is the current uninterrupted run: a gap or a move restarts both the
                    // samples and the clock.
                    if let last = garageSamples.last, location.timestamp.timeIntervalSince(last.timestamp) > 5 {
                        garageSamples = []; slowNearEndSince = nil; slowNearEndLast = nil
                    }
                    garageSamples.removeAll { $0.timestamp == location.timestamp }
                    garageSamples.append(location)
                    let first = garageSamples[0]
                    let still = garageSamples.allSatisfy { $0.distance(from: first) <= 0.5 * min($0.horizontalAccuracy, first.horizontalAccuracy) }
                    let movedSince = lastMovementAt.map { $0 > first.timestamp } ?? false
                    if !still || movedSince { garageSamples = [location]; slowNearEndSince = nil; slowNearEndLast = nil }
                    if garageSamples.count >= 3, let start = garageSamples.first?.timestamp {
                        if slowNearEndSince == nil { slowNearEndSince = start }
                        slowNearEndLast = location.timestamp
                    }
                }
            }
            checkArrival(of: route, at: location.timestamp, measuring: false)
            return
        }
        lastReliableFix = location
        // After a long gap with nothing to carry the car along (too slow to dead reckon, or past
        // the minute), it may be anywhere ahead: the whole route is searched, from the prior.
        let gap = lastUsableFixAt.map { location.timestamp.timeIntervalSince($0) > Self.outageSeconds } ?? false
        // A gap of more than three fixes' worth (by the cadence before it) ends the run beyond
        // the entry radius: time without fixes is not time seen off the route.
        if let last = lastUsableFixAt, location.timestamp.timeIntervalSince(last) > Self.threeFixes(cadence: cadence) {
            beyondEntrySince = nil; divergedSinceEntry = false
        }
        let afterPoorStretch = poorFixesSince.map { location.timestamp.timeIntervalSince($0) >= 3 } ?? false
        if gap || afterPoorStretch {
            reacquiredAt = location.timestamp
            snappedAtReacquire = isSnapped
        }
        poorFixesSince = nil
        if !rematch { lastUsableFixReceivedAt = now }
        lastUsableFixAt = location.timestamp
        vagueBehind = 0
        previousVague = nil
        // After the jam brake the first fix is not looked for where the entry speed would put it.
        let speed = coastPausedForJam ? 0 : max(currentSpeed ?? 0, 0)
        coastPausedForJam = false
        let global = needsGlobalScan || !hasTrustedFix || gap || unmatchedSince.map { now.timeIntervalSince($0) > 5 } == true
        let sinceTrusted = trustedAt.map { max(0, location.timestamp.timeIntervalSince($0)) } ?? 0
        var context = RouteGeometry.Context(course: credibleCourse(of: location))
        var window: ClosedRange<Double>?
        if global {
            // The whole route, with where the car should be as a soft prior only: the start of
            // a round trip is also its end. Two-sided once the car has been placed: an earlier
            // pass of the same road, in the same direction, is not where it has got back to.
            context.expected = trustedAlong + speed * sinceTrusted
            if hasTrustedFix { context.reference = trustedAlong - coastedSinceFix }
            context.slack = 300 + accuracy
        } else {
            // From the last trusted position: no further on than the car can have driven, no
            // further back than the fix's doubt (or the dead reckoning it may undo).
            // Speed not known yet (fixes that carry none): as far as a car on a fast road.
            let reach = max(speed, currentSpeed == nil ? 30 : 5) * sinceTrusted * 1.5 + accuracy + 50
            let back = accuracy + 50 + coastedSinceFix
            window = max(0, trustedAlong - back)...min(geometry.total, trustedAlong + reach)
            context.reference = trustedAlong - coastedSinceFix
            context.expected = trustedAlong + speed * sinceTrusted
            context.slack = accuracy + 30
        }
        guard let candidate = geometry.bestCandidate(for: location.coordinate, within: window, context: context) else { return }
        let angle = context.course.map { RouteGeometry.angle($0, candidate.course) }
        let radius = Self.snapRadius(accuracy: accuracy)
        let entering = candidate.offset <= radius && (angle ?? 0) < 45
        let holding = isSnapped && candidate.offset <= radius * 1.5 && (angle ?? 0) < 60
        // Within the snap margin is a reason to draw the car on the line, not to trust the fix:
        // one clear of the route by more than its own doubt plus the margin (a 45 m fix 100 m
        // off, inside the 120 m hold) is evidence of leaving, and the trip does not move on it.
        // Judged over the last few fixes too: vague fixes scatter, and one landing inside the
        // margin out of a run sitting 100 m off is not the car coming back.
        // Over the last three seconds, and only for a fix itself beyond its own doubt: one back
        // on the line after two stray ones is back, not clear.
        let excess = candidate.offset - accuracy
        // Three seconds, or three fixes' worth for sparser fixes (at 2 s, three seconds holds
        // two and the average never counts).
        let span = Self.threeFixes(cadence: cadence)
        recentExcess.removeAll { $0.time == location.timestamp }
        recentExcess.append((location.timestamp, excess))
        recentExcess.removeAll { location.timestamp.timeIntervalSince($0.time) > span }
        let clearOnAverage = excess > 0 && recentExcess.count >= 3
            && recentExcess.map(\.excess).reduce(0, +) / Double(recentExcess.count) > Self.offRouteMargin
        // A turn off the route shows sooner by direction than by distance: beyond the snap hold,
        // facing more than 45 degrees off the route, and getting further off.
        // Getting further off is judged over the last second or more, not fix to fix: at 5 Hz a
        // side street at 8 m/s adds under two metres a fix.
        // From every recent fix, trusted or not (evidence empties on each trusted one).
        recentOffsets.removeAll { $0.time == location.timestamp }
        recentOffsets.append((location.timestamp, candidate.offset, accuracy))
        recentOffsets.removeAll { location.timestamp.timeIntervalSince($0.time) > max(4, span) }
        let windowStart = recentOffsets.last { location.timestamp.timeIntervalSince($0.time) >= 0.8 }
        let divergingOff = windowStart.map { (candidate.offset - $0.offset) / max(location.timestamp.timeIntervalSince($0.time), 0.8) > 1.5 } ?? false
        let turningOff = candidate.offset > radius && (angle ?? 0) > 45 && divergingOff
        let clear = candidate.offset - accuracy > Self.offRouteMargin || clearOnAverage || turningOff
        // Held beyond the entry radius only by hysteresis: fine for drawing the puck, but near a
        // maneuver (a shallow fork onto a collector 30 m off) progress needs more than that. Two
        // seconds of accurate fixes outside the entry radius there, and they stop counting.
        // Around a fork, ramp, keep or gentle exit the snap radius (up to 80 m with vague fixes)
        // is enough to draw the puck but not to trust progress: a collector 30 m off sits inside
        // it. There, progress is trusted only within 20 m; fixes outside that for two seconds
        // stop counting and become evidence of leaving.
        // Only a fork the car has already passed (within 300 m behind), and only while the gap
        // keeps growing: steady GPS drift beside an ordinary step is not a collector.
        // Anchored where a run beside the route began, so the fork stays "near" for the whole run.
        // ...but never more than 400 m past the fork: after that the stricter regime ends.
        // The 400 m is counted from where the run began, not from the fork: on a shallow split
        // the gap may only open 300 m on, and the regime has to last while it does.
        func forkNear(anchor: Double?) -> Bool {
            guard let anchor else { return hasGentleManeuver(between: candidate.along - 300, and: candidate.along) }
            guard candidate.along - anchor <= 400 else { return false }
            return hasGentleManeuver(between: max(anchor - 300, candidate.along - 700), and: candidate.along)
        }
        let nearFork = forkNear(anchor: beyondEntrySince != nil ? min(beyondEntryAlong, candidate.along) : nil)
        let trustRadius = nearFork ? min(radius, 20) : radius
        // Judged on the middle of the last three seconds' offsets: vague fixes scatter across
        // the radius, and one landing inside it is not the car coming back.
        let window3 = recentOffsets.filter { location.timestamp.timeIntervalSince($0.time) <= span }
        let recent = window3.map(\.offset).sorted()
        let typicalOffset = recent.isEmpty ? candidate.offset : recent[recent.count / 2]
        // The doubt of the same three seconds' fixes (the worst of them): accuracy improving
        // leaving an underpass faster than the median offset settles is not a growing gap.
        let windowAccuracy = window3.map(\.accuracy).max() ?? accuracy
        // Back inside only well inside: once beyond, the median must come within three
        // quarters of the radius, so fixes scattering either side of it (a collector just
        // outside, 20 m fixes) do not keep resetting the clock and earning progress between.
        let withinTrust = typicalOffset <= (beyondEntrySince == nil ? trustRadius : trustRadius * 0.75)
        if withinTrust {
            beyondEntrySince = nil
            divergedSinceEntry = false
        } else if beyondEntrySince == nil {
            beyondEntrySince = location.timestamp
            beyondEntryAlong = candidate.along
            // The baseline is the trust radius itself, so the threshold is fixed (a collector
            // settling just past it is not measured against a high first median).
            beyondEntryOffset = min(typicalOffset, trustRadius)
        }
        // Latched once seen, until a fix comes back inside the trust radius: noise of a metre
        // or two around the threshold must not flip it.
        // Grown by more than the fixes' own scatter: the median of the last three seconds at least
        // 8 m (or the fixes' accuracy, if more) past where it first left the trust radius.
        if !withinTrust, typicalOffset >= beyondEntryOffset + max(8, windowAccuracy) || typicalOffset > radius + windowAccuracy {
            divergedSinceEntry = true
        }
        let diverged = divergedSinceEntry
        // Inside the snap hold or beyond it: past a fork, a growing gap is evidence either way.
        let heldOnlyByHysteresis = !withinTrust && diverged
            && (beyondEntrySince.map { location.timestamp.timeIntervalSince($0) >= 2 } ?? false)
            && forkNear(anchor: min(beyondEntryAlong, candidate.along))
        // Past a fork, beyond the 20 m trust radius for two seconds but not (yet) moving away:
        // a collector settled just outside it, or GPS drift beside the main road. Drawn on the
        // line, but the trip does not move on it, and it is not evidence of leaving either;
        // which road it was shows when the gap grows (a collector) or comes back (drift), and
        // the stricter regime ends 400 m past the fork.
        let ambiguousPastFork = !withinTrust && !diverged && nearFork
            && (beyondEntrySince.map { location.timestamp.timeIntervalSince($0) >= 2 } ?? false)
        var trusted = (entering || holding) && !clear && !heldOnlyByHysteresis && !ambiguousPastFork
        // Counted once per fix: a re-match counts the fix in hand from the streak before it.
        if rematch { untrustedStreak = untrustedStreakBeforeFix }
        if trusted {
            evidence = []
            isParallelOffset = false
        } else {
            evidence.removeAll { $0.time == location.timestamp }
            evidence.append(Evidence(time: location.timestamp, offset: candidate.offset, accuracy: accuracy, radius: radius,
                                     along: candidate.along, angle: angle, speed: speed, clear: clear || heldOnlyByHysteresis,
                                     cadence: cadence))
            evidence.removeAll { location.timestamp.timeIntervalSince($0.time) > 20 }
            trusted = judgesParallelOffset()
        }

        if trusted {
            heldOnRouteSince = nil
            heldAnnouncedStep = nil
            heldEndedAtManeuverAt = nil
        }
        if !trusted, let held = heldOnRouteSince {
            // Held after a same-route answer: the puck is drawn on the route, moved on at the
            // car's speed, while the gap holds and the course agrees, for up to a minute and
            // never past the next maneuver (an unverified fork or turn). Progress, steps, speech,
            // stops and lanes stay where they were: route guidance needs fixes that match.
            let steady = candidate.offset <= heldBaseline + max(20, 0.2 * heldBaseline) && (angle ?? 0) < 35
            if steady, location.timestamp.timeIntervalSince(held) <= Self.maximumCoastSeconds, showHeld(at: location.timestamp) {
                untrustedStreak += 1
                offRouteStreak = 0
                return
            }
            // showHeld may already have ended it at the maneuver, keeping the held distance.
            if heldOnRouteSince != nil { endHold() }
        }
        untrustedStreak = trusted ? 0 : untrustedStreak + 1
        if trusted {
            unmatchedSince = nil
            needsGlobalScan = false
            offRouteStreak = 0
            // Never backwards on a wobble; only a provisional position (dead reckoned, or a
            // whole-route guess) may be pulled back by a real fix.
            var along = progressIsProvisional || !hasTrustedFix ? candidate.along : max(candidate.along, trustedAlong)
            var at = location.timestamp
            var adjusted = false
            if coastedSinceFix > 0, let trustedAt, trustedAt > location.timestamp {
                adjusted = true
                // Dead reckoning ran to "now" and this fix, delivered late, describes a moment
                // before that: carried forward to the same moment before comparing, and a small
                // shortfall (under a second and a half of driving) keeps the coasted position
                // rather than stepping the car back.
                along = candidate.along + speed * trustedAt.timeIntervalSince(location.timestamp)
                at = trustedAt
                if along < trustedAlong, trustedAlong - along < speed * 1.5 { along = trustedAlong }
            }
            hasTrustedFix = true
            staleAnswers = 0
            sameAnswers = 0
            measuredAlong = candidate.along
            lastTrustedFixAt = location.timestamp
            coastedSinceFix = 0
            isSnapped = true
            // Carried forward for lateness, the position is an estimate: provisional, and stops
            // are passed only up to where the fix itself puts the car.
            setProgress(along: along, at: at, provisional: global || adjusted, route: route,
                        estimated: adjusted, stopsUpTo: candidate.along)
            return
        }

        // Not trusted: the trip stays where it was.
        if unmatchedSince == nil { unmatchedSince = now }
        // Since the last gap in fixes only, like every run judged here: two doubtful fixes
        // either side of an outage are not a streak.
        offRouteStreak = unbrokenEvidence.reversed().prefix { Self.isSuspect($0) }.count
        let shouldReroute = judgesOffRoute() && !hasAnnouncedArrival && now.timeIntervalSince(lastRerouteRequest) > 15
        if isSnapped, shouldReroute || judgesWrongWay() {
            // Driving back along the route's own road: off the route, though on its line.
            isSnapped = false
        }
        if isSnapped {
            let wide = unbrokenEvidence.reversed().prefix { $0.offset > $0.radius * 1.5 }
            if wide.count >= 2, let newest = wide.first, let oldest = wide.last,
               newest.time.timeIntervalSince(oldest.time) >= 3 {
                isSnapped = false
            }
        }
        if isSnapped, let position = geometry.position(atAlong: min(max(candidate.along, trustedAlong),
                                                                    trustedAlong + max(speed, 5) * sinceTrusted + 30)) {
            // Still drawn on the line (within the release margin): where the fix projects onto
            // it, never behind the trip's position.
            displayAlong = min(max(candidate.along, trustedAlong), trustedAlong + max(speed, 5) * sinceTrusted + 30)
            matchedCoordinate = position.point.coordinate
            matchedCourse = position.course
            estimateTimestamp = location.timestamp
            redrawIfMoved(to: position.point, newPoint: false)
        } else if !isSnapped {
            matchedCoordinate = nil
            matchedCourse = nil
            estimateTimestamp = location.timestamp
        }
        // Follow the displayed puck, without committing trip progress or speech.
        // A noisy fix can be suspect for several seconds before the puck unsnaps.
        if isDrivingTrip, heldEndedAtManeuverAt == nil, let next = alongOfStep(currentStepIndex + 1) {
            if isSnapped {
                distanceToNextManeuver = max(0, next - displayAlong)
            } else if offRouteStreak >= 2, let junction = geometry.position(atAlong: next)?.point.coordinate {
                distanceToNextManeuver = location.distance(from: CLLocation(latitude: junction.latitude, longitude: junction.longitude))
            }
        }
        guard shouldReroute else { return }
        lastRerouteRequest = now
        offRouteRerouteCount += 1
        updateTravelCourse(from: location)
        SpeedLimitService.diag("reroute request off=\(Int(candidate.offset)) acc=\(Int(accuracy)) angle=\(angle.map { String(Int($0)) } ?? "-") streak=\(offRouteStreak)")
        rerouter.request(.offRoute, keepIfUnchanged: true)
    }

    /// Fixes beside the route that keep pace with it: as far along as the car's speed says, a
    /// steady distance off (not growing), facing the way the route runs. The car is on the
    /// route and GPS is off to one side; it stays there until the offset grows or the course
    /// parts from the route's.
    private func judgesParallelOffset() -> Bool {
        guard let last = evidence.last, last.offset <= 400 else {
            isParallelOffset = false
            return false
        }
        if isParallelOffset {
            // Held only while every sign still agrees: the gap steady, the course the route's,
            // and, over the last few seconds, progress along the route keeping pace with the
            // car. A parallel road that bends away or slows at its own junction fails one of
            // them, and the fixes go back to being evidence of leaving.
            let recent = evidence.filter { last.time.timeIntervalSince($0.time) <= 4 }
            // A large offset is held three minutes at most without a fresh outage to explain it.
            let explained = Self.offRouteMargin + last.accuracy
            let large = parallelBaseline > explained
            let expired = large && (parallelSince.map { last.time.timeIntervalSince($0) > 180 } ?? false)
                && (reacquiredAt.map { last.time.timeIntervalSince($0) > 180 } ?? true)
            // Taken up from a snapped car, the gap may never grow past what accuracy explains:
            // creeping out from there is a road leaving the route.
            let outgrown = !parallelFromReacquire && last.offset > explained
            // Slow or stopped (no credible course), the offset simply holds: it ends on growth, a
            // course parting from the route's, or progress no longer keeping pace.
            if !expired, !outgrown, last.offset - parallelBaseline <= max(20, 0.2 * parallelBaseline), (last.angle ?? 0) < 35,
               Self.keepsPace(recent) != false {
                return true
            }
            isParallelOffset = false
            SpeedLimitService.diag("nav parallel offset ended off=\(Int(last.offset))")
            return false
        }
        // Taken up only on fixes since the last gap: two seconds either side of an outage is
        // not two seconds seen keeping pace beside the route.
        let run = Array(unbrokenEvidence)
        guard let first = run.first else { return false }
        let span = last.time.timeIntervalSince(first.time)
        guard run.count >= 2, span >= 2,
              run.allSatisfy({ $0.speed > 3 && ($0.angle ?? 90) < 30 }) else { return false }
        let growth = last.offset - first.offset
        guard Self.keepsPace(run) == true,
              abs(growth) <= max(15, 0.15 * first.offset), abs(growth) / span < 2 else { return false }
        // Small, from a snapped car: GPS wandering a lane or two off. Large (beyond what the
        // fixes' own accuracy explains): only as a sudden step in the first seconds back after
        // an outage, with the car on the route going in, which is GPS bias (a bridge's other
        // deck). One that builds up from a good snap is a frontage road or a collector lane.
        let explained = Self.offRouteMargin + first.accuracy
        if first.offset <= explained {
            guard isSnapped || snappedAtReacquire else { return false }
        } else {
            guard let reacquiredAt, snappedAtReacquire, first.time.timeIntervalSince(reacquiredAt) <= 5 else { return false }
        }
        // Not while the trip is waiting on, or has just failed, a reroute: the car looked off.
        if rerouter.isRunning || (offRouteRerouteCount > 0 && last.time.timeIntervalSince(lastRerouteRequest) < 60) { return false }
        // Never taken up near a fork, ramp or gentle exit, or with one passed since the car was
        // last measured on the route (a gap in fixes over an exit): there, a road running
        // alongside is exactly what a missed turn looks like.
        if besideAManeuver(first, last) { return false }
        // Nor where the gap began at a plain turn: a steady gap from the corner on is the street
        // beside it (the missed turn), not drift. Drift on the approach, or a bias that appears
        // well after a turn made as routed, still counts as an offset.
        if gapBeganAtATurn(first.along) { return false }
        isParallelOffset = true
        parallelFromReacquire = first.offset > explained
        parallelSince = last.time
        parallelBaseline = run.map(\.offset).max() ?? last.offset
        SpeedLimitService.diag("nav parallel offset off=\(Int(parallelBaseline))")
        return true
    }

    /// Whether progress along the route over these fixes matches the car's speed: true, false,
    /// or nil when they span too little time to say.
    private static func keepsPace(_ fixes: [Evidence]) -> Bool? {
        guard fixes.count >= 2, let first = fixes.first, let last = fixes.last else { return nil }
        let span = last.time.timeIntervalSince(first.time)
        guard span >= 2 else { return nil }
        let pace = fixes.map(\.speed).reduce(0, +) / Double(fixes.count)
        let progressed = last.along - first.along
        let expected = pace * span
        // Barely moving: nothing to judge pace by.
        guard expected >= 5 else { return nil }
        return progressed > 0 && abs(progressed - expected) <= max(15, 0.35 * expected)
    }

    /// Beside a fork, ramp, keep or gentle exit (or one passed since the car was last measured
    /// on the route). 400 m back: a collector leaving at a few degrees is only clearly apart from
    /// the route some 200-300 m past the fork. A plain turn is not counted: missing one shows as
    /// a course crossing the route or a gap growing from the corner, and a steady gap beside it
    /// (a canyon's correlated drift on the approach) is not evidence of leaving.
    private func besideAManeuver(_ first: Evidence, _ last: Evidence) -> Bool {
        // 400 m back: a collector leaving at a few degrees is only clearly apart from the route
        // some 200-300 m past the fork.
        // Or a run that began within 300 m of a fork with its gap still growing (a shallow
        // split only clearly apart further on than that).
        // Named forks, ramps, keeps and slight exits, or an unnamed bend of 8-45 degrees: a plain
        // turn is not counted (see above).
        hasGentleManeuver(between: min(first.along - 400, measuredAlong) - 1, and: last.along + 50)
            || (beyondEntrySince != nil && divergedSinceEntry && last.along - beyondEntryAlong <= 400
                && hasGentleManeuver(between: beyondEntryAlong - 301, and: last.along + 50))
    }

    /// A fork, ramp, keep or gentle exit is made between these two distances: where a road
    /// leaving at a shallow angle (a collector) looks like the route for a while. Plain turns
    /// are caught by direction instead.
    private func hasGentleManeuver(between from: Double, and to: Double) -> Bool {
        guard let route else { return false }
        return stepIndices.indices.dropFirst().contains { i in
            let index = stepIndices[i]
            guard geometry.along.indices.contains(index), geometry.along[index] >= from, geometry.along[index] <= to,
                  route.steps.indices.contains(i - 1) else { return false }
            let maneuver = route.steps[i - 1].maneuver ?? ""
            if ["FORK", "RAMP", "KEEP", "SLIGHT", "MERGE"].contains(where: { maneuver.contains($0) }) { return true }
            // No maneuver named (MapKit names nothing under 15 degrees): a fork only if the
            // route itself bends there by 8 to 45 degrees.
            guard maneuver.isEmpty, let before = geometry.position(atAlong: geometry.along[index] - 30),
                  let after = geometry.position(atAlong: geometry.along[index] + 30) else { return false }
            return (8...45).contains(RouteGeometry.angle(before.course, after.course))
        }
    }

    /// A step begins (a maneuver is made) between these two distances along the route.
    private func hasManeuver(between from: Double, and to: Double) -> Bool {
        stepIndices.dropFirst().contains { index in
            geometry.along.indices.contains(index) && geometry.along[index] >= from && geometry.along[index] <= to
        }
    }

    /// A fix that says the car may be off the route: clear of it by more than its own doubt
    /// plus the margin, or moving against it.
    private static func isSuspect(_ fix: Evidence) -> Bool {
        fix.clear || (fix.speed > 3 && (fix.angle ?? 0) > 120)
    }

    /// Three fixes over three seconds moving against the route, at speed, going back along it:
    /// a U-turn on the route's own road, which no distance from the line will ever show.
    /// Since the last gap in fixes: two fixes, an outage and one more are not three seconds.
    private func judgesWrongWay() -> Bool {
        let against = unbrokenEvidence.reversed().prefix { $0.speed > 3 && ($0.angle ?? 0) > 120 }
        guard against.count >= 3, let newest = against.first, let oldest = against.last,
              newest.time.timeIntervalSince(oldest.time) >= 3 else { return false }
        return newest.along <= oldest.along + 5
    }

    /// Off the route on evidence: at least three fixes over three seconds, each clear of the
    /// route by more than its own doubt plus `offRouteMargin`, and the car either heading
    /// another way, getting further off, or no longer moving along the route as it drives.
    private func judgesOffRoute() -> Bool {
        if judgesWrongWay() || settledBesideAManeuver() { return true }
        // Since the last gap in fixes only: time without fixes is not time seen off the route.
        let suspect = unbrokenEvidence.reversed().prefix { $0.clear }
        guard suspect.count >= 3, let newest = suspect.first, let oldest = suspect.last else { return false }
        let span = newest.time.timeIntervalSince(oldest.time)
        let growing = newest.offset - oldest.offset > 15
        // Straight on where the route turns: the nearest point stays the corner (so the angle
        // says nothing) while the gap grows. With the maneuver at or behind where the fixes
        // match (never one still ahead), and their match stalled at it while the car drives on
        // (drift on the approach keeps the route's pace), a gap growing over two seconds is
        // enough: in a city grid a third second is the next block.
        let stalledAtCorner = newest.along - oldest.along < 0.3 * newest.speed * span
        let pastTurn = growing && span >= 2 && newest.speed > 3 && stalledAtCorner
            && hasManeuver(between: newest.along - 80, and: newest.along + 1)
        if pastTurn { return true }
        guard span >= 3 else { return false }
        let crossing = (newest.angle ?? 0) > 35
        let stalled = newest.speed > 3 && (newest.along - oldest.along) < 0.3 * newest.speed * span
        // A steady gap that would pass for a parallel offset, but beside a fork, ramp or gentle
        // exit (or one passed during a gap): the car took the other road.
        let besideTurn = newest.speed > 3 && besideAManeuver(oldest, newest)
        // Clear of the route for six seconds while moving and not accepted as a parallel offset
        // (which is the one test for "on the route, GPS beside it"): a road beside the route,
        // or no course to tell. Leaving.
        let refused = newest.speed > 3 && span >= 6 && !isParallelOffset
        return crossing || growing || stalled || besideTurn || refused
    }

    /// The latest run of evidence with no gap in fixes, oldest first: time without fixes is not
    /// time seen off the route (or beside it). Each gap judged against the cadence recorded with
    /// the fix that ended it, so it breaks the run on every later fix too, not only the first.
    private var unbrokenEvidence: ArraySlice<Evidence> {
        var start = evidence.endIndex
        while start > evidence.startIndex {
            if start < evidence.endIndex {
                let later = evidence[start]
                if later.time.timeIntervalSince(evidence[start - 1].time) > Self.threeFixes(cadence: later.cadence) { break }
            }
            start -= 1
        }
        return evidence[start...]
    }

    /// A missed turn onto a street just beside the route (40 m off with 5 m fixes): outside the
    /// snap hold, but short of `offRouteMargin` past the fixes' doubt, so never "clear". Beside a
    /// maneuver a parallel GPS offset is ruled out, so six seconds of accurate fixes outside the
    /// hold (each beyond its radius by more than its own doubt) while moving is leaving.
    private func settledBesideAManeuver() -> Bool {
        guard !isParallelOffset else { return false }
        let outside = unbrokenEvidence.reversed().prefix { fix in
            fix.offset > 1.5 * fix.radius && fix.offset - fix.accuracy > fix.radius
        }
        // And not coming back toward the route (GPS drift settling back onto it).
        guard outside.count >= 3, let newest = outside.first, let oldest = outside.last,
              newest.time.timeIntervalSince(oldest.time) >= 6, newest.speed > 3 else { return false }
        // Judged over the latest six seconds: one high early fix must not hold off a settled gap.
        guard let windowStart = outside.first(where: { newest.time.timeIntervalSince($0.time) >= 6 }),
              newest.offset >= windowStart.offset - 3 else { return false }
        // Forks, ramps and gentle exits within 400 m back (`besideAManeuver`); a plain turn only
        // where the gap began, the missed turn itself. A plain turn further back, made as routed,
        // with a canyon bias appearing after it, is not leaving.
        return besideAManeuver(oldest, newest) || gapBeganAtATurn(oldest.along)
    }

    /// A plain turn right where a gap from the route began: the car went straight on at the
    /// corner. Anchored at the last on-route measurement (`measuredAlong`, which only snapped
    /// fixes move) as well as the gap's own start: one fix dipping back inside the hold restarts
    /// the run past the corner, and the turn must still count. The anchor reaches back at most
    /// 60 m before the gap, so a `measuredAlong` left behind by coasting can't widen the window.
    /// From 30 m before the anchor (the first fix to leave lands up to a fix's travel past the
    /// corner: 1 Hz at city speed) to 10 m past the gap's start (a gap that opened on the
    /// approach is drift). A turn more than 30 m behind the last on-route fix was made as routed,
    /// and a bias after it is not it.
    private func gapBeganAtATurn(_ gapStart: Double) -> Bool {
        hasManeuver(between: max(min(gapStart, measuredAlong), gapStart - 60) - 30, and: gapStart + 10)
    }

    /// Dead reckoning: with the car on the route and no usable fix for a moment (a tunnel, an
    /// outage, fixes too vague to use), it is carried along the route at its last speed for up
    /// to a minute, so the distance to the next turn keeps counting down. The first good fix
    /// after corrects it either way.
    func coast(at now: Date, poorFix: Bool = false) {
        defer { if let route { checkArrival(of: route, at: now, measuring: false) } }
        releaseHeldBanner(at: now)
        // Held after a same-route answer: only the puck moves, as with fixes; the trip waits
        // for a fix that matches on its own.
        if let held = heldOnRouteSince {
            if now.timeIntervalSince(held) > Self.maximumCoastSeconds {
                endHold()
                for handler in estimateHandlers.values { handler() }
            } else if quietEnough(now: now, poorFix: poorFix) {
                showHeld(at: now)
                // Both screens move with it (the car's turn card included), or learn it ended.
                for handler in estimateHandlers.values { handler() }
            }
            return
        }
        // A usable fix may leave the car's branch uncertain without counting as off-route.
        // Silence after that fix cannot turn it into measured progress.
        guard let route, !geometry.isEmpty, hasTrustedFix, isSnapped, untrustedStreak == 0,
              offRouteStreak == 0, !hasAnnouncedArrival,
              route.transitSteps.isEmpty, !isWalking,
              let trustedAt, let lastTrustedFixAt else { return }
        // Quiet by this clock since the last usable fix was received, against twice the usual
        // gap: fixes delivered a little late, or a little irregularly, are not an outage.
        guard quietEnough(now: now, poorFix: poorFix) else { return }
        // A jam in a tunnel (vague fixes well behind the estimate twice running): no coasting
        // from the fix handler or the timer until a usable fix.
        guard vagueBehind < 2 else {
            // Paused: resuming later counts only the time after the pause, and a late first fix
            // after the jam is not pushed on at the speed the car had going in.
            self.trustedAt = now
            // The entry speed is let go: a stopped car must not show it, nor run on at it (or
            // a decayed share of it) once the pause ends. Speed comes back from a reading of
            // its own or measured movement.
            if !coastPausedForJam { currentSpeed = nil }
            coastPausedForJam = true
            // The car may be anywhere ahead when the jam clears: the first usable fix searches the
            // whole route (from this position as a prior), not a window sized for a stopped car.
            needsGlobalScan = true
            return
        }
        guard !coastPausedForJam else {
            self.trustedAt = now
            return
        }
        guard now.timeIntervalSince(lastTrustedFixAt) <= Self.maximumCoastSeconds else { return }
        guard let speed = currentSpeed, speed >= 1 else { return }
        let seconds = now.timeIntervalSince(trustedAt)
        guard seconds > 0 else { return }
        let ahead = min(speed * seconds, geometry.total - trustedAlong)
        guard ahead > 0.05 else { return }
        coastedSinceFix += ahead
        setProgress(along: trustedAlong + ahead, at: now, provisional: true, route: route, estimated: true)
        for handler in estimateHandlers.values { handler() }
    }

    /// Quiet by this clock since the last usable fix was received, against twice the usual gap:
    /// fixes delivered a little late, or a little irregularly, are not an outage.
    private func quietEnough(now: Date, poorFix: Bool) -> Bool {
        guard !poorFix else { return true }
        guard let since = lastUsableFixReceivedAt ?? lastTrustedFixAt else { return false }
        return now.timeIntervalSince(since) >= max(Self.coastAfterSeconds, 2 * fixInterval)
    }

    /// Moves the trip to a trusted position: progress, what is left, stops passed, the steps,
    /// and arrival.
    private func setProgress(along metres: Double, at time: Date, provisional: Bool, route: RouteOption, estimated: Bool = false,
                             stopsUpTo measured: Double? = nil) {
        let along = min(max(metres, 0), geometry.total)
        guard let position = geometry.position(atAlong: along) else { return }
        let previous = trustedAlong
        trustedAlong = along
        displayAlong = along
        trustedAt = time
        progressIsProvisional = provisional
        estimateTimestamp = time
        let index = position.t >= 1 ? min(position.segment + 1, geometry.points.count - 1) : position.segment
        let movedToNewPoint = index != progressIndex
        progressIndex = index
        // A stop counts as passed only on a measured position: dead reckoning that ran on
        // while the car sat in tunnel traffic must not drop a stop it never reached.
        if !estimated {
            markPassedStops(of: route, upTo: index)
        } else if let measured {
            markPassedStops(of: route, upTo: geometry.index(atAlong: measured))
        }
        // The steps (and what is said) go by where a fix measured the car when the position
        // was carried forward for lateness: a turn is not passed on an estimate.
        let decisionMetresLeft = measured.map { max(0, geometry.total - min(max($0, 0), geometry.total)) }
        remainingDistance = max(0, geometry.total - along)
        remainingTime = estimatedRemainingTime(metresLeft: remainingDistance, of: route)
        matchedCoordinate = position.point.coordinate
        matchedCourse = position.course
        if along < previous - 1 { rollBackSteps(to: along) }
        // A fix that measured the car short of a turn dead reckoning had already passed: the
        // turn goes back on the banner, whatever the carried-forward position says.
        // Only for a carried-forward estimate: on an ordinary trusted fix steps follow the same
        // never-backwards-on-a-wobble rule as the position (a fix lagging at a light used to roll
        // the step back and say the turn again).
        if estimated, let measured { rollBackSteps(to: measured) }
        redrawIfMoved(to: position.point, newPoint: movedToNewPoint)
        advanceSteps(of: route, metresLeft: estimated ? (decisionMetresLeft ?? remainingDistance) : remainingDistance)
        checkArrival(of: route, at: time, measuring: !estimated)
    }

    /// Redraw when progress reached a new polyline point, or when the exact cut point has moved
    /// far enough to see. Rebuilding copies the route's coordinates, so it isn't something to do
    /// on every fix just to move the split a metre.
    private func redrawIfMoved(to point: MKMapPoint, newPoint: Bool) {
        let movedFarEnough = lastDrawPoint.map { $0.distance(to: point) > 20 } ?? true
        if newPoint || movedFarEnough {
            lastDrawPoint = point
            rebuildDrawableSegments()
        }
    }

    /// A stopped reading near the end: the dwell is the current run, so a stop, twelve seconds
    /// of silence and another stop is not ten seconds stopped. (Garage fixes come every few
    /// seconds; a gap as long as the dwell itself restarts it.)
    private func noteStoppedNearEnd(at time: Date) {
        if let last = slowNearEndLast, time.timeIntervalSince(last) > 10 { slowNearEndSince = nil }
        if slowNearEndSince == nil { slowNearEndSince = time }
        slowNearEndLast = time
    }

    private func checkArrival(of route: RouteOption, at time: Date, measuring: Bool) {
        if measuring {
            if remainingDistance < 30, (currentSpeed ?? 0) < 1 {
                noteStoppedNearEnd(at: time)
            } else {
                slowNearEndSince = nil
                slowNearEndLast = nil
            }
        }
        guard hasArrived, !hasAnnouncedArrival else { return }
        // Parking before a corner or losing GPS inside a garage can leave the
        // turn unconfirmed forever. Show the final instruction before announcing
        // arrival without inventing measured progress or speaking another turn.
        if pendingDrivingCorner != nil {
            // Some providers append a zero-length arrival marker at the endpoint.
            // Keep the instruction for the road leading to it on screen.
            while let start = alongOfStep(currentStepIndex + 1), start < geometry.total {
                currentStepIndex += 1
            }
            // Subsequent fixes may still advance to that marker after arrival.
            announcedImmediateForStep = currentStepIndex
            announcedUpcomingForStep = currentStepIndex
            distanceToNextManeuver = distanceAlongRoute(from: remainingDistance, toStepAt: currentStepIndex + 1)
        }
        if self === Self.shared { LiveETA.shared.stop() }
        hasAnnouncedArrival = true
        // Arrived: a stop still waiting for a route will not get one. Said, so the driver
        // knows it was not added.
        let dropped = pendingStops
        rollBack(stops: dropped)
        // Before the announcement, so anything the arrival sets off already sees the trip.
        history?.record(session: historySession, name: destinationName, destination: destinationCoordinate,
                        stops: passedStops + intermediateStops, mode: travelMode)
        if !dropped.isEmpty { rerouter.reportStopsNotAdded(dropped.count) }
        onAnnouncement?("You have arrived at \(destinationName.isEmpty ? "your destination" : destinationName)")
    }

    /// A real fix pulled a dead-reckoned position back past the start of the step it had moved
    /// on to (the car slowed in the tunnel): the banner goes back to the turn still ahead, and
    /// that turn will be said again when it is reached.
    private func rollBackSteps(to along: Double) {
        // The same 15 m the step advances at, so a fix just short of a turn dead reckoning
        // passed always brings the turn back. Said again only if the car was set back a long
        // way (the instruction then came early, in a tunnel); a few metres is no reason to
        // repeat it.
        while currentStepIndex > 0, let start = alongOfStep(currentStepIndex), along <= start - 15 {
            currentStepIndex -= 1
            if start - along > 100 { announcedImmediateForStep = min(announcedImmediateForStep, currentStepIndex - 1) }
        }
    }

    private func alongOfStep(_ index: Int) -> Double? {
        guard stepIndices.indices.contains(index), geometry.along.indices.contains(stepIndices[index]) else { return nil }
        return geometry.along[stepIndices[index]]
    }

    /// Arrival and step advancement must agree about a corner inside the arrival radius.
    private var pendingDrivingCorner: (along: Double, course: Double)? {
        guard isDrivingTrip, let turn = alongOfStep(currentStepIndex + 1),
              turn + 1 < geometry.total,
              let incoming = geometry.position(atAlong: max(0, turn - 6)),
              let outgoing = geometry.position(atAlong: min(geometry.total, turn + 6)),
              RouteGeometry.angle(incoming.course, outgoing.course) >= 30 else { return nil }
        return (turn, outgoing.course)
    }

    /// Moves the banner on past every maneuver already reached (several, after a gap in fixes),
    /// and speaks the pre-announcement on the way in. A maneuver more than 30 m behind by the
    /// time it is noticed is not said: it has been made. Distances here are along the road.
    private func advanceSteps(of route: RouteOption, metresLeft: Double) {
        let initialStep = currentStepIndex
        // Reaching the maneuver point clamps the along-route distance to zero, so passing it
        // between fixes still advances rather than skipping the step.
        while route.steps.indices.contains(currentStepIndex + 1),
              let toNext = signedDistanceAlongRoute(from: metresLeft, toStepAt: currentStepIndex + 1), toNext < 15 {
            // A short final leg can fall entirely inside the arrival radius.
            // Give its instruction a fix on screen unless we already passed it.
            if isDrivingTrip, currentStepIndex > initialStep, toNext > 0 { break }
            // Said before advancing: this is the turn being made right now, which is the step
            // being left, not the one being joined.
            if announcedImmediateForStep != currentStepIndex {
                announcedImmediateForStep = currentStepIndex
                if toNext > -30, !muteStepSpeech { onAnnouncement?(route.steps[currentStepIndex].instruction) }
            }
            // Keep the approach announcement, but a corner needs measured progress
            // on the outgoing leg. A straight-through miss projects onto the vertex.
            if let (turn, outgoingCourse) = pendingDrivingCorner {
                let progress = measuredAlong - turn
                let aligned = lastReliableFix.map { $0.course >= 0 && $0.speed > 2 &&
                    RouteGeometry.angle($0.course, outgoingCourse) < 25 } ?? false
                guard progress >= min(8, (geometry.total - turn) / 2) || (progress >= 0 && aligned) else { break }
            }
            currentStepIndex += 1
        }
        guard route.steps.indices.contains(currentStepIndex + 1),
              let toNext = distanceAlongRoute(from: metresLeft, toStepAt: currentStepIndex + 1) else {
            distanceToNextManeuver = nil
            return
        }
        distanceToNextManeuver = toNext

        // "In 500 feet, turn right onto…" while still on the current step.
        //
        // The instruction spoken here is the *current* step's, not the next one's. A step's
        // instruction describes the maneuver at the end of that step — the junction this distance
        // is counting down to — so pairing the countdown with the next step's wording named the
        // turn after the one being approached, out loud and on the banner.
        let announcementDistance = isWalking ? 40.0 : max(150, min(800, (currentSpeed ?? 0) * 20))
        if toNext < announcementDistance, announcedUpcomingForStep != currentStepIndex {
            announcedUpcomingForStep = currentStepIndex
            let distanceText = Units.spokenDistance(meters: toNext)
            if !muteStepSpeech { onAnnouncement?("In \(distanceText), \(route.steps[currentStepIndex].instruction)") }
        }
    }

    /// Metres along the route from the rider's matched position to where a step begins.
    private func distanceAlongRoute(from metresLeft: Double, toStepAt index: Int) -> Double? {
        signedDistanceAlongRoute(from: metresLeft, toStepAt: index).map { max(0, $0) }
    }

    /// The same, negative once the step's start is behind.
    private func signedDistanceAlongRoute(from metresLeft: Double, toStepAt index: Int) -> Double? {
        guard stepIndices.indices.contains(index) else { return nil }
        let point = stepIndices[index]
        guard geometry.along.indices.contains(point) else { return nil }
        return metresLeft - metresRemaining(at: point)
    }

    /// How long is left. A drive scales its own estimate by how much road is left, which is fair
    /// when the whole trip moves at road speed. A transit trip doesn't work that way — see
    /// `TransitSegment.seconds` — so it adds up the legs instead when the provider gave their
    /// durations.
    private func estimatedRemainingTime(metresLeft: Double, of route: RouteOption) -> TimeInterval {
        if let byLeg = transitRemainingTime(metresLeft: metresLeft, of: route) { return byLeg }
        guard route.distanceMeters > 0 else { return remainingTime }
        return route.travelTime * (metresLeft / route.distanceMeters)
    }

    /// The legs still ahead at their own durations, plus whatever's left of the one you're on.
    /// nil when this isn't a transit trip or the provider didn't time every leg — a partial sum
    /// would read as a confident number built out of a hole.
    private func transitRemainingTime(metresLeft: Double, of route: RouteOption) -> TimeInterval? {
        let segments = route.transitSegments
        guard !segments.isEmpty, segments.allSatisfy({ $0.seconds != nil }) else { return nil }

        var total: TimeInterval = 0
        for segment in segments {
            guard let seconds = segment.seconds else { return nil }
            let first = segment.range.lowerBound
            let last = max(first, segment.range.upperBound - 1)
            guard geometry.along.indices.contains(first), geometry.along.indices.contains(last) else {
                return nil
            }
            let atStart = metresRemaining(at: first)
            let atEnd = metresRemaining(at: last)
            if metresLeft <= atEnd { continue }          // leg is entirely behind you
            if metresLeft >= atStart { total += seconds; continue }  // not started yet
            let span = atStart - atEnd
            total += span > 0 ? seconds * ((metresLeft - atEnd) / span) : seconds
        }
        return total
    }

    /// Projects the route once and precomputes the distance-to-end table.
    private func cacheGeometry(of route: RouteOption) {
        geometry = RouteGeometry(route.coordinates)
        geometryRevision += 1
        cacheRideTimes(of: route)
        guard mapPoints.count > 1 else {
            stepIndices = []
            return
        }
        cacheStepIndices(of: route)
        cacheRideStops(of: route)
    }

    /// Parses each ride's scheduled times once, for the timetable placement and exit warning.
    private func cacheRideTimes(of route: RouteOption) {
        func date(_ raw: String?) -> Date? {
            raw.flatMap { Formatters.iso8601.date(from: $0) ?? Formatters.iso8601FractionalSeconds.date(from: $0) }
        }
        rideTimes = [:]
        for (index, ride) in route.transitSteps.enumerated() {
            rideTimes[index] = (date(ride.departureISO), date(ride.arrivalISO))
        }
        timetablePlacement = nil
    }

    /// Pins each station of each ride to its point on the route.
    ///
    /// Google's transit response only names where you get on and where you get off — the stops
    /// in between come from the bundled MTA stop sequences, the same data the itinerary sheet
    /// lists. Rides the bundle can't resolve (a bus line it doesn't cover, an unfamiliar station
    /// spelling) contribute nothing rather than a guess, which is why `nextStopName` is optional
    /// rather than falling back to something plausible-sounding.
    private func cacheRideStops(of route: RouteOption) {
        rideStops = [:]
        for segment in route.transitSegments {
            guard let rideIndex = segment.rideIndex,
                  route.transitSteps.indices.contains(rideIndex) else { continue }
            let ride = route.transitSteps[rideIndex]
            guard ride.usesMTAData, let stops = MTASubwayData.intermediateStops(
                line: ride.displayLine,
                from: ride.departureStop,
                to: ride.arrivalStop
            ) else { continue }

            // Missing or collapsed stations can make an earlier stop look like the exit.
            // Only count a complete ordered sequence consistent with the provider. An express
            // ride skips stations the line's stop list has, so its counts differ and it gets no
            // stop count and no "Get off next": only the timetable's estimated exit, underground.
            guard ride.numStops == nil || ride.numStops == stops.count else { continue }
            var matched: [RideStop] = []
            for stop in stops {
                guard let index = nearestIndex(to: stop.stop.coordinate, within: segment.range),
                      index > (matched.last?.index ?? -1) else { break }
                matched.append(RideStop(name: ride.stopName(stop.stop.name), index: index))
            }
            if matched.count == stops.count { rideStops[rideIndex] = matched }
        }
    }

    /// Nearest route point to a coordinate, searched only inside one leg — a station name can
    /// repeat along a line, and the transfer point of an out-and-back trip is genuinely near
    /// two different parts of the route.
    private func nearestIndex(to coordinate: CLLocationCoordinate2D, within range: Range<Int>) -> Int? {
        let clamped = max(0, range.lowerBound)..<min(mapPoints.count, range.upperBound)
        guard !clamped.isEmpty else { return nil }
        let target = MKMapPoint(coordinate)
        var best = clamped.lowerBound
        var bestDistance = Double.greatestFiniteMagnitude
        for i in clamped {
            let d = target.distance(to: mapPoints[i])
            if d < bestDistance {
                bestDistance = d
                best = i
            }
        }
        // A station that isn't actually near this leg's geometry isn't on this leg.
        return bestDistance < 400 ? best : nil
    }

    /// Pins each maneuver to the point on the route where it actually happens.
    ///
    /// Steps arrive in order, so the search for one starts where the last one landed. Providers
    /// that don't hand back per-step geometry fall back to the proportional guess this whole
    /// thing used to do for every step — wrong, but no more wrong than it already was, and only
    /// for those steps.
    private func cacheStepIndices(of route: RouteOption) {
        stepIndices = []
        guard !route.steps.isEmpty else { return }
        // Known exactly when the line was replaced: taken as they are, so a step on the way back
        // along the same road is not found at the way out.
        if let known = route.stepVertexIndices, known.count == route.steps.count,
           known.allSatisfy({ mapPoints.indices.contains($0) }), zip(known, known.dropFirst()).allSatisfy({ $0 <= $1 }) {
            stepIndices = known
            return
        }
        stepIndices.reserveCapacity(route.steps.count)

        var searchFrom = 0
        for (n, step) in route.steps.enumerated() {
            guard let start = step.startCoordinate else {
                let per = max(1, mapPoints.count / route.steps.count)
                stepIndices.append(min(mapPoints.count - 1, n * per))
                continue
            }
            let target = MKMapPoint(start)
            var best = searchFrom
            var bestDistance = Double.greatestFiniteMagnitude
            for i in searchFrom..<mapPoints.count {
                let d = target.distance(to: mapPoints[i])
                if d < bestDistance {
                    bestDistance = d
                    best = i
                }
            }
            stepIndices.append(best)
            searchFrom = best
        }
    }

    /// Rebuilds what the map draws for the current progress. Drives are one blue line split in
    /// two; transit trips keep each leg's own colour so a transfer reads as a colour change.
    private func rebuildDrawableSegments() {
        guard let route else {
            drawableSegments = []
            return
        }
        // The live line draws this trip, and the map ignores these pieces: building them copied
        // the whole route (driven and ahead) every 20 m for nothing.
        guard !drawsLiveRouteLine else {
            if !drawableSegments.isEmpty { drawableSegments = [] }
            return
        }

        guard !route.transitSegments.isEmpty else {
            let driveStyle = StrokeStyle(
                lineWidth: isWalking ? 3 : 8, lineCap: .round, lineJoin: .round,
                dash: isWalking ? [1, 12] : []
            )
            var pieces: [DrawableRouteSegment] = []
            var traveled = traveledCoordinates
            var remaining = remainingCoordinates
            // Cut the line where the car actually is rather than at the nearest polyline point.
            // On a highway those sit a quarter mile apart, so the bright "road ahead" used to
            // start well behind or ahead of the puck.
            if let cut = matchedCoordinate, !remaining.isEmpty {
                traveled.append(cut)
                remaining[0] = cut
            }
            if traveled.count > 1 {
                pieces.append(.init(id: "traveled", coordinates: traveled, color: .blue, strokeStyle: driveStyle, isTraveled: true))
            }
            if remaining.count > 1 {
                pieces.append(.init(id: "remaining", coordinates: remaining, color: .blue, strokeStyle: driveStyle, isTraveled: false))
            }
            drawableSegments = pieces
            return
        }

        var pieces: [DrawableRouteSegment] = []
        for (n, segment) in route.transitSegments.enumerated() {
            // `segment.coordinates` reaches one point back into the previous leg so the colours
            // meet cleanly, so the offset between a route-wide index and a local one is 1 for
            // every leg but the first.
            let offset = segment.range.lowerBound > 0 ? 1 : 0
            let split = progressIndex - segment.range.lowerBound + offset
            let colour = segment.color
            let style = segment.strokeStyle

            if split <= 0 {
                pieces.append(.init(id: "\(n)-ahead", coordinates: segment.coordinates, color: colour, strokeStyle: style, isTraveled: false))
            } else if split >= segment.coordinates.count - 1 {
                pieces.append(.init(id: "\(n)-done", coordinates: segment.coordinates, color: colour, strokeStyle: style, isTraveled: true))
            } else {
                pieces.append(.init(id: "\(n)-done", coordinates: Array(segment.coordinates[0...split]), color: colour, strokeStyle: style, isTraveled: true))
                pieces.append(.init(id: "\(n)-ahead", coordinates: Array(segment.coordinates[split...]), color: colour, strokeStyle: style, isTraveled: false))
            }
        }
        drawableSegments = pieces
    }
}

/// One stroke the map draws for the active trip.
struct DrawableRouteSegment: Identifiable {
    let id: String
    let coordinates: [CLLocationCoordinate2D]
    let color: Color
    let strokeStyle: StrokeStyle
    /// Already behind the rider, so it renders dimmed.
    let isTraveled: Bool
}

#if DEBUG
/// For tests only, never in a release build: the recent windows' sizes and the fix cadence.
extension NavigationViewModel {
    var recentWindowCounts: (excess: Int, offsets: Int) { (recentExcess.count, recentOffsets.count) }
    var usualFixInterval: TimeInterval { fixInterval }
    /// Vague fixes in a row reading their own movement, and the garage's still samples.
    var vagueCounts: (moving: Int, garage: Int) { (vagueMoving, garageSamples.count) }
}
#endif
