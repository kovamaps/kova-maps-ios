import CoreLocation
import Foundation

/// A stop from our `transit_stops` table: every agency outside New York, whose own system
/// ships inside the app. Built from the agencies' public timetables (Scripts/import_gtfs.py).
struct TransitStop: Identifiable, Decodable, Equatable, Sendable {
    let agency: String
    let agencyName: String
    let stopID: String
    let name: String
    let latitude: Double
    let longitude: Double
    /// rail, metro, tram, ferry or bus: the heaviest kind of service calling here.
    let mode: String
    /// Short names of the routes calling here, shortest first.
    let routes: [String]

    var id: String { "\(agency):\(stopID)" }
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
    var isBus: Bool { mode == "bus" }

    /// The SF Symbol for the kind of service.
    var symbol: String {
        switch mode {
        case "rail": "train.side.front.car"
        case "metro": "tram.fill.tunnel"
        case "tram": "tram.fill"
        case "ferry": "ferry.fill"
        default: "bus.fill"
        }
    }

    enum CodingKeys: String, CodingKey {
        case agency, name, latitude, longitude, mode, routes
        case agencyName = "agency_name", stopID = "stop_id"
    }
}

/// A rail line from `transit_lines` (trains, metros, streetcars, people movers, ferries).
struct TransitLine: Identifiable, Decodable, Equatable, Sendable {
    let agency: String
    let lineID: String
    let name: String
    /// "RRGGBB" as the agency publishes it, or nil.
    let color: String?
    let mode: String
    /// [[longitude, latitude], ...]
    let path: [[Double]]

    var id: String { "\(agency):\(lineID)" }
    var coordinates: [CLLocationCoordinate2D] {
        path.compactMap { $0.count >= 2 ? CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) : nil }
    }

    enum CodingKeys: String, CodingKey {
        case agency, name, color, mode, path
        case lineID = "line_id"
    }
}

/// How the map asks for transit: in fixed squares, so panning around a city reuses what is
/// loaded and the same square is never asked for twice.
enum TransitNetwork {
    /// A square of the world, `size` degrees a side.
    struct Cell: Hashable, Sendable {
        let row: Int
        let column: Int
        let size: Double

        init(_ coordinate: CLLocationCoordinate2D, size: Double) {
            row = Int((coordinate.latitude / size).rounded(.down))
            column = Int((coordinate.longitude / size).rounded(.down))
            self.size = size
        }

        var south: Double { Double(row) * size }
        var west: Double { Double(column) * size }
        var north: Double { south + size }
        var east: Double { west + size }
    }

    /// Stations and lines: a degree a side, one request covers a metro area.
    static let railCellSize = 1.0
    /// Bus stops: about two kilometres a side, a few hundred stops at most.
    static let busCellSize = 0.02
    /// Bus stops only mean something at street zoom, as with New York's.
    static let busStopMaxCameraDistance = 1_800.0
    /// Bus routes come in a neighbourhood at a time, once the rail lines have room between them.
    static let busRouteMaxCameraDistance = 15_000.0
    static let lineMaxCameraDistance = 250_000.0
    /// Station names and badges show, and neighbourhood names make way for them.
    static let stationNamesMaxCameraDistance = 14_000.0

    /// What to look a station up as. "Times Sq-42 St" on its own finds the street.
    static func placeName(station name: String, mode: String) -> String {
        guard mode != "ferry" else { return name }
        let words = name.lowercased()
        let isPlain = !["station", "terminal", "airport", "bahnhof", "bhf", "gare", "estaci", "stazione", "centraal"].contains { words.contains($0) }
        return isPlain ? name + " Station" : name
    }

    /// PostgREST query for the stops inside a cell. Rail cells ask for everything but buses.
    static func stopsQuery(in cell: Cell, buses: Bool) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: "agency,agency_name,stop_id,name,latitude,longitude,mode,routes"),
            URLQueryItem(name: "mode", value: buses ? "eq.bus" : "neq.bus"),
            URLQueryItem(name: "latitude", value: "gte.\(cell.south)"),
            URLQueryItem(name: "latitude", value: "lt.\(cell.north)"),
            URLQueryItem(name: "longitude", value: "gte.\(cell.west)"),
            URLQueryItem(name: "longitude", value: "lt.\(cell.east)"),
            URLQueryItem(name: "limit", value: "1000"),
        ]
    }

    /// Every line whose box overlaps the cell: two boxes overlap when each starts before the
    /// other ends.
    static func linesQuery(in cell: Cell) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: "agency,line_id,name,color,mode,path"),
            URLQueryItem(name: "south", value: "lte.\(cell.north)"),
            URLQueryItem(name: "north", value: "gte.\(cell.south)"),
            URLQueryItem(name: "west", value: "lte.\(cell.east)"),
            URLQueryItem(name: "east", value: "gte.\(cell.west)"),
            URLQueryItem(name: "limit", value: "200"),
        ]
    }
}
