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
    /// Above extruded buildings so a roof cannot cut a name or symbol in half.
    /// The view model accounts for fill-ins being placed before Standard's labels.
    static let slot: Slot? = .top
    /// Whether fill-ins are placed before Standard's own labels and so can push them out.
    static var fillInsPlacedFirst: Bool { slot == .top }

    /// What the layer draws, built once per set of fill-ins (`StreetPlacesViewModel.layerContent`).
    struct Content {
        let features: [Feature]
        let images: [DiscImage]
        let isDark: Bool
    }

    let content: Content
    /// The zooms the fill-ins were chosen for; outside it the layer draws nothing.
    var zoomBand: ClosedRange<Double> = 0...24
    var onSelect: @MainActor (MKMapItem) -> Void

    static func content(_ places: [IndoorPOI], isDark: Bool) -> Content {
        let built = features(places, isDark: isDark)
        return Content(features: built.items, images: images(for: built.looks), isDark: isDark)
    }

    var body: some MapboxMaps.MapContent {
        let select = onSelect
        let isDark = content.isDark
        ForEvery(content.images, id: \.id) { image in
            StyleImage(id: image.id, image: image.image)
        }
        GeoJSONSource(id: Self.sourceID)
            .data(.featureCollection(FeatureCollection(features: content.features)))

        SymbolLayer(id: Self.layerID, source: Self.sourceID)
            .iconImage(Exp(.get) { "icon" })
            .iconSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 16; 0.8; 19; 1 })
            .textField(Exp(.get) { "name" })
            // Standard's own label face, so the fill-ins can't be told from Mapbox's places.
            .textFont(["DIN Pro Medium", "Arial Unicode MS Regular"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 16; 11; 19; 13 })
            // Right of the disc where there's room, else left, as Standard places its own names.
            .textVariableAnchor([.left, .right])
            .textRadialOffset(1.1)
            .textMaxWidth(8)
            .textJustify(.auto)
            // Coloured by family, as Standard colours its own place names.
            .textColor(Exp(.toColor) { Exp(.get) { "color" } })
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
            .minZoom(zoomBand.lowerBound)
            .maxZoom(zoomBand.upperBound)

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

    /// One feature per place, with the image, name colour and placement rank its category gives,
    /// in rank then name order so equal ranks are placed the same way on every update.
    static func features(_ places: [IndoorPOI], isDark: Bool) -> (items: [Feature], looks: [StreetPlaceStyle.Look]) {
        var looks: [String: StreetPlaceStyle.Look] = [:]
        typealias Styled = (poi: IndoorPOI, look: StreetPlaceStyle.Look)
        let styled: [Styled] = places.compactMap { poi -> Styled? in
            guard let look = StreetPlaceStyle.look(forHint: poi.hint, name: poi.name) else { return nil }
            return (poi, look)
        }
        let ordered = styled.sorted { (a: Styled, b: Styled) -> Bool in
            if a.look.rank != b.look.rank { return a.look.rank < b.look.rank }
            if a.poi.name != b.poi.name { return a.poi.name < b.poi.name }
            return a.poi.id < b.poi.id
        }
        let items: [Feature] = ordered.map { (entry: Styled) -> Feature in
            let poi = entry.poi, look = entry.look
            looks[look.imageID] = look
            var feature = Feature(geometry: .point(Point(poi.coordinate)))
            feature.identifier = .string(poi.id)
            feature.properties = [
                "name": .string(poi.name),
                "icon": .string(look.imageID),
                "color": .string(look.family.textHex(dark: isDark)),
                "rank": .number(Double(look.rank)),
            ]
            return feature
        }
        return (items, looks.values.sorted { $0.imageID < $1.imageID })
    }

    struct DiscImage: Identifiable {
        let id: String
        let image: UIImage
    }

    /// NSCache is thread-safe; Swift just cannot see that.
    nonisolated(unsafe) private static let imageCache = NSCache<NSString, UIImage>()

    /// A disc per glyph and colour, drawn once and kept: the same thirty-odd images serve every
    /// street.
    static func images(for looks: [StreetPlaceStyle.Look]) -> [DiscImage] {
        looks.compactMap { look in
            if let cached = imageCache.object(forKey: look.imageID as NSString) { return DiscImage(id: look.imageID, image: cached) }
            guard let image = disc(look) else { return nil }
            imageCache.setObject(image, forKey: look.imageID as NSString)
            return DiscImage(id: look.imageID, image: image)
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
