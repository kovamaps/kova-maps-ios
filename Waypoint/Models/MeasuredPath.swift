import CoreLocation
import Foundation

/// A stretch of road measured in metres from its start, so a point on it can be named by how
/// far along it is. The car's dot is moved along one of these: easing a distance can only go
/// forward or back along the road, where easing a latitude and longitude cuts across the
/// inside of a bend and can land on the far side of a roundabout.
struct MeasuredPath: Sendable {
    let points: [CLLocationCoordinate2D]
    /// Metres from the first point to each point.
    let cumulative: [Double]
    var length: Double { cumulative.last ?? 0 }

    init?(_ points: [CLLocationCoordinate2D]) {
        guard points.count > 1 else { return nil }
        var total = 0.0
        var sums = [0.0]
        sums.reserveCapacity(points.count)
        for index in 1..<points.count {
            total += Self.metres(points[index - 1], points[index])
            sums.append(total)
        }
        guard total > 0 else { return nil }
        self.points = points
        cumulative = sums
    }

    static func metres(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dLat = (b.latitude - a.latitude) * 111_320
        let dLon = (b.longitude - a.longitude) * 111_320 * cos(a.latitude * .pi / 180)
        return (dLat * dLat + dLon * dLon).squareRoot()
    }

    /// The point `distance` metres along, held to the ends.
    func point(at distance: Double) -> CLLocationCoordinate2D {
        let s = min(max(distance, 0), length)
        var low = 0, high = cumulative.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if cumulative[mid] <= s { low = mid } else { high = mid }
        }
        let span = cumulative[high] - cumulative[low]
        let t = span > 0 ? (s - cumulative[low]) / span : 0
        let a = points[low], b = points[high]
        return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                      longitude: a.longitude + (b.longitude - a.longitude) * t)
    }

    /// How far along the path the point nearest `coordinate` is, and how far off the path the
    /// coordinate sits. With `near`, only the stretch within `window` metres of it is looked
    /// at, so a road that doubles back (a roundabout, a ramp) cannot be matched on the wrong
    /// side.
    func project(_ coordinate: CLLocationCoordinate2D, near: Double? = nil, window: Double = 60) -> (distance: Double, off: Double)? {
        let scale = cos(coordinate.latitude * .pi / 180)
        var best: (distance: Double, off: Double)?
        for index in 0..<(points.count - 1) {
            let start = cumulative[index], end = cumulative[index + 1]
            // Only the part of this segment inside the stretch asked for. The nearest point is
            // looked for there, and how far off is measured to that same point: clamping the
            // distance afterwards gave a distance and an error that described two places.
            var low = 0.0, high = 1.0
            if let near {
                if end < near - window || start > near + window { continue }
                if end > start {
                    low = max(0, (near - window - start) / (end - start))
                    high = min(1, (near + window - start) / (end - start))
                }
            }
            let a = points[index], b = points[index + 1]
            let bx = (b.longitude - a.longitude) * scale, by = b.latitude - a.latitude
            let px = (coordinate.longitude - a.longitude) * scale, py = coordinate.latitude - a.latitude
            let squared = bx * bx + by * by
            let t = squared > 0 ? min(high, max(low, (px * bx + py * by) / squared)) : low
            let q = CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                           longitude: a.longitude + (b.longitude - a.longitude) * t)
            let off = Self.metres(coordinate, q)
            if best == nil || off < best!.off { best = (start + (end - start) * t, off) }
        }
        return best
    }

    /// The compass bearing of the chord between two distances along the path, or nil when
    /// they are the same point.
    func bearing(from start: Double, to end: Double) -> Double? {
        let a = point(at: start), b = point(at: end)
        guard Self.metres(a, b) > 0.5 else { return nil }
        let lat1 = a.latitude * .pi / 180, lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
}

/// How the car's dot moves along its route between fixes, as plain numbers so it can be
/// tested without a map. One rule each for a moving car, a stopped one, one whose fixes carry
/// no speed, and one whose fixes have stopped coming. The dot never goes back while the car
/// may be moving; behind a stopped car it settles back slowly, never in a snap.
struct RouteDotMotion: Equatable, Sendable {
    /// Metres along the path, and metres a second.
    var shownS = 0.0
    var rate = 0.0
    /// How long the car has been known to be stopped: the settle back waits.
    var stoppedFor = 0.0
    /// A stopped car with the dot past it, waiting to settle or settling: the map must keep
    /// drawing (a paused display link would leave the dot where it is).
    var isCorrecting = false

    /// Full speed for this long after a fix, then fading to nothing: through a short tunnel
    /// the dot coasts on, and in a long one it comes to rest instead of running away.
    static let coastSeconds = 1.6
    /// 2.5 s, as the phone's predictor: further ahead, a car braking between sparse fixes is
    /// drawn well past where it stops. Through a tunnel the trip's dead reckoning supplies new
    /// positions, so the dot need not run on by itself.
    static let restSeconds = 2.5
    /// A stop must last this long before a dot that ran past the car starts back, and the
    /// settle then eases in over the same again: a car that only paused rolls on to the dot.
    static let settleDelay = 1.0

    /// Metres a second a dot `gap` metres past a stopped car goes back at: walking pace for the
    /// few metres braking leaves, and never more than 2 m/s, even for the long way a dot coasted
    /// on through a tunnel; easing in to the car as the gap closes.
    static func settleRate(_ gap: Double) -> Double {
        min(max(gap, 0) / 3, max(1, min(2, gap / 10)))
    }

    /// Where the car should be `age` seconds after a fix at `fixS` doing `speed`: the distance
    /// covered at full speed, then at the fading speed.
    static func predicted(fixS: Double, speed: Double, age: Double) -> Double {
        let full = min(age, coastSeconds)
        let fading = min(max(age - coastSeconds, 0), restSeconds - coastSeconds)
        let span = restSeconds - coastSeconds
        // The integral of a speed falling in a straight line from `speed` to 0 over `span`.
        return fixS + speed * full + speed * (fading - fading * fading / (2 * span))
    }

    static func carry(speed: Double, age: Double) -> Double {
        speed * min(1, max(0, (restSeconds - age) / (restSeconds - coastSeconds)))
    }

    /// One frame. `stopped` is evidence that the car has stopped (`MapboxPuckState.isStopped`);
    /// nil takes a speed under 0.5 m/s as that. Without it a low or missing speed (an estimate
    /// fading in a tunnel, a fix with none) is never a reason to go back.
    mutating func step(fixS: Double, speed: Double, stopped: Bool? = nil, age: Double, accuracy: Double, dt: Double, length: Double) {
        let isStopped = stopped ?? (speed >= 0 && speed < 0.5)
        // Known to be stopped, the car is where the fix is: no coasting on an estimate.
        let v = isStopped ? 0 : max(speed, 0)
        let gap = min(Self.predicted(fixS: fixS, speed: v, age: max(age, 0)), length) - shownS
        // GPS wanders a few metres at a light: inside that, the dot holds.
        let slack = max(3, accuracy)
        let wanted: Double
        isCorrecting = false
        if isStopped {
            // Stopped. Behind the car (it crept on), close on it. Past it (it braked harder than
            // the dot, or the dot coasted on through a tunnel), wait a moment, then settle back
            // slowly: what shows is the dot coming to rest, not a car reversing.
            stoppedFor += dt
            if gap > slack {
                wanted = min(gap / 1.2, 3)
            } else if gap < -slack {
                let ease = min(1, max(0, (stoppedFor - Self.settleDelay) / Self.settleDelay))
                wanted = -Self.settleRate(-gap) * ease
                isCorrecting = true
            } else {
                wanted = 0
            }
        } else if v < 0.5 {
            // A low or missing speed, not known to be stopped: never back; behind, catch up.
            stoppedFor = 0
            wanted = gap > slack ? min(gap / 1.2, 3) : 0
            rate = max(rate, 0)
        } else {
            // The car's own speed (fading once fixes stop), plus a correction spread over
            // about a second. Never backward, never more than 1.6 times the car.
            stoppedFor = 0
            wanted = min(max(Self.carry(speed: v, age: age) + (gap - v * 0.18) / 1.2, 0), v * 1.6)
            // Moving again after settling back to a stopped car: forward from the first frame.
            rate = max(rate, 0)
        }
        // The rate itself is eased, so a fix that disagrees changes the dot's speed over a
        // quarter second and not in one frame.
        rate += (wanted - rate) * (1 - exp(-dt / 0.25))
        shownS = min(max(shownS + rate * dt, 0), length)
    }
}

/// The car's dot held to its road, fix by fix and frame by frame, as plain numbers: what
/// `MapboxGlideDriver` runs on the car's map, so a drive can be replayed in a test.
struct RouteDotFollower: Sendable {
    /// The road ahead as of the last fix, or nil when the fix was not on it.
    private(set) var path: MeasuredPath?
    /// The fix's distance along `path`.
    private(set) var fixS = 0.0
    var motion = RouteDotMotion()
    /// Where a glide onto the road started, and when (on the caller's clock, in seconds).
    private(set) var blendFrom: CLLocationCoordinate2D?
    private var blendStart = 0.0
    /// When the glide is over. Kept when a glide is carried on from where the dot is drawn (a
    /// new fix partway through), so fixes coming faster than the glide never keep it going.
    private var blendEnd = 0.0
    static let blendSeconds = 0.5

    var shownS: Double { motion.shownS }
    /// Still moving toward where it belongs with nothing new coming in: gliding onto the road,
    /// or settling back to a stopped car. The map keeps drawing while this is true.
    var isCorrecting: Bool { blendFrom != nil || motion.isCorrecting }

    /// A new fix at `coordinate`, with the road ahead as `predictionPath`. `drawn` is where the
    /// dot is drawn now (nil when there is none); `continuing` is false when the driver has just
    /// put the dot down afresh (the first fix, a jump).
    mutating func ingest(predictionPath: [CLLocationCoordinate2D], coordinate: CLLocationCoordinate2D, speed: Double,
                         accuracy: Double, drawn: CLLocationCoordinate2D?, continuing: Bool, now: Double) {
        // The dot is looked for near the fix, so it cannot be matched to the far side of a
        // roundabout.
        guard let path = MeasuredPath(predictionPath), let onPath = path.project(coordinate), onPath.off < 40 else {
            self.path = nil
            blendFrom = nil
            return
        }
        self.path = path
        fixS = onPath.distance
        let dot = continuing ? drawn.flatMap { path.project($0, near: onPath.distance, window: 120) } : nil
        if let dot, dot.off < 8 {
            // Already on this road: carry on from where the dot is, at the speed it had. Past a
            // car that turns out to be stopped, it settles back from there (`RouteDotMotion`).
            motion.shownS = dot.distance
            // Partway through a glide onto the road: the rest of it starts from where the dot is
            // drawn, not from where the glide began (which would draw it back there).
            if blendFrom != nil, let drawn {
                blendFrom = drawn
                blendStart = now
            }
        } else if let dot, let drawn, dot.off < 40, dot.distance >= fixS {
            // Beside the road, level with the car or ahead of it (however far: a late fix out of
            // a tunnel can land 60 m behind): the road moved under the dot (the route redrawn a
            // lane over, a corner cut, a new route along the same street). It glides across at
            // the same distance along, and waits there for the car if it is ahead; going to the
            // fix would go backward.
            motion.shownS = dot.distance
            blendFrom = drawn
            blendStart = now
            blendEnd = now + Self.blendSeconds
        } else {
            // Behind the car: start at the fix and glide forward to it. Or a relocation, where
            // the old place and the new road cannot be lined up (the first fix, a jump, a new
            // route on another road): glide across from where the dot was drawn, or, too far to
            // glide, appear there.
            motion.shownS = fixS
            motion.rate = max(speed, 0)
            motion.stoppedFor = 0
            // Far ahead on this same road (dead reckoning ran on through a tunnel while traffic
            // slowed, further than the dot is looked for): the car is back there and moving
            // forward, so the dot is put there at once. Gliding back would draw it reversing.
            let farAhead = continuing && drawn.flatMap { path.project($0, near: onPath.distance, window: 1_000) }
                .map { $0.off < 8 && $0.distance > fixS } == true
            if let drawn, !farAhead, MeasuredPath.metres(drawn, coordinate) < 400 {
                blendFrom = drawn
                blendStart = now
                blendEnd = now + Self.blendSeconds
            } else {
                blendFrom = nil
            }
        }
    }

    /// One frame, `age` seconds after the fix: where the dot is drawn, or nil off the road.
    mutating func frame(speed: Double, stopped: Bool, age: Double, accuracy: Double, dt: Double, now: Double) -> CLLocationCoordinate2D? {
        guard let path else { return nil }
        motion.step(fixS: fixS, speed: speed, stopped: stopped, age: age, accuracy: accuracy, dt: dt, length: path.length)
        var point = path.point(at: motion.shownS)
        // Joining the road from somewhere else: glide over, do not appear there.
        if let from = blendFrom {
            let t = blendEnd > blendStart ? min(1, max(0, (now - blendStart) / (blendEnd - blendStart))) : 1
            let eased = t * t * (3 - 2 * t)
            point = CLLocationCoordinate2D(latitude: from.latitude + (point.latitude - from.latitude) * eased,
                                           longitude: from.longitude + (point.longitude - from.longitude) * eased)
            if t >= 1 { blendFrom = nil }
        }
        return point
    }
}

/// The blue dot itself, fix by fix and frame by frame, without a map or a camera: where it is
/// drawn and how it gets there. `MapboxGlideDriver` runs one on the phone's map and the car's;
/// tests replay drives through the same code. The rule throughout: never back while the car
/// may be moving; behind a car known to be stopped, settle back at walking pace.
struct BlueDot {
    /// Held to the road ahead (`MapboxPuckState.predictionPath`), as on the car's map.
    private(set) var keepsToPath: Bool
    private(set) var predictor = NavigationMotionPredictor()
    private(set) var follower = RouteDotFollower()
    /// Where the dot is drawn.
    private(set) var shown = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    /// False until the first fix, and again after a jump.
    private(set) var primed = false
    /// Still on its way somewhere with no new fix coming to wake the map: the map keeps drawing.
    private(set) var isCorrecting = false
    /// How long the car has been known to be stopped, off the road (`RouteDotMotion` keeps its own).
    private var stoppedFor = 0.0

    init(keepsToPath: Bool = false) {
        self.keepsToPath = keepsToPath
    }

    /// The fix the dot is drawn from.
    var fix: MapboxPuckState? { predictor.fix }

    /// The speed the dot moves by: the fix's own when it has one, else what the fixes show.
    /// Whether the car has stopped is a separate question (`MapboxPuckState.isStopped`).
    static func speed(of fix: MapboxPuckState, predicted: Double) -> Double {
        fix.speed >= 0 ? fix.speed : max(predicted, 0)
    }

    /// How far behind the dot a target may be and still be the car's fix arriving late (the dot
    /// waits for it): what the car covers in two and a half seconds, or the fix's own doubt.
    /// Further back than that the car really is back there (reversing out of a drive), and
    /// the dot goes to it. A car whose own fix says it is driving at 5 m/s or more is not
    /// reversing: up to six seconds of its driving behind (dead reckoning that ran on at the
    /// tunnel's entry speed while the car slowed), the dot waits for it to catch up.
    static func lead(speed: Double, accuracy: Double) -> Double {
        let late = max(20, 2.5 * max(speed, 0), 1.5 * max(accuracy, 0))
        return speed >= 5 ? max(late, 6 * speed) : late
    }

    /// A new fix, or nil when there is none. True when the dot was put down afresh at it (the
    /// first fix, or a jump), so the caller can set the arrow too.
    @discardableResult
    mutating func setFix(_ state: MapboxPuckState?, now: Double) -> Bool {
        guard let state else {
            self = BlueDot(keepsToPath: keepsToPath)
            return false
        }
        // Where the dot is drawn now, before anything below moves it: a jump or a new road is
        // glided to from here.
        let hadDot = primed
        let previous = shown
        if predictor.ingest(state) { primed = false }
        // Refused (older than the fix in hand): nothing moves, and a glide under way is not
        // started over from the old fix.
        guard let accepted = predictor.fix, accepted == state else { return false }
        let wasPrimed = primed
        var placed = false
        if !primed {
            shown = state.coordinate
            primed = true
            placed = true
            stoppedFor = 0
        }
        if keepsToPath { ingestPath(accepted, drawn: hadDot ? previous : nil, continuing: wasPrimed, now: now) }
        return placed
    }

    /// Onto the road or off it. Turned on mid-trip (the car's map starting), the fix in hand is
    /// measured at once, not only from the next one.
    mutating func setKeepsToPath(_ on: Bool, now: Double) {
        guard on != keepsToPath else { return }
        keepsToPath = on
        follower = RouteDotFollower()
        if on, primed, let fix { ingestPath(fix, drawn: shown, continuing: true, now: now) }
    }

    private mutating func ingestPath(_ fix: MapboxPuckState, drawn: CLLocationCoordinate2D?, continuing: Bool, now: Double) {
        follower.ingest(predictionPath: fix.predictionPath, coordinate: fix.coordinate,
                        speed: Self.speed(of: fix, predicted: predictor.speed), accuracy: fix.accuracyMetres,
                        drawn: drawn, continuing: continuing, now: now)
    }

    struct Frame {
        var coordinate: CLLocationCoordinate2D
        var speed: Double
        /// The road it is held to, and how far along it, when it is.
        var path: MeasuredPath?
        var along = 0.0
    }

    /// One frame, drawn as of `time`; `now` and `dt` on the display's clock. Nil before a fix.
    mutating func frame(at time: Date, now: Double, dt: Double) -> Frame? {
        guard let fix, primed, let predicted = predictor.coordinate(at: time) else { return nil }
        let speed = Self.speed(of: fix, predicted: predictor.speed)
        if keepsToPath, let path = follower.path,
           // Along the road, by distance. Never backward while the car may be moving: when a
           // fix lands behind where the dot has got to, the dot slows to let the car catch up.
           let point = follower.frame(speed: speed, stopped: fix.isStopped, age: max(time.timeIntervalSince(fix.timestamp), 0),
                                      accuracy: fix.accuracyMetres, dt: dt, now: now) {
            shown = point
            isCorrecting = follower.isCorrecting
            return Frame(coordinate: point, speed: speed, path: path, along: follower.shownS)
        }
        // Stopped (a red light, a car park): GPS still wanders a metre or two a second, and
        // chasing it kept the whole 3D map redrawing for a dot that isn't going anywhere.
        var target = predicted
        if MapboxGlideDriver.holdsStill(speed: fix.speed, metresOff: MeasuredPath.metres(shown, target)) { target = shown }
        // Known to be stopped for a moment before it settles back, as on the road.
        stoppedFor = fix.isStopped ? stoppedFor + dt : 0
        let settles = fix.isStopped && stoppedFor >= RouteDotMotion.settleDelay
        isCorrecting = fix.isStopped && !settles && MeasuredPath.metres(shown, target) > max(3, fix.accuracyMetres)
        shown = Self.chase(from: shown, to: target, fraction: 1 - exp(-dt / 0.18), dt: dt, stopped: settles,
                           course: predictor.course, lead: Self.lead(speed: speed, accuracy: fix.accuracyMetres),
                           holdsWithoutCourse: fix.isNavigating)
        return Frame(coordinate: shown, speed: speed)
    }

    /// Beyond this a target is a new place, not a correction: the dot goes there even with no
    /// course to judge "back" by.
    static let relocateMetres = 60.0

    /// One frame of the dot easing toward `to` where it is not held to a road (the phone's
    /// map; the car's off the route): `fraction` of the way there, except along `course`, the
    /// way the car has been seen moving. Up to `lead` behind, the target is a late fix: not
    /// known to be stopped, the dot never goes back along the course, taking only the sideways
    /// part and waiting for the car; `stopped`, it goes back no faster than
    /// `RouteDotMotion.settleRate`. Further back than `lead`, the car is really there: put there
    /// at once while it moves (a cut, not a slide back), eased there when stopped. With no
    /// course (just after a jump) and `holdsWithoutCourse` (a trip), which way is back is not
    /// known: the dot holds unless stopped or the target is past `relocateMetres`.
    static func chase(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D, fraction: Double, dt: Double, stopped: Bool,
                      course: Double?, lead: Double = .infinity, holdsWithoutCourse: Bool = false) -> CLLocationCoordinate2D {
        let metresPerDegree = 111_320.0
        let cosLat = max(cos(from.latitude * .pi / 180), 0.01)
        let north = (to.latitude - from.latitude) * metresPerDegree
        let east = (to.longitude - from.longitude) * metresPerDegree * cosLat
        var stepNorth = north * fraction, stepEast = east * fraction
        if course == nil, holdsWithoutCourse, !stopped, (north * north + east * east).squareRoot() < relocateMetres {
            return from
        }
        if let course, course.isFinite {
            let unitEast = sin(course * .pi / 180), unitNorth = cos(course * .pi / 180)
            let along = east * unitEast + north * unitNorth
            if along < 0, -along <= lead {
                let sideEast = east - along * unitEast, sideNorth = north - along * unitNorth
                let back = stopped ? min(-along * fraction, RouteDotMotion.settleRate(-along) * dt) : 0
                stepEast = sideEast * fraction - back * unitEast
                stepNorth = sideNorth * fraction - back * unitNorth
            } else if along < 0, !stopped {
                // Further back than any late fix, with the car moving: the dot was wrong (dead
                // reckoning ran on through a tunnel while traffic slowed). It is put where the
                // car is at once; sliding back to it would draw a moving car reversing.
                return to
            }
        }
        return CLLocationCoordinate2D(latitude: from.latitude + stepNorth / metresPerDegree,
                                      longitude: from.longitude + stepEast / (metresPerDegree * cosLat))
    }
}
