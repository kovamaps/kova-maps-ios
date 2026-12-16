import XCTest
@testable import Waypoint

final class AuditReliabilityTests: XCTestCase {
    func testSpeechRejectsReentryAndOldCallbacksAfterFailure() throws {
        var state = SpeechSession()
        let first = try XCTUnwrap(state.begin())
        XCTAssertNil(state.begin())
        state.finish(first)
        let next = try XCTUnwrap(state.begin())
        state.finish(first)
        XCTAssertEqual(state.id, next)
        XCTAssertFalse(SpeechSession.usable(rate: 0, channels: 1))
        XCTAssertFalse(SpeechSession.usable(rate: 44100, channels: 0))
        XCTAssertTrue(SpeechSession.usable(rate: 44100, channels: 1))
    }

    func testOnlyMissingTilesAreBare() {
        XCTAssertTrue(GreenCoverService.isBare(status: 404))
        for status in [200, 400, 401, 403, 429, 500] {
            XCTAssertFalse(GreenCoverService.isBare(status: status))
        }
    }

    @MainActor
    func testLateBusResponseCannotReplaceCurrentStop() {
        let service = MTABusRealtimeService(proxy: nil)
        let first = service.beginRequest(key: "A")
        let second = service.beginRequest(key: "B")
        let arrival = MTABusRealtimeService.Arrival(time: Date(), stopsAway: 2)
        service.accept([arrival], key: "B", request: second)
        service.accept([], key: "A", request: first)
        XCTAssertEqual(service.arrivals, [arrival])
        _ = service.beginRequest(key: "A")
        service.accept([arrival], key: "A", request: first)
        XCTAssertTrue(service.arrivals.isEmpty)
    }

    func testMalformedPhotoID() {
        XCTAssertNil(PlacePhoto.cacheURL(placeID: "../?", width: 400))
    }
}
