import CoreLocation
import MapboxMaps
import SwiftUI
import UIKit

/// Our OpenStreetMap floor plan, drawn the way Apple Maps draws a venue, as native style layers.
///
/// Every floor of the venue goes into one GeoJSON source, built once per venue
/// (`IndoorPlanLayers.content`); the floor shown is only a filter on the layers. So switching
/// floors uploads nothing and re-lays nothing on the CPU, and the old floor cross-fades into the
/// new one (two sets of plan layers take turns, `Phase`). Places are one symbol layer per zoom
/// tier: Mapbox places, collides and thins them on the GPU, the most wanted first, which hundreds
/// of SwiftUI annotations could not do while pinching.
struct IndoorPlanLayers: MapboxMaps.MapContent {
    /// How long the old floor takes to fade into the new one.
    static let floorFade: TimeInterval = 0.22

    /// What the layers draw, built once per change (`IndoorViewModel.planContent`) so a SwiftUI
    /// pass hands Mapbox the same arrays and its source check stays cheap. Equal by `key`.
    struct Content: Equatable {
        let key: String
        /// The layer, source and image ids' prefix: the venue plan, a mall's places and the
        /// places around an airport are separate sets.
        let prefix: String
        let shapes: [Feature]
        let places: [Feature]
        let images: [PlanImage]
        let isDark: Bool

        static func == (a: Content, b: Content) -> Bool { a.key == b.key && a.prefix == b.prefix && a.isDark == b.isDark }

        /// Nothing to draw: the layers stay mounted, empty.
        static func empty(prefix: String, isDark: Bool) -> Content {
            Content(key: "empty", prefix: prefix, shapes: [], places: [], images: [], isDark: isDark)
        }
    }

    /// Which of the two plan layer sets shows the floor: the other holds the floor just left,
    /// fading out.
    struct Phase: Equatable {
        var current: Double?
        var previous: Double?
        /// Flips on every floor change, so the incoming floor is drawn by the set that was hidden.
        var front = true

        mutating func show(_ level: Double?) {
            guard level != current else { return }
            previous = current
            current = level
            front.toggle()
        }
    }

    let content: Content
    let phase: Phase
    /// A place drawn by another marker (the directory's pick): not named twice.
    var hiddenID: String? = nil
    var onSelect: @MainActor @Sendable (String) -> Void = { _ in }

    var body: some MapboxMaps.MapContent {
        let select = onSelect
        let prefix = content.prefix
        ForEvery(content.images, id: \.id) { image in
            StyleImage(id: image.id, image: image.image, contentInsets: image.contentInsets)
        }
        GeoJSONSource(id: "\(prefix)-shapes")
            .data(.featureCollection(FeatureCollection(features: content.shapes)))
        GeoJSONSource(id: "\(prefix)-places")
            .data(.featureCollection(FeatureCollection(features: content.places)))

        planLayers(set: "a", level: phase.front ? phase.current : phase.previous, shown: phase.front)
        planLayers(set: "b", level: phase.front ? phase.previous : phase.current, shown: !phase.front)

        // Places: icon and name, by zoom tier. A place's icon stays when its name doesn't fit.
        ForEvery(Tier.allCases, id: \.self) { tier in
            placeLayer(tier: tier)
        }
        gateLayer

        TapInteraction(.layer("\(prefix)-gates")) { feature, _ in
            guard let id = feature.properties["id"]??.string else { return false }
            Task { @MainActor in select(id) }
            return true
        }
        ForEvery(Tier.allCases, id: \.self) { tier in
            TapInteraction(.layer("\(prefix)-places-\(tier.rawValue)")) { feature, _ in
                guard let id = feature.properties["id"]??.string else { return false }
                Task { @MainActor in select(id) }
                return true
            }
        }
    }

    // MARK: Plan

    @MapboxMaps.MapContentBuilder
    private func planLayers(set: String, level: Double?, shown: Bool) -> some MapboxMaps.MapContent {
        let prefix = content.prefix
        let fade = StyleTransition(duration: Self.floorFade, delay: 0)
        let opacity: Double = shown ? 1 : 0
        FillLayer(id: "\(prefix)-fill-\(set)", source: "\(prefix)-shapes")
            .filter(Exp(.all) { Self.onFloor(level); Exp(.eq) { Exp(.geometryType); "Polygon" } })
            .fillSortKey(Exp(.get) { "order" })
            .fillColor(Exp(.toColor) { Exp(.get) { "fill" } })
            .fillOpacity(opacity)
            .fillOpacityTransition(fade)
            // Unlit, like the route line: Standard's night lighting turns a floor plan near black.
            .fillEmissiveStrength(1)
            .slot(.top)
        LineLayer(id: "\(prefix)-outline-\(set)", source: "\(prefix)-shapes")
            .filter(Self.onFloor(level))
            .lineSortKey(Exp(.get) { "order" })
            .lineColor(Exp(.toColor) { Exp(.get) { "stroke" } })
            // The venue's own outline reads as its edge; rooms get Apple's hairline walls.
            .lineWidth(Exp(.interpolate) {
                Exp(.linear); Exp(.zoom)
                15; Exp(.product) { Exp(.get) { "width" }; 0.5 }
                19; Exp(.product) { Exp(.get) { "width" }; 1.4 }
            })
            .lineOpacity(opacity)
            .lineOpacityTransition(fade)
            .lineCap(.round)
            .lineJoin(.round)
            .lineEmissiveStrength(1)
            .slot(.top)
    }

    /// Shapes and places on `level`; nil draws nothing (a plan set with no floor to show).
    static func onFloor(_ level: Double?) -> Exp {
        guard let level else { return Exp(.literal) { false } }
        return Exp(.any) {
            Exp(.inExpression) { floorToken(level); Exp(.get) { "floors" } }
            // A gate mapped with no floor is still at its stand: shown on every floor.
            Exp(.eq) { Exp(.get) { "floors" }; everyFloor }
        }
    }

    // MARK: Places

    /// When a place's icon and name join the map, as Apple's do: what people come for first,
    /// then restrooms and information, then services and lifts once you're close.
    enum Tier: Int, CaseIterable {
        case wanted, amenities, services

        var minZoom: Double {
            switch self {
            case .wanted: 15.5
            case .amenities: 17
            case .services: 18.2
            }
        }

        static func of(_ poi: IndoorPOI) -> Tier {
            switch poi.category {
            case .restroom, .info: .amenities
            case .service, .other: .services
            default: poi.isProminent ? .wanted : .amenities
            }
        }
    }

    private func placeLayer(tier: Tier) -> SymbolLayer {
        let prefix = content.prefix
        var filter = Exp(.all) {
            Exp(.eq) { Exp(.get) { "tier" }; Double(tier.rawValue) }
            Exp(.eq) { Exp(.get) { "gate" }; false }
            Self.onFloor(phase.current)
        }
        if let hiddenID {
            filter = Exp(.all) { filter; Exp(.neq) { Exp(.get) { "id" }; hiddenID } }
        }
        return SymbolLayer(id: "\(prefix)-places-\(tier.rawValue)", source: "\(prefix)-places")
            .minZoom(tier.minZoom)
            .filter(filter)
            .iconImage(Exp(.get) { "icon" })
            .iconSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15.5; 0.72; 18; 0.9; 20; 1 })
            .textField(Exp(.get) { "name" })
            .textFont(["DIN Pro Medium", "Arial Unicode MS Regular"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 16; 10.5; 19; 13 })
            // Beside the icon on whichever side has room, as Apple and Standard place names.
            .textVariableAnchor([.left, .right, .top, .bottom])
            .textRadialOffset(1.05)
            .textMaxWidth(7)
            .textJustify(.auto)
            .textColor(Exp(.toColor) { Exp(.get) { "text" } })
            .textHaloColor(content.isDark ? UIColor(red: 0.13, green: 0.15, blue: 0.21, alpha: 0.95)
                                          : UIColor(white: 1, alpha: 0.95))
            .textHaloWidth(1.4)
            // A name that doesn't fit leaves its icon, so the place still shows; an icon that
            // doesn't fit takes its name with it.
            .textOptional(true)
            .iconAllowOverlap(false)
            .textAllowOverlap(false)
            .symbolSortKey(Exp(.get) { "rank" })
            .iconEmissiveStrength(1)
            .textEmissiveStrength(1)
            .slot(.top)
    }

    /// Airport gate tags: black on Apple's yellow, the most legible label on the plan and placed
    /// first. A gate whose floor isn't mapped shows on every floor, outlined rather than solid.
    private var gateLayer: SymbolLayer {
        let prefix = content.prefix
        var filter = Exp(.all) { Exp(.eq) { Exp(.get) { "gate" }; true }; Self.onFloor(phase.current) }
        if let hiddenID {
            filter = Exp(.all) { filter; Exp(.neq) { Exp(.get) { "id" }; hiddenID } }
        }
        return SymbolLayer(id: "\(prefix)-gates", source: "\(prefix)-places")
            .minZoom(15)
            .filter(filter)
            .iconImage(Exp(.get) { "icon" })
            .iconTextFit(.both)
            .iconTextFitPadding(UIEdgeInsets(top: 2, left: 5, bottom: 2, right: 5))
            .textField(Exp(.get) { "name" })
            .textFont(["DIN Pro Bold", "Arial Unicode MS Bold"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 11; 17; 12.5; 19; 14 })
            .textColor(Exp(.toColor) { Exp(.get) { "text" } })
            .textAllowOverlap(false)
            .iconAllowOverlap(false)
            .textOptional(false)
            .symbolSortKey(Exp(.get) { "rank" })
            .iconEmissiveStrength(1)
            .textEmissiveStrength(1)
            .slot(.top)
    }

    // MARK: Content

    static let everyFloor = "*"

    static func floorToken(_ level: Double) -> String { ",\(levelText(level)),"}

    static func floorsValue(_ levels: [Double]) -> String {
        levels.isEmpty ? everyFloor : "," + levels.map(levelText).joined(separator: ",") + ","
    }

    private static func levelText(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    /// The plan and places of one venue, every floor, built once (`IndoorViewModel.planContent`).
    /// `everyFloor` puts every place on every floor: a mall with no plan, the places around an
    /// airport.
    nonisolated static func content(features: [IndoorFeature], pois: [IndoorPOI], isAirport: Bool,
                                    isDark: Bool, key: String, prefix: String, everyFloor allFloors: Bool = false) -> Content {
        let palette = isDark ? IndoorPlanPalette.dark : IndoorPlanPalette.light
        var shapes: [Feature] = []
        for feature in features {
            // A room or corridor mapped with no floor could be on any of them: left off, as a shop
            // with no floor is. Only the venue's outline is under every floor.
            guard feature.kind == .footprint || !feature.levels.isEmpty,
                  let style = shapeStyle(feature, isAirport: isAirport, palette: palette) else { continue }
            let ring = feature.coordinates
            var shape: Feature
            if feature.isArea || feature.kind == .footprint {
                guard ring.count >= 4 else { continue }
                shape = Feature(geometry: .polygon(Polygon([ring])))
            } else {
                guard ring.count >= 2 else { continue }
                shape = Feature(geometry: .lineString(LineString(ring)))
            }
            shape.identifier = .string("\(feature.id)")
            shape.properties = [
                // The footprint is under every floor of its building.
                "floors": .string(feature.kind == .footprint ? everyFloor : floorsValue(feature.levels)),
                "fill": .string(style.fill),
                "stroke": .string(style.stroke),
                "width": .number(style.width),
                "order": .number(style.order),
            ]
            shapes.append(shape)
        }
        var images: [String: PlanImage] = [:]
        var places: [Feature] = []
        for poi in pois {
            let isGate = poi.category == .gate
            // A gate mapped with no floor is still at its stand, so it shows on every floor; any
            // other place with no floor is left to the directory.
            guard allFloors || isGate || !poi.floors.isEmpty else { continue }
            let icon = isGate ? gateImage(floorKnown: !poi.floors.isEmpty, prefix: prefix)
                              : discImage(for: poi, prefix: prefix)
            guard let icon else { continue }
            images[icon.id] = icon
            var place = Feature(geometry: .point(Point(poi.coordinate)))
            place.identifier = .string(poi.id)
            let tier = Tier.of(poi)
            place.properties = [
                "id": .string(poi.id),
                "name": .string(poi.mapLabel),
                "icon": .string(icon.id),
                "gate": .boolean(isGate),
                "tier": .number(Double(tier.rawValue)),
                "floors": .string(allFloors ? everyFloor : floorsValue(poi.floors)),
                "text": .string(isGate ? (poi.floors.isEmpty ? palette.gateHex : "#000000")
                                       : palette.textHex(for: poi.category)),
                "rank": .number(rank(poi)),
            ]
            places.append(place)
        }
        return Content(key: key, prefix: prefix, shapes: shapes, places: places,
                       images: images.values.sorted { $0.id < $1.id }, isDark: isDark)
    }

    /// Lower places first: within a tier, prominent places, then those whose floor is known.
    static func rank(_ poi: IndoorPOI) -> Double {
        if poi.category == .gate { return poi.floors.isEmpty ? 1 : 0 }
        let base: Double = switch poi.category {
        case .food, .shop, .lounge, .attraction: 10
        case .security, .checkIn, .baggage, .transit, .ground, .parking: 12
        case .restroom, .info: 20
        default: 30
        }
        return base + (poi.isProminent ? 0 : 4) + (poi.floorIsGuess ? 2 : 0)
    }

    struct ShapeStyle: Equatable {
        let fill: String
        let stroke: String
        let width: Double
        let order: Double
    }

    /// A shape's fill and outline: Apple's pale grey venue, white corridors, and rooms tinted by
    /// what they are (food orange, shops gold, restrooms blue, security red, lounges violet).
    static func shapeStyle(_ feature: IndoorFeature, isAirport: Bool, palette: IndoorPlanPalette) -> ShapeStyle? {
        switch feature.kind {
        case .landside, .gate: return nil
        case .footprint:
            return ShapeStyle(fill: palette.footprint, stroke: palette.footprintEdge, width: 2.2, order: 0)
        case .area:
            return ShapeStyle(fill: palette.area, stroke: palette.wall, width: 0.8, order: 1)
        case .corridor:
            return ShapeStyle(fill: palette.corridor, stroke: palette.wall, width: 0.6, order: 2)
        case .wall:
            return ShapeStyle(fill: palette.wall, stroke: palette.wall, width: 1.2, order: 5)
        case .stairs:
            return ShapeStyle(fill: palette.stairs, stroke: palette.stairs, width: 1.6, order: 6)
        case .room, .shop, .amenity:
            guard feature.isArea else {
                return ShapeStyle(fill: palette.wall, stroke: palette.wall, width: 1, order: 5)
            }
            let category = feature.kind == .room && feature.subtype == nil
                ? (isAirport ? feature.name.flatMap(IndoorPOI.airportService(named:)) : nil)
                : IndoorPOI.category(osmKind: feature.kind, subtype: feature.subtype, name: feature.name, isAirport: isAirport)
            let tint = palette.room(for: category)
            return ShapeStyle(fill: tint.fill, stroke: tint.stroke, width: 1, order: 3)
        }
    }

    // MARK: Images

    /// An icon the layers use: a place's disc or a gate's plate.
    struct PlanImage: Identifiable {
        let id: String
        let image: UIImage
        var contentInsets: UIEdgeInsets = .zero
    }

    nonisolated(unsafe) private static let imageCache = NSCache<NSString, UIImage>()

    private static func cached(_ id: String, _ draw: () -> UIImage?) -> UIImage? {
        if let image = imageCache.object(forKey: id as NSString) { return image }
        guard let image = draw() else { return nil }
        imageCache.setObject(image, forKey: id as NSString)
        return image
    }

    /// Apple's place badge: a coloured disc with a white glyph.
    static func discImage(for poi: IndoorPOI, prefix: String) -> PlanImage? {
        let symbol = IndoorPOIStyle.symbol(for: poi)
        let key = "disc-\(poi.category.rawValue)-\(symbol)"
        let colour = UIColor(IndoorPOIStyle.color(for: poi.category))
        let image = cached(key) {
            let size: CGFloat = 24
            let configuration = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
            guard let glyph = (UIImage(systemName: symbol, withConfiguration: configuration)
                               ?? UIImage(systemName: "circle.fill", withConfiguration: configuration))?
                .withTintColor(.white, renderingMode: .alwaysOriginal) else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { _ in
                let rect = CGRect(x: 1.5, y: 1.5, width: size - 3, height: size - 3)
                colour.setFill()
                UIBezierPath(ovalIn: rect).fill()
                UIColor.white.withAlphaComponent(0.95).setStroke()
                let ring = UIBezierPath(ovalIn: rect.insetBy(dx: 0.6, dy: 0.6))
                ring.lineWidth = 1.4
                ring.stroke()
                let fit = min(1, 12.5 / max(glyph.size.width, glyph.size.height))
                let glyphSize = CGSize(width: glyph.size.width * fit, height: glyph.size.height * fit)
                glyph.draw(in: CGRect(x: (size - glyphSize.width) / 2, y: (size - glyphSize.height) / 2,
                                      width: glyphSize.width, height: glyphSize.height))
            }
        }
        return image.map { PlanImage(id: "\(prefix)-\(key)", image: $0) }
    }

    /// The gate tag's plate, stretched around its text (`iconTextFit`): solid yellow when the
    /// gate's floor is known, a dark plate with a yellow edge when it shows on every floor.
    static func gateImage(floorKnown: Bool, prefix: String) -> PlanImage? {
        let key = floorKnown ? "gate" : "gate-unfloored"
        let image = cached(key) {
            let size = CGSize(width: 18, height: 18), radius: CGFloat = 4.5
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 0.75)
                let plate = UIBezierPath(roundedRect: rect, cornerRadius: radius)
                let yellow = UIColor(IndoorPOIStyle.color(for: .gate))
                (floorKnown ? yellow : UIColor.black.withAlphaComponent(0.72)).setFill()
                plate.fill()
                (floorKnown ? UIColor.black.withAlphaComponent(0.18) : yellow).setStroke()
                plate.lineWidth = floorKnown ? 0.75 : 1.5
                plate.stroke()
            }
            // Only the middle stretches: the rounded corners keep their shape at any text width.
            return drawn.resizableImage(withCapInsets: UIEdgeInsets(top: 6, left: 6, bottom: 6, right: 6), resizingMode: .stretch)
        }
        return image.map { PlanImage(id: "\(prefix)-\(key)", image: $0, contentInsets: UIEdgeInsets(top: 3, left: 4, bottom: 3, right: 4)) }
    }
}

/// The plan's colours, as hex strings the layers read from each shape (`Exp(.toColor)`).
struct IndoorPlanPalette {
    let footprint, footprintEdge, area, corridor, wall, stairs, gateHex: String
    let rooms: [IndoorPOI.Category: (fill: String, stroke: String)]
    let plainRoom: (fill: String, stroke: String)
    let texts: [IndoorPOI.Category: String]
    let plainText: String

    func room(for category: IndoorPOI.Category?) -> (fill: String, stroke: String) {
        category.flatMap { rooms[$0] } ?? plainRoom
    }

    func textHex(for category: IndoorPOI.Category) -> String { texts[category] ?? plainText }

    static let light = IndoorPlanPalette(
        footprint: "#EEEEF2", footprintEdge: "#B9BAC4", area: "#E9E9EE", corridor: "#FCFCFD",
        wall: "#C4C5CE", stairs: "#F0A040", gateHex: "#F2C200",
        rooms: [
            .food: ("#FCE6D6", "#EDB48E"), .shop: ("#FBF0CF", "#E5C766"), .restroom: ("#DFE8FB", "#9DB5EA"),
            .lounge: ("#ECE3FA", "#B9A1E6"), .security: ("#F9DFE1", "#E3A0A6"), .checkIn: ("#DFE7F3", "#9EB3D3"),
            .baggage: ("#EDE5DB", "#C3AE96"), .transit: ("#DCE6FB", "#93ADE6"), .attraction: ("#F1E2F8", "#C99BE0"),
            .info: ("#DFE8FB", "#9DB5EA"), .ground: ("#D9F0EE", "#8CCBC4"), .parking: ("#DCE6FB", "#93ADE6"),
        ],
        plainRoom: ("#E3E3E9", "#C4C5CE"),
        texts: [
            .food: "#B4530F", .shop: "#8A6400", .lounge: "#6B44B8", .attraction: "#7E3AA6", .security: "#B3262F",
            .restroom: "#3159B5", .transit: "#2253C2", .info: "#3159B5", .ground: "#11756F", .parking: "#2D5BB8",
            .checkIn: "#3F5F8F", .baggage: "#6E5638",
        ],
        plainText: "#4A4A52")

    static let dark = IndoorPlanPalette(
        footprint: "#4E576B", footprintEdge: "#8E98AE", area: "#59627A", corridor: "#727C95",
        wall: "#8F99B0", stairs: "#E0963A", gateHex: "#FFD21A",
        rooms: [
            .food: ("#6E5A55", "#C48A66"), .shop: ("#6B6650", "#C2A852"), .restroom: ("#4F5F86", "#8099D6"),
            .lounge: ("#5E5583", "#9F87D6"), .security: ("#6E5263", "#C9808A"), .checkIn: ("#52627F", "#8A9FC4"),
            .baggage: ("#625C5A", "#A99680"), .transit: ("#4D6088", "#7E9BDA"), .attraction: ("#63527D", "#B08ACB"),
            .info: ("#4F5F86", "#8099D6"), .ground: ("#4A6A72", "#6FB4AD"), .parking: ("#4D6088", "#7E9BDA"),
        ],
        plainRoom: ("#5B647B", "#8F99B0"),
        texts: [
            .food: "#FFB27A", .shop: "#FFD866", .lounge: "#C9B3FF", .attraction: "#E3B0FF", .security: "#FF9AA1",
            .restroom: "#A9C2FF", .transit: "#9DBBFF", .info: "#A9C2FF", .ground: "#7FDCD3", .parking: "#9DBBFF",
            .checkIn: "#B5C8E8", .baggage: "#DCC6AA",
        ],
        plainText: "#EEF0F5")
}
