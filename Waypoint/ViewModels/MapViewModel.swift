import CoreLocation
import MapKit
import Observation
import SwiftUI

@Observable
@MainActor
final class MapViewModel {
    var cameraPosition: MapCameraPosition = .automatic

    var authorizationStatus: CLAuthorizationStatus {
        locationManager.authorizationStatus
    }

    var currentLocation: CLLocation? {
        locationManager.currentLocation
    }

    /// Magnetometer+gyro-fused device heading; used to rotate the nav camera live as the
    /// phone turns, since GPS course alone doesn't update while stationary or moving slowly.
    var currentHeading: CLLocationDirection? {
        locationManager.currentHeading
    }

    var currentHeadingAccuracy: CLLocationDirection? {
        locationManager.currentHeadingAccuracy
    }

    /// Radius the current fix is confident to, in metres; drives the accuracy halo under the
    /// blue dot. Negative when there's no valid fix yet.
    var horizontalAccuracy: CLLocationAccuracy {
        locationManager.horizontalAccuracy
    }

    /// Called on every location update; consumers should debounce/guard for one-shot work like a weather fetch.
    var onLocationUpdate: ((CLLocation) -> Void)?

    private let locationManager: LocationManager
    private var hasCenteredOnUser = false
    /// The phone's one location stream, owned here rather than by the map's `.task`. A view
    /// task is cancelled every time the Explore tab goes away, which either left its stream
    /// running beside the next one (before) or would pause tracking, and a trip's guidance,
    /// whenever another tab was showing. Lives until `stopLocationUpdates()` or until the
    /// stream ends on its own (permission revoked), after which `startLocationUpdates()` may
    /// start a fresh one.
    @ObservationIgnored private var locationTask: Task<Void, Never>?
    /// Which `locationTask` is current, so an older one finishing can't clear a newer one.
    @ObservationIgnored private var locationTaskGeneration = 0

    init(locationManager: LocationManager = LocationManager()) {
        self.locationManager = locationManager
    }

    /// Whether the location stream is owned and running. For tests.
    var isTrackingLocation: Bool { locationTask != nil }

    /// Starts the location stream once. Safe to call every time the map appears: a call while
    /// the stream is running does nothing.
    func startLocationUpdates() {
        guard locationTask == nil else { return }
        locationManager.requestPermission()
        locationTaskGeneration += 1
        let generation = locationTaskGeneration
        let locationManager = locationManager
        locationTask = Task { [weak self] in
            await locationManager.startUpdating { [weak self] location in
                self?.centerOnUserLocation(location)
                self?.onLocationUpdate?(location)
            }
            // Ended on its own (or stopped): a later start may try again.
            guard let self, generation == self.locationTaskGeneration else { return }
            self.locationTask = nil
        }
    }

    /// Ends the location stream for good (until the next `startLocationUpdates()`).
    func stopLocationUpdates() {
        locationTaskGeneration += 1
        locationTask?.cancel()
        locationTask = nil
        locationManager.stop()
    }

    /// Called when turn-by-turn navigation starts — the contextually-right moment to ask for
    /// Always authorization (Apple rejects apps that ask upfront) and to let updates keep
    /// flowing if the driver backgrounds the app mid-trip.
    func beginBackgroundTracking(driving: Bool) {
        locationManager.requestAlwaysPermission()
        locationManager.setBackgroundUpdatesEnabled(true)
        // Road snapping is a help in a car and a liability on a train — it drags the fix onto
        // the nearest street, which for an above-ground subway is the avenue beside the tracks.
        locationManager.setProfile(driving ? .driving : .navigating)
    }

    /// Called when navigation ends, so the app isn't tracking location in the background once
    /// there's no active trip to track.
    func endBackgroundTracking() {
        locationManager.setBackgroundUpdatesEnabled(false)
        locationManager.setProfile(.navigating)
    }

    /// The tilt of a 3D map, and the tilt the browsing map rests at: 3D for someone who asked
    /// for it in Settings, flat otherwise.
    nonisolated static let tiltedPitch: CGFloat = 55
    nonisolated static func restingPitch(prefers3D: Bool = Preferences.prefers3DMap()) -> CGFloat { prefers3D ? tiltedPitch : 0 }

    /// North up, at the resting tilt.
    nonisolated static func isAtRest(_ camera: MapCamera, pitch: CGFloat = restingPitch()) -> Bool {
        abs(camera.pitch - pitch) <= 1 && abs(shortWay(to: 0, from: camera.heading) - camera.heading) <= 1
    }

    func centerCamera(on coordinate: CLLocationCoordinate2D) {
        lastCommandedHeading = 0
        if Preferences.prefers3DMap() {
            // About the same ground as the flat view below, seen tilted.
            cameraPosition = .camera(MapCamera(centerCoordinate: coordinate, distance: 1_200, heading: 0,
                                               pitch: Self.tiltedPitch))
            return
        }
        cameraPosition = .region(
            MKCoordinateRegion(
                center: coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
            )
        )
    }

    func fitCamera(toRoute mapRect: MKMapRect) {
        lastCommandedHeading = 0
        let fit = MapCameraPosition.rect(mapRect)
        if cameraPosition == fit {
            // Asking for the same route again assigns an equal position, which the map can't
            // see; this tells it a fit was asked for (and that it's back on the framing after a
            // pan). A new framing is applied through the position alone, so it eases once.
            fitRevision &+= 1
        } else {
            cameraPosition = fit
        }
    }

    /// Bumped when `fitCamera` asks for the framing already set, so the repeat still applies.
    private(set) var fitRevision = 0

    // MARK: Fitting the user into the part of the map you can actually see

    /// The share of the viewport the search sheet is covering, 0...1.
    ///
    /// The map fills the whole window and the sheet floats over the bottom of it, so centring on
    /// the window centre parks the blue dot down at the sheet's edge — which is what ours did,
    /// and is not where Apple puts you. Apple centres you in the *exposed* map. Set by
    /// `MapScreen` as the sheet moves between detents.
    var bottomInsetFraction: Double = 0

    /// How far to drop the camera centre below the user so they come to rest in the middle of the
    /// visible map. Half the covered height, because moving the centre down by *h* moves the user
    /// up by *h*. Worked out from the distance being asked for (`MapboxCameraBridge`'s 45-degree
    /// framing), not the zoom the map last rested at: following never lets it rest, and a trip
    /// ended after looking over a long route came back to open water miles from the dot.
    private func centringOffsetMetres(distance: Double) -> Double {
        guard bottomInsetFraction > 0.01 else { return 0 }
        return bottomInsetFraction * tan(Double.pi / 8) * distance
    }

    /// The coordinate to hand the camera so that `coordinate` itself lands in the middle of the
    /// exposed map rather than the middle of the window. `heading` is where the camera is
    /// pointing, since "down the screen" is only due south on a north-up map.
    private func centred(on coordinate: CLLocationCoordinate2D,
                         heading: CLLocationDirection, distance: Double) -> CLLocationCoordinate2D {
        let offset = centringOffsetMetres(distance: distance)
        guard offset > 1 else { return coordinate }
        return Self.coordinate(from: coordinate, bearing: heading + 180, metres: offset)
    }

    /// Where to centre `camera`, zoom, turn and tilt unchanged, so that `coordinate` lands in the
    /// middle of the map its card leaves: above one covering `bottom` of the window's height, or
    /// right of one covering `left` of it (also a share of the height; negative for the right side).
    static func centre(showing coordinate: CLLocationCoordinate2D, camera: MapCamera,
                       bottom: Double = 0, left: Double = 0) -> CLLocationCoordinate2D {
        // Shares of the distance, by `MapboxCameraBridge`'s 45-degree framing.
        let window = 2 * tan(Double.pi / 8), tilt = camera.pitch * .pi / 180
        let up = min(max(bottom, 0), 0.9) / 2 * window, right = left / 2 * window
        // Tilted, the ground runs away from the camera: further to go for the same step up the
        // screen, and further across at that depth.
        let back = up / max(cos(tilt) - up * sin(tilt), 0.15)
        let across = right * (1 + back * sin(tilt))
        let below = Self.coordinate(from: coordinate, bearing: camera.heading + 180, metres: back * camera.distance)
        return Self.coordinate(from: below, bearing: camera.heading - (across < 0 ? -90 : 90), metres: abs(across) * camera.distance)
    }

    // MARK: Heading continuity

    /// The last heading we asked the camera for, in the un-normalised form we asked for it in.
    private var lastCommandedHeading: CLLocationDirection = 0

    /// `MapCamera` stores `heading` verbatim — it does *not* fold it into 0..<360, and SwiftUI
    /// animates between whatever two numbers it is handed. So asking for 10° while the map sits
    /// at 350° interpolates *downwards* through 180: the map spins almost the whole way round to
    /// make a ten degree turn. That is the wrong-way lurch on any turn through north, and the
    /// long spin when the location button straightens the map back to north-up.
    ///
    /// Every heading we command goes through here first and comes back rephrased as the
    /// equivalent angle nearest to where the camera already is — 10° becomes 370° — so the
    /// rotation is always the short way round.
    nonisolated static func shortWay(to target: CLLocationDirection,
                         from current: CLLocationDirection) -> CLLocationDirection {
        guard target.isFinite, current.isFinite else { return target }
        var delta = (target - current).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        return current + delta
    }

    /// The map can also be turned by hand, which never passes through us, so the live camera is
    /// the more trustworthy starting point whenever a caller has one.
    private func commanding(_ target: CLLocationDirection,
                            liveHeading: CLLocationDirection? = nil) -> CLLocationDirection {
        let resolved = Self.shortWay(to: target, from: liveHeading ?? lastCommandedHeading)
        lastCommandedHeading = resolved
        return resolved
    }

    /// Toggles between flat (2D) and tilted (3D) using the live camera so zoom/center are preserved.
    func toggle3D(from camera: MapCamera?) {
        guard let camera else { return }
        lastCommandedHeading = camera.heading
        let newPitch: CGFloat = camera.pitch > 1 ? 0 : Self.tiltedPitch
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: camera.centerCoordinate,
                distance: camera.distance,
                heading: camera.heading,
                pitch: newPitch
            )
        )
    }

    /// A tilt small enough to be a flat map that wasn't quite finished: more than none, under 8 degrees.
    nonisolated static func snapsFlat(pitch: CGFloat) -> Bool { pitch > 0.5 && pitch < 8 }

    func resetPitch(from camera: MapCamera, to pitch: CGFloat) {
        lastCommandedHeading = camera.heading
        cameraPosition = .camera(MapCamera(centerCoordinate: camera.centerCoordinate, distance: camera.distance,
                                           heading: camera.heading, pitch: pitch))
    }

    /// Lets go of a route's framing once directions have closed, so a fold or rotation before
    /// the next route arrives doesn't fly back to the old one. The camera stays where it is.
    func releaseRouteFraming(at camera: MapCamera?) {
        guard let camera, cameraPosition.rect != nil else { return }
        cameraPosition = .camera(camera)
    }

    /// Puts the tilt back to the one the map rests at (flat, or 3D if that is the setting) when
    /// leaving directions or navigation, or when the setting itself changes.
    func resetTo2D(from camera: MapCamera?) {
        let resting = Self.restingPitch()
        guard let camera else { return }
        guard abs(camera.pitch - resting) > 1 else { return }
        lastCommandedHeading = camera.heading
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: camera.centerCoordinate,
                distance: camera.distance,
                heading: camera.heading,
                pitch: resting
            )
        )
    }

    /// Adopts a camera the map arrived at on its own, rather than one we commanded.
    ///
    /// The keyframe flights in `MapScreen` drive the camera directly and leave `cameraPosition`
    /// holding whatever it said before the flight took off. Two things go wrong if that's left
    /// alone: the next write of that same stale value is a no-op, so the map refuses to move;
    /// and `lastCommandedHeading` still describes the old rotation, so the first heading command
    /// after a flight takes the long way round the compass — the exact lurch `commanding(_:)`
    /// exists to prevent. Calling this once a flight lands puts both back in step with what's
    /// actually on screen.
    func adoptCamera(_ camera: MapCamera) {
        lastCommandedHeading = camera.heading
        cameraPosition = .camera(camera)
    }

    /// The location button's first tap: put me back on screen.
    ///
    /// Apple recenters at the zoom you were already at — coming back to yourself after panning
    /// two blocks away shouldn't rescale the street you were reading. It only picks a zoom for
    /// you when the current one is no use for "where am I": staring at the whole state, or
    /// pushed in so far there's no context left. This used to slam every tap to a fixed 0.01°
    /// span regardless.
    /// `location` defaults to the live fix; callers only pass one to recentre on a position the
    /// location manager isn't the source of, which in practice means tests.
    func recenterOnUser(camera: MapCamera? = nil, location: CLLocation? = nil) {
        guard let location = location ?? currentLocation else { return }
        guard let distance = camera?.distance else {
            centerCamera(on: location.coordinate)
            return
        }
        let usefulRange: ClosedRange<Double> = 150...6_000
        let kept = usefulRange.contains(distance) ? distance : 1_200
        let heading = commanding(0, liveHeading: camera?.heading)
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: centred(on: location.coordinate, heading: heading, distance: kept),
                distance: kept,
                heading: heading,
                pitch: camera?.pitch ?? Self.restingPitch()
            )
        )
    }

    /// Apple Maps' compass mode: the second tap of the location button. It spins the map so the
    /// direction you're facing points up — and that is *all* it does. The zoom you picked and
    /// whether you were tilted both survive.
    ///
    /// This used to route through `followUser`, which hard-codes a 400m tilted navigation
    /// camera, so asking for "point the map where I'm facing" while browsing slammed you into
    /// a 3D street-level view you never asked for.
    func orientToHeading(at location: CLLocation, heading: CLLocationDirection, camera: MapCamera?) {
        let resolved = commanding(heading >= 0 ? heading : 0, liveHeading: camera?.heading)
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: centred(on: location.coordinate, heading: resolved, distance: camera?.distance ?? 1000),
                distance: camera?.distance ?? 1000,
                heading: resolved,
                pitch: camera?.pitch ?? Self.restingPitch()
            )
        )
    }

    /// Leaving compass mode: swing back to north-up over the user without throwing away their
    /// zoom, which `recenterOnUser`'s fixed 0.01° span was doing.
    func straightenToNorth(at location: CLLocation, camera: MapCamera?) {
        let heading = commanding(0, liveHeading: camera?.heading)
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: centred(on: location.coordinate, heading: heading, distance: camera?.distance ?? 1000),
                distance: camera?.distance ?? 1000,
                heading: heading,
                pitch: camera?.pitch ?? Self.restingPitch()
            )
        )
    }

    /// Keeps the map centered on a moving user without rotating it or resetting the zoom
    /// or the tilt the person already chose — used for plain "follow" tracking outside of
    /// navigation.
    ///
    /// The tilt used to be hard-coded flat here, and this runs on every fix while following. So
    /// tapping the location button in 3D looked right for about a second — `recenterOnUser`
    /// keeps your pitch — and then the next GPS fix arrived and slammed the map back to flat.
    func recenterKeepingZoom(on location: CLLocation, camera: MapCamera?) {
        let heading = commanding(0, liveHeading: camera?.heading)
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: centred(on: location.coordinate, heading: heading, distance: camera?.distance ?? 1000),
                distance: camera?.distance ?? 1000,
                heading: heading,
                pitch: camera?.pitch ?? Self.restingPitch()
            )
        )
    }

    /// Follow-camera used during navigation, built the way Apple builds it: tilted, turned to
    /// point the way you're going, zoomed to suit how fast you're going, and with you sitting low
    /// on the screen rather than in the middle of it.
    ///
    /// The last part is the one that isn't obvious. A driver needs to see the road *ahead*, so
    /// Apple pushes the blue dot down toward the bottom of the map and gives the rest of the
    /// screen to what's coming. SwiftUI's `Map` has no content-inset API to do that with, so the
    /// camera is instead centred on a point projected up the road from where you actually are,
    /// which puts the dot below centre by the same amount.
    ///
    /// `northUp` is the compass escape hatch: it keeps the offset and the tilt but stops the map
    /// spinning, for someone who'd rather read it like a paper map.
    /// Whether the follow camera should behave like it's travelling a road — tilted into 3D with
    /// the zoom tied to speed. True for driving and cycling; false on foot or on a train, where a
    /// flat overhead view reads better and speed-based zoom just lurches.
    var navigationUsesRoadCamera = true
    /// Walking gets a closer flat camera than a train ride, which covers far more ground.
    var navigationIsWalking = false

    /// The camera a trip is followed from, as a value.
    ///
    /// Split out of `followUser` so the flight that drops you into navigation can aim at exactly
    /// the camera the trip will then hold. Two descriptions of "the driving camera" drifting
    /// apart is how you get a swoop that lands somewhere the first GPS fix immediately corrects.
    ///
    /// The heading here is the raw course; `followUser` is what rephrases it for continuity.
    func followCamera(
        at location: CLLocation,
        heading: CLLocationDirection,
        speed: CLLocationSpeed = 0,
        northUp: Bool = false,
        distanceToManeuver: CLLocationDistance? = nil
    ) -> MapCamera {
        let course = heading >= 0 ? heading : 0
        let distance = navigationUsesRoadCamera
            ? (Preferences.autoZoom() ? Self.followDistance(forSpeed: speed, distanceToManeuver: distanceToManeuver)
                                      : Self.fixedFollowDistance)
            : (navigationIsWalking ? 300 : 700)
        return MapCamera(
            centerCoordinate: Self.coordinate(
                from: location.coordinate,
                bearing: course,
                metres: distance * Self.lookAheadFraction
            ),
            distance: distance,
            heading: northUp ? 0 : course,
            pitch: navigationUsesRoadCamera ? Self.followPitch(distanceToManeuver: distanceToManeuver, speed: speed) : 0
        )
    }

    /// Apple drives in 3D and drops to a flat, overhead map for the turn: tilted, a junction is
    /// a sliver at the top of the screen; from above you can see which street is yours. Drivers
    /// who have timed it put the switch about 0.3 miles before a turn on local roads, with the
    /// map pulled back far enough to show the turn, and the tilt returning once the turn is
    /// made; on a fast road it stays in 3D until much closer. Apple documents none of this, so
    /// the distances below follow those reports and are tuning, not Apple's numbers.
    nonisolated static func followPitch(distanceToManeuver: CLLocationDistance?, speed: CLLocationSpeed = 0) -> CGFloat {
        guard let remaining = distanceToManeuver, remaining.isFinite, remaining >= 0 else { return tiltedPitch }
        return tiltedPitch * tilt(remaining: remaining, speed: speed)
    }

    /// 0 where the map is flat for a turn, 1 where it is fully tilted, eased between.
    nonisolated static func tilt(remaining: CLLocationDistance, speed: CLLocationSpeed) -> Double {
        let flat = flatWithin(forSpeed: speed), tilted = tiltedBeyond(forSpeed: speed)
        let t = min(max((remaining - flat) / (tilted - flat), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Further from the turn than this the map is fully tilted: 0.3 miles in town, shrinking to
    /// 230 m by motorway speed, where a slip road reads better in 3D and comes up fast.
    nonisolated static func tiltedBeyond(forSpeed speed: CLLocationSpeed) -> CLLocationDistance {
        let town = 14.0, fast = 25.0     // about 31 and 56 mph
        let v = min(max(speed.isFinite ? speed : 0, town), fast)
        return 480 - (v - town) / (fast - town) * 250
    }

    /// Closer to the turn than this the map is flat.
    nonisolated static func flatWithin(forSpeed speed: CLLocationSpeed) -> CLLocationDistance {
        tiltedBeyond(forSpeed: speed) * 0.7
    }

    func followUser(
        at location: CLLocation,
        heading: CLLocationDirection,
        speed: CLLocationSpeed = 0,
        northUp: Bool = false,
        distanceToManeuver: CLLocationDistance? = nil
    ) {
        let camera = followCamera(
            at: location, heading: heading, speed: speed, northUp: northUp,
            distanceToManeuver: distanceToManeuver
        )
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: camera.centerCoordinate,
                distance: camera.distance,
                heading: commanding(camera.heading),
                pitch: camera.pitch
            )
        )
    }

    /// How far up the road to place the centre of the camera, as a share of the camera's own
    /// distance.
    ///
    /// Empirical rather than derived: where a point lands on screen under a tilted camera depends
    /// on the field of view MapKit picks, which it doesn't expose. Measured against a real drive —
    /// at 0.35 the dot was pushed right to the bottom edge and spent half its time behind the
    /// arrival bar, which is worse than centring it. This sits it clear of that bar with the road
    /// ahead filling the rest, which is where Apple keeps it.
    static let lookAheadFraction = 0.18

    /// The one distance the road camera holds with Auto-Zoom off: about a town block's worth of
    /// junction detail ahead, the middle of the range `followDistance` moves through.
    static let fixedFollowDistance: Double = 600

    /// Apple pulls the camera back as you speed up — at 70mph the next turn is half a mile away
    /// and a 400m camera shows you nothing but tarmac, while in town that same camera is exactly
    /// right. Clamped at both ends so a bad speed reading can't throw the zoom.
    static func followDistance(
        forSpeed speed: CLLocationSpeed,
        distanceToManeuver: CLLocationDistance? = nil
    ) -> Double {
        let slow = 3.0    // ~7mph
        let fast = 30.0   // ~67mph
        let clamped = min(max(speed.isFinite && speed > 0 ? speed : slow, slow), fast)
        let t = (clamped - slow) / (fast - slow)
        let cruising = 350 + t * 750
        guard let remaining = distanceToManeuver, remaining.isFinite, remaining >= 0 else { return cruising }
        // Flat for a turn, the map is framed on the turn rather than on the speed: far enough
        // back that the junction is on screen (a flat map shows about half its camera distance
        // ahead of the car), closing in as the car does. In town that first pulls the map back,
        // as Apple's does, and then brings it in to junction detail.
        let framing = min(max(remaining * 2.15, 350), 1_100)
        return framing + (cruising - framing) * tilt(remaining: remaining, speed: speed)
    }

    /// The point `metres` along `bearing` from a coordinate, on a sphere.
    static func coordinate(
        from origin: CLLocationCoordinate2D,
        bearing: CLLocationDirection,
        metres: Double
    ) -> CLLocationCoordinate2D {
        guard metres > 0 else { return origin }
        let earthRadius = 6_371_000.0
        let angular = metres / earthRadius
        let bearingRadians = bearing * .pi / 180
        let lat1 = origin.latitude * .pi / 180
        let lon1 = origin.longitude * .pi / 180

        let lat2 = asin(
            sin(lat1) * cos(angular) + cos(lat1) * sin(angular) * cos(bearingRadians)
        )
        let lon2 = lon1 + atan2(
            sin(bearingRadians) * sin(angular) * cos(lat1),
            cos(angular) - sin(lat1) * sin(lat2)
        )
        return CLLocationCoordinate2D(
            latitude: lat2 * 180 / .pi,
            longitude: lon2 * 180 / .pi
        )
    }

    func resetHeading(from camera: MapCamera?) {
        guard let camera else { return }
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: camera.centerCoordinate,
                distance: camera.distance,
                heading: commanding(0, liveHeading: camera.heading),
                pitch: camera.pitch
            )
        )
    }

    /// Fires once, on the first fix of a session — the equivalent of Apple Maps opening already
    /// centred on you rather than on the last place you happened to be looking.
    var onFirstFix: (() -> Void)?

    /// For the debug launch camera: keeps the first fix from re-centring the map on the dot.
    func skipInitialCentering() {
        hasCenteredOnUser = true
    }

    private func centerOnUserLocation(_ location: CLLocation) {
        guard !hasCenteredOnUser else { return }
        hasCenteredOnUser = true
        lastCommandedHeading = 0
        // A 0.05° span is about 5km across — the neighbourhood two neighbourhoods over. Apple
        // opens at street level, close enough to read the road you're standing on.
        let span = 0.012
        if Preferences.prefers3DMap() {
            // Settings → Map View → 3D: open tilted, over about the same ground.
            cameraPosition = .camera(MapCamera(centerCoordinate: location.coordinate, distance: 1_300, heading: 0,
                                               pitch: Self.tiltedPitch))
            onFirstFix?()
            return
        }
        // Same centring as everywhere else, but taken straight off the span: this runs on the
        // first fix, before any camera has settled and told us metres-per-point.
        cameraPosition = .region(
            MKCoordinateRegion(
                center: CLLocationCoordinate2D(
                    latitude: location.coordinate.latitude - bottomInsetFraction * span / 2,
                    longitude: location.coordinate.longitude
                ),
                span: MKCoordinateSpan(latitudeDelta: span, longitudeDelta: span)
            )
        )
        onFirstFix?()
    }
}
