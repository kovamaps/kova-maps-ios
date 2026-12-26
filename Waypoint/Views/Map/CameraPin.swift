import MapboxMaps
import OSLog
import SwiftUI

/// An enforcement camera's pin: an amber disc with a white ring and a dark camera (or a traffic
/// light) on it, built like the round pins of Apple Maps in iOS 27 in the amber it keeps for
/// warnings, with the limit it holds on a small plate. The same drawing at rest (a map symbol, see
/// `MapboxCameraPins`) and as the warning (`CameraMarker`), so the one ahead is the one that grew.
struct CameraPin: View {
    let type: SpeedCamera.CameraType
    /// In the driver's units; not drawn on a camera that only watches the light.
    var limit: Int?
    var diameter: CGFloat = 28
    /// The ring's colour while the car is being warned.
    var alert: Color?

    static let topShade = Color(red: 1, green: 0.80, blue: 0.28)
    static let bottomShade = Color(red: 0.97, green: 0.64, blue: 0.11)
    /// The glyph and the plate's edge: dark on amber reads at a glance, white on it does not.
    static let ink = Color(red: 0.13, green: 0.11, blue: 0.08)

    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [Self.topShade, Self.bottomShade], startPoint: .top, endPoint: .bottom))
            glyph.offset(y: plate == nil ? 0 : -diameter * 0.09)
        }
        .frame(width: diameter, height: diameter)
        .overlay { Circle().strokeBorder(alert ?? .white, lineWidth: diameter * (alert == nil ? 0.07 : 0.1)) }
        .overlay(alignment: .bottom) {
            if let plate {
                Text(plate)
                    .font(.system(size: diameter * 0.36, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.black)
                    .fixedSize()
                    .padding(.horizontal, diameter * 0.11)
                    .frame(minWidth: diameter * 0.54)
                    .background(.white, in: RoundedRectangle(cornerRadius: diameter * 0.13, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: diameter * 0.13, style: .continuous)
                            .strokeBorder(alert ?? Self.ink, lineWidth: max(1, diameter * 0.045))
                    }
                    .offset(y: diameter * 0.2)
            }
        }
    }

    private var plate: String? { type == .redLight ? nil : limit.map(String.init) }

    @ViewBuilder private var glyph: some View {
        switch type {
        case .redLight: light(lamp: diameter * 0.17)
        case .redLightSpeed:
            HStack(spacing: diameter * 0.07) {
                light(lamp: diameter * 0.115)
                Image(systemName: "camera.fill").font(.system(size: diameter * 0.27, weight: .bold)).foregroundStyle(Self.ink)
            }
        case .averageSpeed: symbol("timer")
        case .speedTrap: symbol("light.beacon.max.fill")
        default: symbol("camera.fill")
        }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: diameter * (plate == nil ? 0.44 : 0.4), weight: .bold))
            .foregroundStyle(Self.ink)
    }

    /// A signal with its red lit: told from a speed camera at a glance, colour seen or not.
    private func light(lamp: CGFloat) -> some View {
        VStack(spacing: lamp * 0.28) {
            Circle().fill(Color(red: 1, green: 0.27, blue: 0.23)).frame(width: lamp, height: lamp)
            Circle().fill(Color.white.opacity(0.35)).frame(width: lamp, height: lamp)
            Circle().fill(Color.white.opacity(0.35)).frame(width: lamp, height: lamp)
        }
        .padding(lamp * 0.34)
        .background(Self.ink, in: RoundedRectangle(cornerRadius: lamp * 0.55, style: .continuous))
    }
}

/// What the map draws of the camera pins, compared by revision so an unchanged set costs nothing.
struct CameraPinsContent: Equatable {
    var pins: [CameraPinSpot] = []
    var revision = 0
    var usesMiles = true
    /// Along a route every camera is shown; round a browsing map they make way for each other.
    var isRoute = false
    /// The camera being warned about, drawn larger by its own marker instead.
    var hidden: UUID?

    static func == (a: Self, b: Self) -> Bool {
        a.revision == b.revision && a.usesMiles == b.usesMiles && a.isRoute == b.isRoute && a.hidden == b.hidden
            && a.pins.isEmpty == b.pins.isEmpty
    }

    struct Look: Hashable {
        let type: SpeedCamera.CameraType
        let limit: Int?
        var imageID: String { "kova-camera-\(type.rawValue)-\(limit.map(String.init) ?? "")" }
    }

    func look(_ pin: CameraPinSpot) -> Look {
        let limit = pin.maxSpeedKph.map { usesMiles ? Int((Double($0) * 0.621371).rounded()) : $0 }
        return Look(type: pin.type, limit: pin.type == .redLight ? nil : limit)
    }

    var features: [Feature] {
        pins.compactMap { pin in
            if let hidden, pin.ids.contains(hidden) { return nil }
            var feature = Feature(geometry: .point(Point(pin.coordinate)))
            feature.properties = ["icon": .string(look(pin).imageID)]
            return feature
        }
    }
}

/// Draws the camera pins as one symbol layer, placed by the map on the GPU: New York alone has
/// three thousand cameras, and a view each would not keep up with a drive. Added by hand rather
/// than as map content so the trip's route line, also added by hand, stays under them.
@MainActor
final class MapboxCameraPins {
    static let layerID = "kova-camera-pins"
    private static let sourceID = "kova-camera-pins"
    private static let puckLayerID = "waypoint-puck"

    private var map: MapboxMap?
    private var content = CameraPinsContent()

    private static func attempt(_ edit: () throws -> Void, line: Int = #line) {
        do { try edit() } catch { Logger.mapStyle.error("Camera pin style edit failed (line \(line)): \(error.localizedDescription)") }
    }

    func install(on map: MapboxMap?) { self.map = map }

    func set(_ content: CameraPinsContent) {
        guard content != self.content || map?.layerExists(withId: Self.layerID) != true else { return }
        self.content = content
        draw()
    }

    /// Puts the layer back after a style reload, which drops everything added by hand.
    func styleReloaded() { draw() }

    /// The layer the route line must stay under, when it is up.
    static func layerAbove(route map: MapboxMap) -> String? {
        [layerID, puckLayerID].first { map.layerExists(withId: $0) }
    }

    private func draw() {
        guard let map else { return }
        guard !content.pins.isEmpty else {
            if map.layerExists(withId: Self.layerID) { Self.attempt { try map.removeLayer(withId: Self.layerID) } }
            if map.sourceExists(withId: Self.sourceID) { Self.attempt { try map.removeSource(withId: Self.sourceID) } }
            return
        }
        for look in Set(content.pins.map(content.look)) where !map.imageExists(withId: look.imageID) {
            guard let image = Self.image(look) else { continue }
            Self.attempt { try map.addImage(image, id: look.imageID) }
        }
        let features = FeatureCollection(features: content.features)
        if map.sourceExists(withId: Self.sourceID) {
            map.updateGeoJSONSource(withId: Self.sourceID, geoJSON: .featureCollection(features))
        } else {
            var source = GeoJSONSource(id: Self.sourceID)
            source.data = .featureCollection(features)
            Self.attempt { try map.addSource(source) }
        }
        // Under the dot, over the route.
        let position: LayerPosition? = map.layerExists(withId: Self.puckLayerID) ? .below(Self.puckLayerID) : nil
        if map.layerExists(withId: Self.layerID) {
            Self.attempt { try map.setLayerProperty(for: Self.layerID, property: "icon-allow-overlap", value: content.isRoute) }
            Self.attempt { try map.moveLayer(withId: Self.layerID, to: position ?? .default) }
            return
        }
        var layer = SymbolLayer(id: Self.layerID, source: Self.sourceID)
        layer.iconImage = .expression(Exp(.get) { "icon" })
        layer.iconSize = .expression(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 11; 0.55; 14; 0.75; 16.5; 1 })
        layer.iconAllowOverlap = .constant(content.isRoute)
        // A street's name isn't worth losing to a pin beside it.
        layer.iconIgnorePlacement = .constant(true)
        layer.iconPitchAlignment = .constant(.viewport)
        layer.iconRotationAlignment = .constant(.viewport)
        // Its own colours by night, not dimmed with the map.
        layer.iconEmissiveStrength = .constant(1)
        layer.iconOcclusionOpacity = .constant(1)
        layer.slot = .top
        Self.attempt { try map.addLayer(layer, layerPosition: position) }
    }

    private static var drawn: [CameraPinsContent.Look: UIImage] = [:]

    /// Each look drawn once and kept.
    static func image(_ look: CameraPinsContent.Look) -> UIImage? {
        if let image = drawn[look] { return image }
        // Room for the shadow and the plate, the same above as below so the disc stays centred.
        let renderer = ImageRenderer(content: CameraPin(type: look.type, limit: look.limit)
            .shadow(color: .black.opacity(0.3), radius: 1.5, y: 1)
            .padding(9))
        renderer.scale = 3
        guard let image = renderer.uiImage else { return nil }
        drawn[look] = image
        return image
    }
}
