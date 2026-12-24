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
        /// A unit disc's radius in pixels at zoom 15 (`unitRadius`), for this venue's latitude.
        var unitRadius: Double = 0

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
    static let fadeIn: (start: Double, end: Double) = (15.6, 16.4)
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
        let radius = content.unitRadius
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
        // A place on a floor mapped with no unit outlines (Hudson Yards, Grand Central's dining
        // concourse): a tinted disc of a shopfront's size where it stands, so the floor reads as
        // stores and not as an empty slab. Metres, not pixels: it grows with the plan.
        CircleLayer(id: "\(prefix)-units-\(set)", source: "\(prefix)-places")
            .filter(Exp(.all) { Exp(.eq) { Exp(.get) { "unit" }; true }; Self.onFloor(level) })
            .circleRadius(Exp(.interpolate) {
                Exp(.exponential) { 2 }; Exp(.zoom)
                15; radius
                22; radius * 128
            })
            .circleColor(Exp(.toColor) { Exp(.get) { "unitFill" } })
            .circleStrokeColor(Exp(.toColor) { Exp(.get) { "unitStroke" } })
            .circleStrokeWidth(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 16; 0.6; 19; 1.4 })
            // Soft, so neighbouring shopfronts read as a row rather than a pile.
            .circleOpacity(Self.zoomFade(opacity * 0.45))
            .circleOpacityTransition(fade)
            .circleStrokeOpacity(Self.zoomFade(opacity * 0.9))
            .circleStrokeOpacityTransition(fade)
            .circlePitchAlignment(.map)
            .circleEmissiveStrength(1)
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
            case .shopfront: 16.6
            case .amenities: 17
            case .kiosk: 17.2
            case .services: 18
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
            .iconSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; anchor ? 0.85 : 0.7; 18; 0.9; 20; 1 })
            .textField(Exp(.get) { "name" })
            .textFont(anchor ? ["DIN Pro Bold", "Arial Unicode MS Bold"] : ["DIN Pro Medium", "Arial Unicode MS Regular"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; anchor ? 11.5 : 10; 17; anchor ? 13 : 11; 20; anchor ? 15 : 13 })
            // Beside the icon on whichever side has room, as Apple and Standard place names.
            .textVariableAnchor([.left, .right, .top, .bottom])
            .textRadialOffset(1.05)
            .textMaxWidth(7)
            .textJustify(.auto)
            .textColor(Exp(.toColor) { Exp(.get) { "text" } })
            .textHaloColor(content.isDark ? UIColor(red: 0.1, green: 0.11, blue: 0.15, alpha: 0.95)
                                          : UIColor(white: 1, alpha: 0.95))
            .textHaloWidth(1.4)
            // Close in, names pack tighter, so a mall's every shopfront has room by zoom 19–20.
            .textPadding(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 17; 2; 19; 0.5 })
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

    /// A floor with fewer unit outlines than this is drawn as mapped without them: its places
    /// get discs (Grand Central's dining concourse has one room and dozens of counters).
    static let mappedFloorUnits = 5

    /// A unit disc's radius on the ground (`planLayers`): a small shopfront.
    static let unitDiscMetres = 4.5

    /// `metres` in pixels at zoom 15, at `latitude` (Mapbox's 512-pixel tiles).
    static func pixels(metres: Double, atZoom15Latitude latitude: Double) -> Double {
        metres / (78_271.517 * cos(latitude * .pi / 180) / 32_768)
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

    /// Which unit each place stands in (the smallest holding it on one of its floors), and each
    /// unit's own place: the one named like the unit, else the one nearest its middle. Apple's
    /// and OSM's places tint the bare rooms they stand in (Aventura maps 257 unnamed rooms) and
    /// tell an anchor's big unit from a kiosk's.
    static func placesInUnits(_ units: [Unit], pois: [IndoorPOI]) -> (unitOf: [String: Int], primary: [Int: IndoorPOI]) {
        var unitOf: [String: Int] = [:]
        var members: [Int: [IndoorPOI]] = [:]
        for poi in pois where poi.category != .gate && !poi.floors.isEmpty && !poi.floorIsGuess {
            var best: Int?
            for (index, unit) in units.enumerated() where unit.holds(poi) {
                if best.map({ unit.area < units[$0].area }) ?? true { best = index }
            }
            guard let best else { continue }
            unitOf[poi.id] = best
            members[best, default: []].append(poi)
        }
        var primary: [Int: IndoorPOI] = [:]
        for (index, inside) in members {
            primary[index] = ownPlace(of: units[index].feature, among: inside)
        }
        return (unitOf, primary)
    }

    /// A unit's own place on each of its floors: a unit mapped across two floors (an anchor
    /// store's, a double-height hall) can hold one store downstairs and another up, and a tap
    /// on the floor shown opens only that floor's. A place on several floors is matched floor by
    /// floor to the smallest unit holding it on that floor, so a store mapped on two floors
    /// stands in each floor's own unit, not only the one picked for its tier (`placesInUnits`).
    static func placesByFloor(_ units: [Unit], pois: [IndoorPOI]) -> [Int: [Double: IndoorPOI]] {
        var members: [Int: [Double: [IndoorPOI]]] = [:]
        for poi in pois where poi.category != .gate && !poi.floors.isEmpty && !poi.floorIsGuess {
            for level in Set(poi.floors) {
                var best: Int?
                for (index, unit) in units.enumerated()
                where unit.feature.levels.contains(level) && unit.holds(poi, on: level) {
                    if best.map({ unit.area < units[$0].area }) ?? true { best = index }
                }
                if let best { members[best, default: [:]][level, default: []].append(poi) }
            }
        }
        var result: [Int: [Double: IndoorPOI]] = [:]
        for (index, byLevel) in members {
            for (level, here) in byLevel {
                if let own = ownPlace(of: units[index].feature, among: here) { result[index, default: [:]][level] = own }
            }
        }
        return result
    }

    /// The one named like the unit, else a store (before the restroom or cash machine whose pin
    /// landed in it) nearest the unit's middle.
    private static func ownPlace(of unit: IndoorFeature, among inside: [IndoorPOI]) -> IndoorPOI? {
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
                                    isDark: Bool, key: String, prefix: String, everyFloor allFloors: Bool = false) -> Content {
        let palette = isAirport ? (isDark ? IndoorPlanPalette.airportDark : .airportLight) : isDark ? .dark : .light
        let units = allFloors ? [] : features.compactMap(Unit.init)
        let (unitOf, primary) = placesInUnits(units, pois: pois)
        // A unit's tint from the place in it, where its own tags don't say: an unnamed room, or
        // one named like the place. A named room is something of its own (Grand Central's
        // information booth), whatever pins landed in it.
        var placeCategory: [Int64: IndoorPOI.Category] = [:]
        for (index, poi) in primary where ![.service, .other].contains(poi.category) {
            let unit = units[index].feature
            guard unit.name.map({ IndoorViewModel.sameName($0, poi.name) }) ?? true else { continue }
            placeCategory[unit.id] = poi.category
        }
        // The place each unit is on each of its floors, so a tap on a unit opens the place on
        // the floor shown (`unitPlace`).
        var placeOfUnit: [Int64: [Double: String]] = [:]
        for (index, byFloor) in placesByFloor(units, pois: pois) {
            placeOfUnit[units[index].feature.id] = byFloor.mapValues(\.id)
        }
        var shapes: [Feature] = []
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
                "fill": .string(style.fill),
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
        var discs: [IndoorPOI] = []
        var unitsPerFloor: [Double: Int] = [:]
        for unit in units { for level in unit.feature.levels { unitsPerFloor[level, default: 0] += 1 } }
        for poi in pois {
            let isGate = poi.category == .gate
            // A gate mapped with no floor is still at its stand, so it shows on every floor; any
            // other place with no floor, or only a guessed one (Apple's places nothing floors:
            // `IndoorViewModel.resolvedFloors`' main floor), is left to the directory. A name on
            // the wrong floor sends people up the wrong escalator.
            guard allFloors || isGate || (!poi.floors.isEmpty && !poi.floorIsGuess) else { continue }
            let icon = isGate ? gateImage(floorKnown: !poi.floors.isEmpty, prefix: prefix, isAirport: isAirport, isDark: isDark)
                              : discImage(for: poi, prefix: prefix, isAirport: isAirport, isDark: isDark)
            guard let icon else { continue }
            images[icon.id] = icon
            var place = Feature(geometry: .point(Point(poi.coordinate)))
            place.identifier = .string(poi.id)
            let unitArea = unitOf[poi.id].map { units[$0].area }
            // A unit's size speaks for its own place only, not a restroom or cash machine in it.
            let isUnitsOwn = unitOf[poi.id].map { primary[$0]?.id == poi.id } ?? false
            let tier = Tier.of(poi, unitArea: isUnitsOwn ? unitArea : nil)
            // On a floor mapped with no units, its own disc stands for one (not a gate, a lift or
            // a cash machine). Where units are mapped, one outside them is a kiosk or a pin off by
            // a few metres, and a disc in the corridor would only clutter it.
            var ownsDisc = !allFloors && !isGate && ![.service, .other].contains(poi.category)
                && poi.floors.allSatisfy { (unitsPerFloor[$0] ?? 0) < Self.mappedFloorUnits }
            // One disc per shopfront: a store listed twice a step apart is drawn once.
            if ownsDisc {
                ownsDisc = !discs.contains { Set($0.floors) == Set(poi.floors)
                    && IndoorViewModel.metres(from: $0.coordinate, to: poi.coordinate) < Self.unitDiscMetres }
                if ownsDisc { discs.append(poi) }
            }
            let tint = palette.room(for: poi.category)
            place.properties = [
                "id": .string(poi.id),
                "name": .string(poi.mapLabel),
                "icon": .string(icon.id),
                "gate": .boolean(isGate),
                "tier": .number(Double(tier.rawValue)),
                "floors": .string(allFloors ? everyFloor : floorsValue(poi.floors)),
                "text": .string(isGate ? (poi.floors.isEmpty ? palette.gateHex : isAirport ? Self.hex(IndoorPOIStyle.gateText) : "#000000")
                                       : palette.textHex(for: poi.category)),
                "rank": .number(rank(poi, unitArea: isUnitsOwn ? unitArea : nil)),
                "unit": .boolean(ownsDisc),
                "unitFill": .string(tint.fill),
                "unitStroke": .string(tint.stroke),
                "dot": .string(Self.hex(UIColor(IndoorPOIStyle.color(for: poi.category, isAirport: isAirport)))),
            ]
            places.append(place)
        }
        let outlines = features.filter { $0.kind == .footprint && $0.coordinates.count >= 4 }
        let latitude = outlines.first?.coordinates.first?.latitude ?? pois.first?.coordinate.latitude ?? 0
        return Content(key: key, prefix: prefix, shapes: shapes, places: places, venue: venueFeatures(outlines),
                       images: images.values.sorted { $0.id < $1.id }, isDark: isDark,
                       unitRadius: pixels(metres: unitDiscMetres, atZoom15Latitude: latitude))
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
    /// and units tinted by what they are (food orange, shops gold, restrooms blue, security red,
    /// lounges violet), or, untagged, by the place standing in them (`placeCategory`).
    static func shapeStyle(_ feature: IndoorFeature, isAirport: Bool, palette: IndoorPlanPalette,
                           placeCategory: IndoorPOI.Category? = nil) -> ShapeStyle? {
        switch feature.kind {
        case .landside, .gate: return nil
        case .footprint:
            return ShapeStyle(fill: palette.footprint, stroke: palette.footprintEdge, width: 2.6, order: 0)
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
            return ShapeStyle(fill: tint.fill, stroke: tint.stroke, width: 1.2, order: unitOrder)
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

    /// Apple's place badge: a coloured disc with a white glyph. At an airport the disc shades from light
    /// to deep with no ring by day; at night its ring and its glyph are dark.
    static func discImage(for poi: IndoorPOI, prefix: String, isAirport: Bool = false, isDark: Bool = false) -> PlanImage? {
        let symbol = IndoorPOIStyle.symbol(for: poi)
        let key = "disc-\(poi.category.rawValue)-\(symbol)" + (isAirport ? isDark ? "-airport-night" : "-airport" : "")
        let colour = UIColor(IndoorPOIStyle.color(for: poi.category, isAirport: isAirport))
        let image = cached(key) {
            let size: CGFloat = 24
            let configuration = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
            guard let glyph = (UIImage(systemName: symbol, withConfiguration: configuration)
                               ?? UIImage(systemName: "circle.fill", withConfiguration: configuration))?
                .withTintColor(isAirport ? IndoorPOIStyle.glyphColor(for: poi.category, isDark: isDark) : .white, renderingMode: .alwaysOriginal)
            else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { drawing in
                let rect = CGRect(x: 1.5, y: 1.5, width: size - 3, height: size - 3)
                if isAirport {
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
                } else {
                    colour.setFill()
                    UIBezierPath(ovalIn: rect).fill()
                    UIColor.white.withAlphaComponent(0.95).setStroke()
                    let ring = UIBezierPath(ovalIn: rect.insetBy(dx: 0.6, dy: 0.6))
                    ring.lineWidth = 1.4
                    ring.stroke()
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
    /// At an airport the plate is Apple's: nearly square, plain at night and edged in white by day.
    static func gateImage(floorKnown: Bool, prefix: String, isAirport: Bool = false, isDark: Bool = false) -> PlanImage? {
        let key = (floorKnown ? "gate" : "gate-unfloored") + (isAirport ? isDark ? "-airport-night" : "-airport" : "")
        let image = cached(key) {
            let size = CGSize(width: 18, height: 18), radius: CGFloat = isAirport ? 2.5 : 4.5
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 0.75)
                let plate = UIBezierPath(roundedRect: rect, cornerRadius: radius)
                let yellow = isAirport ? IndoorPOIStyle.gatePlate(isDark: isDark) : UIColor(IndoorPOIStyle.color(for: .gate))
                (floorKnown ? yellow : UIColor.black.withAlphaComponent(0.72)).setFill()
                plate.fill()
                (!floorKnown ? yellow : isAirport ? isDark ? .clear : .white : UIColor.black.withAlphaComponent(0.18)).setStroke()
                plate.lineWidth = floorKnown && !isAirport ? 0.75 : 1.5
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
/// Tints strong enough to tell a food court from a row of shops at a glance in either light:
/// light units are pastel over a warm grey floor with white corridors; dark units are deep
/// tones over a near-black floor with lighter corridors, each with a wall in the tint's own hue.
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

    static let light = IndoorPlanPalette(
        footprint: "#DEDBD3", footprintEdge: "#6F6A62", area: "#E7E4DD", corridor: "#FFFFFF",
        wall: "#B3ADA2", stairs: "#E8902E", gateHex: "#F2C200",
        rooms: [
            .food: ("#FFD2AE", "#E58A47"), .shop: ("#FBE39B", "#D4A520"), .restroom: ("#C9DBFF", "#5F8FE6"),
            .lounge: ("#E2D2FF", "#946FE0"), .security: ("#FFCDD1", "#DE6A75"), .checkIn: ("#CFDDF4", "#6E8FC6"),
            .baggage: ("#E9DAC4", "#AE8B5E"), .transit: ("#CAD9FF", "#5B84E3"), .attraction: ("#EED0FA", "#B874DA"),
            .info: ("#C9DBFF", "#5F8FE6"), .ground: ("#C4ECE6", "#3FAFA2"), .parking: ("#CAD9FF", "#5B84E3"),
            .service: ("#DDE2EA", "#8E99AB"), .gate: ("#FFF0A8", "#D9B300"),
        ],
        plainRoom: ("#F1EFEA", "#B7B1A6"),
        texts: [
            .food: "#A9470A", .shop: "#7E5A00", .lounge: "#6338B5", .attraction: "#7A2FA3", .security: "#AE1F2B",
            .restroom: "#2752B3", .transit: "#1E4FC0", .info: "#2752B3", .ground: "#0D6F68", .parking: "#2856B6",
            .checkIn: "#3A5A8C", .baggage: "#6A5030",
        ],
        plainText: "#45454D")

    static let dark = IndoorPlanPalette(
        footprint: "#2F3646", footprintEdge: "#C3CCE0", area: "#363D52", corridor: "#48516A",
        wall: "#6C7790", stairs: "#E0963A", gateHex: "#FFD21A",
        rooms: [
            .food: ("#7D4522", "#F29A5C"), .shop: ("#6E5716", "#E9C04A"), .restroom: ("#26437F", "#79A3F2"),
            .lounge: ("#4B3581", "#A98BF2"), .security: ("#7A2834", "#F08791"), .checkIn: ("#2F466C", "#86A6D8"),
            .baggage: ("#584630", "#C9A276"), .transit: ("#26458A", "#78A0F2"), .attraction: ("#5B2F78", "#CB8CEB"),
            .info: ("#26437F", "#79A3F2"), .ground: ("#1B5753", "#57CCBF"), .parking: ("#26458A", "#78A0F2"),
            .service: ("#3B4456", "#8E99AE"), .gate: ("#6B5B10", "#F2CF2A"),
        ],
        plainRoom: ("#3A4256", "#7B869E"),
        texts: [
            .food: "#FFB27A", .shop: "#FFD866", .lounge: "#C9B3FF", .attraction: "#E3B0FF", .security: "#FF9AA1",
            .restroom: "#A9C2FF", .transit: "#9DBBFF", .info: "#A9C2FF", .ground: "#7FDCD3", .parking: "#9DBBFF",
            .checkIn: "#B5C8E8", .baggage: "#DCC6AA",
        ],
        plainText: "#EEF0F5")

    /// An airport of ours at night (one Mapbox has no plan of): the same colours as Mapbox's plans
    /// (`MapboxIndoorLayers.Palette.dark`), units plain and only checkpoints and restrooms tinted.
    static let airportDark = IndoorPlanPalette(
        footprint: "#5E6C88", footprintEdge: "#8F9EBA", area: "#8A97B2", corridor: "#8A97B2",
        wall: "#8A97B2", stairs: "#4B5465", gateHex: "#CFA416",
        rooms: [.restroom: ("#766C95", "#8A97B2"), .security: ("#A77B94", "#8A97B2")],
        plainRoom: ("#5E6C88", "#8A97B2"),
        texts: [:], plainText: "#E4EAF0")

    /// The same by day (`MapboxIndoorLayers.Palette.light`).
    static let airportLight = IndoorPlanPalette(
        footprint: "#EBEBEB", footprintEdge: "#AAAAAA", area: "#FEFEFE", corridor: "#FEFEFE",
        wall: "#FEFEFE", stairs: "#E6DED0", gateHex: "#FFC70D",
        rooms: [.restroom: ("#E5DDEB", "#FEFEFE"), .security: ("#F5D8D9", "#FEFEFE")],
        plainRoom: ("#EBEBEB", "#FEFEFE"),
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
