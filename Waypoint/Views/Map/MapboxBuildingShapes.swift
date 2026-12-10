import MapboxMaps
import UIKit

/// Flat building shapes for the car's map, from further out than Mapbox's own.
///
/// Apple's and Google's car maps both show the shapes of buildings while driving. Mapbox's
/// Standard style draws its buildings only from about zoom 15, and the car's driving view sits
/// at 14 to 15, so the car's map showed roads over bare ground. These are the same buildings
/// (Mapbox's street data), drawn flat under the roads from zoom 14 and faded out by 15.7, where
/// Standard's own 3D ones have taken over. Flat fills are cheap next to anything extruded.
enum MapboxBuildingShapes {
    private static let sourceID = "kova-building-shapes"
    static let layerID = "kova-building-shapes"
    /// From zoom 14: further out a house is a pixel or two, and thousands of them are specks.
    static let minimumZoom = 14.0
    /// Over this stretch the flat shapes give way to the standing buildings.
    static let fadeOutFrom = 15.2
    static let fadeOutTo = 15.7

    /// The fill for each light: a shade off the ground, so the shapes read without shouting.
    static func color(night: Bool) -> UIColor {
        night ? UIColor(red: 0.20, green: 0.22, blue: 0.27, alpha: 1) : UIColor(red: 0.87, green: 0.86, blue: 0.83, alpha: 1)
    }

    static func sync(on map: MapboxMap, enabled: Bool, night: Bool) {
        do {
            guard enabled else {
                if map.layerExists(withId: layerID) { try map.removeLayer(withId: layerID) }
                if map.sourceExists(withId: sourceID) { try map.removeSource(withId: sourceID) }
                return
            }
            let fill = StyleColor(color(night: night))
            if map.layerExists(withId: layerID) {
                try map.setLayerProperty(for: layerID, property: "fill-color", value: fill.rawValue)
                return
            }
            if !map.sourceExists(withId: sourceID) {
                var source = VectorSource(id: sourceID)
                source.url = "mapbox://mapbox.mapbox-streets-v8"
                try map.addSource(source)
            }
            var layer = FillLayer(id: layerID, source: sourceID)
            layer.sourceLayer = "building"
            layer.slot = .bottom
            layer.minZoom = minimumZoom
            layer.maxZoom = fadeOutTo + 0.1
            layer.fillColor = .constant(fill)
            // Its own colour whatever the light, as the green ground and the route are.
            layer.fillEmissiveStrength = .constant(1)
            layer.fillOpacity = .expression(Exp(.interpolate) {
                Exp(.linear); Exp(.zoom)
                minimumZoom; 0
                minimumZoom + 0.5; 0.9
                fadeOutFrom; 0.9
                fadeOutTo; 0
            })
            try map.addLayer(layer)
        } catch {
            // Decoration only: the map is right without it.
        }
    }
}
