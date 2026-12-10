import MapboxMaps
import SwiftUI

/// Airport floor plans from Mapbox's indoor tileset, styled like Apple Maps' venues: a slate (or
/// pale grey) terminal, lighter corridors, darker shop and restaurant rooms with thin walls,
/// coloured place dots with names beside them, and yellow gate tags.
///
/// Only the chosen floors are drawn (`floorIDs`); Mapbox thins colliding labels by itself, so
/// zooming in reveals every shop the way Apple's does.
struct MapboxIndoorLayers: MapboxMaps.MapContent {
    let floorIDs: [String]
    let isDark: Bool
    /// The map is tilted: the terminal stands as a block from afar, and close in the chosen
    /// floor's rooms rise as short walls, as Apple's do.
    var is3D = false

    /// The rooms come in while you zoom rather than switching on: the terminal's lighter
    /// footprint alone at zoom 15, the floor plan over it by 16.6.
    private static func zoomFade(_ value: Double) -> Exp {
        Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15.8; 0; 16.6; value }
    }

    /// Rooms that rise as walls in 3D: not the corridors or open areas people walk through.
    private static let walkable = ["corridor", "post_security", "pre_security", "travel", "vacant"]

    private var onFloor: Exp {
        Exp(.inExpression) {
            Exp(.get) { "floor_id" }
            Exp(.literal) { floorIDs }
        }
    }

    /// Indoor places fade in from zoom 15: at an airport-wide view a dot for every carousel and
    /// restroom of every terminal was a speckle over the map (the circles don't collide away as
    /// names do), and the terminals and the ways in are what that view is for.
    private var placeOpacity: Exp {
        Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 0; 15.75; 1 }
    }

    var body: some MapboxMaps.MapContent {
        VectorSource(id: MapboxIndoor.sourceID)
            .url(MapboxIndoor.tilesetURL)

        // The terminal itself, under every floor.
        FillLayer(id: "waypoint-indoor-structure", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_structure")
            .fillColor(palette.structure)
            .fillOutlineColor(palette.wall)
            .fillEmissiveStrength(1)
            .slot(.middle)

        // Concourses, then the rooms along them, then baggage carousels on top.
        FillLayer(id: MapboxIndoor.floorplanLayerID, source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_floorplan")
            .filter(onFloor)
            .fillSortKey(Exp(.match) {
                Exp(.get) { "shape_type" }
                "area"; 0
                "carousel"; 2
                1
            })
            .fillColor(Exp(.match) {
                Exp(.get) { "class" }
                ["corridor", "post_security", "pre_security", "travel"]; palette.corridor
                ["inaccessible", "parking", "vacant"]; palette.inaccessible
                "security"; palette.security
                ["retail", "restaurants", "services", "venue_services", "ticketing"]; palette.room
                palette.room
            })
            .fillOpacity(Self.zoomFade(1))
            .fillEmissiveStrength(1)
            .slot(.middle)

        // Walls: Apple's thin lighter outline around every room.
        LineLayer(id: "waypoint-indoor-walls", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_floorplan")
            .filter(Exp(.all) {
                onFloor
                Exp(.neq) { Exp(.get) { "shape_type" }; "area" }
            })
            .lineColor(palette.wall)
            .lineWidth(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 0.4; 19; 1.2 })
            .lineOpacity(Self.zoomFade(1))
            .lineEmissiveStrength(1)
            .slot(.middle)

        // 3D: the terminals as blocks from afar, settling to a slab's edge as you step in, then
        // the chosen floor's rooms as short walls. Hidden on a flat map, so it pays nothing for them.
        let rise = StyleTransition(duration: 0.35, delay: 0)
        FillExtrusionLayer(id: "waypoint-indoor-block", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_structure")
            .fillExtrusionColor(palette.structure)
            .fillExtrusionHeight(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 14; is3D ? 16 : 0; 16.6; is3D ? 1.2 : 0 })
            .fillExtrusionHeightTransition(rise)
            .fillExtrusionOpacity(0.92)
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
            .fillExtrusionColor(Exp(.match) {
                Exp(.get) { "class" }
                "security"; palette.security
                ["inaccessible", "parking"]; palette.inaccessible
                palette.room
            })
            .fillExtrusionHeight(is3D ? 3 : 0)
            .fillExtrusionHeightTransition(rise)
            .fillExtrusionOpacity(0.9)
            // Hidden, not just transparent, when flat: a layer at zero opacity gets no tile
            // buckets, so tilting a map opened flat drew nothing until new tiles loaded.
            .shown(is3D)
            .fillExtrusionEmissiveStrength(0.7)
            .slot(.middle)

        // A dot for every named place, coloured by kind; Mapbox hides the names that collide.
        CircleLayer(id: "waypoint-indoor-dots", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_label")
            // Gone, not just faded, below 15: an invisible restroom mustn't take a tap.
            .minZoom(15)
            .filter(Exp(.all) {
                placeFilter
                Exp(.neq) { Exp(.get) { "class" }; "connector" }
            })
            .circleColor(categoryColor)
            .circleRadius(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 3; 18; 5.5 })
            .circleOpacity(placeOpacity)
            .circleStrokeColor(UIColor.white)
            .circleStrokeWidth(1.2)
            .circleStrokeOpacity(placeOpacity)
            .circleEmissiveStrength(1)
            .slot(.top)

        // Lifts, stairs and escalators only once you're close, as Apple does — further out they
        // were a blue speckle over the shops.
        CircleLayer(id: "waypoint-indoor-connectors", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_label")
            .minZoom(17.5)
            .filter(Exp(.all) {
                placeFilter
                Exp(.eq) { Exp(.get) { "class" }; "connector" }
            })
            .circleColor(UIColor(red: 0.20, green: 0.45, blue: 0.95, alpha: 1))
            .circleRadius(3.5)
            .circleStrokeColor(UIColor.white)
            .circleStrokeWidth(1)
            .circleEmissiveStrength(1)
            .slot(.top)

        SymbolLayer(id: "waypoint-indoor-names", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_label")
            .minZoom(15)
            .filter(Exp(.all) {
                placeFilter
                // Lifts and stairs keep their dot but not a name, as in Apple Maps.
                Exp(.match) { Exp(.get) { "type" }; ["elevator", "stairs", "escalator", "inaccessible"]; false; true }
            })
            .textField(Exp(.get) { "name" })
            .textFont(["DIN Pro Medium", "Arial Unicode MS Regular"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 16; 10.5; 19; 13 })
            // Beside the dot on whichever side has room: always on the right, names ran off the
            // right edge of the screen and into the floor and 3D buttons.
            .textVariableAnchor([.left, .right])
            .textRadialOffset(0.7)
            .textMaxWidth(7)
            .textJustify(.auto)
            .textColor(labelColor)
            .textOpacity(placeOpacity)
            .textHaloColor(palette.halo)
            .textHaloWidth(1.4)
            .textOptional(true)
            .symbolSortKey(Exp(.match) {
                Exp(.get) { "class" }
                ["restaurants", "retail"]; 0
                ["venue_services", "travel", "ticketing"]; 1
                2
            })
            .textEmissiveStrength(1)
            .slot(.top)

        // Gate tags: black on Apple's airport yellow.
        SymbolLayer(id: "waypoint-indoor-gates", source: MapboxIndoor.sourceID)
            .sourceLayer("indoor_label")
            .filter(Exp(.all) {
                onFloor
                Exp(.eq) { Exp(.get) { "shape_type" }; "gate" }
            })
            .textField(Exp(.get) { "name" })
            .textFont(["DIN Pro Bold", "Arial Unicode MS Bold"])
            .textSize(Exp(.interpolate) { Exp(.linear); Exp(.zoom); 15; 10; 18; 13 })
            .textColor(UIColor.black)
            .textHaloColor(UIColor(red: 0.98, green: 0.80, blue: 0.10, alpha: 1))
            .textHaloWidth(3)
            .textAllowOverlap(false)
            .symbolSortKey(-1)
            .textEmissiveStrength(1)
            .slot(.top)
    }

    /// Named places on the chosen floors — not the "floor" and "building" captions, corridors
    /// or blank rooms.
    private var placeFilter: Exp {
        Exp(.all) {
            onFloor
            Exp(.match) { Exp(.get) { "shape_type" }; ["poi", "occupant", "room", "carousel"]; true; false }
            Exp(.match) { Exp(.get) { "class" }; ["corridor", "vacant", "inaccessible", "pre_security", "post_security"]; false; true }
            Exp(.neq) { Exp(.get) { "name" }; "" }
        }
    }

    /// Apple's category colours: orange food, gold shops, blue travel and lifts, purple restrooms.
    private var categoryColor: Exp {
        Exp(.match) {
            Exp(.get) { "class" }
            "restaurants"; UIColor(red: 0.96, green: 0.48, blue: 0.20, alpha: 1)
            "retail"; UIColor(red: 0.95, green: 0.74, blue: 0.16, alpha: 1)
            ["connector", "travel", "transportation", "ticketing"]; UIColor(red: 0.20, green: 0.45, blue: 0.95, alpha: 1)
            "security"; UIColor(red: 0.90, green: 0.27, blue: 0.33, alpha: 1)
            "venue_services"; Exp(.match) {
                Exp(.get) { "type" }
                "restrooms"; UIColor(red: 0.55, green: 0.36, blue: 0.85, alpha: 1)
                UIColor(white: 0.55, alpha: 1)
            }
            UIColor(white: 0.55, alpha: 1)
        }
    }

    private var labelColor: Exp {
        if isDark {
            return Exp(.match) {
                Exp(.get) { "class" }
                "restaurants"; UIColor(red: 1.0, green: 0.68, blue: 0.45, alpha: 1)
                "retail"; UIColor(red: 1.0, green: 0.84, blue: 0.40, alpha: 1)
                "security"; UIColor(red: 1.0, green: 0.55, blue: 0.58, alpha: 1)
                UIColor(white: 0.95, alpha: 1)
            }
        }
        return Exp(.match) {
            Exp(.get) { "class" }
            "restaurants"; UIColor(red: 0.78, green: 0.33, blue: 0.08, alpha: 1)
            "retail"; UIColor(red: 0.58, green: 0.42, blue: 0.0, alpha: 1)
            "security"; UIColor(red: 0.75, green: 0.15, blue: 0.20, alpha: 1)
            UIColor(white: 0.25, alpha: 1)
        }
    }

    private var palette: Palette { isDark ? .dark : .light }

    /// Apple's venue colours: slate at night, pale grey by day.
    private struct Palette {
        let structure, corridor, room, inaccessible, security, wall, halo: UIColor

        static let dark = Palette(
            structure: UIColor(red: 0.34, green: 0.39, blue: 0.51, alpha: 1),
            corridor: UIColor(red: 0.50, green: 0.55, blue: 0.67, alpha: 1),
            room: UIColor(red: 0.38, green: 0.43, blue: 0.55, alpha: 1),
            inaccessible: UIColor(red: 0.27, green: 0.31, blue: 0.41, alpha: 1),
            security: UIColor(red: 0.45, green: 0.42, blue: 0.55, alpha: 1),
            wall: UIColor(red: 0.62, green: 0.67, blue: 0.78, alpha: 1),
            halo: UIColor(red: 0.15, green: 0.18, blue: 0.25, alpha: 1))

        static let light = Palette(
            structure: UIColor(red: 0.93, green: 0.93, blue: 0.95, alpha: 1),
            corridor: UIColor(white: 0.995, alpha: 1),
            room: UIColor(red: 0.89, green: 0.89, blue: 0.92, alpha: 1),
            inaccessible: UIColor(red: 0.83, green: 0.83, blue: 0.86, alpha: 1),
            security: UIColor(red: 0.95, green: 0.89, blue: 0.90, alpha: 1),
            wall: UIColor(white: 0.70, alpha: 1),
            halo: UIColor.white)
    }
}

extension FillExtrusionLayer {
    /// Shown or hidden (`visibility`), chained like the other layer modifiers.
    func shown(_ isShown: Bool) -> Self {
        var layer = self
        layer.visibility = .constant(isShown ? .visible : .none)
        return layer
    }
}
