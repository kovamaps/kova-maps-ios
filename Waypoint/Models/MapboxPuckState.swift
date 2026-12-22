import CoreLocation

/// Where the location puck should be and which way it faces, handed to Mapbox's own puck.
///
/// The puck used to be a SwiftUI view pinned to a coordinate, which teleports on every fix while
/// the camera glides toward it — so the dot sawtoothed against the screen. Mapbox's puck
/// interpolates between fixes on the GPU, on the same clock as the camera, so it stays put.
struct MapboxPuckState: Equatable {
    var coordinate: CLLocationCoordinate2D
    /// Direction of travel while navigating, or the compass heading while browsing. Nil hides the cone.
    var bearing: Double?
    var isNavigating: Bool
    /// True while the map is being turned to this bearing (heading-up on a trip, compass mode
    /// while browsing). The artwork is then drawn pointing straight up the screen instead of
    /// being rotated to match the camera, so the two can never disagree.
    var isLockedUpright = false
    var headingAccuracy: Double
    var accuracyMetres: Double
    var timestamp: Date = .distantPast
    var speed: Double = -1
    var predictionPath: [CLLocationCoordinate2D] = []
    /// The car is known to be stopped: the latest fix measured its own speed, credibly, under
    /// 0.5 m/s. Not inferred from `speed`, which on a trip is an estimate (it fades through a
    /// tunnel, and reads 0 after a jam): only this lets the dot settle back to the car.
    var isStopped = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.coordinate.latitude == rhs.coordinate.latitude && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.bearing == rhs.bearing && lhs.isNavigating == rhs.isNavigating
            && lhs.isLockedUpright == rhs.isLockedUpright
            && lhs.headingAccuracy == rhs.headingAccuracy && lhs.accuracyMetres == rhs.accuracyMetres
            && lhs.timestamp == rhs.timestamp && lhs.speed == rhs.speed && lhs.isStopped == rhs.isStopped
            && lhs.predictionPath.elementsEqual(rhs.predictionPath, by: { $0.latitude == $1.latitude && $0.longitude == $1.longitude })
    }

    /// Whether `fix` shows the car stopped, for a dot drawn as of `shownAt`: its own speed,
    /// stated with a credible accuracy, under 0.5 m/s, and the fix no more than two seconds
    /// older than the position drawn (dead reckoning running on from an old fix is not a stop).
    static func stopEvidence(_ fix: CLLocation, shownAt: Date) -> Bool {
        NavigationViewModel.hasCredibleSpeed(fix) && fix.speed < 0.5 && abs(shownAt.timeIntervalSince(fix.timestamp)) <= 2
    }

    /// Which artwork the puck shows.
    enum Kind: Equatable { case navigation, browsing, dot }

    var kind: Kind { isNavigating ? .navigation : (bearing != nil ? .browsing : .dot) }

    /// Width of the direction cone in degrees, from the heading accuracy: clamped to 18...70, in
    /// steps of 5 (20...70).
    ///
    /// It was whole degrees, and the compass's accuracy drifts by a degree or two every few
    /// updates, so the cone image was redrawn and the puck's three layers torn down and rebuilt
    /// that often, for a change nobody could see.
    var coneSpread: Double { Self.spreadStep(headingAccuracy) }

    static let spreadStepWidth: Double = 5
    /// How far the accuracy must move from the cone being drawn before it changes: past the
    /// middle of the next step by 1.5°, so an accuracy sitting on a step's edge can't flip it.
    static let spreadHysteresis: Double = 4

    static func spreadStep(_ headingAccuracy: Double) -> Double {
        let clamped = min(max(headingAccuracy, 18), 70)
        return (clamped / spreadStepWidth).rounded() * spreadStepWidth
    }

    /// The cone to draw, given the one drawn now (`holding`): kept until the accuracy has moved
    /// `spreadHysteresis` away from it, then the step the accuracy is in.
    static func heldSpread(_ headingAccuracy: Double, holding current: Double?) -> Double {
        let clamped = min(max(headingAccuracy, 18), 70)
        if let current, abs(clamped - current) < spreadHysteresis { return current }
        return spreadStep(clamped)
    }

    /// True when the two states draw the same puck. Timestamp, speed and the prediction path only
    /// feed the glide driver, so a fix that changes just those needn't touch the map's layers.
    func rendersSame(as other: Self) -> Bool {
        coordinate.latitude == other.coordinate.latitude && coordinate.longitude == other.coordinate.longitude
            && kind == other.kind && coneSpread == other.coneSpread && isLockedUpright == other.isLockedUpright
            && bearing == other.bearing
            && Self.shownAccuracy(accuracyMetres) == Self.shownAccuracy(other.accuracyMetres)
    }

    /// The accuracy ring radius actually drawn: hidden under 25 m.
    static func shownAccuracy(_ metres: Double) -> Double { metres >= 25 ? metres : 0 }
}
