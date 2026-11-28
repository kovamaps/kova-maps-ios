import UIKit

/// Fetches a Google Places photo once, however many views want it. Photos are billed per
/// request: the gallery and the menu detector used to download the same ten photos side by side.
enum GooglePhotoLoader {
    private static let inFlight = InFlight<Outcome>()

    /// Posted (main thread) after a photo comes off the network, with its URL as the object, so
    /// cache-only readers such as `MenuPhotoDetector` can look again.
    static let didLoad = Notification.Name("GooglePhotoLoaderDidLoad")

    /// The photo from the cache, or nil if it isn't there. Costs nothing.
    ///
    /// A copy at a larger width serves a smaller request too: a photo opened full screen
    /// doesn't have to be bought again for its thumbnail.
    static func cached(_ url: URL) async -> UIImage? {
        for candidate in [url] + largerVariants(of: url) {
            if let image = await PhotoCache.shared.image(for: candidate) { return image }
        }
        return nil
    }

    /// How a load ended, so a view can tell a dropped connection (worth one more try once the
    /// phone is back online: nothing was billed) from Google saying no (not worth another
    /// billed request).
    enum Outcome: Sendable {
        case image(UIImage)
        /// The request never got an answer: offline, timed out, cancelled.
        case networkFailure
        /// The budget gate, an HTTP error or bytes that aren't an image.
        case unavailable
    }

    /// What Google's answer comes to: none at all is a network failure, an HTTP error or bytes
    /// that aren't an image are unavailable. The image is the raw decode, before the cache.
    nonisolated static func outcome(of answer: (Data, URLResponse)?) -> Outcome {
        guard let (data, response) = answer else { return .networkFailure }
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) { return .unavailable }
        guard let image = UIImage(data: data) else { return .unavailable }
        return .image(image)
    }

    /// The photo, from the cache or the network, decoded and ready to draw.
    static func image(at url: URL) async -> UIImage? {
        if case .image(let image) = await load(url) { return image }
        return nil
    }

    /// `image(at:)`, saying why there is no photo.
    static func load(_ url: URL) async -> Outcome {
        if let cached = await cached(url) { return .image(cached) }
        let outcome = try? await inFlight.run(url.absoluteString) { () async -> Outcome in
            if let cached = await cached(url) { return .image(cached) }
            guard (try? GoogleCallGate.spend(.photo)) != nil else { return .unavailable }
            // Taken before the download, so a photo fetched across a Clear Cache is shown but
            // not stored: the clear would otherwise be undone by requests already on the way.
            let generation = await PhotoCache.shared.generation
            var request = URLRequest(url: url)
            GoogleAPIRequest.authorize(&request)
            let answer = try? await URLSession.shared.data(for: request)
            if let status = (answer?.1 as? HTTPURLResponse)?.statusCode, GoogleCallGate.isQuotaError(status: status) {
                GoogleCallGate.reportQuotaExceeded(.places)
            }
            guard case .image(let image) = outcome(of: answer), let data = answer?.0 else { return outcome(of: answer) }
            // The decoded copy the cache produces: the raw `UIImage(data:)` would defer the
            // bitmap decode to the main thread at draw time.
            let ready = await PhotoCache.shared.store(data, image: image, for: url, startedAt: generation)
            await MainActor.run { NotificationCenter.default.post(name: didLoad, object: url) }
            return .image(ready)
        }
        return outcome ?? .networkFailure
    }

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
