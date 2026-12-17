import CoreLocation
import Foundation
import MapKit
import OSLog

/// Intermediate subway stops, from the MTA's own GTFS feed.
///
/// Google's Routes API gives a stop *count* for a transit ride but never the names or timings of
/// the stops in between, so the itinerary could only ever say "Ride 8 stops". Apple lists every
/// stop. The MTA publishes that data as GTFS, free and without an API key, so it's bundled here
/// rather than fetched — no per-request cost, no network dependency, and it works underground
/// where the app has no signal, which is exactly when a rider needs the stop list.
///
/// Covers the NYC subway and all five boroughs' bus routes. Other cities fall back to the plain
/// stop count.
///
/// Not tied to the main actor: the tables are read-only once built, and building them (1.7 MB
/// of JSON, 11,000 bus stops into a grid) is done off the main thread by `prewarm()`.
enum MTASubwayData {
    struct Stop: Decodable, Identifiable, Equatable {
        let id: String
        let name: String
        let lat: Double
        let lon: Double
        /// Minutes from the start of the line's full run — differences between two stops give
        /// the scheduled ride time.
        let min: Int

        var coordinate: CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
    }

    private struct Pattern: Decodable {
        let headsign: String
        let stops: [Stop]
    }

    /// route id -> direction id -> the full-length run for that direction. Subway and bus are
    /// merged; route ids don't collide (subway is letters/digits, bus is "B43", "M15" and so on).
    private static let patterns: [String: [String: Pattern]] = {
        var merged: [String: [String: Pattern]] = [:]
        for resource in ["MTASubwayStops", "MTABusStops"] {
            guard let url = Bundle.main.url(forResource: resource, withExtension: "json"),
                  let data = try? Data(contentsOf: url) else {
                Logger.navigation.error("\(resource).json missing from the bundle")
                continue
            }
            do {
                let decoded = try JSONDecoder().decode([String: [String: Pattern]].self, from: data)
                merged.merge(decoded) { existing, _ in existing }
            } catch {
                Logger.navigation.error("\(resource) failed to decode: \(error.localizedDescription)")
            }
        }
        return merged
    }()

    // Keep platform groups separate here. The map merges nearby station IDs for display.
    static let boardingStations: [Station] = {
        var stops = [String: Stop]()
        var lines = [String: Set<String>]()
        for (route, directions) in patterns where subwayRoutes.contains(route) {
            for stop in directions.values.flatMap(\.stops) {
                stops[stop.id] = stop
                lines[stop.id, default: []].insert(MTARealtimeService.baseRoute(route))
            }
        }
        return stops.values.map {
            Station(id: $0.id, name: $0.name, coordinate: $0.coordinate, lines: lines[$0.id, default: []].sorted())
        }
    }()

    /// Every subway station, deduplicated across the lines that serve it.
    ///
    /// The browse map needs stations, not rides: Apple names each stop along a line and shows
    /// which services call there, and ours drew bare coloured polylines with nothing on them.
    /// GTFS gives a station the same stop id on every route that serves it, so 145 St collapses
    /// to one entry carrying A, B, C, D rather than four stacked markers.
    struct Station: Identifiable {
        let id: String
        let name: String
        let coordinate: CLLocationCoordinate2D
        /// The services calling here, in the MTA's own published reading order.
        let lines: [String]
    }

    static let subwayStations: [Station] = {
        var byStop: [String: (stop: Stop, lines: Set<String>)] = [:]
        for (route, directions) in patterns where subwayRoutes.contains(route) {
            for pattern in directions.values {
                for stop in pattern.stops {
                    byStop[stop.id, default: (stop, [])].lines.insert(route)
                }
            }
        }

        // A stop id is per *trunk*, not per complex: A and C share "A12" at 145 St while B and D
        // sit on "D13" a few metres away, and drawing both would put two identical labels on top
        // of each other. Same name and close enough to be the same station means one marker
        // carrying every service, which is what Apple shows.
        var merged: [(name: String, point: MKMapPoint, id: String, lines: Set<String>)] = []
        for entry in byStop.values.sorted(by: { $0.stop.id < $1.stop.id }) {
            let point = MKMapPoint(entry.stop.coordinate)
            if let index = merged.firstIndex(where: {
                $0.name == entry.stop.name && $0.point.distance(to: point) < complexRadius
            }) {
                merged[index].lines.formUnion(entry.lines)
            } else {
                merged.append((entry.stop.name, point, entry.stop.id, entry.lines))
            }
        }

        return merged.map { entry in
            Station(
                id: entry.id,
                name: entry.name,
                coordinate: entry.point.coordinate,
                lines: entry.lines.sorted { rank(of: $0) < rank(of: $1) }
            )
        }
    }()

    /// Two platforms this close under the same name are one station to a rider. Wide enough for
    /// a full crosstown complex, tight enough not to swallow the separate "23 St" stops that sit
    /// a few avenues apart on different trunks.
    private static let complexRadius: CLLocationDistance = 250

    /// Bus routes live in the same `patterns` table; only these draw on the subway overlay.
    private static let subwayRoutes: Set<String> = [
        "1", "2", "3", "4", "5", "6", "6X", "7", "7X", "A", "B", "C", "D", "E", "F", "FS", "FX",
        "G", "GS", "H", "J", "L", "M", "N", "Q", "R", "SI", "W", "Z",
    ]

    /// Numbered lines first, then the lettered trunks in the order the MTA prints them, so a
    /// station's bullets read "A C" and "B D" rather than alphabetically.
    private static func rank(of line: String) -> Int {
        let order = ["1", "2", "3", "4", "5", "6", "6X", "7", "7X", "A", "C", "E", "B", "D", "F",
                     "FX", "M", "G", "J", "Z", "L", "N", "Q", "R", "W", "S", "FS", "GS", "H", "SI"]
        return order.firstIndex(of: line) ?? order.count
    }

    /// A stop on the bus overlay: where it is, and which routes call there. Unlike subway
    /// stations, bus stop ids are already per-physical-stop in this bundle (no cross-trunk
    /// aliasing to merge), so this only needs to union routes onto a shared id.
    struct BusStop: Identifiable {
        let id: String
        let name: String
        let coordinate: CLLocationCoordinate2D
        let routes: [String]
    }

    static let busStops: [BusStop] = {
        var byStop: [String: (name: String, coordinate: CLLocationCoordinate2D, routes: Set<String>)] = [:]
        for (route, directions) in patterns where !subwayRoutes.contains(route) {
            for pattern in directions.values {
                for stop in pattern.stops {
                    byStop[stop.id, default: (stop.name, stop.coordinate, [])].routes.insert(route)
                }
            }
        }
        return byStop.map { id, entry in
            BusStop(
                id: id,
                name: displayName(forBusStop: entry.name),
                coordinate: entry.coordinate,
                routes: entry.routes.sorted()
            )
        }
    }()

    /// The bundle publishes bus stops as "SEAVIEW AV/PENNSYLVANIA AV" — all caps, cross streets
    /// joined with a slash. Title-cased with an ampersand, it reads the way Apple's own bus stop
    /// labels do ("Seaview Av & Pennsylvania Av") instead of shouting the intersection.
    private static func displayName(forBusStop rawName: String) -> String {
        rawName.replacingOccurrences(of: "/", with: " & ").capitalized
    }

    /// Spatial indices over the two overlays above, built once. The browse map queries these on
    /// every camera update, so this is where the cost of "11,000 bus stops" actually has to be
    /// paid — once, here, not per frame.
    /// Unsafe only in name: built once (Swift runs a static's initializer exactly once, under a
    /// lock) and never changed after, but `GeoGrid` keeps a closure, so it can't be `Sendable`.
    nonisolated(unsafe) static let stationIndex = GeoGrid(items: subwayStations) { $0.coordinate }
    nonisolated(unsafe) static let busStopIndex = GeoGrid(items: busStops) { $0.coordinate }

    /// Builds the tables on a background thread before the map first asks for them. Otherwise
    /// the first zoom into New York decoded and indexed it all on the main thread, a stall of
    /// a good part of a second. Asked again while it is building, the map simply waits for it.
    static func prewarm() {
        // Not `.utility`: if the map asks first, the main thread waits on this build, and a
        // low-priority thread would make that wait longer.
        Task.detached(priority: .userInitiated) {
            _ = stationIndex
            _ = busStopIndex
        }
    }

    /// The stops between boarding and exit, exclusive of both, each with minutes from boarding.
    ///
    /// Matching is by station name because that's all Google gives us — MTA stop IDs aren't in
    /// the Routes response. Names are normalised heavily (Google says "Flushing Av", MTA says
    /// "Flushing Avenue"), and if either end can't be matched confidently this returns nil so the
    /// UI falls back to the plain stop count rather than showing a route that might be wrong.
    static func intermediateStops(
        line: String,
        from boardingStop: String,
        to exitStop: String
    ) -> [(stop: Stop, minutesFromBoarding: Int)]? {
        guard let directions = patterns[normalizedLine(line)] else { return nil }

        for pattern in directions.values {
            guard let start = index(of: boardingStop, in: pattern.stops),
                  let end = index(of: exitStop, in: pattern.stops),
                  start < end else { continue }

            let boardingOffset = pattern.stops[start].min
            return pattern.stops[(start + 1)...end].map {
                ($0, max(0, $0.min - boardingOffset))
            }
        }
        return nil
    }

    /// Every station a ride calls at, boarding and exit included.
    ///
    /// `intermediateStops` deliberately drops the boarding station because the itinerary list
    /// already names it above the ride. The map wants the opposite: Apple beads *every* stop
    /// along the line, with solid dots at the ends and small hollow ones between, so drawing it
    /// needs the whole chain in one piece. Same name-matching and same nil-on-doubt rule.
    static func rideStops(line: String, from boardingStop: String, to exitStop: String) -> [Stop]? {
        guard let directions = patterns[normalizedLine(line)] else { return nil }
        for pattern in directions.values {
            guard let start = index(of: boardingStop, in: pattern.stops),
                  let end = index(of: exitStop, in: pattern.stops),
                  start < end else { continue }
            return Array(pattern.stops[start...end])
        }
        return nil
    }

    /// GTFS station ids for a ride, so realtime feeds can be matched to it. Returns nil when
    /// either end can't be resolved, same as `intermediateStops`.
    static func stationIDs(line: String, from boardingStop: String, to exitStop: String) -> (boarding: String, exit: String)? {
        guard let directions = patterns[normalizedLine(line)] else { return nil }
        for pattern in directions.values {
            guard let start = index(of: boardingStop, in: pattern.stops),
                  let end = index(of: exitStop, in: pattern.stops),
                  start < end else { continue }
            return (pattern.stops[start].id, pattern.stops[end].id)
        }
        return nil
    }

    /// A partial station name can be useful for drawing a route but is too weak
    /// for a transfer verdict. Allow reordered words, never a subset or a tie.
    static func connectionStations(line: String, from: String, to: String) -> (boarding: String, exit: String)? {
        guard let directions = patterns[normalizedLine(line)] else { return nil }
        func tokens(_ name: String) -> [Substring] { normalized(name).split(separator: " ").sorted() }
        let start = tokens(from), end = tokens(to)
        guard !start.isEmpty, !end.isEmpty, start != end else { return nil }
        var boarding = Set<String>(), exit = Set<String>()
        for pattern in directions.values {
            for stop in pattern.stops {
                let name = tokens(stop.name)
                if name == start { boarding.insert(stop.id) }
                if name == end { exit.insert(stop.id) }
            }
        }
        guard boarding.count == 1, exit.count == 1, let first = boarding.first, let last = exit.first,
              first != last else { return nil }
        // This identifies stations only. Direction and actual service are verified against
        // ordered stops in the live trip where that matters (transfer predictions).
        return (first, last)
    }

    /// The GTFS route id, normalised from whatever Google called the line.
    static func routeID(for line: String) -> String? {
        let id = normalizedLine(line)
        return patterns[id] != nil ? id : nil
    }

    private static func index(of name: String, in stops: [Stop]) -> Int? {
        let target = normalized(name)
        guard !target.isEmpty else { return nil }
        if let exact = stops.firstIndex(where: { normalized($0.name) == target }) {
            return exact
        }
        // The two sources disagree on both how much of a name to include ("Flushing Av" vs
        // "Flushing Av-Broadway") and what order to put it in (Google's "Union Sq-14 St" is the
        // MTA's "14 St-Union Sq"). Comparing token sets handles both; substring matching missed
        // the reordered ones. Only accepted when exactly one station matches.
        let targetTokens = Set(target.split(separator: " "))
        let matches = stops.indices.filter {
            let candidateTokens = Set(normalized(stops[$0].name).split(separator: " "))
            return targetTokens.isSubset(of: candidateTokens)
                || candidateTokens.isSubset(of: targetTokens)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Google returns things like "J", "J Line", "Subway J", "B43". GTFS route ids are bare
    /// letters and numbers for subway, and the route code for buses.
    private static func normalizedLine(_ line: String) -> String {
        let cleaned = line
            .replacingOccurrences(of: "Line", with: "")
            .replacingOccurrences(of: "Train", with: "")
            .replacingOccurrences(of: "Subway", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        return cleaned
    }

    /// Lowercased, punctuation and common street-type abbreviations flattened, so "Flushing Av",
    /// "Flushing Ave." and "Flushing Avenue" all compare equal.
    private static func normalized(_ name: String) -> String {
        var value = name.lowercased()
        for (long, short) in [
            ("avenue", "av"), ("street", "st"), ("road", "rd"), ("boulevard", "blvd"),
            ("place", "pl"), ("square", "sq"), ("parkway", "pkwy"), ("center", "ctr"),
            ("heights", "hts"), ("junction", "jct"),
        ] {
            value = value.replacingOccurrences(of: long, with: short)
        }
        value = value.replacingOccurrences(of: "&", with: "and")
        // Punctuation becomes a space, not nothing. Deleting it fused tokens together —
        // "14 St-Union Sq" collapsed to "14 stunion sq", which could never match Google's
        // "Union Sq-14 St" no matter how the tokens were compared.
        value = String(value.map { $0.isLetter || $0.isNumber ? $0 : " " })
        return value.split(separator: " ").joined(separator: " ")
    }
}
