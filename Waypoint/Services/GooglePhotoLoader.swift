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
        /// The image downloads on the address Places gave are used up for now. The address is
        /// kept: the next try is free, after the rest (`placesCooldown`) or a reconnect.
        case exhausted
        /// The spend gate said no (the day's photo budget, a 429 pause, a debug or test run).
        /// Not remembered: the next load asks the gate again, which answers without the network.
        case gated
        /// Google's final word (400, 404, an answer that can't be read twice over): remembered for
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
        /// Times the phone has come back online (`NetworkMonitor.reconnectCount`).
        var reconnects: @Sendable () -> Int = { NetworkMonitor.reconnectCount }
        var reportQuotaExceeded: @Sendable () -> Void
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
    /// How long the image download may take: a CDN that hangs fails, and is retried, sooner
    /// than the system's minute.
    static let downloadTimeout: TimeInterval = 20
    /// Fresh addresses bought from Places for one photo whose old one expired, and unreadable
    /// answers tolerated, before the photo counts as refused for the session.
    static let paidRefreshes = 2
    static let unreadableAnswers = 2

    private let deps: Dependencies
    private var running: [URL: Task<GooglePhotoLoader.Outcome, Never>] = [:]
    /// Image addresses Places already handed over, kept until the image is in or they expire.
    private var photoURIs: [URL: URL] = [:]
    private var downloadFailures: [URL: Int] = [:]
    /// Google's definitive refusals (400, 404, an answer that keeps being unreadable, an address
    /// that keeps expiring), by URL.
    private var refused: Set<URL> = []
    /// Photos resting until then: an ambiguous or failing Places answer, an expired address.
    /// A reconnect doesn't end these: it would re-buy what may be billed.
    private var restingUntil: [URL: Date] = [:]
    /// Photos whose free downloads are used up: until then, or until the phone comes back
    /// online after (the reconnect count then), as the next try costs nothing.
    private var exhaustedUntil: [URL: (until: Date, reconnects: Int)] = [:]
    /// Places refused the key itself (401, 403): every photo waits, not just this one.
    private var placesPausedUntil: Date?
    private var refreshes: [URL: Int] = [:]
    private var unreadable: [URL: Int] = [:]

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
        if let task = running[url] { return await task.value }
        let task = Task { await self.fetch(url) }
        running[url] = task
        let outcome = await task.value
        running[url] = nil
        return outcome
    }

    private func fetch(_ url: URL) async -> GooglePhotoLoader.Outcome {
        if let image = await Self.cached(url, in: deps.cachedImage) { return .image(image) }
        if refused.contains(url) { return .unavailable }
        if let until = restingUntil[url], deps.now() < until { return .uncertain }
        restingUntil[url] = nil
        if let held = exhaustedUntil[url], deps.now() < held.until, deps.reconnects() <= held.reconnects { return .exhausted }
        exhaustedUntil[url] = nil
        // Taken before the download, so a photo fetched across a Clear Cache is shown but not
        // stored: the clear would otherwise be undone by requests already on the way.
        let generation = await deps.generation()
        let imageURL: URL
        var fresh = false
        if let known = photoURIs[url] {
            imageURL = known
        } else {
            fresh = true
            switch await askPlaces(url) {
            case .success(let uri): imageURL = uri
            case .failure(let stop): return stop.outcome
            }
            photoURIs[url] = imageURL
            downloadFailures[url] = 0
        }
        return await download(imageURL, for: url, generation: generation, fresh: fresh)
    }


    private struct Stop: Error { let outcome: GooglePhotoLoader.Outcome }

    private func rest(_ url: URL) {
        restingUntil[url] = deps.now().addingTimeInterval(Self.placesCooldown)
    }

    /// The billed stage: Places' answer is the image's address.
    private func askPlaces(_ url: URL) async -> Result<URL, Stop> {
        // Offline, the request would never leave: retried once back, with nothing spent.
        if deps.isOffline() { return .failure(Stop(outcome: .retryable)) }
        if let until = placesPausedUntil, deps.now() < until { return .failure(Stop(outcome: .uncertain)) }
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
            // It may have been billed: kept spent, and not asked again for a while.
            rest(url)
            return .failure(Stop(outcome: .uncertain))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        switch status {
        case 200..<300:
            guard let uri = Self.photoURI(in: data) else { return .failure(Stop(outcome: unreadableAnswer(url))) }
            unreadable[url] = nil
            return .success(uri)
        case 401, 403:
            // The key or its restrictions, about every photo: one pause for all of them, which
            // ends on its own (the key can be fixed without the app knowing).
            placesPausedUntil = deps.now().addingTimeInterval(Self.placesCooldown)
            return .failure(Stop(outcome: .uncertain))
        case 400, 404:
            // This photo doesn't exist or can't be asked for: Google's last word on it.
            refused.insert(url)
            return .failure(Stop(outcome: .unavailable))
        case _ where GoogleCallGate.isQuotaError(status: status):
            // The gate holds the pause, for every photo at once.
            deps.reportQuotaExceeded()
            return .failure(Stop(outcome: .gated))
        default:
            // A server error or an odd answer: not Google's last word on this photo, but not to
            // hammer either.
            rest(url)
            return .failure(Stop(outcome: .uncertain))
        }
    }

    /// The free stage, on the address Places gave. A failure keeps the address and tries again
    /// (up to `downloadAttempts`) without asking Places; only signs of expiry drop it.
    /// `fresh`: Places gave the address in this same fetch, so a refusal of it is no sign of
    /// expiry (it was just made), only of a hiccup.
    private func download(_ imageURL: URL, for url: URL, generation: Int, fresh: Bool) async -> GooglePhotoLoader.Outcome {
        let data: Data, response: URLResponse
        var request = URLRequest(url: imageURL)
        request.timeoutInterval = Self.downloadTimeout
        do {
            (data, response) = try await deps.send(request)
        } catch {
            // Never sent (offline, no DNS): free, so it waits for the connection however many
            // tries it has had.
            if Self.neverSent(error) { return .retryable }
            return downloadFailed(url)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        switch status {
        case 200..<300:
            break
        case 403, 404, 410 where fresh:
            // Refused the moment it was made: kept, and tried again after a rest.
            rest(url)
            return .uncertain
        case 403, 404, 410:
            // The address expired: a fresh one costs a Places request, so it waits out a rest
            // (reopening the card doesn't buy one each time), and only so many are bought.
            photoURIs[url] = nil
            downloadFailures[url] = nil
            let bought = (refreshes[url] ?? 0) + 1
            refreshes[url] = bought
            if bought > Self.paidRefreshes {
                refused.insert(url)
                return .unavailable
            }
            rest(url)
            return .uncertain
        default:
            return downloadFailed(url)
        }
        guard let image = UIImage(data: data) else {
            // Bytes that aren't an image: perhaps cut short. Kept address, a bounded retry.
            downloadFailures[url] = nil
            return unreadableAnswer(url)
        }
        photoURIs[url] = nil
        downloadFailures[url] = nil
        refreshes[url] = nil
        unreadable[url] = nil
        // The decoded copy the cache produces: the raw `UIImage(data:)` would defer the bitmap
        // decode to the main thread at draw time.
        let ready = await deps.store(data, image, url, generation)
        await deps.didLoad(url)
        return .image(ready)
    }

    /// An answer that can't be read: a rest, then refused once it keeps happening.
    private func unreadableAnswer(_ url: URL) -> GooglePhotoLoader.Outcome {
        let count = (unreadable[url] ?? 0) + 1
        unreadable[url] = count
        guard count < Self.unreadableAnswers else {
            refused.insert(url)
            return .unavailable
        }
        rest(url)
        return .uncertain
    }

    private func downloadFailed(_ url: URL) -> GooglePhotoLoader.Outcome {
        let failures = (downloadFailures[url] ?? 0) + 1
        downloadFailures[url] = failures
        guard failures >= Self.downloadAttempts else { return .retryable }
        // Used up for now; the address is kept for after the rest or a reconnect.
        downloadFailures[url] = 0
        exhaustedUntil[url] = (deps.now().addingTimeInterval(Self.placesCooldown), deps.reconnects())
        return .exhausted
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
