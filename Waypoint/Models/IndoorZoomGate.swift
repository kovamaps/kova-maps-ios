import CoreLocation
import Foundation

/// Apple Maps-style dynamic indoor zoom: when zooming in takes the map inside, and when zooming
/// out or panning away takes it back out.
///
/// There are two thresholds, not one. The map goes inside once the camera is `enterDistance` or
/// closer, and comes out only past `exitDistance`, so a camera resting on the boundary (or a
/// pinch that wobbles across it) never mounts and unmounts the plan and its floor picker frame
/// after frame. The plan's own zoom-driven fade (`IndoorPlanLayers.fadeIn`) handles the look;
/// this gate decides what is loaded and drawn.
///
/// Venues work the same way: the camera enters a venue inside its radius, and keeps it until it
/// is `venueExitScale` times that radius away, so panning along a terminal's edge doesn't
/// switch the directory, the Browse button and the floor picker on and off.
nonisolated struct IndoorZoomGate: Equatable, Sendable {
    /// Closer than this, the map goes inside (zoom ≈ 15.6, where the plan starts fading in).
    static let enterDistance = 1_400.0
    /// Further than this, it comes back out. About a third of a zoom level wider than entering.
    static let exitDistance = 1_750.0
    /// How far past its radius a venue is kept once entered, as a multiple of the radius.
    static let venueExitScale = 1.3

    private(set) var isActive = false

    /// Takes the camera's distance and says whether the map is inside now. Returns whether that
    /// changed, so callers act only on a crossing.
    /// What `update` would make `isActive`, without changing it.
    func wouldBeActive(distance: Double) -> Bool {
        isActive ? distance <= Self.exitDistance : distance <= Self.enterDistance
    }

    @discardableResult
    mutating func update(distance: Double) -> Bool {
        let next = wouldBeActive(distance: distance)
        defer { isActive = next }
        return next != isActive
    }

    /// The floor picker follows what is actually drawn: the plan's zoom-driven fade
    /// (`IndoorPlanLayers.fadeIn`), worked out from the camera with the map's own conversion
    /// (`MapboxCameraBridge.zoom`) for this latitude and viewport height. It shows once the plan
    /// is visibly in (`pickerShowFade` of the way through the fade) and goes only once it has
    /// all but faded out (`pickerHideFade`), so it never stands over an invisible plan and the
    /// gap keeps it from flickering. Loading keeps its distance hysteresis above.
    static let pickerShowFade = 0.25
    static let pickerHideFade = 0.08

    @MainActor
    static func planShown(distance: Double, latitude: Double, viewportHeight: Double, wasShown: Bool) -> Bool {
        let zoom = MapboxCameraBridge.zoom(distance: distance, latitude: latitude, height: viewportHeight)
        let fade = IndoorPlanLayers.fadeIn
        let progress = (zoom - fade.start) / (fade.end - fade.start)
        return wasShown ? progress >= pickerHideFade : progress >= pickerShowFade
    }

    /// How much nearer a neighbour's centre must be, in metres, before it takes over.
    static let neighbourLead = 20.0
    /// How far off its own ground a venue with an outline is kept, in metres: onto a neighbour's ground, whose
    /// nearest stores stand 5 m in, and onto ground that is neither's.
    static let groundMargin = 4.0
    static let openGroundMargin = 10.0

    /// The venue the camera is over, keeping `current` while the camera is still near it. Every way
    /// of handing over to another venue has some slack, so panning along a line between two can't
    /// flip the Browse button back and forth.
    nonisolated static func venue(at coordinate: CLLocationCoordinate2D, current: KnownVenue?,
                                  in venues: [KnownVenue]) -> KnownVenue? {
        let fresh = KnownVenue.at(coordinate, in: venues)
        guard let current, venues.contains(current) else { return fresh }
        let away = current.distance(to: coordinate)
        guard away <= current.radius * venueExitScale else { return fresh }
        guard let fresh, fresh != current else { return current }
        let isNearer = fresh.distance(to: coordinate) + neighbourLead <= away
        // Touching venues: a street or passage outside both goes to the nearer one, a little later.
        if current.hasOutline, fresh.hasOutline {
            let isFreshs = fresh.ownsGround(at: coordinate)
            let isLeft = !current.ownsGround(at: coordinate, margin: isFreshs ? groundMargin : openGroundMargin)
            return isLeft && (isFreshs || isNearer) ? fresh : current
        }
        // One inside the other: the smaller wins, and is left only past its own exit distance.
        if current.nests(with: fresh) { return fresh.radius < current.radius ? fresh : current }
        return isNearer ? fresh : current
    }
}
