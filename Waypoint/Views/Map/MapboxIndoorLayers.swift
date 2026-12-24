import MapboxMaps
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
    /// At an airport at night the ground around the terminals is Apple's navy apron. Off the airport,
    /// and by day, the map keeps its own ground.
    var showsApron = false
    /// The gates from further out, with the terminals' "Look Inside": not over a trip or a route.
    var showsFarGates = true

    /// The rooms come in while you zoom rather than switching on, over the same zooms as our own
    /// plan's: the floor button shows by the same rule (`IndoorZoomGate.planShown`), so it never
    /// offers floors of a plan that isn't drawn.
    private static func zoomFade(_ value: Double) -> Exp { IndoorPlanLayers.zoomFade(value) }

    /// Rooms that rise as walls in 3D: not the corridors or open areas people walk through.
    private static let walkable = ["corridor", "post_security", "pre_security", "vacant"]

    private var onFloor: Exp { Self.onFloor(phase.current) }

    private static func onFloor(_ floorIDs: [String]) -> Exp {
        Exp(.inExpression) {
            Exp(.get) { "floor_id" }
            Exp(.literal) { floorIDs }
        }
    }

    static let apronLayerID = "waypoint-indoor-apron"
    static let apronColor = UIColor(rgb: 0x314E77)
    /// Everywhere: the layer shows only at an airport, where it comes in with the plan.
    private static let everywhere = Polygon([[.init(latitude: -85, longitude: -180), .init(latitude: -85, longitude: 180),
                                              .init(latitude: 85, longitude: 180), .init(latitude: 85, longitude: -180),
                                              .init(latitude: -85, longitude: -180)]])

    var body: some MapboxMaps.MapContent {
        VectorSource(id: MapboxIndoor.sourceID)
            .url(MapboxIndoor.tilesetURL)
        layers
    }

    /// Everything drawn from the source, apart from it so a test can mount the layers over
    /// geometry of its own.
    @MapboxMaps.MapContentBuilder
    var layers: some MapboxMaps.MapContent {
        ForEvery(Self.images, id: \.id) { image in
            StyleImage(id: image.id, image: image.image, contentInsets: image.contentInsets)
        }

        // Over the map's land and water, under its roads and buildings.
        GeoJSONSource(id: Self.apronLayerID).data(.geometry(.polygon(Self.everywhere)))
        FillLayer(id: Self.apronLayerID, source: Self.apronLayerID)
            .minZoom(IndoorPlanLayers.fadeIn.start)
            .fillColor(Self.apronColor)
            .fillOpacity(IndoorPlanLayers.zoomFade(showsApron && isDark ? 1 : 0))
            .fillOpacityTransition(StyleTransition(duration: 0.35, delay: 0))
            .fillAntialias(false)
            .fillEmissiveStrength(1)
            .slot(.bottom)

        // The terminal itself, under every floor.
        FillLayer(id: "waypoint-indoor-structure", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_structure")
            .fillColor(palette.structure)
            .fillOutlineColor(palette.outline)
            .fillEmissiveStrength(1)
            .slot(.middle)

        planLayers(set: MapboxIndoor.LayerSet.a, floorIDs: phase.front ? phase.current : phase.previous, shown: phase.front)
        planLayers(set: MapboxIndoor.LayerSet.b, floorIDs: phase.front ? phase.previous : phase.current, shown: !phase.front)

        // 3D: the terminals as blocks from afar, sinking away as you step in, then
        // the chosen floor's rooms as short walls. Hidden on a flat map, so it pays nothing for them.
        let rise = StyleTransition(duration: 0.35, delay: 0)
        FillExtrusionLayer(id: "waypoint-indoor-block", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_structure")
            .fillExtrusionColor(palette.structure)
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
    private func planLayers(set: MapboxIndoor.LayerSet, floorIDs: [String], shown: Bool) -> some MapboxMaps.MapContent {
        let fade = StyleTransition(duration: IndoorPlanLayers.floorFade, delay: 0)
        let opacity: Double = shown ? 1 : 0
        // Concourses, their checkpoints, then the rooms along them, then baggage carousels on top.
        FillLayer(id: MapboxIndoor.floorplanLayerID(set), source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_floorplan")
            .filter(Self.onFloor(floorIDs))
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
        // At night the gap between two units, in the concourse's own colour: Apple draws no walls.
        // By day the thin grey wall it always was.
        LineLayer(id: "waypoint-indoor-walls-\(set.rawValue)", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_floorplan")
            .filter(Exp(.all) {
                Self.onFloor(floorIDs)
                Exp(.neq) { Exp(.get) { "shape_type" }; "area" }
            })
            .lineColor(palette.gap)
            .lineWidth(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 0.4; 19; 1.2 })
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

        fileprivate var image: IndoorPlanLayers.PlanImage? { image(for: sample) }

        fileprivate func image(for poi: IndoorPOI) -> IndoorPlanLayers.PlanImage? {
            IndoorPlanLayers.discImage(for: poi, prefix: MapboxIndoor.sourceID, isAirport: true)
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

        fileprivate var image: IndoorPlanLayers.PlanImage? {
            var poi = kind.sample
            poi.hint = hint
            return kind.image(for: poi)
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

    /// The place's `Kind`, as its raw value. The first rule that fits wins.
    private static let kind: Exp = {
        func has(_ key: String, _ values: [String]) -> Exp { Exp(.match) { Exp(.get) { key }; values; true; false } }
        func named(_ text: String) -> Exp { Exp(.inExpression) { text; Exp(.toString) { Exp(.get) { "name" } } } }
        return Exp(.switchCase) {
            has("type", ["restrooms"]); Kind.restroom.rawValue
            has("type", ["elevator"]); Kind.elevator.rawValue
            has("class", ["connector"]); Kind.stairs.rawValue
            has("class", ["restaurants"]); Kind.food.rawValue
            has("class", ["retail"]); Kind.shop.rawValue
            Exp(.any) { has("class", ["security"]); has("type", ["security_checkpoint"]) }; Kind.security.rawValue
            // An airline's lounge elsewhere has no type of its own; its name says it.
            Exp(.any) { has("type", ["airport_lounges"]); named("Lounge") }; Kind.lounge.rawValue
            // "ticketing)" is a slip in the tiles.
            Exp(.any) { has("class", ["ticketing", "check-in", "self_check-in"]); has("type", ["ticketing", "ticketing)"]) }; Kind.checkIn.rawValue
            Exp(.any) {
                has("shape_type", ["carousel"])
                has("class", ["baggage_claim_area", "baggage_services"])
                has("type", ["baggage_claim", "baggage_carousels"])
                named("Baggage")
            }; Kind.baggage.rawValue
            Exp(.any) { has("class", ["train_station"]); has("type", ["rail_services", "transports"]) }; Kind.rail.rawValue
            Exp(.any) { has("class", ["shuttle"]); has("type", ["shuttle_bus"]) }; Kind.bus.rawValue
            has("class", ["transportation"]); Kind.taxi.rawValue
            has("class", ["parking"]); Kind.parking.rawValue
            has("type", ["lodging"]); Kind.lodging.rawValue
            Exp(.any) {
                has("class", ["information", "customer_services", "travel"])
                has("type", ["customer_service_desks"])
                named("Information")
            }; Kind.info.rawValue
            has("type", ["atm", "money_exchanges", "banking_and_financial", "credit_unions"]); Kind.money.rawValue
            has("class", ["healthcare"]); Kind.medical.rawValue
            Exp(.any) { has("class", ["animal_relief_area"]); has("type", ["pet_area"]) }; Kind.pets.rawValue
            Kind.service.rawValue
        }
    }()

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
            .circleRadius(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15.6; 2; 18; 3.5 })
            .circleOpacity(Self.fadeIn(from: tier.minZoom))
            .circleStrokeColor(isDark ? UIColor(white: 0.1, alpha: 0.6) : UIColor.white)
            .circleStrokeWidth(0.8)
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
            .iconImage(Self.badge)
            .iconSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 0.7; 18; 0.9; 20; 1 })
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
            .textFont(["DIN Pro Bold", "Arial Unicode MS Bold"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 16; 10.5; 19; 13 })
            // Beside the badge on whichever side has room: always on the right, names ran off the
            // right edge of the screen and into the floor and 3D buttons.
            .textVariableAnchor([.left, .right, .top, .bottom])
            .textRadialOffset(1.05)
            .textMaxWidth(7)
            .textJustify(.auto)
            .textColor(isDark ? Self.nightLabelColor : Self.lightLabelColor)
            .textOpacity(Self.fadeIn(from: tier.minZoom))
            .textHaloColor(palette.halo)
            .textHaloWidth(1.5)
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
            .filter(isOnFloor ? Exp(.all) { onFloor; isGate } : isGate)
            .iconImage(Self.gateImageID)
            .iconTextFit(.both)
            .iconTextFitPadding(UIEdgeInsets(top: 0, left: 2, bottom: 0, right: 2))
            .iconOpacity(Self.fadeIn(from: isOnFloor ? planIn : Self.farGateZoom))
            .textField(Exp(.get) { "name" })
            .textFont(["DIN Pro Bold", "Arial Unicode MS Bold"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 9; 16; 10; 17; 11; 19; 13 })
            .textColor(IndoorPOIStyle.gateText)
            .textOpacity(Self.fadeIn(from: isOnFloor ? planIn : Self.farGateZoom))
            .textAllowOverlap(false)
            .iconAllowOverlap(false)
            .iconEmissiveStrength(1)
            .textEmissiveStrength(1)
            .slot(.top)
        return isOnFloor ? layer : layer.maxZoom(planIn)
    }

    // MARK: Badges

    /// The place's own glyph, else its kind's.
    private static let badge: Exp = {
        let own = glyphs.flatMap { glyph -> [Exp.Argument] in
            let key = glyph.names.isEmpty ? "type" : "name", values = glyph.names.isEmpty ? glyph.types : glyph.names
            let isIt = Exp(.all) {
                Exp(.eq) { kind; glyph.kind.rawValue }
                Exp(.match) { Exp(.get) { key }; values; true; false }
            }
            return isIt.expressionArguments + (glyph.image?.id ?? "").expressionArguments
        }
        return Exp(operator: .switchCase, arguments: own + perKind { $0.image?.id ?? "" }.expressionArguments)
    }()
    private static let gateImage = IndoorPlanLayers.gateImage(floorKnown: true, prefix: MapboxIndoor.sourceID, isAirport: true)
    private static let gateImageID = gateImage?.id ?? ""
    /// Drawn once: `body` runs on every SwiftUI pass of the map.
    static let images = Kind.allCases.compactMap(\.image) + glyphs.compactMap(\.image) + [gateImage].compactMap { $0 }

    // MARK: Filters and colours

    private var hasName: Exp { Exp(.neq) { Exp(.coalesce) { Exp(.get) { "name" }; "" }; "" } }

    /// Places on the chosen floors — not the "floor" and "building" captions, corridors
    /// or blank rooms. An "area" is a checkpoint, a baggage claim hall, a play area; a way out
    /// through security isn't a checkpoint.
    private var placeFilter: Exp {
        Exp(.all) {
            onFloor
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
    private static let categoryColor = perKind { UIColor(IndoorPOIStyle.color(for: $0.sample.category, isAirport: true)) }

    /// By day food, shops and checkpoints are named in their badge's colour, the rest in the map's ink.
    /// At night every name is white, as Apple's are.
    private static let nightLabelColor = Exp(.toColor) { "#FFFFFF" }
    private static let lightLabelColor = perKind { kind -> UIColor in
        switch kind {
        case .food: UIColor(red: 0.78, green: 0.33, blue: 0.08, alpha: 1)
        case .shop: UIColor(red: 0.58, green: 0.42, blue: 0.0, alpha: 1)
        case .security: UIColor(red: 0.75, green: 0.15, blue: 0.20, alpha: 1)
        default: UIColor(white: 0.25, alpha: 1)
        }
    }

    private var palette: Palette { isDark ? .dark : .light }

    /// Apple's venue colours. Night is sampled from Apple Maps' own JFK, LaGuardia and Newark
    /// (December 2026): flat slate units set into lighter concourses, told apart by the gap between
    /// them rather than by drawn walls.
    struct Palette {
        let structure, outline, corridor, room, restroom, inaccessible, vacant, security, gap, halo: UIColor

        static let dark = Palette(
            structure: UIColor(rgb: 0x5E6C88), outline: UIColor(rgb: 0x8F9EBA), corridor: UIColor(rgb: 0x8A97B2),
            room: UIColor(rgb: 0x5E6C88), restroom: UIColor(rgb: 0x855FAF), inaccessible: UIColor(rgb: 0x4B5465),
            vacant: UIColor(rgb: 0x57595D), security: UIColor(rgb: 0xA77B94), gap: UIColor(rgb: 0x8A97B2),
            halo: UIColor(rgb: 0x1F2533))

        static let light = Palette(
            structure: UIColor(red: 0.93, green: 0.93, blue: 0.95, alpha: 1), outline: UIColor(white: 0.70, alpha: 1),
            corridor: UIColor(white: 0.995, alpha: 1), room: UIColor(red: 0.89, green: 0.89, blue: 0.92, alpha: 1),
            restroom: UIColor(red: 0.88, green: 0.82, blue: 0.94, alpha: 1),
            inaccessible: UIColor(red: 0.83, green: 0.83, blue: 0.86, alpha: 1),
            vacant: UIColor(red: 0.83, green: 0.83, blue: 0.86, alpha: 1),
            security: UIColor(red: 0.95, green: 0.89, blue: 0.90, alpha: 1), gap: UIColor(white: 0.70, alpha: 1),
            halo: UIColor.white)
    }

    /// A room's fill, by what it is. The class alone doesn't say: restrooms are "venue_services",
    /// lounges and the airlines' own rooms are "travel", as a baggage carousel is.
    private var roomColor: Exp {
        func has(_ key: String, _ values: [String]) -> Exp { Exp(.match) { Exp(.get) { key }; values; true; false } }
        return Exp(.switchCase) {
            has("type", ["restrooms"]); palette.restroom
            // The way out past a checkpoint is a walkway.
            Exp(.all) { has("class", ["security"]); Exp(.not) { Self.isExit } }; palette.security
            has("class", ["inaccessible", "parking"]); palette.inaccessible
            has("class", ["vacant"]); palette.vacant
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
