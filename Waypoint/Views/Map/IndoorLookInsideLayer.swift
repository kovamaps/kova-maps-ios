import CoreLocation
import MapboxMaps
import SwiftUI
import UIKit

/// Apple's zoomed-out venue label: the venue's icon and name with a small blue "Look Inside"
/// under it, so a terminal or a station reads as somewhere you can step into before its plan is
/// drawn. It fades out as the plan fades in (`IndoorPlanLayers.fadeIn`); a tap flies inside.
struct IndoorLookInsideLayer: MapboxMaps.MapContent {
    struct Spot: Equatable {
        let id: String
        let name: String
        let kind: KnownVenue.Kind
        let coordinate: CLLocationCoordinate2D

        static func == (a: Spot, b: Spot) -> Bool {
            a.id == b.id && a.name == b.name && a.kind == b.kind && a.coordinate.latitude == b.coordinate.latitude
                && a.coordinate.longitude == b.coordinate.longitude
        }
    }

    static let layerID = "waypoint-look-inside"
    /// From where the label shows to where the plan has taken over.
    static let zoomRange: (start: Double, end: Double) = (14.5, 17)
    /// The label itself goes as the plan comes in (`IndoorPlanLayers.fadeIn`): asking to look
    /// inside a terminal already open, it only covered the places in it.
    static let labelFade: (start: Double, end: Double) = (15.9, 16.4)

    /// `features(_:)`, made when the venues change: `body` runs on every SwiftUI pass of the map, and
    /// there are over 200 venues.
    let features: [Feature]
    let isDark: Bool
    var onSelect: @MainActor @Sendable (CLLocationCoordinate2D) -> Void = { _ in }

    var body: some MapboxMaps.MapContent {
        let select = onSelect
        ForEvery(KnownVenue.Kind.allCases, id: \.self) { kind in
            StyleImage(id: Self.imageID(kind), image: Self.badges[kind] ?? UIImage())
        }
        GeoJSONSource(id: Self.layerID)
            .data(.featureCollection(FeatureCollection(features: features)))
        SymbolLayer(id: Self.layerID, source: Self.layerID)
            .minZoom(Self.zoomRange.start)
            .maxZoom(Self.labelFade.end)
            .iconImage(Exp(.get) { "icon" })
            .iconSize(0.9)
            .textField(Exp(.format) {
                Exp(.get) { "name" }
                FormatOptions(textFont: .constant(["DIN Pro Bold", "Arial Unicode MS Bold"]))
                "\nLook Inside"
                FormatOptions(fontScale: .constant(0.85), textFont: .constant(["DIN Pro Medium", "Arial Unicode MS Regular"]),
                              textColor: .constant(StyleColor(isDark ? UIColor(red: 0.35, green: 0.62, blue: 1, alpha: 1)
                                                          : UIColor(red: 0.0, green: 0.45, blue: 0.95, alpha: 1))))
            })
            .textSize(12.5)
            .textAnchor(.left)
            .textJustify(.left)
            .textOffset(x: 1.1, y: 0)
            .textMaxWidth(10)
            .textColor(isDark ? UIColor(white: 0.96, alpha: 1) : UIColor(white: 0.15, alpha: 1))
            .textHaloColor(isDark ? UIColor(red: 0.1, green: 0.11, blue: 0.15, alpha: 0.95) : UIColor(white: 1, alpha: 0.95))
            .textHaloWidth(1.4)
            .iconOpacity(Self.fade)
            .textOpacity(Self.fade)
            .symbolSortKey(-2)
            .iconEmissiveStrength(1)
            .textEmissiveStrength(1)
            .slot(.top)
        TapInteraction(.layer(Self.layerID)) { feature, _ in
            guard case .point(let point) = feature.geometry else { return false }
            let coordinate = point.coordinates
            Task { @MainActor in select(coordinate) }
            return true
        }
    }

    private static var fade: Exp {
        Exp(.interpolate) { Exp(.linear); Exp(.zoom); zoomRange.start; 0; zoomRange.start + 0.3; 1; labelFade.start; 1; labelFade.end; 0 }
    }

    static func features(_ spots: [Spot]) -> [Feature] { spots.map(feature) }

    private static func feature(_ spot: Spot) -> Feature {
        var feature = Feature(geometry: .point(Point(spot.coordinate)))
        feature.identifier = .string(spot.id)
        feature.properties = ["name": .string(spot.name), "icon": .string(imageID(spot.kind))]
        return feature
    }

    /// The labels to show: Mapbox's terminals where its floor tiles have them ("JFK Terminal 4"
    /// reads "Terminal 4"), else each listed venue; an airport covered by its terminals isn't
    /// named again over them.
    static func spots(venues: [KnownVenue], structures: [MapboxIndoorStructure]) -> [Spot] {
        var seen = Set<String>()
        let terminals = structures.filter { !$0.name.isEmpty && !$0.name.localizedCaseInsensitiveContains("parking") }
            .compactMap { structure -> Spot? in
                let name = IndoorBrowseButton.shortName(structure.name)
                guard seen.insert(name).inserted else { return nil }
                return Spot(id: "s-\(structure.id)", name: name, kind: .airport, coordinate: structure.center)
            }
        let covered: (KnownVenue) -> Bool = { venue in
            let here = CLLocation(latitude: venue.center.latitude, longitude: venue.center.longitude)
            return terminals.contains {
                CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude).distance(from: here) <= venue.radius
            }
        }
        let others = venues.filter { !(($0.isAirport) && covered($0)) }.map { venue in
            Spot(id: "v-\(venue.name)", name: venue.isAirport ? venue.shortName : IndoorBrowseButton.shortName(venue.name),
                 kind: venue.kind, coordinate: venue.center)
        }
        return terminals + others
    }

    private static func imageID(_ kind: KnownVenue.Kind) -> String { "\(layerID)-\(kind.rawValue)" }

    /// Drawn once: `body` runs on every SwiftUI pass of the map.
    private static let badges: [KnownVenue.Kind: UIImage] = Dictionary(uniqueKeysWithValues:
        KnownVenue.Kind.allCases.map { ($0, badge(for: $0)) })

    /// Apple's venue badge: a rounded blue square with a white glyph.
    private static func badge(for kind: KnownVenue.Kind) -> UIImage {
        let symbol = switch kind {
        case .airport: "airplane"
        case .station: "tram.fill"
        case .mall: "bag.fill"
        case .other: "building.2.fill"
        }
        let size: CGFloat = 22
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { _ in
            let rect = CGRect(x: 1, y: 1, width: size - 2, height: size - 2)
            UIColor(red: 0.0, green: 0.48, blue: 1, alpha: 1).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: 5).fill()
            UIColor.white.setStroke()
            let ring = UIBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4.5)
            ring.lineWidth = 1
            ring.stroke()
            let configuration = UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)
            if let glyph = UIImage(systemName: symbol, withConfiguration: configuration)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                glyph.draw(in: CGRect(x: (size - glyph.size.width) / 2, y: (size - glyph.size.height) / 2,
                                      width: glyph.size.width, height: glyph.size.height))
            }
        }
    }
}


