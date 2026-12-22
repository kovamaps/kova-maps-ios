import Foundation
import Testing
@testable import Waypoint

struct MapboxGlideIdleTests {
    @Test func settledFrameCountsAsStill() {
        #expect(MapboxGlideDriver.isStill(moved: 1e-9, turned: 0.01, dt: 1.0 / 60))
    }

    @Test func walkingPaceIsNotStill() {
        // 1.4 m/s is about 1.3e-5 degrees a second: 1e-7 a frame at 120 Hz, 2e-7 at 60.
        #expect(!MapboxGlideDriver.isStill(moved: 1e-7, turned: 0, dt: 1.0 / 120))
        #expect(!MapboxGlideDriver.isStill(moved: 2e-7, turned: 0, dt: 1.0 / 60))
    }

    @Test func turningIsNotStill() {
        #expect(!MapboxGlideDriver.isStill(moved: 0, turned: 0.5, dt: 1.0 / 60))
    }

    @Test func pausesAfterAQuarterSecondOnAnyScreen() {
        // A wait in seconds, so 60 Hz and 120 Hz phones rest after the same pause.
        #expect(MapboxGlideDriver.idleSecondsBeforePause <= 0.25)
    }

    /// The bug: per-frame thresholds. A creep or a slow turn moves half as far per frame at
    /// 120 Hz as at 60, so the same physical motion passed for still on one and not the other.
    @Test(arguments: [
        // degrees of position a second, degrees of turn a second
        (3e-7, 0.0), (9e-7, 0.0), (0.0, 3.0), (0.0, 9.0), (4e-7, 4.0), (1e-6, 12.0),
    ])
    func samePhysicalMotionIsJudgedAlikeAtEveryRate(movedPerSecond: Double, turnedPerSecond: Double) {
        let verdicts = [20.0, 30, 60, 120].map { hz in
            MapboxGlideDriver.isStill(moved: movedPerSecond / hz, turned: turnedPerSecond / hz, dt: 1 / hz)
        }
        #expect(Set(verdicts).count == 1, "\(movedPerSecond)°/s, \(turnedPerSecond)°/s: \(verdicts)")
    }

    /// A camera on its way to a target isn't paused however slowly the ease's tail is moving.
    @Test func notStillUntilTheTargetIsReached() {
        #expect(!MapboxGlideDriver.isStill(moved: 0, turned: 0.001, dt: 1.0 / 120, settled: false))
        #expect(MapboxGlideDriver.isSettled(bearingError: 0.2, pitchError: 0.1, paddingError: 0.5))
        #expect(!MapboxGlideDriver.isSettled(bearingError: 2, pitchError: 0, paddingError: 0))
        #expect(!MapboxGlideDriver.isSettled(bearingError: 0, pitchError: 0, paddingError: 3))
    }

    @Test func bearingsAreComparedTheShortWayRound() {
        #expect(MapboxGlideDriver.angleBetween(359, 1) == 2)
        #expect(MapboxGlideDriver.angleBetween(1, 359) == 2)
        #expect(MapboxGlideDriver.angleBetween(90, 270) == 180)
        #expect(MapboxGlideDriver.angleBetween(-179, 179) == 2)
    }

    /// The camera's bearing easing 40° to a target, as the glide does it, at each rate: the
    /// link pauses at the same moment (within a frame of the slowest rate) and only once the
    /// camera has got there, where per-frame thresholds paused 120 Hz seconds early and
    /// degrees short.
    @Test func anEaseSettlesAtTheSameMomentAtEveryRate() {
        func pause(at hz: Double) -> (time: Double, error: Double) {
            let dt = 1 / hz, target = 40.0
            var bearing = 0.0, still = 0.0, time = 0.0
            while time < 10 {
                time += dt
                let before = bearing
                bearing += (target - bearing) * (1 - exp(-dt / 0.4))
                let error = MapboxGlideDriver.angleBetween(target, bearing)
                let settled = MapboxGlideDriver.isSettled(bearingError: error, pitchError: 0, paddingError: 0)
                if MapboxGlideDriver.isStill(moved: 0, turned: MapboxGlideDriver.angleBetween(bearing, before), dt: dt, settled: settled) {
                    still += dt
                    if still >= MapboxGlideDriver.idleSecondsBeforePause { return (time, error) }
                } else {
                    still = 0
                }
            }
            return (time, MapboxGlideDriver.angleBetween(target, bearing))
        }
        let pauses = [20.0, 30, 60, 120].map(pause(at:))
        for p in pauses { #expect(p.error < 0.5, "paused \(p.error)° short of the target") }
        let times = pauses.map(\.time)
        #expect(times.max()! - times.min()! <= 1.0 / 20 + 1e-9, "pause times \(times)")
    }

    /// A zoom still changing by a level a second used to count as still (it was lumped in with
    /// degrees); and a zoom easing in, on the phone (0.4 s) or the car (2.5 s), pauses at the
    /// same moment at every rate, only once what's left of it moves too slowly to see.
    @Test(arguments: [0.4, 2.5])
    func aZoomEaseSettlesAtTheSameMomentAtEveryRate(seconds: Double) {
        #expect(!MapboxGlideDriver.isStill(moved: 0, turned: 0, zoomed: 1.0 / 60, dt: 1.0 / 60))
        func pause(at hz: Double) -> (time: Double, rate: Double) {
            let dt = 1 / hz, target = 16.5
            var zoom = 16.0, still = 0.0, time = 0.0
            while time < 30 {
                time += dt
                let before = zoom
                zoom += (target - zoom) * (1 - exp(-dt / seconds))
                if MapboxGlideDriver.isStill(moved: 0, turned: 0, zoomed: abs(zoom - before), dt: dt) {
                    still += dt
                    if still >= MapboxGlideDriver.idleSecondsBeforePause { return (time, abs(target - zoom) / seconds) }
                } else {
                    still = 0
                }
            }
            return (time, .infinity)
        }
        let pauses = [20.0, 30, 60, 120].map(pause(at:))
        for p in pauses { #expect(p.rate < MapboxGlideDriver.stillZoomPerSecond * 1.1, "paused zooming \(p.rate)/s") }
        let times = pauses.map(\.time)
        #expect(times.max()! - times.min()! <= 1.0 / 20 + 1e-9, "pause times \(times)")
        #expect(times.max()! < seconds * 5, "a zoom ease doesn't run on for ever")
    }
}
