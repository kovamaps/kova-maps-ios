import CoreLocation

/// The alert card for the enforcement camera ahead, from the first warning to the camera falling
/// behind. Kept apart from the map and the clock so every step of it can be tested.
///
/// The distance is to the camera itself, only ever goes down on the run-in (GPS noise moves the
/// car back a few metres), and gives way to "Now" at the camera. The card goes once the camera is
/// passed. Closed by the driver it stays closed for that place, and the next camera still gets one.
struct CameraApproach: Equatable {
    struct Card: Equatable, Sendable {
        let cameraID: UUID
        let type: SpeedCamera.CameraType
        /// In the driver's units; nil for a camera that only watches the light.
        let limit: Int?
        let isOverLimit: Bool
        /// "0.2 mi"; nil at the camera.
        let distance: String?
    }

    /// Closer than this the camera is here, not ahead.
    static let nowMetres = 15.0
    /// A camera this near when its warning ended was passed; further off, one fix lost it.
    static let passedMetres = 40.0
    /// How long a card outlives a warning that drops out short of the camera.
    static let holdSeconds = 2.5
    /// Farther back than this is not noise: the car turned round, or the route changed.
    static let noiseMetres = 40.0
    /// Cameras this close are one place to a driver (`CameraAlertCenter.sameJunctionMetres`).
    static let samePlaceMetres = 60.0

    private(set) var card: Card?
    /// The countdown, whether or not the card was closed: the warned pin shows it too.
    private(set) var distance: String?

    private var camera: SpeedCamera?
    /// What the warning up, live or held, is about: whether it may still be shown depends on it.
    var warnedType: SpeedCamera.CameraType? { camera?.type }
    private var nearest = Double.infinity
    private var lastSeen: Date?
    private var isPassed = false
    private var dismissed: [CLLocationCoordinate2D] = []

    static func == (a: Self, b: Self) -> Bool {
        a.card == b.card && a.distance == b.distance && a.camera?.id == b.camera?.id && a.nearest == b.nearest
    }

    mutating func update(_ alert: SpeedCameraAlert?, at time: Date, usesMiles: Bool) {
        guard let alert, CameraAlertGroup(alert.camera.type) == .enforcement else {
            // Another kind of warning took over, or none: gone at once when the camera is behind.
            // Held only while fixes come; `CameraAlertCenter` ends it when they stop.
            if alert == nil, card != nil, nearest > Self.passedMetres, let lastSeen, time.timeIntervalSince(lastSeen) < Self.holdSeconds { return }
            return clear()
        }
        let metres = alert.metresToCamera ?? alert.distanceMeters
        if alert.camera.id != camera?.id {
            camera = alert.camera
            nearest = metres
            isPassed = false
        } else if metres > nearest + Self.noiseMetres {
            if nearest <= Self.passedMetres { isPassed = true } else { nearest = metres }
        } else {
            nearest = min(nearest, metres)
        }
        lastSeen = time
        distance = isPassed || nearest <= Self.nowMetres ? nil : SpeedCameraAlert.formatted(metres: nearest, usesMiles: usesMiles)
        guard !isPassed, !isDismissed(alert.camera) else { card = nil; return }
        card = Card(cameraID: alert.camera.id, type: alert.camera.type,
                    limit: alert.camera.type == .redLight ? nil : alert.camera.limit(usesMiles: usesMiles),
                    isOverLimit: alert.isOverLimit, distance: distance)
    }

    /// Closed by the driver: nothing more about this place on this trip.
    mutating func dismiss() {
        if let camera { dismissed.append(camera.coordinate) }
        card = nil
    }

    /// The warning ended or was switched off. What the driver closed stays closed.
    mutating func clear() {
        card = nil
        distance = nil
        camera = nil
        nearest = .infinity
        lastSeen = nil
        isPassed = false
    }

    private func isDismissed(_ camera: SpeedCamera) -> Bool {
        dismissed.contains { RadarGeometry.distance(from: $0, to: camera.coordinate) <= Self.samePlaceMetres }
    }
}
