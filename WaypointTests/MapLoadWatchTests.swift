import Foundation
import Testing
@testable import Waypoint

/// A map whose "loaded" nobody heard still gets its dot, route line and Transit lines (#160).
@MainActor
struct MapLoadWatchTests {
    /// Long enough for the watch's next-turn checks to have run.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(30)) }

    @Test func nothingIsOwedWhenTheSurfaceHearsEverything() async throws {
        let watch = MapLoadWatch()
        for _ in 0..<2 {
            watch.styleHeard()
            watch.styleHandled()
            try await settle()
            watch.loadHeard()
            #expect(watch.loadHandled(), "the overlays go on once for each style")
            try await settle()
        }
        #expect(watch.recoveries == 0 && watch.takeOwed().isEmpty)
    }

    /// Whichever of the two listeners Mapbox tells first.
    @Test func theSurfaceMayHearTheStyleFirst() async throws {
        let watch = MapLoadWatch()
        watch.styleHandled()
        watch.styleHeard()
        try await settle()
        #expect(watch.recoveries == 0)
        // And that one doesn't stand in for the next.
        watch.styleHeard()
        try await settle()
        #expect(watch.takeOwed() == [.style])
    }

    @Test func aMissedLoadIsCaughtUpOnOnce() async throws {
        let watch = MapLoadWatch()
        watch.styleHeard()
        watch.styleHandled()
        watch.loadHeard()
        try await settle()
        #expect(watch.recoveries == 1)
        #expect(watch.takeOwed() == [.loaded])
        #expect(watch.takeOwed().isEmpty)
        #expect(watch.loadHandled())
        // The idles that follow ask for nothing more.
        watch.loadHeard()
        try await settle()
        #expect(watch.recoveries == 1)
    }

    /// Neither "loaded" nor "idle": the overlays go on, and a late "loaded" doesn't add them twice.
    @Test func aSilentMapGetsItsOverlaysWithoutCountingAsLoaded() async throws {
        let watch = MapLoadWatch(patience: .milliseconds(20))
        watch.styleHandled()
        for _ in 0..<100 where watch.recoveries == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(watch.takeOwed() == [.overlays])
        watch.overlaysAttached()
        #expect(watch.isWaiting)
        #expect(!watch.loadHandled())
        #expect(!watch.isWaiting)
        // A new style drops them all: they are wanted again.
        watch.styleHandled()
        #expect(watch.loadHandled())
    }

    /// Offline the style may never come: there is nothing to put overlays on yet.
    @Test func aMapWithoutAStyleIsLeftAlone() async throws {
        let watch = MapLoadWatch(patience: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(100))
        #expect(watch.recoveries == 0 && watch.isWaiting)
    }
}

@MainActor
struct IndoorPlanMountsTests {
    @Test func eachSetGoesUpWhenFirstNeededAndStays() {
        let mounts = IndoorPlanMounts()
        #expect(mounts.update(plan: false, venue: false, ground: false) == .init())
        #expect(mounts.update(plan: true, venue: false, ground: false) == .init(plan: true))
        #expect(mounts.update(plan: false, venue: false, ground: true) == .init(plan: true, ground: true))
        #expect(mounts.update(plan: false, venue: false, ground: false) == .init(plan: true, ground: true))
    }
}
