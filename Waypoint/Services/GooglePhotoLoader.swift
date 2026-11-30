import UIKit

/// Fetches a Google Places photo once, however many views want it. Photos are billed per
/// request: the gallery and the menu detector used to download the same ten photos side by side.
enum GooglePhotoLoader {
    /// Posted (main thread) after a photo comes off the network, with its URL as the object, so
    /// cache-only readers such as `MenuPhotoDetector` can look again.
    static let didLoad = Notification.Name("GooglePhotoLoaderDidLoad")

    /// The photo from the cache, or nil if it isn't there. Costs nothing.
    ///
    /// A copy at a larger width serves a smaller request too: a photo opened full screen
    /// doesn't have to be bought again for its thumbnail.
    static func cached(_ url: URL) async -> UIImage? {
        await GooglePhotoFetcher.cached(url) { await PhotoCache.shared.image(for: $0) }
    }

    /// How a load ended, so a view knows whether asking again could cost a billed request.
    enum Outcome: Sendable {
        case image(UIImage)
        /// Nothing billed went unanswered: the Places request never left the phone (offline, no
        /// DNS), or Places answered and only the free image download failed. Worth another try
        /// once the phone is back online; a retry after Places answered fetches only the image.
        case retryable
        /// The Places request went out and no clear answer came back (timed out, dropped mid-way,
        /// a server error), or the image's downloads are used up for now: it may have been
        /// billed, so it isn't tried again on its own, and rests (`placesCooldown`) before a
        /// reopened card may ask again.
        case uncertain
        /// Nothing billed is owed, but the image host isn't answering: this photo's downloads are
        /// used up, or several photos in a row failed to download (a network that blocks Google's
        /// image server). Tried again, for free, once the phone reconnects; no timer asks sooner,
        /// and no new photo buys an address it couldn't download meanwhile. `after`: seconds
        /// until the rest ends without a reconnect, when one more try may go ahead.
        case retryOnReconnect(after: TimeInterval)
        /// The spend gate said no (the day's photo budget, a 429 or refused-key pause, a debug or test run).
        /// Not remembered: the next load asks the gate again, which answers without the network.
        case gated
        /// Google's final word (400, 404, an answer or image that can't be read): remembered for
        /// this URL for the session, so reopening the card doesn't buy the same refusal again.
        case unavailable
    }

    /// The photo, from the cache or the network, saying why there is none.
    static func load(_ url: URL) async -> Outcome {
        await GooglePhotoFetcher.shared.load(url)
    }
}

/// The two stages of a Places photo: the billed Places request (`skipHttpRedirect`, answered with
/// the image's `photoUri`), then the free image download. Kept apart so a dropped image download
/// is retried without asking Places again. One load per URL at a time; later callers join it.
actor GooglePhotoFetcher {
    struct Dependencies: Sendable {
        var send: @Sendable (URLRequest) async throws -> (Data, URLResponse)
        /// Takes one photo request's slot from `GoogleCallGate`; throws when it may not go.
        var reserve: @Sendable () throws -> GoogleCallGate.Reservation?
        /// Gives the slot back: the request never left the phone.
        var release: @Sendable (GoogleCallGate.Reservation?) -> Void
        /// The phone has no network path: the request would fail, so no budget is spent on it.
        var isOffline: @Sendable () -> Bool
        var reportQuotaExceeded: @Sendable () -> Void
        /// Places refused the key (401/403): one pause for every photo, held by the gate.
        var reportKeyRejected: @Sendable () -> Void
        /// How many times the phone has come back online (`NetworkMonitor.reconnectCount`).
        var reconnects: @Sendable () -> Int
        var cachedImage: @Sendable (URL) async -> UIImage?
        var generation: @Sendable () async -> Int
        var store: @Sendable (Data, UIImage, URL, Int) async -> UIImage
        var didLoad: @Sendable (URL) async -> Void
        var now: @Sendable () -> Date = { Date() }

        static let live = Dependencies(
            send: { try await URLSession.shared.data(for: $0) },
            reserve: { try GoogleCallGate.reserve(.photo) },
            release: { $0.map(GoogleCallGate.release) },
            isOffline: { NetworkMonitor.isOffline },
            reportQuotaExceeded: { GoogleCallGate.reportQuotaExceeded(.places) },
            reportKeyRejected: { GoogleCallGate.reportKeyRejected(.places) },
            reconnects: { NetworkMonitor.reconnectCount },
            cachedImage: { await PhotoCache.shared.image(for: $0) },
            generation: { await PhotoCache.shared.generation },
            store: { await PhotoCache.shared.store($0, image: $1, for: $2, startedAt: $3) },
            didLoad: { url in
                await MainActor.run { NotificationCenter.default.post(name: GooglePhotoLoader.didLoad, object: url) }
            })
    }

    static let shared = GooglePhotoFetcher(.live)

    /// How long a photo whose Places request may have been billed, or that Places answered with
    /// a server error, rests before it may be asked for again, however often its card reopens.
    static let placesCooldown: TimeInterval = 120
    /// Image downloads tried for one `photoUri` before the photo rests (`placesCooldown`). The
    /// address is kept: only a sign that it expired (403, 404, 410) sends the next try to Places.
    static let downloadAttempts = 3
    /// How long the Places request may take.
    static let placesTimeout: TimeInterval = 15
    /// How long an image download may take: past it, a network dropping the host's packets is
    /// known as failing in seconds rather than the system's minute.
    static let downloadTimeout: TimeInterval = 15
    /// Billed Places requests for one photo in a session: the first, and one fresh address if
    /// the first expired. Past it the photo shows as unavailable until the app starts again.
    static let maxPlacesAsks = 2
    /// An image address younger than this that answers 403, 404 or 410 hasn't expired: the
    /// network or the image host is refusing it, and a fresh one from Places would be refused too.
    static let minimumAddressAge: TimeInterval = 600
    /// Different photos whose downloads failed, with none working since, that pause asking
    /// Places for new photos' addresses (`hostPause`).
    static let hostFailureLimit = 3
    /// How long that pause lasts unless the phone reconnects first: long, since the network
    /// that blocks the image host is usually the one the phone stays on.
    static let hostPauseLength: TimeInterval = 1800

    /// A pause that ends at `until`, or sooner when the phone reconnects.
    private struct Rest {
        let until: Date
        let reconnects: Int
    }

    private let deps: Dependencies
    private var running: [URL: Task<GooglePhotoLoader.Outcome, Never>] = [:]
    /// Image addresses Places already handed over, and when, kept until the image is in or
    /// they expire.
    private var photoURIs: [URL: (uri: URL, at: Date)] = [:]
    private var downloadFailures: [URL: Int] = [:]
    /// Billed (or possibly billed) Places requests per photo this session (`maxPlacesAsks`).
    private var placesAsks: [URL: Int] = [:]
    /// Google's definitive refusals (400, 404, an answer or image that can't be read), by URL.
    private var refused: Set<URL> = []
    /// Photos whose Places request rests until then: an ambiguous or failing answer.
    private var restingUntil: [URL: Date] = [:]
    /// Photos whose free downloads are used up: tried again after a reconnect or the cooldown.
    private var downloadRest: [URL: Rest] = [:]
    /// Photos whose downloads failed since one last worked (`hostFailureLimit`).
    private var hostFailures: Set<URL> = []
    /// The image host looks blocked: no new address is bought until this ends.
    private var hostPause: Rest?
    /// While the image host isn't known to answer (`hostAnswered`), the one photo let through
    /// to buy an address and try it; the rest wait on it (`probeWaiters`) rather than each
    /// buying an address the host may refuse.
    private var hostProbe: URL?
    /// Photos waiting on `hostProbe`'s outcome.
    private var probeWaiters: [CheckedContinuation<Void, Never>] = []
    /// `reconnects` when a download last worked: the host answers on this network. Nil at
    /// launch, after a pause, and (by the count moving on) after any reconnect.
    private var hostAnswered: Int?
    /// A host pause has been set and the probe after it isn't chosen yet: that probe failing to
    /// download pauses again at once.
    private var probeAfterPause = false
    /// The current probe is one after a pause (`probeAfterPause`).
    private var strictProbe = false

    init(_ deps: Dependencies) { self.deps = deps }

    nonisolated static func cached(_ url: URL, in lookup: (URL) async -> UIImage?) async -> UIImage? {
        for candidate in [url] + GooglePhotoLoader.largerVariants(of: url) {
            if let image = await lookup(candidate) { return image }
        }
        return nil
    }

    /// Joins the load already running for `url`, else starts one. A caller that is cancelled
    /// stops caring; the load carries on for whoever asks next, and is not counted a failure.
    func load(_ url: URL) async -> GooglePhotoLoader.Outcome {
        subscribers[url, default: 0] += 1
        // A caller that stops caring (its card closed) no longer counts: a load still queued
        // behind the probe then buys nothing for nobody (`hasSubscribers`).
        defer { subscribers[url, default: 1] -= 1; if subscribers[url] == 0 { subscribers[url] = nil } }
        if let task = running[url] { return await waitCancellably(task) }
        // The load clears its own entry when it ends, not the caller: a caller that stops
        // waiting leaves it running, and one asking again joins it rather than buying another.
        let task = Task { await self.fetch(url) }
        running[url] = task
        Task { _ = await task.value; self.finished(url, task) }
        return await waitCancellably(task)
    }

    private func finished(_ url: URL, _ task: Task<GooglePhotoLoader.Outcome, Never>) {
        if running[url] == task { running[url] = nil }
    }

    /// Callers still waiting on each URL's load.
    private var subscribers: [URL: Int] = [:]

    /// The load's outcome, or `.retryable` as soon as this caller is cancelled (the load carries
    /// on for anyone else still waiting).
    private func waitCancellably(_ task: Task<GooglePhotoLoader.Outcome, Never>) async -> GooglePhotoLoader.Outcome {
        let answer = OnceAnswer()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.install(continuation)
                Task { answer.give(await task.value) }
            }
        } onCancel: {
            answer.give(.retryable)
        }
    }

    /// Whether anyone still waits on `url` (tests).
    func hasSubscribers(_ url: URL) -> Bool { (subscribers[url] ?? 0) > 0 }

    private func fetch(_ url: URL) async -> GooglePhotoLoader.Outcome {
        if let image = await Self.cached(url, in: deps.cachedImage) { return .image(image) }
        if refused.contains(url) { return .unavailable }
        // Taken before the download, so a photo fetched across a Clear Cache is shown but not
        // stored: the clear would otherwise be undone by requests already on the way.
        let generation = await deps.generation()
        // A reconnect after this is one this load didn't see: a rest it leaves ends at it.
        var reconnects = deps.reconnects()
        let imageURL: URL
        if let known = photoURIs[url] {
            // Only the free download is left: it waits out its rest, or a reconnect.
            if let left = resting(&downloadRest[url]) { return .retryOnReconnect(after: left) }
            imageURL = known.uri
        } else {
            if let until = restingUntil[url], deps.now() < until { return .uncertain }
            restingUntil[url] = nil
            // Its first address and one fresh one: past that, reopening buys nothing more.
            // (Checked before it may become the probe: a photo that can't ask isn't one.)
            guard placesAsks[url, default: 0] < Self.maxPlacesAsks else { return .uncertain }
            // An address the image host would refuse is a request paid for nothing.
            while true {
                if let left = resting(&hostPause) { return .retryOnReconnect(after: left) }
                if hostAnswered == deps.reconnects() { break }
                // Not known to answer here: one photo at a time buys an address and tries it,
                // so a network that blocks the host costs `hostFailureLimit` requests, not a card.
                guard let probe = hostProbe else {
                    hostProbe = url
                    strictProbe = probeAfterPause
                    if probeAfterPause { hostFailures = [] }
                    probeAfterPause = false
                    break
                }
                if probe == url { break }
                await withCheckedContinuation { probeWaiters.append($0) }
            }
            // Counted from here: a reconnect while it waited on the probe is one it has seen, so
            // a pause it leaves is this network's, not ended at once by that reconnect.
            reconnects = deps.reconnects()
            // Everyone who wanted it left while it waited (the card closed): nothing is bought.
            guard hasSubscribers(url) else {
                if hostProbe == url { endProbe() }
                return .retryable
            }
            switch await askPlaces(url) {
            case .success(let uri): imageURL = uri
            case .failure(let stop):
                // Places said nothing about the host: the next photo probes it instead.
                if hostProbe == url {
                    if strictProbe { probeAfterPause = true }
                    endProbe()
                }
                return stop.outcome
            }
            photoURIs[url] = (imageURL, deps.now())
            downloadFailures[url] = 0
        }
        return await download(imageURL, for: url, generation: generation, reconnects: reconnects)
    }

    /// The seconds left of `rest`, while it holds: not past its time, and no reconnect since.
    /// One that has ended is cleared (nil).
    private func resting(_ rest: inout Rest?) -> TimeInterval? {
        guard let current = rest else { return nil }
        let left = current.until.timeIntervalSince(deps.now())
        if left > 0, deps.reconnects() == current.reconnects { return left }
        rest = nil
        return nil
    }

    /// Photos waiting on the probe (tests).
    var probeWaitCount: Int { probeWaiters.count }

    /// The probe is over: the photos waiting on it look again (one may be the next probe).
    private func endProbe() {
        hostProbe = nil
        strictProbe = false
        let waiting = probeWaiters
        probeWaiters = []
        waiting.forEach { $0.resume() }
    }

    /// A rest that ends after `length`, or at the first reconnect after `reconnects`.
    private func rest(for length: TimeInterval, reconnects: Int) -> Rest {
        Rest(until: deps.now().addingTimeInterval(length), reconnects: reconnects)
    }

    private struct Stop: Error { let outcome: GooglePhotoLoader.Outcome }

    private func rest(_ url: URL) {
        restingUntil[url] = deps.now().addingTimeInterval(Self.placesCooldown)
    }

    /// The billed stage: Places' answer is the image's address.
    private func askPlaces(_ url: URL) async -> Result<URL, Stop> {
        // Offline, the request would never leave: retried once back, with nothing spent.
        if deps.isOffline() { return .failure(Stop(outcome: .retryable)) }
        let slot: GoogleCallGate.Reservation?
        do { slot = try deps.reserve() } catch { return .failure(Stop(outcome: .gated)) }
        var request = URLRequest(url: Self.withoutRedirect(url))
        // Places answers in well under a second; past this the photo rests instead of holding a
        // tile grey for the system's minute.
        request.timeoutInterval = Self.placesTimeout
        GoogleAPIRequest.authorize(&request)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await deps.send(request)
        } catch {
            if Self.neverSent(error) {
                deps.release(slot)
                return .failure(Stop(outcome: .retryable))
            }
            // It may have been billed: kept spent, counted, and not asked again for a while.
            placesAsks[url, default: 0] += 1
            rest(url)
            return .failure(Stop(outcome: .uncertain))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        // Every answer but a quota or key refusal or a server error (which Google doesn't bill)
        // counts against the photo's asks for the session. A server error rests the photo
        // (`placesCooldown`) instead.
        if !GoogleCallGate.isQuotaError(status: status), !GoogleCallGate.isKeyError(status: status),
           !(500..<600).contains(status) {
            placesAsks[url, default: 0] += 1
        }
        switch status {
        case 200..<300:
            guard let uri = Self.photoURI(in: data) else {
                refused.insert(url)
                return .failure(Stop(outcome: .unavailable))
            }
            return .success(uri)
        case 400, 404:
            // This photo doesn't exist or can't be asked for: Google's last word on it.
            refused.insert(url)
            return .failure(Stop(outcome: .unavailable))
        case _ where GoogleCallGate.isQuotaError(status: status):
            // The gate holds the pause, for every photo at once. Not billed: the slot goes back.
            deps.release(slot)
            deps.reportQuotaExceeded()
            return .failure(Stop(outcome: .gated))
        case _ where GoogleCallGate.isKeyError(status: status):
            // The key or its restrictions: about every photo rather than this one, and fixed
            // without the app knowing. One pause at the gate, for every photo at once. Not
            // billed: the slot goes back, so an outage doesn't use up the day's photos.
            deps.release(slot)
            deps.reportKeyRejected()
            return .failure(Stop(outcome: .gated))
        default:
            // A server error: not Google's last word on this photo, but not to hammer either.
            rest(url)
            return .failure(Stop(outcome: .uncertain))
        }
    }

    /// The free stage, on the address Places gave. A failure keeps the address and tries again
    /// (up to `downloadAttempts`) without asking Places; only signs of expiry drop it.
    private func download(_ imageURL: URL, for url: URL, generation: Int, reconnects: Int) async -> GooglePhotoLoader.Outcome {
        let data: Data, response: URLResponse
        do {
            var request = URLRequest(url: imageURL)
            request.timeoutInterval = Self.downloadTimeout
            (data, response) = try await deps.send(request)
        } catch {
            return downloadFailed(url, reconnects: reconnects)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        switch status {
        case 200..<300:
            break
        case 403, 404, 410:
            // A fresh address refused this soon is the network or the host saying no, not
            // expiry: buying another would be refused the same way.
            if let known = photoURIs[url], deps.now().timeIntervalSince(known.at) < Self.minimumAddressAge {
                return downloadFailed(url, reconnects: reconnects)
            }
            // The address expired: the next try asks Places for a fresh one (`maxPlacesAsks`).
            // The host did answer, though not with the image: no verdict, the next photo probes.
            photoURIs[url] = nil
            downloadFailures[url] = nil
            if hostProbe == url { endProbe() }
            return .uncertain
        default:
            return downloadFailed(url, reconnects: reconnects)
        }
        // Decoded before anything counts as the host answering: a captive portal's 200 with a
        // web page is the host still unreachable, not a working download.
        guard let image = UIImage(data: data) else {
            return downloadFailed(url, reconnects: reconnects)
        }
        photoURIs[url] = nil
        downloadFailures[url] = nil
        downloadRest[url] = nil
        hostFailures = []
        hostPause = nil
        probeAfterPause = false
        hostAnswered = reconnects
        // Ends the probe only if it's this photo's, or the host is known to answer on the network
        // now: a download begun before a reconnect says nothing about the new network.
        if hostProbe == url || reconnects == deps.reconnects() { endProbe() }
        // The decoded copy the cache produces: the raw `UIImage(data:)` would defer the bitmap
        // decode to the main thread at draw time.
        let ready = await deps.store(data, image, url, generation)
        await deps.didLoad(url)
        return .image(ready)
    }

    private func downloadFailed(_ url: URL, reconnects: Int) -> GooglePhotoLoader.Outcome {
        let failures = (downloadFailures[url] ?? 0) + 1
        downloadFailures[url] = failures
        hostFailures.insert(url)
        // Several photos' downloads failing, none working: the host is unreachable from here,
        // so new photos stop buying addresses until a reconnect (or a long while). The photo let
        // through after a pause failing is the host still blocked: paused again.
        if (hostProbe == url && strictProbe) || (hostFailures.count >= Self.hostFailureLimit && hostPause == nil) {
            probeAfterPause = true
            hostAnswered = nil
            hostPause = rest(for: Self.hostPauseLength, reconnects: reconnects)
        }
        // Its address is bought: the next photo may probe (or, paused, every waiter stops).
        if hostProbe == url { endProbe() }
        guard failures >= Self.downloadAttempts else { return .retryable }
        // Used up for now. The address is kept, so the next try (after a reconnect, or the
        // cooldown) is a free download, never another Places request.
        downloadFailures[url] = 0
        downloadRest[url] = rest(for: Self.placesCooldown, reconnects: reconnects)
        return .retryOnReconnect(after: Self.placesCooldown)
    }

    /// The media URL asking for JSON (`photoUri`) instead of a redirect to the image.
    nonisolated static func withoutRedirect(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.queryItems = (components.queryItems ?? []).filter { $0.name != "skipHttpRedirect" }
            + [URLQueryItem(name: "skipHttpRedirect", value: "true")]
        return components.url ?? url
    }

    nonisolated static func photoURI(in data: Data) -> URL? {
        struct Answer: Decodable { let photoUri: String? }
        return (try? JSONDecoder().decode(Answer.self, from: data))?.photoUri.flatMap(URL.init(string:))
    }

    /// Errors that mean the request never left the phone, so nothing was billed.
    nonisolated static func neverSent(_ error: any Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive,
             .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
             .secureConnectionFailed, .appTransportSecurityRequiresSecureConnection:
            return true
        default:
            return false
        }
    }
}

extension GooglePhotoLoader {
    /// The same photo at the bucket widths above this one (see `GooglePlacesService.photoWidth`).
    static func largerVariants(of url: URL) -> [URL] {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let width = components.queryItems?.first(where: { $0.name == "maxWidthPx" })?.value.flatMap(Int.init)
        else { return [] }
        return GooglePlacesService.photoWidths.filter { $0 > width }.compactMap { larger in
            components.queryItems = components.queryItems?.map {
                $0.name == "maxWidthPx" ? URLQueryItem(name: "maxWidthPx", value: String(larger)) : $0
            }
            return components.url
        }
    }
}

/// A continuation answered once, by whichever comes first: the load or the caller's cancellation
/// (which may come before the continuation is installed).
private final class OnceAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<GooglePhotoLoader.Outcome, Never>?
    private var early: GooglePhotoLoader.Outcome?
    private var done = false

    func install(_ continuation: CheckedContinuation<GooglePhotoLoader.Outcome, Never>) {
        let ready = lock.withLock { () -> GooglePhotoLoader.Outcome? in
            if let early { done = true; return early }
            self.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(returning: ready) }
    }

    func give(_ outcome: GooglePhotoLoader.Outcome) {
        let waiting = lock.withLock { () -> CheckedContinuation<GooglePhotoLoader.Outcome, Never>? in
            guard !done else { return nil }
            guard let continuation else { early = early ?? outcome; return nil }
            done = true
            self.continuation = nil
            return continuation
        }
        waiting?.resume(returning: outcome)
    }
}
