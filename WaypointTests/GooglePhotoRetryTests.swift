import UIKit
import XCTest
@testable import Waypoint

/// A stand-in for Places, the image host, the spend gate and the photo cache, counting calls.
private final class FakePhotoBackend: @unchecked Sendable {
    enum Answer { case ok(Data, Int), fail(URLError) }

    private let lock = NSLock()
    private var _places = 0, _downloads = 0, _spends = 0, _quotaReports = 0
    private var cache: [URL: UIImage] = [:]
    var placesAnswer: Answer = .ok(Data(#"{"photoUri":"https://lh3.googleusercontent.com/p/abc"}"#.utf8), 200)
    var downloadAnswer: Answer = .ok(FakePhotoBackend.png, 200)
    var gateOpen = true
    var offline = false
    /// Holds the Places request until `release()`, for the cancellation test.
    var holdPlaces = false
    private var held: CheckedContinuation<Void, Never>?

    static let png: Data = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
        UIColor.red.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    }

    var places: Int { lock.withLock { _places } }
    var downloads: Int { lock.withLock { _downloads } }
    var spends: Int { lock.withLock { _spends } }
    var quotaReports: Int { lock.withLock { _quotaReports } }

    func release() { lock.withLock { held }?.resume() }

    var dependencies: GooglePhotoFetcher.Dependencies {
        GooglePhotoFetcher.Dependencies(
            send: { [self] request in
                let url = try XCTUnwrap(request.url)
                let isPlaces = url.host == "places.googleapis.com"
                if isPlaces, holdPlaces {
                    await withCheckedContinuation { continuation in lock.withLock { held = continuation } }
                }
                let answer = lock.withLock { () -> Answer in
                    if isPlaces { _places += 1; return placesAnswer }
                    _downloads += 1
                    return downloadAnswer
                }
                switch answer {
                case .fail(let error): throw error
                case let .ok(data, status):
                    return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
            },
            spend: { [self] in
                try lock.withLock {
                    _spends += 1
                    if !gateOpen { throw GooglePlacesError.disabled }
                }
            },
            isOffline: { [self] in lock.withLock { offline } },
            reportQuotaExceeded: { [self] in lock.withLock { _quotaReports += 1 } },
            cachedImage: { [self] url in lock.withLock { cache[url] } },
            generation: { 0 },
            store: { [self] _, image, url, _ in
                lock.withLock { cache[url] = image }
                return image
            },
            didLoad: { _ in })
    }
}

final class GooglePhotoRetryTests: XCTestCase {
    private static let photoURL = URL(string: "https://places.googleapis.com/v1/places/x/photos/y/media?maxWidthPx=800")!
    private var url: URL { Self.photoURL }

    private func isImage(_ outcome: GooglePhotoLoader.Outcome) -> Bool {
        if case .image = outcome { return true }
        return false
    }

    func testOnePlacesCallAndOneDownloadThenTheCache() async {
        let backend = FakePhotoBackend()
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        let first = await fetcher.load(url)
        let again = await fetcher.load(url)
        XCTAssertTrue(isImage(first))
        XCTAssertTrue(isImage(again))
        XCTAssertEqual(backend.places, 1)
        XCTAssertEqual(backend.downloads, 1)
        XCTAssertEqual(backend.spends, 1)
    }

    func testTheRequestAsksPlacesForTheAddressNotTheRedirect() {
        let asked = GooglePhotoFetcher.withoutRedirect(url)
        XCTAssertTrue(asked.absoluteString.contains("skipHttpRedirect=true"))
        XCTAssertTrue(asked.absoluteString.contains("maxWidthPx=800"))
    }

    func testCallersAtOnceShareOneRequest() async {
        let backend = FakePhotoBackend()
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        let url = Self.photoURL
        async let a = fetcher.load(url)
        async let b = fetcher.load(url)
        let (first, second) = await (a, b)
        XCTAssertTrue(isImage(first) && isImage(second))
        XCTAssertEqual(backend.places, 1)
        XCTAssertEqual(backend.downloads, 1)
    }

    func testACancelledCallerLeavesTheLoadRunningForTheNext() async throws {
        let backend = FakePhotoBackend()
        backend.holdPlaces = true
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        let url = Self.photoURL
        let caller = Task { await fetcher.load(url) }
        try await Task.sleep(for: .milliseconds(50))
        caller.cancel()
        backend.release()
        _ = await caller.value
        backend.holdPlaces = false
        let next = await fetcher.load(url)
        XCTAssertTrue(isImage(next))
        XCTAssertEqual(backend.places, 1, "the cancelled caller's request was the only one")
        XCTAssertEqual(backend.downloads, 1)
    }

    func testARequestThatNeverLeftIsRetryableAndAsksPlacesAgain() async {
        let backend = FakePhotoBackend()
        backend.placesAnswer = .fail(URLError(.notConnectedToInternet))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable") }
        backend.placesAnswer = .ok(Data(#"{"photoUri":"https://lh3.googleusercontent.com/p/abc"}"#.utf8), 200)
        let retried = await fetcher.load(url)
        XCTAssertTrue(isImage(retried))
        XCTAssertEqual(backend.places, 2)
    }

    func testARequestThatWentOutUnansweredIsNotRetried() async {
        let backend = FakePhotoBackend()
        backend.placesAnswer = .fail(URLError(.timedOut))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .uncertain = await fetcher.load(url) else { return XCTFail("expected uncertain") }
    }

    func testAFailedDownloadIsRetriedWithoutAskingPlacesAgain() async {
        let backend = FakePhotoBackend()
        backend.downloadAnswer = .fail(URLError(.networkConnectionLost))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable") }
        backend.downloadAnswer = .ok(FakePhotoBackend.png, 200)
        let retried = await fetcher.load(url)
        XCTAssertTrue(isImage(retried))
        XCTAssertEqual(backend.places, 1, "Places is billed once")
        XCTAssertEqual(backend.spends, 1)
        XCTAssertEqual(backend.downloads, 2)
    }

    func testReopeningAfterA404AsksNothing() async {
        let backend = FakePhotoBackend()
        backend.placesAnswer = .ok(Data(), 404)
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .unavailable = await fetcher.load(url) else { return XCTFail("expected unavailable") }
        guard case .unavailable = await fetcher.load(url) else { return XCTFail("expected unavailable again") }
        XCTAssertEqual(backend.places, 1)
        XCTAssertEqual(backend.spends, 1)
    }

    func testBytesThatAreNotAnImageAreFinal() async {
        let backend = FakePhotoBackend()
        backend.downloadAnswer = .ok(Data("<html>".utf8), 200)
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .unavailable = await fetcher.load(url) else { return XCTFail("expected unavailable") }
        _ = await fetcher.load(url)
        XCTAssertEqual(backend.places, 1)
        XCTAssertEqual(backend.downloads, 1)
    }

    func testA429PausesThroughTheGateAndIsNotRemembered() async {
        let backend = FakePhotoBackend()
        backend.placesAnswer = .ok(Data(), 429)
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .gated = await fetcher.load(url) else { return XCTFail("expected gated") }
        XCTAssertEqual(backend.quotaReports, 1)
        // The gate now holds the pause: asked again, it refuses without the network.
        backend.gateOpen = false
        guard case .gated = await fetcher.load(url) else { return XCTFail("expected gated") }
        XCTAssertEqual(backend.places, 1)
        XCTAssertEqual(backend.spends, 2)
        // Once the gate opens again, so does the photo.
        backend.gateOpen = true
        backend.placesAnswer = .ok(Data(#"{"photoUri":"https://lh3.googleusercontent.com/p/abc"}"#.utf8), 200)
        let reopened = await fetcher.load(url)
        XCTAssertTrue(isImage(reopened))
    }

    func testTheDailyBudgetDenialSendsNothing() async {
        let backend = FakePhotoBackend()
        backend.gateOpen = false
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .gated = await fetcher.load(url) else { return XCTFail("expected gated") }
        XCTAssertEqual(backend.places, 0)
        XCTAssertEqual(backend.downloads, 0)
    }

    func testOfflineSpendsNoBudgetAndSendsNothing() async {
        let backend = FakePhotoBackend()
        backend.offline = true
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable") }
        XCTAssertEqual(backend.spends, 0)
        XCTAssertEqual(backend.places, 0)
    }

    // MARK: The view's retry state

    func testACancelledLoadChangesNothing() {
        var retry = GooglePhotoRetry()
        XCTAssertEqual(retry.finished(.retryable, cancelled: true, startedAt: 0, reconnects: 1, connected: true), .none)
        XCTAssertEqual(retry, GooglePhotoRetry())
    }

    func testAReconnectBeforeTheFailureIsRecordedRetriesAtOnce() {
        var retry = GooglePhotoRetry()
        // Started at reconnect 3; the phone came back (4) while the load was failing.
        XCTAssertEqual(retry.finished(.retryable, cancelled: false, startedAt: 3, reconnects: 4, connected: true), .retryNow)
        XCTAssertFalse(retry.isWaiting)
    }

    func testAReconnectAfterTheFailureRetries() {
        var retry = GooglePhotoRetry()
        XCTAssertEqual(retry.finished(.retryable, cancelled: false, startedAt: 3, reconnects: 3, connected: false), .none)
        XCTAssertTrue(retry.isWaiting)
        XCTAssertEqual(retry.reconnected(reconnects: 4, connected: true), .retryNow)
        XCTAssertEqual(retry.reconnected(reconnects: 5, connected: true), .none, "one retry per failure")
    }

    func testStillOnlineRetriesAfterADelayAtMostTwice() {
        var retry = GooglePhotoRetry()
        var effects: [GooglePhotoRetry.Effect] = []
        for _ in 0..<4 {
            effects.append(retry.finished(.retryable, cancelled: false, startedAt: 0, reconnects: 0, connected: true))
        }
        XCTAssertEqual(effects, [.retryAfterDelay, .retryAfterDelay, .none, .none])
        XCTAssertTrue(retry.isWaiting, "past the cap it still waits for a reconnect")
    }

    func testOnlyARetryableFailureIsRetried() {
        for outcome: GooglePhotoLoader.Outcome in [.uncertain, .gated, .unavailable, .image(UIImage())] {
            var retry = GooglePhotoRetry()
            XCTAssertEqual(retry.finished(outcome, cancelled: false, startedAt: 0, reconnects: 1, connected: true), .none)
            XCTAssertFalse(retry.isWaiting)
        }
    }

    func testANewPhotoStartsFresh() {
        var retry = GooglePhotoRetry()
        _ = retry.finished(.retryable, cancelled: false, startedAt: 0, reconnects: 0, connected: true)
        _ = retry.finished(.retryable, cancelled: false, startedAt: 0, reconnects: 0, connected: true)
        retry = GooglePhotoRetry()  // what the view does when its URL changes
        XCTAssertEqual(retry.finished(.retryable, cancelled: false, startedAt: 0, reconnects: 0, connected: true), .retryAfterDelay)
    }

    func testOnlyAnErrorBeforeSendingCountsAsNeverSent() {
        XCTAssertTrue(GooglePhotoFetcher.neverSent(URLError(.notConnectedToInternet)))
        XCTAssertTrue(GooglePhotoFetcher.neverSent(URLError(.cannotFindHost)))
        XCTAssertFalse(GooglePhotoFetcher.neverSent(URLError(.timedOut)))
        XCTAssertFalse(GooglePhotoFetcher.neverSent(URLError(.networkConnectionLost)))
        XCTAssertFalse(GooglePhotoFetcher.neverSent(CancellationError()))
    }
}
