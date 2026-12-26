import CoreLocation
import Observation

/// The one camera warning for the trip, shared by the phone's screen and the car's.
///
/// Both screens feed it every fix. It speaks each camera once, through whichever screen owns
/// the trip's voice (`NavigationViewModel.onAlert`), so the phone and CarPlay running together
/// never say "Toll camera ahead" twice. Before this the warnings lived in the phone's map view:
/// a trip started from the car with the phone in a pocket had no camera warnings at all.
@Observable
@MainActor
final class CameraAlertCenter {
    static let shared = CameraAlertCenter()

    /// The camera being warned about right now, if any. Not observed: it changes with every
    /// fix on the run-in (the distance), and the map only needs `shown`.
    @ObservationIgnored private(set) var current: SpeedCameraAlert? {
        didSet {
            let usesMiles = Preferences.usesMiles()
            let next = current.map { ShownCameraWarning($0, usesMiles: usesMiles) }
            if next != shown { shown = next }
            let distance = current.flatMap { CameraAlertGroup($0.camera.type) == .enforcement ? approach.distance : $0.countdownText(usesMiles: usesMiles) }
            if distance != shownDistance { shownDistance = distance }
        }
    }
    /// The run-in to the camera ahead: its countdown and whether its card is up.
    @ObservationIgnored private var approach = CameraApproach()
    /// The alert card under the turn banner, for the enforcement camera ahead (`CameraAlertCard`).
    private(set) var card: CameraApproach.Card?
    /// Whether a card is up, apart from `card` so the screen isn't redrawn by the countdown.
    private(set) var showsCard = false

    /// Whether the screen has the card up (`CameraAlertCardSlot`): the pin then leaves the
    /// countdown to it. Without room for the card, the pin shows the distance itself.
    private(set) var isCardOnScreen = false
    func setCardOnScreen(_ isOnScreen: Bool) {
        if isOnScreen != isCardOnScreen { isCardOnScreen = isOnScreen }
    }

    /// What `onWarningChange` last told of.
    private struct PublishedWarning: Equatable {
        var shown: ShownCameraWarning?
        var distance: String?
        var isUp = false
    }
    @ObservationIgnored private var published = PublishedWarning()

    /// After `current` and `approach` have both moved on.
    private func publishCard() {
        if approach.card != card { card = approach.card }
        if (card != nil) != showsCard { showsCard = card != nil }
        let state = PublishedWarning(shown: shown, distance: shownDistance, isUp: isWarning)
        guard state != published else { return }
        published = state
        onWarningChange.values.forEach { $0() }
    }

    /// Whether a warning is up, on the map or only on its card (held through one lost fix).
    var isWarning: Bool { current != nil || approach.warnedType != nil }

    /// Pin, countdown and card together, with no wait: switched off, or not allowed here.
    private func endWarning() {
        expiry?.cancel()
        expiry = nil
        approach.clear()
        if current != nil { current = nil }
        publishCard()
    }

    /// How long a warning stands without another fix. A countdown that has stopped counting is
    /// wrong within seconds on a moving car (a tunnel, location switched off); a card held over
    /// a lost fix goes sooner. The next fix near the camera puts it back, without saying it again.
    struct Expiry {
        var held = CameraApproach.holdSeconds
        var live = 10.0
        /// Stopped at a light: iOS may send nothing until the car moves, and the distance stands.
        var stopped = 120.0
    }
    @ObservationIgnored private let expiryTimes: Expiry
    @ObservationIgnored private var expiry: Task<Void, Never>?

    /// Restarted by every fix judged, so only the latest one's warning can run out.
    private func scheduleExpiry(isStopped: Bool) {
        expiry?.cancel()
        expiry = nil
        guard isWarning else { return }
        let seconds = current == nil ? expiryTimes.held : isStopped ? expiryTimes.stopped : expiryTimes.live
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.hideCurrent()
        }
    }

    /// The driver closed the card. The pin on the map keeps counting down.
    func dismissCard() {
        approach.dismiss()
        publishCard()
    }
    /// The warning as the map draws it (the marker ahead, the speed-limit sign's tint).
    private(set) var shown: ShownCameraWarning?
    /// "0.2 mi" under the warned marker; nil at the camera. Its own property, ticking every
    /// 50 ft, so only that marker redraws as it counts down.
    private(set) var shownDistance: String?

    /// Called once when a camera first comes up, keyed by owner, so the car screen can show
    /// its own banner.
    @ObservationIgnored var onNewAlert: [UUID: (SpeedCameraAlert) -> Void] = [:]
    /// Called when the warning, its distance or its end changes, so the car's banner counts the
    /// same distance as the phone's card and comes down with it.
    @ObservationIgnored var onWarningChange: [UUID: () -> Void] = [:]

    /// The car's banner for the warning up now: "Speed camera ahead" over "0.2 mi · 25 mph".
    /// The distance is the phone's, noise filter and "Now" included.
    var bannerText: (title: String, subtitle: String)? {
        guard let camera = current?.camera else { return nil }
        let distance = shownDistance ?? (camera.type.isToll ? camera.name : nil) ?? "Now"
        let limit = camera.formattedLimit(usesMiles: Preferences.usesMiles())
        return (Self.spokenWarning(for: camera.type), [distance, limit].compactMap { $0 }.joined(separator: " · "))
    }

    /// Every camera spoken this trip. A camera said once is never said again on the same trip:
    /// stopping in its zone, or GPS wobbling the car in and out of its cone, used to clear a
    /// single remembered id and say it again.
    @ObservationIgnored private var announced: Set<UUID> = []
    /// Where cameras and tolls were spoken: a toll whose representative changes as areas load
    /// (one gantry straddling two areas), or a junction with a camera on every approach, is said once.
    @ObservationIgnored private var announcedPlaces: [(point: CLLocationCoordinate2D, type: SpeedCamera.CameraType)] = []
    /// Cameras of one kind this close are one warning: the poles of one junction.
    nonisolated static let sameJunctionMetres = 60.0
    @ObservationIgnored private var overLimitAnnounced: Set<UUID> = []
    @ObservationIgnored private var lastFix: Date?
    @ObservationIgnored private var trip = -1
    /// The background notification this camera's warning posted, if any, so it can be taken
    /// off the Lock Screen when the warning ends.
    @ObservationIgnored private var notificationSequence: Int?
    private let notifications: NavigationNotificationService

    private let cameras: SpeedCameraService
    private let navigation: NavigationViewModel

    init(cameras: SpeedCameraService = .shared, navigation: NavigationViewModel = .shared,
         notifications: NavigationNotificationService = .shared, expiry: Expiry = Expiry()) {
        expiryTimes = expiry
        self.cameras = cameras
        self.navigation = navigation
        self.notifications = notifications
        // Tower's switch turned off: a toll warning on show goes at once (the phone draws
        // `current` as it is), not on the next fix, which a tunnel or a parked car may not
        // bring. What was said this trip is kept.
        flagObserver = NotificationCenter.default.addObserver(forName: RemoteFlags.didChange, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.dropTollsIfSwitchedOff() }
        }
        // The country gate can close between fixes (a geocoder answer): a speed-camera warning
        // up, and its Lock Screen notification, go at once. Tolls stay.
        gateObserver = NotificationCenter.default.addObserver(forName: CameraWarningRegion.gateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dropWarningsNoLongerAllowed() }
        }
        accessObserver = NotificationCenter.default.addObserver(forName: LocationManager.accessDidEnd, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideCurrent() }
        }
        // Camera alerts switched off in Settings, with no fix to follow. Posted for every default
        // written, so nothing is looked at unless a warning is up.
        settingsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isWarning else { return }
                self.endWarningIfDisallowed()
            }
        }
    }

    deinit {
        if let flagObserver { NotificationCenter.default.removeObserver(flagObserver) }
        if let gateObserver { NotificationCenter.default.removeObserver(gateObserver) }
        if let accessObserver { NotificationCenter.default.removeObserver(accessObserver) }
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
        expiry?.cancel()
    }

    @ObservationIgnored nonisolated(unsafe) private var flagObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var gateObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var accessObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var settingsObserver: NSObjectProtocol?

    func dropWarningsNoLongerAllowed() {
        // Shared reports can be on the Lock Screen even with no local camera ahead.
        if !CameraWarningRegion.enforcementWarningsAllowedNow { notifications.clearSpeedTrapReport() }
        endWarningIfDisallowed()
    }

    /// The live warning and the card alike: a card held over a lost fix has no `current`.
    private func endWarningIfDisallowed() {
        let types = [current?.camera.type, approach.warnedType].compactMap { $0 }
        if types.contains(where: { !Preferences.alerts(for: $0) }) { hideCurrent() }
    }

    private func dropTollsIfSwitchedOff() {
        if let current, current.camera.type.isToll, !RemoteFlags.allows(.tollTrafficCameras) {
            endWarning()
            // Its Lock Screen notification goes with it.
            endNotification()
        }
    }

    /// Speaks (and, backgrounded, posts) a warning, noting the notification it posted.
    private func announce(_ text: String, type: SpeedCamera.CameraType) {
        if let posted = notifications.postingCameraAlert({ navigation.onAlert?(text, .camera(type)) }) {
            notificationSequence = posted
        }
    }

    private func endNotification() {
        guard let notificationSequence else { return }
        notifications.clearCameraAlert(ifLatestIs: notificationSequence)
        self.notificationSequence = nil
    }

    /// Fetches the area's cameras and re-judges the warning for this fix. The same fix from
    /// both screens is judged once. Judged from the trip's own position, direction and speed
    /// (on the route while matched), not the raw fix, so the phone and the car agree.
    func update(with location: CLLocation) {
        // Speed-camera warnings follow the country the car is in (`CameraWarningLaw`); the
        // car screen alone, with the phone's map never opened, keeps it current too.
        CameraWarningRegion.shared.update(with: location)
        // Alerts switched off: the banner goes, but what was already said this trip is kept,
        // so switching them back on in a camera's zone does not say it again.
        guard Preferences.anyCameraAlerts() else { hideCurrent(); return }
        if trip != navigation.tripGeneration {
            endNotification()
            // A new trip hears its cameras afresh.
            trip = navigation.tripGeneration
            announced = []
            announcedPlaces = []
            overLimitAnnounced = []
            approach = CameraApproach()
            publishCard()
        }
        cameras.refresh(around: location.coordinate)
        // Tower's switch off: a toll warning up from before goes now, the same fix included.
        dropTollsIfSwitchedOff()
        endWarningIfDisallowed()
        if let lastFix, location.timestamp <= lastFix { return }
        lastFix = location.timestamp
        cameras.pruneExpiredReports()

        let vehicle = navigation.isActive ? navigation.vehicle : nil
        let judged = CLLocation(coordinate: vehicle?.coordinate ?? location.coordinate, altitude: location.altitude,
                                horizontalAccuracy: location.horizontalAccuracy, verticalAccuracy: location.verticalAccuracy,
                                course: navigation.travelCourse ?? location.course,
                                speed: vehicle.map { $0.speed } ?? location.speed, timestamp: location.timestamp)
        let alert = SpeedCameraAlertEvaluator.evaluate(location: judged, cameras: Self.alertable(cameras.cameras, navigation: navigation,
                                                                                                   speed: max(judged.speed, 0)),
                                                       alerting: { Preferences.alerts(for: $0) },
                                                       onRoute: Self.routePasses(navigation, speed: max(judged.speed, 0)))
        // A previously announced toll can replace an enforcement camera without posting
        // a new notification. Don't leave the camera's notification attached to that toll.
        if alert?.camera.id != current?.camera.id { endNotification() }
        // Before `current`, which publishes it.
        approach.update(alert, at: location.timestamp, usesMiles: Preferences.usesMiles())
        if alert != current { current = alert }
        publishCard()
        scheduleExpiry(isStopped: (0..<1).contains(judged.speed))
        guard let alert else { return }
        let id = alert.camera.id
        let points = alert.camera.points
        // The same rule as the merge: the same kind of toll (a plaza and a gantry beside it
        // are two warnings), with a point within the merge distance.
        let reach = alert.camera.type.isToll ? SpeedCameraService.tollMergeMeters : Self.sameJunctionMetres
        let sameSaid = announcedPlaces.contains { said in
            said.type == alert.camera.type
                && points.contains { RadarGeometry.distance(from: said.point, to: $0) <= reach }
        }
        if !announced.contains(id), !sameSaid {
            announced.insert(id)
            announcedPlaces += points.map { ($0, alert.camera.type) }
            announce(Self.spokenWarning(for: alert.camera.type), type: alert.camera.type)
            Haptics.tap()
            for handler in onNewAlert.values { handler(alert) }
        } else if alert.level == .inZone, alert.isOverLimit, !overLimitAnnounced.contains(id) {
            overLimitAnnounced.insert(id)
            announce("You're over the limit", type: alert.camera.type)
        }
    }

    /// The cameras that may warn now. Tolls only with Tower's switch on, and during a trip
    /// only on the road the trip takes: within `tollOnRouteMetres` of the route still ahead. A toll on the
    /// expressway under a bridge, or on the parallel road, is not this trip's toll. A merged
    /// toll counts when any of its points is on the route ahead, and is judged from the nearest
    /// such point (its representative may be the other carriageway's booth).
    ///
    /// A route MapKit says has no tolls warns of none: the Express Toll Lanes' gantries sit
    /// 25-30 m from I-95's free lanes, so the distance alone said "Toll plaza ahead" on one
    /// phone and nothing on another, by a few metres of route line.
    nonisolated static let tollOnRouteMetres = 15.0

    /// How far from the route's line a camera may stand and still watch it: a pole beside a wide
    /// avenue, not the street a block over.
    nonisolated static let cameraOnRouteMetres = 35.0

    /// Where the trip's route passes a camera, for `SpeedCameraAlertEvaluator`. Nil (judge by the
    /// car's own direction) with no trip, and while the car isn't on its route: the line isn't the
    /// road it is on.
    static func routePasses(_ navigation: NavigationViewModel, speed: Double) -> ((SpeedCamera) -> SpeedCameraAlertEvaluator.RoutePass?)? {
        guard navigation.isOnRouteForGuidance else { return nil }
        let lookahead = SpeedCameraAlertEvaluator.lookaheadMeters(speedMetersPerSecond: speed)
        return { camera in
            navigation.pointAheadOnRoute(to: camera.coordinate, within: cameraOnRouteMetres, lookahead: lookahead + camera.rangeMeters,
                                         heading: camera.watchesNamedTraffic ? RadarGeometry.normalizedBearing(camera.headingDegrees + 180) : nil)
                .map { .init(metres: $0.metres, course: $0.course) }
        }
    }

    static func alertable(_ cameras: [SpeedCamera], navigation: NavigationViewModel, speed: Double) -> [SpeedCamera] {
        let tollsOn = RemoteFlags.allows(.tollTrafficCameras)
        let lookahead = SpeedCameraAlertEvaluator.lookaheadMeters(speedMetersPerSecond: speed)
        return cameras.compactMap { camera in
            guard camera.type.isToll else { return camera }
            guard tollsOn else { return nil }
            guard navigation.isActive, let route = navigation.route else { return camera }
            if route.hasTolls == false { return nil }
            let ahead = camera.points.compactMap { point in
                navigation.metresAheadOnRoute(to: point, within: Self.tollOnRouteMetres, lookahead: lookahead + camera.rangeMeters).map { (point, $0) }
            }
            guard let nearest = ahead.min(by: { $0.1 < $1.1 }) else { return nil }
            let point = nearest.0
            return point.latitude == camera.coordinate.latitude && point.longitude == camera.coordinate.longitude
                ? camera : camera.relocated(to: point)
        }
    }

    /// Takes the banner down without forgetting what was said.
    func hideCurrent() {
        endWarning()
        endNotification()
    }

    /// End of a trip.
    func clear() {
        endNotification()
        endWarning()
        announced = []
        announcedPlaces = []
        overLimitAnnounced = []
        approach = CameraApproach()
        publishCard()
        lastFix = nil
    }

    nonisolated static func spokenWarning(for type: SpeedCamera.CameraType) -> String {
        "\(type.plainName) ahead"
    }
}
