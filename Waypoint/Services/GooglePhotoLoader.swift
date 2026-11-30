import UIKit

/// Fetches a Google Places photo once, however many views want it. Photos are billed per
/// request: the gallery and the menu detector used to download the same ten photos side by side.
enum GooglePhotoLoader {
    private static let inFlight = InFlight<UIImage?>()

    /// Posted (main thread) after a photo comes off the network, with its URL as the object, so
    /// cache-only readers such as `MenuPhotoDetector` can look again.
    static let didLoad = Notification.Name("GooglePhotoLoaderDidLoad")

    /// The photo from the cache, or nil if it isn't there. Costs nothing.
    ///
    /// A copy at a larger width serves a smaller request too: a photo opened full screen
    /// doesn't have to be bought again for its thumbnail.
    static func cached(_ url: URL) async -> UIImage? {
        // A place's cover photo (`PlacePhoto`): the shared cached endpoint's own cache keys.
        if url.scheme == PlacePhoto.scheme { return await PlacePhotoLoader.shared.cached(url) }
        for candidate in [url] + largerVariants(of: url) {
            if let image = await PhotoCache.shared.image(for: candidate) { return image }
        }
        return nil
    }

    /// The photo, from the cache or the network, decoded and ready to draw.
    static func image(at url: URL) async -> UIImage? {
        if url.scheme == PlacePhoto.scheme { return await PlacePhotoLoader.shared.load(url) }
        if let cached = await cached(url) { return cached }
        return try? await inFlight.run(url.absoluteString) {
            if let cached = await cached(url) { return cached }
            guard (try? GoogleCallGate.spend(.photo)) != nil else { return nil }
            // Taken before the download, so a photo fetched across a Clear Cache is shown but
            // not stored: the clear would otherwise be undone by requests already on the way.
            let generation = await PhotoCache.shared.generation
            var request = URLRequest(url: url)
            GoogleAPIRequest.authorize(&request)
            guard let (data, response) = try? await URLSession.shared.data(for: request) else { return nil }
            if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
                if GoogleCallGate.isQuotaError(status: status) { GoogleCallGate.reportQuotaExceeded(.places) }
                return nil
            }
            guard let image = UIImage(data: data) else { return nil }
            // The decoded copy the cache produces: the raw `UIImage(data:)` would defer the
            // bitmap decode to the main thread at draw time.
            let ready = await PhotoCache.shared.store(data, image: image, for: url, startedAt: generation)
            await MainActor.run { NotificationCenter.default.post(name: didLoad, object: url) }
            return ready
        }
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
