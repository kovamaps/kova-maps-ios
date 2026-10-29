import Foundation
import UIKit
import Vision

/// Picks the menu shots out of a place's Google photos.
///
/// Google Maps' Menu tab is built from photos it has classified as menus, but the Places API
/// hands third parties the photos without that label. A menu photo gives itself away, though:
/// it's mostly text, and a lot of that text is prices. On-device text recognition reads each
/// photo the place card has already downloaded (same URL, so the same cache entry: no extra
/// billed request) and keeps the ones that look like a page of a menu.
///
/// Results are remembered per place on disk, so a place is only ever read once.
actor MenuPhotoDetector {
    static let shared = MenuPhotoDetector()

    /// A month: a place's photo set barely changes, and re-reading costs only CPU.
    private let cache = DiskCache<[String]>(name: "menu-photos", ttl: 30 * 24 * 3600)

    /// Photo names (Google's photo resource names) that read as menus, in the place's order.
    func menuPhotoNames(placeID: String, photos: [(name: String, url: URL)]) async -> [String] {
        if let known = await cache.value(forKey: placeID) { return known }
        var menus: [String] = []
        for photo in photos {
            if Task.isCancelled { return menus }
            guard let image = await Self.image(at: photo.url), let cgImage = image.cgImage else { continue }
            if await Self.looksLikeMenu(cgImage) { menus.append(photo.name) }
        }
        await cache.store(menus, forKey: placeID)
        return menus
    }

    private static func image(at url: URL) async -> UIImage? {
        if let cached = await PhotoCache.shared.image(for: url) { return cached }
        var request = URLRequest(url: url)
        GoogleAPIRequest.authorize(&request)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let image = UIImage(data: data) else { return nil }
        return await PhotoCache.shared.store(data, image: image, for: url)
    }

    /// A storefront sign or a "Specials" chalkboard has a few lines; a menu page has many, and
    /// several of them are prices. Either signal alone misfires — a poster is all text, a receipt
    /// is all prices — so it takes a fair amount of text *and* some prices.
    private static func looksLikeMenu(_ image: CGImage) async -> Bool {
        let request = RecognizeTextRequest()
        guard let observations = try? await request.perform(on: image) else { return false }
        let lines = observations.compactMap { $0.topCandidates(1).first?.string }
        guard lines.count >= 8 else { return false }
        let prices = lines.filter { $0.range(of: #"(\$\s?\d{1,3}([.,]\d{2})?|\b\d{1,3}[.,]\d{2}\b)"#, options: .regularExpression) != nil }
        return prices.count >= 3
    }
}
