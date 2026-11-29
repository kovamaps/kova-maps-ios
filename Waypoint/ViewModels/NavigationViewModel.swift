import CoreLocation
import MapKit
import Observation
import SwiftUI

/// Drives in-app turn-by-turn navigation: follow-camera, live ETA countdown,
/// current maneuver banner, step advancement, spoken announcements, and automatic
/// rerouting when the driver drifts off the calculated path.
@Observable
@MainActor
final class NavigationViewModel {
    /// The one trip in progress, shared by the phone screen and the car screen. Each used to
    /// make its own, so a trip started on one was invisible to the other and ending it on one
    /// left the other still guiding. Tests make their own instances.
    static let shared = NavigationViewModel()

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

    /// The fix last fed in. The phone and the car each listen to location, and the same fix
    /// arriving from both must only move the trip along once.
    @ObservationIgnored private var lastFix: (timestamp: Date, latitude: Double, longitude: Double)?

    private(set) var route: RouteOption?
    private(set) var destinationName: String = ""
    private(set) var destinationCoordinate: CLLocationCoordinate2D = CLLocationCoordinate2D()
    /// The stops this trip was started with, in trip order.
    private(set) var intermediateStops: [CLLocationCoordinate2D] = [] { didSet { itineraryRevision += 1 } }
    /// One identity per entry of `intermediateStops`, in the same order, so a stop that has to
    /// come off again is that stop and not another at the same place.
    @ObservationIgnored private var stopIDs: [UUID] = []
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
    var onAlert: ((String) -> Void)?
    var isWalking = false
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
    private var mapPoints: [MKMapPoint] = []
    /// Metres from each point to the end of the route, so "how much is left" is a lookup rather
    /// than a fresh walk of the remaining polyline every fix.
    private var metresRemaining: [Double] = []
    /// Where each step's maneuver begins, as an index into `mapPoints`. Built from the steps'
    /// own start coordinates where the provider gave them.
    private var stepIndices: [Int] = []
    /// The matched point the drawn line was last split at, so the split can be refreshed when
    /// the rider has actually moved rather than on every fix.
    private var lastDrawPoint: MKMapPoint?
    /// Every station the trip's rides call at, pinned to its point on the route, so "next stop"
    /// and "how many left" are comparisons against progress rather than searches.
    private var rideStops: [RideStop] = []

    /// Incidents already spoken for this trip, so a jam doesn't get announced on every fix for
    /// the two minutes it takes to reach it.
    private var warnedIncidents: Set<String> = []

    private var announcedUpcomingForStep: Int?
    private var announcedImmediateForStep = -1
    private(set) var hasAnnouncedArrival = false
    private var offRouteStreak = 0
    private var lastRerouteRequest: Date = .distantPast
    /// Two consecutive fixes further than this from the route (not one — GPS jitters near
    /// overpasses/parking lots) before we treat it as actually off-route.
    private let offRouteThreshold: CLLocationDistance = 45

    /// The route as the map should draw it right now: for a drive, the road ahead bright and
    /// the part behind dimmed; for a transit trip, each leg in its own line's colour, split at
    /// wherever you've got to.
    ///
    /// Recomputed only when progress actually moves to a new polyline point, not on every view
    /// evaluation — the arrays here get rebuilt, and the map's content closure runs far more
    /// often than the rider moves 25 metres.
    private(set) var drawableSegments: [DrawableRouteSegment] = []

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
    /// `matchTolerance`). Drift wider than that means the phone is saying you're somewhere else,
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

    static func travelCourse(matched: CLLocationDirection?, fixCourse: CLLocationDirection,
                             speed: CLLocationSpeed, previous: CLLocationDirection?) -> CLLocationDirection? {
        if let matched, matched.isFinite { return matched }
        if fixCourse.isFinite, fixCourse >= 0, speed.isFinite, speed > 1.5 { return fixCourse }
        return previous
    }

    /// Metres to the upcoming maneuver, measured *along the route* rather than as the crow
    /// flies — the two differ by most of a block on anything but a straight road, and it's the
    /// along-the-road figure that belongs on the banner.
    private(set) var distanceToNextManeuver: Double?

    /// The leg of a transit trip the rider is on right now.
    var currentTransitSegment: TransitSegment? {
        route?.transitSegments.first { $0.range.contains(progressIndex) }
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
        let next = route.transitSegments
            .first { $0.range.lowerBound > progressIndex && $0.rideIndex != nil }
        guard let index = next?.rideIndex, route.transitSteps.indices.contains(index) else { return nil }
        return route.transitSteps[index]
    }

    /// The station the train is pulling into next, from the MTA's own stop sequence for the
    /// line. nil off the subway, or for a ride whose ends the bundled data couldn't match — an
    /// unnamed next stop is better than a guessed one.
    var nextStopName: String? {
        rideStops.first { $0.index > progressIndex }?.name
    }

    /// Stops between here and where you get off, the one you're pulling into included.
    var stopsUntilExit: Int? {
        guard currentRide != nil else { return nil }
        let ahead = rideStops.filter { $0.index > progressIndex }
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
    var hasArrived: Bool {
        guard isActive, remainingDistance < 30, let location = currentLocation,
              location.horizontalAccuracy >= 0, location.horizontalAccuracy <= 50 else { return false }
        return location.distance(from: CLLocation(latitude: destinationCoordinate.latitude, longitude: destinationCoordinate.longitude)) < 40
    }

    var formattedArrival: String {
        Date().addingTimeInterval(remainingTime)
            .formatted(date: .omitted, time: .shortened)
    }

    var formattedRemainingMinutes: String {
        let minutes = max(1, Int((remainingTime / 60).rounded()))
        return "\(minutes)"
    }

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
        // A Settings voice sample stops as any trip starts, from the phone or the car.
        VoicePreview.cutOff(handingOver: false)
        self.origin = origin
        travelMode = mode
        tripGeneration += 1
        // The trip's one mute state starts here, from Settings' Voice Guidance, once for both
        // screens. Each voice then reads it (`VoiceGuidanceService.adoptTripMute`) rather than
        // the setting, so a tap on one screen before the other has caught up isn't undone.
        CarScreen.shared.isVoiceMuted = UserDefaults.standard.bool(forKey: Preferences.voiceMutedKey)
        pendingStops = []
        lastFix = nil
        self.route = route
        self.destinationName = destinationName
        self.destinationCoordinate = destinationCoordinate
        stopIDs = intermediateStops.map { _ in UUID() }
        self.intermediateStops = intermediateStops
        completedStopCount = 0
        currentStepIndex = 0
        progressIndex = 0
        remainingTime = route.travelTime
        remainingDistance = route.distanceMeters
        announcedUpcomingForStep = nil
        announcedImmediateForStep = -1
        hasAnnouncedArrival = false
        offRouteStreak = 0
        lastRerouteRequest = .distantPast
        warnedIncidents = []
        distanceToNextManeuver = nil
        matchedCoordinate = nil
        matchedCourse = nil
        travelCourse = nil
        lastDrawPoint = nil
        cacheGeometry(of: route)
        rebuildDrawableSegments()
        announceFirstStep(of: route)
    }

    /// Walks the completed-stop count forward to wherever progress has reached. Both the stop
    /// list and the route's stop indices run in trip order, so this only ever moves forwards.
    private func markPassedStops(of route: RouteOption) {
        while completedStopCount < route.stopIndices.count,
              progressIndex >= route.stopIndices[completedStopCount] {
            completedStopCount += 1
        }
    }

    func end() {
        route = nil
        destinationName = ""
        stopIDs = []
        intermediateStops = []
        // Nothing is waiting on a route once the trip is over.
        pendingStops = []
        completedStopCount = 0
        currentStepIndex = 0
        progressIndex = 0
        remainingTime = 0
        remainingDistance = 0
        mapPoints = []
        metresRemaining = []
        stepIndices = []
        rideStops = []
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
        cacheGeometry(of: newRoute)
        rebuildDrawableSegments()
        onAnnouncement?("Rerouting")
        announceFirstStep(of: newRoute)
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
        let total = metresRemaining.first ?? oldLength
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
        matchedCoordinate = nil
        lastDrawPoint = nil
        cacheGeometry(of: newRoute)
        rebuildDrawableSegments()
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
            warnOnce(id: incident.id.uuidString, coordinate: incident.coordinate, message: incident.kind.spokenWarning)
        }
    }

    /// Agency closures share the route proximity gate, but keep their source-qualified warning IDs.
    func warnAbout(_ events: [RoadworkEvent]) {
        for event in events where event.kind == .closure && event.isActive() {
            warnOnce(id: event.id, coordinate: event.coordinate, message: event.kind.spokenWarning)
        }
    }

    private func warnOnce(id: String, coordinate: CLLocationCoordinate2D, message: String) {
        guard isActive, !mapPoints.isEmpty, !warnedIncidents.contains(id),
              let along = distanceAlongRouteRemaining(at: coordinate) else { return }
        let metresAhead = remainingDistance - along
        guard metresAhead > 0, metresAhead < 800 else { return }
        warnedIncidents.insert(id)
        onAlert?(message)
    }

    /// Metres of route left from the point on the line nearest a coordinate, or nil when that
    /// coordinate isn't near the route at all.
    private func distanceAlongRouteRemaining(at coordinate: CLLocationCoordinate2D) -> Double? {
        guard let match = matchToRoute(coordinate), match.offRouteDistance < 60 else { return nil }
        return match.metresRemaining
    }

    private func announceFirstStep(of route: RouteOption) {
        guard let first = route.steps.first else { return }
        announcedImmediateForStep = 0
        onAnnouncement?(first.instruction)
    }

    /// Updates progress from a new location fix: matches the fix onto the route, advances the
    /// maneuver when you actually reach it, shortens the ETA, speaks what's coming, and flags a
    /// drift wide enough to need a new route.
    func update(with location: CLLocation) {
        let fix = (location.timestamp, location.coordinate.latitude, location.coordinate.longitude)
        if let lastFix, lastFix == fix { return }
        lastFix = fix
        // Some fixes arrive with no speed at all (-1): the simulator's replayed locations, and
        // brief gaps on a phone. Without one the course-up map silently falls back to north-up,
        // so work the speed out from how far this fix moved since the last.
        var speed = location.speed
        if speed < 0, let previous = currentLocation {
            let dt = location.timestamp.timeIntervalSince(previous.timestamp)
            if dt > 0.2, dt < 5 { speed = location.distance(from: previous) / dt }
        }
        self.currentLocation = location
        if speed >= 0 { currentSpeed = speed }
        guard let route, let match = matchToRoute(location.coordinate) else {
            travelCourse = Self.travelCourse(matched: nil, fixCourse: location.course, speed: speed, previous: travelCourse)
            return
        }

        let movedToNewPoint = match.index != progressIndex
        progressIndex = match.index
        markPassedStops(of: route)
        remainingDistance = match.metresRemaining
        remainingTime = estimatedRemainingTime(metresLeft: match.metresRemaining, of: route)

        // Pull the puck onto the line, but only while the fix itself says the line is within
        // reach — see `matchedCoordinate`.
        if match.offRouteDistance <= matchTolerance(for: location) {
            matchedCoordinate = match.point.coordinate
            // The route remains the useful direction at a stop: GPS course is often invalid,
            // while device heading can point across the road or toward the passenger seat.
            matchedCourse = match.course
        } else {
            matchedCoordinate = nil
            matchedCourse = nil
        }
        travelCourse = Self.travelCourse(matched: matchedCourse, fixCourse: location.course, speed: speed, previous: travelCourse)

        // Redraw when progress reached a new polyline point, or when the exact cut point has
        // moved far enough to see. Rebuilding copies the route's coordinates, so it isn't
        // something to do on every fix just to move the split a metre.
        let movedFarEnough = lastDrawPoint.map { $0.distance(to: match.point) > 20 } ?? true
        if movedToNewPoint || movedFarEnough {
            lastDrawPoint = match.point
            rebuildDrawableSegments()
        }

        advanceSteps(of: route, metresLeft: match.metresRemaining)

        if hasArrived, !hasAnnouncedArrival {
            hasAnnouncedArrival = true
            // Arrived: a stop still waiting for a route will not get one. Said, so the driver
            // knows it was not added.
            let dropped = pendingStops
            rollBack(stops: dropped)
            if !dropped.isEmpty { rerouter.reportStopsNotAdded(dropped.count) }
            onAnnouncement?("You have arrived at \(destinationName.isEmpty ? "your destination" : destinationName)")
        }

        // The perpendicular distance to the route *is* the off-route check. It used to be the
        // distance to the nearest polyline vertex, which on a long straight stretch reads as
        // hundreds of metres off-route from the middle of a lane you're driving perfectly.
        offRouteStreak = match.offRouteDistance > offRouteThreshold ? offRouteStreak + 1 : 0
        // Not once arrived: pulling into the car park is off the route, and "Rerouting" straight
        // after "You have arrived" is wrong.
        if offRouteStreak >= 2, !hasAnnouncedArrival, Date().timeIntervalSince(lastRerouteRequest) > 15 {
            lastRerouteRequest = Date()
            offRouteStreak = 0
            rerouter.request(.offRoute)
        }
    }

    /// Moves the banner to the next maneuver when you reach it, and speaks the pre-announcement
    /// on the way in. Distances here are along the road, not straight-line.
    private func advanceSteps(of route: RouteOption, metresLeft: Double) {
        guard route.steps.indices.contains(currentStepIndex + 1) else {
            distanceToNextManeuver = nil
            return
        }
        let nextIndex = currentStepIndex + 1
        guard let toNext = distanceAlongRoute(from: metresLeft, toStepAt: nextIndex) else {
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
        let announcementDistance = isWalking ? 40.0 : max(150, min(800, (currentLocation?.speed ?? 0) * 20))
        if toNext < announcementDistance, announcedUpcomingForStep != currentStepIndex {
            announcedUpcomingForStep = currentStepIndex
            let distanceText = Units.spokenDistance(meters: toNext)
            onAnnouncement?("In \(distanceText), \(route.steps[currentStepIndex].instruction)")
        }

        // Reaching the maneuver point clamps the along-route distance to zero, so passing it
        // between fixes still advances rather than skipping the step.
        if toNext < 15 {
            // Said before advancing: this is the turn being made right now, which is the step
            // being left, not the one being joined.
            if announcedImmediateForStep != currentStepIndex {
                announcedImmediateForStep = currentStepIndex
                onAnnouncement?(route.steps[currentStepIndex].instruction)
            }
            currentStepIndex = nextIndex
            distanceToNextManeuver = distanceAlongRoute(from: metresLeft, toStepAt: currentStepIndex + 1)
        }
    }

    /// Metres along the route from the rider's matched position to where a step begins.
    private func distanceAlongRoute(from metresLeft: Double, toStepAt index: Int) -> Double? {
        guard stepIndices.indices.contains(index) else { return nil }
        let point = stepIndices[index]
        guard metresRemaining.indices.contains(point) else { return nil }
        return max(0, metresLeft - metresRemaining[point])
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
            guard metresRemaining.indices.contains(first), metresRemaining.indices.contains(last) else {
                return nil
            }
            let atStart = metresRemaining[first]
            let atEnd = metresRemaining[last]
            if metresLeft <= atEnd { continue }          // leg is entirely behind you
            if metresLeft >= atStart { total += seconds; continue }  // not started yet
            let span = atStart - atEnd
            total += span > 0 ? seconds * ((metresLeft - atEnd) / span) : seconds
        }
        return total
    }

    /// How far a fix may sit from the route before matching it to the line stops being a
    /// correction and starts being an invention.
    ///
    /// A fix carries its own error radius. When the route falls inside that radius, the route is
    /// the better answer than the centre of the circle — that's the whole idea. The floor covers
    /// a phone claiming better accuracy than GPS between tall buildings actually delivers, and
    /// the ceiling stops a 200m subway-platform fix from snapping onto a line it has no real
    /// evidence of being near.
    private func matchTolerance(for location: CLLocation) -> CLLocationDistance {
        guard location.horizontalAccuracy >= 0 else { return 12 }
        return max(12, min(location.horizontalAccuracy, 60))
    }

    /// Projects the route once and precomputes the distance-to-end table.
    private func cacheGeometry(of route: RouteOption) {
        mapPoints = route.coordinates.map(MKMapPoint.init)
        metresRemaining = Array(repeating: 0, count: mapPoints.count)
        guard mapPoints.count > 1 else {
            stepIndices = []
            return
        }
        for i in stride(from: mapPoints.count - 2, through: 0, by: -1) {
            metresRemaining[i] = metresRemaining[i + 1] + mapPoints[i].distance(to: mapPoints[i + 1])
        }
        cacheStepIndices(of: route)
        cacheRideStops(of: route)
    }

    /// Pins each station of each ride to its point on the route.
    ///
    /// Google's transit response only names where you get on and where you get off — the stops
    /// in between come from the bundled MTA stop sequences, the same data the itinerary sheet
    /// lists. Rides the bundle can't resolve (a bus line it doesn't cover, an unfamiliar station
    /// spelling) contribute nothing rather than a guess, which is why `nextStopName` is optional
    /// rather than falling back to something plausible-sounding.
    private func cacheRideStops(of route: RouteOption) {
        rideStops = []
        for segment in route.transitSegments {
            guard let rideIndex = segment.rideIndex,
                  route.transitSteps.indices.contains(rideIndex) else { continue }
            let ride = route.transitSteps[rideIndex]
            guard ride.usesMTAData, let stops = MTASubwayData.intermediateStops(
                line: ride.displayLine,
                from: ride.departureStop,
                to: ride.arrivalStop
            ) else { continue }

            for stop in stops {
                guard let index = nearestIndex(to: stop.stop.coordinate, within: segment.range) else { continue }
                rideStops.append(RideStop(name: stop.stop.name, index: index))
            }
        }
        rideStops.sort { $0.index < $1.index }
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

    /// One fix matched onto the route.
    private struct RouteMatch {
        /// Index of the polyline point the matched position sits on or just after.
        let index: Int
        /// The position itself — a point on the route, not one of its vertices.
        let point: MKMapPoint
        /// Perpendicular metres from the fix to the route.
        let offRouteDistance: CLLocationDistance
        /// Metres of route left from the matched position.
        let metresRemaining: Double
        /// Compass bearing the route runs in here.
        let course: CLLocationDirection
    }

    /// Matches a fix to the closest point on the route — on the *segments*, not just at the
    /// vertices.
    ///
    /// The vertex version of this was wrong in a way that mattered. Polyline points are dense
    /// around turns and sparse on a straight, so half a mile of highway can be two points; a car
    /// squarely in the middle of it reads as a quarter mile from the nearest one. That inflated
    /// distance was the off-route check (spurious "rerouting" on empty highway), the remaining
    /// distance (an ETA that only moved in chunks) and the puck's position all at once.
    ///
    /// Searches a window around where the rider was last, since a trip moves forward along the
    /// line rather than teleporting, and falls back to the whole route only when nothing in the
    /// window is close — a fresh start, a reroute, or genuinely off the path.
    private func matchToRoute(_ coordinate: CLLocationCoordinate2D) -> RouteMatch? {
        guard mapPoints.count > 1 else { return nil }
        let target = MKMapPoint(coordinate)

        func scan(_ range: Range<Int>) -> RouteMatch? {
            guard !range.isEmpty else { return nil }
            var best: RouteMatch?
            for i in range {
                let a = mapPoints[i]
                let b = mapPoints[i + 1]
                let dx = b.x - a.x
                let dy = b.y - a.y
                let lengthSquared = dx * dx + dy * dy
                var t = 0.0
                if lengthSquared > 0 {
                    t = ((target.x - a.x) * dx + (target.y - a.y) * dy) / lengthSquared
                    t = min(max(t, 0), 1)
                }
                let projected = MKMapPoint(x: a.x + dx * t, y: a.y + dy * t)
                let offRoute = target.distance(to: projected)
                if let current = best, offRoute >= current.offRouteDistance { continue }
                let segmentLength = a.distance(to: b)
                best = RouteMatch(
                    // Landing on the far end of a segment means that vertex is reached, not
                    // still ahead — otherwise standing exactly on a point reports the one
                    // behind it, and everything keyed off progress (which transit leg you're
                    // on, what's already drawn as travelled) lags a point behind you.
                    index: t >= 1 ? min(i + 1, mapPoints.count - 1) : i,
                    point: projected,
                    offRouteDistance: offRoute,
                    metresRemaining: max(0, metresRemaining[i] - segmentLength * t),
                    course: Self.bearing(from: a.coordinate, to: b.coordinate)
                )
            }
            return best
        }

        let segments = mapPoints.count - 1
        let lower = max(0, progressIndex - 50)
        let upper = min(segments, progressIndex + 200)
        if let near = scan(lower..<upper), near.offRouteDistance <= offRouteThreshold * 2 {
            return near
        }
        return scan(0..<segments)
    }

    /// Compass bearing from one coordinate to another, for pointing the puck along the route.
    private static func bearing(
        from a: CLLocationCoordinate2D,
        to b: CLLocationCoordinate2D
    ) -> CLLocationDirection {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let deltaLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(deltaLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(deltaLon)
        let degrees = atan2(y, x) * 180 / .pi
        return degrees < 0 ? degrees + 360 : degrees
    }

    /// Rebuilds what the map draws for the current progress. Drives are one blue line split in
    /// two; transit trips keep each leg's own colour so a transfer reads as a colour change.
    private func rebuildDrawableSegments() {
        guard let route else {
            drawableSegments = []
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
