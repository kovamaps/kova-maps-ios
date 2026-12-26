import CoreLocation
import Foundation
import Observation

/// A floor of an airport building in Mapbox's indoor maps (`mapbox.indoor-v3`).
///
/// These are the real floor plans — rooms, corridors, shops, gates — for JFK, LaGuardia and
/// Newark, which OpenStreetMap doesn't have. Each building ("structure") has its own floors, and a
/// floor lists the floors of neighbouring buildings it joins up with, so picking a floor in
/// Terminal 4 also shows the matching level of the buildings it connects to.
struct MapboxIndoorFloor: Equatable, Identifiable, Sendable {
    let id: String
    /// What the floor button shows: "1", "4".
    let name: String
    /// "Check-In Level", "Gates Level".
    let description: String
    let structureIDs: [String]
    let zIndex: Int
    let isDefault: Bool
    let connectedFloorIDs: [String]
    /// Floors this one replaces — the other levels of the same building.
    let conflictedFloorIDs: [String]

    func opening(_ isDefault: Bool) -> MapboxIndoorFloor {
        MapboxIndoorFloor(id: id, name: name, description: description, structureIDs: structureIDs, zIndex: zIndex,
                          isDefault: isDefault, connectedFloorIDs: connectedFloorIDs, conflictedFloorIDs: conflictedFloorIDs)
    }
}

struct MapboxIndoorStructure: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let center: CLLocationCoordinate2D
    /// Its walls, a list of rings (the outer one, then holes) for each piece the tiles cut it into.
    /// Read only where a floor is shared by two buildings (`MapboxMapSurface.readIndoor`).
    var outline: [[[CLLocationCoordinate2D]]] = []
    /// The rooms and labels in it on the floors it shares (`MapboxIndoor.sharing`).
    var sharedFeatureIDs: Set<String> = []

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }

    /// The same building read the same way, not only the same id.
    func hasSameContent(as other: Self) -> Bool {
        func same(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Bool { a.latitude == b.latitude && a.longitude == b.longitude }
        return id == other.id && name == other.name && same(center, other.center) && sharedFeatureIDs == other.sharedFeatureIDs
            && outline.elementsEqual(other.outline) { $0.elementsEqual($1) { $0.elementsEqual($1, by: same) } }
    }

    /// Whether a point is inside its walls. Never, when they weren't read.
    func holds(_ point: CLLocationCoordinate2D) -> Bool {
        outline.contains { rings in
            rings.filter { IndoorViewModel.contains($0, point) }.count % 2 == 1
        }
    }

    /// Metres from a point to its nearest wall, or nil when they weren't read.
    func distanceToWalls(from point: CLLocationCoordinate2D) -> Double? {
        let north = 111_320.0, east = north * cos(point.latitude * .pi / 180)
        return outline.joined().flatMap { ring in
            let points = ring.map { (x: ($0.longitude - point.longitude) * east, y: ($0.latitude - point.latitude) * north) }
            return zip(points, points.dropFirst()).map { a, b in
                let dx = b.x - a.x, dy = b.y - a.y, length = dx * dx + dy * dy
                let along = length > 0 ? min(1, max(0, -(a.x * dx + a.y * dy) / length)) : 0
                return hypot(a.x + along * dx, a.y + along * dy)
            }
        }.min()
    }
}

/// A room or label on a floor two buildings share: the tiles say its floor, not its building.
struct MapboxIndoorSharedFeature: Sendable {
    let id: String
    let floorID: String
    /// The label's point, or the corners of the room, all the pieces the tiles cut it into.
    var points: [CLLocationCoordinate2D]
}

/// What is drawn of a floor kept for only some of the buildings that share it.
struct MapboxIndoorFloorPart: Equatable, Sendable {
    let structureIDs: [String]
    /// Its rooms and labels there. Of the floor's own shape, the tiles say the building.
    let featureIDs: [String]
}

/// Points inside our selected venue, asked of the map: does Mapbox draw a floor there? A
/// building mapped by OpenStreetMap as several touching outlines (LGA's Terminal B headhouse and
/// its two concourses) is one Mapbox building with one centre, which a centre rule gives to only
/// one of them; what Mapbox actually draws under the venue settles it.
struct MapboxIndoorProbe: Equatable {
    let venueID: Int64
    let points: [CLLocationCoordinate2D]
    /// The Mapbox floors drawn when asked: another floor draws other rooms.
    let floorIDs: [String]

    static func == (a: Self, b: Self) -> Bool {
        a.venueID == b.venueID && a.floorIDs == b.floorIDs
            && a.points.map(\.latitude) == b.points.map(\.latitude) && a.points.map(\.longitude) == b.points.map(\.longitude)
    }
}

/// A directory row to find among Mapbox's own labels, which say which floor each place is on.
/// OpenStreetMap's floors don't settle it: most of Newark's and LaGuardia's gates have none, and
/// JFK Terminal 4's upstairs gates are level 1 there and floor 3 here.
struct MapboxIndoorPlaceQuery: Equatable, Sendable {
    /// One per tap, so the same row picked twice is asked twice.
    let id: Int
    /// The names it may go by, lower case.
    let names: [String]
    let latitude: Double
    let longitude: Double
    let expires: Date

    /// A label this near with the row's name is the row's place. Of the 285 gates in the December
    /// 2026 data that both maps name, 282 are within it.
    static let reach = 60.0

    /// "Gate 1 · Terminal 7" is "1" on the map; an apostrophe may be straight or curly.
    static func names(for name: String) -> [String] {
        let base = (name.components(separatedBy: " · ").first ?? name).lowercased().trimmingCharacters(in: .whitespaces)
        let bare = base.hasPrefix("gate ") ? String(base.dropFirst(5)) : base
        let spellings = [base, bare].flatMap { [$0, $0.replacingOccurrences(of: "’", with: "'"), $0.replacingOccurrences(of: "'", with: "’")] }
        return Set(spellings.filter { !$0.isEmpty }).sorted()
    }
}

/// A label with the name asked for: its floor and where it is.
struct MapboxIndoorPlaceMatch: Sendable {
    let floorID: String
    let coordinate: CLLocationCoordinate2D
}

/// A named place on Mapbox's plan, on whatever floor: read when the directory opens, so its rows say
/// the floor the map does (`MapboxIndoorViewModel.floorTitles`).
struct MapboxIndoorLabel: Equatable, Sendable {
    let name: String
    let floorID: String
    let structureID: String?
    let coordinate: CLLocationCoordinate2D

    static func == (a: Self, b: Self) -> Bool {
        a.name == b.name && a.floorID == b.floorID && a.structureID == b.structureID
            && a.coordinate.latitude == b.coordinate.latitude && a.coordinate.longitude == b.coordinate.longitude
    }
}

/// How a Mapbox building stands to the outline of ours a directory row is in.
enum MapboxBuildingMatch: Sendable {
    /// Its centre is in the row's own outline.
    case exact
    /// Its centre is in an outline touching the row's (LGA's Terminal B: one Mapbox building,
    /// a headhouse and two concourses in OpenStreetMap). Likely the same building, not certain.
    case part
}

enum MapboxIndoor {
    static let sourceID = "waypoint-indoor"
    /// The two sets of plan layers that take turns, so a floor change cross-fades.
    enum LayerSet: String, CaseIterable { case a, b }
    /// The layer drawing the rooms of Mapbox's chosen floors (`MapboxIndoorLayers`): one of the
    /// two draws the floor showing, the other the floor just left.
    static func floorplanLayerID(_ set: LayerSet) -> String { "waypoint-indoor-floorplan-\(set.rawValue)" }
    static let tilesetURL = "mapbox://mapbox.indoor-v3"

    /// Floors to draw: every building's default floor, except where the chosen floor (and the
    /// floors it connects to) take a building's place.
    static func visibleFloorIDs(floors: [MapboxIndoorFloor], selected: String?) -> [String] {
        drawnBuildings(floors: floors, selected: selected).keys.sorted()
    }

    /// The floors to draw, each with the buildings it's drawn for: all of its own, but for a default
    /// shared with a building already showing another floor. That one is drawn only for the rest:
    /// choosing Terminal A's floor 3 must not blank Terminal B, nor leave A's floor 1 under it.
    static func drawnBuildings(floors: [MapboxIndoorFloor], selected: String?) -> [String: Set<String>] {
        let byID = Dictionary(floors.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let chosen = selected.flatMap { byID[$0] }
        let shown = chosen.map { [$0] + $0.connectedFloorIDs.compactMap { byID[$0] } } ?? []
        let covered = Set(shown.flatMap(\.structureIDs))
        let replaced = Set(shown.flatMap(\.conflictedFloorIDs))
        var drawn = Dictionary(shown.map { ($0.id, Set($0.structureIDs)) }, uniquingKeysWith: { a, _ in a })
        let defaults = floors.filter { floor in
            floor.isDefault && drawn[floor.id] == nil
                && (!replaced.contains(floor.id) || !covered.isDisjoint(with: floor.structureIDs))
        }
        var served = covered
        for floor in defaults where Set(floor.structureIDs).count < 2 && covered.isDisjoint(with: floor.structureIDs) {
            drawn[floor.id] = Set(floor.structureIDs)
            served.formUnion(floor.structureIDs)
        }
        // Then the shared ones, the one reaching least into the buildings already drawn first.
        let shared = defaults.filter { Set($0.structureIDs).count > 1 }
            .map { (floor: $0, overlap: served.intersection($0.structureIDs).count) }
            .sorted { ($0.overlap, $0.floor.id) < ($1.overlap, $1.floor.id) }
        for (floor, _) in shared where !served.isSuperset(of: floor.structureIDs) {
            drawn[floor.id] = Set(floor.structureIDs).subtracting(served)
            served.formUnion(floor.structureIDs)
        }
        return drawn
    }

    /// The floors drawn for only some of their buildings, with what is in those.
    static func parts(of drawn: [String: Set<String>], floors: [MapboxIndoorFloor], structures: [MapboxIndoorStructure]) -> [String: MapboxIndoorFloorPart] {
        var parts: [String: MapboxIndoorFloorPart] = [:]
        for floor in floors {
            guard let buildings = drawn[floor.id], buildings != Set(floor.structureIDs) else { continue }
            let features = structures.filter { buildings.contains($0.id) }.reduce(into: Set<String>()) { $0.formUnion($1.sharedFeatureIDs) }
            parts[floor.id] = MapboxIndoorFloorPart(structureIDs: buildings.sorted(), featureIDs: features.sorted())
        }
        return parts
    }

    /// The buildings, each with the rooms and labels in it on the floors it shares.
    static func sharing(_ features: [MapboxIndoorSharedFeature], among structures: [MapboxIndoorStructure],
                        floors: [MapboxIndoorFloor]) -> [MapboxIndoorStructure] {
        let holders = Dictionary(floors.map { ($0.id, Set($0.structureIDs)) }, uniquingKeysWith: { a, _ in a })
        var inside: [String: Set<String>] = [:]
        for feature in features {
            guard let ids = holders[feature.floorID], ids.count > 1 else { continue }
            let buildings = structures.filter { ids.contains($0.id) }
            guard let owner = building(of: feature.points, among: buildings, isComplete: buildings.count == ids.count) else { continue }
            inside[owner.id, default: []].insert(feature.id)
        }
        return structures.map { structure in
            var structure = structure
            structure.sharedFeatureIDs = inside[structure.id] ?? []
            return structure
        }
    }

    /// The building most of the points are in. A gate's plate can stand outside, by its jet bridge: then
    /// the one whose walls are nearest, or whose middle is where the walls weren't read, once all are loaded.
    private static func building(of points: [CLLocationCoordinate2D], among buildings: [MapboxIndoorStructure], isComplete: Bool) -> MapboxIndoorStructure? {
        guard !points.isEmpty else { return nil }
        let count = Double(points.count)
        let middle = CLLocationCoordinate2D(latitude: points.reduce(0) { $0 + $1.latitude } / count,
                                            longitude: points.reduce(0) { $0 + $1.longitude } / count)
        // A room against the next building has corners on both sides of the wall: its middle settles a tie.
        let votes = buildings.map { building in points.filter(building.holds).count * 2 + (building.holds(middle) ? 1 : 0) }
        let most = votes.max() ?? 0
        let first = zip(buildings, votes).filter { $0.1 == most }.map(\.0)
        if most > 0, first.count == 1 { return first[0] }
        guard most > 0 || isComplete else { return nil }
        let walls = most > 0 ? [] : first.compactMap { building in building.distanceToWalls(from: middle).map { (building, $0) } }
        if !walls.isEmpty, walls.count == first.count { return walls.min { $0.1 < $1.1 }?.0 }
        let here = CLLocation(latitude: middle.latitude, longitude: middle.longitude)
        func metres(_ building: MapboxIndoorStructure) -> Double {
            CLLocation(latitude: building.center.latitude, longitude: building.center.longitude).distance(from: here)
        }
        return first.min { metres($0) < metres($1) }
    }

    /// The floors with each terminal opening on its gates, as Apple Maps opens it, rather than on
    /// Mapbox's default: baggage claim, at JFK, LaGuardia and Newark. A building whose own default
    /// has the gates, or with no floor described so, is left as it is.
    static func openingAtGates(_ floors: [MapboxIndoorFloor]) -> [MapboxIndoorFloor] {
        let says = { (floor: MapboxIndoorFloor, word: String) in floor.description.localizedCaseInsensitiveContains(word) }
        // Not JFK Terminal 5's "Arrival Gates Level".
        let hasGates = { (floor: MapboxIndoorFloor) in says(floor, "gates") && !says(floor, "arrival") }
        // "Baggage Claim & Gates Level" is the last choice: all LaGuardia Terminal B has, but
        // JFK Terminal 4 has better.
        let rank = { (floor: MapboxIndoorFloor) in says(floor, "baggage") ? 1 : 0 }
        let settled = Set(floors.filter { $0.isDefault && hasGates($0) && rank($0) == 0 }.flatMap(\.structureIDs))
        var opened = Set<String>(), chosen = Set<String>()
        // The plainest first: "Gates Level" before "Check-In & Gates Level". Of two alike, the upper:
        // Terminal 4's third floor has most of its gates, its second a few.
        for floor in floors.sorted(by: {
            (rank($0), $0.description.count, -$0.zIndex, $0.id) < (rank($1), $1.description.count, -$1.zIndex, $1.id)
        })
        where hasGates(floor) && !floor.structureIDs.isEmpty && settled.union(opened).isDisjoint(with: floor.structureIDs) {
            chosen.insert(floor.id)
            opened.formUnion(floor.structureIDs)
        }
        guard !chosen.isEmpty else { return floors }
        return floors.map { floor in
            if chosen.contains(floor.id) { return floor.opening(true) }
            // A default shared with a building that has no gates floor of its own is still that one's.
            return floor.structureIDs.isEmpty || !opened.isSuperset(of: floor.structureIDs) ? floor : floor.opening(false)
        }
    }

    /// The building the camera is looking at: the nearest centre within reach. Parking garages
    /// only count when nothing else is close — people open a terminal, not its car park.
    static func structure(near center: CLLocationCoordinate2D, in structures: [MapboxIndoorStructure],
                          within metres: Double = 700) -> MapboxIndoorStructure? {
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        func distance(_ s: MapboxIndoorStructure) -> Double {
            CLLocation(latitude: s.center.latitude, longitude: s.center.longitude).distance(from: here)
        }
        let near = structures.filter { distance($0) <= metres }
        let buildings = near.filter { !$0.name.localizedCaseInsensitiveContains("parking") }
        return (buildings.isEmpty ? near : buildings).min { distance($0) < distance($1) }
    }

    /// The building's floors, lowest first.
    static func floors(of structure: MapboxIndoorStructure, in floors: [MapboxIndoorFloor]) -> [MapboxIndoorFloor] {
        floors.filter { $0.structureIDs.contains(structure.id) }.sorted { $0.zIndex < $1.zIndex }
    }

    /// The building's floor showing one of `levels` (the floor button's numbers), the first of
    /// them it has.
    static func floor(in structure: MapboxIndoorStructure, matching levels: [Double], among floors: [MapboxIndoorFloor]) -> MapboxIndoorFloor? {
        let own = Self.levels(of: Self.floors(of: structure, in: floors))
        return levels.lazy.compactMap { level in own.first { $0.level.value == level }?.floor }.first
    }

    /// The floor button's entry for each of a building's floors, given lowest first: its name when
    /// that's a number. One named otherwise keeps its name and gets a value of its own between its
    /// neighbours': Newark's gates are on "M", between 2 and 3, and its place in the order (2) was
    /// floor 2's number, so the floor with every gate on it was missing from the button.
    ///
    /// `building` is Mapbox's name for it: some of their floors go by Apple's name (`AirportFloorSigns`).
    static func levels(of floors: [MapboxIndoorFloor], building: String? = nil) -> [(floor: MapboxIndoorFloor, level: IndoorLevel)] {
        let names = floors.map { $0.name.trimmingCharacters(in: .whitespaces) }
        let signs = names.map { name in building.flatMap { AirportFloorSigns.sign(building: $0, floor: name) } }
        let numbers = names.map { Double($0).flatMap { $0.isFinite ? $0 : nil } }
        var last: Double?
        return floors.indices.map { index in
            func isAbove(_ value: Double) -> Bool { last.map { value > $0 } ?? true }
            if let number = numbers[index], isAbove(number) {
                last = number
                return (floors[index], IndoorLevel(value: number, name: signs[index]))
            }
            let next = numbers[(index + 1)...].lazy.compactMap { $0 }.first(where: isAbove)
            let order = Double(floors[index].zIndex)
            let value: Double = if isAbove(order), next.map({ order < $0 }) ?? true { order }
                else if let last, let next { (last + next) / 2 }
                else if let last { last + 0.5 }
                else { (next ?? order) - 0.5 }
            last = value
            return (floors[index], IndoorLevel(value: value, name: signs[index] ?? (names[index].isEmpty ? nil : names[index])))
        }
    }

    // MARK: Parsing query results

    static func floor(from properties: [String: Any]) -> MapboxIndoorFloor? {
        guard let id = properties["id"] as? String else { return nil }
        func list(_ key: String) -> [String] {
            (properties[key] as? String ?? "").split(separator: ";").map(String.init).filter { !$0.isEmpty }
        }
        return MapboxIndoorFloor(
            id: id,
            name: properties["name"] as? String ?? "",
            description: properties["description"] as? String ?? "",
            structureIDs: list("structure_ids"),
            zIndex: (properties["z_index"] as? NSNumber)?.intValue ?? (properties["z_index"] as? Int) ?? 0,
            isDefault: (properties["is_default"] as? Bool) ?? ((properties["is_default"] as? NSNumber)?.boolValue ?? false),
            connectedFloorIDs: list("connected_floor_ids"),
            conflictedFloorIDs: list("conflicted_floor_ids"))
    }

    static func structure(from properties: [String: Any]) -> MapboxIndoorStructure? {
        guard let id = properties["id"] as? String,
              let lat = (properties["center_lat"] as? NSNumber)?.doubleValue,
              let lon = (properties["center_lon"] as? NSNumber)?.doubleValue else { return nil }
        return MapboxIndoorStructure(id: id, name: properties["name"] as? String ?? "",
                                     center: CLLocationCoordinate2D(latitude: lat, longitude: lon))
    }
}

/// Which of the two plan layer sets draws the chosen floors: the other holds the floors just left,
/// fading out (`MapboxIndoorLayers`).
struct MapboxIndoorPhase: Equatable {
    private(set) var current: [String] = []
    private(set) var previous: [String] = []
    /// Of `current` and `previous`, the floors drawn for only some of the buildings that share them.
    private(set) var parts: [String: MapboxIndoorFloorPart] = [:]
    private(set) var previousParts: [String: MapboxIndoorFloorPart] = [:]
    /// Flips on a floor change, so the incoming floor is drawn by the set that was hidden.
    private(set) var front = true

    /// A building's floor swapped for another of its floors cross-fades. Buildings coming and
    /// going with the tiles, as you pan or zoom, are added to and taken from the set showing:
    /// fading the whole airport for a terminal arriving at the edge would flicker.
    mutating func show(_ floorIDs: [String], parts new: [String: MapboxIndoorFloorPart] = [:], among floors: [MapboxIndoorFloor]) {
        guard floorIDs != current || new != parts else { return }
        let buildings = Dictionary(floors.map { ($0.id, $0.structureIDs) }, uniquingKeysWith: { a, _ in a })
        // Each floor in each building it's drawn for: a shared floor can leave one and stay in the other.
        func drawn(_ ids: [String], _ parts: [String: MapboxIndoorFloorPart]) -> [String: Set<String>] {
            ids.reduce(into: [:]) { all, id in
                for building in parts[id]?.structureIDs ?? buildings[id] ?? [] { all[building, default: []].insert(id) }
            }
        }
        let old = drawn(current, parts), next = drawn(floorIDs, new)
        let isSwap = old.contains { building, ids in
            next[building].map { !ids.subtracting($0).isEmpty && !$0.subtracting(ids).isEmpty } ?? false
        }
        if isSwap {
            previous = current
            previousParts = parts
            front.toggle()
        }
        current = floorIDs
        parts = new
    }
}

/// Which airport building is on screen and which of its floors is showing.
@MainActor
@Observable
final class MapboxIndoorViewModel {
    private(set) var floors: [MapboxIndoorFloor] = []
    private(set) var structure: MapboxIndoorStructure?
    /// Chosen floor per building, so panning to the next terminal and back keeps your floor.
    private var selection: [String: String] = [:]
    /// Every building in the loaded tiles, for finding the one a directory row is in.
    @ObservationIgnored private var structures: [MapboxIndoorStructure] = []
    /// A directory row whose building's tiles hadn't loaded when it was tapped: its floor is
    /// chosen when they do (`update`). Forgotten after 15 s, like the floor plan's own.
    @ObservationIgnored private var pendingFocus: Focus?
    /// The building a directory row was found in, and where the row is. While the camera is at
    /// the row (within `anchorReach`), that building is the one whose floors are shown and
    /// picked, even when another building's centre is nearer: a gate at the end of a long pier
    /// is often closer to the next terminal's centre than to its own. Let go once the camera
    /// has been there (within `arrivalReach`, where the flight lands) and left, or after 15 s if
    /// it never arrives.
    @ObservationIgnored private var anchor: Anchor?
    @ObservationIgnored private var lastCenter: CLLocationCoordinate2D?
    /// The tapped row, while its floor is still to be found among Mapbox's labels (`placeFound`).
    /// The map asks as this changes and at each idle until it's answered or 15 s have gone.
    private(set) var placeQuery: MapboxIndoorPlaceQuery?
    @ObservationIgnored private var placeQueries = 0
    @ObservationIgnored private var placeFloors: [Double] = []
    /// How long a tapped row may wait for its building, its label and the camera.
    @ObservationIgnored var patience: TimeInterval = 15
    static let anchorReach = 120.0
    static let arrivalReach = 50.0
    static let partReach = 500.0
    /// A touching part's floor, chosen while a row's own building may still load: which building,
    /// the floor chosen, and what that building showed before, put back if the row's own building
    /// takes over (and the floor wasn't changed by hand meanwhile).
    @ObservationIgnored private var provisional: (structureID: String, floorID: String?, previous: String?)?

    struct Anchor {
        let structureID: String
        let coordinate: CLLocationCoordinate2D
        var arrived: Bool
        let expires: Date
    }

    /// A directory row to show: where it is, its floors, and (when our outlines know which
    /// building it's in) how each Mapbox building stands to it.
    struct Focus {
        let coordinate: CLLocationCoordinate2D
        let floors: [Double]
        let match: (@Sendable (MapboxIndoorStructure) -> MapboxBuildingMatch?)?
        let expires: Date
    }

    /// True while the camera is close enough over an airport for its floor plans to draw.
    var isShowing: Bool { !floors.isEmpty }

    var structureFloors: [MapboxIndoorFloor] {
        structure.map { MapboxIndoor.floors(of: $0, in: floors) } ?? []
    }

    /// The floors drawn, and the ones fading out. Worked out once per change, not on every read:
    /// the map screen asks several times a pass.
    private(set) var phase = MapboxIndoorPhase()
    var visibleFloorIDs: [String] { phase.current }

    /// After anything that can change the floors drawn: new tiles, another building, another floor.
    private func refreshPhase() {
        var next = phase
        let drawn = MapboxIndoor.drawnBuildings(floors: floors, selected: structure.flatMap { selection[$0.id] })
        next.show(drawn.keys.sorted(), parts: MapboxIndoor.parts(of: drawn, floors: floors, structures: structures), among: floors)
        if next != phase { phase = next }
    }

    /// The floor showing in the building on screen: the one chosen, else its own default before one it
    /// shares, which may be drawn only for the building next door.
    private var shownFloor: MapboxIndoorFloor? {
        let shown = Set(visibleFloorIDs)
        let own = structureFloors.filter { shown.contains($0.id) }
        let chosen = structure.flatMap { selection[$0.id] }
        return own.first { $0.id == chosen } ?? own.min { $0.structureIDs.count < $1.structureIDs.count }
    }

    /// What the floor showing is for ("Gates Level"), where Mapbox says.
    var selectedFloorDescription: String? {
        let text = shownFloor?.description.trimmingCharacters(in: .whitespaces)
        return text?.isEmpty == false ? text : nil
    }

    /// The back rooms of the floors in reach (`MapboxIndoorBackRooms`). Kept while the map moves on.
    private(set) var backRoomIDs: Set<String> = []
    func backRoomsRead(_ ids: Set<String>) { if ids != backRoomIDs { backRoomIDs = ids } }

    /// Where a place is, as Apple's card says it: "JFK Terminal 4, Level 3". On a floor two terminals
    /// share, the one the tapped feature names or stands in; with neither to go by, only the level.
    func whereabouts(ofFloor id: String, structureID: String? = nil, at coordinate: CLLocationCoordinate2D? = nil) -> String? {
        guard let floor = floors.first(where: { $0.id == id }) else { return nil }
        let title = level(ofFloor: id, structureID: structureID, at: coordinate).map(IndoorFloorBanner.title(for:))
        guard let building = building(of: floor, structureID: structureID, at: coordinate) else { return title }
        return building.name.isEmpty ? nil : [building.name, title].compactMap { $0 }.joined(separator: ", ")
    }

    /// The floor as its building's button shows it. On a shared floor whose building can't be told, only
    /// when every building there calls it the same.
    private func level(ofFloor id: String, structureID: String?, at coordinate: CLLocationCoordinate2D?) -> IndoorLevel? {
        guard let floor = floors.first(where: { $0.id == id }) else { return nil }
        func level(in building: MapboxIndoorStructure) -> IndoorLevel? {
            MapboxIndoor.levels(of: MapboxIndoor.floors(of: building, in: floors), building: building.name).first { $0.floor.id == id }?.level
        }
        if let building = building(of: floor, structureID: structureID, at: coordinate) { return level(in: building) }
        let holders = holders(of: floor), levels = holders.map(level(in:))
        guard let first = levels.first ?? nil, holders.count == Set(floor.structureIDs).count,
              levels.allSatisfy({ $0?.label == first.label }) else { return nil }
        return first
    }

    // MARK: The directory's floors

    /// The places on Mapbox's plan in the tiles loaded when the directory opened.
    private(set) var labels: [MapboxIndoorLabel] = []
    /// Bumped when the floors or buildings change. The labels can be read before them, when no label's
    /// floor can be told yet, and the same labels again say nothing new: the directory watches this too.
    private(set) var planRevision = 0
    func labelsRead(_ read: [MapboxIndoorLabel]) { if read != labels { labels = read } }

    /// What the directory says of its rows' floors where Mapbox draws the plan, by row: the floor the
    /// map's button and the place's card give, not OpenStreetMap's number for it. JFK Terminal 4's gates
    /// are level 1 there, "Level 2" counted from the street, and floor 3 on the map (#154).
    ///
    /// A row found among the labels (`MapboxIndoorPlaceQuery`'s names and reach) takes its label's
    /// floor. The rest of a terminal's rows follow the ones found: where `minimumFound` of the same
    /// mapped floor agree, but for one in five. An empty title is a row whose floor can't be told in a
    /// terminal the map numbers differently: better unsaid than wrong. Rows left out keep their own.
    func floorTitles(for rows: [IndoorPOI], ownTitle: (IndoorPOI) -> String?) -> [String: String] {
        guard !labels.isEmpty else { return [:] }
        let byName = Dictionary(grouping: labels) { $0.name.lowercased().trimmingCharacters(in: .whitespaces) }
        var titles: [String: String] = [:]
        var votes: [String: [Double: [String: Int]]] = [:]      // terminal → mapped floor → the map's names for it
        var kept: [String: (same: Int, other: Int)] = [:]
        for row in rows where row.category != .ground && row.category != .parking {
            let here = CLLocation(latitude: row.coordinate.latitude, longitude: row.coordinate.longitude)
            let near = MapboxIndoorPlaceQuery.names(for: row.name).flatMap { byName[$0] ?? [] }
                .map { (label: $0, distance: Self.metres($0.coordinate, here)) }
                .filter { $0.distance <= MapboxIndoorPlaceQuery.reach }
                .sorted { $0.distance < $1.distance }
            // One name as near on two floors (stacked restrooms) says nothing.
            guard let found = near.first,
                  !near.contains(where: { $0.label.floorID != found.label.floorID && $0.distance - found.distance < 15 }),
                  let level = level(ofFloor: found.label.floorID, structureID: found.label.structureID, at: found.label.coordinate) else { continue }
            let title = IndoorFloorBanner.title(for: level)
            titles[row.id] = title
            guard let terminal = row.terminal, !row.floorIsGuess, row.floors.count == 1 else { continue }
            votes[terminal, default: [:]][row.floors[0], default: [:]][level.label, default: 0] += 1
            if ownTitle(row) == title { kept[terminal, default: (0, 0)].same += 1 } else { kept[terminal, default: (0, 0)].other += 1 }
        }
        func settled(_ terminal: String, _ floor: Double) -> String? {
            guard let counts = votes[terminal]?[floor], let best = counts.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }) else { return nil }
            return best.value >= Self.minimumFound && best.value * 5 >= counts.values.reduce(0, +) * 4 ? best.key : nil
        }
        for row in rows where titles[row.id] == nil && !row.floorIsGuess && !row.floors.isEmpty {
            guard let terminal = row.terminal, let agreement = kept[terminal] else { continue }
            let names = row.floors.compactMap { settled(terminal, $0) }
            if names.count == row.floors.count {
                titles[row.id] = "Level " + names.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: ", ")
            } else if agreement.other >= Self.minimumFound, agreement.other > agreement.same {
                titles[row.id] = ""
            }
        }
        return titles
    }
    static let minimumFound = 3

    private func holders(of floor: MapboxIndoorFloor) -> [MapboxIndoorStructure] {
        structures.filter { floor.structureIDs.contains($0.id) }
    }

    /// The building a place on `floor` is in: the one its feature names, the floor's only one, or the
    /// one whose walls hold it. Nil when that doesn't settle it.
    private func building(of floor: MapboxIndoorFloor, structureID: String?, at coordinate: CLLocationCoordinate2D?) -> MapboxIndoorStructure? {
        let holders = holders(of: floor)
        if let named = holders.first(where: { $0.id == structureID }) { return named }
        guard Set(floor.structureIDs).count > 1 else { return holders.first }
        guard let coordinate else { return nil }
        let around = holders.filter { $0.holds(coordinate) }
        return around.count == 1 ? around.first : nil
    }

    /// The floor button's choices for the building on screen.
    var levels: [IndoorLevel] { MapboxIndoor.levels(of: structureFloors, building: structure?.name).map(\.level) }

    /// The building's floor that's showing — chosen, or its default.
    var selectedLevel: Double? {
        get {
            guard let shownFloor else { return nil }
            return MapboxIndoor.levels(of: structureFloors).first { $0.floor.id == shownFloor.id }?.level.value
        }
        set {
            guard let structure, let newValue,
                  let floor = MapboxIndoor.levels(of: structureFloors).first(where: { $0.level.value == newValue })?.floor else { return }
            selection[structure.id] = floor.id
            refreshPhase()
        }
    }

    /// The floor button's binding: a floor picked by hand, which also ends a tapped row's wait so
    /// it isn't switched back. (The device's floor follower sets `selectedLevel` and leaves it.)
    var pickedLevel: Double? {
        get { selectedLevel }
        set {
            // Picked for another building, it says nothing of the floor a part was lent.
            if provisional?.structureID == structure?.id { provisional = nil } else { undoProvisional() }
            selectedLevel = newValue
            pendingFocus = nil
            placeQuery = nil
            refreshPhase()
        }
    }

    func update(floors: [MapboxIndoorFloor], structures: [MapboxIndoorStructure], center: CLLocationCoordinate2D?) {
        defer { refreshPhase() }
        let floors = MapboxIndoor.openingAtGates(floors)
        // Structures are equal by id alone; their names, walls and shared rooms decide a label's floor too.
        if floors != self.floors || !self.structures.elementsEqual(structures, by: { $0.hasSameContent(as: $1) }) { planRevision += 1 }
        if floors != self.floors { self.floors = floors }
        self.structures = structures
        lastCenter = center
        // Arrival and departure first: leaving the row after arriving ends its wait, so a building
        // loading on this same report can't switch floors behind the camera.
        _ = anchored(at: center)
        if let query = placeQuery, Date() >= query.expires { placeQuery = nil }
        if let pending = pendingFocus {
            if Date() >= pending.expires || choose(pending) { pendingFocus = nil }
        }
        let shown = anchored(at: center) ?? center.flatMap { MapboxIndoor.structure(near: $0, in: structures) }
        if shown != structure { structure = shown }
    }

    /// The anchored building, while the camera is at its row; drops the anchor once it no longer applies.
    private func anchored(at center: CLLocationCoordinate2D?) -> MapboxIndoorStructure? {
        guard var current = anchor, let center else { return nil }
        let distance = CLLocation(latitude: center.latitude, longitude: center.longitude)
            .distance(from: CLLocation(latitude: current.coordinate.latitude, longitude: current.coordinate.longitude))
        guard distance <= Self.anchorReach else {
            if current.arrived || Date() >= current.expires {
                anchor = nil
                // Left the row, or never got there: a provisional choice isn't waited on any more,
                // and the part gets back the floor it showed before (unless changed by hand).
                pendingFocus = nil
                placeQuery = nil
                undoProvisional()
            }
            return nil
        }
        // Settled 50–120 m from the row and never closer: the hold lasts its 15 s, not for good.
        // The anchor stays until the camera leaves, which is when a lent floor is given back.
        if !current.arrived, Date() >= current.expires { return nil }
        if !current.arrived, distance <= Self.arrivalReach { current.arrived = true; anchor = current }
        return structures.first { $0.id == current.structureID }
    }

    /// Gives a part back the floor it showed before a tap chose one for it, unless it was changed
    /// by hand since.
    private func undoProvisional() {
        if let earlier = provisional, selection[earlier.structureID] == earlier.floorID {
            selection[earlier.structureID] = earlier.previous
        }
        provisional = nil
    }

    /// A directory row was tapped where Mapbox draws the plan: show the row's floor in its
    /// building, so the camera lands on the place rather than on whatever floor was showing.
    /// Floors are matched by the number the floor button shows; a row whose floor Mapbox
    /// doesn't have leaves the building as it is rather than guessing. Given the row's `name`, the
    /// map is asked for Mapbox's own label of it, and the floor that's on wins (`placeFound`).
    func focus(at coordinate: CLLocationCoordinate2D, floors wanted: [Double], name: String? = nil,
               match: (@Sendable (MapboxIndoorStructure) -> MapboxBuildingMatch?)? = nil) {
        defer { refreshPhase() }
        // A new tap replaces the last one entirely: its building no longer holds the floor button.
        // Nor does a part keep the floor it was only lent.
        anchor = nil
        undoProvisional()
        placeFloors = wanted
        placeQueries += 1
        placeQuery = name.map { MapboxIndoorPlaceQuery(id: placeQueries, names: MapboxIndoorPlaceQuery.names(for: $0),
                                                       latitude: coordinate.latitude, longitude: coordinate.longitude,
                                                       expires: Date().addingTimeInterval(patience)) }
        guard !wanted.isEmpty else { pendingFocus = nil; return }
        let focus = Focus(coordinate: coordinate, floors: wanted, match: match, expires: Date().addingTimeInterval(patience))
        pendingFocus = choose(focus) ? nil : focus
    }

    /// Mapbox's labels with the tapped row's name, in the tiles loaded so far. The nearest within
    /// reach says the row's building and floor, over any floor chosen from OpenStreetMap's number.
    /// None yet leaves the request open: the camera may still be on its way.
    func placeFound(_ query: MapboxIndoorPlaceQuery, matches: [MapboxIndoorPlaceMatch]) {
        guard query == placeQuery, Date() < query.expires else { return }
        let row = CLLocation(latitude: query.latitude, longitude: query.longitude)
        let near = matches
            .map { (floorID: $0.floorID, coordinate: $0.coordinate, distance: CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude).distance(from: row)) }
            .filter { $0.distance <= MapboxIndoorPlaceQuery.reach }
            .sorted { $0.distance < $1.distance }
        guard let found = near.first, let floor = floors.first(where: { $0.id == found.floorID }),
              // On a floor two buildings share, the one it stands in, else the nearer.
              let building = building(of: floor, structureID: nil, at: found.coordinate)
                ?? holders(of: floor).min(by: { Self.metres($0.center, row) < Self.metres($1.center, row) }) else { return }
        placeQuery = nil
        // Restrooms stand one over another: with the name as near on another floor, the row's own
        // floor number is the better witness, where it has one.
        if !placeFloors.isEmpty, near.contains(where: { $0.floorID != found.floorID && $0.distance - found.distance < 15 }) { return }
        defer { refreshPhase() }
        undoProvisional()
        pendingFocus = nil
        selection[building.id] = floor.id
        anchor = Anchor(structureID: building.id, coordinate: .init(latitude: query.latitude, longitude: query.longitude),
                        arrived: false, expires: Date().addingTimeInterval(patience))
        if let shown = anchored(at: lastCenter), shown != structure { structure = shown }
    }

    private static func metres(_ point: CLLocationCoordinate2D, _ place: CLLocation) -> Double {
        CLLocation(latitude: point.latitude, longitude: point.longitude).distance(from: place)
    }

    /// Picks the row's building and floor. True once that's settled: its own building (by our
    /// outline) has loaded. With only a touching part to go by, the part's floor is chosen but the
    /// request stays open until its 15 s are up, so the row's own building, loading later (even
    /// after the camera has arrived), overrides it; a new tap, a floor picked by hand, or leaving
    /// the row after arriving ends the wait. A neighbouring concourse arriving first never uses
    /// the request up.
    private func choose(_ focus: Focus) -> Bool {
        let here = CLLocation(latitude: focus.coordinate.latitude, longitude: focus.coordinate.longitude)
        func nearest(_ candidates: [MapboxIndoorStructure]) -> MapboxIndoorStructure? {
            candidates.min {
                CLLocation(latitude: $0.center.latitude, longitude: $0.center.longitude).distance(from: here)
                    < CLLocation(latitude: $1.center.latitude, longitude: $1.center.longitude).distance(from: here)
            }
        }
        let loaded = structures.filter { !MapboxIndoor.floors(of: $0, in: floors).isEmpty }
        let building: MapboxIndoorStructure?
        let settled: Bool
        if let match = focus.match {
            let graded = loaded.map { ($0, match($0)) }
            if let own = nearest(graded.filter { $0.1 == .exact }.map { $0.0 }) {
                // The building our outline says it's in, however far its centre is (a long pier).
                // A part's floor chosen meanwhile is put back.
                undoProvisional()
                building = own
                settled = true
            } else if let part = nearest(graded.filter { $0.1 == .part }.map { $0.0 }.filter {
                // A part only near the row (its centre within 500 m), and only once the camera is
                // there: until then the floor on screen isn't touched on a guess.
                CLLocation(latitude: $0.center.latitude, longitude: $0.center.longitude).distance(from: here) <= Self.partReach
            }), lastCenter.map({ CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: here) <= Self.anchorReach }) == true {
                // One provisional choice per tap: later reports while the request waits don't choose
                // again (another part loading nearer, or this one), undo a floor picked meanwhile,
                // or push the anchor's deadline back. Only the row's own building replaces it.
                if provisional != nil { return false }
                let floor = MapboxIndoor.floor(in: part, matching: focus.floors, among: floors)
                provisional = (part.id, floor?.id, selection[part.id])
                building = part
                settled = false
            } else {
                return false
            }
        } else {
            // No outline of ours to go by: the nearest building, as far as a long concourse reaches.
            building = MapboxIndoor.structure(near: focus.coordinate, in: loaded, within: 700)
            settled = building != nil
        }
        guard let building else { return false }
        let floor = MapboxIndoor.floor(in: building, matching: focus.floors, among: floors)
        if let floor { selection[building.id] = floor.id }
        anchor = Anchor(structureID: building.id, coordinate: focus.coordinate, arrived: false,
                        expires: Date().addingTimeInterval(patience))
        // Shown at once if the camera is already at the row (a tap in the building on screen).
        if let shown = anchored(at: lastCenter), shown != structure { structure = shown }
        // Settled only once the row's floor is there: a building's floors can arrive over more than
        // one report (floor 1 first, floor 2 on the next idle). A floor it never has just waits
        // out the 15 s.
        return settled && floor != nil
    }
}
