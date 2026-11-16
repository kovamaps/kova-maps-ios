import MapboxMaps
import OSLog
import UIKit

/// Draws the buildings Mapbox lacks (`BuildingFootprintService`) so they sit among its own.
///
/// On the phone they stand up, from the zoom where Standard's buildings do and in its wall
/// colour, lit by the same light, so a street of houses reads as one map. On the car's screen
/// they are flat shapes under the roads, to match `MapboxBuildingShapes`.
enum MapboxExtraBuildingLayers {
    static let sourceID = "kova-extra-buildings"
    static let layerID = "kova-extra-buildings"
    /// Where Standard's own buildings come in.
    static let minimumZoom = 15.0

    /// Standard's wall colour by day; the style's light darkens it at dusk and at night.
    static let wall = UIColor(red: 0.93, green: 0.91, blue: 0.87, alpha: 1)

    /// `flat` is the car's look; `night` only matters there, where the shapes carry their own colour.
    static func sync(on map: MapboxMap, buildings: ExtraBuildings?, flat: Bool = false, night: Bool = false) {
        do {
            guard let buildings else {
                if map.layerExists(withId: layerID) { try map.removeLayer(withId: layerID) }
                if map.sourceExists(withId: sourceID) { try map.removeSource(withId: sourceID) }
                return
            }
            if map.sourceExists(withId: sourceID) {
                map.updateGeoJSONSource(withId: sourceID, geoJSON: .featureCollection(buildings.shapes))
            } else {
                var source = GeoJSONSource(id: sourceID)
                source.data = .featureCollection(buildings.shapes)
                source.maxzoom = 16
                // A house is ten metres across: simplifying would bend its corners.
                source.tolerance = 0
                try map.addSource(source)
            }
            if flat {
                let fill = StyleColor(MapboxBuildingShapes.color(night: night))
                if map.layerExists(withId: layerID) {
                    try map.setLayerProperty(for: layerID, property: "fill-color", value: fill.rawValue)
                    return
                }
                var layer = FillLayer(id: layerID, source: sourceID)
                layer.slot = .bottom
                layer.minZoom = 13
                layer.fillColor = .constant(fill)
                layer.fillEmissiveStrength = .constant(1)
                layer.fillOpacity = .expression(Exp(.interpolate) {
                    Exp(.linear); Exp(.zoom)
                    13; 0
                    13.5; 0.9
                })
                try map.addLayer(layer)
                return
            }
            guard !map.layerExists(withId: layerID) else { return }
            var layer = FillExtrusionLayer(id: layerID, source: sourceID)
            layer.minZoom = minimumZoom
            layer.slot = .middle
            layer.fillExtrusionHeight = .expression(Exp(.get) { "h" })
            layer.fillExtrusionColor = .constant(StyleColor(wall))
            // Fades in over the same stretch Standard's buildings do, instead of popping.
            layer.fillExtrusionOpacity = .expression(Exp(.interpolate) {
                Exp(.linear); Exp(.zoom)
                minimumZoom; 0
                minimumZoom + 0.3; 1
            })
            layer.fillExtrusionAmbientOcclusionIntensity = .constant(0.3)
            layer.fillExtrusionVerticalGradient = .constant(true)
            try map.addLayer(layer)
        } catch {
            Logger.mapStyle.error("Extra building layers failed: \(error.localizedDescription)")
        }
    }
}
