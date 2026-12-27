import MapboxMaps
import OSLog
import SwiftUI

/// Airport floor plans from Mapbox's indoor tileset, styled like Apple Maps' venues: a slate (or
/// pale grey) terminal on a navy apron, lighter corridors, darker shop and restaurant rooms with thin gaps,
/// a badge for each place with its name beside it, and mustard gate plates.
///
/// Only the chosen floors are drawn (`phase`), and a floor change cross-fades: two sets of plan
/// layers take turns, as our own plan's do (`IndoorPlanLayers`). What's named depends on how
/// close you are (`Tier`): the gates first, then the ways through, then shops and food, then
/// restrooms, then the rest. Mapbox thins colliding labels by itself within a tier.
struct MapboxIndoorLayers: MapboxMaps.MapContent {
    let phase: MapboxIndoorPhase
    let isDark: Bool
    /// The map is tilted: the terminal stands as a block from afar, and close in the chosen
    /// floor's rooms rise as short walls, as Apple's do.
    var is3D = false
    /// An airport's ground in Apple's colours: navy at night, pale blue by day. Not over satellite.
    var showsApron = false
    /// The plan is open: the buildings round it are a soft slate at night, where the style's own are near black.
    var softensBuildings = false
    /// And its roads a flat grey with a faint edge, where the style's are cased in black. Not under
    /// traffic or a route, which lie on the style's own.
    var softensRoads = false
    /// The gates from further out, with the terminals' "Look Inside": not over a trip or a route.
    var showsFarGates = true
    /// Rooms small enough to be back rooms, shaded dark (`MapboxIndoorBackRooms`).
    var backRoomIDs: Set<String> = []
    /// The place whose card is up: its marker stands in for its badge.
    var hiddenID: String? = nil

    /// The rooms come in while you zoom rather than switching on, over the same zooms as our own
    /// plan's: the floor button shows by the same rule (`IndoorZoomGate.planShown`), so it never
    /// offers floors of a plan that isn't drawn.
    private static func zoomFade(_ value: Double) -> Exp { IndoorPlanLayers.zoomFade(value) }

    /// Rooms that rise as walls in 3D: not the corridors or open areas people walk through.
    private static let walkable = ["corridor", "post_security", "pre_security", "vacant"]

    private var onFloor: Exp { Self.onFloor(phase.current, phase.parts) }

    /// Rooms and labels of the floors; of one drawn for only some of its buildings, the ones in those.
    private static func onFloor(_ floorIDs: [String], _ parts: [String: MapboxIndoorFloorPart]) -> Exp {
        each(floorIDs, parts, floor: "floor_id") { isOne(of: $0.featureIDs, "id") }
    }

    /// The floors' own shapes, which say their building.
    private static func isFloor(_ floorIDs: [String], _ parts: [String: MapboxIndoorFloorPart]) -> Exp {
        each(floorIDs, parts, floor: "id") { isOne(of: $0.structureIDs, "structure_id") }
    }

    private static func each(_ floorIDs: [String], _ parts: [String: MapboxIndoorFloorPart], floor key: String,
                             isIn: (MapboxIndoorFloorPart) -> Exp) -> Exp {
        let whole = isOne(of: floorIDs.filter { parts[$0] == nil }, key)
        let some = floorIDs.compactMap { id in
            parts[id].map { part in Exp(.all) { Exp(.eq) { Exp(.get) { key }; id }; isIn(part) } }
        }
        return some.isEmpty ? whole : Exp(operator: .any, arguments: ([whole] + some).flatMap(\.expressionArguments))
    }

    private static func isOne(of ids: [String], _ key: String) -> Exp {
        Exp(.inExpression) { Exp(.get) { key }; Exp(.literal) { ids } }
    }

    static let apronLayerID = "waypoint-indoor-apron"
    static let standsLayerID = "waypoint-indoor-stands"
    static let roadsLayerID = "waypoint-indoor-roads"
    static let buildingsLayerID = "waypoint-indoor-other-buildings"
    static let runwayLayerID = "waypoint-indoor-runways"
    /// The airport's own boundary and its runways, from Mapbox's street tiles: the ground colour stops
    /// at the fence, and the streets outside keep the map's.
    static let groundSourceID = "waypoint-airport-ground"
    private static let groundTilesetURL = "mapbox://mapbox.mapbox-streets-v8"

    var body: some MapboxMaps.MapContent {
        VectorSource(id: MapboxIndoor.sourceID)
            .url(MapboxIndoor.tilesetURL)
        VectorSource(id: Self.groundSourceID)
            .url(Self.groundTilesetURL)
        groundLayers
        layers
    }

    /// The airfield, from further out than its terminals open.
    @MapboxMaps.MapContentBuilder
    var groundLayers: some MapboxMaps.MapContent {
        // Over the map's land and water, under its roads and buildings.
        FillLayer(id: Self.apronLayerID, source: Self.groundSourceID)
            .sourceLayer("landuse")
            .minZoom(Self.groundFade.start)
            .filter(Exp(.eq) { Exp(.get) { "class" }; "airport" })
            .fillColor(palette.apron)
            .fillOpacity(Self.groundOpacity(showsApron))
            .fillEmissiveStrength(1)
            .slot(.bottom)
        roadLayer(isEdge: true)
        roadLayer(isEdge: false)
        // Where the planes park, over the service roads and the buildings' overhangs drawn on it: Apple
        // leaves it empty. The terminals and their plans are laid on top.
        FillLayer(id: Self.standsLayerID, source: Self.groundSourceID)
            .sourceLayer("aeroway")
            .minZoom(Self.groundFade.start)
            .filter(Exp(.eq) { Exp(.get) { "type" }; "apron" })
            .fillColor(palette.apron)
            .fillOpacity(Self.groundOpacity(showsApron))
            .fillEmissiveStrength(1)
            .slot(.middle)
        // The style's own building colour is lit by its night, which turns any colour set for it black.
        FillLayer(id: Self.buildingsLayerID, source: Self.groundSourceID)
            .sourceLayer("building")
            .minZoom(IndoorPlanLayers.fadeIn.start)
            .fillColor(palette.building)
            .fillOpacity(Self.zoomFade(softensBuildings && isDark ? 1 : 0))
            .fillEmissiveStrength(1)
            .slot(.middle)
        roadArrows
        // The style draws runways and taxiways as roads, in the roads' colour: these lie over them, at
        // their real width (45 and 23 m).
        LineLayer(id: Self.runwayLayerID, source: Self.groundSourceID)
            .sourceLayer("aeroway")
            .minZoom(Self.groundFade.start)
            .filter(Exp(.match) { Exp(.get) { "type" }; ["runway", "taxiway"]; true; false })
            .lineColor(palette.runway)
            .lineCap(.round)
            .lineJoin(.round)
            .lineWidth(Exp(.interpolate) {
                Exp(.exponential) { 2 }
                Exp(.zoom)
                12; Exp(.match) { Exp(.get) { "type" }; "runway"; 3.1; 1.6 }
                20; Exp(.match) { Exp(.get) { "type" }; "runway"; 794; 410 }
            })
            .lineOpacity(Self.groundOpacity(showsApron))
            .lineEmissiveStrength(1)
            .slot(.middle)
    }

    /// The style's roads again, at its widths and a little over to cover its casing.
    private func roadLayer(isEdge: Bool) -> LineLayer {
        func width(at scale: Double) -> Exp {
            let edge = isEdge ? 2.6 : 0
            return Exp(.match) {
                Exp(.get) { "class" }
                ["motorway", "trunk", "primary"]; 32 * scale + edge
                ["secondary", "tertiary"]; 26 * scale + edge
                ["street", "street_limited", "motorway_link", "trunk_link", "primary_link", "secondary_link", "tertiary_link"]; 18 * scale + edge
                10 * scale + edge
            }
        }
        return LineLayer(id: Self.roadsLayerID + (isEdge ? "-edge" : ""), source: Self.groundSourceID)
            .sourceLayer("road")
            .minZoom(IndoorPlanLayers.fadeIn.start)
            .filter(Exp(.all) {
                Exp(.match) {
                    Exp(.get) { "class" }
                    ["motorway", "trunk", "primary", "secondary", "tertiary", "street", "street_limited", "service", "motorway_link",
                     "trunk_link", "primary_link", "secondary_link", "tertiary_link"]; true
                    false
                }
                Exp(.neq) { Exp(.get) { "structure" }; "tunnel" }
            })
            .lineColor(isEdge ? palette.roadEdge : palette.otherFloor)
            .lineWidth(Exp(.interpolate) { Exp(.exponential) { 1.5 }; Exp(.zoom); 15; width(at: 0.296); 18; width(at: 1); 20; width(at: 2.25) })
            .lineCap(.round)
            .lineJoin(.round)
            .lineOpacity(Self.zoomFade(softensRoads && isDark ? 1 : 0))
            .lineEmissiveStrength(1)
            .slot(.middle)
    }

    /// Which way a one-way road runs: the style's own arrows are under the roads laid over it.
    private var roadArrows: SymbolLayer {
        SymbolLayer(id: Self.roadsLayerID + "-arrows", source: Self.groundSourceID)
            .sourceLayer("road")
            .minZoom(16)
            .filter(Exp(.all) {
                Exp(.eq) { Exp(.get) { "oneway" }; "true" }
                Exp(.match) { Exp(.get) { "class" }; ["path", "pedestrian", "track", "service"]; false; true }
                Exp(.neq) { Exp(.get) { "structure" }; "tunnel" }
            })
            .symbolPlacement(.line)
            .symbolSpacing(180)
            .textField("→")
            .textFont(["Arial Unicode MS Bold"])
            .textSize(15)
            .textKeepUpright(false)
            .textColor(palette.label)
            .textOpacity(Self.zoomFade(softensRoads && isDark ? 0.85 : 0))
            .textEmissiveStrength(1)
            .slot(.middle)
    }

    private static let groundFade: (start: Double, end: Double) = (12.5, 13.5)
    private static func groundOpacity(_ isShown: Bool) -> Exp {
        Exp(.interpolate) { Exp(.linear); Exp(.zoom); groundFade.start; 0; groundFade.end; isShown ? 1 : 0 }
    }

    /// Everything drawn from the source, apart from it so a test can mount the layers over
    /// geometry of its own.
    @MapboxMaps.MapContentBuilder
    var layers: some MapboxMaps.MapContent {
        // The terminals. From afar, one plain shape each; inside, what shows of one where the floor
        // chosen doesn't reach (LaGuardia's bridges), in Apple's neutral grey.
        FillLayer(id: "waypoint-indoor-structure", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_structure")
            .fillColor(Exp(.interpolate) {
                Exp(.linear)
                Exp(.zoom)
                IndoorPlanLayers.fadeIn.start; palette.terminal
                IndoorPlanLayers.fadeIn.end; palette.otherFloor
            })
            .fillEmissiveStrength(1)
            .slot(.middle)

        planLayers(set: MapboxIndoor.LayerSet.a, floorIDs: phase.front ? phase.current : phase.previous,
                   parts: phase.front ? phase.parts : phase.previousParts, shown: phase.front)
        planLayers(set: MapboxIndoor.LayerSet.b, floorIDs: phase.front ? phase.previous : phase.current,
                   parts: phase.front ? phase.previousParts : phase.parts, shown: !phase.front)

        // 3D: the terminals as blocks from afar, sinking away as you step in, then
        // the chosen floor's rooms as short walls. Hidden on a flat map, so it pays nothing for them.
        let rise = StyleTransition(duration: 0.35, delay: 0)
        FillExtrusionLayer(id: "waypoint-indoor-block", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_structure")
            .fillExtrusionColor(palette.terminal)
            .fillExtrusionHeight(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 14; is3D ? 16 : 0; 16.6; is3D ? 1.2 : 0 })
            .fillExtrusionHeightTransition(rise)
            // Gone once inside: even a slab's height of it stood over the flat floor plan, so in 3D
            // the corridors never showed and at night the terminal was one dark shape.
            .fillExtrusionOpacity(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15.9; 0.92; 16.6; 0 })
            // Hidden, not just transparent, when flat: a layer at zero opacity gets no tile
            // buckets, so tilting a map opened flat drew nothing until new tiles loaded.
            .shown(is3D)
            .fillExtrusionEmissiveStrength(0.6)
            .slot(.middle)
        FillExtrusionLayer(id: "waypoint-indoor-room-walls", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_floorplan")
            .minZoom(16)
            .filter(Exp(.all) {
                onFloor
                Exp(.match) { Exp(.get) { "shape_type" }; ["area", "carousel"]; false; true }
                Exp(.match) { Exp(.get) { "class" }; Self.walkable; false; true }
            })
            .fillExtrusionColor(roomColor)
            .fillExtrusionHeight(is3D ? 3 : 0)
            .fillExtrusionHeightTransition(rise)
            .fillExtrusionOpacity(0.9)
            // Hidden, not just transparent, when flat: a layer at zero opacity gets no tile
            // buckets, so tilting a map opened flat drew nothing until new tiles loaded.
            .shown(is3D)
            .fillExtrusionEmissiveStrength(0.85)
            .slot(.middle)

        // Mapbox places the topmost layer's symbols first, so the tiers go least wanted first and
        // the gates win every collision. All the dots lie under all the badges.
        ForEvery(Tier.placementOrder, id: \.self) { tier in dotLayer(tier) }
        ForEvery(Tier.placementOrder, id: \.self) { tier in placeLayer(tier) }
        gateLayer(id: Self.farGateLayerID, onFloor: false)
            .shown(showsFarGates)
        gateLayer(id: Self.gateLayerID, onFloor: true)
    }

    // MARK: Plan

    /// One floor's rooms and walls. The set that isn't `shown` holds the floor just left, fading out.
    @MapboxMaps.MapContentBuilder
    private func planLayers(set: MapboxIndoor.LayerSet, floorIDs: [String], parts: [String: MapboxIndoorFloorPart], shown: Bool) -> some MapboxMaps.MapContent {
        let fade = StyleTransition(duration: IndoorPlanLayers.floorFade, delay: 0)
        let opacity: Double = shown ? 1 : 0
        // The whole floor first, in the units' colour.
        FillLayer(id: "waypoint-indoor-floor-\(set.rawValue)", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_floor")
            .filter(Self.isFloor(floorIDs, parts))
            .fillColor(palette.room)
            .fillOpacity(Self.zoomFade(opacity))
            .fillOpacityTransition(fade)
            .fillEmissiveStrength(1)
            .slot(.middle)
        // Concourses, their checkpoints, then the rooms along them, then baggage carousels on top.
        FillLayer(id: MapboxIndoor.floorplanLayerID(set), source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_floorplan")
            .filter(Self.onFloor(floorIDs, parts))
            .fillSortKey(Exp(.switchCase) {
                // A checkpoint stands in a concourse, which the tiles draw as a room of its own.
                Exp(.eq) { Exp(.get) { "class" }; "security" }; 0.75
                Exp(.eq) { Exp(.get) { "shape_type" }; "area" }; 0
                Exp(.eq) { Exp(.get) { "class" }; "corridor" }; 0.5
                Exp(.eq) { Exp(.get) { "shape_type" }; "carousel" }; 2
                1
            })
            .fillColor(roomColor)
            .fillOpacity(Self.zoomFade(opacity))
            .fillOpacityTransition(fade)
            .fillEmissiveStrength(1)
            .slot(.middle)
        // A thin line between two units, and between them and the concourse.
        LineLayer(id: "waypoint-indoor-walls-\(set.rawValue)", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_floorplan")
            .filter(Exp(.all) {
                Self.onFloor(floorIDs, parts)
                Exp(.neq) { Exp(.get) { "shape_type" }; "area" }
            })
            .lineColor(palette.wall)
            .lineWidth(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15.6; 0.5; 17; 1; 18; 1.8; 20; 2.8 })
            .lineOpacity(Self.zoomFade(opacity))
            .lineOpacityTransition(fade)
            .lineEmissiveStrength(1)
            .slot(.middle)
        // The floor's outer edge: the one line Apple draws.
        LineLayer(id: "waypoint-indoor-edge-\(set.rawValue)", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_floor")
            .filter(Self.isFloor(floorIDs, parts))
            .lineColor(palette.outline)
            .lineJoin(.miter)
            .lineWidth(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15.6; 1; 17; 2.6; 18; 4; 20; 6 })
            .lineOpacity(Self.zoomFade(opacity))
            .lineOpacityTransition(fade)
            .lineEmissiveStrength(1)
            .slot(.middle)
    }

    // MARK: Places

    /// When a kind of place joins the map, as Apple's do: a traveller's own way through the
    /// terminal first, then what's along it, then what you look for once you're there.
    enum Tier: String, CaseIterable {
        /// Checkpoints, check-in, baggage claim, trains and the other ways on.
        case wayfinding
        case shops
        case restrooms
        /// Everything else with a name: desks, offices, prayer rooms.
        case services
        /// Lifts, stairs and escalators.
        case connectors

        var minZoom: Double {
            switch self {
            case .wayfinding: 15.9
            case .shops: 16.3
            case .restrooms: 16.8
            case .services: 17.2
            case .connectors: 17.5
            }
        }

        /// The order the layers are declared in: the last is placed first. Once restrooms are in,
        /// one gets its badge before a shop gets its name.
        static let placementOrder: [Tier] = [.connectors, .services, .shops, .restrooms, .wayfinding]

        /// Lifts, stairs and restrooms are their badge alone, as in Apple Maps: the glyph says it,
        /// and "Restroom" twenty times over pushes out the names that tell places apart.
        var isNamed: Bool { ![.restrooms, .connectors].contains(self) }

        var layerID: String { "waypoint-indoor-places-\(rawValue)" }
        var dotLayerID: String { "waypoint-indoor-dots-\(rawValue)" }
    }

    static let gateLayerID = "waypoint-indoor-gates"
    /// The gates from further out, before the plan: every floor's, as no floor is showing yet, so
    /// they say where each concourse's numbers run. Not to be tapped: a tap there steps inside.
    static let farGateLayerID = "waypoint-indoor-gates-far"
    static let farGateZoom = 14.8
    /// The layers a tap opens a place from (`MapboxMapSurface`).
    static let tapLayerIDs = [gateLayerID] + Tier.allCases.flatMap { [$0.layerID, $0.dotLayerID] }

    // MARK: Kinds

    /// What a place is, read from the tiles' `class`, `type` and name. The class alone doesn't say:
    /// check-in desks, lounges, baggage offices and hotels are all "travel". It decides the badge,
    /// the colours and the tier, so the three can't disagree. Checked against every label of JFK's,
    /// LaGuardia's and Newark's tiles (2026-12-22).
    enum Kind: String, CaseIterable {
        case food, shop, lounge, security, checkIn, baggage, rail, bus, taxi
        case restroom, elevator, stairs
        case info, money, lodging, medical, pets, parking, service

        var tier: Tier {
            switch self {
            case .security, .checkIn, .baggage, .rail, .bus, .taxi: .wayfinding
            case .food, .shop, .lounge: .shops
            case .restroom: .restrooms
            case .elevator, .stairs: .connectors
            case .info, .money, .lodging, .medical, .pets, .parking, .service: .services
            }
        }

        /// A place of this kind as our own plan has it, for its badge and colour.
        fileprivate var sample: IndoorPOI {
            let (category, hint): (IndoorPOI.Category, String?) = switch self {
            case .food: (.food, nil)
            case .shop: (.shop, nil)
            case .lounge: (.lounge, nil)
            case .security: (.security, nil)
            case .checkIn: (.checkIn, nil)
            case .baggage: (.baggage, nil)
            case .rail: (.transit, nil)
            case .bus: (.transit, "bus_station")
            case .taxi: (.ground, nil)
            case .restroom: (.restroom, nil)
            case .elevator: (.service, "elevator")
            case .stairs: (.service, "stairs")
            case .info: (.info, nil)
            case .money: (.service, "atm")
            case .lodging: (.service, "lodging")
            case .medical: (.service, "medical")
            case .pets: (.service, "pets")
            case .parking: (.parking, nil)
            case .service: (.service, nil)
            }
            return IndoorPOI(id: "", name: "", category: category, level: nil, coordinate: .init(), hint: hint)
        }

        fileprivate func imageID(isDark: Bool) -> String {
            IndoorPlanLayers.discID(for: sample, prefix: MapboxIndoor.sourceID, isDark: isDark)
        }
    }

    /// A glyph of its own for a place of a kind, by the tiles' `type` or name: a glass for a bar, a
    /// book for a bookseller. `hint` is what `IndoorPOIStyle.symbol` knows it by.
    struct Glyph {
        let kind: Kind
        var types: [String] = []
        /// Names it is for (restrooms, whose type is one for all).
        var names: [String] = []
        let hint: String

        /// A place of the kind with this glyph.
        fileprivate var sample: IndoorPOI {
            var poi = kind.sample
            poi.hint = hint
            return poi
        }

        fileprivate func imageID(isDark: Bool) -> String {
            IndoorPlanLayers.discID(for: sample, prefix: MapboxIndoor.sourceID, isDark: isDark)
        }
    }

    static let glyphs: [Glyph] = [
        Glyph(kind: .restroom, names: ["Men's Restroom", "Men’s Restroom"], hint: "mens"),
        Glyph(kind: .restroom, names: ["Women's Restroom", "Women’s Restroom"], hint: "womens"),
        Glyph(kind: .food, types: ["bar", "beer_and_spirits", "breweries", "irish_pub", "wine"], hint: "bar"),
        Glyph(kind: .food, types: ["coffee"], hint: "coffee"),
        Glyph(kind: .food, types: ["bakeries", "doughnut"], hint: "bakery"),
        Glyph(kind: .food, types: ["burgers", "fast_food"], hint: "fast_food"),
        Glyph(kind: .food, types: ["frozen_yogurt", "ice_cream"], hint: "ice_cream"),
        Glyph(kind: .shop, types: ["cards_gifts_and_books", "news_dealers_and_newsstands", "books"], hint: "book"),
        Glyph(kind: .shop, types: ["apparel", "men's_apparel", "women's_apparel", "intimates"], hint: "clothes"),
        Glyph(kind: .shop, types: ["computers_and_electronics"], hint: "electronic"),
        Glyph(kind: .shop, types: ["beauty_supplies_and_fragrances"], hint: "beauty"),
        Glyph(kind: .shop, types: ["chocolate"], hint: "chocolate"),
        Glyph(kind: .shop, types: ["jewelry", "jewelry_and_watches"], hint: "jewel"),
    ]

    /// What makes a place a kind: any one of these. A table rather than an expression, so a tapped
    /// place's marker and card go by the same rules as its badge (`place(for:)`).
    private enum Clue {
        case has(String, [String])
        case named(String)

        var expression: Exp {
            switch self {
            case .has(let key, let values): Exp(.match) { Exp(.get) { key }; values; true; false }
            case .named(let text): Exp(.inExpression) { text; Exp(.toString) { Exp(.get) { "name" } } }
            }
        }

        func fits(_ value: (String) -> String) -> Bool {
            switch self {
            case .has(let key, let values): values.contains(value(key))
            case .named(let text): value("name").contains(text)
            }
        }
    }

    /// The first that fits wins.
    private static let clues: [(kind: Kind, any: [Clue])] = [
        (.restroom, [.has("type", ["restrooms"])]),
        (.elevator, [.has("type", ["elevator"])]),
        (.stairs, [.has("class", ["connector"])]),
        (.food, [.has("class", ["restaurants"])]),
        (.shop, [.has("class", ["retail"])]),
        (.security, [.has("class", ["security"]), .has("type", ["security_checkpoint"])]),
        // An airline's lounge elsewhere has no type of its own; its name says it.
        (.lounge, [.has("type", ["airport_lounges"]), .named("Lounge")]),
        // "ticketing)" is a slip in the tiles.
        (.checkIn, [.has("class", ["ticketing", "check-in", "self_check-in"]), .has("type", ["ticketing", "ticketing)"])]),
        (.baggage, [.has("shape_type", ["carousel"]), .has("class", ["baggage_claim_area", "baggage_services"]),
                    .has("type", ["baggage_claim", "baggage_carousels"]), .named("Baggage")]),
        (.rail, [.has("class", ["train_station"]), .has("type", ["rail_services", "transports"])]),
        (.bus, [.has("class", ["shuttle"]), .has("type", ["shuttle_bus"])]),
        (.taxi, [.has("class", ["transportation"])]),
        (.parking, [.has("class", ["parking"])]),
        (.lodging, [.has("type", ["lodging"])]),
        (.info, [.has("class", ["information", "customer_services", "travel"]), .has("type", ["customer_service_desks"]), .named("Information")]),
        (.money, [.has("type", ["atm", "money_exchanges", "banking_and_financial", "credit_unions"])]),
        (.medical, [.has("class", ["healthcare"])]),
        (.pets, [.has("class", ["animal_relief_area"]), .has("type", ["pet_area"])]),
    ]

    /// The place's `Kind`, as its raw value.
    private static let kind = Exp(operator: .switchCase, arguments: clues.flatMap { kind, any in
        Exp(operator: .any, arguments: any.flatMap(\.expression.expressionArguments)).expressionArguments + kind.rawValue.expressionArguments
    } + Kind.service.rawValue.expressionArguments)

    /// A tapped place as our own plan has one, for the marker and the card that go with its badge.
    static func place(for properties: JSONObject?) -> IndoorPOI {
        func value(_ key: String) -> String { properties?[key]??.string ?? "" }
        if value("shape_type") == "gate" {
            return IndoorPOI(id: value("id"), name: value("name"), category: .gate, level: nil, coordinate: .init())
        }
        let kind = clues.first { $0.any.contains { $0.fits(value) } }?.kind ?? .service
        var place = kind.sample
        if let glyph = glyphs.first(where: { $0.kind == kind && ($0.names.isEmpty ? $0.types.contains(value("type")) : $0.names.contains(value("name"))) }) {
            place.hint = glyph.hint
        }
        // Nameless, as the badges are drawn: a name picks its own glyph in the directory.
        return IndoorPOI(id: value("id"), name: "", category: place.category, level: nil, coordinate: .init(), hint: place.hint)
    }

    /// One value per kind, the last given to any kind not listed.
    private static func perKind<Value: ExpressionArgumentConvertible>(_ value: (Kind) -> Value) -> Exp {
        let others = Kind.allCases.filter { $0 != .service }
        return Exp(operator: .match, arguments: kind.expressionArguments
                   + others.flatMap { $0.rawValue.expressionArguments + value($0).expressionArguments }
                   + value(.service).expressionArguments)
    }

    /// The tier's places on the chosen floors. Every named place is in exactly one tier; one that
    /// is drawn as a badge alone needs no name.
    private func filter(for tier: Tier) -> Exp {
        let kinds = Kind.allCases.filter { $0.tier == tier }.map(\.rawValue)
        let inTier = Exp(.match) { Self.kind; kinds; true; false }
        return tier.isNamed ? Exp(.all) { hasName; placeFilter; inTier } : Exp(.all) { placeFilter; inTier }
    }

    /// In over a quarter of a zoom level, not at once.
    private static func fadeIn(from zoom: Double) -> Exp {
        Exp(.interpolate) { Exp(.linear); Exp(.zoom); zoom; 0; zoom + 0.25; 1 }
    }

    /// A small dot for a place whose badge has no room yet. Once the badge is placed it covers its dot.
    private func dotLayer(_ tier: Tier) -> CircleLayer {
        CircleLayer(id: tier.dotLayerID, source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_label")
            // Gone, not just faded, further out: an invisible restroom mustn't take a tap.
            .minZoom(tier.minZoom)
            .filter(filter(for: tier))
            .circleColor(Self.categoryColor)
            .circleRadius(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15.6; 1.6; 18; 2.3; 20; 3 })
            .circleOpacity(Self.fadeIn(from: tier.minZoom))
            .circleStrokeColor(isDark ? IndoorPOIStyle.nightRing : UIColor.white)
            .circleStrokeWidth(1.2)
            .circleStrokeOpacity(Self.fadeIn(from: tier.minZoom))
            .circlePitchAlignment(.map)
            .circleEmissiveStrength(1)
            .slot(.top)
    }

    private func placeLayer(_ tier: Tier) -> SymbolLayer {
        let layer = SymbolLayer(id: tier.layerID, source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_label")
            .minZoom(tier.minZoom)
            .filter(filter(for: tier))
            .iconImage(isDark ? Self.nightBadge : Self.dayBadge)
            .iconSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 0.75; 18; 0.78; 20; 0.94 })
            .iconOpacity(Self.fadeIn(from: tier.minZoom))
            .iconPadding(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 17; 2; 19; 0.5 })
            .iconAllowOverlap(false)
            .iconEmissiveStrength(1)
            // The checkpoint and baggage claim before the desks and carousels in them.
            .symbolSortKey(Self.perKind { kind in [.security, .rail].contains(kind) ? 0.0 : kind == .checkIn ? 2.0 : 1.0 })
            .slot(.top)
        guard tier.isNamed else { return layer }
        return layer
            .textField(Self.label)
            .textFont(Self.font)
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 16; 10.5; 18; 12; 20; 13.5 })
            .textLineHeight(1.0)
            .textLetterSpacing(-0.02)
            // Beside the badge on whichever side has room: always on the right, names ran off the
            // right edge of the screen and into the floor and 3D buttons.
            .textVariableAnchor([.top, .bottom, .left, .right])
            .textRadialOffset(0.92)
            .textMaxWidth(5.8)
            .textJustify(.auto)
            .textColor(palette.label)
            .textOpacity(Self.fadeIn(from: tier.minZoom))
            .textHaloColor(palette.halo)
            .textHaloWidth(isDark ? 2 : 1.5)
            .textPadding(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 17; 2; 19; 0.5 })
            // A name that doesn't fit leaves its badge.
            .textOptional(true)
            .textAllowOverlap(false)
            .textEmissiveStrength(1)
    }

    /// Gate plates: dark brown on Apple's airport mustard, in with the plan and placed before anything
    /// else. Further out they are smaller, and thin round the terminal's name (`IndoorLookInsideLayer`).
    private func gateLayer(id: String, onFloor isOnFloor: Bool) -> SymbolLayer {
        let planIn = IndoorPlanLayers.fadeIn.start
        let isGate = Exp(.all) {
            Exp(.eq) { Exp(.get) { "shape_type" }; "gate" }
            hasName
        }
        let layer = SymbolLayer(id: id, source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_label")
            .minZoom(isOnFloor ? planIn : Self.farGateZoom)
            .filter(isOnFloor ? Exp(.all) { onFloor; isGate; Exp(.neq) { Exp(.get) { "id" }; hiddenID ?? "" } } : isGate)
            .iconImage(isDark ? Self.nightGateID : Self.dayGateID)
            .iconTextFit(.both)
            .iconTextFitPadding(UIEdgeInsets(top: -3.5, left: 0, bottom: -3.5, right: 0))
            .iconOpacity(Self.fadeIn(from: isOnFloor ? planIn : Self.farGateZoom))
            .textField(Exp(.get) { "name" })
            .textFont(Self.font)
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 11; 16; 13; 17; 15 })
            .textColor(IndoorPOIStyle.gateText)
            .textOpacity(Self.fadeIn(from: isOnFloor ? planIn : Self.farGateZoom))
            .textAllowOverlap(false)
            .iconAllowOverlap(false)
            .iconEmissiveStrength(1)
            .textEmissiveStrength(1)
            .slot(.top)
        return isOnFloor ? layer : layer.maxZoom(planIn)
    }

    /// The nearest to Apple's own San Francisco that Mapbox serves.
    static let font = ["Inter Bold", "Arial Unicode MS Bold"]

    // MARK: Badges

    /// The place's own glyph, else its kind's: by day white on its disc, at night dark.
    private static func badge(isDark: Bool) -> Exp {
        let own = glyphs.flatMap { glyph -> [Exp.Argument] in
            let key = glyph.names.isEmpty ? "type" : "name", values = glyph.names.isEmpty ? glyph.types : glyph.names
            let isIt = Exp(.all) {
                Exp(.eq) { kind; glyph.kind.rawValue }
                Exp(.match) { Exp(.get) { key }; values; true; false }
            }
            return isIt.expressionArguments + glyph.imageID(isDark: isDark).expressionArguments
        }
        return Exp(operator: .switchCase, arguments: own + perKind { $0.imageID(isDark: isDark) }.expressionArguments)
    }
    private static let dayBadge = badge(isDark: false), nightBadge = badge(isDark: true)
    private static func gateID(isDark: Bool) -> String {
        IndoorPlanLayers.gateID(floorKnown: true, prefix: MapboxIndoor.sourceID, isDark: isDark)
    }
    private static let dayGateID = gateID(isDark: false), nightGateID = gateID(isDark: true)

    /// The place each badge stands for, by its image id (nil: the gate plate), and whether it's the
    /// night one.
    private static let badges: [String: (place: IndoorPOI?, isDark: Bool)] = {
        var all: [String: (place: IndoorPOI?, isDark: Bool)] = [:]
        for isDark in [false, true] {
            for kind in Kind.allCases { all[kind.imageID(isDark: isDark)] = (kind.sample, isDark) }
            for glyph in glyphs { all[glyph.imageID(isDark: isDark)] = (glyph.sample, isDark) }
            all[gateID(isDark: isDark)] = (nil, isDark)
        }
        return all
    }()
    static var imageIDs: [String] { Array(badges.keys) }

    /// Draws the badge the map has come to need. There are 66, and a map with no airport on it needs
    /// none: drawn with the layers, they held up every launch. Nil for an image that isn't ours.
    static func image(named id: String) -> IndoorPlanLayers.PlanImage? {
        guard let badge = badges[id] else { return nil }
        guard let place = badge.place else {
            return IndoorPlanLayers.gateImage(floorKnown: true, prefix: MapboxIndoor.sourceID, isDark: badge.isDark)
        }
        return IndoorPlanLayers.discImage(for: place, prefix: MapboxIndoor.sourceID, isDark: badge.isDark)
    }

    /// Answers the map's `onStyleImageMissing`. Each style load forgets its images and asks again.
    @MainActor
    static func addMissingImage(_ id: String, to map: MapboxMap?) {
        guard let map, let image = image(named: id) else { return }
        do { try map.addImage(image.image, id: id, contentInsets: image.contentInsets) } catch {
            Logger.mapStyle.error("Airport badge \(id) not added: \(error.localizedDescription)")
        }
    }

    // MARK: Filters and colours

    private var hasName: Exp { Exp(.neq) { Exp(.coalesce) { Exp(.get) { "name" }; "" }; "" } }

    /// Places on the chosen floors — not the "floor" and "building" captions, corridors
    /// or blank rooms. An "area" is a checkpoint, a baggage claim hall, a play area; a way out
    /// through security isn't a checkpoint.
    private var placeFilter: Exp {
        Exp(.all) {
            onFloor
            Exp(.neq) { Exp(.get) { "id" }; hiddenID ?? "" }
            Exp(.match) { Exp(.get) { "shape_type" }; ["poi", "occupant", "room", "carousel", "area"]; true; false }
            Exp(.match) { Exp(.get) { "class" }; ["corridor", "vacant", "inaccessible", "pre_security", "post_security", "navigation"]; false; true }
            Exp(.match) { Exp(.get) { "type" }; "inaccessible"; false; true }
            Exp(.not) {
                Exp(.all) {
                    Exp(.eq) { Exp(.get) { "class" }; "security" }
                    Self.isExit
                }
            }
        }
    }

    /// The tiles call a checkpoint only "Security".
    private static let label = Exp(.switchCase) {
        Exp(.eq) { Exp(.get) { "name" }; "Security" }; "Security Checkpoint"
        Exp(.get) { "name" }
    }

    /// The badge's own colour, for its dot.
    private static let categoryColor = perKind { UIColor(IndoorPOIStyle.color(for: $0.sample.category)) }

    private var palette: Palette { isDark ? .dark : .light }

    /// Apple's venue colours, sampled from Apple Maps' own JFK, LaGuardia and Newark, dark and light
    /// (December 2026): flat units set into lighter concourses, told apart by the gap between them.
    struct Palette {
        /// `terminal` is a building from afar, `otherFloor` the parts the floor shown doesn't reach.
        let apron, runway, terminal, otherFloor, building, roadEdge, outline, wall, corridor, room, restroom, backRoom, security, label, halo: UIColor

        static let dark = Palette(
            apron: UIColor(rgb: 0x314E77), runway: UIColor(rgb: 0x2B4872), terminal: UIColor(rgb: 0x556A92),
            otherFloor: UIColor(rgb: 0x545556), building: UIColor(rgb: 0x4B5465), roadEdge: UIColor(rgb: 0x3F4C63), outline: UIColor(rgb: 0x8F9EBA), wall: UIColor(rgb: 0x8F9EBA), corridor: UIColor(rgb: 0x8A97B2),
            room: UIColor(rgb: 0x5E6C88), restroom: UIColor(rgb: 0x855FAF), backRoom: UIColor(rgb: 0x4B5465),
            security: UIColor(rgb: 0xA77B94), label: UIColor(rgb: 0xE4EAF0), halo: UIColor(rgb: 0x2A2A2E))

        static let light = Palette(
            apron: UIColor(rgb: 0xEBF3F9), runway: UIColor(rgb: 0xDFE9F1), terminal: UIColor(rgb: 0xAED1F1),
            otherFloor: UIColor(rgb: 0xF6F2ED), building: UIColor(rgb: 0xF6F2ED), roadEdge: UIColor(rgb: 0xAAAAAA), outline: UIColor(rgb: 0xAAAAAA), wall: UIColor(rgb: 0xA0ADBC), corridor: UIColor(rgb: 0xFEFEFE),
            room: UIColor(rgb: 0xD8DFE8), restroom: UIColor(rgb: 0xE5DDEB), backRoom: UIColor(rgb: 0xE6DED0),
            security: UIColor(rgb: 0xF5D8D9), label: UIColor(rgb: 0x5C5C60), halo: UIColor.white)
    }

    /// A room's fill, by what it is. The class alone doesn't say: restrooms are "venue_services",
    /// lounges and the airlines' own rooms are "travel", as a baggage carousel is.
    private var roomColor: Exp {
        func has(_ key: String, _ values: [String]) -> Exp { Exp(.match) { Exp(.get) { key }; values; true; false } }
        let plan = isDark ? IndoorPlanPalette.dark : .light
        return Exp(.switchCase) {
            // Only an exact feature match is safe for airport units. Nearby labels
            // can be on a different floor or across the concourse.
            Exp(.eq) { Exp(.get) { "id" }; hiddenID ?? "__no_selection__" }; isDark ? UIColor.systemTeal : UIColor.systemBlue
            has("class", ["retail"]); Exp(.toColor) { plan.room(for: .shop).fill }
            has("class", ["restaurants"]); Exp(.toColor) { plan.room(for: .food).fill }
            has("class", ["customer_services", "information", "services"]); Exp(.toColor) { plan.room(for: .service).fill }
            has("type", ["restrooms"]); palette.restroom
            // The way out past a checkpoint is a walkway.
            Exp(.all) { has("class", ["security"]); Exp(.not) { Self.isExit } }; palette.security
            // "Inaccessible" is a back room, and also all that's left of a floor in one piece.
            Exp(.all) { has("class", ["inaccessible"]); Self.isOne(of: backRoomIDs.sorted(), "id") }; palette.backRoom
            has("class", ["corridor", "post_security", "pre_security", "navigation", "baggage_claim_area", "security"]); palette.corridor
            palette.room
        }
    }

    private static let isExit = Exp(.inExpression) { "Exit"; Exp(.toString) { Exp(.get) { "name" } } }
}

extension FillExtrusionLayer {
    /// Shown or hidden (`visibility`), chained like the other layer modifiers.
    func shown(_ isShown: Bool) -> Self {
        var layer = self
        layer.visibility = .constant(isShown ? .visible : .none)
        return layer
    }
}

extension SymbolLayer {
    /// Shown or hidden (`visibility`), chained like the other layer modifiers.
    func shown(_ isShown: Bool) -> Self {
        var layer = self
        layer.visibility = .constant(isShown ? .visible : .none)
        return layer
    }
}

/// Keeps the map's own names off the one under a marked airport place. The marker (`AirportPlaceMarker`)
/// is a view, which the map's labels know nothing of: this lays the same name there unseen, placed first.
struct AirportPlaceClearing: MapboxMaps.MapContent {
    let marked: (name: String, coordinate: CLLocationCoordinate2D)?

    static let layerID = "waypoint-indoor-marked-name"

    var body: some MapboxMaps.MapContent {
        GeoJSONSource(id: Self.layerID).data(.featureCollection(FeatureCollection(features: marked.map { marked in
            var feature = Feature(geometry: .point(Point(marked.coordinate)))
            feature.properties = ["name": .string(marked.name)]
            return [feature]
        } ?? [])))
        SymbolLayer(id: Self.layerID, source: Self.layerID)
            .textField(Exp(.get) { "name" })
            .textFont(MapboxIndoorLayers.font)
            .textSize(13)
            .textMaxWidth(9)
            .textAnchor(.top)
            .textOffset(x: 0, y: 0.6)
            .textPadding(4)
            // Clear, not at no opacity: that would leave it out of the placement.
            .textColor(.clear)
            .textAllowOverlap(true)
            .textIgnorePlacement(false)
            .slot(.top)
    }
}
