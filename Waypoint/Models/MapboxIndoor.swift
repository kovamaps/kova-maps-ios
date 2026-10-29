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

enum MapboxIndoor {
    static let sourceID = "waypoint-indoor"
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

/// Which airport building is on screen and which of its floors is showing.
@MainActor
@Observable
final class MapboxIndoorViewModel {
    private(set) var floors: [MapboxIndoorFloor] = []
    private(set) var structure: MapboxIndoorStructure?
    /// Chosen floor per building, so panning to the next terminal and back keeps your floor.
    private var selection: [String: String] = [:]

    /// True while the camera is close enough over an airport for its floor plans to draw.
    var isShowing: Bool { !floors.isEmpty }

    var structureFloors: [MapboxIndoorFloor] {
        structure.map { MapboxIndoor.floors(of: $0, in: floors) } ?? []
    }

    var visibleFloorIDs: [String] {
        MapboxIndoor.visibleFloorIDs(floors: floors, selected: structure.flatMap { selection[$0.id] })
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
        }
    }

    func update(floors: [MapboxIndoorFloor], structures: [MapboxIndoorStructure], center: CLLocationCoordinate2D?) {
        if floors != self.floors { self.floors = floors }
        let nearest = center.flatMap { MapboxIndoor.structure(near: $0, in: structures) }
        if nearest != structure { structure = nearest }
    }
}
