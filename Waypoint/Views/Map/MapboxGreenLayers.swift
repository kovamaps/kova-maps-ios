import MapboxMaps
import OSLog
import UIKit

/// The green ground of `GreenCoverService`: one picture per map tile, laid flat under the
/// roads. Added by hand, like the trees, so a redraw never compares them.
enum MapboxGreenLayers {
    static let prefix = "kova-green-"
    /// Comes in where a single wood is big enough to see.
    static let minimumZoom = 12.5

    static func sync(on map: MapboxMap, cover: GreenCover?) {
        // Each tile on its own: one the style refuses (a picture still decoding, a source going
        // away) used to end the pass there and leave the tiles after it bare.
        func attempt(_ edit: () throws -> Void) {
            do { try edit() } catch { Logger.mapStyle.error("Green layer failed: \(error.localizedDescription)") }
        }
        let wanted = Dictionary(uniqueKeysWithValues: (cover?.patches ?? []).map { (prefix + $0.key, $0) })
        for layer in map.allLayerIdentifiers where layer.id.hasPrefix(prefix) && wanted[layer.id] == nil {
            attempt {
                try map.removeLayer(withId: layer.id)
                if map.sourceExists(withId: layer.id) { try map.removeSource(withId: layer.id) }
            }
        }
        for (id, patch) in wanted where !map.layerExists(withId: id) {
            attempt {
                if !map.sourceExists(withId: id) {
                    var source = ImageSource(id: id)
                    let northWest = TreeCoverService.coordinate(tileX: Double(patch.x), tileY: Double(patch.y))
                    let southEast = TreeCoverService.coordinate(tileX: Double(patch.x + 1), tileY: Double(patch.y + 1))
                    source.coordinates = [[northWest.longitude, northWest.latitude], [southEast.longitude, northWest.latitude],
                                          [southEast.longitude, southEast.latitude], [northWest.longitude, southEast.latitude]]
                    try map.addSource(source)
                    try map.updateImageSource(withId: id, image: UIImage(cgImage: patch.image))
                }
                var layer = RasterLayer(id: id, source: id)
                layer.slot = .bottom
                layer.minZoom = minimumZoom
                layer.rasterFadeDuration = .constant(0)
                layer.rasterResampling = .constant(.linear)
                // Partly its own colour: left wholly to the night light the green went near black
                // and read as a stain; Apple's night woods are a clear dark green.
                layer.rasterEmissiveStrength = .constant(0.3)
                layer.rasterOpacity = .expression(Exp(.interpolate) {
                    Exp(.linear); Exp(.zoom)
                    minimumZoom; 0
                    minimumZoom + 0.7; 1
                })
                try map.addLayer(layer)
            }
        }
    }
}
