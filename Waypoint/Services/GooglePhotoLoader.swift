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
        /// The Places request went out and no answer came back (timed out, dropped mid-way):
        /// it may have been billed, so it isn't tried again on its own.
        case uncertain
        /// The spend gate said no (the day's photo budget, a 429 pause, a debug or test run).
        /// Not remembered: the next load asks the gate again, which answers without the network.
        case gated
        /// Google's final word (a 404, a photo with no image): remembered for this URL, so
        /// reopening the card doesn't buy the same refusal again.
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
        /// Asks `GoogleCallGate` for one photo request; throws when it may not go.
        var spend: @Sendable () throws -> Void
        /// The phone has no network path: the request would fail, so no budget is spent on it.
        var isOffline: @Sendable () -> Bool
        var reportQuotaExceeded: @Sendable () -> Void
        var cachedImage: @Sendable (URL) async -> UIImage?
        var generation: @Sendable () async -> Int
        var store: @Sendable (Data, UIImage, URL, Int) async -> UIImage
        var didLoad: @Sendable (URL) async -> Void

        static let live = Dependencies(
            send: { try await URLSession.shared.data(for: $0) },
            spend: { try GoogleCallGate.spend(.photo) },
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

    private let deps: Dependencies
    private var running: [URL: Task<GooglePhotoLoader.Outcome, Never>] = [:]
    /// Image addresses Places already handed over, kept until the image is in.
    private var photoURIs: [URL: URL] = [:]
    /// Google's final refusals, by URL.
    private var refused: Set<URL> = []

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
        // Taken before the download, so a photo fetched across a Clear Cache is shown but not
        // stored: the clear would otherwise be undone by requests already on the way.
        let generation = await deps.generation()
        let imageURL: URL
        if let known = photoURIs[url] {
            imageURL = known
        } else {
            switch await askPlaces(url) {
            case .success(let uri): imageURL = uri
            case .failure(let stop): return stop.outcome
            }
            photoURIs[url] = imageURL
        }
        let outcome = await download(imageURL, for: url, generation: generation)
        if case .retryable = outcome {} else { photoURIs[url] = nil }
        return outcome
    }

    private struct Stop: Error { let outcome: GooglePhotoLoader.Outcome }

    /// The billed stage: Places' answer is the image's address.
    private func askPlaces(_ url: URL) async -> Result<URL, Stop> {
        // Offline, the request would never leave: retried once back, with nothing spent.
        if deps.isOffline() { return .failure(Stop(outcome: .retryable)) }
        guard (try? deps.spend()) != nil else { return .failure(Stop(outcome: .gated)) }
        var request = URLRequest(url: Self.withoutRedirect(url))
        GoogleAPIRequest.authorize(&request)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await deps.send(request)
        } catch {
            return .failure(Stop(outcome: Self.neverSent(error) ? .retryable : .uncertain))
        }
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
            if GoogleCallGate.isQuotaError(status: status) {
                deps.reportQuotaExceeded()
                return .failure(Stop(outcome: .gated))
            }
            refused.insert(url)
            return .failure(Stop(outcome: .unavailable))
        }
        guard let uri = Self.photoURI(in: data) else {
            refused.insert(url)
            return .failure(Stop(outcome: .unavailable))
        }
        return .success(uri)
    }

    /// The free stage. Its failures never ask Places again unless the address itself is refused.
    private func download(_ imageURL: URL, for url: URL, generation: Int) async -> GooglePhotoLoader.Outcome {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await deps.send(URLRequest(url: imageURL))
        } catch {
            return .retryable
        }
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
            // The address expired or was refused: the next open asks Places for a fresh one.
            return .uncertain
        }
        guard let image = UIImage(data: data) else {
            refused.insert(url)
            return .unavailable
        }
        // The decoded copy the cache produces: the raw `UIImage(data:)` would defer the bitmap
        // decode to the main thread at draw time.
        let ready = await deps.store(data, image, url, generation)
        await deps.didLoad(url)
        return .image(ready)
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
