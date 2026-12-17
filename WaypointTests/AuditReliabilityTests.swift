import XCTest
@testable import Waypoint

final class AuditReliabilityTests: XCTestCase {
    @MainActor
    func testDismissDuringEitherPermissionCancelsVoiceSearch() async throws {
        for dismissAtSpeech in [true, false] {
            let service = SpeechRecognitionService()
            var requestedMic = false
            var resume: CheckedContinuation<Bool, Never>?
            let pending = try XCTUnwrap(service.start(speech: {
                if dismissAtSpeech { return await withCheckedContinuation { resume = $0 } }
                return true
            }, microphone: {
                requestedMic = true
                return await withCheckedContinuation { resume = $0 }
            }))
            while resume == nil { await Task.yield() }
            service.stop()
            resume?.resume(returning: true)
            await pending.value
            XCTAssertTrue(pending.isCancelled)
            XCTAssertEqual(requestedMic, !dismissAtSpeech)
            XCTAssertFalse(service.isRecording)
            XCTAssertNil(service.errorMessage)
            let retry = try XCTUnwrap(service.start(speech: { false }, microphone: { false }))
            await retry.value
            XCTAssertNotNil(service.errorMessage)
        }
    }

    @MainActor
    func testSecondMicTapCancelsPendingAuthorization() async throws {
        let model = SearchViewModel()
        let service = model.speechService
        var resume: CheckedContinuation<Bool, Never>?
        let pending = try XCTUnwrap(service.start(speech: {
            await withCheckedContinuation { resume = $0 }
        }, microphone: {
            XCTFail("A cancelled search must not ask for the microphone")
            return false
        }))
        while resume == nil { await Task.yield() }
        XCTAssertFalse(service.isRecording)
        XCTAssertTrue(service.isSessionActive)
        model.toggleVoiceSearch()
        XCTAssertFalse(service.isSessionActive)
        resume?.resume(returning: true)
        await pending.value
        XCTAssertTrue(pending.isCancelled)
    }

    func testTransitCellCacheEvictsOldestAfter24DistinctCells() {
        var cache = TransitCellCache<Int>()
        let cells = (0...24).map { TransitNetwork.Cell(.init(latitude: Double($0), longitude: 0), size: 1) }
        for (index, cell) in cells.enumerated() {
            cache.store(index, for: cell)
            cache.store(index, for: cell)
        }
        XCTAssertNil(cache[cells[0]])
        XCTAssertEqual(cache[cells[1]], 1)
        XCTAssertEqual(cache[cells[24]], 24)
    }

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
