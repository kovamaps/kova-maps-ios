import Combine
import MapboxMaps
import OSLog
import UIKit

/// Draws the live buses of the ride under way, gliding from report to report. Added by hand, like
/// the itinerary's own layers, so a moving bus rebuilds nothing on the screen.
@MainActor
final class MapboxLiveBusLayers {
    private static let source = "kova-live-buses"
    private static let pointerLayer = "kova-live-bus-pointers", busLayer = "kova-live-bus-signs"
    /// Ten steps a second is smooth for a few metres each, and lets the map rest in between.
    private static let frameRate: Float = 10

    private var map: MapboxMap?
    private var content = LiveBusContent()
    private var path = TransitPath([])
    private var styleLoads: AnyCancelable?
    private var link: CADisplayLink?

    private struct Drawn {
        var bus: LiveBus
        var glide: LiveBusGlide?
        var startedAt: CFTimeInterval
        var place: CLLocationCoordinate2D
    }
    private var drawn: [Drawn] = []

    private static func attempt(_ edit: () throws -> Void, line: Int = #line) {
        do { try edit() } catch { Logger.mapStyle.error("Live bus style edit failed (line \(line)): \(error.localizedDescription)") }
    }

    func install(on map: MapboxMap?) {
        guard self.map !== map else { return }
        self.map = map
        styleLoads = map?.onStyleLoaded.observe { [weak self] _ in self?.draw() }
        if !drawn.isEmpty { draw() }
    }

    func set(_ content: LiveBusContent, reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled) {
        guard content != self.content else { return }
        let isNewRide = content.rideID != self.content.rideID
        if isNewRide { path = TransitPath(content.ridePath) }
        self.content = content
        let now = CACurrentMediaTime()
        let before = Dictionary(drawn.map { ($0.bus.id, $0) }) { first, _ in first }
        drawn = content.buses.map { bus in
            guard let old = before[bus.id] else { return Drawn(bus: bus, startedAt: now, place: bus.coordinate) }
            // The same report, asked for again: it carries on where it was.
            guard bus.recordedAt > old.bus.recordedAt else { return old }
            let glide = LiveBusGlide(from: old.place, to: bus.coordinate, path: path)
            guard !reduceMotion, !glide.isJump else { return Drawn(bus: bus, startedAt: now, place: bus.coordinate) }
            return Drawn(bus: bus, glide: glide, startedAt: now, place: old.place)
        }
        draw()
        runIfNeeded()
    }

    private func runIfNeeded() {
        guard map != nil, drawn.contains(where: { $0.glide != nil }) else {
            link?.invalidate()
            link = nil
            return
        }
        guard link == nil else { return }
        let link = CADisplayLink(target: LinkTarget(self), selector: #selector(LinkTarget.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: Self.frameRate)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// A display link holds its target, which would hold the map's layers for good.
    @MainActor
    private final class LinkTarget: NSObject {
        weak var layers: MapboxLiveBusLayers?
        init(_ layers: MapboxLiveBusLayers) { self.layers = layers }
        @objc func tick(_ link: CADisplayLink) {
            guard let layers else { return link.invalidate() }
            layers.step()
        }
    }

    private func step() {
        let now = CACurrentMediaTime()
        for index in drawn.indices {
            guard let glide = drawn[index].glide else { continue }
            let share = (now - drawn[index].startedAt) / LiveBusGlide.seconds
            drawn[index].place = glide.place(at: share)
            if share >= 1 { drawn[index].glide = nil }
        }
        if let map, map.sourceExists(withId: Self.source) {
            map.updateGeoJSONSource(withId: Self.source, geoJSON: .featureCollection(Self.features(drawn.map { ($0.bus, $0.place) })))
        }
        runIfNeeded()
    }

    private func draw() {
        guard let map else { return }
        guard !drawn.isEmpty else {
            for id in [Self.busLayer, Self.pointerLayer] where map.layerExists(withId: id) { Self.attempt { try map.removeLayer(withId: id) } }
            if map.sourceExists(withId: Self.source) { Self.attempt { try map.removeSource(withId: Self.source) } }
            return
        }
        let features = Self.features(drawn.map { ($0.bus, $0.place) })
        let sign = TransitBadge.liveBus(color: content.color), pointer = TransitBadge.liveBusPointer(color: content.color)
        for id in [sign, pointer] where !map.imageExists(withId: id) {
            if let image = TransitBadge.image(named: id) { Self.attempt { try map.addImage(image, id: id) } }
        }
        if map.sourceExists(withId: Self.source) {
            map.updateGeoJSONSource(withId: Self.source, geoJSON: .featureCollection(features))
        } else {
            var source = GeoJSONSource(id: Self.source)
            source.data = .featureCollection(features)
            // No style yet: `onStyleLoaded` draws when there is.
            do { try map.addSource(source) } catch { return }
        }
        for spec in Self.layers(sign: sign, pointer: pointer) {
            guard let id = spec["id"] as? String else { continue }
            if map.layerExists(withId: id) {
                if let layout = spec["layout"] as? [String: Any], let image = layout["icon-image"] {
                    Self.attempt { try map.setLayerProperty(for: id, property: "icon-image", value: image) }
                }
            } else {
                Self.attempt { try map.addLayer(with: spec, layerPosition: nil) }
            }
        }
    }

    static func features(_ buses: [(bus: LiveBus, place: CLLocationCoordinate2D)]) -> FeatureCollection {
        FeatureCollection(features: buses.map { bus, place in
            var feature = Feature(geometry: .point(Point(place)))
            feature.properties = ["id": .string(bus.id), "heading": .number(bus.heading ?? 0), "points": .boolean(bus.heading != nil)]
            return feature
        })
    }

    /// The sign stays upright; the pointer behind it turns with the bus. Over everything else on
    /// the map, and never dropped to make room for a name.
    static func layers(sign: String, pointer: String) -> [[String: Any]] {
        let size: [Any] = ["interpolate", ["linear"], ["zoom"], 10, 0.62, 13, 0.85, 16, 1.05]
        let base: [String: Any] = ["icon-allow-overlap": true, "icon-ignore-placement": true, "icon-size": size,
                                   "icon-image-use-theme": "none", "icon-pitch-alignment": "viewport"]
        let paint: [String: Any] = ["icon-emissive-strength": 1]
        return [
            ["id": pointerLayer, "type": "symbol", "source": source, "filter": ["get", "points"], "paint": paint,
             "layout": base.merging(["icon-image": pointer, "icon-rotate": ["get", "heading"], "icon-rotation-alignment": "map"]) { _, b in b }],
            ["id": busLayer, "type": "symbol", "source": source, "paint": paint,
             "layout": base.merging(["icon-image": sign, "icon-rotation-alignment": "viewport"]) { _, b in b }],
        ]
    }
}
