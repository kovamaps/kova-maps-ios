import UIKit

/// Fetches a Google Places photo once, however many views want it. Photos are billed per
/// request: the gallery and the menu detector used to download the same ten photos side by side.
enum GooglePhotoLoader {
    private static let inFlight = InFlight<UIImage?>()

    /// The photo from the cache, or nil if it isn't there. Costs nothing.
    static func cached(_ url: URL) async -> UIImage? {
        await PhotoCache.shared.image(for: url)
    }

    /// The photo, from the cache or the network, decoded and ready to draw.
    static func image(at url: URL) async -> UIImage? {
        if let cached = await cached(url) { return cached }
        return try? await inFlight.run(url.absoluteString) {
            if let cached = await PhotoCache.shared.image(for: url) { return cached }
            // Taken before the download, so a photo fetched across a Clear Cache is shown but
            // not stored: the clear would otherwise be undone by requests already on the way.
            let generation = await PhotoCache.shared.generation
            var request = URLRequest(url: url)
            GoogleAPIRequest.authorize(&request)
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let image = UIImage(data: data) else { return nil }
            // The decoded copy the cache produces: the raw `UIImage(data:)` would defer the
            // bitmap decode to the main thread at draw time.
            return await PhotoCache.shared.store(data, image: image, for: url, startedAt: generation)
        }
    }
}
