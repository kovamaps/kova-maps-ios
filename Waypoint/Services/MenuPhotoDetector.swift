import Foundation
import UIKit
import Vision

/// Picks the menu shots out of a place's Google photos.
///
/// Google Maps' Menu tab is built from photos it has classified as menus, but the Places API
/// hands third parties the photos without that label. A menu photo gives itself away, though:
/// it's mostly text, and a lot of that text is prices. On-device text recognition reads each
/// photo the place card has already downloaded and keeps the ones that look like a page of a menu.
///
/// It never downloads a photo itself: it used to fetch the first ten of every food place opened,
/// which was most of November's 16.6k billed photo requests. Now it reads only what the card
/// (or an earlier visit) already has on disk, and each photo's verdict is remembered, so a photo
/// is read once and a place's menu pages appear as the user swipes through its photos.
actor MenuPhotoDetector {
    static let shared = MenuPhotoDetector()

    /// A month: a place's photo set barely changes, and re-reading costs only CPU.
    private let cache = DiskCache<Bool>(name: "menu-photo-verdicts", ttl: 30 * 24 * 3600, accountBound: true)

    /// Photo names (Google's photo resource names) that read as menus, in the place's order.
    func menuPhotoNames(placeID: String, photos: [(name: String, url: URL)]) async -> [String] {
        var menus: [String] = []
        let started = AccountSession.generation
        for photo in photos {
            if Task.isCancelled { return menus }
            if let known = await cache.value(forKey: photo.name) {
                if known { menus.append(photo.name) }
                continue
            }
            // Cache only: a photo not yet on the device is skipped, not bought.
            guard let image = await GooglePhotoLoader.cached(photo.url), let cgImage = image.cgImage else { continue }
            let isMenu = await Self.looksLikeMenu(cgImage)
            await cache.store(isMenu, forKey: photo.name, since: started)
            if isMenu { menus.append(photo.name) }
        }
        return menus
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
