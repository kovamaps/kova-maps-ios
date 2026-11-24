import CoreLocation
import Foundation

/// Road names read out of turn instructions, for the map's own labels during a drive.
enum RoadName {
    /// The road a maneuver puts you on: "Turn left onto CR-474" names CR-474. Nil when the
    /// instruction names no road ("Turn left", "Arrive at your destination").
    /// The road in a first step such as "Head north on Main St".
    nonisolated static func headedOn(_ instruction: String) -> String? {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("head"), let range = text.range(of: " on ", options: [.caseInsensitive]) else { return nil }
        var road = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        if let toward = road.range(of: " toward ", options: [.caseInsensitive]) { road = String(road[..<toward.lowerBound]) }
        while let last = road.last, ".,".contains(last) { road.removeLast() }
        return road.isEmpty ? nil : road
    }

    nonisolated static func turnedOnto(_ instruction: String) -> String? {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = text.range(of: " onto ", options: [.backwards, .caseInsensitive]) else { return nil }
        var road = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        // "onto US-27 N toward Clermont" is still US-27 N; a destination is not a street name.
        if let toward = road.range(of: " toward ", options: .caseInsensitive) { road = String(road[..<toward.lowerBound]) }
        while let last = road.last, ".,".contains(last) { road.removeLast() }
        return road.isEmpty ? nil : road
    }

    /// A street to name at its junction on the map.
    struct Bubble: Identifiable, Equatable {
        let id: UUID
        let name: String
        let coordinate: CLLocationCoordinate2D

        static func == (a: Bubble, b: Bubble) -> Bool {
            a.id == b.id && a.name == b.name
                && a.coordinate.latitude == b.coordinate.latitude && a.coordinate.longitude == b.coordinate.longitude
        }
    }

    /// The streets of the next turns, each at the junction where it is joined, as Google's
    /// driving map calls them out. A step's instruction describes the maneuver at its end, so
    /// the street it names is joined where the following step starts. A street already called
    /// out is not repeated, and turns with no named street are skipped.
    nonisolated static func bubbles(steps: [RouteStep], currentIndex: Int, limit: Int = 2) -> [Bubble] {
        guard currentIndex >= 0, limit > 0 else { return [] }
        var found: [Bubble] = []
        var index = currentIndex
        // Looks a few steps on, so a nameless "keep left" doesn't use up a place.
        while index + 1 < steps.count, index < currentIndex + limit + 2, found.count < limit {
            defer { index += 1 }
            guard let name = turnedOnto(steps[index].instruction),
                  let coordinate = steps[index + 1].startCoordinate,
                  !found.contains(where: { $0.name == name }) else { continue }
            found.append(Bubble(id: steps[index + 1].id, name: name, coordinate: coordinate))
        }
        return found
    }
}
