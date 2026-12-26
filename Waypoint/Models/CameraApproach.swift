import CoreLocation

/// Filter GPS noise for the camera marker's accessible distance.
struct CameraApproach {
    /// Closer than this the camera is here, not ahead.
    static let nowMetres = 15.0
    /// A camera this near when its warning ended was passed; further off, one fix lost it.
    static let passedMetres = 40.0
    /// How long the distance filter retains a warning that drops out short of the camera.
    static let holdSeconds = 2.5
    /// Farther back than this is not noise: the car turned round, or the route changed.
    static let noiseMetres = 40.0
    private(set) var distance: String?

    private var camera: SpeedCamera?
    /// What the warning up, live or held, is about: whether it may still be shown depends on it.
    var warnedType: SpeedCamera.CameraType? { camera?.type }
    private var nearest = Double.infinity
    private var lastSeen: Date?
    private var isPassed = false
    mutating func update(_ alert: SpeedCameraAlert?, at time: Date, usesMiles: Bool) {
        guard let alert, CameraAlertGroup(alert.camera.type) == .enforcement else {
            // Another kind of warning took over, or none: gone at once when the camera is behind.
            // Held only while fixes come; `CameraAlertCenter` ends it when they stop.
            if alert == nil, camera != nil && !isPassed, nearest > Self.passedMetres, let lastSeen, time.timeIntervalSince(lastSeen) < Self.holdSeconds { return }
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
    }

    mutating func clear() {
        distance = nil
        camera = nil
        nearest = .infinity
        lastSeen = nil
        isPassed = false
    }
}
