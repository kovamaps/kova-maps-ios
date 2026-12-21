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
