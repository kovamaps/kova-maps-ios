import UIKit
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

/// A stand-in for Places, the image host, the spend gate, the clock and the photo cache.
private final class FakePhotoBackend: @unchecked Sendable {
    enum Answer { case ok(Data, Int), fail(URLError) }

    static let uriJSON = Data(#"{"photoUri":"https://lh3.googleusercontent.com/p/abc"}"#.utf8)
    static let png: Data = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
        UIColor.red.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    }

    private let lock = NSLock()
    private var _places = 0, _downloads = 0, _reserved = 0, _released = 0, _quotaReports = 0
    private var cache: [URL: UIImage] = [:]
    private var placesAnswers: [Answer] = []
    private var downloadAnswers: [Answer] = []
    var gateOpen = true
    var offline = false
    var reconnectCount = 0
    var clock = Date(timeIntervalSince1970: 1_000_000)
    /// When set, the Places request waits here after `placesEntered` fires.
    var placesHold: TestSignal?
    let placesEntered = TestSignal()

    var places: Int { lock.withLock { _places } }
    var downloads: Int { lock.withLock { _downloads } }
    var reserved: Int { lock.withLock { _reserved } }
    var released: Int { lock.withLock { _released } }
    var quotaReports: Int { lock.withLock { _quotaReports } }

    /// Answers in order; the last one repeats.
    func answerPlaces(_ answers: Answer...) { lock.withLock { placesAnswers = answers } }
    func answerDownloads(_ answers: Answer...) { lock.withLock { downloadAnswers = answers } }
    func advance(_ seconds: TimeInterval) { lock.withLock { clock = clock.addingTimeInterval(seconds) } }

    init() {
        answerPlaces(.ok(Self.uriJSON, 200))
        answerDownloads(.ok(Self.png, 200))
    }

    private func next(_ answers: inout [Answer]) -> Answer {
        answers.count > 1 ? answers.removeFirst() : answers[0]
    }

    var dependencies: GooglePhotoFetcher.Dependencies {
        GooglePhotoFetcher.Dependencies(
            send: { [self] request in
                let url = try XCTUnwrap(request.url)
                let isPlaces = url.host == "places.googleapis.com"
                if isPlaces {
                    placesEntered.fire()
                    if let hold = lock.withLock({ placesHold }) { await hold.wait() }
                }
                let answer = lock.withLock { () -> Answer in
                    if isPlaces { _places += 1; return next(&placesAnswers) }
                    _downloads += 1
                    return next(&downloadAnswers)
                }
                switch answer {
                case .fail(let error): throw error
                case let .ok(data, status):
                    return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
            },
            reserve: { [self] in
                try lock.withLock {
                    guard gateOpen else { throw GooglePlacesError.disabled }
                    _reserved += 1
                    return nil
                }
            },
            release: { [self] _ in lock.withLock { _released += 1 } },
            isOffline: { [self] in lock.withLock { offline } },
            reconnects: { [self] in lock.withLock { reconnectCount } },
            reportQuotaExceeded: { [self] in lock.withLock { _quotaReports += 1 } },
            cachedImage: { [self] url in lock.withLock { cache[url] } },
            generation: { 0 },
            store: { [self] _, image, url, _ in
                lock.withLock { cache[url] = image }
                return image
            },
            didLoad: { _ in },
            now: { [self] in lock.withLock { clock } })
    }
}

final class GooglePhotoRetryTests: XCTestCase {
    private static let photoURL = URL(string: "https://places.googleapis.com/v1/places/x/photos/y/media?maxWidthPx=800")!
    private var url: URL { Self.photoURL }

    private func isImage(_ outcome: GooglePhotoLoader.Outcome) -> Bool {
        if case .image = outcome { return true }
        return false
    }

    private func isExhausted(_ outcome: GooglePhotoLoader.Outcome) -> Bool {
        if case .exhausted = outcome { return true }
        return false
    }

    private func isUncertain(_ outcome: GooglePhotoLoader.Outcome) -> Bool {
        if case .uncertain = outcome { return true }
        return false
    }

    // MARK: Requests

    func testOnePlacesCallAndOneDownloadThenTheCache() async {
        let backend = FakePhotoBackend()
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        let first = await fetcher.load(url)
        let again = await fetcher.load(url)
        XCTAssertTrue(isImage(first) && isImage(again))
        XCTAssertEqual(backend.places, 1)
        XCTAssertEqual(backend.downloads, 1)
        XCTAssertEqual(backend.reserved, 1)
    }

    func testTheRequestAsksPlacesForTheAddressNotTheRedirect() {
        let asked = GooglePhotoFetcher.withoutRedirect(url).absoluteString
        XCTAssertTrue(asked.contains("skipHttpRedirect=true"))
        XCTAssertTrue(asked.contains("maxWidthPx=800"))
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

    func testACancelledCallerLeavesTheLoadRunningForTheNext() async {
        let backend = FakePhotoBackend()
        let hold = TestSignal()
        backend.placesHold = hold
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        let url = Self.photoURL
        let caller = Task { await fetcher.load(url) }
        await backend.placesEntered.wait()
        caller.cancel()
        hold.fire()
        _ = await caller.value
        let next = await fetcher.load(url)
        XCTAssertTrue(isImage(next))
        XCTAssertEqual(backend.places, 1, "the cancelled caller's request was the only one")
        XCTAssertEqual(backend.downloads, 1)
    }

    // MARK: The Places stage

    func testARequestThatNeverLeftGivesItsSlotBackAndIsRetryable() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.fail(URLError(.notConnectedToInternet)), .ok(FakePhotoBackend.uriJSON, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable") }
        XCTAssertEqual(backend.released, 1)
        let retried = await fetcher.load(url)
        XCTAssertTrue(isImage(retried))
        XCTAssertEqual(backend.places, 2)
    }

    func testATimeoutKeepsItsSlotAndRestsThroughARemount() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.fail(URLError(.timedOut)), .ok(FakePhotoBackend.uriJSON, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isUncertain(outcome))
        }
        XCTAssertEqual(backend.released, 0, "it may have been billed")
        // The card reopened at once: no request.
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isUncertain(outcome))
        }
        XCTAssertEqual(backend.places, 1)
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome))
        }
        XCTAssertEqual(backend.places, 2)
    }

    func testAPlacesServerErrorRestsThenRecovers() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data(), 503), .ok(FakePhotoBackend.uriJSON, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isUncertain(outcome))
        }
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isUncertain(outcome), "not asked again during the rest")
        }
        XCTAssertEqual(backend.places, 1)
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome), "a 5xx is not a refusal for the session")
        }
    }

    func testA403RestsButIsNotRememberedForTheSession() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data(), 403), .ok(FakePhotoBackend.uriJSON, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isUncertain(outcome))
        }
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isUncertain(outcome))
        }
        XCTAssertEqual(backend.places, 1)
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome), "the key's trouble is fixed without the app knowing")
        }
    }

    func testA400IsFinal() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data(), 400))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .unavailable = await fetcher.load(url) else { return XCTFail("expected unavailable") }
        backend.advance(3600)
        _ = await fetcher.load(url)
        XCTAssertEqual(backend.places, 1)
    }

    func testReopeningAfterA404AsksNothing() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data(), 404))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .unavailable = await fetcher.load(url) else { return XCTFail("expected unavailable") }
        backend.advance(3600)
        guard case .unavailable = await fetcher.load(url) else { return XCTFail("expected unavailable again") }
        XCTAssertEqual(backend.places, 1)
        XCTAssertEqual(backend.reserved, 1)
    }

    func testA429PausesThroughTheGateAndIsNotRemembered() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data(), 429), .ok(FakePhotoBackend.uriJSON, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .gated = await fetcher.load(url) else { return XCTFail("expected gated") }
        XCTAssertEqual(backend.quotaReports, 1)
        // The gate holds the pause: asked again, it refuses without the network.
        backend.gateOpen = false
        guard case .gated = await fetcher.load(url) else { return XCTFail("expected gated") }
        XCTAssertEqual(backend.places, 1)
        // Once the gate opens again, so does the photo.
        backend.gateOpen = true
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome))
        }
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
        XCTAssertEqual(backend.reserved, 0)
        XCTAssertEqual(backend.places, 0)
    }

    // MARK: The image stage

    func testANonOKImageAnswerKeepsTheAddress() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data(), 500), .ok(Data(), 429), .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable") }
        guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable") }
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome))
        }
        XCTAssertEqual(backend.places, 1)
    }

    func testACDN503ThenRecoveryCallsPlacesOnce() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data(), 503), .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable") }
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome))
        }
        XCTAssertEqual(backend.places, 1, "the address Places gave is kept")
        XCTAssertEqual(backend.downloads, 2)
        XCTAssertEqual(backend.reserved, 1)
    }

    func testDownloadTimeoutsAreBoundedAndKeepTheAddress() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.fail(URLError(.timedOut)), .fail(URLError(.timedOut)), .fail(URLError(.timedOut)),
                                .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 1..<GooglePhotoFetcher.downloadAttempts {
            guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable") }
        }
        var outcome = await fetcher.load(url)
        XCTAssertTrue(isExhausted(outcome), "used up: rests")
        outcome = await fetcher.load(url)
        XCTAssertTrue(isExhausted(outcome))
        XCTAssertEqual(backend.downloads, GooglePhotoFetcher.downloadAttempts)
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        outcome = await fetcher.load(url)
        XCTAssertTrue(isImage(outcome))
        XCTAssertEqual(backend.places, 1, "never asked Places again")
    }

    func testAReconnectLiftsExhaustedDownloadsForFree() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data(), 503), .ok(Data(), 503), .ok(Data(), 503), .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 1...GooglePhotoFetcher.downloadAttempts { _ = await fetcher.load(url) }
        var outcome = await fetcher.load(url)
        XCTAssertTrue(isExhausted(outcome))
        backend.reconnectCount += 1
        outcome = await fetcher.load(url)
        XCTAssertTrue(isImage(outcome), "back online, at once, with the kept address")
        XCTAssertEqual(backend.places, 1)
    }

    func testDownloadsThatNeverLeftDontCountTowardTheCap() async {
        let backend = FakePhotoBackend()
        let offline = URLError(.notConnectedToInternet)
        backend.answerDownloads(.fail(offline), .fail(offline), .fail(offline), .fail(offline), .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 1...4 {
            guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable, even past three") }
        }
        let outcome = await fetcher.load(url)
        XCTAssertTrue(isImage(outcome))
        XCTAssertEqual(backend.places, 1)
    }

    func testARefusalOfAJustMadeAddressIsNotExpiry() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data(), 403), .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        var outcome = await fetcher.load(url)
        XCTAssertTrue(isUncertain(outcome))
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        outcome = await fetcher.load(url)
        XCTAssertTrue(isImage(outcome))
        XCTAssertEqual(backend.places, 1, "the address was kept, not bought again")
    }

    func testTwoExpiriesInARowBuyAFreshAddressOnceEach() async {
        let backend = FakePhotoBackend()
        // Fresh 403 (a hiccup), then 403 on the kept address (expired), then 404 on the next
        // fresh one (a hiccup again), then it loads.
        backend.answerDownloads(.ok(Data(), 403), .ok(Data(), 403), .ok(Data(), 404), .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 0..<3 {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isUncertain(outcome))
            // Reopened at once: no Places request for it.
            let again = await fetcher.load(url)
            XCTAssertTrue(isUncertain(again))
            backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        }
        let outcome = await fetcher.load(url)
        XCTAssertTrue(isImage(outcome))
        XCTAssertEqual(backend.places, 2, "one fresh address for the one expiry")
    }

    func testAnAddressThatKeepsExpiringIsGivenUp() async {
        let backend = FakePhotoBackend()
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        // Each fresh address hiccups once (503, kept), then turns out expired (410).
        backend.answerDownloads(.ok(Data(), 503), .ok(Data(), 410), .ok(Data(), 503), .ok(Data(), 410),
                                .ok(Data(), 503), .ok(Data(), 410))
        var last: GooglePhotoLoader.Outcome = .uncertain
        for _ in 0..<12 {
            last = await fetcher.load(url)
            if case .unavailable = last { break }
            backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        }
        guard case .unavailable = last else { return XCTFail("expected it given up") }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.paidRefreshes + 1, "bounded paid refreshes")
    }

    func testBytesThatAreNotAnImageAreRetriedThenFinal() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data("<html>".utf8), 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        var outcome = await fetcher.load(url)
        XCTAssertTrue(isUncertain(outcome), "perhaps cut short: rests")
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        outcome = await fetcher.load(url)
        guard case .unavailable = outcome else { return XCTFail("expected unavailable") }
        _ = await fetcher.load(url)
        XCTAssertEqual(backend.places, 1)
        XCTAssertEqual(backend.downloads, GooglePhotoFetcher.unreadableAnswers)
    }

    func testAnUnreadablePlacesAnswerIsRetriedThenFinal() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data("{}".utf8), 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        var outcome = await fetcher.load(url)
        XCTAssertTrue(isUncertain(outcome))
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        outcome = await fetcher.load(url)
        guard case .unavailable = outcome else { return XCTFail("expected unavailable") }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.unreadableAnswers)
    }

    func testA401PausesEveryPhotoAtOnce() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data(), 401), .ok(FakePhotoBackend.uriJSON, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        var outcome = await fetcher.load(url)
        XCTAssertTrue(isUncertain(outcome))
        // Another photo, never asked for: waits too.
        outcome = await fetcher.load(b)
        XCTAssertTrue(isUncertain(outcome))
        XCTAssertEqual(backend.places, 1)
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        outcome = await fetcher.load(b)
        XCTAssertTrue(isImage(outcome), "the pause ends on its own")
    }

    func testOnlyAnErrorBeforeSendingCountsAsNeverSent() {
        XCTAssertTrue(GooglePhotoFetcher.neverSent(URLError(.notConnectedToInternet)))
        XCTAssertTrue(GooglePhotoFetcher.neverSent(URLError(.cannotFindHost)))
        XCTAssertFalse(GooglePhotoFetcher.neverSent(URLError(.timedOut)))
        XCTAssertFalse(GooglePhotoFetcher.neverSent(URLError(.networkConnectionLost)))
        XCTAssertFalse(GooglePhotoFetcher.neverSent(CancellationError()))
    }

    // MARK: The view's state

    private let a = URL(string: "https://places.googleapis.com/v1/a/media?maxWidthPx=800")!
    private let b = URL(string: "https://places.googleapis.com/v1/b/media?maxWidthPx=800")!

    func testURLAFinishingAfterURLBChangesNothing() {
        var retry = GooglePhotoRetry()
        retry.show(a)
        let ticketA = retry.ticket
        retry.show(b)
        let ticketB = retry.ticket
        XCTAssertFalse(retry.isCurrent(ticketA))
        // A's load comes back (failed, retryable) after B was shown: no retry, no waiting.
        XCTAssertEqual(retry.finished(.retryable, for: ticketA, startedAt: 0, reconnects: 1, connected: true), .none)
        XCTAssertFalse(retry.isWaiting)
        XCTAssertEqual(retry.finished(.retryable, for: ticketB, startedAt: 0, reconnects: 0, connected: true), .retryAfterDelay)
    }

    func testShowingTheSamePhotoAgainKeepsItsTicket() {
        var retry = GooglePhotoRetry()
        XCTAssertTrue(retry.show(a))
        let ticket = retry.ticket
        XCTAssertFalse(retry.show(a))
        XCTAssertTrue(retry.isCurrent(ticket))
        // Back to A after B is a new showing: A's old timer no longer lands.
        retry.show(b)
        retry.show(a)
        XCTAssertFalse(retry.isCurrent(ticket))
    }

    func testACancelledLoadChangesNothing() {
        var retry = GooglePhotoRetry()
        retry.show(a)
        let before = retry
        XCTAssertEqual(retry.finished(.retryable, for: retry.ticket, cancelled: true, startedAt: 0, reconnects: 1, connected: true), .none)
        XCTAssertEqual(retry, before)
    }

    func testAReconnectBeforeTheFailureIsRecordedRetriesAtOnce() {
        var retry = GooglePhotoRetry()
        retry.show(a)
        // Started at reconnect 3; the phone came back (4) while the load was failing.
        XCTAssertEqual(retry.finished(.retryable, for: retry.ticket, startedAt: 3, reconnects: 4, connected: true), .retryNow)
        XCTAssertFalse(retry.isWaiting)
    }

    func testAReconnectAfterTheFailureRetriesOnce() {
        var retry = GooglePhotoRetry()
        retry.show(a)
        XCTAssertEqual(retry.finished(.retryable, for: retry.ticket, startedAt: 3, reconnects: 3, connected: false), .none)
        XCTAssertTrue(retry.isWaiting)
        XCTAssertEqual(retry.reconnected(reconnects: 4, connected: true), .retryNow)
        XCTAssertEqual(retry.reconnected(reconnects: 5, connected: true), .none)
    }

    func testStillOnlineRetriesAfterADelayAtMostTwice() {
        var retry = GooglePhotoRetry()
        retry.show(a)
        let effects = (0..<4).map { _ in
            retry.finished(.retryable, for: retry.ticket, startedAt: 0, reconnects: 0, connected: true)
        }
        XCTAssertEqual(effects, [.retryAfterDelay, .retryAfterDelay, .none, .none])
        XCTAssertTrue(retry.isWaiting, "past the cap it still waits for a reconnect")
    }

    func testExhaustedWaitsForAReconnectAndRetriesOnceAfterTheRest() {
        var retry = GooglePhotoRetry()
        retry.show(a)
        XCTAssertEqual(retry.finished(.exhausted, for: retry.ticket, startedAt: 2, reconnects: 2, connected: true), .retryAfterRest)
        XCTAssertTrue(retry.isWaiting)
        XCTAssertEqual(retry.finished(.exhausted, for: retry.ticket, startedAt: 2, reconnects: 2, connected: true), .none,
                       "one timed retry, not one per rest")
        XCTAssertEqual(retry.reconnected(reconnects: 3, connected: true), .retryNow)
    }

    func testExhaustedJustAsThePhoneCameBackRetriesAtOnce() {
        var retry = GooglePhotoRetry()
        retry.show(a)
        XCTAssertEqual(retry.finished(.exhausted, for: retry.ticket, startedAt: 2, reconnects: 3, connected: true), .retryNow)
    }

    func testOnlyARetryableFailureIsRetried() {
        for outcome: GooglePhotoLoader.Outcome in [.uncertain, .gated, .unavailable, .image(UIImage())] {
            var retry = GooglePhotoRetry()
            retry.show(a)
            XCTAssertEqual(retry.finished(outcome, for: retry.ticket, startedAt: 0, reconnects: 1, connected: true), .none)
            XCTAssertFalse(retry.isWaiting)
        }
    }

    func testANewPhotoStartsWithAFreshRetryCap() {
        var retry = GooglePhotoRetry()
        retry.show(a)
        _ = retry.finished(.retryable, for: retry.ticket, startedAt: 0, reconnects: 0, connected: true)
        _ = retry.finished(.retryable, for: retry.ticket, startedAt: 0, reconnects: 0, connected: true)
        retry.show(b)
        XCTAssertEqual(retry.finished(.retryable, for: retry.ticket, startedAt: 0, reconnects: 0, connected: true), .retryAfterDelay)
    }
}
