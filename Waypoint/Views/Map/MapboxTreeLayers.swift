import MapboxMaps
import OSLog
import UIKit

/// Our own trees (see `TreeCoverService`), drawn as 3D blocks among Mapbox's buildings.
///
/// Added to the style by hand, like the traffic layers: the trees change only when the map has
/// moved a couple of hundred metres, and declared as content they would be compared on every
/// redraw.
enum MapboxTreeLayers {
    static let sourceID = "kova-trees"
    static let layerID = "kova-trees-blocks"
    /// Trees come in where Mapbox's own 3D buildings do.
    static let minimumZoom = 15.0

    static let crown = UIColor(red: 0.40, green: 0.64, blue: 0.35, alpha: 1)
    static let crownDark = UIColor(red: 0.31, green: 0.55, blue: 0.30, alpha: 1)
    static let crownLight = UIColor(red: 0.50, green: 0.70, blue: 0.40, alpha: 1)
    static let trunk = UIColor(red: 0.47, green: 0.37, blue: 0.27, alpha: 1)

    /// Shows `cover`, or removes the layer when there is none. Safe to call again after a
    /// style reload, which drops every layer added by hand. `minimumZoom` is where the trees
    /// come in; the car screen looks further ahead than the phone and passes a lower one.
    static func sync(on map: MapboxMap, cover: TreeCover?, minimumZoom: Double = minimumZoom) {
        do {
            guard let cover else {
                if map.layerExists(withId: layerID) { try map.removeLayer(withId: layerID) }
                if map.sourceExists(withId: sourceID) { try map.removeSource(withId: sourceID) }
                return
            }
            if map.sourceExists(withId: sourceID) {
                map.updateGeoJSONSource(withId: sourceID, geoJSON: .featureCollection(cover.shapes))
            } else {
                var source = GeoJSONSource(id: sourceID)
                source.data = .featureCollection(cover.shapes)
                source.maxzoom = 16
                // A crown is a few metres across: any simplifying would turn hexagons to slivers.
                source.tolerance = 0
                try map.addSource(source)
            }
            guard !map.layerExists(withId: layerID) else { return }
            var layer = FillExtrusionLayer(id: layerID, source: sourceID)
            layer.minZoom = minimumZoom
            layer.slot = .middle
            layer.fillExtrusionBase = .expression(Exp(.get) { "b" })
            layer.fillExtrusionHeight = .expression(Exp(.get) { "h" })
            layer.fillExtrusionColor = .expression(Exp(.match) {
                Exp(.get) { "k" }
                TreeCoverService.Kind.trunk; trunk
                TreeCoverService.Kind.crownDark; crownDark
                TreeCoverService.Kind.crownLight; crownLight
                crown
            })
            // Fades in over half a zoom level, as Mapbox's buildings do, instead of popping.
            layer.fillExtrusionOpacity = .expression(Exp(.interpolate) {
                Exp(.linear); Exp(.zoom)
                minimumZoom; 0
                minimumZoom + 0.4; 1
            })
            layer.fillExtrusionAmbientOcclusionIntensity = .constant(0.35)
            layer.fillExtrusionVerticalGradient = .constant(true)
            try map.addLayer(layer)
        } catch {
            Logger.mapStyle.error("Tree layers failed: \(error.localizedDescription)")
        }
    }
}
