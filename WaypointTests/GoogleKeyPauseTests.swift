import XCTest
@testable import Waypoint

/// Resumes everyone waiting on it once `fire()` is called; waiting after that returns at once.
final class TestSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            fired = true
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let now = lock.withLock { () -> Bool in
                if fired { return true }
                waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }
}

final class GoogleKeyPauseTests: XCTestCase {
    func testRefusalsFarApartDoNotPause() {
        defer { GoogleCallGate.clearPause(.routes) }
        GoogleCallGate.clearPause(.routes)
        let now = Date()
        GoogleCallGate.reportKeyRejected(.routes, now: now)
        GoogleCallGate.reportKeyRejected(.routes, now: now.addingTimeInterval(GoogleCallGate.keyStrikeWindow + 1))
        XCTAssertFalse(GoogleCallGate.isPaused(.routes, now: now.addingTimeInterval(GoogleCallGate.keyStrikeWindow + 2)))
    }

    func testARefusedKeyPausesTheWholeAPIForAWhile() {
        defer { GoogleCallGate.clearPause(.routes) }
        XCTAssertTrue(GoogleCallGate.isKeyError(status: 401))
        XCTAssertTrue(GoogleCallGate.isKeyError(status: 403))
        XCTAssertFalse(GoogleCallGate.isKeyError(status: 404))
        GoogleCallGate.clearPause(.routes)
        let now = Date()
        GoogleCallGate.reportKeyRejected(.routes, now: now)
        XCTAssertFalse(GoogleCallGate.isPaused(.routes, now: now), "one refusal may be one request's")
        GoogleCallGate.reportKeyRejected(.routes, now: now.addingTimeInterval(1))
        XCTAssertTrue(GoogleCallGate.isPaused(.routes, now: now.addingTimeInterval(60)))
        XCTAssertFalse(GoogleCallGate.isPaused(.routes, now: now.addingTimeInterval(GoogleCallGate.keyBackoff + 1)))
    }

    func testAKeyPauseNeverShortensAQuotaPause() {
        defer { GoogleCallGate.clearPause(.routes) }
        let now = Date()
        GoogleCallGate.reportQuotaExceeded(.routes, now: now)
        GoogleCallGate.reportKeyRejected(.routes, now: now)
        GoogleCallGate.reportKeyRejected(.routes, now: now)
        XCTAssertTrue(GoogleCallGate.isPaused(.routes, now: now.addingTimeInterval(GoogleCallGate.keyBackoff + 60)))
    }
}
