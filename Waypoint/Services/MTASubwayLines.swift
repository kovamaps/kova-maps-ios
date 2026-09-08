import CoreLocation
import Foundation
import MapKit
import OSLog
import SwiftUI

/// Subway line geometry for the transit map, in each line's official colour.
///
/// MapKit has no transit map style — `MKStandardMapConfiguration` only offers default/muted
/// emphasis, so Apple's transit map (coloured subway lines drawn over the streets) isn't
/// something a third-party app can switch on. The geometry is public in MTA's GTFS `shapes.txt`
/// though, so the lines are drawn from that instead, with the colours the MTA publishes: the J's
/// brown, the G's green, the L's grey.
///
/// Bundled and simplified to ~25m precision — these render at city zoom, not survey precision —
/// which keeps all 29 lines at 125KB and costs nothing to display.
@MainActor
enum MTASubwayLines {
    struct Line: Identifiable {
        let id: String
        let color: Color
        let coordinates: [CLLocationCoordinate2D]
        /// Built once at load. The map's content closure re-runs on every location fix, and
        /// handing `MapPolyline` raw coordinates there meant re-copying all 29 lines' points
        /// each time — for a rider moving through the city, several times a second.
        let polyline: MKPolyline
    }

    struct Station: Identifiable {
        let id: String
        let name: String
        let coordinate: CLLocationCoordinate2D
        let services: [String]
    }

    struct BusStop: Identifiable {
        let id: String
        let coordinate: CLLocationCoordinate2D
        let routes: [String]
    }

    private struct Raw: Decodable {
        let color: String
        let points: [[Double]]
    }

    static let all: [Line] = {
        guard let url = Bundle.main.url(forResource: "MTASubwayLines", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            Logger.navigation.error("MTASubwayLines.json missing from the bundle")
            return []
        }
        do {
            let decoded = try JSONDecoder().decode([String: Raw].self, from: data)
            return decoded.map { id, raw in
                let coordinates = raw.points.compactMap {
                    $0.count == 2 ? CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) : nil
                }
                let displayCoordinates = offset(
                    coordinates,
                    meters: displayOffsetMeters(for: id)
                )
                return Line(
                    id: id,
                    color: Color(hex: raw.color) ?? .gray,
                    coordinates: coordinates,
                    polyline: MKPolyline(
                        coordinates: displayCoordinates,
                        count: displayCoordinates.count
                    )
                )
            }
        } catch {
            Logger.navigation.error("Subway lines failed to decode: \(error.localizedDescription)")
            return []
        }
    }()

    /// Official GTFS stations and the services which stop there. These power browsing-map
    /// labels only; transit navigation has its own selected-route stop presentation.
    static let stations: [Station] = {
        struct Stop: Decodable { let id: String; let name: String; let lat: Double; let lon: Double }
        struct Pattern: Decodable { let stops: [Stop] }
        guard let url = Bundle.main.url(forResource: "MTASubwayStops", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let routes = try? JSONDecoder().decode([String: [String: Pattern]].self, from: data)
        else { return [] }

        var values: [String: (stop: Stop, services: Set<String>)] = [:]
        for (service, directions) in routes {
            for pattern in directions.values {
                for stop in pattern.stops {
                    let key = stop.id
                    var value = values[key] ?? (stop, [])
                    value.services.insert(service)
                    values[key] = value
                }
            }
        }
        return values.map { id, value in
            Station(
                id: id,
                name: value.stop.name,
                coordinate: CLLocationCoordinate2D(latitude: value.stop.lat, longitude: value.stop.lon),
                services: value.services.sorted(by: serviceOrder)
            )
        }
    }()

    /// Bus-stop locations and route numbers from the same bundled MTA GTFS snapshot used for
    /// transit navigation. Stop names are intentionally omitted from the map glyph: Apple uses
    /// the compact bus symbol plus route tags at this zoom, and the GTFS route number is the
    /// useful distinguishing information.
    static let busStops: [BusStop] = {
        struct Stop: Decodable { let id: String; let lat: Double; let lon: Double }
        struct Pattern: Decodable { let stops: [Stop] }
        guard let url = Bundle.main.url(forResource: "MTABusStops", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let routes = try? JSONDecoder().decode([String: [String: Pattern]].self, from: data)
        else { return [] }

        var values: [String: (stop: Stop, routes: Set<String>)] = [:]
        for (route, directions) in routes {
            for pattern in directions.values {
                for stop in pattern.stops {
                    var value = values[stop.id] ?? (stop, [])
                    value.routes.insert(route)
                    values[stop.id] = value
                }
            }
        }
        return values.map { id, value in
            BusStop(
                id: id,
                coordinate: CLLocationCoordinate2D(latitude: value.stop.lat, longitude: value.stop.lon),
                routes: value.routes.sorted()
            )
        }
    }()

    /// The MTA's own published colour for a subway line's letter/number — Google's transit
    /// colour data doesn't reliably match brand colour (the J sometimes comes back generic
    /// brown-ish, sometimes not brown at all), and this bundle is already the source of truth
    /// for the colour the line draws on the map, so badges and the same line should match it.
    /// `nil` for anything that isn't one of these 29 lines — buses and other agencies fall back
    /// to whatever Google supplied.
    static func officialColor(forLine line: String) -> Color? {
        byID[line.uppercased()]
    }

    private static let byID: [String: Color] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.id, $0.color) }
    )

    /// MapKit has no line-offset stroke. The official GTFS shapes for services sharing one
    /// trunk therefore land directly on top of each other unless their colour families are
    /// shifted to neighbouring tracks. The small geographic offset remains tied to real GTFS
    /// geometry and makes the A/C and B/D families independently visible like Apple's map.
    private static func displayOffsetMeters(for service: String) -> Double {
        switch service {
        case "A", "C", "E": -2.4
        case "B", "D", "F", "FX", "M": 2.4
        case "1", "2", "3": -2.4
        case "4", "5", "6", "6X": 0
        case "7", "7X": 2.4
        case "N", "Q", "R", "W": 2.4
        default: 0
        }
    }

    private static func offset(
        _ coordinates: [CLLocationCoordinate2D],
        meters: Double
    ) -> [CLLocationCoordinate2D] {
        guard coordinates.count > 1, meters != 0 else { return coordinates }
        return coordinates.indices.map { index in
            let before = coordinates[max(0, index - 1)]
            let after = coordinates[min(coordinates.count - 1, index + 1)]
            let latitude = coordinates[index].latitude
            let longitudeScale = max(cos(latitude * .pi / 180), 0.2)
            let east = (after.longitude - before.longitude) * 111_320 * longitudeScale
            let north = (after.latitude - before.latitude) * 111_320
            let length = hypot(east, north)
            guard length > 0 else { return coordinates[index] }
            let offsetEast = -north / length * meters
            let offsetNorth = east / length * meters
            return CLLocationCoordinate2D(
                latitude: latitude + offsetNorth / 111_320,
                longitude: coordinates[index].longitude + offsetEast / (111_320 * longitudeScale)
            )
        }
    }

    nonisolated private static func serviceOrder(_ lhs: String, _ rhs: String) -> Bool {
        let order = "1234567ABCDEFGJLMNQRSWZ"
        let left = order.firstIndex(of: lhs.first ?? "Z") ?? order.endIndex
        let right = order.firstIndex(of: rhs.first ?? "Z") ?? order.endIndex
        return left < right
    }
}
