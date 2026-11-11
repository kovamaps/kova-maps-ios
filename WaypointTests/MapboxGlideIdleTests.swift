import Testing
@testable import Waypoint

struct MapboxGlideIdleTests {
    @Test func settledFrameCountsAsStill() {
        #expect(MapboxGlideDriver.isStill(moved: 1e-9, turned: 0.01))
    }

    @Test func walkingPaceIsNotStill() {
        // 1.4 m/s at 120 Hz is about 1e-7 degrees a frame.
        #expect(!MapboxGlideDriver.isStill(moved: 1e-7, turned: 0))
    }

    @Test func turningIsNotStill() {
        #expect(!MapboxGlideDriver.isStill(moved: 0, turned: 0.5))
    }

    @Test func pausesAfterAQuarterSecondOnAnyScreen() {
        // A wait in seconds, so 60 Hz and 120 Hz phones rest after the same pause.
        #expect(MapboxGlideDriver.idleSecondsBeforePause <= 0.25)
    }
}
