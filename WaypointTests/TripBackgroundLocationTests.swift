import CoreLocation
import XCTest
@testable import Waypoint

/// A trip holds a `CLBackgroundActivitySession` so `liveUpdates` keeps flowing with the phone
/// locked, and a cancelled `startUpdating` caller ends its stream without stopping a successor.
@MainActor
final class TripBackgroundLocationTests: XCTestCase {
    func testTripHoldsBackgroundSessionUntilItEnds() {
        let manager = LocationManager()
        XCTAssertFalse(manager.holdsBackgroundSession)
        manager.setBackgroundUpdatesEnabled(true)
        XCTAssertTrue(manager.holdsBackgroundSession, "A trip start creates the session")
        manager.setBackgroundUpdatesEnabled(true)
        XCTAssertTrue(manager.holdsBackgroundSession)
        manager.setBackgroundUpdatesEnabled(false)
        XCTAssertFalse(manager.holdsBackgroundSession, "The trip's end invalidates it")
    }

    func testStopInvalidatesBackgroundSession() {
        let manager = LocationManager()
        manager.setBackgroundUpdatesEnabled(true)
        manager.stop()
        XCTAssertFalse(manager.holdsBackgroundSession)
    }

    func testPhoneAndCarHoldTheirOwnSessions() {
        let phone = LocationManager(), car = LocationManager()
        phone.setBackgroundUpdatesEnabled(true)
        car.setBackgroundUpdatesEnabled(true)
        car.stop()
        XCTAssertTrue(phone.holdsBackgroundSession, "The car disconnecting must not end the phone's trip session")
        XCTAssertFalse(car.holdsBackgroundSession)
        phone.setBackgroundUpdatesEnabled(false)
    }

    func testCancellingTheCallerEndsTheStream() async throws {
        let manager = LocationManager()
        manager.setBackgroundUpdatesEnabled(true)
        defer { manager.setBackgroundUpdatesEnabled(false) }
        let finished = Flag()
        let caller = Task { @MainActor in
            await manager.startUpdating { _ in }
            finished.value = true
        }
        try await waitUntil { manager.isStreaming || finished.value }
        try XCTSkipIf(finished.value, "CoreLocation ended the stream on its own here")
        caller.cancel()
        try await waitUntil { finished.value }
        XCTAssertFalse(manager.isStreaming)
        XCTAssertFalse(manager.holdsBackgroundSession, "Cancelling the caller runs stop(), which ends the session")
    }

    /// The phone's map task cancelled and started again mid-trip (the view going away and coming
    /// back): the new stream takes the trip's session up again.
    func testRestartedStreamMidTripTakesTheSessionUpAgain() async throws {
        let manager = LocationManager()
        manager.setBackgroundUpdatesEnabled(true)
        defer { manager.setBackgroundUpdatesEnabled(false) }
        let first = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.isStreaming }
        first.cancel()
        try await waitUntil { !manager.holdsBackgroundSession }
        let second = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.isStreaming }
        XCTAssertTrue(manager.holdsBackgroundSession)
        second.cancel()
        _ = await (first.value, second.value)
    }

    /// The real cancellation path: the first caller is cancelled in the same main-actor turn the
    /// second call is started, so its teardown hop lands after the second call has replaced it.
    func testCancelledPredecessorLeavesItsSuccessorRunning() async throws {
        let manager = LocationManager()
        let first = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.isStreaming }
        let second = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.streamGeneration == 2 }
        first.cancel()
        // Let the cancellation hop run.
        for _ in 0..<10 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(manager.isStreaming, "The replaced stream's cancel must not stop its successor")
        XCTAssertEqual(manager.streamGeneration, 2)
        second.cancel()
        _ = await (first.value, second.value)
        XCTAssertFalse(manager.isStreaming)
    }

    /// A profile change rebuilds the stream without a new call or a new generation.
    func testProfileChangeRestartsTheStream() async throws {
        let manager = LocationManager()
        let caller = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.isStreaming }
        let generation = manager.streamGeneration
        manager.setProfile(.driving)
        try await waitUntil { manager.isStreaming }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(manager.isStreaming)
        XCTAssertEqual(manager.streamGeneration, generation)
        caller.cancel()
        await caller.value
    }

    /// `stop()` is final: a profile change queued just before it can't bring the stream back.
    func testStopIsFinalEvenWithAProfileChangeQueued() async throws {
        let manager = LocationManager()
        let caller = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.isStreaming }
        manager.setProfile(.driving)
        manager.stop()
        await caller.value
        XCTAssertFalse(manager.isStreaming)
    }

    func testReplacedStreamDoesNotStopItsSuccessor() async throws {
        let manager = LocationManager()
        let first = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.streamGeneration == 1 }
        let firstGeneration = manager.streamGeneration
        let second = Task { @MainActor in await manager.startUpdating { _ in } }
        try await waitUntil { manager.streamGeneration == 2 && manager.isStreaming }
        // The first caller's cancellation arrives after the second call replaced it.
        manager.cancelUpdates(generation: firstGeneration)
        XCTAssertTrue(manager.isStreaming, "A replaced stream's cancel must leave its successor running")
        manager.cancelUpdates(generation: manager.streamGeneration)
        XCTAssertFalse(manager.isStreaming)
        first.cancel(); second.cancel()
        _ = await (first.value, second.value)
    }

    // MARK: - Helpers

    @MainActor private final class Flag { var value = false }
    private struct TimedOut: Error {}

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw TimedOut() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
