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
