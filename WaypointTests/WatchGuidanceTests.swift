import XCTest
@testable import Waypoint

final class WatchGuidanceTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 500)
    private var turn: WatchGuidance.State {
        .active(.init(instruction: "Turn left", symbol: "arrow.turn.up.left", distance: "120 m",
                      arrival: now.addingTimeInterval(900), line: nil, exit: nil))
    }

    private func encode(_ state: WatchGuidance.State, offset: Double = 0) throws -> Data {
        try JSONEncoder().encode(WatchGuidance(sent: now.addingTimeInterval(offset), observed: now, state: state))
    }

    func testLifecycleAndDelayedPackets() throws {
        var inbox = WatchGuidance.Inbox()
        XCTAssertEqual(inbox.display(at: now, connected: true), .waiting)
        for (index, state) in [WatchGuidance.State.idle, turn, .rerouting, turn, .ended].enumerated() {
            inbox.receive(try encode(state, offset: Double(index)))
            XCTAssertEqual(inbox.display(at: now.addingTimeInterval(Double(index)), connected: true), .current(state))
        }
        inbox.receive(try encode(turn))
        inbox.receive(Data("{}".utf8))
        XCTAssertEqual(inbox.latest?.state, .ended)
        XCTAssertEqual(inbox.display(at: now.addingTimeInterval(64), connected: true), .current(.idle))
    }

    func testReconnectDoesNotRefreshOldFix() throws {
        var inbox = WatchGuidance.Inbox()
        inbox.receive(try encode(turn, offset: 44))
        XCTAssertEqual(inbox.display(at: now, connected: false), .disconnected)
        XCTAssertEqual(inbox.display(at: now.addingTimeInterval(45), connected: true), .stale)
        XCTAssertEqual(inbox.display(at: now.addingTimeInterval(-30), connected: true), .stale)
    }

    func testSubwayHeartbeatKeepsOnlyItineraryUntilContactExpires() throws {
        var inbox = WatchGuidance.Inbox()
        let step = WatchGuidance.Step(instruction: "", symbol: "tram", distance: nil, arrival: now,
                                      line: "J", exit: "Essex St")
        let sent = now.addingTimeInterval(90)
        inbox.receive(try JSONEncoder().encode(WatchGuidance(sent: sent, observed: now, state: .active(step), subway: true)))
        var itinerary = step
        itinerary.hideArrival = true
        XCTAssertEqual(inbox.display(at: sent, connected: true), .current(.active(itinerary)))
        XCTAssertEqual(inbox.latest?.observed, now)
        XCTAssertEqual(inbox.display(at: sent, connected: false), .disconnected)
        XCTAssertEqual(inbox.display(at: sent.addingTimeInterval(45), connected: true), .stale)
        inbox.receive(try encode(turn, offset: 91))
        XCTAssertEqual(inbox.display(at: sent.addingTimeInterval(1), connected: true), .stale)
    }

    func testTransitRoundTripAndReplacement() throws {
        var inbox = WatchGuidance.Inbox()
        let ride = WatchGuidance.State.active(.init(instruction: "", symbol: "tram", distance: nil,
                                                    arrival: now, line: "J", exit: "Essex St"))
        inbox.receive(try encode(ride))
        XCTAssertEqual(inbox.latest?.state, ride)
        inbox.receive(try encode(turn, offset: 1))
        XCTAssertEqual(inbox.latest?.state, turn)
        XCTAssertFalse(String(decoding: try encode(.ended), as: UTF8.self).contains("Essex"))
    }
}

/// The phone side's state and dedupe decision (`WatchGuidance.plan`).
final class WatchPublishPlanTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 10_000)
    private let started = Date(timeIntervalSinceReferenceDate: 9_000)
    private var walk: WatchTrip {
        WatchTrip(generation: 1, isActive: true, isTransit: true, instruction: "Walk to Marcy Av",
                  symbol: "figure.walk", distance: "80 m", remaining: 900, fixTime: now.addingTimeInterval(-50))
    }

    private func plan(_ trip: WatchTrip, after previous: WatchGuidance?, at time: Date? = nil,
                      force: Bool = false, newTrip: Bool = false) -> WatchGuidance.Plan {
        WatchGuidance.plan(for: trip, previous: previous, started: started, newTrip: newTrip,
                           force: force, now: time ?? now)
    }

    func testTimetableBoardingRepublishesLineAndExitWithoutAFix() throws {
        let walking = try XCTUnwrap(plan(walk, after: nil, newTrip: true).send)
        XCTAssertTrue(plan(walk, after: walking).heartbeat, "A transit trip keeps its heartbeat on foot")
        XCTAssertNil(plan(walk, after: walking, at: now.addingTimeInterval(1)).send)

        var riding = walk
        riding.line = "J"
        riding.exit = "Fulton St"
        riding.subway = true
        let boarded = plan(riding, after: walking, at: now.addingTimeInterval(1))
        let sent = try XCTUnwrap(boarded.send, "The timetable moving the rider onto the train is new guidance")
        XCTAssertTrue(boarded.heartbeat)
        XCTAssertEqual(sent.subway, true)
        XCTAssertEqual(sent.observed, walk.fixTime, "The old fix stays the observation time")
        guard case .active(let step) = sent.state else { return XCTFail("Expected the ride") }
        XCTAssertEqual(step.line, "J")
        XCTAssertEqual(step.exit, "Fulton St")

        // Twenty seconds on, the heartbeat keeps the itinerary in contact.
        let beat = try XCTUnwrap(plan(riding, after: sent, at: now.addingTimeInterval(21), force: true).send)
        var inbox = WatchGuidance.Inbox()
        inbox.receive(try JSONEncoder().encode(beat))
        guard case .current(.active(let shown)) = inbox.display(at: beat.sent, connected: true) else {
            return XCTFail("The line and exit should still show")
        }
        XCTAssertEqual(shown.line, "J")
        XCTAssertEqual(shown.hideArrival, true)
    }

    func testDrivingWithoutRidesHasNoHeartbeat() {
        var drive = walk
        drive.isTransit = false
        XCTAssertFalse(plan(drive, after: nil).heartbeat)
        drive.isActive = false
        XCTAssertFalse(plan(drive, after: nil).heartbeat)
    }

    func testEndedIsSentOnceThenIdleAfterTheWatchWindow() throws {
        let active = try XCTUnwrap(plan(walk, after: nil, newTrip: true).send)
        var finished = walk
        finished.isActive = false
        let ended = try XCTUnwrap(plan(finished, after: active).send)
        XCTAssertEqual(ended.state, .ended)
        XCTAssertFalse(plan(finished, after: ended).heartbeat)

        // A reconnect inside the window does not restart "Navigation ended".
        XCTAssertNil(plan(finished, after: ended, at: now.addingTimeInterval(30), force: true).send)
        let later = try XCTUnwrap(plan(finished, after: ended, at: now.addingTimeInterval(61), force: true).send)
        XCTAssertEqual(later.state, .idle)
        var inbox = WatchGuidance.Inbox()
        inbox.receive(try JSONEncoder().encode(ended))
        inbox.receive(try JSONEncoder().encode(later))
        XCTAssertEqual(inbox.display(at: later.sent, connected: true), .current(.idle))

        var arrived = walk
        arrived.arrived = true
        XCTAssertEqual(plan(arrived, after: active).send?.state, .ended, "Arrival ends guidance too")
        XCTAssertEqual(plan(arrived, after: nil).send?.state, .idle, "Nothing was shown: nothing to end")
    }

    func testLongRerouteStaysReroutingOnTheWatch() throws {
        var rerouting = walk
        rerouting.isTransit = false
        rerouting.rerouting = true
        let first = try XCTUnwrap(plan(rerouting, after: nil, newTrip: true).send)
        XCTAssertTrue(plan(rerouting, after: first).heartbeat, "A reroute keeps a heartbeat")
        XCTAssertNil(plan(rerouting, after: first, at: now.addingTimeInterval(1)).send)
        var inbox = WatchGuidance.Inbox()
        inbox.receive(try JSONEncoder().encode(first))
        var last = first
        for beat in 1...4 {
            last = try XCTUnwrap(plan(rerouting, after: last, at: now.addingTimeInterval(Double(beat) * 20),
                                      force: true).send)
            inbox.receive(try JSONEncoder().encode(last))
        }
        XCTAssertEqual(inbox.display(at: now.addingTimeInterval(90), connected: true), .current(.rerouting),
                       "Ninety seconds of rerouting is not expired guidance")
        XCTAssertEqual(last.subway, false)
    }

    func testTurnsDedupeForThreeSecondsUnlessForcedOrNew() throws {
        let first = try XCTUnwrap(plan(walk, after: nil, newTrip: true).send)
        XCTAssertNil(plan(walk, after: first, at: now.addingTimeInterval(2)).send)
        XCTAssertNotNil(plan(walk, after: first, at: now.addingTimeInterval(3)).send, "Refresh the arrival")
        XCTAssertNotNil(plan(walk, after: first, at: now.addingTimeInterval(1), force: true).send)
        XCTAssertNotNil(plan(walk, after: first, at: now.addingTimeInterval(1), newTrip: true).send)
        var turned = walk
        turned.instruction = "Turn right onto Broadway"
        XCTAssertNotNil(plan(turned, after: first, at: now.addingTimeInterval(1)).send)

        var noFix = walk
        noFix.fixTime = nil
        XCTAssertEqual(plan(noFix, after: nil).send?.observed, started, "On foot the trip start stands in")
        noFix.subway = true
        XCTAssertEqual(plan(noFix, after: nil).send?.observed, .distantPast, "Underground never looks fresh")
    }
}
