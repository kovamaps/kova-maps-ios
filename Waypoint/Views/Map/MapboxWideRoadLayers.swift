import MapboxMaps
import OSLog
import UIKit

/// Wider roads for a drive, the way Google's driving map draws them.
///
/// Mapbox Standard draws a side street a few points wide even right above it, and its widths
/// can't be configured. So on a drive the same roads are drawn again underneath Standard's,
/// wider and in the same colour: Standard's own road, its markings and its labels sit on top,
/// and ours shows on either side as the rest of the carriageway. Standard's thin edge line
/// stays where it was, and reads as the line along the side of the road.
enum MapboxWideRoadLayers {
    static let sourceID = "kova-wide-roads"
    static let layerID = "kova-wide-roads-lines"

    /// How wide each kind of road is drawn at zoom 18, in points; other zooms scale from it.
    /// Motorways and trunk roads are left as they are: Standard already draws them broad.
    static let kinds: [(classes: [String], width: Double)] = [
        (["primary", "secondary"], 62),
        (["tertiary", "primary_link", "secondary_link", "tertiary_link"], 50),
        (["street", "street_limited"], 42),
    ]

    /// `scale` multiplies every width: the car screen looks further ahead, so the same road is
    /// fewer points across there and is widened more to read at a glance.
    static func sync(on map: MapboxMap, enabled: Bool, color: UIColor, scale: Double = 1) {
        do {
            let ids = kinds.indices.map { "\(layerID)-\($0)" }
            guard enabled else {
                for id in ids where map.layerExists(withId: id) { try map.removeLayer(withId: id) }
                if map.sourceExists(withId: sourceID) { try map.removeSource(withId: sourceID) }
                return
            }
            if !map.sourceExists(withId: sourceID) {
                var source = VectorSource(id: sourceID)
                source.url = "mapbox://mapbox.mapbox-streets-v8"
                try map.addSource(source)
            }
            for (index, kind) in kinds.enumerated() {
                let id = ids[index]
                let width = kind.width * scale
                if map.layerExists(withId: id) {
                    try map.setLayerProperty(for: id, property: "line-color", value: StyleColor(color).rawValue)
                    continue
                }
                var line = LineLayer(id: id, source: sourceID)
                line.sourceLayer = "road"
                line.slot = .bottom
                line.minZoom = 14.5
                line.filter = Exp(.all) {
                    Exp(.match) { Exp(.get) { "class" }; kind.classes; true; false }
                    Exp(.neq) { Exp(.get) { "structure" }; "tunnel" }
                }
                line.lineCap = .constant(.round)
                line.lineJoin = .constant(.round)
                line.lineColor = .constant(StyleColor(color))
                // Drawn exactly as given, whatever the light: the colours are Standard's own roads
                // as they come out under each light, so shading them again would darken them twice.
                line.lineEmissiveStrength = .constant(1)
                // Roads double in width with each zoom level, as the ground does.
                line.lineWidth = .expression(Exp(.interpolate) {
                    Exp(.exponential) { 2 }; Exp(.zoom)
                    14.5; width / 11.3
                    18; width
                    20; width * 4
                })
                // Comes in over half a zoom level instead of popping.
                line.lineOpacity = .expression(Exp(.interpolate) {
                    Exp(.linear); Exp(.zoom)
                    14.5; 0
                    15; 1
                })
                try map.addLayer(line)
            }
        } catch {
            Logger.mapStyle.error("Wide road layers failed: \(error.localizedDescription)")
        }
    }
}

/// The colour Standard's own roads come out as under each of its lights, measured off the
/// screen on a drive (build 19, Standard's default theme).
enum MapboxWideRoadLook {
    static func color(for preset: StandardLightPreset) -> UIColor {
        switch preset {
        case .dawn: UIColor(red: 192 / 255, green: 189 / 255, blue: 198 / 255, alpha: 1)
        case .dusk: UIColor(red: 135 / 255, green: 138 / 255, blue: 159 / 255, alpha: 1)
        case .night: UIColor(red: 126 / 255, green: 132 / 255, blue: 153 / 255, alpha: 1)
        default: UIColor(red: 189 / 255, green: 198 / 255, blue: 216 / 255, alpha: 1)
        }
    }
}
