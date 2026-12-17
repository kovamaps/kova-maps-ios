import UIKit

/// Fetches a Google Places photo once, however many views want it. Photos are billed per
/// request: the gallery and the menu detector used to download the same ten photos side by side.
enum GooglePhotoLoader {
    // The photo cache owns all persistence, including responses reached by redirects.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private static let inFlight = InFlight<UIImage?>()

    /// Posted (main thread) after a photo comes off the network, with its URL as the object, so
    /// cache-only readers such as `MenuPhotoDetector` can look again.
    static let didLoad = Notification.Name("GooglePhotoLoaderDidLoad")

    /// The photo from the cache, or nil if it isn't there. Costs nothing.
    ///
    /// A copy at a larger width serves a smaller request too: a photo opened full screen
    /// doesn't have to be bought again for its thumbnail.
    static func cached(_ url: URL, since started: Int = AccountSession.generation,
                       read: @Sendable (URL) async -> UIImage? = { await PhotoCache.shared.image(for: $0) }) async -> UIImage? {
        guard AccountSession.generation == started else { return nil }
        // A place's cover photo (`PlacePhoto`): the shared cached endpoint's own cache keys.
        if url.scheme == PlacePhoto.scheme {
            let image = await PlacePhotoLoader.shared.cached(url)
            return AccountSession.generation == started ? image : nil
        }
        for candidate in [url] + largerVariants(of: url) {
            let image = await read(candidate)
            guard AccountSession.generation == started else { return nil }
            if let image { return image }
        }
        return nil
    }

    /// The photo, from the cache or the network, decoded and ready to draw.
    static func image(at url: URL, proxy: GoogleProxy? = GoogleProxy.shared, session: URLSession = GooglePhotoLoader.session,
                      spend: @escaping @Sendable (String?) throws -> GoogleCallGate.Reservation = { try GoogleCallGate.spend(.photo, user: $0) },
                      refund: @escaping @Sendable (GoogleCallGate.Reservation) -> Void = { GoogleCallGate.refund($0) }) async -> UIImage? {
        // Bound to the account open now: a photo is never shared with, or handed to, a screen
        // after an account change (the change clears the photo cache too).
        let started = AccountSession.generation
        if url.scheme == PlacePhoto.scheme {
            let image = await PlacePhotoLoader.shared.load(url)
            return AccountSession.generation == started ? image : nil
        }
        if let cached = await cached(url, since: started) {
            return AccountSession.generation == started ? cached : nil
        }
        let image = try? await inFlight.run("\(started)|\(url.absoluteString)") {
            if let cached = await cached(url, since: started) { return cached }
            guard AccountSession.generation == started, let proxy, proxy.owns(url) else { return nil }
            let caller = await proxy.caller()
            guard AccountSession.generation == started,
                  let reservation = try? spend(caller?.userID) else { return nil }
            defer {
                if AccountSession.generation != started { refund(reservation) }
            }
            // Taken before the download, so a photo fetched across a Clear Cache is shown but
            // not stored: the clear would otherwise be undone by requests already on the way.
            let generation = await PhotoCache.shared.generation
            // Credentials go only to the transport's own photo URLs (`GoogleProxy.owns`): Kova's
            // proxy route, or with `KOVA_SERVICE_ROUTE = direct` Google's `…/media?maxWidthPx=`
            // URL (the restricted key as a header). Any other cached URL is not fetched at all.
            guard let data = try? await proxy.fetch(url, caller: caller, since: started, session: session),
                  let image = UIImage(data: data) else { return nil }
            // The decoded copy the cache produces: the raw `UIImage(data:)` would defer the
            // bitmap decode to the main thread at draw time.
            let ready = await PhotoCache.shared.store(data, image: image, for: url, startedAt: generation, account: started)
            await MainActor.run {
                guard AccountSession.generation == started else { return }
                NotificationCenter.default.post(name: didLoad, object: url)
            }
            return ready
        }
        return AccountSession.generation == started ? image : nil
    }

    /// Gets the next few rows ready without buying their photos: an Apple row's Google id is
    /// found (a free lookup), so its photo comes faster once it is actually on screen. Photos
    /// themselves are never prefetched (Google's photo policies: not for places not yet seen).
    static func prefetch<Item>(_ items: [Item], after index: Int, url: (Item) -> URL?) {
        for target in prefetchTargets(items, after: index, url: url) where target.scheme == PlacePhoto.scheme {
            Task(priority: .utility) { await PlacePhotoLoader.shared.warm(target) }
        }
    }

    /// The photos of the `prefetchAhead` rows after `index`: what `prefetch` loads.
    static func prefetchTargets<Item>(_ items: [Item], after index: Int, url: (Item) -> URL?) -> [URL] {
        guard index >= 0 else { return [] }
        return items.dropFirst(index + 1).prefix(prefetchAhead).compactMap(url)
    }

    /// Rows past the one on screen whose photos are fetched ahead of time.
    static let prefetchAhead = 3
    /// How long a row must stay on screen before its cover (and the next rows') is bought.
    static let onScreenDelay: Duration = .milliseconds(250)

    /// The same photo at the bucket widths above this one (see `GooglePlacesService.photoWidth`).
    static func largerVariants(of url: URL) -> [URL] {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let width = components.queryItems?.first(where: { GoogleProxy.photoWidthParameters.contains($0.name) })?.value.flatMap(Int.init)
        else { return [] }
        return GooglePlacesService.photoWidths.filter { $0 > width }.compactMap { larger in
            components.queryItems = components.queryItems?.map {
                GoogleProxy.photoWidthParameters.contains($0.name) ? URLQueryItem(name: $0.name, value: String(larger)) : $0
            }
            return components.url
        }
    }
}
