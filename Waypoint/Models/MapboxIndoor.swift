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
}

struct MapboxIndoorStructure: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let center: CLLocationCoordinate2D

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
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
        let defaults = floors.filter(\.isDefault)
        guard let selected, let chosen = floors.first(where: { $0.id == selected }) else {
            return defaults.map(\.id).sorted()
        }
        let byID = Dictionary(floors.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let shown = [chosen] + chosen.connectedFloorIDs.compactMap { byID[$0] }
        let covered = Set(shown.flatMap(\.structureIDs))
        let replaced = Set(shown.flatMap(\.conflictedFloorIDs))
        let others = defaults.filter { floor in
            !replaced.contains(floor.id) && Set(floor.structureIDs).isDisjoint(with: covered)
        }
        return Set((shown + others).map(\.id)).sorted()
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
        let own = Self.floors(of: structure, in: floors)
        return levels.lazy.compactMap { level in own.first { levelValue(of: $0) == level } }.first
    }

    /// The floor button's number for a floor: its name when that's a number, otherwise its order.
    static func levelValue(of floor: MapboxIndoorFloor) -> Double {
        Double(floor.name.trimmingCharacters(in: .whitespaces)) ?? Double(floor.zIndex)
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
    /// Flips on a floor change, so the incoming floor is drawn by the set that was hidden.
    private(set) var front = true

    /// A building's floor swapped for another of its floors cross-fades. Buildings coming and
    /// going with the tiles, as you pan or zoom, are added to and taken from the set showing:
    /// fading the whole airport for a terminal arriving at the edge would flicker.
    mutating func show(_ floorIDs: [String], among floors: [MapboxIndoorFloor]) {
        guard floorIDs != current else { return }
        let buildings = Dictionary(floors.map { ($0.id, $0.structureIDs) }, uniquingKeysWith: { a, _ in a })
        func structures(_ ids: Set<String>) -> Set<String> { Set(ids.flatMap { buildings[$0] ?? [] }) }
        let old = Set(current), new = Set(floorIDs)
        if !structures(old.subtracting(new)).isDisjoint(with: structures(new.subtracting(old))) {
            previous = current
            front.toggle()
        }
        current = floorIDs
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
        next.show(MapboxIndoor.visibleFloorIDs(floors: floors, selected: structure.flatMap { selection[$0.id] }), among: floors)
        if next != phase { phase = next }
    }

    /// What the floor showing is for ("Gates Level"), where Mapbox says.
    var selectedFloorDescription: String? {
        let shown = Set(visibleFloorIDs)
        let text = structureFloors.first { shown.contains($0.id) }?.description.trimmingCharacters(in: .whitespaces)
        return text?.isEmpty == false ? text : nil
    }

    /// The floor button's choices for the building on screen.
    var levels: [IndoorLevel] {
        var seen = Set<Double>()
        return structureFloors.map { MapboxIndoor.levelValue(of: $0) }
            .filter { seen.insert($0).inserted }
            .map(IndoorLevel.init(value:))
    }

    /// The building's floor that's showing — chosen, or its default.
    var selectedLevel: Double? {
        get {
            let shown = Set(visibleFloorIDs)
            return structureFloors.first { shown.contains($0.id) }.map(MapboxIndoor.levelValue(of:))
        }
        set {
            guard let structure, let newValue,
                  let floor = structureFloors.first(where: { MapboxIndoor.levelValue(of: $0) == newValue }) else { return }
            selection[structure.id] = floor.id
            refreshPhase()
        }
    }

    /// The floor button's binding: a floor picked by hand, which also ends a tapped row's wait so
    /// it isn't switched back. (The device's floor follower sets `selectedLevel` and leaves it.)
    var pickedLevel: Double? {
        get { selectedLevel }
        set {
            selectedLevel = newValue
            pendingFocus = nil
            provisional = nil
        }
    }

    func update(floors: [MapboxIndoorFloor], structures: [MapboxIndoorStructure], center: CLLocationCoordinate2D?) {
        defer { refreshPhase() }
        if floors != self.floors { self.floors = floors }
        self.structures = structures
        lastCenter = center
        // Arrival and departure first: leaving the row after arriving ends its wait, so a building
        // loading on this same report can't switch floors behind the camera.
        _ = anchored(at: center)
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
                // Left the row after getting there: a provisional choice isn't waited on any more,
                // and the part gets back the floor it showed before (unless changed by hand).
                if current.arrived {
                    pendingFocus = nil
                    if let earlier = provisional, selection[earlier.structureID] == earlier.floorID {
                        selection[earlier.structureID] = earlier.previous
                    }
                    provisional = nil
                }
            }
            return nil
        }
        if !current.arrived, distance <= Self.arrivalReach { current.arrived = true; anchor = current }
        // Settled 50–120 m from the row and never closer: the hold lasts its 15 s, not for good.
        if !current.arrived, Date() >= current.expires { anchor = nil; return nil }
        return structures.first { $0.id == current.structureID }
    }

    /// A directory row was tapped where Mapbox draws the plan: show the row's floor in its
    /// building, so the camera lands on the place rather than on whatever floor was showing.
    /// Floors are matched by the number the floor button shows; a row whose floor Mapbox
    /// doesn't have leaves the building as it is rather than guessing.
    func focus(at coordinate: CLLocationCoordinate2D, floors wanted: [Double],
               match: (@Sendable (MapboxIndoorStructure) -> MapboxBuildingMatch?)? = nil) {
        defer { refreshPhase() }
        // A new tap replaces the last one entirely: its building no longer holds the floor button.
        anchor = nil
        provisional = nil
        guard !wanted.isEmpty else { pendingFocus = nil; return }
        let focus = Focus(coordinate: coordinate, floors: wanted, match: match, expires: Date().addingTimeInterval(15))
        pendingFocus = choose(focus) ? nil : focus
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
                if let earlier = provisional, earlier.structureID != own.id,
                   selection[earlier.structureID] == earlier.floorID {
                    selection[earlier.structureID] = earlier.previous
                }
                provisional = nil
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
                        expires: Date().addingTimeInterval(15))
        // Shown at once if the camera is already at the row (a tap in the building on screen).
        if let shown = anchored(at: lastCenter), shown != structure { structure = shown }
        // Settled only once the row's floor is there: a building's floors can arrive over more than
        // one report (floor 1 first, floor 2 on the next idle). A floor it never has just waits
        // out the 15 s.
        return settled && floor != nil
    }
}
