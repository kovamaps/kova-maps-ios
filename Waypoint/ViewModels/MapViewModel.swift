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

    init(locationManager: LocationManager = LocationManager()) {
        self.locationManager = locationManager
    }

    func start() async {
        locationManager.requestPermission()
        await locationManager.startUpdating { [weak self] location in
            self?.centerOnUserLocation(location)
            self?.onLocationUpdate?(location)
        }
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

    func centerCamera(on coordinate: CLLocationCoordinate2D) {
        lastCommandedHeading = 0
        cameraPosition = .region(
            MKCoordinateRegion(
                center: coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
            )
        )
    }

    func fitCamera(toRoute mapRect: MKMapRect) {
        lastCommandedHeading = 0
        cameraPosition = .rect(Self.rect(
            framing: mapRect,
            in: CGSize(width: viewportWidthPoints, height: viewportHeightPoints),
            bottomInsetFraction: bottomInsetFraction
        ))
    }

    /// The rect to hand MapKit so the route lands in the map you can actually see.
    ///
    /// `.rect` fits to the whole window, and the window isn't what's visible: the directions card
    /// covers the bottom half, the controls column sits down the right edge and the status bar and
    /// weather chip take the top. Handing it the bare route put the start of a trip under the
    /// buttons and the far end under the card. Apple frames the route into the exposed map with a
    /// margin all round, which is what this works out — the same route, grown to the window's
    /// shape with the route's centre sitting at the centre of the uncovered part.
    nonisolated static func rect(
        framing route: MKMapRect,
        in viewport: CGSize,
        bottomInsetFraction: Double
    ) -> MKMapRect {
        guard viewport.width > 0, viewport.height > 0, !route.isNull, route.size.width > 0 || route.size.height > 0 else {
            return route
        }
        let leading = 36.0, trailing = 76.0, top = 118.0
        let bottom = viewport.height * bottomInsetFraction + 28
        let visibleWidth = max(viewport.width - leading - trailing, 80)
        let visibleHeight = max(viewport.height - top - bottom, 80)
        // Map points per screen point. The floor keeps a one-block trip from zooming in past street
        // level (about 1.2m a point).
        let floor = MKMapPointsPerMeterAtLatitude(route.origin.coordinate.latitude) * 1.2
        let scale = max(route.size.width / visibleWidth, route.size.height / visibleHeight, floor)
        return MKMapRect(
            x: route.midX - (leading + visibleWidth / 2) * scale,
            y: route.midY - (top + visibleHeight / 2) * scale,
            width: viewport.width * scale,
            height: viewport.height * scale
        )
    }

    // MARK: Fitting the user into the part of the map you can actually see

    /// The share of the viewport the search sheet is covering, 0...1.
    ///
    /// The map fills the whole window and the sheet floats over the bottom of it, so centring on
    /// the window centre parks the blue dot down at the sheet's edge — which is what ours did,
    /// and is not where Apple puts you. Apple centres you in the *exposed* map. Set by
    /// `MapScreen` as the sheet moves between detents.
    var bottomInsetFraction: Double = 0
    /// Ground metres per screen point at the current zoom, and the viewport's height — together
    /// they turn "half the covered height, in points" into a distance to shift the camera by.
    var metresPerPoint: Double = 1
    var viewportHeightPoints: Double = 0
    var viewportWidthPoints: Double = 0

    /// How far to drop the camera centre below the user so they come to rest in the middle of the
    /// visible map. Half the covered height, because moving the centre down by *h* moves the user
    /// up by *h*.
    private var centringOffsetMetres: Double {
        guard bottomInsetFraction > 0.01, viewportHeightPoints > 0, metresPerPoint > 0 else { return 0 }
        return bottomInsetFraction * viewportHeightPoints / 2 * metresPerPoint
    }

    /// The coordinate to hand the camera so that `coordinate` itself lands in the middle of the
    /// exposed map rather than the middle of the window. `heading` is where the camera is
    /// pointing, since "down the screen" is only due south on a north-up map.
    private func centred(on coordinate: CLLocationCoordinate2D,
                         heading: CLLocationDirection) -> CLLocationCoordinate2D {
        let offset = centringOffsetMetres
        guard offset > 1 else { return coordinate }
        return Self.coordinate(from: coordinate, bearing: heading + 180, metres: offset)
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
        let newPitch: CGFloat = camera.pitch > 1 ? 0 : 55
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: camera.centerCoordinate,
                distance: camera.distance,
                heading: camera.heading,
                pitch: newPitch
            )
        )
    }

    /// Resets pitch to flat 2D when exiting directions or navigation.
    func resetTo2D(from camera: MapCamera?) {
        guard let camera, camera.pitch > 1 else { return }
        lastCommandedHeading = camera.heading
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: camera.centerCoordinate,
                distance: camera.distance,
                heading: camera.heading,
                pitch: 0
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
        let heading = commanding(0, liveHeading: camera?.heading)
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: centred(on: location.coordinate, heading: heading),
                distance: usefulRange.contains(distance) ? distance : 1_200,
                heading: heading,
                pitch: camera?.pitch ?? 0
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
                centerCoordinate: centred(on: location.coordinate, heading: resolved),
                distance: camera?.distance ?? 1000,
                heading: resolved,
                pitch: camera?.pitch ?? 0
            )
        )
    }

    /// Leaving compass mode: swing back to north-up over the user without throwing away their
    /// zoom, which `recenterOnUser`'s fixed 0.01° span was doing.
    func straightenToNorth(at location: CLLocation, camera: MapCamera?) {
        let heading = commanding(0, liveHeading: camera?.heading)
        cameraPosition = .camera(
            MapCamera(
                centerCoordinate: centred(on: location.coordinate, heading: heading),
                distance: camera?.distance ?? 1000,
                heading: heading,
                pitch: camera?.pitch ?? 0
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
                centerCoordinate: centred(on: location.coordinate, heading: heading),
                distance: camera?.distance ?? 1000,
                heading: heading,
                pitch: camera?.pitch ?? 0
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
            ? Self.followDistance(forSpeed: speed, distanceToManeuver: distanceToManeuver)
            : (navigationIsWalking ? 300 : 700)
        return MapCamera(
            centerCoordinate: Self.coordinate(
                from: location.coordinate,
                bearing: course,
                metres: distance * Self.lookAheadFraction
            ),
            distance: distance,
            heading: northUp ? 0 : course,
            pitch: navigationUsesRoadCamera ? 55 : 0
        )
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
        // Eases in toward junction detail over the last 300m; product tuning, not measured from Apple.
        let approach = min(remaining / 300, 1)
        let eased = approach * approach * (3 - 2 * approach)
        return 350 + (cruising - 350) * eased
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

    private func centerOnUserLocation(_ location: CLLocation) {
        guard !hasCenteredOnUser else { return }
        hasCenteredOnUser = true
        lastCommandedHeading = 0
        // A 0.05° span is about 5km across — the neighbourhood two neighbourhoods over. Apple
        // opens at street level, close enough to read the road you're standing on.
        let span = 0.012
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
