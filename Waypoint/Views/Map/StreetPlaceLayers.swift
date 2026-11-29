import MapKit
import MapboxMaps
import SwiftUI
import UIKit

/// The storefronts the base map leaves out, drawn the way Mapbox Standard draws its own places:
/// a coloured disc with a white glyph and the name beside it, as one native symbol layer so the
/// map places, collides and thins them on the GPU (hundreds of SwiftUI views would not keep up
/// with a pinch). Only the places `StreetPlaceStyle.fillIns` says Mapbox isn't already naming.
struct StreetPlaceLayers: MapboxMaps.MapContent {
    static let sourceID = "kova-street-places"
    static let layerID = "kova-street-places-labels"

    /// Above Standard's place labels. (`-WaypointDebugStreetSlot middle` tries below them,
    /// lifted to the rooftops, to compare the two on a device.)
    static var slot: Slot {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "WaypointDebugStreetSlot") == "middle" { return "middle" }
        #endif
        return "top"
    }

    let places: [IndoorPOI]
    let isDark: Bool
    var onSelect: @MainActor (MKMapItem) -> Void

    var body: some MapboxMaps.MapContent {
        let select = onSelect
        let features = Self.features(places, isDark: isDark)
        ForEvery(Self.images(for: features.looks), id: \.id) { image in
            StyleImage(id: image.id, image: image.image)
        }
        GeoJSONSource(id: Self.sourceID)
            .data(.featureCollection(FeatureCollection(features: features.items)))

        SymbolLayer(id: Self.layerID, source: Self.sourceID)
            .iconImage(Exp(.get) { "icon" })
            .iconSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 16; 0.8; 19; 1 })
            .textField(Exp(.get) { "name" })
            // Standard's own label face, and like its places the name takes the category's
            // colour and goes wherever it fits around the disc: beside it first, as on a street
            // of shopfronts, then below or above.
            .textFont(["DIN Pro Medium", "Arial Unicode MS Regular"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 16; 11; 19; 13 })
            .textVariableAnchor([.left, .right, .top, .bottom])
            .textRadialOffset(1.1)
            .textJustify(.auto)
            .textMaxWidth(8)
            .textColor(Exp(.toColor) { Exp(.get) { "textColor" } })
            .textHaloColor(isDark ? UIColor(white: 0.08, alpha: 0.9) : UIColor(white: 1, alpha: 0.95))
            .textHaloWidth(1.3)
            // Icon and name go together or not at all: a bare disc says nothing, a bare name
            // floats. Whatever doesn't fit waits for the next zoom step.
            .textOptional(false)
            .iconAllowOverlap(false)
            .textAllowOverlap(false)
            .symbolSortKey(Exp(.get) { "rank" })
            // Night lighting would otherwise dim the discs to mud.
            .iconEmissiveStrength(1)
            .textEmissiveStrength(1)
            .slot(Self.slot)
            .symbolZElevate(Self.slot.rawValue == "middle")

        TapInteraction(.layer(Self.layerID)) { feature, _ in
            guard case let .point(point) = feature.geometry,
                  let name = feature.properties["name"]??.string else { return false }
            let item = MKMapItem(location: CLLocation(latitude: point.coordinates.latitude,
                                                      longitude: point.coordinates.longitude), address: nil)
            item.name = name
            Task { @MainActor in select(item) }
            return true
        }
    }

    /// One feature per place, with the image, text colour and placement rank its category gives.
    static func features(_ places: [IndoorPOI], isDark: Bool) -> (items: [Feature], looks: [StreetPlaceStyle.Look]) {
        var looks: [String: StreetPlaceStyle.Look] = [:]
        let items: [Feature] = places.compactMap { poi in
            guard let look = StreetPlaceStyle.look(forHint: poi.hint, name: poi.name) else { return nil }
            looks[look.imageID] = look
            var feature = Feature(geometry: .point(Point(poi.coordinate)))
            feature.identifier = .string(poi.id)
            feature.properties = [
                "name": .string(poi.name),
                "icon": .string(look.imageID),
                "textColor": .string(look.family.textColor(isDark: isDark)),
                "rank": .number(Double(look.rank)),
            ]
            return feature
        }
        return (items, looks.values.sorted { $0.imageID < $1.imageID })
    }

    struct Image: Identifiable {
        let id: String
        let image: UIImage
    }

    /// NSCache is thread-safe; Swift just cannot see that.
    nonisolated(unsafe) private static let imageCache = NSCache<NSString, UIImage>()

    /// A disc per glyph and colour, drawn once and kept: the same thirty-odd images serve every
    /// street.
    static func images(for looks: [StreetPlaceStyle.Look]) -> [Image] {
        looks.compactMap { look in
            if let cached = imageCache.object(forKey: look.imageID as NSString) { return Image(id: look.imageID, image: cached) }
            guard let image = disc(look) else { return nil }
            imageCache.setObject(image, forKey: look.imageID as NSString)
            return Image(id: look.imageID, image: image)
        }
    }

    private static func disc(_ look: StreetPlaceStyle.Look) -> UIImage? {
        let size: CGFloat = 22
        let colour = look.family.rgb
        let fill = UIColor(red: colour.red, green: colour.green, blue: colour.blue, alpha: 1)
        let configuration = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        guard let glyph = UIImage(systemName: look.symbol, withConfiguration: configuration)?
            .withTintColor(.white, renderingMode: .alwaysOriginal)
            ?? UIImage(systemName: "mappin", withConfiguration: configuration)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { _ in
            let rect = CGRect(x: 1, y: 1, width: size - 2, height: size - 2)
            fill.setFill()
            UIBezierPath(ovalIn: rect).fill()
            UIColor.white.withAlphaComponent(0.9).setStroke()
            let ring = UIBezierPath(ovalIn: rect.insetBy(dx: 0.6, dy: 0.6))
            ring.lineWidth = 1.2
            ring.stroke()
            let fit = min(1, 12 / max(glyph.size.width, glyph.size.height))
            let glyphSize = CGSize(width: glyph.size.width * fit, height: glyph.size.height * fit)
            glyph.draw(in: CGRect(x: (size - glyphSize.width) / 2, y: (size - glyphSize.height) / 2,
                                  width: glyphSize.width, height: glyphSize.height))
        }
    }
}
