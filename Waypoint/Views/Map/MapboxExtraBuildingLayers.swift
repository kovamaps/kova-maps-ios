import MapboxMaps
import OSLog
import UIKit

/// Draws the buildings Mapbox lacks (`BuildingFootprintService`) so they sit among its own.
///
/// On the phone they stand up, from the zoom where Standard's buildings do and in its wall
/// colour, lit by the same light, so a street of houses reads as one map. The car's screen
/// does what it does with Mapbox's own (`MapboxBuildingShapes`): flat shapes under the roads
/// while the view is wide, giving way to standing ones over the same stretch of zoom, so in
/// town a house we added is not a flat stamp beside a 3D shop.
enum MapboxExtraBuildingLayers {
    static let sourceID = "kova-extra-buildings"
    /// Two layers with their own names: a fill and an extrusion take different properties.
    static let flatLayerID = "kova-extra-buildings-flat"
    static let standingLayerID = "kova-extra-buildings-3d"
    /// Where Standard's own buildings come in.
    static let minimumZoom = 15.0

    /// Standard's wall colour by day; the style's light darkens it at dusk and at night.
    static let wall = UIColor(red: 0.93, green: 0.91, blue: 0.87, alpha: 1)

    /// Day to night on the car: only the flat shapes' colour changes. Going through `sync`
    /// handed every house to the map again, and a car flips its light at each tunnel mouth.
    static func recolor(on map: MapboxMap, night: Bool) {
        guard map.layerExists(withId: flatLayerID) else { return }
        try? map.setLayerProperty(for: flatLayerID, property: "fill-color", value: StyleColor(MapboxBuildingShapes.color(night: night)).rawValue)
    }

    /// `car` adds the flat shapes for the wide driving view; `night` colours them, since they
    /// carry their own colour whatever the light.
    static func sync(on map: MapboxMap, buildings: ExtraBuildings?, car: Bool = false, night: Bool = false) {
        do {
            guard let buildings else {
                for id in [flatLayerID, standingLayerID] where map.layerExists(withId: id) { try map.removeLayer(withId: id) }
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
            // Where the car's flat shapes hand over to standing ones, as in `MapboxBuildingShapes`.
            let handover = (from: MapboxBuildingShapes.fadeOutFrom, to: MapboxBuildingShapes.fadeOutTo)
            if car {
                let fill = StyleColor(MapboxBuildingShapes.color(night: night))
                if map.layerExists(withId: flatLayerID) {
                    try map.setLayerProperty(for: flatLayerID, property: "fill-color", value: fill.rawValue)
                } else {
                    var layer = FillLayer(id: flatLayerID, source: sourceID)
                    layer.slot = .bottom
                    layer.minZoom = MapboxBuildingShapes.minimumZoom
                    layer.maxZoom = handover.to + 0.1
                    layer.fillColor = .constant(fill)
                    layer.fillEmissiveStrength = .constant(1)
                    layer.fillOpacity = .expression(Exp(.interpolate) {
                        Exp(.linear); Exp(.zoom)
                        MapboxBuildingShapes.minimumZoom; 0
                        MapboxBuildingShapes.minimumZoom + 0.5; 0.9
                        handover.from; 0.9
                        handover.to; 0
                    })
                    try map.addLayer(layer)
                }
            }
            guard !map.layerExists(withId: standingLayerID) else { return }
            let start = car ? handover.from : minimumZoom
            var layer = FillExtrusionLayer(id: standingLayerID, source: sourceID)
            layer.minZoom = start
            layer.slot = .middle
            layer.fillExtrusionHeight = .expression(Exp(.get) { "h" })
            layer.fillExtrusionColor = .constant(StyleColor(wall))
            // Fades in over the same stretch Standard's buildings do, instead of popping.
            layer.fillExtrusionOpacity = .expression(Exp(.interpolate) {
                Exp(.linear); Exp(.zoom)
                start; 0
                start + (car ? handover.to - handover.from : 0.3); 1
            })
            // Not on the car, whose map shares a thread with the phone's: the shading is a
            // second pass over every wall.
            if !car { layer.fillExtrusionAmbientOcclusionIntensity = .constant(0.3) }
            layer.fillExtrusionVerticalGradient = .constant(true)
            try map.addLayer(layer)
        } catch {
            Logger.mapStyle.error("Extra building layers failed: \(error.localizedDescription)")
        }
    }
}
