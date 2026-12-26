import CoreLocation
import XCTest
@testable import Waypoint

/// One location stream for the phone, owned by `MapViewModel` rather than the map's `.task`,
/// and a glide that comes back when the Explore tab does.
@MainActor
final class LocationStreamLifecycleTests: XCTestCase {
    #if DEBUG
    func testEndAndReplacementCancelDriveWork() async throws {
        let nav = NavigationViewModel()
        let route = DebugNavigationFixture.route
        for replace in [false, true] {
            nav.start(route: route, destinationName: "Drive", destinationCoordinate: route.coordinates.last!)
            var started = 0
            var cancelled = 0
            for kind in [NavigationViewModel.DriveWork.traffic, .matching, .fasterRoute] {
                nav.runDriveWork(kind) {
                    started += 1
                    do { try await Task.sleep(for: .seconds(30)) }
                    catch { cancelled += 1 }
                }
            }
            try await waitUntil { started == 3 }
            if replace {
                nav.start(route: route, destinationName: "Bike", destinationCoordinate: route.coordinates.last!, mode: .cycling)
            } else {
                nav.end()
            }
            try await waitUntil { cancelled == 3 }
            nav.end()
        }
    }

    func testReplayRestoresLocationAndCannotFeedAReplacementTrip() async throws {
        let (manager, _) = scripted()
        let map = MapViewModel(locationManager: manager)
        map.startLocationUpdates()
        defer { map.stopLocationUpdates() }
        try await waitUntil { manager.liveStreamCount == 1 }
        let nav = NavigationViewModel()
        let route = DebugNavigationFixture.route
        nav.start(route: route, destinationName: "Replay", destinationCoordinate: route.coordinates.last!)
        let generation = nav.tripGeneration
        map.onLocationUpdate = { _ in nav.end() }
        await DebugTrips.replay(on: map, navigation: nav, trip: generation) { _ in CLLocation() }
        try await waitUntil { manager.liveStreamCount == 1 }
        nav.start(route: route, destinationName: "Next", destinationCoordinate: route.coordinates.last!)
        await DebugTrips.replay(on: map, navigation: nav, trip: generation) { _ in
            XCTFail("A previous replay reached the next trip")
            return CLLocation()
        }
        XCTAssertTrue(nav.isActive)
        nav.end()
    }
    #endif

    // MARK: - LocationManager

    /// A start while a stream runs replaces it: never two at once.
    func testSecondStartReplacesTheStreamInsteadOfRunningBesideIt() async throws {
        let (manager, _) = scripted()
        let first = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.liveStreamCount == 1 }
        let second = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.streamGeneration == 2 && manager.startedProfiles.count == 2 }
        try await settle()
        XCTAssertEqual(manager.liveStreamCount, 1, "The first stream is cancelled, not left running")
        await first.value
        second.cancel()
        await second.value
        try await waitUntil { manager.liveStreamCount == 0 }
    }

    /// The bug: a leaked `.otherNavigation` stream kept running beside `.automotiveNavigation`.
    func testDrivingProfileLeavesExactlyOneAutomotiveStream() async throws {
        let (manager, _) = scripted()
        let first = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.liveStreamCount == 1 }
        // The tab coming back used to start a second stream here.
        let second = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.streamGeneration == 2 && manager.startedProfiles.count == 2 }
        manager.setProfile(.driving)
        try await waitUntil { manager.startedProfiles.last == .driving && manager.liveStreamCount == 1 }
        try await settle()
        XCTAssertEqual(manager.liveStreamCount, 1)
        XCTAssertEqual(manager.startedProfiles, [.navigating, .navigating, .driving])
        manager.stop()
        _ = await (first.value, second.value)
        try await waitUntil { manager.liveStreamCount == 0 }
    }

    func testCancellingTheCallerEndsItsStream() async throws {
        let (manager, _) = scripted()
        let caller = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.liveStreamCount == 1 }
        caller.cancel()
        await caller.value
        try await waitUntil { manager.liveStreamCount == 0 }
        XCTAssertFalse(manager.isStreaming)
    }

    /// A replaced caller's cancellation arriving late must not stop its successor.
    func testLateCancelOfAReplacedCallerLeavesTheSuccessorRunning() async throws {
        let (manager, _) = scripted()
        let first = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.liveStreamCount == 1 }
        let second = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.streamGeneration == 2 && manager.liveStreamCount == 1 && manager.isStreaming }
        first.cancel()
        try await settle()
        XCTAssertTrue(manager.isStreaming)
        XCTAssertEqual(manager.liveStreamCount, 1)
        second.cancel()
        _ = await (first.value, second.value)
        try await waitUntil { manager.liveStreamCount == 0 }
    }

    /// `stop()` is final, even with a profile change queued just before it.
    func testStopIsFinalWithAProfileChangeQueued() async throws {
        let (manager, _) = scripted()
        let caller = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.liveStreamCount == 1 }
        manager.setProfile(.driving)
        manager.stop()
        await caller.value
        try await settle()
        XCTAssertEqual(manager.liveStreamCount, 0)
        XCTAssertEqual(manager.startedProfiles, [.navigating])
    }

    // MARK: - Compass

    /// The leak: CoreLocation ending the stream (permission taken away) left the compass on, as
    /// only `stop()` turned it off.
    func testAStreamThatEndsOnItsOwnTurnsTheCompassOff() async throws {
        let (manager, script) = scripted()
        script.endsAtOnce = true
        await manager.startUpdating { _ in }
        XCTAssertFalse(manager.acceptsHeadings)
        manager.receiveHeading(90, accuracy: 5)
        XCTAssertNil(manager.currentHeading, "A reading still on its way is dropped")
    }

    func testStopForgetsTheHeadingSoTheNextStreamStartsFresh() async throws {
        let (manager, _) = scripted()
        let first = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.liveStreamCount == 1 }
        manager.receiveHeading(10, accuracy: 5)
        XCTAssertNotNil(manager.currentHeading)
        manager.stop()
        await first.value
        XCTAssertNil(manager.currentHeading)
        XCTAssertNil(manager.currentHeadingAccuracy)
        let second = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.liveStreamCount == 1 }
        manager.receiveHeading(200, accuracy: 5)
        XCTAssertEqual(try XCTUnwrap(manager.currentHeading), 200, accuracy: 0.001, "Not blended with the 10° from before")
        second.cancel()
        await second.value
    }

    /// Neither a trip's profile change nor a second start may turn the compass off.
    func testTheCompassStaysOnThroughARestartAndAReplacement() async throws {
        let (manager, _) = scripted()
        let first = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.liveStreamCount == 1 }
        manager.setProfile(.driving)
        try await waitUntil { manager.startedProfiles.count == 2 && manager.liveStreamCount == 1 }
        XCTAssertTrue(manager.acceptsHeadings)
        let second = Task { @MainActor in await manager.startUpdating { _ in } }
        await first.value
        try await settle()
        XCTAssertTrue(manager.acceptsHeadings, "The first call ending leaves its successor's compass on")
        manager.stop()
        await second.value
        XCTAssertFalse(manager.acceptsHeadings)
    }

    // MARK: - MapViewModel owns the stream

    /// The map's task runs again every time Explore comes back; only the first start counts.
    func testRepeatedStartsAreIdempotent() async throws {
        let (manager, _) = scripted()
        let model = MapViewModel(locationManager: manager)
        model.startLocationUpdates()
        try await waitUntil { manager.liveStreamCount == 1 }
        model.startLocationUpdates()
        model.startLocationUpdates()
        try await settle()
        XCTAssertEqual(manager.liveStreamCount, 1)
        XCTAssertEqual(manager.startedProfiles.count, 1)
        XCTAssertEqual(manager.streamGeneration, 1)
        model.stopLocationUpdates()
        try await waitUntil { manager.liveStreamCount == 0 }
    }

    /// Off Explore the stream keeps running (a trip's guidance depends on it), and a driving
    /// trip started meanwhile still rebuilds the one stream.
    func testTabRoundTripKeepsOneStreamThatFollowsTheDrivingProfile() async throws {
        let (manager, _) = scripted()
        let model = MapViewModel(locationManager: manager)
        // Explore appears: its `.task` starts the stream and returns.
        let appear = Task { @MainActor in model.startLocationUpdates() }
        await appear.value
        try await waitUntil { manager.liveStreamCount == 1 }
        // Another tab: the view's task is cancelled. The stream isn't tied to it.
        appear.cancel()
        try await settle()
        XCTAssertTrue(model.isTrackingLocation)
        XCTAssertEqual(manager.liveStreamCount, 1)
        // A driving trip starts while off Explore.
        model.beginBackgroundTracking(driving: true)
        try await waitUntil { manager.startedProfiles.last == .driving && manager.liveStreamCount == 1 }
        // Explore comes back.
        model.startLocationUpdates()
        try await settle()
        XCTAssertEqual(manager.liveStreamCount, 1)
        XCTAssertEqual(manager.startedProfiles, [.navigating, .driving])
        model.endBackgroundTracking()
        try await waitUntil { manager.startedProfiles.last == .navigating && manager.liveStreamCount == 1 }
        model.stopLocationUpdates()
        try await waitUntil { manager.liveStreamCount == 0 }
        XCTAssertFalse(model.isTrackingLocation)
    }

    /// A stream CoreLocation ended (permission revoked) can be started again by the next appear.
    func testStreamThatEndsOnItsOwnCanBeStartedAgain() async throws {
        let (manager, script) = scripted()
        script.endsAtOnce = true
        let model = MapViewModel(locationManager: manager)
        model.startLocationUpdates()
        try await waitUntil { !model.isTrackingLocation }
        script.endsAtOnce = false
        model.startLocationUpdates()
        try await waitUntil { manager.liveStreamCount == 1 }
        XCTAssertTrue(model.isTrackingLocation)
        XCTAssertEqual(manager.startedProfiles.count, 2)
        model.stopLocationUpdates()
        try await waitUntil { manager.liveStreamCount == 0 }
    }

    // MARK: - Glide lifecycle

    /// Explore → another tab → Explore: the glide stops when the map leaves the screen and is
    /// started again when it comes back, though `onMapLoaded` doesn't fire a second time.
    func testGlideRestartsAfterATabRoundTrip() {
        typealias L = MapboxGlideLifecycle
        // Loaded and on screen.
        XCTAssertEqual(L.action(onScreen: true, active: true, reduceMotion: false, hasMap: true, running: false,
                                followsCamera: true, glide: true), .start)
        // Appearing again right after loading: updated in place, not restarted.
        XCTAssertEqual(L.action(onScreen: true, active: true, reduceMotion: false, hasMap: true, running: true,
                                followsCamera: true, glide: true), .update)
        // Another tab: `onDisappear` stopped it; nothing may start it while hidden, even the
        // app coming back to the foreground.
        XCTAssertEqual(L.action(onScreen: false, active: true, reduceMotion: false, hasMap: true, running: false,
                                followsCamera: true, glide: true), .none)
        // Back on Explore: started again.
        XCTAssertEqual(L.action(onScreen: true, active: true, reduceMotion: false, hasMap: true, running: false,
                                followsCamera: true, glide: true), .start)
    }

    func testGlideStaysStoppedWhileInactiveOrWithReduceMotion() {
        typealias L = MapboxGlideLifecycle
        XCTAssertEqual(L.action(onScreen: true, active: false, reduceMotion: false, hasMap: true, running: false,
                                followsCamera: true, glide: true), .none)
        XCTAssertEqual(L.action(onScreen: true, active: true, reduceMotion: true, hasMap: true, running: false,
                                followsCamera: false, glide: false), .none)
        XCTAssertEqual(L.action(onScreen: true, active: true, reduceMotion: false, hasMap: false, running: false,
                                followsCamera: true, glide: true), .none)
    }

    /// Turning follow back on is a real start: it re-reads the camera a pan moved.
    func testTurningFollowOnRestartsFromTheCurrentCamera() {
        XCTAssertEqual(MapboxGlideLifecycle.action(onScreen: true, active: true, reduceMotion: false, hasMap: true,
                                                   running: true, followsCamera: false, glide: true), .start)
        // Browsing (not following) and already gliding the dot: left running.
        XCTAssertEqual(MapboxGlideLifecycle.action(onScreen: true, active: true, reduceMotion: false, hasMap: true,
                                                   running: true, followsCamera: false, glide: false), .update)
    }

    // MARK: - Helpers

    @MainActor private final class Script { var endsAtOnce = false }

    /// A manager whose streams run until cancelled (or end at once when asked to), so the
    /// tests don't depend on the simulator's CoreLocation.
    private func scripted() -> (LocationManager, Script) {
        let script = Script()
        let manager = LocationManager(updateSource: { _, _ in
            if script.endsAtOnce { return }
            try await Task.sleep(for: .seconds(3_600))
        })
        return (manager, script)
    }

    private struct TimedOut: Error {}

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw TimedOut() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Lets queued main-actor hops (cancellation handlers, restarts) run.
    private func settle() async throws {
        for _ in 0..<10 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(100))
    }
}
