import CoreLocation
import XCTest
@testable import Waypoint

/// Drives synthetic traces through the trip, with faults injected: GPS beside the road (the
/// Verrazzano case), poor accuracy, slow and fast fix rates, a tunnel, a cloverleaf, an
/// out-and-back route, a divided-median left, an exit with a fork just after, and a genuinely
/// missed exit. Each checks where the puck is drawn, that no step is skipped, that the puck does
/// not hop on and off the line, and how many reroutes were asked for.
@MainActor
final class NavigationReplayTests: XCTestCase {
    private let origin = CLLocationCoordinate2D(latitude: 40.60, longitude: -74.05)
    private let base = Date(timeIntervalSince1970: 2_000_000_000)

    // MARK: Geometry in local metres

    private func at(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: origin.latitude + north / 111_320,
                               longitude: origin.longitude + east / (111_320 * cos(origin.latitude * .pi / 180)))
    }

    /// A path through local points, measured, so a car can be placed on it by distance.
    private struct Path {
        let points: [(e: Double, n: Double)]
        let along: [Double]
        init(_ points: [(Double, Double)]) {
            self.points = points.map { (e: $0.0, n: $0.1) }
            var along = [0.0]
            for (a, b) in zip(points, points.dropFirst()) { along.append(along.last! + hypot(b.0 - a.0, b.1 - a.1)) }
            self.along = along
        }
        var length: Double { along.last ?? 0 }
        /// Position, and the compass bearing of travel there.
        func position(at s: Double) -> (e: Double, n: Double, bearing: Double) {
            let s = min(max(s, 0), length)
            var i = 0
            while i < along.count - 2, along[i + 1] < s { i += 1 }
            let a = points[i], b = points[i + 1]
            let span = along[i + 1] - along[i]
            let t = span > 0 ? (s - along[i]) / span : 0
            let bearing = (atan2(b.e - a.e, b.n - a.n) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
            return (a.e + (b.e - a.e) * t, a.n + (b.n - a.n) * t, bearing)
        }
    }

    /// Points every `step` metres round an arc, for curves and loops.
    private func arc(centre: (Double, Double), radius: Double, from: Double, to: Double, step: Double = 10) -> [(Double, Double)] {
        let sweep = to - from
        let count = max(2, Int(abs(sweep) * .pi / 180 * radius / step))
        return (0...count).map { i in
            let angle = (from + sweep * Double(i) / Double(count)) * .pi / 180
            return (centre.0 + radius * sin(angle), centre.1 + radius * cos(angle))
        }
    }

    /// A route along `path`, with a vertex every 10 m as providers' lines have where steps
    /// join (a step's start is always a vertex of the line).
    private func route(_ path: Path, steps: [(String, Double, String?)]) -> RouteOption {
        var marks = Set(stride(from: 0.0, through: path.length, by: 10).map { $0 })
        marks.formUnion(path.along)
        marks.formUnion(steps.map(\.1))
        let coordinates = marks.sorted().map { s -> CLLocationCoordinate2D in let p = path.position(at: s); return at(p.e, p.n) }
        var option = RouteOption(coordinates: coordinates, travelTime: path.length / 15,
                                 distanceMeters: path.length, summary: "Replay", transitSteps: [])
        option.steps = steps.map { instruction, s, maneuver in
            let p = path.position(at: s)
            return RouteStep(instruction: instruction, distanceMeters: 0, startCoordinate: at(p.e, p.n), maneuver: maneuver)
        }
        return option
    }

    func testDrivingJunctionAndDistance() {
        let corner = Path([(0, 0), (200, 0), (200, 400)])
        let r = route(corner, steps: [("Turn left onto Pine", 0, nil), ("Continue", 200, nil), ("Arrive", 600, nil)])
        let nav = NavigationViewModel()
        nav.coastsAutomatically = false
        nav.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        XCTAssertEqual(nav.distanceToNextManeuver ?? -1, 200, accuracy: 2)
        nav.reroute(to: route(straight, steps: [("Go", 0, nil), ("Turn", 350, nil)]))
        XCTAssertEqual(nav.distanceToNextManeuver ?? -1, 350, accuracy: 2)
        let turned = replay(r, trace(corner, speed: { _ in 10 }, hz: 1, duration: 24)) { t, model in
            if t < 19.9 { XCTAssertEqual(model.currentStepIndex, 0) }
        }
        XCTAssertEqual(turned.1.currentStepIndex, 1)
        var distances = [Double]()
        let missed = replay(r, trace(straight, speed: { _ in 10 }, hz: 1, duration: 30)) { t, model in
            if t > 26, let distance = model.distanceToNextManeuver { distances.append(distance) }
        }
        XCTAssertEqual(missed.1.currentStepIndex, 0)
        XCTAssertGreaterThan((distances.last ?? 0) - (distances.first ?? 0), 15)
    }

    func testSnappedNoiseKeepsRoadDistanceAroundBend() {
        let path = Path([(0, 0), (400, 0), (400, 400), (800, 400)])
        let r = route(path, steps: [("Turn", 0, nil), ("Continue", 800, nil)])
        for (count, offset) in [(1, 70.0), (3, 45.0)] {
            let faults = Faults(offset: { (10..<(10 + Double(count))).contains($0.rounded()) ? offset : 0 })
            let fixes = trace(path, speed: { _ in 15 }, hz: 1, duration: 15, faults: faults)
            var samples = 0
            _ = replay(r, fixes) { t, nav in
                guard (9...14).contains(t), t.rounded() == t else { return }
                samples += 1
                XCTAssertTrue(nav.isSnapped)
                XCTAssertEqual(nav.distanceToNextManeuver ?? -1, 800 - 15 * t, accuracy: 6)
            }
            XCTAssertEqual(samples, 6)
        }
    }

    func testArrivalShowsShortFinalLegAtAnnouncement() {
        let path = Path([(0, 0), (200, 0), (200, 12)])
        let r = route(path, steps: [("Turn left", 0, nil), ("Finish on Pine", 200, nil)])
        let fixes = trace(path, speed: { _ in 5 }, hz: 1, duration: 44)
        let result = replay(r, fixes) { _, nav in
            if nav.hasAnnouncedArrival { XCTAssertEqual(nav.currentStepIndex, 1) }
        }
        XCTAssertTrue(result.0.arrived)
    }

    func testParkingBeforeFinalCornerWithTrustedGPS() {
        assertParkingArrival(garage: false)
    }

    func testParkingInGarageWithoutConfirmedFinalTurn() {
        assertParkingArrival(garage: true)
    }

    private func assertParkingArrival(garage: Bool) {
        // Just outside the 30 m arrival radius on the last reliable garage fix.
        // Weak fixes carry the puck forward but cannot confirm the turn.
        let leg = garage ? 28.0 : 20.0
        let path = Path([(0, 0), (200, 0), (200, leg)])
        let r = route(path, steps: [("Turn left", 0, nil), ("Finish on Pine", 200, nil)])
        let nav = NavigationViewModel()
        nav.coastsAutomatically = false
        var now = base
        nav.clock = { now }
        var instructions = [String]()
        nav.onAnnouncement = { [weak nav] text in
            if text.hasPrefix("You have arrived") {
                instructions.append(nav?.currentStep?.instruction ?? "")
                XCTAssertNil(nav?.distanceToNextManeuver)
            }
        }
        nav.start(route: r, destinationName: "Parking", destinationCoordinate: at(200, leg))
        func fix(_ second: Double, _ east: Double, _ north: Double, accuracy: Double, speed: Double) {
            now = base.addingTimeInterval(second)
            nav.update(with: CLLocation(coordinate: at(east, north), altitude: 0, horizontalAccuracy: accuracy,
                verticalAccuracy: 5, course: accuracy > 50 ? -1 : 90, courseAccuracy: 2,
                speed: speed, speedAccuracy: 0.5, timestamp: now))
        }
        fix(0, 176, 0, accuracy: 5, speed: 4)
        if garage {
            fix(5, 196, 0, accuracy: 5, speed: 4)
            XCTAssertFalse(nav.hasArrived)
            for second in 6...25 {
                fix(Double(second), 200, 5, accuracy: 100, speed: second < 10 ? 4 : 0)
                if second < 20 { XCTAssertFalse(nav.hasAnnouncedArrival) }
            }
        } else {
            fix(5, 195, 0, accuracy: 5, speed: 0)
            XCTAssertTrue(nav.hasAnnouncedArrival)
            for second in 6...35 { fix(Double(second), 195, 0, accuracy: 5, speed: 0) }
        }
        XCTAssertTrue(nav.hasArrived)
        XCTAssertEqual(instructions, ["Finish on Pine"])
        XCTAssertEqual(nav.currentStepIndex, 1)
    }

    // MARK: Traces

    private struct Faults {
        /// Metres to the left of travel the fix is put, by time.
        var offset: (Double) -> Double = { _ in 0 }
        var accuracy: (Double) -> Double = { _ in 5 }
        /// No fix at this time (a tunnel).
        var dropped: (Double) -> Bool = { _ in false }
        /// Report no speed or course (some fixes carry none).
        var noSpeed = false
    }

    private struct Fix {
        let time: Double
        let location: CLLocation
        let truth: CLLocationCoordinate2D
    }

    /// Drives `path` at `speed(t)` and samples it at `hz`, with seeded noise of half the stated
    /// accuracy either side.
    private func trace(_ path: Path, speed: (Double) -> Double, hz: Double, duration: Double, faults: Faults = Faults()) -> [Fix] {
        var fixes: [Fix] = []
        var s = 0.0, t = 0.0, nextFix = 0.0
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func noise() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(1 << 53) * 2 - 1
        }
        let dt = 0.05
        while t <= duration {
            if t + 1e-9 >= nextFix {
                nextFix += 1 / hz
                if !faults.dropped(t) {
                    let p = path.position(at: s)
                    let accuracy = faults.accuracy(t)
                    let left = faults.offset(t) + noise() * accuracy * 0.5
                    let radians = p.bearing * .pi / 180
                    // Left of travel is (-cos, +sin) in east/north.
                    let e = p.e - cos(radians) * left + noise() * accuracy * 0.2
                    let n = p.n + sin(radians) * left + noise() * accuracy * 0.2
                    let v = speed(t)
                    let location = CLLocation(coordinate: at(e, n), altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                                              course: faults.noSpeed ? -1 : (p.bearing + noise() * 3 + 360).truncatingRemainder(dividingBy: 360),
                                              speed: faults.noSpeed ? -1 : v,
                                              timestamp: base.addingTimeInterval(t))
                    fixes.append(Fix(time: t, location: location, truth: at(p.e, p.n)))
                }
            }
            s += speed(t) * dt
            t += dt
        }
        return fixes
    }

    // MARK: Replay

    private struct Outcome {
        var steps: [Int] = []
        var snapToggles = 0
        var reroutes = 0
        var spoken: [String] = []
        /// (time, metres between where the puck is drawn and the truth)
        var errors: [(time: Double, metres: Double)] = []
        var remaining: [(time: Double, metres: Double)] = []
        var arrived = false
        func maxError(after time: Double, before end: Double = .infinity) -> Double {
            errors.filter { $0.time >= time && $0.time <= end }.map(\.metres).max() ?? 0
        }
    }

    /// Feeds the fixes in time order, ticking the dead-reckoning clock twice a second between
    /// them as the app's timer does.
    /// `delay`: seconds each fix arrives after its own timestamp (delivery lag).
    private struct Delay {
        var seconds: (Double) -> Double
        static var none: Delay { Delay { _ in 0 } }
    }

    private func replay(_ route: RouteOption, _ fixes: [Fix], until end: Double? = nil, delay: Delay = .none,
                        observe: ((Double, NavigationViewModel) -> Void)? = nil) -> (Outcome, NavigationViewModel) {
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        var outcome = Outcome()
        navigation.onAnnouncement = { outcome.spoken.append($0) }
        navigation.start(route: route, destinationName: "End", destinationCoordinate: route.coordinates.last!)
        outcome.steps = [navigation.currentStepIndex]
        var snapped = navigation.isSnapped
        let finish = end ?? ((fixes.last?.time ?? 0) + 3)
        var index = 0
        var t = 0.0
        var lastTruth = fixes.first?.truth
        while t <= finish {
            now = base.addingTimeInterval(t)
            var fed = false
            while index < fixes.count, fixes[index].time + delay.seconds(fixes[index].time) <= t + 1e-9 {
                navigation.update(with: fixes[index].location)
                lastTruth = fixes[index].truth
                index += 1
                fed = true
            }
            if !fed { navigation.coast(at: now) }
            if navigation.isSnapped != snapped { outcome.snapToggles += 1; snapped = navigation.isSnapped }
            if outcome.steps.last != navigation.currentStepIndex { outcome.steps.append(navigation.currentStepIndex) }
            if fed, let truth = lastTruth, let vehicle = navigation.vehicle {
                let error = CLLocation(latitude: vehicle.coordinate.latitude, longitude: vehicle.coordinate.longitude)
                    .distance(from: CLLocation(latitude: truth.latitude, longitude: truth.longitude))
                outcome.errors.append((t, error))
            }
            outcome.remaining.append((t, navigation.remainingDistance))
            observe?(t, navigation)
            t += 0.5
        }
        outcome.reroutes = navigation.offRouteRerouteCount
        outcome.arrived = navigation.hasAnnouncedArrival
        return (outcome, navigation)
    }

    private var straight: Path { Path([(0, 0), (3_000, 0)]) }

    // MARK: Lateral offset (Verrazzano)

    /// GPS a steady 50, 150 or 300 m to one side of the bridge after coming out of the
    /// approach tunnel, keeping pace with the car: the car is on the route. No reroute, the
    /// puck stays on the line and does not toggle, and progress keeps up with the car.
    func testSteadyLateralOffsetKeepsTheCarOnTheRoute() {
        for offset in [50.0, 150.0, 300.0] {
            let path = straight
            let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
            let fixes = trace(path, speed: { _ in 25 }, hz: 1, duration: 100, faults: Faults(
                offset: { $0 > 30 ? offset : 0 },
                dropped: { $0 > 16 && $0 < 30 }))
            let (outcome, navigation) = replay(r, fixes, until: 100)
            XCTAssertEqual(outcome.reroutes, 0, "offset \(offset): no reroute")
            XCTAssertTrue(navigation.isSnapped, "offset \(offset): drawn on the route")
            XCTAssertLessThanOrEqual(outcome.snapToggles, 1, "offset \(offset): never released and re-snapped")
            // Along the road the puck keeps up with the car: within 60 m once settled.
            let along = outcome.errors.filter { $0.time > 36 }.map(\.metres)
            XCTAssertLessThan(along.max() ?? 0, 60, "offset \(offset)")
            XCTAssertEqual(navigation.remainingDistance, 3_000 - 25 * 100, accuracy: 80, "offset \(offset)")
        }
    }

    // MARK: Accuracy

    /// Good, ordinary and useless accuracy. Fixes at 150 m are not used to move the trip or take
    /// it off the route; the car is carried along by dead reckoning through them.
    func testAccuracyFiveThirtyAndOneFiftyMetres() {
        for accuracy in [5.0, 30.0, 150.0] {
            let path = straight
            let r = route(path, steps: [("Head east", 0, nil), ("Turn left", 1_500, "TURN_LEFT"), ("Arrive", 3_000, nil)])
            let fixes = trace(path, speed: { _ in 20 }, hz: 1, duration: 100, faults: Faults(
                accuracy: { $0 > 20 && $0 < 45 ? accuracy : 5 }))
            let (outcome, navigation) = replay(r, fixes)
            XCTAssertEqual(outcome.reroutes, 0, "accuracy \(accuracy)")
            XCTAssertEqual(outcome.steps, [0, 1, 2].filter { $0 <= navigation.currentStepIndex }, "accuracy \(accuracy): no step skipped")
            XCTAssertEqual(outcome.snapToggles, 1, "accuracy \(accuracy): snapped once, never released")
            XCTAssertLessThan(outcome.maxError(after: 2), accuracy > 60 ? 60 : max(30, accuracy), "accuracy \(accuracy)")
        }
    }

    // MARK: Fix rates

    /// An L-shaped drive with three turns at one fix every five seconds, one a second and five
    /// a second: every step in order, no reroute, the puck held on the line.
    func testSlowNormalAndFastFixRates() {
        let path = Path([(0, 0), (800, 0), (800, 800), (1_600, 800), (1_600, 1_400)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn left", 800, "TURN_LEFT"),
                                    ("Turn right", 1_600, "TURN_RIGHT"), ("Turn left", 2_400, "TURN_LEFT"), ("Arrive", 3_000, nil)])
        for hz in [0.2, 1.0, 5.0] {
            let fixes = trace(path, speed: { _ in 15 }, hz: hz, duration: 3_000 / 15 + 15)
            let (outcome, _) = replay(r, fixes)
            XCTAssertEqual(outcome.steps, [0, 1, 2, 3, 4], "\(hz) Hz: every step, in order")
            XCTAssertEqual(outcome.reroutes, 0, "\(hz) Hz")
            XCTAssertEqual(outcome.snapToggles, 1, "\(hz) Hz: no snap toggling")
            XCTAssertLessThan(outcome.maxError(after: 6), hz < 1 ? 45 : 20, "\(hz) Hz")
            for turn in ["Turn left", "Turn right"] {
                XCTAssertTrue(outcome.spoken.contains { $0.hasSuffix(turn) }, "\(hz) Hz: \(turn) announced")
            }
        }
    }

    // MARK: Tunnel

    /// A minute with no fixes: the trip is carried along at the last speed, the distance to the
    /// turn keeps counting down, and the first fix after puts it right without a reroute.
    func testSixtySecondTunnelIsDeadReckoned() {
        let path = Path([(0, 0), (4_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 2_500, "TURN_RIGHT"), ("Arrive", 4_000, nil)])
        let fixes = trace(path, speed: { _ in 20 }, hz: 1, duration: 150, faults: Faults(dropped: { $0 > 30 && $0 < 90 }))
        var inTunnel: [Double] = []
        var toTurn: [Double] = []
        let (outcome, navigation) = replay(r, fixes) { t, navigation in
            if t > 32, t < 88 {
                inTunnel.append(navigation.remainingDistance)
                if let d = navigation.distanceToNextManeuver { toTurn.append(d) }
            }
        }
        XCTAssertEqual(outcome.reroutes, 0)
        XCTAssertLessThan(inTunnel.last ?? .infinity, (inTunnel.first ?? 0) - 1_000, "dead reckoned through the tunnel")
        XCTAssertTrue(zip(toTurn, toTurn.dropFirst()).allSatisfy { $0 >= $1 }, "the turn keeps counting down")
        XCTAssertLessThan(outcome.maxError(after: 92), 30, "corrected after the tunnel")
        XCTAssertEqual(outcome.snapToggles, 1)
        XCTAssertEqual(outcome.steps, [0, 1, 2].filter { $0 <= navigation.currentStepIndex })
    }

    /// Stopped in the tunnel: dead reckoning runs ahead, and the first fix after pulls the trip
    /// back, with the step it ran past put back too.
    func testTunnelOvershootIsPulledBack() {
        let path = Path([(0, 0), (4_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 1_300, "TURN_RIGHT"), ("Arrive", 4_000, nil)])
        let speed: (Double) -> Double = { $0 > 35 && $0 < 80 ? 0 : 20 }
        let fixes = trace(path, speed: speed, hz: 1, duration: 120, faults: Faults(dropped: { $0 > 30 && $0 < 85 }))
        var stepAfterExit = -1
        let (outcome, _) = replay(r, fixes, until: 86) { t, navigation in
            if t == 86 { stepAfterExit = navigation.currentStepIndex }
        }
        XCTAssertEqual(outcome.reroutes, 0)
        XCTAssertLessThan(outcome.maxError(after: 85.5), 40, "the first fix after the tunnel corrects the overshoot")
        XCTAssertEqual(stepAfterExit, 0, "the turn not yet reached is back on the banner")
    }

    // MARK: Cloverleaf

    /// A cloverleaf loop: the ramp curls round under the road it came from. Progress only ever
    /// moves forward and the puck stays on the ramp, not the road above.
    func testCloverleafLoopIsFollowedWithoutJumping() {
        // East along y = 0, then a loop ramp turning right through 270 degrees round (500, -60),
        // coming out heading north across where it started, then north.
        var points: [(Double, Double)] = [(0, 0), (500, 0)]
        points += arc(centre: (500, -60), radius: 60, from: 0, to: 270).dropFirst()
        points += [(440, 300), (440, 900)]
        let path = Path(points)
        let r = route(path, steps: [("Head east", 0, nil), ("Take the ramp", 500, "RAMP_RIGHT"), ("Arrive", path.length, nil)])
        let fixes = trace(path, speed: { _ in 12 }, hz: 1, duration: path.length / 12 + 5, faults: Faults(accuracy: { _ in 10 }))
        let (outcome, _) = replay(r, fixes)
        XCTAssertEqual(outcome.reroutes, 0)
        XCTAssertEqual(outcome.steps, [0, 1, 2])
        XCTAssertTrue(zip(outcome.remaining, outcome.remaining.dropFirst()).allSatisfy { $0.metres >= $1.metres - 5 },
                      "progress never jumps back")
        XCTAssertLessThan(outcome.maxError(after: 3), 30)
        XCTAssertEqual(outcome.snapToggles, 1)
    }

    // MARK: Out and back

    /// Out and back along the same road to a point near the start: the first fix is matched to
    /// the start, not the end; the way back is matched by direction; arrival only at the end.
    func testOutAndBackIsMatchedByDirection() {
        let path = Path([(0, 0), (1_000, 0), (1_000, 12), (0, 12), (0, 30)])
        let r = route(path, steps: [("Head east", 0, nil), ("Make a U-turn", 1_000, "UTURN_LEFT"),
                                    ("Turn right", 2_012, "TURN_RIGHT"), ("Arrive", path.length, nil)])
        var arrivedEarly = false
        let fixes = trace(path, speed: { _ in 14 }, hz: 1, duration: path.length / 14 + 25, faults: Faults(accuracy: { _ in 10 }))
        let (outcome, _) = replay(r, fixes) { t, navigation in
            if t < path.length / 14 - 10, navigation.hasAnnouncedArrival { arrivedEarly = true }
        }
        XCTAssertFalse(arrivedEarly, "the start of a round trip is not its end")
        XCTAssertEqual(outcome.spoken.last, "You have arrived at End")
        XCTAssertTrue(outcome.arrived)
        XCTAssertEqual(outcome.steps, [0, 1, 2, 3])
        XCTAssertEqual(outcome.reroutes, 0)
        XCTAssertLessThan(outcome.maxError(after: 2), 25)
    }

    // MARK: Divided median left

    /// A left turn across a divided road: the route crosses the first carriageway, the median,
    /// and turns onto the far one. Both halves are one turn; nothing is skipped or repeated.
    func testDividedMedianLeftTurn() {
        let path = Path([(0, 0), (0, 600), (0, 620), (-800, 620)])
        let r = route(path, steps: [("Head north", 0, nil), ("Turn left", 610, "TURN_LEFT"), ("Arrive", path.length, nil)])
        let fixes = trace(path, speed: { $0 > 35 && $0 < 45 ? 5 : 14 }, hz: 1, duration: 120, faults: Faults(accuracy: { _ in 8 }))
        let (outcome, _) = replay(r, fixes)
        XCTAssertEqual(outcome.steps, [0, 1, 2])
        XCTAssertEqual(outcome.spoken.filter { $0 == "Turn left" }.count, 1, "said once, at the turn")
        XCTAssertEqual(outcome.reroutes, 0)
    }

    // MARK: Exit, then a fork

    /// An exit and a fork 300 m after it, with a ten-second gap in fixes straddling both: the
    /// banner moves past both, and a maneuver already well behind is not said late.
    func testExitThenForkAfterAGapAdvancesBothWithoutLateSpeech() {
        let path = Path([(0, 0), (1_000, 0), (1_300, -60), (2_400, -60)])
        let r = route(path, steps: [("Head east", 0, nil), ("Take the exit", 1_000, "RAMP_RIGHT"),
                                    ("Keep left at the fork", 1_306, "FORK_LEFT"), ("Arrive", path.length, nil)])
        let fixes = trace(path, speed: { _ in 30 }, hz: 1, duration: 90, faults: Faults(dropped: { $0 > 32 && $0 < 46 }))
        let (outcome, _) = replay(r, fixes)
        XCTAssertEqual(outcome.reroutes, 0)
        // Dead reckoning carries the car through the gap, so the steps still go one at a time.
        XCTAssertEqual(outcome.steps, [0, 1, 2, 3])
        XCTAssertEqual(outcome.spoken.filter { $0 == "Take the exit" }.count, 1)
    }

    /// The same pair passed with no dead reckoning (a long gap at a stop-start crawl): both
    /// steps advance on one fix, and neither is said, since both are behind.
    func testManeuversPassedDuringAGapAreNotSpoken() {
        let path = Path([(0, 0), (1_000, 0), (1_300, -60), (2_400, -60)])
        let r = route(path, steps: [("Head east", 0, nil), ("Take the exit", 1_000, "RAMP_RIGHT"),
                                    ("Keep left at the fork", 1_306, "FORK_LEFT"), ("Arrive", path.length, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        var spoken: [String] = []
        navigation.onAnnouncement = { spoken.append($0) }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        func fix(_ s: Double, _ t: Double) {
            now = base.addingTimeInterval(t)
            let p = path.position(at: s)
            navigation.update(with: CLLocation(coordinate: at(p.e, p.n), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: p.bearing, speed: 0.5, timestamp: now))
        }
        fix(900, 0)
        XCTAssertEqual(navigation.currentStepIndex, 0)
        // Seventy seconds later (a jam, no fixes, too slow to dead reckon), 300 m past the fork.
        fix(1_600, 70)
        XCTAssertEqual(navigation.currentStepIndex, 2, "both maneuvers passed on one fix")
        XCTAssertFalse(spoken.contains("Take the exit"), "not said 600 m late: \(spoken)")
        XCTAssertFalse(spoken.contains("Keep left at the fork"), "not said 300 m late: \(spoken)")
    }

    // MARK: Missed exit

    /// The route takes the exit; the car carries on along the highway. One reroute, the puck
    /// leaves the line, and lane arrows for the exit no longer apply.
    func testGenuineMissedExitReroutesOnce() {
        let routePath = Path([(0, 0), (1_000, 0), (1_400, -230), (2_000, -230)])
        let r = route(routePath, steps: [("Head east", 0, nil), ("Take the exit", 1_000, "RAMP_RIGHT"), ("Arrive", routePath.length, nil)])
        let drive = Path([(0, 0), (2_500, 0)])
        let fixes = trace(drive, speed: { _ in 25 }, hz: 1, duration: 60, faults: Faults(accuracy: { _ in 6 }))
        var firstReroute: Double?
        let (outcome, navigation) = replay(r, fixes) { t, navigation in
            if firstReroute == nil, navigation.offRouteRerouteCount > 0 { firstReroute = t }
        }
        XCTAssertEqual(outcome.reroutes, 1, "asked once (the cooldown holds the rest; the stub finds no route)")
        let divergence = 1_000.0 / 25
        XCTAssertNotNil(firstReroute)
        XCTAssertLessThan((firstReroute ?? 99) - divergence, 9, "rerouted within a few seconds of leaving")
        XCTAssertGreaterThan(firstReroute ?? 0, divergence + 2, "not before the evidence")
        XCTAssertFalse(navigation.isSnapped)
        XCTAssertFalse(navigation.isOnRouteForGuidance, "the exit's lanes no longer apply")
    }

    // MARK: Lanes keyed to the step

    /// The lane row's latch belongs to one trip and step: on within range, held while slowing,
    /// off at the next step (so the exit's row never labels the fork), and off the moment a fix
    /// says the car may have missed the turn.
    func testLaneRowIsLatchedPerStep() {
        let lanes = LaneGuidanceService()
        let trip = UUID()
        lanes.updateVisibility(tripID: trip, step: 1, distance: 700, speed: 25, suppressed: false)
        XCTAssertEqual(lanes.shownKey, .init(trip: trip, step: 1), "on at 700 m at highway speed")
        lanes.updateVisibility(tripID: trip, step: 1, distance: 600, speed: 8, suppressed: false)
        XCTAssertEqual(lanes.shownKey, .init(trip: trip, step: 1), "held while slowing for the exit")
        lanes.updateVisibility(tripID: trip, step: 2, distance: 290, speed: 20, suppressed: false)
        XCTAssertEqual(lanes.shownKey, .init(trip: trip, step: 2), "the fork's own row, not the exit's")
        XCTAssertNil(lanes.visibleLanes(forTrip: trip, step: 1))
        lanes.updateVisibility(tripID: trip, step: 2, distance: 280, speed: 20, suppressed: true)
        XCTAssertNil(lanes.shownKey, "a missed turn takes the row down")
        lanes.updateVisibility(tripID: trip, step: 2, distance: 600, speed: 8, suppressed: false)
        XCTAssertNil(lanes.shownKey, "not on again beyond 400 m at town speed")
    }

    // MARK: Freshness and order

    /// One stream for the phone and the car: a fix no newer than the last, or over ten seconds
    /// old, is not taken; an impossible jump is refused twice and believed the third time.
    func testStaleOutOfOrderAndJumpingFixesAreScreened() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        func fix(_ e: Double, _ n: Double, at t: Double, clock: Double? = nil) {
            now = base.addingTimeInterval(clock ?? t)
            navigation.update(with: CLLocation(coordinate: at(e, n), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 20, timestamp: base.addingTimeInterval(t)))
        }
        fix(0, 0, at: 0, clock: 30)
        XCTAssertNil(navigation.matchedCoordinate, "a first fix 30 s old is not matched")
        XCTAssertFalse(navigation.isSnapped)
        XCTAssertNotNil(navigation.currentLocation, "but it is where a stop added before moving is routed from")
        // Metres here are flat-earth; the route measures on the map's projection, a percent off.
        fix(600, 0, at: 30)
        let first = navigation.remainingDistance
        XCTAssertEqual(first, 2_400, accuracy: 30)
        fix(580, 0, at: 29)
        XCTAssertEqual(navigation.remainingDistance, first, accuracy: 0.01, "an older fix arriving late is dropped")
        fix(620, 0, at: 31)
        let second = navigation.remainingDistance
        XCTAssertEqual(first - second, 20, accuracy: 2)
        // 900 m in a second: refused; the next fix agrees with it, so both are the truth.
        fix(1_520, 0, at: 32)
        XCTAssertEqual(navigation.remainingDistance, second, accuracy: 0.01)
        fix(1_540, 0, at: 33)
        XCTAssertEqual(second - navigation.remainingDistance, 920, accuracy: 15, "a second fix agreeing with the jump is believed")
        // A lone outlier and back: refused, and the next fix (agreeing with the old track) taken.
        let third = navigation.remainingDistance
        fix(2_500, 400, at: 34)
        XCTAssertEqual(navigation.remainingDistance, third, accuracy: 0.01)
        fix(1_580, 0, at: 35)
        XCTAssertEqual(third - navigation.remainingDistance, 40, accuracy: 10)
    }

    /// Trip history: a trip ended before arriving is not kept; one that arrives is, with its
    /// stops, before the arrival is announced.
    func testHistoryRequiresArrivalAndKeepsConfirmedStops() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = URL.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let history = TripHistory(scope: .guest, directory: dir, defaults: defaults)
        history.setEnabled(true)
        let navigation = NavigationViewModel(history: history)
        navigation.coastsAutomatically = false
        let path = Path([(0, 0), (500, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 500, nil)])
        navigation.start(route: r, destinationName: "Canceled", destinationCoordinate: at(500, 0))
        navigation.end()
        XCTAssertTrue(history.trips.isEmpty)
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "Garage", destinationCoordinate: at(500, 0),
                         intermediateStops: [at(200, 0)])
        var recordedAtAnnouncement: [String]?
        navigation.onAnnouncement = { message in
            if message.hasPrefix("You have arrived") {
                recordedAtAnnouncement = history.trips.map(\.name)
            }
        }
        for (t, east) in [(0.0, 400.0), (8, 480), (12, 481), (19, 481)] {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(east, 0), altitude: 0,
                                               horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: t == 0 ? 10 : 0, timestamp: now))
        }
        navigation.end()
        XCTAssertEqual(recordedAtAnnouncement, ["Garage"])
        XCTAssertEqual(history.trips.map(\.name), ["Garage"])
        XCTAssertEqual(history.trips.first?.stops, [.init(at(200, 0))])
    }

    /// A reroute drops the stops already behind the car from what is left to route; history
    /// still keeps them, so a repeated trip goes through every stop, in order.
    func testHistoryKeepsStopsPassedBeforeAReroute() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = URL.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let history = TripHistory(scope: .guest, directory: dir, defaults: defaults)
        history.setEnabled(true)
        func index(_ east: Double, in option: RouteOption) -> Int? {
            let target = CLLocation(latitude: at(east, 0).latitude, longitude: at(east, 0).longitude)
            return option.coordinates.firstIndex {
                CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: target) < 6
            }
        }
        let path = Path([(0, 0), (1_000, 0)])
        var r = route(path, steps: [("Head east", 0, nil), ("Arrive", 1_000, nil)])
        r.stopIndices = [try XCTUnwrap(index(200, in: r)), try XCTUnwrap(index(600, in: r))]
        let navigation = NavigationViewModel(history: history)
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "Office", destinationCoordinate: at(1_000, 0),
                         intermediateStops: [at(200, 0), at(600, 0)])
        let fixes = trace(path, speed: { $0 < 66 ? 15 : 0 }, hz: 1, duration: 82)
        var rerouted = false
        for fix in fixes {
            now = base.addingTimeInterval(fix.time)
            if !rerouted, fix.time >= 22 {
                XCTAssertEqual(navigation.remainingStops.count, 1, "the first stop is behind the car")
                let rest = Path([(330, 0), (1_000, 0)])
                var next = route(rest, steps: [("Head east", 0, nil), ("Arrive", rest.length, nil)])
                next.stopIndices = [try XCTUnwrap(index(600, in: next))]
                navigation.reroute(to: next)
                XCTAssertEqual(navigation.intermediateStops.count, 1, "the reroute routes only what is ahead")
                rerouted = true
            }
            navigation.update(with: fix.location)
        }
        XCTAssertTrue(rerouted)
        XCTAssertTrue(navigation.hasAnnouncedArrival)
        navigation.end()
        XCTAssertEqual(history.trips.map(\.name), ["Office"])
        XCTAssertEqual(history.trips.first?.stops, [.init(at(200, 0)), .init(at(600, 0))])
    }

    /// Arrival in a parking garage: under 30 m of route left and stopped for ten seconds, with
    /// fixes far too vague for the usual check.
    func testArrivalWhenStoppedNearTheEndWhateverTheAccuracy() {
        let path = Path([(0, 0), (500, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 500, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "Garage", destinationCoordinate: at(500, 0))
        func fix(_ e: Double, at t: Double, accuracy: Double, speed: Double) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(e, 0), altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                                               course: 90, speed: speed, timestamp: now))
        }
        fix(400, at: 0, accuracy: 5, speed: 10)
        fix(480, at: 8, accuracy: 55, speed: 0)
        XCTAssertFalse(navigation.hasArrived)
        fix(481, at: 12, accuracy: 60, speed: 0)
        fix(481, at: 19, accuracy: 60, speed: 0)
        XCTAssertTrue(navigation.hasAnnouncedArrival, "ten seconds stopped within 30 m of the end")
    }

    // MARK: Reroute decisions

    /// A reroute answer whose first 400 m are the route already driven is left alone, as is one
    /// that starts somewhere the car no longer is; a genuinely different one is taken.
    func testRerouteAnswerSameAsCurrentRouteIsKeptSilently() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        let same = RouteOption(coordinates: [at(500, 3), at(3_000, 3)], travelTime: 100, distanceMeters: 2_500, summary: "", transitSteps: [])
        XCTAssertTrue(navigation.shouldKeepCurrentRoute(over: same))
        let elsewhere = RouteOption(coordinates: [at(500, 400), at(1_500, 400)], travelTime: 100, distanceMeters: 1_000, summary: "", transitSteps: [])
        XCTAssertTrue(navigation.shouldKeepCurrentRoute(over: elsewhere), "starts 400 m from the car")
        let different = RouteOption(coordinates: [at(500, 0), at(500, 1_000)], travelTime: 100, distanceMeters: 1_000, summary: "", transitSteps: [])
        XCTAssertFalse(navigation.shouldKeepCurrentRoute(over: different))
        now = now.addingTimeInterval(1)
    }

    /// With a vague fix, the reroute starts from the last place the car was known on the route,
    /// carried on by its speed, facing the way the route runs.
    func testRerouteOriginFromTheTrustedPositionWhenTheFixIsPoor() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        now = now.addingTimeInterval(1)
        navigation.update(with: CLLocation(coordinate: at(540, 150), altitude: 0, horizontalAccuracy: 200, verticalAccuracy: 5,
                                           course: -1, speed: -1, timestamp: now))
        let origin = try XCTUnwrap(navigation.rerouteOrigin(latency: 2))
        let expected = at(500 + 20 * 3, 0)
        XCTAssertLessThan(CLLocation(latitude: origin.coordinate.latitude, longitude: origin.coordinate.longitude)
            .distance(from: CLLocation(latitude: expected.latitude, longitude: expected.longitude)), 15)
        XCTAssertEqual(try XCTUnwrap(origin.heading), 90, accuracy: 1)
    }

    /// A route request that never answers counts as failed after ten seconds: the timer's wait
    /// runs on the test's own sleep (nothing waits in real time) and the fetch is cancelled.
    /// One that answers first is used.
    func testRerouteFetchTimesOut() async throws {
        var slept: [TimeInterval] = []
        // Fulfilled by the fetch's own cancellation handler, which runs as the timer cancels it:
        // awaited (with a bound, so a missing cancellation fails rather than hangs), not polled.
        let cancelled = expectation(description: "the unanswered fetch was cancelled")
        let route = await TripRerouter.withTimeout(TripRerouter.fetchTimeout, sleep: { slept.append($0) }) {
            await withTaskCancellationHandler {
                try? await Task.sleep(for: .seconds(3_600))
            } onCancel: {
                cancelled.fulfill()
            }
            return nil
        }
        XCTAssertNil(route)
        XCTAssertEqual(slept, [10])
        XCTAssertEqual(TripRerouter.fetchTimeout, 10)
        let r = self.route(straight, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        // A timer that never ends on its own: the answer finishes it.
        let answered = await TripRerouter.withTimeout(10, sleep: { _ in try? await Task.sleep(for: .seconds(3_600)) }) { r }
        XCTAssertEqual(answered?.id, r.id)
        await fulfillment(of: [cancelled], timeout: 5)
    }

    // MARK: Review round 1

    /// GPS comes back after a gap over the exit with the car on the road it should have left,
    /// running alongside the route's road 150 m off at the same pace: not a parallel offset
    /// (a maneuver was passed while unmeasured), so it reroutes.
    func testMissedExitOntoAParallelRoadAfterAGapReroutes() {
        let routePath = Path([(0, 0), (1_000, 0), (1_150, -150), (3_000, -150)])
        let r = route(routePath, steps: [("Head east", 0, nil), ("Take the exit", 1_000, "RAMP_RIGHT"), ("Arrive", routePath.length, nil)])
        let drive = Path([(0, 0), (3_000, 0)])
        let fixes = trace(drive, speed: { _ in 25 }, hz: 1, duration: 62, faults: Faults(dropped: { $0 > 36 && $0 < 52 }))
        let (outcome, navigation) = replay(r, fixes)
        XCTAssertEqual(outcome.reroutes, 1, "asked within ten seconds of the fixes coming back")
        XCTAssertFalse(navigation.isParallelOffset)
        XCTAssertFalse(navigation.isOnRouteForGuidance)
    }

    /// The same road driven twice in the same direction (a loop): after a gap in fixes on the
    /// second pass, the car is placed on the second pass, not rolled back to the first.
    func testReacquisitionKeepsTheCurrentPassOfARepeatedRoad() {
        let path = Path([(0, 0), (1_000, 0), (1_000, 200), (0, 200), (0, 0), (1_000, 0), (1_000, -500)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn left", 1_000, "TURN_LEFT"), ("Turn left", 1_200, "TURN_LEFT"),
                                    ("Turn left", 2_200, "TURN_LEFT"), ("Turn left", 2_400, "TURN_LEFT"),
                                    ("Turn right", 3_400, "TURN_RIGHT"), ("Arrive", path.length, nil)])
        // 15 s with no fixes and no speed to dead reckon by (a crawl), on the second pass.
        let speed: (Double) -> Double = { $0 > 180 && $0 < 196 ? 0.5 : 14 }
        let fixes = trace(path, speed: speed, hz: 1, duration: 240, faults: Faults(dropped: { $0 > 182 && $0 < 197 }))
        var remainingAfterGap: Double?
        let (outcome, _) = replay(r, fixes) { t, navigation in
            if t == 198 { remainingAfterGap = navigation.remainingDistance }
        }
        XCTAssertEqual(outcome.reroutes, 0)
        XCTAssertLessThan(remainingAfterGap ?? .infinity, path.length - 2_400, "still on the second pass")
        XCTAssertEqual(outcome.steps, [0, 1, 2, 3, 4, 5, 6].filter { $0 <= outcome.steps.last! })
    }

    /// Dead reckoning past a stop while the car sat in tunnel traffic must not mark the stop
    /// passed: the next reroute would leave it out.
    func testDeadReckoningDoesNotPassAStop() {
        let path = Path([(0, 0), (4_000, 0)])
        var r = route(path, steps: [("Head east", 0, nil), ("Arrive", 4_000, nil)])
        let stopIndex = r.coordinates.firstIndex { CLLocation(latitude: $0.latitude, longitude: $0.longitude)
            .distance(from: CLLocation(latitude: at(1_400, 0).latitude, longitude: at(1_400, 0).longitude)) < 6 }!
        r.stopIndices = [stopIndex]
        let speed: (Double) -> Double = { $0 > 35 && $0 < 90 ? 0 : 20 }
        let fixes = trace(path, speed: speed, hz: 1, duration: 95, faults: Faults(dropped: { $0 > 30 && $0 < 92 }))
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!,
                         intermediateStops: [at(1_400, 0)])
        var stopsDuringTunnel = 1
        var t = 0.0, index = 0
        while t <= 95 {
            now = base.addingTimeInterval(t)
            var fed = false
            while index < fixes.count, fixes[index].time <= t + 1e-9 { navigation.update(with: fixes[index].location); index += 1; fed = true }
            if !fed { navigation.coast(at: now) }
            if t == 80 { stopsDuringTunnel = navigation.remainingStops.count }
            t += 0.5
        }
        XCTAssertEqual(stopsDuringTunnel, 1, "dead reckoning ran past the stop, but it is still ahead")
        XCTAssertEqual(navigation.remainingStops.count, 1, "the car came out of the tunnel short of it")
    }

    /// Off the route, a reroute asked with a vague fix in hand starts from the last good fix,
    /// carried on along its course, not from the vague one on the next road over.
    func testRerouteOriginOffTheRouteUsesTheLastGoodFix() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        // Driving north, away from the route, 300 m off it.
        for (i, north) in [300.0, 315, 330, 345, 360].enumerated() {
            now = base.addingTimeInterval(Double(i))
            navigation.update(with: CLLocation(coordinate: at(500, north), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 0, speed: 15, timestamp: now))
        }
        now = now.addingTimeInterval(1)
        navigation.update(with: CLLocation(coordinate: at(560, 420), altitude: 0, horizontalAccuracy: 150, verticalAccuracy: 5,
                                           course: -1, speed: -1, timestamp: now))
        let origin = try XCTUnwrap(navigation.rerouteOrigin(latency: 2))
        let expected = at(500, 360 + 15 * 3)
        XCTAssertLessThan(CLLocation(latitude: origin.coordinate.latitude, longitude: origin.coordinate.longitude)
            .distance(from: CLLocation(latitude: expected.latitude, longitude: expected.longitude)), 10)
    }

    /// Into a garage at the destination: the last good fix 45 m out at 3 m/s, every fix after
    /// it vague. Carried on by the fixes' own (Doppler) speed, then stopped by it: arrival
    /// comes ten seconds after stopping within 30 m.
    func testArrivalInAGarageWithOnlyVagueFixes() {
        let path = Path([(0, 0), (500, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 500, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "Garage", destinationCoordinate: at(500, 0))
        navigation.update(with: CLLocation(coordinate: at(455, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 3, timestamp: now))
        XCTAssertFalse(navigation.hasArrived)
        for t in stride(from: 1.0, through: 30, by: 1) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(470, 40), altitude: 0, horizontalAccuracy: 100, verticalAccuracy: 50,
                                               course: -1, courseAccuracy: -1, speed: t <= 10 ? 3 : 0, speedAccuracy: 0.5, timestamp: now))
            if t < 20 { XCTAssertFalse(navigation.hasAnnouncedArrival, "not before ten seconds stopped (at \(t))") }
        }
        XCTAssertTrue(navigation.hasAnnouncedArrival)
    }

    /// Fixes that keep failing the match (turning sharply onto a side street, still inside the
    /// snap margin) stop the route's lane row and table speed limit at once, though the puck
    /// is still held on the line for its release time.
    func testRepeatedUnmatchedFixesStopRouteGuidance() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 10, timestamp: now))
        XCTAssertTrue(navigation.isOnRouteForGuidance)
        // Turned north onto a side street: 12 m and 20 m off, facing 0 against the route's 90.
        for (i, north) in [12.0, 20].enumerated() {
            now = base.addingTimeInterval(Double(i + 1))
            navigation.update(with: CLLocation(coordinate: at(508, north), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 0, speed: 8, timestamp: now))
        }
        XCTAssertTrue(navigation.isSnapped, "still held by the snap margin")
        XCTAssertFalse(navigation.isOnRouteForGuidance, "but the route's lanes no longer apply")
    }

    // MARK: Review round 1 (Opus, Fable)

    /// A U-turn on the route's own road: on the line, facing back along it. No distance from
    /// the line shows it; the direction does. Rerouted within a few seconds, and the route's
    /// lanes come down.
    func testUTurnOnTheRoutesOwnRoadReroutes() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (1_000, 0), (1_000, 6), (0, 6)])
        let fixes = trace(drive, speed: { _ in 20 }, hz: 1, duration: 75, faults: Faults(accuracy: { _ in 6 }))
        var firstReroute: Double?
        let (outcome, navigation) = replay(r, fixes) { t, navigation in
            if firstReroute == nil, navigation.offRouteRerouteCount > 0 { firstReroute = t }
        }
        XCTAssertGreaterThanOrEqual(outcome.reroutes, 1)
        XCTAssertLessThan((firstReroute ?? 99) - 50.3, 7, "within seconds of turning round")
        XCTAssertFalse(navigation.isOnRouteForGuidance)
        XCTAssertFalse(navigation.isSnapped)
    }

    /// An early exit onto a frontage road that drifts away slowly and then runs alongside 60 m
    /// off: the gap built up from a good snap, so it is a road beside the route, not GPS bias.
    func testFrontageRoadBuiltUpFromASnapIsNotAParallelOffset() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let fixes = trace(path, speed: { _ in 25 }, hz: 1, duration: 90, faults: Faults(
            offset: { t in t < 20 ? 0 : min(60, (t - 20) * 1.5) }, accuracy: { _ in 5 }))
        var parallelAt60 = false
        let (outcome, navigation) = replay(r, fixes) { t, navigation in
            if t > 62, navigation.isParallelOffset { parallelAt60 = true }
        }
        XCTAssertGreaterThanOrEqual(outcome.reroutes, 1)
        XCTAssertFalse(parallelAt60, "60 m off with 5 m fixes, built up from a snap: not GPS bias")
        XCTAssertFalse(navigation.isSnapped)
    }

    /// Fixes delivered late (half a second to a second and a half) and irregularly: no dead
    /// reckoning between them, and progress never steps back.
    func testLateIrregularFixesNeverStepProgressBack() {
        let path = Path([(0, 0), (3_000, 0)])
        // "Turn right" is the maneuver at the end of its step: at 2,000 m.
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 1_000, "TURN_RIGHT"), ("Arrive", 2_000, nil)])
        let fixes = trace(path, speed: { _ in 30 }, hz: 1, duration: 80)
        let (outcome, _) = replay(r, fixes, delay: Delay { 0.9 + 0.4 * sin($0 * 1.7) })
        XCTAssertTrue(zip(outcome.remaining, outcome.remaining.dropFirst()).allSatisfy { $0.metres >= $1.metres - 1 },
                      "remaining distance never goes back up")
        XCTAssertEqual(outcome.spoken.filter { $0 == "Turn right" }.count, 1)
        XCTAssertEqual(outcome.reroutes, 0)
    }

    /// The router answers with the route already driven: never adopted (no "Rerouting" onto an
    /// identical line), and the car is held on the route. A stale answer is told apart.
    func testSameRouteAnswersHoldTheCarAndAreNeverAdopted() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        let same = RouteOption(coordinates: [at(500, 3), at(3_000, 3)], travelTime: 100, distanceMeters: 2_500, summary: "", transitSteps: [])
        XCTAssertEqual(navigation.rerouteVerdict(for: same), .same)
        navigation.keptCurrentRoute(.same)
        XCTAssertEqual(navigation.rerouteVerdict(for: same), .same, "the second time too")
        XCTAssertTrue(navigation.isSnapped)
        let elsewhere = RouteOption(coordinates: [at(500, 400), at(1_500, 400)], travelTime: 100, distanceMeters: 1_000, summary: "", transitSteps: [])
        XCTAssertEqual(navigation.rerouteVerdict(for: elsewhere), .stale)
    }

    /// With a good fix, the reroute starts where the car will be when the answer lands.
    func testConfidentRerouteOriginIsAdvancedForLatency() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        let origin = try XCTUnwrap(navigation.rerouteOrigin(latency: 2))
        // Advanced along the car's course, 30 m at most.
        let expected = at(530, 0)
        XCTAssertLessThan(CLLocation(latitude: origin.coordinate.latitude, longitude: origin.coordinate.longitude)
            .distance(from: CLLocation(latitude: expected.latitude, longitude: expected.longitude)), 5)
    }

    // MARK: Review round 2 (Sol)

    /// Vague (45 m) fixes on a road 100 m beside the route: inside the 120 m hold, but clear of
    /// the route by more than their own doubt. The trip does not move on them, and reroutes.
    func testVagueFixesBesideTheRouteAreNotTrusted() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let fixes = trace(path, speed: { _ in 20 }, hz: 1, duration: 70, faults: Faults(
            offset: { $0 < 20 ? 0 : min(100, ($0 - 20) * 4) }, accuracy: { $0 < 20 ? 5 : 45 }))
        let (outcome, navigation) = replay(r, fixes)
        XCTAssertGreaterThanOrEqual(outcome.reroutes, 1)
        XCTAssertFalse(navigation.isOnRouteForGuidance)
    }

    /// After a U-turn the reroute starts from where the car is heading, not 40 m back the way
    /// the route ran.
    func testRerouteOriginAfterAUTurnFollowsTheCar() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (1_000, 0), (1_000, 6), (0, 6)])
        let fixes = trace(drive, speed: { _ in 20 }, hz: 1, duration: 60, faults: Faults(accuracy: { _ in 6 }))
        var origin: (coordinate: CLLocationCoordinate2D, heading: CLLocationDirection?)?
        _ = replay(r, fixes) { _, navigation in
            if origin == nil, navigation.offRouteRerouteCount > 0 { origin = navigation.rerouteOrigin(latency: 2) }
        }
        let start = try XCTUnwrap(origin)
        XCTAssertEqual(try XCTUnwrap(start.heading), 270, accuracy: 15, "heading back west, as the car is")
    }

    /// A fix delivered late after coasting past a stop, putting the car short of it: the stop
    /// is still ahead.
    func testLateFixAfterCoastingDoesNotPassAStop() {
        let path = Path([(0, 0), (4_000, 0)])
        // "Turn right" is made at 1,000 m, where the stop also is.
        var r = route(path, steps: [("Turn right", 0, "TURN_RIGHT"), ("Head south", 1_000, nil), ("Arrive", 4_000, nil)])
        r.stopIndices = [r.coordinates.firstIndex { CLLocation(latitude: $0.latitude, longitude: $0.longitude)
            .distance(from: CLLocation(latitude: at(1_000, 0).latitude, longitude: at(1_000, 0).longitude)) < 6 }!]
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!, intermediateStops: [at(1_000, 0)])
        func fix(_ e: Double, stamped t: Double, arriving arrival: Double) {
            now = base.addingTimeInterval(arrival)
            navigation.update(with: CLLocation(coordinate: at(e, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 20, timestamp: base.addingTimeInterval(t)))
        }
        fix(800, stamped: 0, arriving: 0)
        // No fixes for 9 s: coasted to ~980 m... then on past the stop.
        for t in stride(from: 1.0, through: 12, by: 0.5) { now = base.addingTimeInterval(t); navigation.coast(at: now) }
        XCTAssertEqual(navigation.remainingStops.count, 1, "coasting never passes a stop")
        // A fix stamped at 8 s (960 m, short of the stop), delivered at 12 s.
        fix(960, stamped: 8, arriving: 12)
        XCTAssertEqual(navigation.remainingStops.count, 1, "the fix itself is short of the stop")
        XCTAssertEqual(navigation.currentStepIndex, 0, "nor is the turn passed on an estimate")
    }

    /// Stopped near the end on vague fixes, then credibly moving again: the arrival clock
    /// starts over.
    func testGarageArrivalClockClearsOnMovement() {
        let path = Path([(0, 0), (500, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 500, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "Garage", destinationCoordinate: at(500, 0))
        navigation.update(with: CLLocation(coordinate: at(455, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 3, timestamp: now))
        // 3 m/s to 10 s (inside 30 m by then), stopped, moving again at 16 s, stopped from 18 s.
        let speeds: [Double: Double] = [16: 2, 17: 2]
        for t in stride(from: 1.0, through: 32, by: 1) {
            now = base.addingTimeInterval(t)
            let speed = t <= 10 ? 3 : (speeds[t] ?? 0)
            navigation.update(with: CLLocation(coordinate: at(470, 40), altitude: 0, horizontalAccuracy: 100, verticalAccuracy: 50,
                                               course: -1, courseAccuracy: -1, speed: speed, speedAccuracy: 0.5, timestamp: now))
            if t < 28 { XCTAssertFalse(navigation.hasAnnouncedArrival, "the clock restarted at 18 s (at \(t))") }
        }
        XCTAssertTrue(navigation.hasAnnouncedArrival)
    }

    /// A failed off-route reroute is said through the trip's own voice, whichever screen owns
    /// it (the car alone included), and not again within a minute.
    func testRerouteFailureIsSpokenByTheTrip() async {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var spoken: [String] = []
        navigation.onAnnouncement = { spoken.append($0) }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        func failures() -> Int { spoken.filter { $0.hasPrefix("Couldn't find") || $0.hasPrefix("You're offline") }.count }
        navigation.rerouter.request(.offRoute)
        await navigation.rerouter.finished()
        XCTAssertEqual(failures(), 1)
        now = now.addingTimeInterval(30)
        navigation.update(with: CLLocation(coordinate: at(1_100, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        navigation.rerouter.request(.offRoute)
        await navigation.rerouter.finished()
        XCTAssertEqual(failures(), 1, "not again within a minute")
        now = now.addingTimeInterval(31)
        navigation.update(with: CLLocation(coordinate: at(1_720, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        navigation.rerouter.request(.offRoute)
        await navigation.rerouter.finished()
        XCTAssertEqual(failures(), 2, "said again after a minute")
    }

    // MARK: Review round 2 (Opus, Fable)

    /// The router keeps answering from a road the car is not on (it is crossing a car park):
    /// every answer stale. The trip asks again at once once, then no more than every five
    /// seconds, not on every fix.
    func testStaleAnswersDoNotLoop() async {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        var asked = 0
        navigation.rerouter.fetch = { request in
            asked += 1
            // Starts where asked, heading back the way the car came: an answer for where it was.
            let o = request.origin
            return RouteOption(coordinates: [o, CLLocationCoordinate2D(latitude: o.latitude, longitude: o.longitude - 0.01)],
                               travelTime: 100, distanceMeters: 800, summary: "", transitSteps: [])
        }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 10, timestamp: now))
        // Driving north-east, away from the route, for 30 s.
        for t in 1...30 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 7, Double(t) * 7), altitude: 0, horizontalAccuracy: 5,
                                               verticalAccuracy: 5, course: 45, speed: 10, timestamp: now))
            await Task.yield(); await Task.yield()
        }
        XCTAssertGreaterThanOrEqual(asked, 2)
        XCTAssertLessThanOrEqual(asked, 7, "not a request on every fix")
    }

    /// GPS bias with no outage (city multipath, 70 m off at 15 m accuracy): the trip asks once,
    /// the router answers with the route already driven, and the car is then held on it as a
    /// parallel offset. No "Rerouting" onto an identical line, and it keeps moving along.
    func testSameRouteAnswerHoldsTheCarOnTheRoute() async {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        var spoken: [String] = []
        navigation.onAnnouncement = { spoken.append($0) }
        navigation.rerouter.fetch = { [self] request in
            // The router puts the car on its road: the route from abreast of the car onwards.
            let east = (request.origin.longitude - self.origin.longitude) * 111_320 * cos(self.origin.latitude * .pi / 180)
            return RouteOption(coordinates: stride(from: east, through: 3_000, by: 20).map { self.at($0, 0) },
                               travelTime: 100, distanceMeters: 3_000 - east, summary: "", transitSteps: [])
        }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        let fixes = trace(path, speed: { _ in 15 }, hz: 1, duration: 50, faults: Faults(offset: { $0 < 10 ? 0 : 70 }, accuracy: { _ in 15 }))
        var heldError: Double?
        var guidanceWhileHeld = true
        for fix in fixes {
            now = base.addingTimeInterval(fix.time)
            navigation.update(with: fix.location)
            for _ in 0..<3 { await Task.yield() }
            if abs(fix.time - 45) < 0.01, let vehicle = navigation.vehicle {
                heldError = CLLocation(latitude: vehicle.coordinate.latitude, longitude: vehicle.coordinate.longitude)
                    .distance(from: CLLocation(latitude: fix.truth.latitude, longitude: fix.truth.longitude))
                guidanceWhileHeld = navigation.isOnRouteForGuidance
            }
        }
        XCTAssertFalse(spoken.contains("Rerouting"), "never onto an identical line: \(spoken)")
        XCTAssertTrue(navigation.isSnapped, "the puck is held on the route")
        XCTAssertLessThan(heldError ?? .infinity, 60, "drawn where the car is along the route")
        XCTAssertFalse(guidanceWhileHeld, "but lanes and the table speed limit wait for fixes that match")
    }

    /// Dead reckoning alone never arrives: traffic stopped in a tunnel 300 m before the end.
    func testDeadReckoningAloneNeverArrives() {
        let path = Path([(0, 0), (1_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 1_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(1_000, 0))
        navigation.update(with: CLLocation(coordinate: at(700, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 15, timestamp: now))
        for t in stride(from: 0.5, through: 60, by: 0.5) { now = base.addingTimeInterval(t); navigation.coast(at: now) }
        XCTAssertLessThan(navigation.remainingDistance, 30, "dead reckoned to the end")
        XCTAssertFalse(navigation.hasAnnouncedArrival, "but not arrived on that alone")
    }

    /// A relocation believed by the phone's filter, from a fix with no speed of its own: the
    /// distance jumped is not the car's speed.
    func testBelievedJumpDoesNotBecomeSpeed() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now), prescreened: true)
        now = now.addingTimeInterval(2)
        navigation.update(with: CLLocation(coordinate: at(1_500, 0), altitude: 0, horizontalAccuracy: 20, verticalAccuracy: 5,
                                           course: -1, speed: -1, timestamp: now), prescreened: true)
        XCTAssertLessThan(navigation.currentSpeed ?? 0, 30)
    }

    /// GPS bias on a bridge after the approach tunnel, then a crawl in traffic: the offset is
    /// held through the crawl (no course to judge by is not a reason to end it).
    func testParallelOffsetHoldsThroughACrawl() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let speed: (Double) -> Double = { $0 > 45 && $0 < 70 ? 1 : 20 }
        let fixes = trace(path, speed: speed, hz: 1, duration: 100, faults: Faults(
            offset: { $0 > 30 ? 150 : 0 }, dropped: { $0 > 16 && $0 < 30 }))
        let (outcome, navigation) = replay(r, fixes)
        XCTAssertEqual(outcome.reroutes, 0)
        XCTAssertTrue(navigation.isSnapped)
        XCTAssertLessThanOrEqual(outcome.snapToggles, 1)
    }

    /// A wrong turn at city speed: rerouted by direction within about four seconds, not after
    /// the car is 45 m down the wrong street.
    func testWrongTurnAtCitySpeedReroutesQuickly() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (500, 0), (500, 500)])
        let fixes = trace(drive, speed: { _ in 10 }, hz: 1, duration: 70)
        var firstReroute: Double?
        _ = replay(r, fixes) { t, navigation in
            if firstReroute == nil, navigation.offRouteRerouteCount > 0 { firstReroute = t }
        }
        XCTAssertNotNil(firstReroute)
        // The first fix beyond the snap radius facing off the route, then three seconds of them.
        XCTAssertLessThanOrEqual((firstReroute ?? 99) - 50, 6, "within a few seconds of the turn at 50 s")
    }

    // MARK: Review round 3 (Sol)

    /// A wrong turn at 5 Hz: a perpendicular street at 8 m/s adds under 2 m a fix, and is
    /// still caught by direction.
    func testWrongTurnAtFiveHertzReroutes() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (400, 0), (400, 400)])
        let fixes = trace(drive, speed: { _ in 8 }, hz: 5, duration: 70)
        var firstReroute: Double?
        _ = replay(r, fixes) { t, navigation in
            if firstReroute == nil, navigation.offRouteRerouteCount > 0 { firstReroute = t }
        }
        XCTAssertNotNil(firstReroute)
        XCTAssertLessThanOrEqual((firstReroute ?? 99) - 50, 8)
    }

    /// Passing the destination on the street alongside: a raw fix within 40 m of it that the
    /// matcher refused is not arrival. Nor is one stopped reading followed by silence.
    func testArrivalNeedsTrustedProximityOrASustainedStop() {
        let path = Path([(0, 0), (500, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 500, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        // The pin sits 45 m off the end of the route, beside it.
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(500, 45))
        navigation.update(with: CLLocation(coordinate: at(480, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 10, timestamp: now))
        XCTAssertLessThan(navigation.remainingDistance, 30)
        XCTAssertFalse(navigation.hasAnnouncedArrival)
        // The street alongside, past the pin: 40 m north, facing west (against the route).
        for t in 1...3 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 - Double(t) * 10, 40), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 270, speed: 10, timestamp: now))
            XCTAssertFalse(navigation.hasAnnouncedArrival, "refused fixes beside the destination (at \(t))")
        }
        // One stopped reading, then nothing for 20 s.
        let garage = NavigationViewModel()
        garage.coastsAutomatically = false
        garage.clock = { now }
        garage.start(route: r, destinationName: "End", destinationCoordinate: at(500, 0))
        now = base.addingTimeInterval(100)
        garage.update(with: CLLocation(coordinate: at(455, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                       course: 90, speed: 3, timestamp: now))
        for t in 1...10 {
            now = base.addingTimeInterval(100 + Double(t))
            garage.update(with: CLLocation(coordinate: at(470, 40), altitude: 0, horizontalAccuracy: 100, verticalAccuracy: 50,
                                           course: -1, courseAccuracy: -1, speed: 3, speedAccuracy: 0.5, timestamp: now))
        }
        now = base.addingTimeInterval(111)
        garage.update(with: CLLocation(coordinate: at(470, 40), altitude: 0, horizontalAccuracy: 100, verticalAccuracy: 50,
                                       course: -1, courseAccuracy: -1, speed: 0, speedAccuracy: 0.5, timestamp: now))
        for t in stride(from: 112.0, through: 135, by: 0.5) { now = base.addingTimeInterval(t); garage.coast(at: now) }
        XCTAssertFalse(garage.hasAnnouncedArrival, "one stopped reading, then silence")
    }

    // MARK: Review round 3 (Opus, Fable)

    /// An underground garage: Wi-Fi fixes, vague and with no speed at all. Ten seconds without
    /// any reading of movement, measured near the end: arrived.
    func testGarageArrivalWithFixesThatCarryNoSpeed() {
        let path = Path([(0, 0), (500, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 500, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "Garage", destinationCoordinate: at(500, 60))
        navigation.update(with: CLLocation(coordinate: at(480, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 4, timestamp: now))
        for t in 1...25 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(470, 80), altitude: 0, horizontalAccuracy: 120, verticalAccuracy: 50,
                                               course: -1, speed: -1, timestamp: now))
        }
        XCTAssertTrue(navigation.hasAnnouncedArrival)
    }

    /// Two stray fixes and then two back on the line: the ones on the line are not evidence of
    /// leaving, near a turn or anywhere.
    func testFixesBackOnTheLineAreNotClear() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Turn left", 600, "TURN_LEFT"), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        let offsets: [Double] = [0, 0, 110, 110, 0, 0, 0, 0]
        for (i, north) in offsets.enumerated() {
            now = base.addingTimeInterval(Double(i))
            navigation.update(with: CLLocation(coordinate: at(400 + Double(i) * 15, north), altitude: 0, horizontalAccuracy: 10, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        XCTAssertEqual(navigation.offRouteRerouteCount, 0)
        XCTAssertTrue(navigation.isOnRouteForGuidance)
    }

    /// A reroute adopted with the car at the destination: "You have arrived" is said, not lost
    /// to the silent re-match, and no "Rerouting" after it.
    func testArrivalDuringRerouteRematchIsSpoken() {
        let path = Path([(0, 0), (500, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 500, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let now = base
        navigation.clock = { now }
        var spoken: [String] = []
        navigation.onAnnouncement = { spoken.append($0) }
        navigation.start(route: r, destinationName: "Home", destinationCoordinate: at(500, 40))
        navigation.update(with: CLLocation(coordinate: at(480, 30), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 3, timestamp: now))
        let last = route(Path([(470, 30), (500, 40)]), steps: [("Arrive", 0, nil)])
        spoken = []
        navigation.reroute(to: last)
        XCTAssertTrue(spoken.contains { $0.hasPrefix("You have arrived") }, "\(spoken)")
        XCTAssertFalse(spoken.contains("Rerouting"))
    }

    /// After a U-turn the router (which takes no heading) answers with the same route: the car
    /// is not held on it facing the wrong way.
    func testSameAnswerAfterAUTurnDoesNotHoldTheCar() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (1_000, 0), (1_000, 6), (0, 6)])
        let fixes = trace(drive, speed: { _ in 20 }, hz: 1, duration: 60, faults: Faults(accuracy: { _ in 6 }))
        var keptAt: Double?
        let (_, navigation) = replay(r, fixes) { t, navigation in
            if keptAt == nil, navigation.offRouteRerouteCount > 0 {
                keptAt = t
                navigation.keptCurrentRoute(.same)
            }
        }
        XCTAssertNotNil(keptAt)
        XCTAssertFalse(navigation.isSnapped, "facing back along the route: not held on it")
    }

    // MARK: Review round 4 (Sol)

    /// Three answers in a row with no way in from where the car is: the trip keeps its route
    /// and says so. It never takes an answer that starts behind the car.
    func testThirdStaleAnswerKeepsTheTrip() async {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        var spoken: [String] = []
        navigation.onAnnouncement = { spoken.append($0) }
        navigation.rerouter.fetch = { request in
            // Starting where asked and heading straight back the way the car came (south-west).
            let o = request.origin
            return RouteOption(coordinates: [o, CLLocationCoordinate2D(latitude: o.latitude - 0.006, longitude: o.longitude - 0.008)],
                               travelTime: 100, distanceMeters: 800, summary: "", transitSteps: [])
        }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        let tripRoute = navigation.route?.id
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 10, timestamp: now))
        for t in 1...40 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 7, Double(t) * 7), altitude: 0, horizontalAccuracy: 5,
                                               verticalAccuracy: 5, course: 45, speed: 10, timestamp: now))
            for _ in 0..<3 { await Task.yield() }
        }
        XCTAssertEqual(navigation.route?.id, tripRoute, "never took an answer pointing back the way the car came")
        XCTAssertTrue(spoken.contains { $0.hasPrefix("Couldn't find") || $0.hasPrefix("You're offline") })
    }

    /// Up a garage ramp on speedless Wi-Fi fixes, still moving: the fixes wander more than half
    /// their doubt, so no arrival.
    func testSpeedlessFixesStillMovingDoNotArrive() {
        let path = Path([(0, 0), (500, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 500, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "Garage", destinationCoordinate: at(500, 60))
        navigation.update(with: CLLocation(coordinate: at(480, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 3, timestamp: now))
        for t in 1...25 {
            now = base.addingTimeInterval(Double(t))
            // Climbing: 4 m a second, with 70 m fixes.
            navigation.update(with: CLLocation(coordinate: at(480, 60 + Double(t) * 4 * (t % 2 == 0 ? 10 : -10)), altitude: 0,
                                               horizontalAccuracy: 70, verticalAccuracy: 50, course: -1, speed: -1, timestamp: now))
        }
        XCTAssertFalse(navigation.hasAnnouncedArrival)
    }

    /// Dead reckoning crossed a turn; GPS comes back with the car stopped 20 m short of it. The
    /// turn is back on the banner (the same 15 m threshold it advances at), and not said twice.
    func testRecoveredFixJustShortOfATurnBringsItBack() {
        let path = Path([(0, 0), (2_000, 0)])
        let r = route(path, steps: [("Turn right", 0, "TURN_RIGHT"), ("Head south", 1_000, nil), ("Arrive", 2_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        var spoken: [String] = []
        navigation.onAnnouncement = { spoken.append($0) }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(2_000, 0))
        navigation.update(with: CLLocation(coordinate: at(900, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        for t in stride(from: 0.5, through: 8, by: 0.5) { now = base.addingTimeInterval(t); navigation.coast(at: now) }
        XCTAssertEqual(navigation.currentStepIndex, 1, "dead reckoning passed the turn")
        now = base.addingTimeInterval(9)
        navigation.update(with: CLLocation(coordinate: at(980, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 0, timestamp: now))
        XCTAssertEqual(navigation.currentStepIndex, 0, "20 m short of the turn: it is the turn ahead again")
        XCTAssertLessThanOrEqual(spoken.filter { $0 == "Turn right" }.count, 1)
    }

    // MARK: Review round 4 (Opus, Fable)

    /// Stopped 8 m short of a turn (the step has moved on), with fixes wobbling 20-25 m back
    /// along the road: the turn is said once, not on every wobble.
    func testLaggingFixesAtALightDoNotRepeatTheTurn() {
        let path = Path([(0, 0), (1_000, 0)])
        // "Turn right onto Main" is the maneuver at the end of its step: at 600 m.
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right onto Main", 300, "TURN_RIGHT"), ("Head south", 600, nil),
                                    ("Arrive", 1_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        var spoken: [String] = []
        navigation.onAnnouncement = { spoken.append($0) }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(1_000, 0))
        spoken = []
        var t = 0.0
        for e in stride(from: 400.0, through: 592, by: 12) {
            navigation.update(with: CLLocation(coordinate: at(e, 0), altitude: 0, horizontalAccuracy: 10, verticalAccuracy: 5,
                                               course: 90, speed: 12, timestamp: now))
            t += 1; now = base.addingTimeInterval(t)
        }
        for e in [572.0, 570, 568, 575, 571] {
            navigation.update(with: CLLocation(coordinate: at(e, 0), altitude: 0, horizontalAccuracy: 10, verticalAccuracy: 5,
                                               course: 90, speed: 0, timestamp: now))
            t += 1; now = base.addingTimeInterval(t)
        }
        XCTAssertEqual(spoken.filter { $0 == "Turn right onto Main" }.count, 1, "\(spoken)")
        XCTAssertEqual(navigation.currentStepIndex, 2)
    }

    /// A tunnel where the phone hands out vague, speedless cell fixes instead of none: dead
    /// reckoning carries on at the last speed through them.
    func testTunnelWithVagueSpeedlessFixesKeepsDeadReckoning() {
        let path = Path([(0, 0), (4_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 4_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(4_000, 0))
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        let before = navigation.remainingDistance
        for t in 1...30 {
            now = base.addingTimeInterval(Double(t))
            // Cell fixes that follow the moving car roughly (300 m doubt, 150 m off to one side).
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 20 + (t % 2 == 0 ? 120 : -120), 150), altitude: 0,
                                               horizontalAccuracy: 300, verticalAccuracy: 100, course: -1, speed: -1, timestamp: now))
        }
        XCTAssertEqual(before - navigation.remainingDistance, 600, accuracy: 60, "30 s at 20 m/s")
    }

    /// A stop added just behind the car on a two-way road: the router (no heading) starts back
    /// the way the car came. That is its real answer, and it is taken, not asked for again and
    /// again while the car drives on along its route.
    func testStopBehindTheCarIsAdopted() async {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        var asked = 0
        navigation.rerouter.fetch = { [self] request in
            asked += 1
            let o = request.origin
            return RouteOption(coordinates: [o, self.at(300, 0), self.at(300, 50)], travelTime: 100, distanceMeters: 500,
                               summary: "", transitSteps: [])
        }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 10, timestamp: now))
        let original = navigation.route?.id
        navigation.addStop(at(300, 50))
        var askedBeforeAdoption: Int?
        for t in 1...10 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 10, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 10, timestamp: now))
            for _ in 0..<3 { await Task.yield() }
            if askedBeforeAdoption == nil, navigation.route?.id != original { askedBeforeAdoption = asked }
        }
        XCTAssertNotEqual(navigation.route?.id, original, "the stop's route was taken")
        XCTAssertEqual(askedBeforeAdoption, 1, "taken on the first answer, not asked again and again")
        XCTAssertTrue(navigation.pendingStops.isEmpty)
    }

    /// A jump the trip refuses is reported as refused, so the screens skip it too.
    func testRefusedFixIsReported() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        let first = CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                               course: 90, speed: 20, timestamp: now)
        XCTAssertEqual(navigation.update(with: first), .taken)
        XCTAssertEqual(navigation.update(with: first), .duplicate, "the other screen's copy")
        now = now.addingTimeInterval(1)
        XCTAssertEqual(navigation.update(with: CLLocation(coordinate: at(1_900, 400), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                                          course: 90, speed: 20, timestamp: now)), .refused)
    }

    // MARK: Review round 5 (Sol)

    /// A shallow fork onto a collector that runs 30 m from the mainline, with good fixes: the
    /// snap hysteresis may hold the puck, but past the fork the trip does not keep advancing
    /// along the mainline on it; it asks for a new route.
    func testCloseCollectorAfterAForkStopsEarningProgress() {
        let path = Path([(0, 0), (3_000, 0)])
        // The fork is made at 800 m: the maneuver at a step's start is the step before's.
let r = route(path, steps: [("Keep left", 0, "FORK_LEFT"), ("Continue", 800, nil), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (800, 0), (1_000, -30), (3_000, -30)])
        let fixes = trace(drive, speed: { _ in 20 }, hz: 1, duration: 100)
        let (outcome, _) = replay(r, fixes)
        XCTAssertGreaterThanOrEqual(outcome.reroutes, 1)
    }

    /// A same-route hold, then the fixes stop: only the puck moves; the trip does not dead
    /// reckon its steps or speech past the next maneuver on the hold.
    func testHeldCarDoesNotCoastTheTripAlong() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 900, "TURN_RIGHT"), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(400, 0), altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        for t in 1...8 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(400 + Double(t) * 20, 70), altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 5,
                                               course: 90, speed: 20, timestamp: now))
        }
        navigation.keptCurrentRoute(.same)
        let step = navigation.currentStepIndex
        let remaining = navigation.remainingDistance
        for t in stride(from: 9.0, through: 40, by: 0.5) { now = base.addingTimeInterval(t); navigation.coast(at: now) }
        XCTAssertEqual(navigation.currentStepIndex, step, "no step advanced on the hold")
        XCTAssertEqual(navigation.remainingDistance, remaining, accuracy: 0.5, "nor the distance left")
    }

    /// The speed limit is confirmed only from a fresh measured position: vague fixes and dead
    /// reckoning keep the puck moving but do not renew the sign.
    func testVagueFixesDoNotRenewTheSpeedLimit() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        XCTAssertTrue(navigation.isFixMeasuredOnRoute)
        for t in 1...8 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 20, 60), altitude: 0, horizontalAccuracy: 80, verticalAccuracy: 50,
                                               course: -1, speed: -1, timestamp: now))
        }
        XCTAssertFalse(navigation.isFixMeasuredOnRoute)
    }

    // MARK: Review round 5 (Opus, Fable)

    /// Held on the route after a same-route answer: the banner keeps counting down to the turn
    /// and "In 150 m, turn right" is still said; the held puck never jumps back when the car
    /// brakes.
    func testHeldCarStillCountsDownAndWarnsOfTheTurn() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 300, "TURN_RIGHT"), ("Arrive", 1_100, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        var spoken: [String] = []
        navigation.onAnnouncement = { spoken.append($0) }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(400, 0), altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 5,
                                           course: 90, speed: 15, timestamp: now))
        for t in 1...6 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(400 + Double(t) * 15, 70), altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        navigation.keptCurrentRoute(.same)
        spoken = []
        var distances: [Double] = []
        var alongs: [Double] = []
        for t in 7...40 {
            now = base.addingTimeInterval(Double(t))
            let speed: Double = t > 20 && t < 25 ? 0 : 15
            navigation.update(with: CLLocation(coordinate: at(490 + Double(t - 6) * 15, 70), altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 5,
                                               course: 90, speed: speed, timestamp: now))
            if let d = navigation.distanceToNextManeuver { distances.append(d) }
            if let v = navigation.vehicle { alongs.append(v.coordinate.longitude) }
        }
        XCTAssertTrue(zip(distances, distances.dropFirst()).contains { $0 > $1 }, "the countdown moves")
        XCTAssertTrue(spoken.contains { $0.hasPrefix("In ") && $0.hasSuffix("Turn right") }, "\(spoken)")
        XCTAssertTrue(zip(alongs, alongs.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 }, "the held puck never jumps back")
    }

    /// In a car park the router puts its answer on the nearest road, well away from where it was
    /// asked: taken (the best there is), not refused as stale until the car finds a road.
    func testAnswerTheRouterMovedToTheNearestRoadIsTaken() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 300), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 0, speed: 3, timestamp: now))
        let origin = at(500, 300)
        let snapped = RouteOption(coordinates: [at(620, 300), at(620, 900)], travelTime: 100, distanceMeters: 600, summary: "", transitSteps: [])
        XCTAssertEqual(navigation.rerouteVerdict(for: snapped, origin: origin, askedAt: now, allowSame: true), .adopt)
    }

    /// A jam in a tunnel that hands out vague fixes: once they sit well behind the dead-reckoned
    /// position twice running, it stops running on at the entry speed.
    func testJammedTunnelStopsDeadReckoning() {
        let path = Path([(0, 0), (4_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 4_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(4_000, 0))
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        // Stuck at ~560 m; vague fixes there, 100 m accuracy.
        for t in 1...30 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(560 + Double(Int(t) % 3), 10), altitude: 0, horizontalAccuracy: 100, verticalAccuracy: 50,
                                               course: -1, speed: -1, timestamp: now))
        }
        XCTAssertLessThan(3_500 - navigation.remainingDistance, 400, "not carried 600 m on at 20 m/s")
    }

    /// The other screen's copy of a refused jump does not count as a second refusal (which
    /// would let the next glitch through).
    func testCopyOfARefusedFixIsNotCountedTwice() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        now = now.addingTimeInterval(1)
        let glitch = CLLocation(coordinate: at(1_900, 600), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                course: 90, speed: 20, timestamp: now)
        XCTAssertEqual(navigation.update(with: glitch), .refused)
        XCTAssertEqual(navigation.update(with: glitch), .refused)
        now = now.addingTimeInterval(1)
        XCTAssertEqual(navigation.update(with: CLLocation(coordinate: at(-1_000, -900), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                                          course: 90, speed: 20, timestamp: now)), .refused,
                       "a second, different glitch is still refused")
    }

    // MARK: Review round 6 (Sol)

    /// A missed fork onto a collector 40 m off with 10 m fixes: around the fork progress needs
    /// fixes within 20 m, and the gap grows past the fixes' own scatter, so it reroutes. At 1
    /// and 5 Hz. (A gap within the fixes' own error is not judged.)
    func testCollectorWithVagueFixesAfterAForkReroutes() {
        for hz in [1.0, 5.0] {
            let path = Path([(0, 0), (3_000, 0)])
            // The fork is made at 800 m: the maneuver at a step's start is the step before's.
let r = route(path, steps: [("Keep left", 0, "FORK_LEFT"), ("Continue", 800, nil), ("Arrive", 3_000, nil)])
            let drive = Path([(0, 0), (800, 0), (1_000, -40), (3_000, -40)])
            let fixes = trace(drive, speed: { _ in 20 }, hz: hz, duration: 100, faults: Faults(accuracy: { _ in 10 }))
            let (outcome, _) = replay(r, fixes)
            XCTAssertGreaterThanOrEqual(outcome.reroutes, 1, "\(hz) Hz")
        }
    }

    /// A jam in a tunnel with the timer ticking between vague fixes: the timer does not carry
    /// the trip on either.
    func testJammedTunnelTimerDoesNotCoast() {
        let path = Path([(0, 0), (4_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 4_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(4_000, 0))
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        for t in stride(from: 0.5, through: 30, by: 0.5) {
            now = base.addingTimeInterval(t)
            if t == t.rounded() {
                navigation.update(with: CLLocation(coordinate: at(560 + Double(Int(t) % 3), 10), altitude: 0, horizontalAccuracy: 100, verticalAccuracy: 50,
                                                   course: -1, speed: -1, timestamp: now))
            } else {
                navigation.coast(at: now)
            }
        }
        XCTAssertLessThan(3_500 - navigation.remainingDistance, 400)
    }

    // MARK: Review round 6 (Opus, Fable)

    /// Downtown drift: fixes 25-35 m off for five seconds beside an ordinary "Continue onto"
    /// step on a straight road. Not a fork: no reroute, no hold, every step in order.
    func testCanyonDriftBesideAnOrdinaryStepDoesNotReroute() {
        let path = Path([(0, 0), (1_800, 0)])
        let r = route(path, steps: [("Continue onto Main", 0, nil), ("Turn right", 600, nil), ("Arrive", 1_800, nil)])
        let fixes = trace(path, speed: { _ in 12 }, hz: 1, duration: 160, faults: Faults(
            offset: { $0 > 45 && $0 < 51 ? 30 : 0 }, accuracy: { _ in 10 }))
        let (outcome, _) = replay(r, fixes)
        XCTAssertEqual(outcome.reroutes, 0)
        XCTAssertEqual(outcome.steps, [0, 1, 2])
    }

    // MARK: Review round 7 (Opus)

    /// 12-20 m fixes scattering 20-30 m off after a slight step under an interchange: noise,
    /// not a collector. No reroute.
    func testBiasedFixesAfterASlightStepDoNotReroute() {
        let path = Path([(0, 0), (2_000, 0)])
        let r = route(path, steps: [("Bear right", 0, "TURN_SLIGHT_RIGHT"), ("Continue", 600, nil), ("Arrive", 2_000, nil)])
        let fixes = trace(path, speed: { _ in 15 }, hz: 1, duration: 150, faults: Faults(
            offset: { $0 > 42 && $0 < 60 ? 24 : 0 }, accuracy: { $0 > 42 && $0 < 60 ? 16 : 6 }))
        let (outcome, _) = replay(r, fixes)
        XCTAssertEqual(outcome.reroutes, 0)
        XCTAssertEqual(outcome.steps, [0, 1, 2])
    }

    // MARK: Review round 8 (Opus)

    /// Held after a same-route answer with fixes still arriving: at the turn the hold ends and
    /// the banner keeps the held distance (no jump back to where trust was frozen).
    func testHoldEndingAtTheTurnWithFixesKeepsTheDistance() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 700, "TURN_RIGHT"), ("Arrive", 1_500, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(300, 0), altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 5,
                                           course: 90, speed: 15, timestamp: now))
        for t in 1...6 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(300 + Double(t) * 15, 70), altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        navigation.keptCurrentRoute(.same)
        var lastNearTurn: Double?
        for t in 7...40 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(390 + Double(t - 6) * 15, 70), altitude: 0, horizontalAccuracy: 15, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
            if let d = navigation.distanceToNextManeuver, d <= 60 { lastNearTurn = d }
            if let d = navigation.distanceToNextManeuver, lastNearTurn != nil, t < 40 {
                XCTAssertLessThanOrEqual(d, 60, "no jump back up after the hold ended at the turn (t=\(t))")
            }
        }
        XCTAssertNotNil(lastNearTurn)
    }

    // MARK: Review round 8 (Fable)

    /// A shallow split whose gap only reaches the divergence threshold some 400 m past the
    /// fork: the stricter regime is counted from where the run began, so it reroutes while the
    /// collector is still under 45 m off (before plain off-route would).
    func testShallowSplitOpeningLateStillReroutesEarly() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Keep left", 0, "FORK_LEFT"), ("Continue", 800, nil), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (800, 0), (1_500, -50), (3_000, -60)])
        let fixes = trace(drive, speed: { _ in 20 }, hz: 1, duration: 100, faults: Faults(accuracy: { _ in 5 }))
        let (outcome, _) = replay(r, fixes, until: 67)
        XCTAssertGreaterThanOrEqual(outcome.reroutes, 1)
    }

    /// Stopped in a tunnel with the receiver repeating one identical coordinate: the jam brake
    /// still stops dead reckoning once the estimate is well past it.
    func testJamWithIdenticalRepeatedFixesStopsDeadReckoning() {
        let path = Path([(0, 0), (4_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 4_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(4_000, 0))
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        for t in stride(from: 0.5, through: 60, by: 0.5) {
            now = base.addingTimeInterval(t)
            if t == t.rounded() {
                navigation.update(with: CLLocation(coordinate: at(560, 10), altitude: 0, horizontalAccuracy: 100, verticalAccuracy: 50,
                                                   course: -1, courseAccuracy: -1, speed: 0, speedAccuracy: 1, timestamp: now))
            } else {
                navigation.coast(at: now)
            }
        }
        XCTAssertLessThan(3_500 - navigation.remainingDistance, 500, "not carried 1.2 km on at 20 m/s")
        XCTAssertLessThan(navigation.vehicle?.speed ?? 0, 1, "the entry speed is not shown while stopped")
    }

    /// Paused by the jam brake with fixes that carry no speed: the speed shown is unknown,
    /// not the entry speed (which would keep the over-limit badge and camera warnings going).
    func testJamPauseShowsNoSpeed() {
        let path = Path([(0, 0), (4_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 4_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(4_000, 0))
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        for t in 1...30 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(560 + Double(t % 3), 10), altitude: 0, horizontalAccuracy: 100, verticalAccuracy: 50,
                                               course: -1, speed: -1, timestamp: now))
        }
        XCTAssertNotEqual(navigation.vehicle?.speed ?? -1, 20, "not the entry speed")
        XCTAssertEqual(navigation.vehicle?.speedWithheld, true, "CarPlay works none out from the raw fixes either")
        // A good fix without a speed of its own, a second later and where the car stopped: the
        // entry speed (or a decayed share of it) does not come back.
        now = base.addingTimeInterval(31)
        navigation.update(with: CLLocation(coordinate: at(561, 0), altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 5,
                                           course: -1, speed: -1, timestamp: now))
        XCTAssertLessThan(navigation.vehicle?.speed ?? -1, 1, "no speed carried out of the jam")
    }

    /// The receiver stuck on the tunnel mouth's coordinate (no speed reading) while the car
    /// drives on at 20 m/s: the repeats do not stop dead reckoning.
    func testRepeatedTunnelMouthAtSpeedKeepsDeadReckoning() {
        let path = Path([(0, 0), (4_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 4_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(4_000, 0))
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        for t in stride(from: 0.5, through: 60, by: 0.5) {
            now = base.addingTimeInterval(t)
            if t == t.rounded() {
                navigation.update(with: CLLocation(coordinate: at(510, 5), altitude: 0, horizontalAccuracy: 100, verticalAccuracy: 50,
                                                   course: -1, speed: -1, timestamp: now))
            } else {
                navigation.coast(at: now)
            }
        }
        XCTAssertGreaterThan(3_500 - navigation.remainingDistance, 800, "carried on through the tunnel")
    }

    // MARK: Review round 9 (Sol)

    /// Off the route, the car turns again and GPS goes vague while the router answers: the
    /// last good fix is from before the request, so it cannot approve the answer.
    func testOffRouteAnswerNeedsAFixFromAfterTheRequest() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...4 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 15, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        for t in 5...12 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(560 + Double(t - 4) * 15, 0), altitude: 0, horizontalAccuracy: 120, verticalAccuracy: 50,
                                               course: -1, speed: -1, timestamp: now))
        }
        let answer = RouteOption(coordinates: [at(570, 0), at(570, 1_000)], travelTime: 100, distanceMeters: 1_000, summary: "", transitSteps: [])
        XCTAssertEqual(navigation.rerouteVerdict(for: answer, askedAt: base.addingTimeInterval(9), allowSame: false, offRoute: true), .noFix)
        // An added stop is still taken (its origin was the trusted point).
        XCTAssertEqual(navigation.rerouteVerdict(for: answer, askedAt: base.addingTimeInterval(9), allowSame: false, checkCourse: false, offRoute: false), .adopt)
        // A good fix just after asking, then vague ones for eight seconds: too old to judge by.
        now = base.addingTimeInterval(13)
        navigation.update(with: CLLocation(coordinate: at(700, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 15, timestamp: now))
        for t in 14...21 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(700 + Double(t - 13) * 15, 0), altitude: 0, horizontalAccuracy: 120, verticalAccuracy: 50,
                                               course: -1, speed: -1, timestamp: now))
        }
        XCTAssertEqual(navigation.rerouteVerdict(for: answer, askedAt: base.addingTimeInterval(12), allowSame: false, offRoute: true), .noFix)
    }

    /// The first fix past a missed ramp (one rejected match, still on the route for the lane
    /// row) does not confirm the old road's speed limit.
    func testFirstUnmatchedFixDoesNotConfirmTheSpeedLimit() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...4 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 20, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 20, timestamp: now))
        }
        XCTAssertTrue(navigation.isFixMeasuredOnRoute)
        now = base.addingTimeInterval(5)
        navigation.update(with: CLLocation(coordinate: at(600, 70), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 60, speed: 20, timestamp: now))
        XCTAssertFalse(navigation.isFixMeasuredOnRoute)
        // Off the route: the speed limit is looked up at the fix itself, not on the route.
        let offFix = CLLocation(coordinate: at(600, 70), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                course: 60, speed: 20, timestamp: now)
        XCTAssertEqual(navigation.speedLimitPosition(for: offFix).coordinate.latitude, offFix.coordinate.latitude)
    }

    // MARK: Review round 11 (Sol)

    /// A missed turn onto a street 40 m beside the route, 5 m fixes: outside the snap hold but
    /// never "clear" by the margin. Beside the maneuver, six seconds of that is leaving.
    func testMissedTurnOntoAStreetJustBesideTheRouteReroutes() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 800, "TURN_RIGHT"), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (790, 0), (800, -40), (3_000, -40)])
        let fixes = trace(drive, speed: { _ in 15 }, hz: 1, duration: 90, faults: Faults(accuracy: { _ in 5 }))
        let (outcome, _) = replay(r, fixes, until: 72)
        XCTAssertGreaterThanOrEqual(outcome.reroutes, 1)
    }

    /// Downtown, a right turn made as routed, then a 30 m canyon bias that appears about 40 m
    /// down the new street and stays: a plain turn behind where the gap began was made, so the
    /// steady gap is GPS beside the road, not a missed turn. No reroute.
    func testBiasAppearingJustAfterATurnMadeAsRoutedDoesNotReroute() {
        let path = Path([(0, 0), (800, 0), (800, -1_500)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 800, "TURN_RIGHT"), ("Arrive", 2_300, nil)])
        // Left of travel heading south is east: 30 m once the car is 40 m past the corner.
        let fixes = trace(path, speed: { _ in 12 }, hz: 1, duration: 140, faults: Faults(
            offset: { t in t * 12 >= 840 ? 30 : 0 }, accuracy: { _ in 5 }))
        let (outcome, _) = replay(r, fixes, until: 140)
        XCTAssertEqual(outcome.reroutes, 0, "a bias after a turn made as routed is not leaving")
    }

    /// The same turn made as routed, but a 40 m bias (5 m fixes) from about 860 m, 60 m past
    /// the corner: outside the hold, so the missed-turn rule does judge it. The turn is behind
    /// the last on-route fix, not where the gap began. No reroute.
    func testFortyMetreBiasSixtyMetresAfterATurnMadeAsRoutedDoesNotReroute() {
        let path = Path([(0, 0), (800, 0), (800, -1_500)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 800, "TURN_RIGHT"), ("Arrive", 2_300, nil)])
        // Left of travel heading south is east.
        let fixes = trace(path, speed: { _ in 12 }, hz: 1, duration: 140, faults: Faults(
            offset: { t in t * 12 >= 860 ? 40 : 0 }, accuracy: { _ in 5 }))
        let (outcome, _) = replay(r, fixes, until: 140)
        XCTAssertEqual(outcome.reroutes, 0, "a bias 60 m after a turn made as routed is not leaving")
    }

    /// The route jogs right at 800 m and left again 40 m on; the car misses the jog and carries
    /// straight on, 40 m north of the route the whole way: a steady parallel street from the
    /// corner. That gap began at the turn, so it is the missed turn. Rerouted.
    func testSteadyParallelStreetJustPastAMissedPlainTurnReroutes() {
        let path = Path([(0, 0), (800, 0), (800, -40), (3_000, -40)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 800, "TURN_RIGHT"),
                                    ("Turn left", 840, "TURN_LEFT"), ("Arrive", 3_040, nil)])
        let drive = Path([(0, 0), (3_000, 0)])
        let fixes = trace(drive, speed: { _ in 12 }, hz: 1, duration: 120, faults: Faults(accuracy: { _ in 5 }))
        let (outcome, _) = replay(r, fixes, until: 120)
        XCTAssertGreaterThanOrEqual(outcome.reroutes, 1, "a steady street beside the route from a missed turn is leaving")
    }

    /// A missed right turn onto a street 40 m beside the route (as above), but one fix about
    /// three seconds past the corner dips to 34 m, back inside the hold: the run beside the
    /// route starts again past the corner. The turn is judged from the last on-route fix, so it
    /// still counts. Rerouted.
    func testMissedPlainTurnWithOneFixDippingBackStillReroutes() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 800, "TURN_RIGHT"), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (790, 0), (800, -40), (3_000, -40)])
        // Left of travel (east) is north, toward the route: 6 m puts that one fix 34 m from it.
        let corner = 800.0 / 15
        let fixes = trace(drive, speed: { _ in 15 }, hz: 1, duration: 90, faults: Faults(
            offset: { t in abs(t - (corner + 3)) < 0.5 ? 6 : 0 }, accuracy: { _ in 5 }))
        let (outcome, _) = replay(r, fixes, until: 72)
        XCTAssertGreaterThanOrEqual(outcome.reroutes, 1, "one fix back inside the hold doesn't hide the missed turn")
    }

    /// Paused by the jam brake (a repeated coordinate reading standstill), then the receiver
    /// reads movement while the coordinate stays cached: dead reckoning resumes.
    func testMovingReadingsReleaseTheJamBrake() {
        let path = Path([(0, 0), (4_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 4_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(4_000, 0))
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        func vague(_ t: Double, speed: Double) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(560, 10), altitude: 0, horizontalAccuracy: 100, verticalAccuracy: 50,
                                               course: -1, courseAccuracy: -1, speed: speed, speedAccuracy: 1, timestamp: now))
        }
        for t in 1...30 { vague(Double(t), speed: 0) }
        let paused = navigation.remainingDistance
        for t in 31...40 { vague(Double(t), speed: 10) }
        XCTAssertLessThan(navigation.remainingDistance, paused - 50, "carried on at the speed read")
    }

    /// Speedless fixes at 5 Hz, each step inside the fixes' doubt: the trip works the speed out
    /// over two seconds, and that one number is the vehicle's for both screens.
    func testSpeedFromSeveralFixesWhenEachStepIsInsideTheDoubt() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for i in 0...20 {
            now = base.addingTimeInterval(Double(i) * 0.2)
            navigation.update(with: CLLocation(coordinate: at(500 + Double(i) * 1.6, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: -1, speed: -1, timestamp: now))
        }
        XCTAssertEqual(navigation.currentSpeed ?? 0, 8, accuracy: 1)
        XCTAssertEqual(navigation.vehicle?.speed ?? 0, 8, accuracy: 1)
    }

    // MARK: Review round 12 (Sol)

    /// Two fixes 40 m beside the route near a turn, an eight-second outage, one more beside it:
    /// the outage is not six seconds seen off the route. No reroute on the first fix back.
    func testOutageDoesNotCountAsTimeBesideTheRoute() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 800, "TURN_RIGHT"), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(3_000, 0))
        for t in 0...10 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(600 + Double(t) * 15, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        for t in 11...12 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(600 + Double(t) * 15, -40), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        now = base.addingTimeInterval(20)
        navigation.update(with: CLLocation(coordinate: at(900, -40), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 15, timestamp: now))
        XCTAssertEqual(navigation.offRouteRerouteCount, 0)
    }

    // MARK: Review round 13 (Sol, Fable)

    /// Steady 4 m/s on speedless 10 m fixes: two seconds of movement is inside the doubt, six
    /// is not, and the recent rate matches it. The speed is kept, not decayed while moving.
    func testSteadySlowSpeedFromSpeedlessFixesIsKept() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...12 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 4, 0), altitude: 0, horizontalAccuracy: 10, verticalAccuracy: 5,
                                               course: -1, speed: -1, timestamp: now))
        }
        XCTAssertEqual(navigation.currentSpeed ?? 0, 4, accuracy: 1)
    }

    /// 10 m/s on speedless 10 m fixes, then stopped: the speed is not held at the old rate from
    /// the window or fading from it. The car moving forward over every part of the latest two
    /// seconds is what keeps a rate, not distance across the window alone.
    func testStopOnSpeedlessFixesDropsTheSpeed() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...10 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 10, 0), altitude: 0, horizontalAccuracy: 10, verticalAccuracy: 5,
                                               course: -1, speed: -1, timestamp: now))
        }
        XCTAssertEqual(navigation.currentSpeed ?? 0, 10, accuracy: 1.5, "moving: the window gives the rate")
        var speeds: [Double] = []
        for t in 11...14 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(600, 0), altitude: 0, horizontalAccuracy: 10, verticalAccuracy: 5,
                                               course: -1, speed: -1, timestamp: now))
            speeds.append(navigation.currentSpeed ?? 0)
        }
        XCTAssertLessThan(speeds[0], 10, "the first still fix does not keep the window's rate")
        XCTAssertEqual(speeds[1], 0, accuracy: 0.01, "two seconds without moving forward is stopped")
        XCTAssertEqual(speeds[3], 0, accuracy: 0.01)
    }

    /// Stopped with the fixes wandering a metre or two beside the road: the sideways wander
    /// keeps no speed from the window. Then steady 4 m/s again comes back within a few seconds.
    func testWanderAfterAStopOnSpeedlessFixesIsNotSpeed() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...8 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 8, 0), altitude: 0, horizontalAccuracy: 10, verticalAccuracy: 5,
                                               course: -1, speed: -1, timestamp: now))
        }
        // Irregular wander, so the fix two seconds back is not always on the same side.
        let wander: [Double] = [1.2, -0.8, 0.4, -1.2, 0.8, -0.4]
        for t in 9...14 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(564, wander[t - 9]), altitude: 0, horizontalAccuracy: 10,
                                               verticalAccuracy: 5, course: -1, speed: -1, timestamp: now))
        }
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 0, accuracy: 0.01, "wander in place is a stop, not speed")
        for t in 15...24 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(564 + Double(t - 14) * 4, 0), altitude: 0, horizontalAccuracy: 10,
                                               verticalAccuracy: 5, course: -1, speed: -1, timestamp: now))
        }
        XCTAssertEqual(navigation.currentSpeed ?? 0, 4, accuracy: 1, "moving again: the rate comes back")
    }

    /// 5 Hz speedless fixes at 10 m/s, then stopped with sub-metre jitter: each step sits
    /// inside the fixes' doubt, so only the window sees the movement. Once the last second has
    /// stopped moving forward the old rate is not kept, and two seconds on the car is stopped
    /// and stays stopped through the jitter.
    func testStopOnFiveHertzSpeedlessFixesDropsTheSpeed() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        func fix(_ i: Int, east: Double, north: Double = 0) {
            now = base.addingTimeInterval(Double(i) * 0.2)
            navigation.update(with: CLLocation(coordinate: at(east, north), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: -1, speed: -1, timestamp: now))
        }
        for i in 0...50 { fix(i, east: 500 + Double(i) * 2) }
        XCTAssertEqual(navigation.currentSpeed ?? 0, 10, accuracy: 1.5, "moving: the window gives the rate")
        let jitter: [Double] = [0.3, -0.2, 0.1, -0.3, 0.2, 0, -0.1]
        var speeds: [Double?] = []
        for i in 51...85 {
            let j = jitter[i % jitter.count]
            fix(i, east: 600 + j, north: -j)
            speeds.append(navigation.currentSpeed)
        }
        // speeds[k] is the fix (k + 1) * 0.2 s after the stop: index 9 is two seconds on.
        XCTAssertLessThan(try XCTUnwrap(speeds[5]), 8, "a second after the stop the old rate is not kept")
        for k in 9..<speeds.count {
            XCTAssertEqual(try XCTUnwrap(speeds[k], "a speed at fix \(k)"), 0, accuracy: 0.01, "stopped from two seconds on (fix \(k))")
        }
    }

    /// 5 Hz speedless fixes at a steady 3 m/s with sub-metre jitter: every step is inside the
    /// doubt and some go backwards a little, but the car keeps moving forward each second, so
    /// the rate holds.
    func testSteadySlowSpeedOnFiveHertzJitteryFixesIsKept() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        let jitter: [Double] = [0.3, -0.2, 0.1, -0.3, 0.2, 0, -0.1]
        var low = Double.infinity
        for i in 0...75 {
            now = base.addingTimeInterval(Double(i) * 0.2)
            let j = jitter[i % jitter.count]
            navigation.update(with: CLLocation(coordinate: at(500 + Double(i) * 0.6 + j, j), altitude: 0, horizontalAccuracy: 5,
                                               verticalAccuracy: 5, course: -1, speed: -1, timestamp: now))
            if i >= 30 { low = min(low, navigation.currentSpeed ?? 0) }
        }
        XCTAssertEqual(navigation.currentSpeed ?? 0, 3, accuracy: 0.8)
        XCTAssertGreaterThan(low, 1.5, "the rate never drops out while the car keeps moving")
    }

    /// Speedless fixes at `intervals` (cycled), 10 m/s on 5 m fixes, then stopped. Returns each
    /// fix's time since the stop and the speed after it, for the fixes after the stop.
    private func stopSpeeds(intervals: [Double], accuracy: Double = 5) -> (moving: [Double?], stopped: [(after: Double, speed: Double?)]) {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        var t = 0.0, k = 0
        var moving: [Double?] = []
        func fix(east: Double) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(east, 0), altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                                               course: -1, speed: -1, timestamp: now))
        }
        while t < 20 {
            fix(east: 500 + t * 10)
            if t >= 7 { moving.append(navigation.currentSpeed) }
            t += intervals[k % intervals.count]; k += 1
        }
        // The last fix before the stop is where the car stops, at `stop`.
        t -= intervals[(k - 1) % intervals.count]
        let stop = t, stopEast = 500 + t * 10
        var stopped: [(after: Double, speed: Double?)] = []
        while t < stop + 8 {
            t += intervals[k % intervals.count]; k += 1
            fix(east: stopEast)
            stopped.append((t - stop, navigation.currentSpeed))
        }
        return (moving, stopped)
    }

    /// Fixes every 0.98 s: the car is stopped at the second fix after it stops (1.96 s), as at
    /// exactly 1 Hz, not at the third (2.94 s) because the second is a hair under two seconds.
    func testStopAtJustUnderOneHertzIsTimedLikeOneHertz() throws {
        let (moving, stopped) = stopSpeeds(intervals: [0.98], accuracy: 10)
        for speed in moving { XCTAssertEqual(try XCTUnwrap(speed), 10, accuracy: 1.5) }
        XCTAssertGreaterThan(try XCTUnwrap(stopped[0].speed), 0, "one still fix is not yet a stop")
        for (after, speed) in stopped.dropFirst() {
            XCTAssertEqual(try XCTUnwrap(speed, "a speed \(after) s on"), 0, accuracy: 0.01, "stopped \(after) s on")
        }
    }

    /// An irregular cadence (0.3 s to 1.2 s apart): the rate holds while moving, and the car is
    /// stopped on every fix from two seconds after the stop, whatever fell where.
    func testStopOnIrregularCadenceIsJudgedByTimeStill() throws {
        let (moving, stopped) = stopSpeeds(intervals: [0.4, 1.2, 0.7, 1.0, 0.3, 0.9])
        for speed in moving { XCTAssertEqual(try XCTUnwrap(speed), 10, accuracy: 2) }
        for (after, speed) in stopped where after >= 1.85 {
            XCTAssertEqual(try XCTUnwrap(speed, "a speed \(after) s on"), 0, accuracy: 0.01, "stopped \(after) s on")
        }
        XCTAssertTrue(stopped.contains { $0.after < 3.1 && $0.speed == 0 }, "the first stop reading within a fix of two seconds")
    }

    /// Creeping at 0.4 m/s on sharp (1 m) speedless fixes: under the stop's half a metre a
    /// second over two seconds, but plain over the window, so it reads as creeping, not 0.
    /// Then stopped with fixes jittering a few decimetres: 0.
    func testCreepingOnSharpFixesKeepsItsRateAndJitterInPlaceIsAStop() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        let jitter: [Double] = [0.1, -0.1, 0.05, -0.05, 0]
        for t in 0...20 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 0.4 + jitter[t % 5], 0), altitude: 0, horizontalAccuracy: 1,
                                               verticalAccuracy: 1, course: -1, speed: -1, timestamp: now))
            if t >= 7 { XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed, "creeping at \(t) s"), 0.4, accuracy: 0.2, "creeping at \(t) s") }
        }
        let still: [(Double, Double)] = [(0.3, 0), (-0.2, 0.2), (0, -0.3), (0.2, 0.1), (-0.3, -0.1)]
        for t in 21...32 {
            now = base.addingTimeInterval(Double(t))
            let (e, n) = still[t % still.count]
            navigation.update(with: CLLocation(coordinate: at(508 + e, n), altitude: 0, horizontalAccuracy: 1,
                                               verticalAccuracy: 1, course: -1, speed: -1, timestamp: now))
        }
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 0, accuracy: 0.01, "jitter in place is a stop")
    }

    /// 10 Hz speedless fixes at 10 m/s, then stalled with the fixes swirling a metre or so
    /// (too far apart to call a stop, too little to call movement): the window gives no answer,
    /// and the old speed fades with time though each fix is under a fifth of a second on.
    func testStalledTenHertzStreamFadesTheOldSpeed() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        func fix(_ i: Int, east: Double, north: Double = 0) {
            now = base.addingTimeInterval(Double(i) * 0.1)
            navigation.update(with: CLLocation(coordinate: at(east, north), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: -1, speed: -1, timestamp: now))
        }
        for i in 0...100 { fix(i, east: 500 + Double(i)) }
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 1.5)
        let swirl: [(Double, Double)] = [(0.8, 0.8), (-0.8, -0.8), (0.8, -0.8), (-0.8, 0.8)]
        for i in 101...130 {
            let (e, n) = swirl[i % swirl.count]
            fix(i, east: 600 + e, north: n)
        }
        XCTAssertLessThan(try XCTUnwrap(navigation.currentSpeed), 6, "three seconds stalled: faded, not held at 10")
    }

    /// Speedless fixes at 10 m/s, then no fix at all for 15 s (past the outage), then a usable
    /// speedless fix: it has no speed of its own or from movement, and the speed going in is
    /// not carried on. Moving fixes after it measure the speed again.
    func testSpeedGoingIntoAnOutageIsNotInheritedAfterIt() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        func fix(_ t: Double) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(500 + t * 10, 0), altitude: 0, horizontalAccuracy: 10, verticalAccuracy: 5,
                                               course: -1, speed: -1, timestamp: now))
        }
        for t in 0...10 { fix(Double(t)) }
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 1.5)
        fix(25)
        XCTAssertNil(navigation.currentSpeed, "fifteen seconds without a fix: the old speed is let go")
        for t in 26...29 { fix(Double(t)) }
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 1.5, "measured again from the fixes after")
    }

    /// A missed turn onto a street 40 m beside the route whose first fix sat 44 m off: the
    /// settled gap still reroutes without waiting for that fix to age out.
    func testMissedTurnWithAHighFirstFixStillReroutes() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 800, "TURN_RIGHT"), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(3_000, 0))
        for t in 0...10 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(640 + Double(t) * 15, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        for t in 11...20 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(640 + Double(t) * 15, t == 11 ? -44 : -40), altitude: 0, horizontalAccuracy: 5,
                                               verticalAccuracy: 5, course: 90, speed: 15, timestamp: now))
        }
        XCTAssertGreaterThanOrEqual(navigation.offRouteRerouteCount, 1)
    }

    // MARK: Review round 16 (Fable)

    /// 5 Hz speedless 3 m fixes at 10 m/s with one fix glitched 10 m ahead: a pair 0.2 s apart
    /// is not a speed (it would read 60 m/s); the window's two seconds carry the glitch at a
    /// fraction.
    func testOneGlitchAtFiveHertzIsNotASpeed() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        var highest = 0.0
        for i in 0...70 {
            now = base.addingTimeInterval(Double(i) * 0.2)
            navigation.update(with: CLLocation(coordinate: at(500 + Double(i) * 2 + (i == 50 ? 10 : 0), 0), altitude: 0, horizontalAccuracy: 3,
                                               verticalAccuracy: 3, course: -1, speed: -1, timestamp: now))
            if i >= 15 { highest = max(highest, try XCTUnwrap(navigation.currentSpeed)) }
            // After it, including the fixes that judge from about two seconds back while the
            // glitched fix is there (59 to 61): the window does not start from it.
            if i > 50 {
                XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 2, "fix \(i), \(Double(i - 50) * 0.2) s after the glitch")
            }
        }
        XCTAssertLessThan(highest, 20, "the glitch reads at most half again the speed, not 60 m/s")
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 1.5)
    }

    /// Jittery 1 Hz speedless fixes (8 m, a metre or two each way) at a steady 4 m/s: one short
    /// step is within the fixes' wander, not a stop, so the speed does not saw down on it.
    func testJitteryOneHertzSpeedlessFixesDoNotSawTheSpeed() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        let jitter: [Double] = [1.8, -1.8, 0.9, -0.9, 0]
        var speeds: [Double] = []
        for t in 0..<40 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 4 + jitter[t % 5], 0), altitude: 0, horizontalAccuracy: 8,
                                               verticalAccuracy: 5, course: -1, speed: -1, timestamp: now))
            if t >= 8 { speeds.append(try XCTUnwrap(navigation.currentSpeed)) }
        }
        XCTAssertGreaterThan(speeds.min() ?? 0, 3.2, "no dips on the short steps: \(speeds)")
        XCTAssertLessThan(speeds.max() ?? 0, 4.8)
    }

    /// Stopped on 5 m speedless fixes that wander a metre and a half in place: more than a
    /// metre, still a stop (within 0.3 of the doubt).
    func testWanderOnFiveMetreFixesIsAStop() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0..<10 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 10, 0), altitude: 0, horizontalAccuracy: 5,
                                               verticalAccuracy: 5, course: -1, speed: -1, timestamp: now))
        }
        let wander: [(Double, Double)] = [(0.7, 0), (-0.7, 0.3), (0.2, -0.6), (-0.4, 0.5), (0.6, 0.4)]
        for t in 10..<20 {
            now = base.addingTimeInterval(Double(t))
            let (e, n) = wander[t % 5]
            navigation.update(with: CLLocation(coordinate: at(590 + e, n), altitude: 0, horizontalAccuracy: 5,
                                               verticalAccuracy: 5, course: -1, speed: -1, timestamp: now))
            if t >= 13 { XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 0, accuracy: 0.01, "stopped at \(t) s") }
        }
    }

    /// Two fixes 50 m beside the route, eight seconds without a fix, then the same: the time
    /// without fixes is not time seen off the route, so the first fixes back do not reroute.
    /// Six seconds of them after the gap still do.
    func testOutageBesideTheRouteIsNotTimeOffIt() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(3_000, 0))
        func fix(_ t: Double, north: Double) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(400 + t * 15, north), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        for t in 0...10 { fix(Double(t), north: 0) }
        fix(11, north: -50)
        fix(12, north: -50)
        for t in 20...22 {
            fix(Double(t), north: -50)
            XCTAssertEqual(navigation.offRouteRerouteCount, 0, "two fixes before the gap and \(t - 19) after are not three seconds off (at \(t))")
        }
        for t in 23...28 { fix(Double(t), north: -50) }
        XCTAssertGreaterThanOrEqual(navigation.offRouteRerouteCount, 1, "six seconds off after the gap")
    }

    /// Vague (30 m) fixes every two seconds scattering 60-110 m beside the route: the near ones
    /// are not clear of the route alone, only on average, and at this cadence three seconds
    /// held two fixes, never the three the average needs. Three fixes' worth is judged.
    func testScatteredVagueFixesEveryTwoSecondsReroute() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(3_000, 0))
        for t in stride(from: 0.0, through: 20, by: 2) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(400 + t * 15, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        for (k, t) in stride(from: 22.0, through: 50, by: 2).enumerated() {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(400 + t * 15, k % 2 == 0 ? -110 : -60), altitude: 0, horizontalAccuracy: 30,
                                               verticalAccuracy: 5, course: 90, speed: 15, timestamp: now))
        }
        XCTAssertGreaterThanOrEqual(navigation.offRouteRerouteCount, 1)
    }

    /// The missed fork onto a collector with 10 m fixes, at one fix every two seconds with a
    /// fix dropped now and then: a four-second gap at this cadence is a missed fix, not an
    /// outage, so the run beyond the entry radius carries on and the split is still judged.
    func testCollectorAfterAForkRerouteAtTwoSecondCadence() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Keep left", 0, "FORK_LEFT"), ("Continue", 800, nil), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (800, 0), (1_000, -40), (3_000, -40)])
        let dropped: Set<Int> = [44, 52, 60, 68]
        let fixes = trace(drive, speed: { _ in 20 }, hz: 0.5, duration: 100,
                          faults: Faults(accuracy: { _ in 10 }, dropped: { dropped.contains(Int($0.rounded())) }))
        let (outcome, navigation) = replay(r, fixes)
        XCTAssertGreaterThanOrEqual(outcome.reroutes, 1)
        XCTAssertEqual(navigation.usualFixInterval, 2, accuracy: 0.6)
    }

    /// The fix in hand matched again against new geometry (same route, denser line): it is not
    /// counted twice in the recent windows, and is not received again, so the coasting clock
    /// still runs from its real arrival.
    func testRematchDoesNotCountTheFixTwiceOrReceiveItAgain() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...5 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 15, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        let counts = navigation.recentWindowCounts
        // A second and a half after the fix the line is replaced; coasting waits two fix
        // intervals from the fix's arrival.
        now = base.addingTimeInterval(6.5)
        var denser = navigation.route!
        denser.coordinates = zip(denser.coordinates, denser.coordinates.dropFirst()).flatMap { a, b in
            [a, CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)]
        } + [denser.coordinates.last!]
        navigation.replaceGeometry(of: denser)
        XCTAssertEqual(navigation.recentWindowCounts.excess, counts.excess, "the same fix once")
        XCTAssertEqual(navigation.recentWindowCounts.offsets, counts.offsets)
        let before = navigation.remainingDistance
        now = base.addingTimeInterval(7.2)
        navigation.coast(at: now)
        XCTAssertLessThan(navigation.remainingDistance, before - 10, "coasting from the fix's arrival, not the re-match")
    }

    /// A reroute on the same drive keeps what describes the fixes: speedless 1 Hz fixes keep
    /// their window's speed straight on (no two seconds of fading), and the 2 s cadence stays.
    func testRerouteKeepsTheFixStream() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...12 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 10, 0), altitude: 0, horizontalAccuracy: 10,
                                               verticalAccuracy: 5, course: -1, speed: -1, timestamp: now))
        }
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 1.5)
        navigation.reroute(to: route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)]))
        for t in 13...14 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 10, 0), altitude: 0, horizontalAccuracy: 10,
                                               verticalAccuracy: 5, course: -1, speed: -1, timestamp: now))
            XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 1.5, "the window carries on at \(t) s")
        }
        XCTAssertEqual(navigation.usualFixInterval, 1, accuracy: 0.1)
    }

    /// A 4.5 s gap after steady 1 Hz fixes: judged against the 1 s cadence from before it, not
    /// one the gap raised, so it breaks the run beside the route.
    func testShortGapIsJudgedAgainstTheCadenceBeforeIt() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 800, "TURN_RIGHT"), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(3_000, 0))
        for t in 0...10 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(600 + Double(t) * 15, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        for t in [11.0, 12, 13, 17.5, 18.5] {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(600 + t * 15, -40), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        XCTAssertEqual(navigation.offRouteRerouteCount, 0)
    }

    // MARK: Review round 17 (Sol, Opus, Fable)

    /// Driving east, the car turns back along the route's own road: two fixes against it, an
    /// eight-second outage, then more. The outage is not time seen going the wrong way: the
    /// first fixes back neither reroute nor drop the puck; three seconds of them after it do.
    func testWrongWayIsJudgedSinceTheLastGap() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(3_000, 0))
        func fix(_ t: Double, east: Double, course: Double) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(east, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: course, speed: 15, timestamp: now))
        }
        for t in 0...10 { fix(Double(t), east: 400 + Double(t) * 15, course: 90) }
        fix(11, east: 540, course: 270)
        fix(12, east: 525, course: 270)
        for (k, t) in [20.0, 21, 22].enumerated() {
            fix(t, east: 420 - Double(k) * 15, course: 270)
            XCTAssertEqual(navigation.offRouteRerouteCount, 0, "two fixes before the gap and \(k + 1) after are not three seconds (at \(t))")
            XCTAssertTrue(navigation.isSnapped, "the puck stays on the line at \(t)")
            XCTAssertLessThanOrEqual(navigation.offRouteStreak, k + 1, "only fixes since the gap count toward the streak")
        }
        fix(23, east: 375, course: 270)
        XCTAssertGreaterThanOrEqual(navigation.offRouteRerouteCount, 1, "three seconds the wrong way after the gap")
    }

    /// One fix well beside the route, an eight-second outage, one more: two wide fixes either
    /// side of the gap are not three seconds wide of the line (the puck stays on it) nor a
    /// streak of two (guidance stays).
    func testWideFixesEitherSideOfAGapNeitherUnsnapNorStreak() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(3_000, 0))
        func fix(_ t: Double, north: Double) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(400 + t * 15, north), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        for t in 0...10 { fix(Double(t), north: 0) }
        fix(11, north: -50)
        XCTAssertEqual(navigation.offRouteStreak, 1)
        fix(19, north: -50)
        XCTAssertEqual(navigation.offRouteStreak, 1, "the fix before the gap is not part of this run")
        XCTAssertEqual(navigation.untrustedStreak, 1, "nor of the doubtful fixes in a row")
        XCTAssertTrue(navigation.isSnapped, "one wide fix since the gap does not drop the puck")
        XCTAssertTrue(navigation.isOnRouteForGuidance, "guidance stays")
        XCTAssertEqual(navigation.offRouteRerouteCount, 0)
    }

    /// One doubtful fix (50 m off), then the line is replaced: the re-match counts that fix
    /// once, so the streak stays at one and route-tied guidance is not hidden.
    func testRematchDoesNotCountADoubtfulFixTwice() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...5 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 15, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        now = base.addingTimeInterval(6)
        navigation.update(with: CLLocation(coordinate: at(590, -50), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 15, timestamp: now))
        XCTAssertEqual(navigation.untrustedStreak, 1)
        XCTAssertTrue(navigation.isOnRouteForGuidance)
        now = base.addingTimeInterval(6.5)
        var denser = navigation.route!
        denser.coordinates = zip(denser.coordinates, denser.coordinates.dropFirst()).flatMap { a, b in
            [a, CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)]
        } + [denser.coordinates.last!]
        navigation.replaceGeometry(of: denser)
        XCTAssertEqual(navigation.untrustedStreak, 1, "the same fix counted once")
        XCTAssertTrue(navigation.isOnRouteForGuidance, "guidance stays on one doubtful fix")
    }

    /// A vague tunnel fix reading its own movement, then the line is replaced: the re-match
    /// does not count that reading again (two in a row would release the jam brake), nor add
    /// a second garage sample.
    func testRematchOfAVagueFixDoesNotCountItsReadingTwice() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...5 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 15, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        now = base.addingTimeInterval(6)
        navigation.update(with: CLLocation(coordinate: at(590, 30), altitude: 0, horizontalAccuracy: 150, verticalAccuracy: 50,
                                           course: -1, courseAccuracy: -1, speed: 12, speedAccuracy: 1, timestamp: now))
        let before = navigation.vagueCounts
        XCTAssertEqual(before.moving, 1)
        now = base.addingTimeInterval(6.5)
        var denser = navigation.route!
        denser.coordinates = zip(denser.coordinates, denser.coordinates.dropFirst()).flatMap { a, b in
            [a, CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)]
        } + [denser.coordinates.last!]
        navigation.replaceGeometry(of: denser)
        XCTAssertEqual(navigation.vagueCounts.moving, 1, "one reading of movement, not two")
        XCTAssertEqual(navigation.vagueCounts.garage, before.garage)
    }

    /// Speedless fixes at 10 m/s, then fifteen seconds of a tunnel's speedless vague fixes
    /// (which let the entry speed stand for dead reckoning), then a usable speedless fix: no
    /// fix has measured the speed for fifteen seconds, so the entry speed is let go rather than
    /// faded on. Moving fixes after it measure the speed again.
    func testSpeedGoingIntoATunnelOfVagueFixesIsNotInheritedAfterIt() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        func fix(_ t: Double, accuracy: Double) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(500 + t * 10, 0), altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                                               course: -1, speed: -1, timestamp: now))
        }
        for t in 0...10 { fix(Double(t), accuracy: 10) }
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 1.5)
        for t in 11...25 { fix(Double(t), accuracy: 150) }
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 1.5, "the entry speed stands through the tunnel")
        fix(26, accuracy: 10)
        XCTAssertNil(navigation.currentSpeed, "sixteen seconds unmeasured: the entry speed is let go")
        for t in 27...30 { fix(Double(t), accuracy: 10) }
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 1.5, "measured again from the fixes after")
    }

    /// Two 4.2 s gaps in fixes beside the route at a turn, two seconds of fixes between them:
    /// the first gap is not averaged into the cadence, so the second is judged against 1 s and
    /// breaks the run too. Together the runs would be over six seconds beside the turn.
    func testSecondGapSoonAfterTheFirstStillBreaksTheRun() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 800, "TURN_RIGHT"), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(3_000, 0))
        for t in 0...10 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(600 + Double(t) * 15, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        for t in [11.0, 12, 16.2, 17.2, 18.2, 22.4, 23.4] {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(600 + t * 15, -40), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        XCTAssertEqual(navigation.offRouteRerouteCount, 0)
        XCTAssertEqual(navigation.usualFixInterval, 1, accuracy: 0.05, "the gaps are not the cadence")
    }

    /// A stream that really slows to a fix every four seconds: two long intervals in a row are
    /// the cadence, not gaps, and it follows.
    func testCadenceFollowsAStreamThatSlowsDown() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in stride(from: 0.0, through: 120, by: 4) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(500 + t * 10, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 10, timestamp: now))
        }
        XCTAssertEqual(navigation.usualFixInterval, 4, accuracy: 0.3)
    }

    /// Every answer starts back the way the car came (stale): asked at once again, then after
    /// five seconds on the rerouter's own sleep, then given up and said. The whole chain is
    /// awaited through `finished()`, retries included; nothing waits in real time.
    func testStaleChainRunsOnTheRerouterSleep() async {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let now = base
        navigation.clock = { now }
        var asked = 0
        navigation.rerouter.fetch = { request in
            asked += 1
            let o = request.origin
            return RouteOption(coordinates: [o, CLLocationCoordinate2D(latitude: o.latitude, longitude: o.longitude - 0.01)],
                               travelTime: 100, distanceMeters: 800, summary: "", transitSteps: [])
        }
        var slept: [TimeInterval] = []
        // The fetch timeout still runs (cancelled as each answer lands); the retries' waits are recorded.
        navigation.rerouter.sleep = { seconds in
            if seconds >= TripRerouter.fetchTimeout { try? await Task.sleep(for: .seconds(seconds)) } else { slept.append(seconds) }
        }
        var failures: [TripRerouter.Failure] = []
        navigation.rerouter.failureHandlers[UUID()] = { failures.append($0) }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 10, timestamp: now))
        navigation.rerouter.request(.offRoute)
        await navigation.rerouter.finished()
        XCTAssertEqual(asked, 3, "the first answer, at once again, then after five seconds")
        XCTAssertEqual(slept, [5])
        XCTAssertEqual(failures.map(\.reason), [.offRoute], "given up after the third")
    }

    /// A vague tunnel fix 170 m off the line, then the exit fix two seconds on: their
    /// coordinates are further apart than both doubts, but the tunnel fix's position says
    /// nothing about speed. The window measures the car's 10 m/s, not 70.
    func testTunnelExitIsNotASpeedFromTheVagueFixBefore() throws {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...10 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(500 + Double(t) * 10, 0), altitude: 0, horizontalAccuracy: 10,
                                               verticalAccuracy: 5, course: -1, speed: -1, timestamp: now))
        }
        now = base.addingTimeInterval(11)
        navigation.update(with: CLLocation(coordinate: at(610, 170), altitude: 0, horizontalAccuracy: 150, verticalAccuracy: 50,
                                           course: -1, speed: -1, timestamp: now))
        now = base.addingTimeInterval(13)
        navigation.update(with: CLLocation(coordinate: at(630, 0), altitude: 0, horizontalAccuracy: 10, verticalAccuracy: 5,
                                           course: -1, speed: -1, timestamp: now))
        XCTAssertEqual(try XCTUnwrap(navigation.currentSpeed), 10, accuracy: 2)
    }

    /// A 4.2 s gap, a vague fix, a usable one, then another 4.2 s interval: the vague fix
    /// between them means the two long intervals are not back to back, so the second is a gap
    /// too and the cadence stays at 1 s.
    func testLongIntervalsAroundAVagueFixAreNotTheStreamSlowing() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        func fix(_ t: Double, accuracy: Double = 5) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(500 + t * 15, 0), altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        for t in 0...10 { fix(Double(t)) }
        fix(14.2)
        fix(15.2, accuracy: 150)
        fix(16.2)
        fix(20.4)
        XCTAssertEqual(navigation.usualFixInterval, 1, accuracy: 0.05)
    }

    /// 3 m/s on 5 m speedless 1 Hz fixes, the window's oldest fix glitched 10 m back: the last
    /// two seconds are inside the doubt, so the rate is taken over the window, from the middle
    /// of its three oldest fixes, not from the glitch (which read 4.7 m/s).
    func testGlitchAtTheWindowsFarEndIsNotItsStart() throws {
        func fix(_ t: Double, east: Double) -> CLLocation {
            CLLocation(coordinate: at(east, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                       course: -1, speed: -1, timestamp: base.addingTimeInterval(t))
        }
        let window = (10...16).map { t in fix(Double(t), east: 500 + Double(t) * 3 - (t == 10 ? 10 : 0)) }
        let speed = try XCTUnwrap(NavigationViewModel.windowSpeed(of: window.last!, window: window))
        XCTAssertEqual(speed, 3, accuracy: 0.3)
    }

    /// Arriving in a garage: a speedless vague fix by the end of the route is a garage sample,
    /// and the line replaced then does not add it again.
    func testRematchOfAGarageFixAddsNoSecondSample() {
        let path = straight
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        for t in 0...5 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(2_900 + Double(t) * 15, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: now))
        }
        now = base.addingTimeInterval(6)
        navigation.update(with: CLLocation(coordinate: at(2_985, 20), altitude: 0, horizontalAccuracy: 150, verticalAccuracy: 50,
                                           course: -1, speed: -1, timestamp: now))
        XCTAssertEqual(navigation.vagueCounts.garage, 1, "a garage sample")
        now = base.addingTimeInterval(6.5)
        var denser = navigation.route!
        denser.coordinates = zip(denser.coordinates, denser.coordinates.dropFirst()).flatMap { a, b in
            [a, CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)]
        } + [denser.coordinates.last!]
        navigation.replaceGeometry(of: denser)
        XCTAssertEqual(navigation.vagueCounts.garage, 1, "the same fix, not a second sample")
    }

    // MARK: Build 83 tests (restored after the build 84 merge dropped them)

    /// Stopped near the end, then twelve seconds of silence, then stopped again: not ten
    /// seconds stopped. Arrival waits for a run of its own.
    func testGarageDwellDoesNotBridgeASilence() {
        let path = Path([(0, 0), (500, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 500, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.start(route: r, destinationName: "Garage", destinationCoordinate: at(500, 0))
        func fix(_ e: Double, at t: Double, accuracy: Double, speed: Double) {
            now = base.addingTimeInterval(t)
            navigation.update(with: CLLocation(coordinate: at(e, 0), altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                                               course: 90, speed: speed, timestamp: now))
        }
        fix(400, at: 0, accuracy: 5, speed: 10)
        fix(480, at: 8, accuracy: 55, speed: 0)
        fix(481, at: 20, accuracy: 60, speed: 0)
        XCTAssertFalse(navigation.hasAnnouncedArrival, "a stop either side of 12 s of silence")
        fix(481, at: 26, accuracy: 60, speed: 0)
        fix(481, at: 31, accuracy: 60, speed: 0)
        XCTAssertTrue(navigation.hasAnnouncedArrival, "ten seconds of its own")
    }

    /// Drift growing (50 m, then 8 m more each second) over the last 40 m before an ordinary
    /// turn, the turn then driven as routed: the gap grows, but the match keeps the route's
    /// pace and the turn is still ahead, so it is not taken for a missed turn.
    func testGrowingDriftJustBeforeATurnDoesNotReroute() {
        let path = Path([(0, 0), (600, 0), (600, -900)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 600, "TURN_RIGHT"), ("Arrive", 1_500, nil)])
        let fixes = trace(path, speed: { _ in 12 }, hz: 1, duration: 140, faults: Faults(
            offset: { $0 >= 46.5 && $0 < 49.5 ? 50 + ($0.rounded() - 47) * 8 : 0 }, accuracy: { _ in 10 }))
        let (outcome, _) = replay(r, fixes)
        XCTAssertEqual(outcome.reroutes, 0)
        XCTAssertEqual(outcome.steps, [0, 1, 2])
    }

    /// Straight on where the route turns right, at city speed: the nearest point on the route
    /// stays the corner, so only the growing gap shows it. Caught within a few seconds of the
    /// corner, before the next block.
    func testMissedRightTurnAtCitySpeedReroutesQuickly() {
        let path = Path([(0, 0), (500, 0), (500, -1_000)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 500, "TURN_RIGHT"), ("Arrive", 1_500, nil)])
        let drive = Path([(0, 0), (500, 0), (1_500, 0)])
        let fixes = trace(drive, speed: { _ in 10 }, hz: 1, duration: 80)
        var firstReroute: Double?
        _ = replay(r, fixes) { t, navigation in
            if firstReroute == nil, navigation.offRouteRerouteCount > 0 { firstReroute = t }
        }
        XCTAssertNotNil(firstReroute)
        XCTAssertLessThanOrEqual((firstReroute ?? 99) - 50, 7, "within a few seconds of the corner at 50 s")
    }

    /// Correlated drift running into an ordinary turn: 55 m off, claiming 10 m accuracy, with
    /// the route's course and pace, from 72 m before the corner to 12 m before it (the fixes
    /// at 44-49 s; bounds on the half second, as the trace's clock steps 0.05 s and a fix at
    /// the corner itself, thrown 55 m "left" of the next leg, is a missed turn). Not a missed turn
    /// (that crosses or grows from the corner with the match stalled there): no reroute, and
    /// the turn is taken as routed.
    func testOverconfidentBiasIntoAnOrdinaryTurnDoesNotReroute() {
        let path = Path([(0, 0), (600, 0), (600, -900)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 600, "TURN_RIGHT"), ("Arrive", 1_500, nil)])
        let fixes = trace(path, speed: { _ in 12 }, hz: 1, duration: 140, faults: Faults(
            offset: { $0 >= 43.5 && $0 < 49.5 ? 55 : 0 }, accuracy: { _ in 10 }))
        let (outcome, _) = replay(r, fixes)
        XCTAssertEqual(outcome.reroutes, 0)
        XCTAssertEqual(outcome.steps, [0, 1, 2])
    }

    /// Driving the turn as routed is never mistaken for a missed one.
    func testRightTurnAsRoutedDoesNotReroute() {
        let path = Path([(0, 0), (500, 0), (500, -1_000)])
        let r = route(path, steps: [("Head east", 0, nil), ("Turn right", 500, "TURN_RIGHT"), ("Arrive", 1_500, nil)])
        for hz in [1.0, 5.0] {
            let fixes = trace(path, speed: { _ in 10 }, hz: hz, duration: 160, faults: Faults(accuracy: { _ in 10 }))
            let (outcome, _) = replay(r, fixes)
            XCTAssertEqual(outcome.reroutes, 0, "\(hz) Hz")
        }
    }

    /// After a jam in a tunnel the receiver repeats the mouth's position (a metre or so apart)
    /// while traffic moves on; the first good fix past the exit, inside the ten-second outage
    /// window, is found on the route and not taken as leaving it.
    func testTunnelExitAfterJamIsFoundOnTheRoute() {
        let path = Path([(0, 0), (4_000, 0)])
        let r = route(path, steps: [("Head east", 0, nil), ("Arrive", 4_000, nil)])
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        var reroutes = 0
        navigation.rerouter.fetch = { _ in reroutes += 1; return nil }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(4_000, 0))
        navigation.update(with: CLLocation(coordinate: at(500, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        // Jam: vague fixes behind the dead-reckoned position, then the mouth repeated.
        for t in 1...7 {
            now = base.addingTimeInterval(Double(t))
            let east = t <= 4 ? 505 + Double(t % 2) * 5 : 520 + Double(t % 2)
            navigation.update(with: CLLocation(coordinate: at(east, 5), altitude: 0, horizontalAccuracy: 70, verticalAccuracy: 50,
                                               course: -1, speed: -1, timestamp: now))
            navigation.coast(at: now.addingTimeInterval(0.5))
        }
        // Out of the tunnel 9 s after the last good fix, 300 m on, moving at 15 m/s.
        for t in 9...14 {
            now = base.addingTimeInterval(Double(t))
            navigation.update(with: CLLocation(coordinate: at(800 + Double(t - 9) * 15, 0), altitude: 0,
                                               horizontalAccuracy: 8, verticalAccuracy: 5, course: 90, speed: 15, timestamp: now))
        }
        XCTAssertEqual(4_000 - navigation.remainingDistance, 875, accuracy: 40, "placed where the car came out")
        XCTAssertEqual(navigation.offRouteRerouteCount, 0)
        XCTAssertTrue(navigation.isFixMeasuredOnRoute)
    }
}


// MARK: - The blue dot, replayed through the trip

/// Drives replayed through the trip itself (fixes into `NavigationViewModel.update`, its coast
/// timer every half second, dead reckoning and jams included) and on into the dot exactly as
/// the maps draw it: the puck state built as `MapScreen.puckState` (phone) or
/// `CarPlayMapViewController` (car, held to `CarPlayController.pathAhead`) builds it, through
/// `BlueDot`, which `MapboxGlideDriver` runs, sixty frames a second. The dot must never go
/// back while the car may be moving, and behind a car known to be stopped it settles slowly.
extension NavigationReplayTests {
    struct DotFix {
        var t: Double
        /// Metres along the drive.
        var s: Double
        /// Reported speed; negative: the fix has none.
        var speed: Double
        var accuracy = 5.0
        /// Metres to the left of the road.
        var side = 0.0
    }

    struct DotOutcome {
        /// Metres the dot went back along the drive before the car was known to have stopped.
        var backWhileMoving = 0.0
        /// The fastest it went back afterwards, metres a second.
        var fastestBack = 0.0
        /// The furthest it was drawn from where the car really was, along the drive.
        var furthestLag = 0.0
        /// The furthest it was drawn from the road driven, glides included.
        var furthestOff = 0.0
        var finalAlong = 0.0
        var drawnFrames = 0
        /// Times the dot was put somewhere at once (over 30 m in one frame) rather than moved:
        /// a correction, not counted as going back.
        var cuts = 0
    }

    private func location(_ fix: DotFix, on path: Path) -> CLLocation {
        let p = path.position(at: fix.s)
        let radians = p.bearing * .pi / 180
        let e = p.e - cos(radians) * fix.side, n = p.n + sin(radians) * fix.side
        let hasSpeed = fix.speed >= 0
        return CLLocation(coordinate: at(e, n), altitude: 0, horizontalAccuracy: fix.accuracy, verticalAccuracy: 5,
                          course: hasSpeed ? p.bearing : -1, courseAccuracy: hasSpeed ? 5 : -1,
                          speed: hasSpeed ? fix.speed : -1, speedAccuracy: hasSpeed ? 0.5 : -1,
                          timestamp: base.addingTimeInterval(fix.t))
    }

    /// The puck state as the phone's map (`MapScreen.puckState`) or the car's
    /// (`CarPlayMapViewController.follow`) builds it from the trip.
    private func puckState(_ navigation: NavigationViewModel, location: CLLocation, onCar: Bool) -> MapboxPuckState {
        let vehicle = navigation.vehicle
        let shownAt = vehicle?.timestamp ?? location.timestamp
        let snapped = vehicle?.isSnapped == true
        let speed = onCar ? ((vehicle?.speed ?? -1) >= 0 ? vehicle!.speed : location.speed) : (vehicle?.speed ?? location.speed)
        return MapboxPuckState(coordinate: vehicle?.coordinate ?? location.coordinate, bearing: navigation.travelCourse,
                               isNavigating: true, isLockedUpright: true, headingAccuracy: 30,
                               accuracyMetres: max(location.horizontalAccuracy, 0), timestamp: shownAt, speed: speed,
                               predictionPath: snapped ? (onCar ? CarPlayController.pathAhead(navigation)
                                                                : Array(navigation.remainingCoordinates.prefix(64))) : [],
                               isStopped: MapboxPuckState.stopEvidence(location, shownAt: shownAt))
    }

    /// `truth(t)`: metres along `drive` the car really is. Back movement counts until
    /// `stoppedFrom`; the lag is measured inside `lagWindow`.
    private func replayDot(_ r: RouteOption, drive: Path, fixes: [DotFix], truth: (Double) -> Double, duration: Double,
                           onCar: Bool, latency: Double = 0.2, stoppedFrom: Double = .infinity,
                           lagWindow: ClosedRange<Double> = 3...1e9,
                           events: [(time: Double, act: (NavigationViewModel) -> Void)] = []) -> DotOutcome {
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: r.coordinates.last!)
        let reference = MeasuredPath(stride(from: 0.0, through: drive.length, by: 5).map { s -> CLLocationCoordinate2D in
            let p = drive.position(at: s)
            return at(p.e, p.n)
        })!
        var dot = BlueDot(keepsToPath: onCar)
        var lastState: MapboxPuckState?
        var lastLocation: CLLocation?
        var next = 0
        var pending = events.sorted { $0.time < $1.time }
        var nextCoast = 0.5
        var outcome = DotOutcome()
        var lastAlong: Double?
        let frame = 1.0 / 60
        var t = 0.0
        while t < duration {
            now = base.addingTimeInterval(t)
            while let event = pending.first, event.time <= t {
                event.act(navigation)
                pending.removeFirst()
            }
            while next < fixes.count, fixes[next].t + latency <= t {
                let fix = location(fixes[next], on: drive)
                navigation.update(with: fix)
                lastLocation = fix
                next += 1
            }
            if t >= nextCoast {
                navigation.coast(at: now)
                nextCoast += 0.5
            }
            if let lastLocation {
                let state = puckState(navigation, location: lastLocation, onCar: onCar)
                if state != lastState {
                    dot.setFix(state, now: t)
                    lastState = state
                }
            }
            if let drawn = dot.frame(at: now, now: t, dt: frame),
               let along = reference.project(drawn.coordinate, near: lastAlong ?? 0, window: 400) {
                outcome.drawnFrames += 1
                if let lastAlong {
                    let back = max(0, lastAlong - along.distance)
                    if back > 30 {
                        outcome.cuts += 1
                    } else if t < stoppedFrom {
                        outcome.backWhileMoving += back
                    } else {
                        outcome.fastestBack = max(outcome.fastestBack, back / frame)
                    }
                }
                if lagWindow.contains(t) { outcome.furthestLag = max(outcome.furthestLag, abs(along.distance - truth(t))) }
                outcome.furthestOff = max(outcome.furthestOff, along.off)
                outcome.finalAlong = along.distance
                lastAlong = along.distance
            }
            t += frame
        }
        return outcome
    }

    /// Distance along the drive by time, from a speed over time.
    private func integrate(_ speed: (Double) -> Double, duration: Double) -> (Double) -> Double {
        let step = 0.01
        var table: [Double] = [0]
        var s = 0.0
        for i in 0..<Int(duration / step) + 2 {
            s += speed(Double(i) * step) * step
            table.append(s)
        }
        return { t in table[min(max(Int(t / step), 0), table.count - 1)] }
    }

    /// A seeded wobble in [-1, 1].
    private func wobble(_ i: Int) -> Double {
        var x = UInt64(truncatingIfNeeded: i) &* 0x9E3779B97F4A7C15
        x ^= x >> 29
        x = x &* 0xBF58476D1CE4E5B9
        return Double(x >> 11) / Double(1 << 53) * 2 - 1
    }

    // MARK: Straight highway

    /// 30 m/s, a fix a second up to 3 m ahead or behind the car, its speed off by up to 1 m/s.
    func testDotOnAStraightHighway() {
        let drive = straight
        let r = route(drive, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let truth = integrate({ _ in 30 }, duration: 70)
        let fixes = (0..<70).map { i in DotFix(t: Double(i), s: truth(Double(i)) + 3 * wobble(i), speed: 30 + wobble(i + 99)) }
        for onCar in [false, true] {
            let dot = replayDot(r, drive: drive, fixes: fixes, truth: truth, duration: 70, onCar: onCar)
            XCTAssertGreaterThan(dot.drawnFrames, 3_000)
            XCTAssertLessThan(dot.backWhileMoving, 0.01, onCar ? "car" : "phone")
            XCTAssertLessThan(dot.furthestLag, 12, onCar ? "car" : "phone")
            XCTAssertLessThan(dot.furthestOff, 2, onCar ? "car" : "phone")
        }
    }

    // MARK: A junction

    /// Slowing from 15 to 6 m/s for a right turn and away again, fixes a second, 4 m of
    /// sideways scatter: on the road through the corner, never back.
    func testDotThroughARightTurn() {
        let drive = Path([(0, 0), (600, 0), (600, -900)])
        let r = route(drive, steps: [("Head east", 0, nil), ("Turn right", 600, "TURN_RIGHT"), ("Arrive", 1_500, nil)])
        let speed = { (t: Double) -> Double in
            if t < 30 { return 15 }
            if t < 36 { return 15 - 1.5 * (t - 30) }
            if t < 46 { return 6 }
            return min(15, 6 + (t - 46))
        }
        let truth = integrate(speed, duration: 120)
        let fixes = (0..<110).map { i in DotFix(t: Double(i), s: truth(Double(i)), speed: speed(Double(i)), side: 4 * wobble(i)) }
        for onCar in [false, true] {
            let dot = replayDot(r, drive: drive, fixes: fixes, truth: truth, duration: 110, onCar: onCar)
            XCTAssertLessThan(dot.backWhileMoving, 0.01, onCar ? "car" : "phone")
            XCTAssertLessThan(dot.furthestOff, 8, onCar ? "car" : "phone")
        }
    }

    // MARK: A red light after braking

    /// 15 m/s, braking at 5 m/s² to a stop, the fix in the middle of the braking lost, and the
    /// GPS speed a second behind the braking. The dot runs on past the stop line; it stays put
    /// a moment, then settles back to the car at walking pace, never in a snap.
    func testDotStopsAtARedLightAfterBraking() {
        let drive = straight
        let r = route(drive, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let speed = { (t: Double) -> Double in t < 20 ? 15 : max(0, 15 - 5 * (t - 20)) }
        let truth = integrate(speed, duration: 50)
        let stopAt = truth(30)
        let fixes = (0..<50).compactMap { i -> DotFix? in
            if i == 22 { return nil }
            let t = Double(i)
            let reported = speed(max(0, t - 1))
            return DotFix(t: t, s: truth(t) + (reported == 0 ? 1.5 * wobble(i) : 0), speed: reported, accuracy: 4)
        }
        // The first fix to say stopped is at 24 s (the car stopped at 23).
        for onCar in [false, true] {
            let dot = replayDot(r, drive: drive, fixes: fixes, truth: truth, duration: 50, onCar: onCar, stoppedFrom: 24.2)
            XCTAssertLessThan(dot.backWhileMoving, 0.01, onCar ? "car" : "phone")
            XCTAssertLessThanOrEqual(dot.fastestBack, 2.05, onCar ? "car" : "phone")
            XCTAssertEqual(dot.finalAlong, stopAt, accuracy: 5, onCar ? "car" : "phone")
        }
    }

    // MARK: A tunnel, a jam, a garage

    /// 20 m/s into a tunnel with no fixes for twelve seconds, slowing to 12 m/s inside; the
    /// trip dead-reckons on at the entry speed, so the first fix out lands behind the dot. The
    /// dot waits for the car; it does not go back to the fix.
    func testDotThroughATunnelWithoutFixes() {
        let drive = straight
        let r = route(drive, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let speed = { (t: Double) -> Double in t < 15 ? 20 : (t < 20 ? 20 - 1.6 * (t - 15) : 12) }
        let truth = integrate(speed, duration: 60)
        let fixes = (0..<60).compactMap { i -> DotFix? in
            let t = Double(i)
            guard t <= 12 || t >= 25 else { return nil }
            return DotFix(t: t, s: truth(t), speed: speed(t), accuracy: t == 25 ? 25 : 5)
        }
        for onCar in [false, true] {
            let dot = replayDot(r, drive: drive, fixes: fixes, truth: truth, duration: 60, onCar: onCar)
            XCTAssertLessThan(dot.backWhileMoving, 0.01, onCar ? "car" : "phone")
            XCTAssertEqual(dot.finalAlong, truth(59.8), accuracy: 25, onCar ? "with the car again" : "phone")
        }
    }

    /// A longer tunnel with no fixes at all while traffic slows from 15 to 5 m/s: dead
    /// reckoning runs on at the entry speed and the dot ends up some 200 m past the car. At the
    /// exit it is put back with the car at once (one cut), never slid back while the car
    /// drives forward, and then follows the car.
    func testDotAfterALongTunnelOverrunIsCutNotSlidBack() {
        let drive = straight
        let r = route(drive, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let speed = { (t: Double) -> Double in t < 10 ? 15 : (t < 15 ? 15 - 2 * (t - 10) : 5) }
        let truth = integrate(speed, duration: 70)
        let fixes = (0..<70).compactMap { i -> DotFix? in
            let t = Double(i)
            guard t <= 10 || t >= 40 else { return nil }
            return DotFix(t: t, s: truth(t), speed: speed(t), accuracy: t == 40 ? 20 : 5)
        }
        for onCar in [false, true] {
            let dot = replayDot(r, drive: drive, fixes: fixes, truth: truth, duration: 70, onCar: onCar)
            XCTAssertLessThan(dot.backWhileMoving, 0.01, onCar ? "car" : "phone")
            XCTAssertLessThanOrEqual(dot.cuts, 1, onCar ? "car" : "phone")
            XCTAssertEqual(dot.finalAlong, truth(69.8), accuracy: 20, onCar ? "with the car again" : "phone")
        }
    }

    /// A jam in a tunnel: 20 m/s in, stopped from 14 s to 40 s, the only fixes vague (100 m),
    /// speedless and a metre or two apart. The trip stops dead-reckoning; nothing measured a
    /// stop, so nothing pulls the dot back either; it is not carried far past the jam.
    func testDotInATunnelJam() {
        let drive = straight
        let r = route(drive, steps: [("Head east", 0, nil), ("Arrive", 3_000, nil)])
        let speed = { (t: Double) -> Double in t < 10 ? 20 : (t < 14 ? 20 - 5 * (t - 10) : 0) }
        let truth = integrate(speed, duration: 40)
        let fixes = (0..<40).map { i -> DotFix in
            let t = Double(i)
            return t <= 10 ? DotFix(t: t, s: truth(t), speed: 20) : DotFix(t: t, s: truth(t) + Double(i % 3), speed: -1, accuracy: 100, side: 10)
        }
        for onCar in [false, true] {
            let dot = replayDot(r, drive: drive, fixes: fixes, truth: truth, duration: 40, onCar: onCar)
            XCTAssertLessThan(dot.backWhileMoving, 0.01, onCar ? "car" : "phone")
            XCTAssertLessThan(dot.finalAlong - truth(39), 250, onCar ? "car" : "phone")
        }
    }

    /// Into a garage near the end of the route: 5 m/s on good fixes, then stopping inside with
    /// fixes vague (20 m), speedless and wandering 15 m either way, for half a minute. Nothing
    /// measured a stop, so the dot is not pulled back, and it does not run off on the wander.
    func testDotInAGarage() {
        let drive = Path([(0, 0), (400, 0)])
        let r = route(drive, steps: [("Head east", 0, nil), ("Arrive", 400, nil)])
        let speed = { (t: Double) -> Double in t < 60 ? 5 : max(0, 5 - (t - 60)) }
        let truth = integrate(speed, duration: 100)
        let fixes = (0..<100).map { i -> DotFix in
            let t = Double(i)
            return t < 62 ? DotFix(t: t, s: truth(t), speed: speed(t)) : DotFix(t: t, s: truth(t) + 15 * wobble(i), speed: -1, accuracy: 20)
        }
        for onCar in [false, true] {
            let dot = replayDot(r, drive: drive, fixes: fixes, truth: truth, duration: 100, onCar: onCar)
            XCTAssertLessThan(dot.backWhileMoving, 0.01, onCar ? "car" : "phone")
            XCTAssertLessThan(dot.finalAlong, truth(99) + 25, onCar ? "car: no run-off" : "phone: no run-off")
        }
    }

    // MARK: A reroute

    /// The route turns left at 600 m; the car goes straight on at 12 m/s. Six seconds past
    /// the corner a new route along the road actually taken is adopted (new geometry, the trip
    /// re-matched). The dot leaves the old line and joins the new one without going back
    /// along the road driven.
    func testDotThroughAMissedTurnAndReroute() {
        let drive = straight
        let r = route(Path([(0, 0), (600, 0), (600, 900)]), steps: [("Head east", 0, nil), ("Turn left", 600, "TURN_LEFT"), ("Arrive", 1_500, nil)])
        let truth = integrate({ _ in 12 }, duration: 100)
        let fixes = (0..<100).map { i in DotFix(t: Double(i), s: truth(Double(i)), speed: 12, side: 2 * wobble(i)) }
        let corner = 600.0 / 12
        for onCar in [false, true] {
            let dot = replayDot(r, drive: drive, fixes: fixes, truth: truth, duration: 100, onCar: onCar,
                                lagWindow: (corner + 15)...100,
                                events: [(time: corner + 6, act: { navigation in
                                    let from = truth(corner + 6)
                                    let rest = Path([(from, 0), (3_000, 0)])
                                    navigation.reroute(to: self.route(rest, steps: [("Head east", 0, nil), ("Arrive", rest.length, nil)]))
                                })])
            XCTAssertLessThan(dot.backWhileMoving, 0.01, onCar ? "car" : "phone")
            XCTAssertLessThan(dot.furthestLag, 15, onCar ? "car: with the car on the new route" : "phone")
        }
    }

    /// Backing out slowly (1.5 m/s, 1.5 m a fix) after driving in, with the bearing still
    /// pointing forward: the steps add up from the anchor, the course turns round, and the
    /// dot follows the car back instead of freezing or trailing 20 m behind.
    func testDotFollowsASlowReverse() {
        for navigating in [false, true] {
            var dot = BlueDot()
            func state(_ east: Double, t: Double, speed: Double) -> MapboxPuckState {
                MapboxPuckState(coordinate: at(east, 0), bearing: 90, isNavigating: navigating, isLockedUpright: true,
                                headingAccuracy: 30, accuracyMetres: 5, timestamp: base.addingTimeInterval(t), speed: speed,
                                isStopped: speed == 0)
            }
            var position = 0.0
            var drawnEast = 0.0
            var t = 0.0
            let frame = 1.0 / 60
            var nextFix = 0.0
            while t < 32 {
                if t >= nextFix {
                    let speed: Double
                    if nextFix < 6 { speed = 10; position = nextFix * 10 } else if nextFix < 8 { speed = 0 } else {
                        speed = 1.5; position = 50 - (nextFix - 7) * 1.5
                    }
                    dot.setFix(state(position, t: nextFix, speed: speed), now: t)
                    nextFix += 1
                }
                if let drawn = dot.frame(at: base.addingTimeInterval(t), now: t, dt: frame) {
                    drawnEast = (drawn.coordinate.longitude - at(0, 0).longitude) * 111_320 * cos(at(0, 0).latitude * .pi / 180)
                }
                t += frame
            }
            XCTAssertEqual(drawnEast, position, accuracy: 6, navigating ? "on a trip" : "browsing")
        }
    }

    /// A collector settling 25 m off just past a fork, with 20 m fixes: beyond the fork's 20 m
    /// trust radius but never 40 m (the fixes' doubt) further, so it never reads as leaving.
    /// It earns no progress: the trip does not run on along the main road while the car is
    /// on the collector.
    func testCollectorJustOutsideTheForkRadiusEarnsNoProgress() {
        let path = Path([(0, 0), (3_000, 0)])
        let r = route(path, steps: [("Keep left", 0, "FORK_LEFT"), ("Continue", 800, nil), ("Arrive", 3_000, nil)])
        let drive = Path([(0, 0), (800, 0), (900, -25), (3_000, -25)])
        let fixes = trace(drive, speed: { _ in 20 }, hz: 1, duration: 55, faults: Faults(accuracy: { _ in 20 }))
        let (_, navigation) = replay(r, fixes)
        // 55 s at 20 m/s is some 1,100 m. Inside the fork's 400 m regime the trip stays about
        // where the collector left the trust radius (~840 m), not carried along the main road.
        XCTAssertLessThan(3_000 - navigation.remainingDistance, 950)
    }
}
