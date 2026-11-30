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
    private var _places = 0, _downloads = 0, _reserved = 0, _released = 0, _quotaReports = 0, _keyRejections = 0
    private var _reconnects = 0
    private var cache: [URL: UIImage] = [:]
    private var placesAnswers: [Answer] = []
    private var downloadAnswers: [Answer] = []
    var gateOpen = true
    var offline = false
    var clock = Date(timeIntervalSince1970: 1_000_000)
    /// When set, the Places request waits here after `placesEntered` fires.
    var placesHold: TestSignal?
    /// Runs as each image download is sent (a reconnect mid-download).
    var onDownload: (@Sendable () -> Void)?
    /// Fires as a Places request is sent; latches, so a test may swap in a fresh one.
    var placesEntered: TestSignal {
        get { lock.withLock { _placesEntered } }
        set { lock.withLock { _placesEntered = newValue } }
    }
    private var _placesEntered = TestSignal()

    var places: Int { lock.withLock { _places } }
    var downloads: Int { lock.withLock { _downloads } }
    var reserved: Int { lock.withLock { _reserved } }
    var released: Int { lock.withLock { _released } }
    var quotaReports: Int { lock.withLock { _quotaReports } }
    var keyRejections: Int { lock.withLock { _keyRejections } }
    /// The phone came back online.
    func reconnect() { lock.withLock { _reconnects += 1 } }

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
                    // The hold is taken before the test hears the request went out, so the test
                    // may clear it at once without this request missing it.
                    let hold = lock.withLock { placesHold }
                    placesEntered.fire()
                    if let hold { await hold.wait() }
                } else if let hook = lock.withLock({ onDownload }) {
                    hook()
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
            reportQuotaExceeded: { [self] in lock.withLock { _quotaReports += 1 } },
            reportKeyRejected: { [self] in lock.withLock { _keyRejections += 1 } },
            reconnects: { [self] in lock.withLock { _reconnects } },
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

    private func isUncertain(_ outcome: GooglePhotoLoader.Outcome) -> Bool {
        if case .uncertain = outcome { return true }
        return false
    }

    private func waitsForReconnect(_ outcome: GooglePhotoLoader.Outcome) -> Bool {
        if case .retryOnReconnect = outcome { return true }
        return false
    }

    private func photo(_ name: String) -> URL {
        URL(string: "https://places.googleapis.com/v1/places/x/photos/\(name)/media?maxWidthPx=400")!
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

    func testARefusedKeyIsOnePauseAtTheGateForEveryPhoto() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data(), 403), .ok(FakePhotoBackend.uriJSON, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .gated = await fetcher.load(url) else { return XCTFail("expected gated") }
        XCTAssertEqual(backend.keyRejections, 1, "reported once, to the gate")
        // The gate now holds every photo, this one and the next, without the network.
        backend.gateOpen = false
        guard case .gated = await fetcher.load(photo("other")) else { return XCTFail("expected gated") }
        guard case .gated = await fetcher.load(url) else { return XCTFail("expected gated") }
        XCTAssertEqual(backend.places, 1)
        // Not remembered against the photo: once the pause ends, it loads.
        backend.gateOpen = true
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome))
        }
    }

    func testA401IsAKeyRefusalToo() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data(), 401))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .gated = await fetcher.load(url) else { return XCTFail("expected gated") }
        XCTAssertEqual(backend.keyRejections, 1)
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

    func testUsedUpDownloadsWaitForAReconnectThenRetryForFree() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.fail(URLError(.timedOut)), .fail(URLError(.timedOut)), .fail(URLError(.timedOut)),
                                .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 1..<GooglePhotoFetcher.downloadAttempts {
            guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable") }
        }
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(waitsForReconnect(outcome), "used up: waits for the signal to come back")
        }
        // The card reopened, still on the same failing network: nothing is sent.
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(waitsForReconnect(outcome))
        }
        XCTAssertEqual(backend.downloads, GooglePhotoFetcher.downloadAttempts)
        // The signal returns: the kept address is downloaded again, for free.
        backend.reconnect()
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome))
        }
        XCTAssertEqual(backend.places, 1, "never asked Places again")
        XCTAssertEqual(backend.reserved, 1)
    }

    func testUsedUpDownloadsAlsoTryAgainAfterTheCooldown() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data(), 503), .ok(Data(), 503), .ok(Data(), 503), .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 0..<GooglePhotoFetcher.downloadAttempts { _ = await fetcher.load(url) }
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome))
        }
        XCTAssertEqual(backend.places, 1)
    }

    func testAnExpiredAddressIsRefreshedFromPlaces() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data(), 503), .ok(Data(), 403), .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        guard case .retryable = await fetcher.load(url) else { return XCTFail("expected retryable") }
        // Long enough later that a refusal means the address expired.
        backend.advance(GooglePhotoFetcher.minimumAddressAge + 1)
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isUncertain(outcome))
        }
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome))
        }
        XCTAssertEqual(backend.places, 2)
    }

    func testAFreshAddressRefusedIsTheNetworkNotExpiry() async {
        // A network that blocks Google's image server answers 403 at once: buying a new address
        // each time the photo reappears would be refused just the same.
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data(), 403))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 0..<6 { _ = await fetcher.load(url) }
        XCTAssertEqual(backend.places, 1)
        XCTAssertEqual(backend.downloads, GooglePhotoFetcher.downloadAttempts)
    }

    func testAPhotoBuysAtMostTwoAddressesASession() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data(), 503), .ok(Data(), 403), .ok(Data(), 503), .ok(Data(), 403))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 0..<2 {
            _ = await fetcher.load(url)                                  // 503: kept
            backend.advance(GooglePhotoFetcher.minimumAddressAge + 1)
            _ = await fetcher.load(url)                                  // 403, old: expired
        }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.maxPlacesAsks)
        backend.advance(3600)
        backend.reconnect()
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isUncertain(outcome))
        }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.maxPlacesAsks, "reopening buys nothing more")
    }

    func testABlockedImageHostStopsNewPhotosBuyingAddresses() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.fail(URLError(.cannotConnectToHost)))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for index in 0..<GooglePhotoFetcher.hostFailureLimit {
            guard case .retryable = await fetcher.load(photo("p\(index)")) else { return XCTFail("expected retryable") }
        }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.hostFailureLimit)
        // Another photo appears: no address is bought that couldn't be downloaded.
        do {
            let outcome = await fetcher.load(photo("next"))
            XCTAssertTrue(waitsForReconnect(outcome))
        }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.hostFailureLimit)
        // A reconnect lifts it.
        backend.answerDownloads(.ok(FakePhotoBackend.png, 200))
        backend.reconnect()
        do {
            let outcome = await fetcher.load(photo("next"))
            XCTAssertTrue(isImage(outcome))
        }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.hostFailureLimit + 1)
    }

    func testOnePhotosFailuresDoNotPauseTheOthers() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data(), 503), .ok(Data(), 503), .ok(Data(), 503), .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 0..<GooglePhotoFetcher.downloadAttempts { _ = await fetcher.load(url) }
        do {
            let outcome = await fetcher.load(photo("next"))
            XCTAssertTrue(isImage(outcome), "one photo's bad image is no sign the host is blocked")
        }
        XCTAssertEqual(backend.places, 2)
    }

    func testTheHostPauseOutlastsACardsCooldown() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.fail(URLError(.cannotConnectToHost)))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for index in 0..<GooglePhotoFetcher.hostFailureLimit { _ = await fetcher.load(photo("p\(index)")) }
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        do {
            let outcome = await fetcher.load(photo("next"))
            XCTAssertTrue(waitsForReconnect(outcome))
        }
        backend.advance(GooglePhotoFetcher.hostPauseLength)
        _ = await fetcher.load(photo("later"))
        XCTAssertEqual(backend.places, GooglePhotoFetcher.hostFailureLimit + 1, "after the long pause, one photo probes")
        // The probe failed: the host is still blocked, and the next photo buys nothing.
        do {
            let outcome = await fetcher.load(photo("after"))
            XCTAssertTrue(waitsForReconnect(outcome))
        }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.hostFailureLimit + 1)
    }

    /// After a pause, a card's photos don't all buy addresses at once: one probes, the rest wait
    /// for it, and load once it shows the host is back.
    func testAfterAPauseOnePhotoProbesWhileTheOthersWait() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.fail(URLError(.cannotConnectToHost)))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for index in 0..<GooglePhotoFetcher.hostFailureLimit { _ = await fetcher.load(photo("p\(index)")) }
        backend.reconnect()
        backend.answerDownloads(.ok(FakePhotoBackend.png, 200))
        let hold = TestSignal()
        backend.placesHold = hold
        // The pause's own requests fired the last one.
        backend.placesEntered = TestSignal()
        let probeURL = photo("probe")
        let probe = Task { await fetcher.load(probeURL) }
        await backend.placesEntered.wait()
        backend.placesHold = nil
        // While the probe's request is out, the card's other photos ask nothing: they wait.
        let others = (0..<3).map { photo("other\($0)") }
        let waiting = others.map { other in Task { await fetcher.load(other) } }
        while await fetcher.probeWaitCount < others.count { await Task.yield() }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.hostFailureLimit, "only the probe's request is out")
        hold.fire()
        let probed = await probe.value
        XCTAssertTrue(isImage(probed))
        // The host is back: the others go ahead.
        for task in waiting {
            let outcome = await task.value
            XCTAssertTrue(isImage(outcome))
        }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.hostFailureLimit + 1 + others.count)
    }

    /// A photo that waited on the probe across a reconnect counts from after it: the pause its
    /// failed download leaves is this network's, so the next waiter doesn't buy another address.
    func testAWaiterAcrossAReconnectLeavesAPauseThatHolds() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.fail(URLError(.cannotConnectToHost)))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for index in 0..<GooglePhotoFetcher.hostFailureLimit { _ = await fetcher.load(photo("p\(index)")) }
        backend.reconnect()
        let hold = TestSignal()
        backend.placesHold = hold
        backend.placesEntered = TestSignal()
        let probeURL = photo("probe")
        let probe = Task { await fetcher.load(probeURL) }
        await backend.placesEntered.wait()
        backend.placesHold = nil
        let waiterURLs = (0..<2).map { photo("waiter\($0)") }
        let waiting = waiterURLs.map { waiter in Task { await fetcher.load(waiter) } }
        while await fetcher.probeWaitCount < 2 { await Task.yield() }
        // The network changes while they wait.
        backend.reconnect()
        hold.fire()
        _ = await probe.value
        for task in waiting { _ = await task.value }
        // The probe's pause predates the reconnect and ends; the first waiter probes the new
        // network, fails, and its pause stops the last one.
        XCTAssertEqual(backend.places, GooglePhotoFetcher.hostFailureLimit + 2)
    }

    /// A caller that stops waiting leaves its load running: asking again joins it, one request.
    func testAskingAgainAfterCancellingJoinsTheLoad() async {
        let backend = FakePhotoBackend()
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        let hold = TestSignal()
        backend.placesHold = hold
        backend.placesEntered = TestSignal()
        let photoURL = url
        let first = Task { await fetcher.load(photoURL) }
        await backend.placesEntered.wait()
        first.cancel()
        _ = await first.value
        let again = Task { await fetcher.load(photoURL) }
        for _ in 0..<50 { await Task.yield() }
        hold.fire()
        let outcome = await again.value
        XCTAssertTrue(isImage(outcome))
        XCTAssertEqual(backend.places, 1)
    }

    /// A card closed while its photos waited on the probe: they buy nothing once the probe ends.
    func testAPhotoNobodyWaitsForAnyMoreBuysNothing() async {
        let backend = FakePhotoBackend()
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        let hold = TestSignal()
        backend.placesHold = hold
        backend.placesEntered = TestSignal()
        let probeURL = photo("probe"), leftURL = photo("left")
        let probe = Task { await fetcher.load(probeURL) }
        await backend.placesEntered.wait()
        backend.placesHold = nil
        let left = Task { await fetcher.load(leftURL) }
        while await fetcher.probeWaitCount < 1 { await Task.yield() }
        left.cancel()
        _ = await left.value
        while await fetcher.hasSubscribers(leftURL) { await Task.yield() }
        hold.fire()
        _ = await probe.value
        // Let the queued load wake and see nobody wants it.
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(backend.places, 1, "only the probe's request")
    }

    /// A 200 that isn't an image (a captive portal's page) is the host still unreachable: it
    /// doesn't mark the host as answering, and the photo isn't refused for good.
    func testA200ThatIsNoImageIsAFailedDownload() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data("<html>login</html>".utf8), 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for index in 0..<GooglePhotoFetcher.hostFailureLimit { _ = await fetcher.load(photo("p\(index)")) }
        // Three photos failed that way: the host pause holds, the next photo buys nothing.
        let outcome = await fetcher.load(photo("next"))
        XCTAssertTrue(waitsForReconnect(outcome))
        XCTAssertEqual(backend.places, GooglePhotoFetcher.hostFailureLimit)
        // And none was written off: a working download later still loads the first.
        backend.reconnect()
        backend.answerDownloads(.ok(FakePhotoBackend.png, 200))
        let first = await fetcher.load(photo("p0"))
        XCTAssertTrue(isImage(first))
    }

    /// At launch nothing says the host answers: a card's photos opened together on a network that
    /// blocks it buy `hostFailureLimit` addresses between them, not one each.
    func testAColdBatchOnABlockedHostSpendsOnlyTheLimit() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.fail(URLError(.cannotConnectToHost)))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        let urls = (0..<10).map { photo("cold\($0)") }
        let tasks = urls.map { url in Task { await fetcher.load(url) } }
        for task in tasks { _ = await task.value }
        XCTAssertEqual(backend.places, GooglePhotoFetcher.hostFailureLimit)
    }

    /// Once a download has worked on this network, photos ask at once, side by side.
    func testOnceTheHostAnswersPhotosDoNotQueue() async {
        let backend = FakePhotoBackend()
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        _ = await fetcher.load(photo("first"))
        let hold = TestSignal()
        backend.placesHold = hold
        backend.placesEntered = TestSignal()
        let a = photo("a"), b = photo("b")
        let first = Task { await fetcher.load(a) }
        await backend.placesEntered.wait()
        backend.placesEntered = TestSignal()
        let second = Task { await fetcher.load(b) }
        await backend.placesEntered.wait()
        hold.fire()
        let (one, two) = (await first.value, await second.value)
        XCTAssertTrue(isImage(one))
        XCTAssertTrue(isImage(two))
    }

    /// A photo that has used up its asks never becomes the probe, so it can't hold the others up.
    func testAPhotoOutOfAsksIsNeverTheProbe() async {
        let backend = FakePhotoBackend()
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        // Two asks whose answers time out (maybe billed): the photo is out of asks.
        backend.answerPlaces(.fail(URLError(.timedOut)))
        _ = await fetcher.load(url)
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        _ = await fetcher.load(url)
        backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isUncertain(outcome))
        }
        backend.answerPlaces(.ok(FakePhotoBackend.uriJSON, 200))
        let other = await fetcher.load(photo("other"))
        XCTAssertTrue(isImage(other), "nothing is left waiting on the exhausted photo")
    }

    /// A rest says how long it has left, so the card's late retry comes after it, not before.
    func testAHostPauseSaysWhenItEnds() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.fail(URLError(.cannotConnectToHost)))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for index in 0..<GooglePhotoFetcher.hostFailureLimit { _ = await fetcher.load(photo("p\(index)")) }
        backend.advance(600)
        let outcome = await fetcher.load(photo("next"))
        guard case .retryOnReconnect(let after) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(after, GooglePhotoFetcher.hostPauseLength - 600, accuracy: 1)
    }

    func testDownloadsHaveAShortTimeout() async {
        let backend = FakePhotoBackend()
        let timeouts = Box<[TimeInterval]>([])
        let fetcher = GooglePhotoFetcher({
            var deps = backend.dependencies
            let send = deps.send
            deps.send = { request in
                timeouts.update { $0.append(request.timeoutInterval) }
                return try await send(request)
            }
            return deps
        }())
        _ = await fetcher.load(url)
        XCTAssertEqual(timeouts.value, [GooglePhotoFetcher.placesTimeout, GooglePhotoFetcher.downloadTimeout])
    }

    func testAReconnectDuringTheLastFailingDownloadIsNotMissed() async {
        let backend = FakePhotoBackend()
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        backend.answerDownloads(.ok(Data(), 503))
        for _ in 1..<GooglePhotoFetcher.downloadAttempts { _ = await fetcher.load(url) }
        // The last attempt fails while the phone reconnects.
        backend.answerDownloads(.ok(Data(), 503), .ok(FakePhotoBackend.png, 200))
        backend.onDownload = { [backend] in backend.reconnect() }
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(waitsForReconnect(outcome))
        }
        backend.onDownload = nil
        // The view retries at once (the reconnect came after the load started): the rest it was
        // given ended at that reconnect, so the free download goes ahead.
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome))
        }
    }

    /// A server error isn't billed: it rests the photo, but doesn't use up its asks.
    func testServerErrorsDoNotUseUpAPhotosAsks() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data(), 503), .ok(Data(), 500), .ok(FakePhotoBackend.uriJSON, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 0..<2 {
            _ = await fetcher.load(url)
            backend.advance(GooglePhotoFetcher.placesCooldown + 1)
        }
        let outcome = await fetcher.load(url)
        XCTAssertTrue(isImage(outcome))
        XCTAssertEqual(backend.places, 3)
    }

    func testQuotaAndKeyRefusalsAreNotBilledAsks() async {
        let backend = FakePhotoBackend()
        backend.answerPlaces(.ok(Data(), 429), .ok(Data(), 401), .ok(Data(), 403), .ok(FakePhotoBackend.uriJSON, 200))
        backend.answerDownloads(.ok(Data(), 503), .ok(Data(), 403), .ok(FakePhotoBackend.png, 200))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        for _ in 0..<3 { _ = await fetcher.load(url) }
        XCTAssertEqual(backend.released, 3, "refusals give their budget slots back")
        // One real address, which then expires: the photo may still buy its second.
        _ = await fetcher.load(url)
        backend.advance(GooglePhotoFetcher.minimumAddressAge + 1)
        _ = await fetcher.load(url)
        backend.answerPlaces(.ok(FakePhotoBackend.uriJSON, 200))
        do {
            let outcome = await fetcher.load(url)
            XCTAssertTrue(isImage(outcome))
        }
    }

    func testADownloadThatWorksClearsTheHostCount() async {
        let backend = FakePhotoBackend()
        backend.answerDownloads(.ok(Data(), 503), .ok(Data(), 503), .ok(FakePhotoBackend.png, 200), .ok(Data(), 503))
        let fetcher = GooglePhotoFetcher(backend.dependencies)
        _ = await fetcher.load(photo("a"))
        _ = await fetcher.load(photo("b"))
        _ = await fetcher.load(photo("a"))      // works
        _ = await fetcher.load(photo("c"))      // one failure since: no pause
        guard case .retryable = await fetcher.load(photo("d")) else { return XCTFail("expected an ordinary failure") }
        XCTAssertEqual(backend.places, 4)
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

    func testAHostThatWontAnswerWaitsForAReconnectOnly() {
        var retry = GooglePhotoRetry()
        retry.show(a)
        // No quick timer (it would fail the same way): a try once the fetcher's rest is over (by
        // its own count of what's left: a host pause's half hour, not a card's two minutes), for
        // a phone whose path never drops; a few at most, then only a reconnect.
        let pause = GooglePhotoFetcher.hostPauseLength
        XCTAssertEqual(retry.finished(.retryOnReconnect(after: pause), for: retry.ticket, startedAt: 0, reconnects: 0, connected: true),
                       .retryLater(seconds: pause + GooglePhotoRetry.lateMargin))
        XCTAssertTrue(retry.isWaiting)
        for _ in 1..<GooglePhotoRetry.lateRetryCap {
            XCTAssertEqual(retry.finished(.retryOnReconnect(after: 10), for: retry.ticket, startedAt: 0, reconnects: 0, connected: true),
                           .retryLater(seconds: 10 + GooglePhotoRetry.lateMargin))
        }
        XCTAssertEqual(retry.finished(.retryOnReconnect(after: 10), for: retry.ticket, startedAt: 0, reconnects: 0, connected: true), .none)
        XCTAssertTrue(retry.isWaiting)
        XCTAssertEqual(retry.reconnected(reconnects: 1, connected: true), .retryNow)
        // A reconnect during the load counts too.
        retry.show(b)
        XCTAssertEqual(retry.finished(.retryOnReconnect(after: 120), for: retry.ticket, startedAt: 2, reconnects: 3, connected: true), .retryNow)
    }

    func testATimerSetBeforeAReconnectDoesNotFireEarly() {
        var retry = GooglePhotoRetry()
        retry.show(a)
        XCTAssertEqual(retry.finished(.retryable, for: retry.ticket, startedAt: 0, reconnects: 0, connected: true), .retryAfterDelay)
        let first = retry.timer
        // The phone reconnects before the timer goes off: retried now, and fails again.
        XCTAssertEqual(retry.reconnected(reconnects: 1, connected: true), .retryNow)
        XCTAssertEqual(retry.finished(.retryable, for: retry.ticket, startedAt: 1, reconnects: 1, connected: true), .retryAfterDelay)
        let second = retry.timer
        XCTAssertFalse(retry.timerFires(first), "the first timer would fire early on the new failure's clock")
        XCTAssertTrue(retry.timerFires(second))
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

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value
    init(_ value: Value) { _value = value }
    var value: Value { lock.withLock { _value } }
    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&_value) } }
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
