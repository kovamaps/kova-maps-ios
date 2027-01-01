import CoreLocation
import MapboxMaps
import SwiftUI
import UIKit

/// Our OpenStreetMap floor plan, drawn the way Apple Maps draws a venue, as native style layers.
///
/// Every floor of the venue goes into one GeoJSON source, built once per venue
/// (`IndoorPlanLayers.content`); the floor shown is only a filter on the layers. So switching
/// floors uploads nothing and re-lays nothing on the CPU, and the old floor cross-fades into the
/// new one (two sets of plan layers take turns, `Phase`). Places are one symbol layer per zoom
/// tier: Mapbox places, collides and thins them on the GPU, the most wanted first, which hundreds
/// of SwiftUI annotations could not do while pinching.
///
/// Stepping inside, as Apple Maps does: the world outside the venue dims, the venue's slab casts
/// a shadow so the floor reads as raised above the street, and its outline is drawn crisp.
struct IndoorPlanLayers: MapboxMaps.MapContent {
    /// How long the old floor takes to fade into the new one.
    static let floorFade: TimeInterval = 0.22

    /// What the layers draw, built once per change (`IndoorViewModel.planContent`) so a SwiftUI
    /// pass hands Mapbox the same arrays and its source check stays cheap. Equal by `key`.
    struct Content: Equatable {
        let key: String
        /// The layer, source and image ids' prefix: the venue plan, a mall's places and the
        /// places around an airport are separate sets.
        let prefix: String
        let shapes: [Feature]
        let places: [Feature]
        /// The dimmed world around the venue (`role` "mask") and the venue's slab ("slab"), whose
        /// shadow lifts the plan off the street. Empty with no venue outline (a mall's places).
        var venue: [Feature] = []
        let images: [PlanImage]
        let isDark: Bool
        static func == (a: Content, b: Content) -> Bool { a.key == b.key && a.prefix == b.prefix && a.isDark == b.isDark }

        /// Nothing to draw: the layers stay mounted, empty.
        static func empty(prefix: String, isDark: Bool) -> Content {
            Content(key: "empty", prefix: prefix, shapes: [], places: [], images: [], isDark: isDark)
        }
    }

    /// Which of the two plan layer sets shows the floor: the other holds the floor just left,
    /// fading out.
    struct Phase: Equatable {
        var current: Double?
        var previous: Double?
        /// Flips on every floor change, so the incoming floor is drawn by the set that was hidden.
        var front = true

        mutating func show(_ level: Double?) {
            guard level != current else { return }
            previous = current
            current = level
            front.toggle()
        }
    }

    let content: Content
    let phase: Phase
    /// A place drawn by another marker (the directory's pick): not named twice.
    var hiddenID: String? = nil
    /// The map is tilted: the floor's units rise as short walls and the venue's slab as a block.
    var is3D = false
    var onSelect: @MainActor @Sendable (String) -> Void = { _ in }
    /// A tap the plan took and opened nothing with (a corridor, between rooms): like a tap on an
    /// empty stretch of map, it outdates a building's address still being looked up.
    var onEmptyTap: @MainActor @Sendable () -> Void = {}

    var body: some MapboxMaps.MapContent {
        let select = onSelect
        let empty = onEmptyTap
        let prefix = content.prefix
        ForEvery(content.images, id: \.id) { image in
            StyleImage(id: image.id, image: image.image, contentInsets: image.contentInsets)
        }
        GeoJSONSource(id: "\(prefix)-shapes")
            .data(.featureCollection(FeatureCollection(features: content.shapes)))
        GeoJSONSource(id: "\(prefix)-places")
            .data(.featureCollection(FeatureCollection(features: content.places)))
        GeoJSONSource(id: "\(prefix)-venue")
            .data(.featureCollection(FeatureCollection(features: content.venue)))

        venueLayers

        planLayers(set: "a", level: phase.front ? phase.current : phase.previous, shown: phase.front)
        planLayers(set: "b", level: phase.front ? phase.previous : phase.current, shown: !phase.front)
        extrusionLayers
        // Use the same floor-specific owner as hit testing. A different tenant upstairs
        // must never inherit the selection when the picker changes floors.
        if let hiddenID, let level = phase.current {
            let selected = Exp(.eq) { Exp(.get) { Self.placeKey(level) }; hiddenID }
            let accent = content.isDark ? UIColor.systemTeal : UIColor.systemBlue
            FillLayer(id: "\(prefix)-selection", source: "\(prefix)-shapes")
                .filter(selected)
                .fillColor(accent)
                .fillOpacity(Self.zoomFade(0.32))
                .fillEmissiveStrength(1)
                .slot(.top)
            LineLayer(id: "\(prefix)-selection-edge", source: "\(prefix)-shapes")
                .filter(selected)
                .lineColor(accent)
                .lineWidth(2)
                .lineOpacity(Self.zoomFade(1))
                .lineJoin(.round)
                .lineEmissiveStrength(1)
                .slot(.top)
        }
        dotLayer

        // Places: icon and name, by zoom tier. A place's icon stays when its name doesn't fit.
        // Mapbox places the topmost layer's symbols first, so the tiers go least wanted first:
        // anchors win every collision but a gate's.
        ForEvery(Tier.placementOrder, id: \.self) { tier in
            placeLayer(tier: tier)
        }
        gateLayer

        TapInteraction(.layer("\(prefix)-gates")) { feature, _ in
            guard let id = feature.properties["id"]??.string else { return false }
            Task { @MainActor in select(id) }
            return true
        }
        // Inside the plan a tap is about the floor: the unit under it opens its place, and one
        // with no place (a corridor) takes the tap so nothing under the plan (the venue's
        // outline, a building) opens instead. Only the floor shown: the one fading out has no
        // handler, so a tap on the new floor's shop isn't lost to the old floor above it.
        let shownLevel = phase.current
        TapInteraction(.layer(Self.hitLayerID(prefix: prefix, set: phase.front ? "a" : "b"))) { feature, _ in
            // A room with no place on this floor (a corridor, a common area) doesn't take the
            // tap: a Standard place label over it wins, else the footprint's layer below has it.
            guard let id = Self.unitPlace(in: feature.properties, level: shownLevel) else { return false }
            Task { @MainActor in select(id) }
            return true
        }
        // Inside the venue but on no room of this floor (an atrium, a smaller upper floor, the
        // moment of a floor change): still the plan's. Under Standard's place labels, landmark
        // icons and buildings (`footprintSlot`), so a place in an atrium keeps its tap; a
        // building tap inside the plan is swallowed by the map (`IndoorViewModel.planHolds`).
        TapInteraction(.layer(Self.footprintHitLayerID(prefix: prefix))) { _, _ in
            Task { @MainActor in empty() }
            return true
        }
        // A tenant's dot, where its name didn't fit: above the venue's outline, so it wins.
        TapInteraction(.layer("\(prefix)-dots")) { feature, _ in
            guard let id = feature.properties["id"]??.string else { return false }
            Task { @MainActor in select(id) }
            return true
        }
        ForEvery(Tier.allCases, id: \.self) { tier in
            TapInteraction(.layer("\(prefix)-places-\(tier.rawValue)")) { feature, _ in
                guard let id = feature.properties["id"]??.string else { return false }
                Task { @MainActor in select(id) }
                return true
            }
        }
    }

    // MARK: Stepping inside

    /// The plan comes in while you zoom, as Apple's does, rather than switching on: it's mounted
    /// from about zoom 15.6 (`IndoorViewModel.maxCameraDistance`) and fully drawn by 16.4.
    static let fadeIn: (start: Double, end: Double) = (15.6, 16.25)
    /// From here the plan's floor takes the taps on it: where the venue's own target hands over
    /// (`VenueTapTargets.handOverZoom`), so no zoom leaves a shown plan with nothing to tap.
    /// The floor is still fading in there, but already reads as the plan.
    static let takesTapsFrom = VenueTapTargets.handOverZoom

    /// The layer a floor set's taps land on (`planLayers`).
    static func hitLayerID(prefix: String, set: String) -> String { "\(prefix)-hit-\(set)" }
    /// Where the footprint's tap layer lies: under Standard's labels and buildings, which win.
    static let footprintSlot: MapboxMaps.Slot? = .middle
    /// The venue's footprint, under the floors, for taps that land on no room (`venueLayers`).
    static func footprintHitLayerID(prefix: String) -> String { "\(prefix)-hit-footprint" }

    /// `value` once zoomed in, fading from nothing across `fadeIn`.
    static func zoomFade(_ value: Double) -> Exp {
        Exp(.interpolate) { Exp(.linear); Exp(.zoom); fadeIn.start; 0; fadeIn.end; value }
    }

    /// Under the plan: the world outside dimmed, then the slab's shadow (a near, firm one and a
    /// far, soft one, offset down the screen as if lit from above).
    @MapboxMaps.MapContentBuilder
    private var venueLayers: some MapboxMaps.MapContent {
        let prefix = content.prefix
        let dark = content.isDark
        FillLayer(id: "\(prefix)-dim", source: "\(prefix)-venue")
            .filter(Exp(.eq) { Exp(.get) { "role" }; "mask" })
            .fillColor(UIColor(red: 0.02, green: 0.03, blue: 0.06, alpha: 1))
            // Deepens as you zoom in, so the world dims as you step inside rather than at once.
            .fillOpacity(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15.5; 0; 17; dark ? 0.42 : 0.2 })
            .fillAntialias(false)
            .slot(.top)
        ForEvery([(name: "far", x: 1.5, y: 7.0, opacity: dark ? 0.5 : 0.14),
                  (name: "near", x: 0.5, y: 2.5, opacity: dark ? 0.55 : 0.2)], id: \.name) { shadow in
            FillLayer(id: "\(prefix)-shadow-\(shadow.name)", source: "\(prefix)-venue")
                .filter(Exp(.eq) { Exp(.get) { "role" }; "slab" })
                .fillColor(UIColor.black)
                .fillOpacity(Self.zoomFade(shadow.opacity))
                .fillTranslate(x: shadow.x, y: shadow.y)
                .fillTranslateAnchor(.viewport)
                .slot(.top)
        }
        // The floor itself, opaque once in (it fades in only with the zoom): only the shadows'
        // offset edge shows, and a floor change's cross-fade blends over the floor, not over the
        // black of the shadow.
        FillLayer(id: "\(prefix)-slab", source: "\(prefix)-venue")
            .filter(Exp(.eq) { Exp(.get) { "role" }; "slab" })
            .fillColor(Exp(.toColor) { dark ? IndoorPlanPalette.dark.footprint : IndoorPlanPalette.light.footprint })
            .fillOpacity(Self.zoomFade(1))
            .fillEmissiveStrength(1)
            .slot(.top)
        // The footprint's taps (`footprintHitLayerID`): every outline of the plan, not only the
        // largest the slab is drawn from, so a tap between rooms in another wing is the plan's
        // too. From where the floors take theirs (`takesTapsFrom`).
        FillLayer(id: Self.footprintHitLayerID(prefix: prefix), source: "\(prefix)-shapes")
            // Only the outlines of the floor shown: a wing mapped on other floors isn't the plan's here.
            .filter(Exp(.all) {
                Exp(.eq) { Exp(.get) { "footprint" }; true }
                Self.onFloor(phase.current, key: "footprintFloors")
            })
            .fillColor(UIColor.black)
            .fillOpacity(0.004)
            .minZoom(Self.takesTapsFrom)
            .slot(Self.footprintSlot)
        // Tilted, the venue stands as a block from afar and settles to a slab's edge as you step
        // in. Under the plan: flat layers after it paint over its top, so the floor shows on it.
        let rise = StyleTransition(duration: Self.riseDuration, delay: 0)
        FillExtrusionLayer(id: "\(prefix)-block", source: "\(prefix)-venue")
            .filter(Exp(.eq) { Exp(.get) { "role" }; "slab" })
            .fillExtrusionColor(Exp(.toColor) { dark ? IndoorPlanPalette.dark.footprint : IndoorPlanPalette.light.footprint })
            .fillExtrusionHeight(Exp(.interpolate) {
                Exp(.linear); Exp(.zoom)
                Self.fadeIn.start; is3D ? Self.blockMetres : 0
                Self.fadeIn.end + 0.4; is3D ? Self.slabMetres : 0
            })
            .fillExtrusionHeightTransition(rise)
            .fillExtrusionBase(0)
            .fillExtrusionOpacity(0.92)
            // Hidden, not just transparent, when flat: a layer at zero opacity gets no tile
            // buckets, so tilting a map opened flat drew nothing until new tiles loaded.
            .shown(is3D)
            .fillExtrusionEmissiveStrength(0.6)
            .slot(.top)
    }

    // MARK: Plan

    @MapboxMaps.MapContentBuilder
    private func planLayers(set: String, level: Double?, shown: Bool) -> some MapboxMaps.MapContent {
        let prefix = content.prefix
        let fade = StyleTransition(duration: Self.floorFade, delay: 0)
        let opacity: Double = shown ? 1 : 0
        FillLayer(id: "\(prefix)-fill-\(set)", source: "\(prefix)-shapes")
            .filter(Exp(.all) { Self.onFloor(level); Exp(.eq) { Exp(.geometryType); "Polygon" } })
            .fillSortKey(Exp(.get) { "order" })
            .fillColor(Exp(.toColor) { Exp(.get) { "fill" } })
            .fillOpacity(Self.zoomFade(opacity))
            .fillOpacityTransition(fade)
            // Unlit, like the route line: Standard's night lighting turns a floor plan near black.
            .fillEmissiveStrength(1)
            .slot(.top)
        // What a tap on the floor hits (`hitLayerID`): the same rooms, all but invisible (a fully
        // transparent layer can drop out of hit-testing), from where the venue's target hands
        // over (`takesTapsFrom`). Below that the venue's target, place labels and buildings keep
        // their taps; the floor itself still fades in from 15.6.
        FillLayer(id: Self.hitLayerID(prefix: prefix, set: set), source: "\(prefix)-shapes")
            // Rooms only: between them a tap goes to the footprint's layer, under the labels.
            .filter(Exp(.all) {
                Self.onFloor(level)
                Exp(.eq) { Exp(.geometryType); "Polygon" }
                Exp(.neq) { Exp(.get) { "footprint" }; true }
                Exp(.neq) { Exp(.get) { "context" }; true }
            })
            // Stacked as the floor is, so the room on top is the one a tap opens.
            .fillSortKey(Exp(.get) { "order" })
            .fillColor(UIColor.black)
            .fillOpacity(0.004)
            .minZoom(Self.takesTapsFrom)
            .slot(.top)
        LineLayer(id: "\(prefix)-outline-\(set)", source: "\(prefix)-shapes")
            .filter(Self.onFloor(level))
            .lineSortKey(Exp(.get) { "order" })
            .lineColor(Exp(.toColor) { Exp(.get) { "stroke" } })
            // The venue's own outline reads as its edge; every unit gets a clear wall that
            // thickens as you zoom in, as Apple's do.
            .lineWidth(Exp(.interpolate) {
                Exp(.linear); Exp(.zoom)
                15; Exp(.product) { Exp(.get) { "width" }; 0.55 }
                17; Exp(.product) { Exp(.get) { "width" }; 0.9 }
                20; Exp(.product) { Exp(.get) { "width" }; 1.7 }
            })
            .lineOpacity(Self.zoomFade(opacity))
            .lineOpacityTransition(fade)
            .lineCap(.round)
            .lineJoin(.round)
            .lineEmissiveStrength(1)
            .slot(.top)
    }

    // MARK: 3D

    /// How tall the floor's unit walls stand when tilted: short, so the floor reads as a cut-away
    /// rather than a stack of boxes hiding the places.
    static let unitWallMetres = 3.0
    /// A room, shop or amenity's draw order (`shapeStyle`): the shapes that rise as walls.
    static let unitOrder = 3.0
    /// The venue as a block when tilted and zoomed out, settling to a slab's edge as you step in.
    static let blockMetres = 14.0, slabMetres = 1.2
    /// How long the walls take to rise or settle when the map tilts or flattens.
    static let riseDuration: TimeInterval = 0.35

    /// The floor's units as short walls, drawn only while tilted: hidden on a flat map, which
    /// pays nothing for them. Only the floor shown (not the one fading
    /// out) rises.
    @MapboxMaps.MapContentBuilder
    private var extrusionLayers: some MapboxMaps.MapContent {
        let prefix = content.prefix
        let rise = StyleTransition(duration: Self.riseDuration, delay: 0)
        FillExtrusionLayer(id: "\(prefix)-walls", source: "\(prefix)-shapes")
            .filter(Exp(.all) {
                Self.onFloor(phase.current)
                Exp(.eq) { Exp(.geometryType); "Polygon" }
                Exp(.eq) { Exp(.get) { "order" }; Self.unitOrder }
            })
            .fillExtrusionColor(Exp(.toColor) { Exp(.get) { "fill" } })
            .fillExtrusionHeight(is3D ? Self.unitWallMetres : 0)
            .fillExtrusionHeightTransition(rise)
            .fillExtrusionOpacity(0.9)
            // Hidden, not just transparent, when flat: a layer at zero opacity gets no tile
            // buckets, so tilting a map opened flat drew nothing until new tiles loaded.
            .shown(is3D)
            .fillExtrusionEmissiveStrength(0.7)
            .slot(.top)
    }

    /// Apple's small coloured dot for a place whose icon has no room yet. Under the icons: once a
    /// place's icon is placed it covers its dot, so only the unnamed ones show as dots.
    private var dotLayer: CircleLayer {
        let prefix = content.prefix
        var filter = Exp(.all) {
            Exp(.eq) { Exp(.coalesce) { Exp(.get) { "gate" }; false }; false }
            Self.onFloor(phase.current)
        }
        if let hiddenID {
            filter = Exp(.all) { filter; Exp(.neq) { Exp(.get) { "id" }; hiddenID } }
        }
        return CircleLayer(id: "\(prefix)-dots", source: "\(prefix)-places")
            .filter(filter)
            .circleColor(Exp(.toColor) { Exp(.get) { "dot" } })
            .circleRadius(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15.6; 2; 18; 3.5 })
            .circleStrokeColor(content.isDark ? UIColor(white: 0.1, alpha: 0.6) : UIColor.white)
            .circleStrokeWidth(0.8)
            .circleOpacity(Self.zoomFade(1))
            .circleStrokeOpacity(Self.zoomFade(1))
            .circlePitchAlignment(.map)
            .circleEmissiveStrength(1)
            .slot(.top)
    }

    /// Shapes and places on `level`; nil draws nothing (a plan set with no floor to show).
    static func onFloor(_ level: Double?, key: String = "floors") -> Exp {
        guard let level else { return Exp(.literal) { false } }
        return Exp(.any) {
            Exp(.inExpression) { floorToken(level); Exp(.get) { key } }
            // A gate mapped with no floor is still at its stand: shown on every floor.
            Exp(.eq) { Exp(.get) { key }; everyFloor }
        }
    }

    // MARK: Places

    /// When a place's icon and name join the map, as Apple's do: the anchors (a department store,
    /// a big food hall) from afar, then the stores by the size of their unit (a flagship, then a
    /// row of shopfronts, then the kiosks; only shops and eateries step by size), with restrooms and information and then services and
    /// lifts once you're close. By zoom 18 every tier is in, and collisions alone thin the names,
    /// so zooming to 19–20 names every unit that has room. A place with no unit of its own (a
    /// mall mapped without units, Hudson Yards) joins with the flagships.
    enum Tier: Int, CaseIterable {
        case wanted, amenities, services, anchor, shopfront, kiosk

        var minZoom: Double {
            switch self {
            case .anchor: 15
            case .wanted: 15.9
            case .shopfront: 16.4
            case .amenities: 16.7
            case .kiosk: 17.1
            case .services: 17.7
            }
        }

        /// The order the layers are declared in: the last is placed first.
        static let placementOrder: [Tier] = [.services, .kiosk, .amenities, .shopfront, .wanted, .anchor]

        /// A store in a unit this large is an anchor: Macy's, Nordstrom, a food hall.
        static let anchorArea = 1_800.0
        /// Below this a store's unit is a shopfront in a row (a typical mall unit is 100–300 m²),
        /// and below `kioskArea` a kiosk or a cart.
        static let shopfrontArea = 400.0
        static let kioskArea = 60.0

        /// `unitArea` is the area of the unit the place is the own place of (`placesInUnits`).
        static func of(_ poi: IndoorPOI, unitArea: Double? = nil) -> Tier {
            switch poi.category {
            case .restroom, .info: return .amenities
            case .service, .other: return .services
            default:
                guard poi.isProminent else { return .amenities }
                let anchors: Set<IndoorPOI.Category> = [.shop, .food, .attraction, .lounge]
                guard let unitArea else { return .wanted }
                if unitArea >= anchorArea, anchors.contains(poi.category) { return .anchor }
                // Only stores and eateries wait by size: a checkpoint, a baggage hall or a lounge
                // mapped as a small room is still what a traveller looks for from afar.
                guard [.shop, .food].contains(poi.category) else { return .wanted }
                if unitArea < kioskArea { return .kiosk }
                return unitArea < shopfrontArea ? .shopfront : .wanted
            }
        }
    }

    private func placeLayer(tier: Tier) -> SymbolLayer {
        let prefix = content.prefix
        var filter = Exp(.all) {
            Exp(.eq) { Exp(.get) { "tier" }; Double(tier.rawValue) }
            Exp(.eq) { Exp(.get) { "gate" }; false }
            Self.onFloor(phase.current)
        }
        if let hiddenID {
            filter = Exp(.all) { filter; Exp(.neq) { Exp(.get) { "id" }; hiddenID } }
        }
        let anchor = tier == .anchor
        return SymbolLayer(id: "\(prefix)-places-\(tier.rawValue)", source: "\(prefix)-places")
            .minZoom(tier.minZoom)
            .filter(filter)
            .iconImage(Exp(.get) { "icon" })
            .iconSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; anchor ? 0.85 : 0.7; 18; anchor ? 0.9 : 0.78; 20; 0.94 })
            .textField(Exp(.get) { "name" })
            .textFont(anchor ? ["DIN Pro Bold", "Arial Unicode MS Bold"] : ["DIN Pro Medium", "Arial Unicode MS Regular"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; anchor ? 11.5 : 10; 17; anchor ? 13 : 11.5; 20; anchor ? 15 : 13.5 })
            // Beside the icon on whichever side has room, as Apple and Standard place names.
            .textVariableAnchor([.top, .bottom, .left, .right])
            .textRadialOffset(0.92)
            .textMaxWidth(5.8)
            .textJustify(.auto)
            .textColor(Exp(.toColor) { Exp(.get) { "text" } })
            .textHaloColor(content.isDark ? UIColor(red: 0.1, green: 0.11, blue: 0.15, alpha: 0.95)
                                          : UIColor(white: 1, alpha: 0.95))
            .textHaloWidth(1.7)
            // Close in, names pack tighter, so a mall's every shopfront has room by zoom 19–20.
            .textPadding(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 17; 1.5; 19; 0.75 })
            .iconPadding(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 17; 2; 19; 0.5 })
            // A name that doesn't fit leaves its icon, so the place still shows; an icon that
            // doesn't fit takes its name with it.
            .textOptional(true)
            .iconAllowOverlap(false)
            .textAllowOverlap(false)
            .symbolSortKey(Exp(.get) { "rank" })
            .iconEmissiveStrength(1)
            .textEmissiveStrength(1)
            .slot(.top)
    }

    /// Airport gate tags: black on Apple's yellow, the most legible label on the plan and placed
    /// first. A gate whose floor isn't mapped shows on every floor, outlined rather than solid.
    private var gateLayer: SymbolLayer {
        let prefix = content.prefix
        var filter = Exp(.all) { Exp(.eq) { Exp(.get) { "gate" }; true }; Self.onFloor(phase.current) }
        if let hiddenID {
            filter = Exp(.all) { filter; Exp(.neq) { Exp(.get) { "id" }; hiddenID } }
        }
        return SymbolLayer(id: "\(prefix)-gates", source: "\(prefix)-places")
            .minZoom(15)
            .filter(filter)
            .iconImage(Exp(.get) { "icon" })
            .iconTextFit(.both)
            .iconTextFitPadding(UIEdgeInsets(top: 2, left: 5, bottom: 2, right: 5))
            .textField(Exp(.get) { "name" })
            .textFont(["DIN Pro Bold", "Arial Unicode MS Bold"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 11; 17; 12.5; 19; 14 })
            .textColor(Exp(.toColor) { Exp(.get) { "text" } })
            .textAllowOverlap(false)
            .iconAllowOverlap(false)
            .textOptional(false)
            .symbolSortKey(Exp(.get) { "rank" })
            .iconEmissiveStrength(1)
            .textEmissiveStrength(1)
            .slot(.top)
    }

    // MARK: Content

    static let everyFloor = "*"

    static func floorToken(_ level: Double) -> String { ",\(levelText(level)),"}

    static func floorsValue(_ levels: [Double]) -> String {
        levels.isEmpty ? everyFloor : "," + levels.map(levelText).joined(separator: ",") + ","
    }

    private static func levelText(_ value: Double) -> String {
        Int(exactly: value).map(String.init) ?? String(value)
    }

    /// A mapped unit a place can stand in: a room, shop or amenity outline with a floor.
    struct Unit {
        let feature: IndoorFeature
        let area: Double
        let south, north, west, east: Double

        init?(_ feature: IndoorFeature) {
            guard [.room, .shop, .amenity].contains(feature.kind), feature.isArea, !feature.levels.isEmpty,
                  feature.coordinates.count >= 4 else { return nil }
            self.feature = feature
            area = IndoorViewModel.area(of: feature.coordinates)
            let lats = feature.coordinates.map(\.latitude), lons = feature.coordinates.map(\.longitude)
            south = lats.min() ?? 0; north = lats.max() ?? 0; west = lons.min() ?? 0; east = lons.max() ?? 0
        }

        func holds(_ poi: IndoorPOI) -> Bool {
            let point = poi.coordinate
            guard point.latitude >= south, point.latitude <= north, point.longitude >= west, point.longitude <= east,
                  !Set(poi.floors).isDisjoint(with: feature.levels) else { return false }
            return IndoorViewModel.contains(feature.coordinates, point)
        }

        /// Whether the place stands in this unit on `level` (one of both their floors).
        func holds(_ poi: IndoorPOI, on level: Double) -> Bool {
            poi.floors.contains(level) && feature.levels.contains(level) && holds(poi)
        }
    }

    /// How far out of its outline a listing's pin may be when another store's is in it (`seated`), in metres.
    static let outlineReach = 20.0

    /// The places as they stand in the units, and which place's own outline a unit is, by unit index: the place mapped as it,
    /// or the listing matched to that one (`IndoorPOI.mappedID`), whose pin Apple may put on the walkway outside or on the
    /// store next door (#250). One each: of two listings matched to one store, the nearer. Not one pinned further off than
    /// `outlineReach` while another store stands in the outline: it has moved and the map is behind (Easton's Express is
    /// across the street, and Louis Vuitton in its old unit). A counter in it isn't another store (`IndoorViewModel.isCounter`):
    /// a department store pinned at its far door keeps its outline from its own café (#255). A listing matched to a store mapped as a point stands where that
    /// point is when its own pin is in no unit.
    static func seated(_ pois: [IndoorPOI], in units: [Unit], features: [IndoorFeature]) -> (pois: [IndoorPOI], outlines: [String: Int]) {
        let unitByID = Dictionary(units.indices.map { ("osm:\(units[$0].feature.id)", $0) }, uniquingKeysWith: { a, _ in a })
        var nearest: [Int: (id: String, distance: Double)] = [:]
        for poi in pois where poi.category != .gate {
            guard let index = unitByID[poi.mappedID ?? poi.id] else { continue }
            let ring = units[index].feature.coordinates
            guard !Set(poi.floors).isDisjoint(with: units[index].feature.levels) else { continue }
            let distance = IndoorViewModel.contains(ring, poi.coordinate) ? 0 : IndoorViewModel.boundaryDistance(ring, to: poi.coordinate)
            if nearest[index].map({ distance < $0.distance }) ?? true { nearest[index] = (poi.id, distance) }
        }
        let newcomers = pois.filter { [.shop, .food].contains($0.category) && !$0.floorIsGuess && unitByID[$0.mappedID ?? $0.id] == nil }
        let linked = nearest.filter { index, own in own.distance <= outlineReach || !newcomers.contains { units[index].holds($0) && !IndoorViewModel.isCounter($0, in: units[index].feature) } }
        let outlines = Dictionary(linked.map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        let matched = Set(pois.compactMap(\.mappedID))
        let points = Dictionary(features.filter { $0.coordinates.count == 1 && matched.contains("osm:\($0.id)") }
            .map { ("osm:\($0.id)", $0.centroid) }, uniquingKeysWith: { a, _ in a })
        let seated = pois.map { poi in
            guard let point = poi.mappedID.flatMap({ points[$0] }), !units.contains(where: { $0.holds(poi) }) else { return poi }
            var poi = poi
            poi.coordinate = point
            return poi
        }
        return (seated, outlines)
    }

    /// Which unit each place stands in (its own outline, `seated`, else the smallest holding it on one of its floors), and each
    /// unit's own place: the one named like the unit, else the one nearest its middle. Apple's
    /// and OSM's places tint the bare rooms they stand in (Aventura maps 257 unnamed rooms) and
    /// tell an anchor's big unit from a kiosk's.
    static func placesInUnits(_ units: [Unit], pois: [IndoorPOI], outlines: [String: Int] = [:]) -> (unitOf: [String: Int], primary: [Int: IndoorPOI]) {
        var unitOf: [String: Int] = [:]
        var members: [Int: [IndoorPOI]] = [:]
        for poi in pois where poi.category != .gate && !poi.floors.isEmpty && !poi.floorIsGuess {
            var best = outlines[poi.id]
            for (index, unit) in units.enumerated() where outlines[poi.id] == nil && unit.holds(poi) {
                if best.map({ unit.area < units[$0].area }) ?? true { best = index }
            }
            guard let best else { continue }
            unitOf[poi.id] = best
            members[best, default: []].append(poi)
        }
        var primary: [Int: IndoorPOI] = [:]
        for (index, inside) in members {
            primary[index] = ownPlace(of: units[index].feature, among: inside, outline: { outlines[$0.id] == index })
        }
        return (unitOf, primary)
    }

    /// A unit's own place on each of its floors: a unit mapped across two floors (an anchor
    /// store's, a double-height hall) can hold one store downstairs and another up, and a tap
    /// on the floor shown opens only that floor's. A place on several floors is matched floor by
    /// floor to the smallest unit holding it on that floor, so a store mapped on two floors
    /// stands in each floor's own unit, not only the one picked for its tier (`placesInUnits`).
    static func placesByFloor(_ units: [Unit], pois: [IndoorPOI], outlines: [String: Int] = [:]) -> [Int: [Double: IndoorPOI]] {
        var members: [Int: [Double: [IndoorPOI]]] = [:]
        for poi in pois where poi.category != .gate && !poi.floors.isEmpty && !poi.floorIsGuess {
            for level in Set(poi.floors) {
                // Its own outline's floors; another unit has it on the floors that one isn't on.
                let own = outlines[poi.id].flatMap { units[$0].feature.levels.contains(level) ? $0 : nil }
                var best = own
                for (index, unit) in units.enumerated()
                where own == nil && unit.feature.levels.contains(level) && unit.holds(poi, on: level) {
                    if best.map({ unit.area < units[$0].area }) ?? true { best = index }
                }
                if let best { members[best, default: [:]][level, default: []].append(poi) }
            }
        }
        var result: [Int: [Double: IndoorPOI]] = [:]
        for (index, byLevel) in members {
            for (level, here) in byLevel {
                if let own = ownPlace(of: units[index].feature, among: here, outline: { outlines[$0.id] == index }) { result[index, default: [:]][level] = own }
            }
        }
        return result
    }

    /// The one whose outline the unit is, else the one named like it, else a store (before the restroom or cash machine whose pin
    /// landed in it) nearest the unit's middle.
    private static func ownPlace(of unit: IndoorFeature, among inside: [IndoorPOI], outline: (IndoorPOI) -> Bool) -> IndoorPOI? {
        if let itself = inside.first(where: outline) { return itself }
        if let name = unit.name, let named = inside.first(where: { IndoorViewModel.sameName($0.name, name) }) {
            return named
        }
        let middle = unit.centroid
        let candidates = inside.filter(\.isProminent).isEmpty
            ? inside.filter { ![.service, .other].contains($0.category) } : inside.filter(\.isProminent)
        return candidates.min { a, b in
            IndoorViewModel.metres(from: a.coordinate, to: middle) < IndoorViewModel.metres(from: b.coordinate, to: middle)
        } ?? inside.first
    }

    /// The property a unit's place on `level` is kept under (`unitPlace(in:level:)`).
    static func placeKey(_ level: Double) -> String { "place\(floorToken(level))" }

    /// The place a tap on a unit opens on the floor shown: its own place on that floor, or none
    /// (a unit whose store is upstairs opens nothing downstairs).
    static func unitPlace(in properties: JSONObject, level: Double?) -> String? {
        guard let level else { return nil }
        return properties[placeKey(level)]??.string
    }

    /// The plan and places of one venue, every floor, built once (`IndoorViewModel.planContent`).
    /// `everyFloor` puts every place on every floor: a mall with no plan, the places around an
    /// airport.
    nonisolated static func content(features: [IndoorFeature], pois: [IndoorPOI], isAirport: Bool,
                                    isDark: Bool, context: [IndoorFeature] = [], buildings: [IndoorFeature] = [], key: String, prefix: String, everyFloor allFloors: Bool = false) -> Content {
        let palette = isDark ? IndoorPlanPalette.dark : .light
        let units = allFloors ? [] : features.compactMap(Unit.init)
        let (seatedPOIs, outlineOf) = seated(pois, in: units, features: features)
        let (unitOf, primary) = placesInUnits(units, pois: seatedPOIs, outlines: outlineOf)
        // A unit's tint from the place in it, where its own tags don't say: an unnamed room, or
        // one named like the place. A named room is something of its own (Grand Central's
        // information booth), whatever pins landed in it.
        var placeCategory: [Int64: IndoorPOI.Category] = [:]
        for (index, poi) in primary where ![.service, .other].contains(poi.category) {
            let unit = units[index].feature
            guard outlineOf[poi.id] == index || unit.name.map({ IndoorViewModel.sameName($0, poi.name) }) ?? true else { continue }
            placeCategory[unit.id] = poi.category
        }
        // The place each unit is on each of its floors, so a tap on a unit opens the place on
        // the floor shown (`unitPlace`).
        var placeOfUnit: [Int64: [Double: String]] = [:]
        for (index, byFloor) in placesByFloor(units, pois: seatedPOIs, outlines: outlineOf) {
            placeOfUnit[units[index].feature.id] = byFloor.mapValues(\.id)
        }
        // A mall building is a floor plate under every level, however few of its stores are mapped.
        // Its property line isn't: that would pave over the lots and streets inside it. With the
        // buildings mapped they are the floor; with only points the line keeps a faint wash.
        let pointsOnly = !isAirport && !pois.isEmpty && !features.contains {
            $0.isArea && !$0.levels.isEmpty && [.room, .shop, .amenity, .corridor].contains($0.kind)
        }
        // One plain building alone is a vacated store (Tanger Kansas City), not the mall's floor.
        let siteBuildings = context.count { $0.subtype == IndoorFeature.siteBuilding }
        let hasSiteBuildings = siteBuildings >= 2
        let isBareSite = features.contains { $0.kind == .footprint && $0.isSite } && (pointsOnly || !buildings.isEmpty || hasSiteBuildings || isMostlyOutdoors(features, hasBuildings: siteBuildings > 0))
        let siteWash = isDark ? "rgba(103,127,164,0.4)" : "rgba(208,221,239,0.4)"
        var shapes: [Feature] = []
        for building in buildings where building.coordinates.count >= 4 {
            var plate = Feature(geometry: .polygon(Polygon([building.coordinates])))
            // No tap or place of its own: the property line it stands in takes the taps.
            plate.properties = ["floors": .string(everyFloor), "context": .boolean(true),
                                "fill": .string(palette.footprint), "stroke": .string(palette.footprintEdge),
                                "width": .number(2.2), "order": .number(0.25)]
            shapes.append(plate)
        }
        // A faint base under the actual floor. No place key, extrusion or tap target.
        for outline in context where outline.isPlanContext && outline.coordinates.count >= 4 {
            // A site's building is a floor plate, like the mall buildings above, under any store shape in it.
            let isPlate = hasSiteBuildings && outline.subtype == IndoorFeature.siteBuilding
            let retail = outline.kind == .shop && !["vacant", IndoorFeature.siteBuilding].contains(outline.subtype)
            let tint = isPlate ? (fill: palette.footprint, stroke: palette.footprintEdge) : palette.room(for: retail ? .shop : nil)
            var shape = Feature(geometry: .polygon(Polygon([outline.coordinates])))
            shape.properties = ["floors": .string(everyFloor), "context": .boolean(true),
                                "fill": .string(tint.fill), "stroke": .string(tint.stroke),
                                "width": .number(isPlate ? 2.2 : 1.6), "order": .number(isPlate ? 0.25 : 0.5)]
            shapes.append(shape)
        }
        for feature in features {
            // A room or corridor mapped with no floor could be on any of them: left off, as a shop
            // with no floor is. Only the venue's outline is under every floor.
            guard feature.kind == .footprint || !feature.levels.isEmpty,
                  let style = shapeStyle(feature, isAirport: isAirport, palette: palette,
                                         placeCategory: placeCategory[feature.id]) else { continue }
            let ring = feature.coordinates
            var shape: Feature
            if feature.isArea || feature.kind == .footprint {
                guard ring.count >= 4 else { continue }
                shape = Feature(geometry: .polygon(Polygon([ring])))
            } else {
                guard ring.count >= 2 else { continue }
                shape = Feature(geometry: .lineString(LineString(ring)))
            }
            shape.identifier = .string("\(feature.id)")
            shape.properties = [
                // The footprint is under every floor of its building.
                "floors": .string(feature.kind == .footprint ? everyFloor : floorsValue(feature.levels)),
                "fill": .string(isBareSite && feature.kind == .footprint ? siteWash : style.fill),
                "stroke": .string(style.stroke),
                "width": .number(style.width),
                "order": .number(style.order),
                // Its outline takes the taps between rooms (`footprintHitLayerID`).
                "footprint": .boolean(feature.kind == .footprint),
                // The floors its outline is mapped on, for its taps (drawn under every floor).
                "footprintFloors": .string(floorsValue(feature.levels)),
            ]
            for (level, place) in placeOfUnit[feature.id] ?? [:] { shape.properties?[placeKey(level)] = .string(place) }
            shapes.append(shape)
        }
        var images: [String: PlanImage] = [:]
        var places: [Feature] = []
        for poi in pois {
            let isGate = poi.category == .gate
            // A gate mapped with no floor is still at its stand, so it shows on every floor; any
            // other place with no floor, or only a guessed one (Apple's places nothing floors:
            // `IndoorViewModel.resolvedFloors`' main floor), is left to the directory. A name on
            // the wrong floor sends people up the wrong escalator.
            guard allFloors || isGate || (!poi.floors.isEmpty && !poi.floorIsGuess) else { continue }
            let icon = isGate ? gateImage(floorKnown: !poi.floors.isEmpty, prefix: prefix, isDark: isDark)
                              : discImage(for: poi, prefix: prefix, isDark: isDark)
            guard let icon else { continue }
            images[icon.id] = icon
            // Keep the tap destination unchanged. Center only a confirmed tenant of a
            // single floor, never an ATM inside a shop or a pin shared by several levels.
            var anchor = poi.coordinate
            if let index = unitOf[poi.id], primary[index]?.id == poi.id,
               poi.floors.count == 1, [.shop, .food, .service].contains(poi.category),
               let inside = MapboxTapSelection.interiorPoint(of: [units[index].feature.coordinates]) {
                anchor = inside
            }
            var place = Feature(geometry: .point(Point(anchor)))
            place.identifier = .string(poi.id)
            let unitArea = unitOf[poi.id].map { units[$0].area }
            // A unit's size speaks for its own place only, not a restroom or cash machine in it.
            let isUnitsOwn = unitOf[poi.id].map { primary[$0]?.id == poi.id } ?? false
            let tier = Tier.of(poi, unitArea: isUnitsOwn ? unitArea : nil)
            place.properties = [
                "id": .string(poi.id),
                "name": .string(poi.mapLabel),
                "icon": .string(icon.id),
                "gate": .boolean(isGate),
                "tier": .number(Double(tier.rawValue)),
                "floors": .string(allFloors ? everyFloor : floorsValue(poi.floors)),
                "text": .string(isGate ? (poi.floors.isEmpty ? palette.gateHex : Self.hex(IndoorPOIStyle.gateText))
                                       : palette.textHex(for: poi.category)),
                "rank": .number(rank(poi, unitArea: isUnitsOwn ? unitArea : nil)),
                "dot": .string(Self.hex(UIColor(IndoorPOIStyle.color(for: poi.category)))),
            ]
            places.append(place)
        }
        let outlines = features.filter { $0.kind == .footprint && $0.coordinates.count >= 4 }
        return Content(key: key, prefix: prefix, shapes: shapes, places: places, venue: isBareSite ? [] : venueFeatures(outlines),
                       images: images.values.sorted { $0.id < $1.id }, isDark: isDark)
    }

    /// How much of a property line its fullest floor has to cover to be a building rather than a property. Only asked where
    /// `minimumStores` are outlined: the open-air centers mapped that fully cover 15% or less (Easton Town Center 7%, Outlets
    /// at Castle Rock 14%, Short Pump 15%), but so do two enclosed malls (`opensOntoWalkways`).
    static let builtShare = 0.25
    /// Fewer outlined stores than this say nothing of what the rest of the property is: Redi, Danbury Fair, Square One and
    /// most other malls have under ten outlines and their stores as points, so they cover next to none of it (#248).
    static let minimumStores = 20
    /// Open-air centers their outlines don't give away: Mizner Park and Whalers Village are mapped so fully that they cover
    /// more, and Ala Moana Center, Liverpool One and Coal Drops Yard have under `minimumStores`.
    static let openAirSites: Set<Int64> = [919029300, 919029301, 647961171, 218572753, 1060162567, 500008118]

    /// Whether a mall known only by its property line is separate buildings with streets and lots between them, none of
    /// which are mapped as the mall's: not one floor to pave it with (#211). An enclosed mall keeps its floor and the dim
    /// around it, as does one whose stores are too thinly mapped to tell (#248), unless `hasBuildings`: a building of its own
    /// is mapped on the property, which our cells have only where there are several.
    nonisolated static func isMostlyOutdoors(_ features: [IndoorFeature], hasBuildings: Bool = false) -> Bool {
        let sites = features.filter { $0.kind == .footprint && $0.isSite }
        guard let site = sites.max(by: { IndoorViewModel.area(of: $0.coordinates) < IndoorViewModel.area(of: $1.coordinates) }) else { return false }
        if openAirSites.contains(site.id) { return true }
        let stores = features.filter { $0.isArea && !$0.levels.isEmpty && [.room, .shop, .amenity].contains($0.kind) }
        guard hasBuildings || stores.count >= minimumStores else { return false }
        let walkways = features.filter { $0.isArea && !$0.levels.isEmpty && [.corridor, .area].contains($0.kind) }
        var built: [Double: Double] = [:]
        for unit in stores + walkways {
            for level in unit.levels { built[level, default: 0] += IndoorViewModel.area(of: unit.coordinates) }
        }
        return (built.values.max() ?? 0) < builtShare * IndoorViewModel.area(of: site.coordinates) && !opensOntoWalkways(stores, walkways)
    }

    /// Whether most stores stand on an indoor walkway of their floor, which only an enclosed mall's do: 96% at Yorktown Center
    /// and about 70% at Woodland Hills Mall, whose property lines take in so much parking that they cover under 10% of it. At
    /// the open-air centers it is 10% or less.
    nonisolated private static func opensOntoWalkways(_ stores: [IndoorFeature], _ walkways: [IndoorFeature]) -> Bool {
        guard !walkways.isEmpty else { return false }
        let indoors = stores.count { store in
            walkways.contains { !Set($0.levels).isDisjoint(with: store.levels) && IndoorViewModel.touches(store.coordinates, $0.coordinates, within: 1) }
        }
        return indoors * 2 > stores.count
    }

    /// How far past the venue the dimmed world reaches: further than the screen shows at the
    /// widest zoom a plan is drawn at (`IndoorViewModel.maxCameraDistance`).
    static let dimReach = 0.2

    /// The dim around the venue (a box with the venue cut out of it) and the venue's slab.
    /// The largest outline only: holes that overlap or nest (a wing inside its building) would
    /// leave a dimmed patch inside the venue.
    static func venueFeatures(_ outlines: [IndoorFeature]) -> [Feature] {
        let largest = outlines.max { IndoorViewModel.area(of: $0.coordinates) < IndoorViewModel.area(of: $1.coordinates) }
        let rings = (largest.map { [$0] } ?? []).map { outline -> [CLLocationCoordinate2D] in
            var ring = outline.coordinates
            if let first = ring.first, let last = ring.last, first.latitude != last.latitude || first.longitude != last.longitude {
                ring.append(first)
            }
            return ring
        }
        guard !rings.isEmpty else { return [] }
        let all = rings.flatMap { $0 }
        let lats = all.map(\.latitude), lons = all.map(\.longitude)
        guard let south = lats.min(), let north = lats.max(), let west = lons.min(), let east = lons.max() else { return [] }
        let dLat = dimReach, dLon = dimReach / max(0.2, cos((south + north) / 2 * .pi / 180))
        // RFC 7946 winding: the outside counter-clockwise, its holes clockwise, as Mapbox tells
        // a hole from another polygon by its winding.
        let box = [(south - dLat, west - dLon), (south - dLat, east + dLon), (north + dLat, east + dLon),
                   (north + dLat, west - dLon), (south - dLat, west - dLon)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let holes = rings.map { signedArea($0) > 0 ? Array($0.reversed()) : $0 }
        var mask = Feature(geometry: .polygon(Polygon([box] + holes)))
        mask.properties = ["role": .string("mask")]
        let slabs = rings.map { ring -> Feature in
            var slab = Feature(geometry: .polygon(Polygon([signedArea(ring) < 0 ? Array(ring.reversed()) : ring])))
            slab.properties = ["role": .string("slab")]
            return slab
        }
        return [mask] + slabs
    }

    nonisolated static func hex(_ colour: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        colour.getRed(&r, green: &g, blue: &b, alpha: &a)
        // Extended sRGB can step outside 0...1.
        (r, g, b) = (min(max(r, 0), 1), min(max(g, 0), 1), min(max(b, 0), 1))
        return String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }

    /// Positive when the ring runs counter-clockwise (longitude across, latitude up).
    static func signedArea(_ ring: [CLLocationCoordinate2D]) -> Double {
        zip(ring, ring.dropFirst()).reduce(0) { $0 + ($1.0.longitude * $1.1.latitude - $1.1.longitude * $1.0.latitude) } / 2
    }

    /// Lower places first: within a tier, prominent places, then those whose floor is known, and
    /// among equals the one in the bigger unit (a flagship before a kiosk).
    static func rank(_ poi: IndoorPOI, unitArea: Double? = nil) -> Double {
        if poi.category == .gate { return poi.floors.isEmpty ? 1 : 0 }
        let base: Double = switch poi.category {
        case .food, .shop, .lounge, .attraction: 10
        case .security, .checkIn, .baggage, .transit, .ground, .parking: 12
        case .restroom, .info: 20
        default: 30
        }
        let size = unitArea.map { min(1.5, log10(max(1, $0)) / 3) } ?? 0
        return base + (poi.isProminent ? 0 : 4) + (poi.floorIsGuess ? 2 : 0) - size
    }

    struct ShapeStyle: Equatable {
        let fill: String
        let stroke: String
        let width: Double
        let order: Double
    }

    /// A shape's fill and outline: the venue's floor a shade off the street, corridors lightest,
    /// restrooms and checkpoints tinted by what they are or, untagged, by the place standing in them
    /// (`placeCategory`), and every other unit plain.
    static func shapeStyle(_ feature: IndoorFeature, isAirport: Bool, palette: IndoorPlanPalette,
                           placeCategory: IndoorPOI.Category? = nil) -> ShapeStyle? {
        switch feature.kind {
        case .landside, .gate: return nil
        case .footprint:
            return ShapeStyle(fill: palette.footprint, stroke: palette.footprintEdge, width: 2.2, order: 0)
        case .area:
            return ShapeStyle(fill: palette.area, stroke: palette.wall, width: 0.8, order: 1)
        case .corridor:
            return ShapeStyle(fill: palette.corridor, stroke: palette.wall, width: 0.6, order: 2)
        case .wall:
            return ShapeStyle(fill: palette.wall, stroke: palette.wall, width: 1.2, order: 5)
        case .stairs:
            return ShapeStyle(fill: palette.stairs, stroke: palette.stairs, width: 1.6, order: 6)
        case .room, .shop, .amenity:
            guard feature.isArea else {
                return ShapeStyle(fill: palette.wall, stroke: palette.wall, width: 1, order: 5)
            }
            let own = feature.kind == .room && feature.subtype == nil
                ? (isAirport ? feature.name.flatMap(IndoorPOI.airportService(named:)) : nil)
                : IndoorPOI.category(osmKind: feature.kind, subtype: feature.subtype, name: feature.name, isAirport: isAirport)
            let category = own.flatMap { [.service, .other].contains($0) ? nil : $0 } ?? placeCategory ?? own
            let tint = palette.room(for: category)
            return ShapeStyle(fill: tint.fill, stroke: tint.stroke, width: 1.7, order: unitOrder)
        }
    }

    // MARK: Images

    /// An icon the layers use: a place's disc or a gate's plate.
    struct PlanImage: Identifiable {
        let id: String
        let image: UIImage
        var contentInsets: UIEdgeInsets = .zero
    }

    nonisolated(unsafe) private static let imageCache = NSCache<NSString, UIImage>()

    private static func cached(_ id: String, _ draw: () -> UIImage?) -> UIImage? {
        if let image = imageCache.object(forKey: id as NSString) { return image }
        guard let image = draw() else { return nil }
        imageCache.setObject(image, forKey: id as NSString)
        return image
    }

    /// A place badge's image id, without drawing it.
    static func discID(for poi: IndoorPOI, prefix: String, isDark: Bool = false) -> String {
        "\(prefix)-\(discKey(for: poi, isDark: isDark))"
    }
    private static func discKey(for poi: IndoorPOI, isDark: Bool) -> String {
        "disc-\(poi.category.rawValue)-\(IndoorPOIStyle.symbol(for: poi))" + (isDark ? "-night" : "")
    }
    /// A gate plate's image id, without drawing it.
    static func gateID(floorKnown: Bool, prefix: String, isDark: Bool = false) -> String {
        "\(prefix)-\(gateKey(floorKnown: floorKnown, isDark: isDark))"
    }
    private static func gateKey(floorKnown: Bool, isDark: Bool) -> String {
        (floorKnown ? "gate" : "gate-unfloored") + (isDark ? "-night" : "")
    }

    /// Apple's place badge: a disc that shades from light to deep under a white glyph, with no ring
    /// by day; at night its ring and its glyph are dark.
    static func discImage(for poi: IndoorPOI, prefix: String, isDark: Bool = false) -> PlanImage? {
        let symbol = IndoorPOIStyle.symbol(for: poi)
        let key = discKey(for: poi, isDark: isDark)
        let image = cached(key) {
            let size: CGFloat = 24
            let configuration = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
            guard let glyph = (UIImage(systemName: symbol, withConfiguration: configuration)
                               ?? UIImage(systemName: "circle.fill", withConfiguration: configuration))?
                .withTintColor(IndoorPOIStyle.glyphColor(for: poi.category, isDark: isDark), renderingMode: .alwaysOriginal)
            else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { drawing in
                let rect = CGRect(x: 1.5, y: 1.5, width: size - 3, height: size - 3)
                let context = drawing.cgContext
                context.setShadow(offset: CGSize(width: 0, height: 0.6), blur: 1.4, color: UIColor.black.withAlphaComponent(isDark ? 0.45 : 0.3).cgColor)
                (isDark ? IndoorPOIStyle.nightRing : UIColor.white).setFill()
                UIBezierPath(ovalIn: rect).fill()
                context.setShadow(offset: .zero, blur: 0, color: nil)
                UIBezierPath(ovalIn: rect.insetBy(dx: isDark ? 1.8 : 0.4, dy: isDark ? 1.8 : 0.4)).addClip()
                let (top, bottom) = IndoorPOIStyle.shades(for: poi.category, isDark: isDark)
                if let shade = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [top.cgColor, bottom.cgColor] as CFArray, locations: nil) {
                    context.drawLinearGradient(shade, start: CGPoint(x: 0, y: rect.minY), end: CGPoint(x: 0, y: rect.maxY), options: [])
                }
                let fit = min(1, 12.5 / max(glyph.size.width, glyph.size.height))
                let glyphSize = CGSize(width: glyph.size.width * fit, height: glyph.size.height * fit)
                glyph.draw(in: CGRect(x: (size - glyphSize.width) / 2, y: (size - glyphSize.height) / 2,
                                      width: glyphSize.width, height: glyphSize.height))
            }
        }
        return image.map { PlanImage(id: "\(prefix)-\(key)", image: $0) }
    }

    /// The gate tag's plate, stretched around its text (`iconTextFit`): solid yellow when the
    /// gate's floor is known, a dark plate with a yellow edge when it shows on every floor.
    /// The plate is Apple's: nearly square, plain at night and edged in white by day.
    static func gateImage(floorKnown: Bool, prefix: String, isDark: Bool = false) -> PlanImage? {
        let key = gateKey(floorKnown: floorKnown, isDark: isDark)
        let image = cached(key) {
            let size = CGSize(width: 18, height: 18), radius: CGFloat = 3
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 0.75)
                let plate = UIBezierPath(roundedRect: rect, cornerRadius: radius)
                let yellow = IndoorPOIStyle.gatePlate(isDark: isDark)
                (floorKnown ? yellow : UIColor.black.withAlphaComponent(0.72)).setFill()
                plate.fill()
                (!floorKnown ? yellow : isDark ? .clear : .white).setStroke()
                plate.lineWidth = 1.5
                plate.stroke()
            }
            // Only the middle stretches: the rounded corners keep their shape at any text width.
            return drawn.resizableImage(withCapInsets: UIEdgeInsets(top: 6, left: 6, bottom: 6, right: 6), resizingMode: .stretch)
        }
        return image.map { PlanImage(id: "\(prefix)-\(key)", image: $0, contentInsets: UIEdgeInsets(top: 3, left: 4, bottom: 3, right: 4)) }
    }
}

/// The plan's colours, as hex strings the layers read from each shape (`Exp(.toColor)`).
///
/// One look for every venue, Apple Maps': flat units a shade darker than the corridors, parted by thin
/// pale walls, with only restrooms and checkpoints tinted. The badges say what a place is.
struct IndoorPlanPalette {
    let footprint, footprintEdge, area, corridor, wall, stairs, gateHex: String
    let rooms: [IndoorPOI.Category: (fill: String, stroke: String)]
    let plainRoom: (fill: String, stroke: String)
    let texts: [IndoorPOI.Category: String]
    let plainText: String

    func room(for category: IndoorPOI.Category?) -> (fill: String, stroke: String) {
        category.flatMap { rooms[$0] } ?? plainRoom
    }

    func textHex(for category: IndoorPOI.Category) -> String { texts[category] ?? plainText }

    /// Night, sampled from Apple Maps: the same colours as Mapbox's airport plans
    /// (`MapboxIndoorLayers.Palette.dark`). The shop, dining and service tints are our own: cool
    /// retail, warm dining and teal services, distinct from the lighter circulation space.
    static let dark = IndoorPlanPalette(
        footprint: "#5E6C88", footprintEdge: "#8F9EBA", area: "#8A97B2", corridor: "#8A97B2",
        wall: "#8A97B2", stairs: "#4B5465", gateHex: "#CFA416",
        rooms: [.shop: ("#50699A", "#A6BCE2"), .food: ("#965C48", "#E6AD8D"),
                .service: ("#316F7D", "#90CBD3"), .restroom: ("#855FAF", "#8A97B2"), .security: ("#A77B94", "#8A97B2")],
        plainRoom: ("#5E6C88", "#8A97B2"),
        texts: [:], plainText: "#E4EAF0")

    /// The same by day (`MapboxIndoorLayers.Palette.light`): muted blue-grey units on white
    /// walkways, a category only a breath of its hue. The badges carry the colour.
    static let light = IndoorPlanPalette(
        footprint: "#E2E7EF", footprintEdge: "#8E9BB0", area: "#FEFEFE", corridor: "#FEFEFE",
        wall: "#FEFEFE", stairs: "#C9D1DD", gateHex: "#FFC70D",
        rooms: [.shop: ("#D3DBE7", "#F8FAFD"), .food: ("#DBDAE3", "#F8FAFD"),
                .service: ("#CCDAE4", "#F8FAFD"), .restroom: ("#D5D1E6", "#F8FAFD"), .security: ("#E3D6DF", "#F8FAFD")],
        plainRoom: ("#D9DFE9", "#F8FAFD"),
        texts: [:], plainText: "#5C5C60")
}

extension UIColor {
    func mixed(with other: UIColor, _ share: CGFloat) -> UIColor {
        var a = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0)), b = a
        getRed(&a.0, green: &a.1, blue: &a.2, alpha: &a.3)
        other.getRed(&b.0, green: &b.1, blue: &b.2, alpha: &b.3)
        return UIColor(red: a.0 + (b.0 - a.0) * share, green: a.1 + (b.1 - a.1) * share, blue: a.2 + (b.2 - a.2) * share, alpha: a.3)
    }

    /// 0xRRGGBB.
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}
