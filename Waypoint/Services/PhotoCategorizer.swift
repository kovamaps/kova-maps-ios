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

        // The most confident label that names food or a place decides, so "restaurant" at 0.95
        // beats "food" at 0.21. A label naming both counts as food.
        let top = labels.filter { $0.confidence >= 0.2 }.sorted { $0.confidence > $1.confidence }.prefix(8)
        for label in top {
            let w = words(in: label.identifier)
            if !w.isDisjoint(with: foodWords) { return .food }
            if !w.isDisjoint(with: atmosphereWords) { return .atmosphere }
        }
        return nil
    }

    /// The whole words of a Vision identifier ("dining_room" → dining, room), with plurals made
    /// singular, so "room" matches "dining_room" but not "mushroom", and "bar" not "barbecue".
    static func words(in identifier: String) -> Set<String> {
        Set(identifier.lowercased().split(whereSeparator: { !$0.isLetter }).flatMap { word -> [String] in
            let w = String(word)
            guard w.count > 3, w.hasSuffix("s") else { return [w] }
            // "dishes" → dish, "desserts" → dessert
            return w.hasSuffix("es") ? [w, String(w.dropLast()), String(w.dropLast(2))] : [w, String(w.dropLast())]
        })
    }

    private static let priceRegex = try! NSRegularExpression(pattern: #"(\$\s?\d+)|(\d+[.,]\d{2}\b)"#)
    private static let foodWords: Set<String> = ["food", "drink", "beverage", "cocktail", "dessert", "meal", "dish", "pizza", "burger", "sushi", "salad", "coffee", "wine", "beer", "bread", "cake", "sandwich", "pasta", "seafood"]
    private static let atmosphereWords: Set<String> = ["restaurant", "bar", "cafe", "indoor", "room", "interior", "building", "patio", "outdoor", "street", "storefront", "table", "furniture"]

    /// Runs Vision over one decoded photo. Returns nil when nothing confident came back.
    @concurrent static func category(of image: UIImage) async -> PhotoCategory? {
        guard let cgImage = image.cgImage else { return nil }
        // A photo taken sideways is stored sideways with an orientation flag; Vision needs the
        // flag, or it reads rotated text (missing menus) and classifies a rotated scene.
        let orientation = CGImagePropertyOrientation(image.imageOrientation)
        // Run in the caller's task (this nonisolated function runs off the main actor), so a
        // card that's been left cancels it; an unstructured Task would outlive the card.
        guard !Task.isCancelled else { return nil }
        let text = VNRecognizeTextRequest()
        // Fast is enough to count lines and spot prices, and it runs ten photos in well
        // under a second where accurate would not.
        text.recognitionLevel = .fast
        text.usesLanguageCorrection = false
        let classify = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation)
        try? handler.perform([text, classify])

        let lines = (text.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        let labels = (classify.results ?? []).map { ($0.identifier, $0.confidence) }
        return category(textLines: lines, labels: labels)
    }
}

extension CGImagePropertyOrientation {
    init(_ orientation: UIImage.Orientation) {
        switch orientation {
        case .up: self = .up
        case .upMirrored: self = .upMirrored
        case .down: self = .down
        case .downMirrored: self = .downMirrored
        case .left: self = .left
        case .leftMirrored: self = .leftMirrored
        case .right: self = .right
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}
