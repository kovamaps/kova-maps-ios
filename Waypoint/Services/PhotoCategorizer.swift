import Foundation
import UIKit
import Vision

/// Which Google-Maps-style tab a place photo belongs under.
enum PhotoCategory: String, CaseIterable, Identifiable {
    case menu = "Menu"
    case food = "Food & drink"
    case atmosphere = "Atmosphere"

    var id: String { rawValue }
}

/// Sorts place photos into tabs on-device.
///
/// The Places API returns up to ten photos per place with no category and no user-uploaded menu
/// shots, so the sections Google Maps shows can't be read off the response. Instead each photo
/// we already load is looked at with Vision: a page of text with prices is a menu, and the
/// system image classifier tells food from the room. Nothing leaves the device.
enum PhotoCategorizer {
    /// Pure scoring, split from the Vision calls so it can be tested without images.
    static func category(textLines: [String], labels: [(identifier: String, confidence: Float)]) -> PhotoCategory? {
        let prices = textLines.filter { priceRegex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }.count
        // A menu is lots of short lines and several prices. A storefront sign or a chalkboard
        // special has text but not this much of it.
        if textLines.count >= 10 && prices >= 3 { return .menu }

        let top = labels.filter { $0.confidence >= 0.2 }.prefix(8).map(\.identifier)
        if top.contains(where: { id in foodWords.contains { id.contains($0) } }) { return .food }
        if top.contains(where: { id in atmosphereWords.contains { id.contains($0) } }) { return .atmosphere }
        return nil
    }

    private static let priceRegex = try! NSRegularExpression(pattern: #"(\$\s?\d+)|(\d+[.,]\d{2}\b)"#)
    private static let foodWords = ["food", "drink", "beverage", "cocktail", "dessert", "meal", "dish", "pizza", "burger", "sushi", "salad", "coffee", "wine", "beer", "bread", "cake", "sandwich", "pasta", "seafood"]
    private static let atmosphereWords = ["restaurant", "bar", "cafe", "indoor", "room", "interior", "building", "patio", "outdoor", "street", "storefront", "table", "furniture"]

    /// Runs Vision over one decoded photo. Returns nil when nothing confident came back.
    static func category(of image: UIImage) async -> PhotoCategory? {
        guard let cgImage = image.cgImage else { return nil }
        return await Task.detached(priority: .utility) {
            let text = VNRecognizeTextRequest()
            // Fast is enough to count lines and spot prices, and it runs ten photos in well
            // under a second where accurate would not.
            text.recognitionLevel = .fast
            text.usesLanguageCorrection = false
            let classify = VNClassifyImageRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage)
            try? handler.perform([text, classify])

            let lines = (text.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            let labels = (classify.results ?? []).map { ($0.identifier, $0.confidence) }
            return category(textLines: lines, labels: labels)
        }.value
    }
}
