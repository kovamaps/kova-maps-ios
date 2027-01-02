import Combine
import CoreLocation
import MapboxMaps
import OSLog
import SwiftUI
import UIKit

/// What the map draws of the live cameras, compared by revision so an unchanged set costs nothing.
struct LiveCameraMarks: Equatable {
    /// Every camera, as counts and dots. Empty on a drive, which marks only its own.
    var all: [LiveCamera] = []
    var revision = 0
    /// Those in the strip, as pins.
    var shown: [LiveCamera] = []
    /// The one whose picture is open.
    var open: LiveCamera?
    var isDrive = false

    static func == (a: Self, b: Self) -> Bool {
        a.revision == b.revision && a.all.isEmpty == b.all.isEmpty && a.isDrive == b.isDrive
            && a.open?.id == b.open?.id && a.shown.map(\.id) == b.shown.map(\.id)
    }

    var isEmpty: Bool { all.isEmpty && shown.isEmpty && open == nil }
}

/// Draws the live cameras: counts that open up when tapped, a small dot for each camera once its
/// streets fill the screen, and a pin only for those whose pictures are in the strip. Added by hand,
/// like the camera pins, so thousands of them rebuild nothing on the screen.
@MainActor
final class MapboxLiveCameraLayers {
    static let clusterSource = "kova-live-cameras"
    private static let shownSource = "kova-live-cameras-shown"
    static let countLayer = "kova-live-camera-counts"
    private static let countTextLayer = "kova-live-camera-count-text"
    private static let dotLayer = "kova-live-camera-dots"
    private static let pinLayer = "kova-live-camera-pins", openLayer = "kova-live-camera-open"
    /// Bottom to top.
    private static let layerIDs = [dotLayer, countLayer, countTextLayer, pinLayer, openLayer]
    /// The layers whose features are one camera each.
    static let cameraLayerIDs = [openLayer, pinLayer, dotLayer]
    private static let puckLayer = "waypoint-puck"

    private var map: MapboxMap?
    private var marks = LiveCameraMarks()
    private var styleLoads: AnyCancelable?
    private var drawnRevision: Int?

    private static func attempt(_ edit: () throws -> Void, line: Int = #line) {
        do { try edit() } catch { Logger.mapStyle.error("Live camera style edit failed (line \(line)): \(error.localizedDescription)") }
    }

    func install(on map: MapboxMap?) {
        guard self.map !== map else { return }
        self.map = map
        drawnRevision = nil
        // A new style has none of these layers.
        styleLoads = map?.onStyleLoaded.observe { [weak self] _ in
            self?.drawnRevision = nil
            self?.draw()
        }
        if !marks.isEmpty { draw() }
    }

    func set(_ marks: LiveCameraMarks) {
        guard marks != self.marks else { return }
        self.marks = marks
        draw()
    }

    private func draw() {
        guard let map else { return }
        guard !marks.isEmpty else {
            for id in Self.layerIDs where map.layerExists(withId: id) { Self.attempt { try map.removeLayer(withId: id) } }
            for id in [Self.clusterSource, Self.shownSource] where map.sourceExists(withId: id) { Self.attempt { try map.removeSource(withId: id) } }
            drawnRevision = nil
            return
        }
        // Nothing to add to before the style is in: `onStyleLoaded` draws then.
        guard map.isStyleLoaded || map.sourceExists(withId: Self.shownSource) else { return }
        for isOpen in [false, true] where !map.imageExists(withId: Self.imageID(isOpen: isOpen)) {
            if let image = Self.pin(isOpen: isOpen) { Self.attempt { try map.addImage(image, id: Self.imageID(isOpen: isOpen)) } }
        }
        // Thousands of points: handed over only when they change.
        let revision = marks.all.isEmpty ? -1 : marks.revision
        if drawnRevision != revision || !map.sourceExists(withId: Self.clusterSource) {
            put(marks.all, in: Self.clusterSource, clusters: true, on: map)
            drawnRevision = revision
        }
        put(marks.shown.filter { $0.id != marks.open?.id }, in: Self.shownSource, clusters: false, on: map)
        let below: LayerPosition? = map.layerExists(withId: Self.puckLayer) ? .below(Self.puckLayer) : nil
        for spec in Self.specs(openID: marks.open?.id, isDrive: marks.isDrive) {
            guard let id = spec["id"] as? String else { continue }
            if map.layerExists(withId: id) {
                if id == Self.pinLayer {
                    Self.attempt { try map.setLayerProperty(for: id, property: "icon-allow-overlap", value: !marks.isDrive) }
                    Self.attempt { try map.setLayerProperty(for: id, property: "minzoom", value: marks.isDrive ? 0 : LiveCamerasModel.picturesZoom - 0.5) }
                }
            } else {
                Self.attempt { try map.addLayer(with: spec, layerPosition: below) }
            }
        }
    }

    private func put(_ cameras: [LiveCamera], in source: String, clusters: Bool, on map: MapboxMap) {
        var features = cameras.map { Self.feature($0) }
        if !clusters, let open = marks.open { features.append(Self.feature(open, isOpen: true)) }
        let data = FeatureCollection(features: features)
        if map.sourceExists(withId: source) {
            map.updateGeoJSONSource(withId: source, geoJSON: .featureCollection(data))
            return
        }
        var new = GeoJSONSource(id: source)
        new.data = .featureCollection(data)
        if clusters {
            new.cluster = true
            new.clusterRadius = 56
            new.clusterMaxZoom = LiveCamerasModel.dotsZoom - 1
        }
        Self.attempt { try map.addSource(new) }
    }

    static func feature(_ camera: LiveCamera, isOpen: Bool = false) -> Feature {
        var feature = Feature(geometry: .point(Point(camera.coordinate)))
        feature.properties = ["id": .string(camera.id), "open": .boolean(isOpen)]
        return feature
    }

    private static let blue = "#0a6cff"

    private static func specs(openID: String?, isDrive: Bool) -> [[String: Any]] {
        let isCount: [Any] = ["has", "point_count"]
        let icon: [String: Any] = ["icon-ignore-placement": true, "icon-pitch-alignment": "viewport",
                                   "icon-rotation-alignment": "viewport", "icon-image-use-theme": "none"]
        let size: [Any] = ["interpolate", ["linear"], ["zoom"], 11, 0.8, 15, 1]
        return [
            ["id": dotLayer, "type": "circle", "source": clusterSource, "filter": ["!", isCount] as [Any], "minzoom": LiveCamerasModel.countsZoom,
             "paint": ["circle-radius": ["interpolate", ["linear"], ["zoom"], 6, 2.5, 13, 3.5, 16, 5.5] as [Any], "circle-color": blue,
                       "circle-stroke-color": "#ffffff", "circle-stroke-width": 1.25, "circle-emissive-strength": 1] as [String: Any]],
            ["id": countLayer, "type": "circle", "source": clusterSource, "filter": isCount, "minzoom": LiveCamerasModel.countsZoom,
             "paint": ["circle-radius": ["step", ["get", "point_count"], 12, 10, 14, 100, 17, 1000, 20] as [Any], "circle-color": blue,
                       "circle-opacity": 0.9, "circle-stroke-color": "#ffffff", "circle-stroke-width": 1.5, "circle-emissive-strength": 1] as [String: Any]],
            ["id": countTextLayer, "type": "symbol", "source": clusterSource, "filter": isCount, "minzoom": LiveCamerasModel.countsZoom,
             "layout": ["text-field": ["get", "point_count_abbreviated"], "text-font": ["DIN Pro Bold", "Arial Unicode MS Bold"],
                        "text-size": 12, "text-allow-overlap": true, "text-ignore-placement": true] as [String: Any],
             "paint": ["text-color": "#ffffff", "text-emissive-strength": 1] as [String: Any]],
            // A drive's may stand closer than they can be told apart, seen whole.
            ["id": pinLayer, "type": "symbol", "source": shownSource, "filter": ["!", ["get", "open"]] as [Any],
             "minzoom": isDrive ? 0 : LiveCamerasModel.picturesZoom - 0.5,
             "layout": icon.merging(["icon-image": imageID(isOpen: false), "icon-size": size, "icon-allow-overlap": !isDrive]) { _, b in b },
             "paint": ["icon-emissive-strength": 1]],
            ["id": openLayer, "type": "symbol", "source": shownSource, "filter": ["get", "open"],
             "layout": icon.merging(["icon-image": imageID(isOpen: true), "icon-size": size, "icon-allow-overlap": true]) { _, b in b },
             "paint": ["icon-emissive-strength": 1]],
        ]
    }

    // MARK: Pins

    private static func imageID(isOpen: Bool) -> String { isOpen ? "kova-live-camera-open" : "kova-live-camera" }

    static func pin(isOpen: Bool) -> UIImage? {
        let side: CGFloat = isOpen ? 32 : 24
        let renderer = ImageRenderer(content: Image(systemName: "video.fill")
            .font(.system(size: side * 0.42, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(isOpen ? Color(red: 1, green: 0.42, blue: 0) : Color(red: 0.04, green: 0.42, blue: 1), in: Circle())
            .overlay { Circle().stroke(.white, lineWidth: isOpen ? 2.5 : 1.75) }
            .shadow(color: .black.opacity(0.3), radius: 1.5, y: 1)
            .padding(5))
        renderer.scale = 3
        return renderer.uiImage
    }
}
