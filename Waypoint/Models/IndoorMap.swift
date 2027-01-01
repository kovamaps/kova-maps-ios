import CoreLocation
import Foundation
import MapKit

/// One drawable thing inside a building — a shop, a corridor, a wall, a staircase — taken from
/// OpenStreetMap's indoor tagging.
///
/// Apple's indoor maps come from venue owners through its own programme and aren't available to
/// other apps, so this is built from the open data instead. Coverage is whatever volunteers have
/// mapped: rich at Grand Central and JFK, thin at LaGuardia.
struct IndoorFeature: Identifiable, Sendable {
    enum Kind: Equatable {
        case room, corridor, area, shop, amenity, gate, stairs, wall
        /// The terminal or station building itself, drawn under every floor as the venue's base.
        case footprint
        /// Outside the building: a parking garage or lot, a rental car counter, a rail or bus
        /// station, a taxi rank or a pick-up curb. `subtype` says which (`IndoorMapParsing.Landside`).
        case landside
    }

    let id: Int64
    let kind: Kind
    let name: String?
    /// Every floor this feature appears on; a staircase or an atrium often spans several.
    let levels: [Double]
    let coordinates: [CLLocationCoordinate2D]
    /// Closed rings are filled; open ones (walls, steps) are only stroked.
    let isArea: Bool
    /// The OSM `shop` / `amenity` value, used to pick a point's icon and colour. For `.landside`,
    /// one of `IndoorMapParsing.Landside`'s raw values.
    var subtype: String? = nil
    /// True for a gate whose floor was only inferred (`level:inferred`) at an airport whose gates
    /// list just reported floors (`IndoorMapParsing.reportedGateFloorAirports`). The floor still
    /// counts toward the plan's floors; the directory shows it as unconfirmed.
    var floorIsGuess = false
    var fromVenueCell = false
    /// The background shape of a published outline with no floor: never a tenant itself. A named
    /// indoor one comes with an ordinary feature of the same id, which is.
    var isPlanContext = false
    /// The `subtype` of a background shape that is a whole building on a mall's property line.
    static let siteBuilding = "site_building"
    /// A mall outline with no `building` tag: the whole property (Oakbrook Center, the ring around
    /// Aventura's lots), not a floor (`IndoorPlanLayers.content`).
    var isSite = false
    /// A school, library, church, museum, hospital or other public building, by its own tags (`IndoorMapParsing.isPublicBuilding`).
    var isPublicBuilding = false
    /// The terminal a place with no mapped floor stands in (`within:terminal`, written by
    /// Scripts/nyc_airport_sync.py). Such a place is for the airport's directory only: it is never
    /// part of a floor plan, and never counts towards a building's floors.
    var unflooredIn: String? = nil
    /// What a station or stop is on: "AirTrain JFK", or a bus stop's routes.
    var detail: String? = nil
    /// What the building's signs call each of its floors (`level:ref`): 3.5 is "3A".
    var floorRefs: [Double: String] = [:]
    /// Mapped with a number and no name: `name` is its `ref`.
    var nameIsRef = false

    var centroid: CLLocationCoordinate2D {
        guard !coordinates.isEmpty else { return CLLocationCoordinate2D(latitude: 0, longitude: 0) }
        let lat = coordinates.reduce(0) { $0 + $1.latitude } / Double(coordinates.count)
        let lon = coordinates.reduce(0) { $0 + $1.longitude } / Double(coordinates.count)
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

/// A floor, as the level picker shows it.
struct IndoorLevel: Identifiable, Equatable {
    let value: Double
    /// What the building's signs call it when that isn't a number: Newark's "M", LaGuardia's "3A".
    let name: String?
    /// What the floor is, where known: Grand Central's "Dining Concourse" (`VenueFloorSigns`).
    let purpose: String?
    var id: Double { value }

    init(value: Double) { self.init(value: value, name: nil) }
    init(value: Double, name: String?, purpose: String? = nil) {
        self.value = value
        self.name = name
        self.purpose = purpose
    }

    /// Its own name, else "B1" below ground, otherwise the number — the way Apple's picker reads.
    var label: String {
        if let name { return name }
        if value < 0 {
            let magnitude = abs(value)
            return "B" + (Int(exactly: magnitude).map(String.init) ?? String(format: "%g", magnitude))
        }
        return Int(exactly: value).map(String.init) ?? String(format: "%.1f", value)
    }
}

/// What Apple Maps calls the gate floor of the two New York terminals whose data names it otherwise:
/// LaGuardia's Terminal B says "AL" and Newark's Terminal C "L2". Only a fallback: a floor with a
/// `level:ref` of its own keeps it.
enum AirportFloorSigns {
    struct Terminal {
        let airport: String, name: String
        let center: CLLocationCoordinate2D
        /// The gate floor's name on Mapbox's plan, and its `level` in OpenStreetMap.
        let mapboxFloor: String, level: Double
        let sign: String
    }

    static let terminals = [
        Terminal(airport: "LGA", name: "Terminal B", center: .init(latitude: 40.7737, longitude: -73.8714), mapboxFloor: "2", level: 2, sign: "AL"),
        Terminal(airport: "EWR", name: "Terminal C", center: .init(latitude: 40.6961, longitude: -74.1770), mapboxFloor: "M", level: 2.5, sign: "L2"),
    ]

    /// By Mapbox's names: "LGA Terminal B", floor "2".
    static func sign(building: String, floor: String) -> String? {
        terminals.first { "\($0.airport) \($0.name)" == building && $0.mapboxFloor == floor }?.sign
    }

    /// `names` with the gate floor's sign added, for a terminal of ours that has that floor and no sign on it.
    static func adding(to names: [Double: String], terminal: String, at place: CLLocationCoordinate2D, floors: [Double]) -> [Double: String] {
        guard let known = terminals.first(where: {
            $0.name == terminal && abs($0.center.latitude - place.latitude) < 0.01 && abs($0.center.longitude - place.longitude) < 0.01
        }), floors.contains(known.level), !names.values.contains(known.sign),
              names[known.level].map({ $0 == IndoorLevel(value: known.level).label }) ?? true else { return names }
        return names.merging([known.level: known.sign]) { _, sign in sign }
    }
}

/// What a building's signs call its floors, from the `level:ref` beside each feature's `level`.
enum IndoorFloorNames {
    /// The sign for each floor one feature is on: "3A" for `level=3.5`, one each for `level=1;2` with
    /// `level:ref=1;M`. None where the two don't pair up: a wrong sign is worse than a number.
    static func refs(from tags: [String: String]) -> [Double: String] {
        guard let level = tags["level"], let ref = tags["level:ref"] else { return [:] }
        func parts(_ text: String) -> [String] {
            text.split(separator: ";", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let floors = parts(level).map { IndoorMapParsing.levels(from: $0) }, names = parts(ref).map(cleaned)
        guard floors.count == names.count, floors.allSatisfy({ $0.count == 1 }) else { return [:] }
        var refs: [Double: String] = [:]
        for (floor, name) in zip(floors, names) { if let name { refs[floor[0]] = name } }
        return refs
    }

    /// "Level 3A" is "3A": the banner and the directory add the word themselves. Longer than a floor
    /// button can show is a description, not a sign.
    private static func cleaned(_ ref: String) -> String? {
        var name = ref
        for word in ["level ", "floor "] where name.lowercased().hasPrefix(word) {
            name = String(name.dropFirst(word.count)).trimmingCharacters(in: .whitespaces)
        }
        return name.isEmpty || name.count > 10 ? nil : name
    }

    /// The names of a building's floors: what most of the features on each say.
    ///
    /// A sign can count differently from OpenStreetMap ("2" on `level=1`). Put on some floors and not
    /// others it would read "2, 2, 3", so those are used only when every floor has one. One that
    /// fits its number ("3A" on 3.5, "L2" on 2) or has none ("M") is used wherever it's mapped,
    /// unless another floor is already called that.
    static func names(in features: [IndoorFeature], floors: [Double]) -> [Double: String] {
        var votes: [Double: [String: Int]] = [:]
        for feature in features { for (floor, ref) in feature.floorRefs { votes[floor, default: [:]][ref, default: 0] += 1 } }
        var signs: [Double: String] = [:]
        for floor in floors {
            // Among equals the first by name, so it doesn't change from one launch to the next.
            signs[floor] = votes[floor]?.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
        }
        guard !signs.isEmpty else { return [:] }
        signs.merge(counted(on: signs, floors: floors)) { mapped, _ in mapped }
        let complete = signs.count == Set(floors).count && Set(signs.values).count == signs.count
        if !complete {
            signs = signs.filter { floor, sign in
                fits(sign, floor) && !floors.contains { other in
                    other != floor && (IndoorLevel(value: other).label == sign || signs[other] == sign)
                }
            }
        }
        // Signs that count as the map does settle every floor's number, the unsigned ones' too. Kept even
        // where they only repeat it, so a building that starts at 0 isn't counted up past its own
        // signs (`StatedFloor.label`).
        if complete || signs.contains(where: { $0.key >= 0 && $0.value.contains(where: \.isNumber) }) {
            for floor in floors where signs[floor].map({ Double($0) == floor }) ?? true { signs[floor] = IndoorLevel(value: floor).label }
        }
        return signs
    }

    /// The signs of the floors nobody signed, where two or more signed ones count alike: Hong Kong's
    /// 3 to 8 on floors 0 to 5 make floor 6 "9". A floor that would come out below 1 stays "B1".
    private static func counted(on signs: [Double: String], floors: [Double]) -> [Double: String] {
        let offsets = signs.compactMap { floor, sign in Double(sign).map { $0 - floor } }
        guard offsets.count >= 2, offsets.count == signs.count, let offset = offsets.first, offset >= 1,
              offsets.allSatisfy({ $0 == offset }) else { return [:] }
        return Dictionary(floors.map { floor in
            let number = floor + offset
            if number < 1 { return (floor, IndoorLevel(value: floor).label) }
            return (floor, IndoorLevel(value: number).label)
        }, uniquingKeysWith: { a, _ in a })
    }

    /// Whether a sign's number, if it has one, is the floor's own.
    private static func fits(_ sign: String, _ floor: Double) -> Bool {
        let digits = sign.drop { !$0.isNumber }.prefix { $0.isNumber }
        guard let number = Int(digits) else { return digits.isEmpty }
        return Double(number) == abs(floor).rounded(.down)
    }
}

enum IndoorMapParsing {
    /// Floors a building could have. The tag is typed by hand, and "1e20" or a phone number in it
    /// is a number too: turned into an `Int` for a label it crashed the app, and a range up there
    /// never ends (adding 1 to 1e20 changes nothing).
    static let plausibleFloors: ClosedRange<Double> = -50...200

    /// OSM's `level` tag is a free-form string: "1", "-1", "0;1", "1-3", "0.5".
    static func levels(from raw: String?) -> [Double] {
        guard let raw else { return [] }
        var result = Set<Double>()
        // Some mappers list floors with commas ("0,1,2" for a three-storey department store),
        // and some mix both separators ("0,1;0;1" on an O'Hare lift). A comma is a decimal point
        // only in the one form floors really use: "0,5". Read per `;` part, so "0,1" inside a
        // `;` list is floors 0 and 1, not a phantom floor 0.1.
        for part in raw.split(separator: ";") {
            let piece = part.trimmingCharacters(in: .whitespaces)
            let commaParts = piece.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let isCommaList = commaParts.count >= 2 && commaParts.allSatisfy { Int($0) != nil }
                && !(commaParts.count == 2 && commaParts[1] == "5")
            for item in isCommaList ? commaParts : [piece] {
                let text = item.replacingOccurrences(of: ",", with: ".")
                if let value = Double(text) {
                    if plausibleFloors.contains(value) { result.insert(value) }
                } else if let range = parseRange(text) {
                    for step in stride(from: range.lowerBound, through: range.upperBound, by: 1) { result.insert(step) }
                }
            }
        }
        return result.sorted()
    }

    /// "1-3" → 1...3, "-1-2" → -1...2. A leading minus is a sign, not a separator. Written high
    /// to low ("-1--2", stairs under O'Hare) it is the same range.
    private static func parseRange(_ text: String) -> ClosedRange<Double>? {
        guard text.count > 2 else { return nil }
        let body = text.dropFirst()
        guard let split = body.firstIndex(of: "-") else { return nil }
        let first = Double(text[..<split].trimmingCharacters(in: .whitespaces))
        let second = Double(text[text.index(after: split)...].trimmingCharacters(in: .whitespaces))
        guard let first, let second, plausibleFloors.contains(first), plausibleFloors.contains(second) else { return nil }
        let lower = min(first, second), upper = max(first, second)
        guard upper - lower <= 60 else { return nil }
        return lower...upper
    }

    /// What's around an airport terminal, outside it: where Apple Maps labels the garages, the
    /// AirTrain stops, the rental cars and the pick-up curbs.
    enum Landside: String, CaseIterable {
        case garage = "parking_garage", parking, carRental = "car_rental", taxi, pickup
        case railStation = "rail_station", busStation = "bus_station"
    }

    static func landside(for tags: [String: String]) -> Landside? {
        switch tags["amenity"] {
        case "parking": return tags["parking"] == "multi-storey" ? .garage : .parking
        case "car_rental": return .carRental
        case "taxi": return .taxi
        case "bus_station": return .busStation
        default: break
        }
        if tags["aeroway"] == "passenger_pickup" { return .pickup }
        // Only a terminal's own stops are in the cells (`nyc_airport_sync.terminal_stop`).
        if tags["highway"] == "bus_stop" { return .busStation }
        if tags["railway"] == "station" || tags["public_transport"] == "station" {
            return tags["station"] == "bus" ? .busStation : .railStation
        }
        return nil
    }

    /// A rental counter, taxi desk, station or pick-up point with a mapped floor is inside the
    /// building (SRQ's rental desks, DFW's Skylink stops, the Blue Line under O'Hare): it belongs
    /// on that floor of the plan, not among the places outside. Car parks keep their decks outside.
    static func isIndoorLandside(_ tags: [String: String]) -> Bool {
        guard let side = landside(for: tags), side != .garage, side != .parking else { return false }
        return tags["level"] != nil || tags["repeat_on"] != nil
    }

    /// Same explicit passenger services as fetch_indoor_venues.airport_service.
    static func airportService(_ tags: [String: String]) -> String? {
        guard !isPrivate(tags) else { return nil }
        for key in ["aeroway", "amenity", "room"] {
            switch tags[key] {
            case "security_check", "security_checkpoint": return "security_check"
            case "baggage_claim", "baggage_reclaim": return "baggage_claim"
            default: break
            }
        }
        if ["room", "area", "yes"].contains(tags["indoor"] ?? "") {
            if ["Baggage Claim", "Baggage Reclaim"].contains(tags["name"] ?? "") { return "baggage_claim" }
            if tags["description"] == "Airport security checkpoint" { return "security_check" }
        }
        if tags["amenity"] == "dog_toilet", tags["location"] == "indoor", tags["level"] != nil { return "dog_toilet" }
        return nil
    }

    /// The name a place is shown by. A station named only "1" (MIA's Skytrain stops) reads as
    /// "Station 1"; an unnamed restroom or lift is still worth a label where it's mapped.
    static func placeName(for tags: [String: String]) -> String? {
        if let name = tags["name"]?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            if tags["highway"] == "bus_stop" { return busStopName(name) }
            if name.allSatisfy(\.isNumber), [.railStation, .busStation].contains(landside(for: tags)) { return "Station \(name)" }
            return joined(name)
        }
        if let service = airportService(tags) {
            let label = service == "security_check" ? "Security Checkpoint"
                : service == "baggage_claim" ? "Baggage Claim" : "Pet Relief Area"
            return tags["ref"].map { label + " " + $0 } ?? label
        }
        if tags["amenity"] == "toilets" || ["toilets", "toilet", "bathroom"].contains(tags["room"] ?? "") { return "Restroom" }
        if tags["highway"] == "elevator" { return "Elevator" }
        return tags["ref"].map(joined)
    }

    /// One place's several names or numbers, which OpenStreetMap writes with a ";" between them: "Fab Lab / Industrial
    /// Design Fab Lab", and "203/204" for a room's two numbers.
    static func joined(_ text: String) -> String {
        guard text.contains(";") else { return text }
        var parts: [String] = []
        for part in text.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty && !parts.contains(part) {
            parts.append(part)
        }
        return parts.joined(separator: parts.allSatisfy { $0.count <= 6 && $0.contains(where: \.isNumber) } ? "/" : " / ")
    }

    static func hasOnlyRef(_ tags: [String: String]) -> Bool {
        tags["name"]?.trimmingCharacters(in: .whitespaces).isEmpty ?? true
    }

    /// "LGA Terminal B" is a bus stop's name in OpenStreetMap, and "Terminal C" both a terminal and
    /// its AirTrain stop: "Terminal B Bus Stop" says which it is.
    static func busStopName(_ name: String) -> String {
        var words = name.split(separator: " ").map(String.init)
        if words.count > 1, words[1] == "Terminal", words[0].count == 3, words[0].allSatisfy(\.isUppercase) { words.removeFirst() }
        let place = words.joined(separator: " ")
        return place.lowercased().hasSuffix("stop") ? place : place + " Bus Stop"
    }

    /// The line under a station's or stop's name: the network it's on, or the buses that call.
    static func transitDetail(for tags: [String: String]) -> String? {
        guard [.railStation, .busStation].contains(landside(for: tags)),
              let raw = tags["highway"] == "bus_stop" ? tags["route_ref"] ?? tags["network"] : tags["network"] else { return nil }
        let parts = raw.split(whereSeparator: { ";,".contains($0) })
            // OSM writes Select Bus Service both ways; the sign on the bus says "M60 SBS".
            .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-SBS", with: " SBS") }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// The tag `Scripts/nyc_airport_sync.py` puts on a place mapped inside a terminal with no floor.
    static let withinTerminalTag = "within:terminal"

    /// What an unnamed one is called; nil for a kind that needs a name of its own.
    static func genericName(forAmenity amenity: String?) -> String? {
        switch amenity {
        case "toilets": "Restroom"
        case "atm": "ATM"
        case "bureau_de_change": "Currency Exchange"
        default: nil
        }
    }

    static func isPrivate(_ tags: [String: String]) -> Bool {
        ["private", "no", "permit"].contains(tags["access"] ?? "")
    }

    /// Floor-tagged amenities that are clutter on a plan rather than places people look for.
    static let noiseAmenities: Set<String> = [
        "waste_basket", "recycling", "bench", "clock", "vending_machine", "parking_entrance", "waste_disposal",
        "bicycle_parking", "smoking_area", "dog_toilet", "fire_extinguisher", "letter_box", "post_box",
        "telephone", "shelter", "trolley_bay", "luggage_trolley",
    ]

    /// Every floor a feature is on: its `level`, plus the floors it `repeat_on`s (a lift, a
    /// restroom stacked on each floor).
    static func floors(from tags: [String: String]) -> [Double] {
        Array(Set(levels(from: tags["level"]) + levels(from: tags["repeat_on"]))).sorted()
    }

    /// The NYC airports audited against OpenStreetMap in December 2026, as (south, west, north,
    /// east): JFK, LGA and EWR, the boxes `Scripts/nyc_airports.py` merges (`BOUNDS`). There the
    /// directory selects a gate's floor only when it was reported: a `level:inferred` floor (from
    /// a jet bridge or neighbouring gates) is a guess. Gates elsewhere are unchanged.
    static let reportedGateFloorAirports: [String: (south: Double, west: Double, north: Double, east: Double)] = [
        "JFK": (40.635, -73.797, 40.652, -73.771),
        "LGA": (40.767, -73.889, 40.779, -73.857),
        "EWR": (40.680, -74.190, 40.700, -74.172),
    ]

    /// Whether a gate's floor is only a guess: inferred, at one of `reportedGateFloorAirports`.
    static func gateFloorIsGuess(_ tags: [String: String], at point: CLLocationCoordinate2D) -> Bool {
        guard tags["aeroway"] == "gate", tags["level:inferred"] != nil else { return false }
        return reportedGateFloorAirports.values.contains {
            ($0.south...$0.north).contains(point.latitude) && ($0.west...$0.east).contains(point.longitude)
        }
    }

    /// The gate's tag as an airport sign reads: "A1", "B22". Mappers write `name=Gate B22`,
    /// `name=B22` or only `ref=B22`; a bare number keeps the word ("Gate 7").
    static func gateLabel(for tags: [String: String]) -> String? {
        func clean(_ raw: String?) -> String? {
            guard var text = raw?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
            for prefix in ["Gate ", "gate ", "GATE "] where text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
            guard !text.isEmpty else { return nil }
            // "A33;A34": one stand serving two gates.
            text = text.replacingOccurrences(of: ";", with: "/")
            return text.allSatisfy(\.isNumber) ? "Gate \(text)" : text
        }
        let name = clean(tags["name"]), ref = clean(tags["ref"])
        // "Gate B22 (International)" is a sentence, not a tag; the ref is the sign.
        if let name, name.count <= 8 { return name }
        return ref ?? name
    }

    /// The building a venue's plan is drawn in: an airport terminal, a station or transport hall,
    /// or a shopping mall (`shop=mall`, so a mall gets its own floors and floor switching).
    static func isVenueOutline(_ tags: [String: String]) -> Bool {
        tags["indoor"] == nil && (tags["aeroway"] == "terminal" || tags["shop"] == "mall" || isHall(tags)
            || ["train_station", "transportation"].contains(tags["building"] ?? ""))
    }

    /// A mall's property line rather than its building: `shop=mall` drawn around the lots too.
    static func isMallSite(_ tags: [String: String]) -> Bool {
        tags["shop"] == "mall" && ["", "no"].contains(tags["building"] ?? "")
    }

    /// Whether the building's own tags say it is somewhere to study, read, worship, get well or meet, so a room in it
    /// with only a name is a room and not a store (#233). A hotel, a casino or an arena isn't one: there it may be either.
    static func isPublicBuilding(_ tags: [String: String]) -> Bool {
        ["university", "college", "school", "church", "cathedral", "chapel", "mosque", "synagogue", "temple", "hospital",
         "public", "government", "civic", "library", "museum"].contains(tags["building"] ?? "")
            || ["university", "college", "school", "library", "place_of_worship", "community_centre", "conference_centre",
                "exhibition_centre", "courthouse", "townhall", "hospital", "clinic"].contains(tags["amenity"] ?? "")
    }

    /// A roofed stadium, arena or convention centre: drawn like a mall, its concourse stands and
    /// eateries its tenants (`fetch_indoor_venues.is_hall`). A `leisure=stadium` with no
    /// `building` (a school's open-air field) is not one.
    static func isHall(_ tags: [String: String]) -> Bool {
        if tags["building"] == "stadium" { return true }
        guard tags["building"] != nil else { return false }
        return tags["leisure"] == "stadium" || ["conference_centre", "exhibition_centre"].contains(tags["amenity"] ?? "")
    }

    /// A shop or amenity the public can't use: a tower's staff café on the 64th floor (1 WTC,
    /// above Brookfield Place), an airline's crew room. It isn't a place in the venue.
    static func isPrivatePlace(_ tags: [String: String]) -> Bool {
        isPrivate(tags) && (tags["shop"] != nil || tags["amenity"] != nil) && landside(for: tags) == nil
    }

    static func kind(for tags: [String: String], isClosed: Bool) -> IndoorFeature.Kind? {
        if isClosed, isVenueOutline(tags) { return .footprint }
        if tags["aeroway"] == "gate" { return .gate }
        if tags["aeroway"] == "jet_bridge", !isClosed, tags["level"] != nil { return .corridor }
        if airportService(tags) != nil { return .amenity }
        if tags["highway"] == "steps" || tags["highway"] == "elevator" { return .stairs }
        if isPrivatePlace(tags), tags["indoor"] == nil { return nil }
        if tags["shop"] != nil { return isClosed ? .shop : nil }
        // Clutter is dropped, unless it's a room outline that still has walls to draw.
        if let amenity = tags["amenity"], noiseAmenities.contains(amenity), tags["indoor"] == nil { return nil }
        let floored = tags["level"] != nil || tags["repeat_on"] != nil
        // Private ones (staff garages) aren't places to send anyone. A curb mapped as a line is
        // still a place to stand.
        if landside(for: tags) != nil, tags["indoor"] == nil {
            if isPrivate(tags) { return nil }
            if isIndoorLandside(tags) { return isClosed ? .amenity : nil }
            return .landside
        }
        let amenity = tags["amenity"].flatMap { noiseAmenities.contains($0) ? nil : $0 }
        if amenity != nil, floored || tags["indoor"] != nil { return isClosed ? .amenity : nil }
        switch tags["indoor"] {
        case "room": return isClosed ? .room : nil
        case "corridor": return isClosed ? .corridor : nil
        case "area": return isClosed ? .area : nil
        case "wall": return .wall
        case "yes": return isClosed ? .room : nil
        default: return nil
        }
    }
}

struct OverpassIndoorResponse: Decodable {
    struct Point: Decodable {
        let lat: Double
        let lon: Double
        var valid: Bool { abs(lat) <= 90 && abs(lon) <= 180 }
    }

    // An incomplete Overpass way can have null vertices. Drop its whole path, never
    // connect across a gap or discard the other ways in the same cell.
    private struct Entry<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) { value = try? T(from: decoder) }
    }
    struct Member: Decodable {
        let type: String?
        let role: String?
        let geometry: [Point]?
    }
    struct Element: Decodable {
        let type: String
        let id: Int64
        let tags: [String: String]?
        let geometry: [Point]?
        let lat: Double?
        let lon: Double?
        let members: [Member]?
        /// A member way came without a usable path: the outline is missing a piece.
        let lostMembers: Bool

        private enum CodingKeys: String, CodingKey { case type, id, tags, geometry, lat, lon, members }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decode(String.self, forKey: .type)
            id = try c.decode(Int64.self, forKey: .id)
            var tags = try c.decodeIfPresent([String: String].self, forKey: .tags)
            // Live Overpass answers (and cells built before the fix) get the same corrections
            // the build script applies to the cells it writes.
            if tags?["level"] != nil, let fixed = Self.levelFixes["\(type)/\(id)"] { tags?["level"] = fixed }
            if let english = tags?["name:en"], !english.isEmpty, Self.readsLatinScript, Self.isInAnotherScript(tags?["name"]) {
                tags?["name"] = english
            }
            if Self.isVacant(tags) { tags?["name"] = nil }
            self.tags = tags
            geometry = try c.decodeIfPresent([Point].self, forKey: .geometry)
            lat = try c.decodeIfPresent(Double.self, forKey: .lat)
            lon = try c.decodeIfPresent(Double.self, forKey: .lon)
            let entries = try c.decodeIfPresent([Entry<Member>].self, forKey: .members)
            // Node and relation members have no path of their own and aren't drawn.
            let ways = entries?.filter { $0.value.map { $0.type == nil || $0.type == "way" } ?? true }
            members = ways?.compactMap(\.value).filter { $0.geometry?.allSatisfy(\.valid) == true }
            lostMembers = members?.count != ways?.count
        }

        /// It has a position to draw it at.
        var hasGeometry: Bool {
            switch type {
            case "node":
                guard let lat, let lon else { return false }
                return Point(lat: lat, lon: lon).valid
            case "way":
                guard let geometry else { return false }
                return geometry.count >= 2 && geometry.allSatisfy(\.valid)
            case "relation":
                return id.magnitude < UInt64(Int64.max / 100) && members?.isEmpty == false
            default: return false
            }
        }

        /// A unit nobody is in: tagged `shop=vacant` (a name is the last tenant's) or named "Empty", as
        /// Chinook Centre's are. It is drawn, and is no store. "Closed" is left alone: a clothes brand.
        /// Keep in step with `is_vacant` in Scripts/fetch_indoor_venues.py.
        static func isVacant(_ tags: [String: String]?) -> Bool {
            guard let tags, tags["shop"] != nil || tags["indoor"] != nil else { return false }
            return tags["shop"] == "vacant" || ["empty", "vacant", "leerstand"].contains(tags["name"]?.lowercased() ?? "")
        }

        /// Tokyo Station's signs are in Japanese, and so are its names in OpenStreetMap. A phone in a
        /// language written in Latin letters shows the English ones, where there are any. "Köln Hbf"
        /// stays as it is: a live answer has `name:en` for that too, where the cells leave it out.
        private static let readsLatinScript = readsLatinScript(Locale.preferredLanguages.first)

        static func isInAnotherScript(_ name: String?) -> Bool {
            name?.range(of: #"[\p{L}&&[^\p{Latin}]]"#, options: .regularExpression) != nil
        }

        static func readsLatinScript(_ language: String?) -> Bool {
            Locale.Language(identifier: Locale.Language(identifier: language ?? "en").maximalIdentifier).script == .latin
        }

        /// Floors OpenStreetMap states wrongly: "type/id" → the right `level`. Keep in step with
        /// `LEVEL_FIXES` in Scripts/fetch_indoor_venues.py (`AirportIndoorTests` checks).
        static let levelFixes: [String: String] = [
            "node/2412802669": "1",   // DEN gate C31
            "node/13522893199": "1",  // ORD gate L28
            "node/6150664643": "0",   // Coors Field, Famous Dave's by section 149
            "node/6823899928": "1",   // UT Dallas Student Union, Firehouse Subs
            "node/6831403373": "1",   // UT Dallas Student Union, TeaCo
            "node/6831403374": "1",   // UT Dallas Student Union, The Halal Shack
            "way/1210809184": "1",    // UT Dallas Student Union, the corridor by them
            "node/4003375295": "4",   // Life Science Building, Bowling Green, room 513
        ]
    }
    private enum CodingKeys: CodingKey { case elements, landside, remark, generator }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let entries = try c.decode([Entry<Element>].self, forKey: .elements)
        elements = entries.compactMap(\.value)
        // A broken element or two costs only itself. An answer that lost more is a failed one: the
        // next server is asked, and it isn't saved for 14 days or taken for a confirmed empty cell.
        if Double(elements.count) < Double(entries.count) * Self.minimumDecodableShare {
            throw DecodingError.dataCorruptedError(forKey: .elements, in: c,
                                                   debugDescription: "Only \(elements.count) of \(entries.count) indoor elements decode")
        }
        fromVenueCell = (try? c.decode(String.self, forKey: .generator)) == "Scripts/fetch_indoor_venues.py"
        landside = try c.decodeIfPresent(Bool.self, forKey: .landside)
        remark = try c.decodeIfPresent(String.self, forKey: .remark)
    }

    private let fromVenueCell: Bool

    /// The share of an answer's elements that must decode for it to count as an answer.
    static let minimumDecodableShare = 0.75

    /// How whole each element of an answer is, in the order of its `elements`.
    enum Condition { case unreadable, damaged, intact }

    static func conditions(in data: Data) -> [Condition]? {
        struct Answer: Decodable { let elements: [Entry<Element>] }
        return (try? JSONDecoder().decode(Answer.self, from: data))?.elements.map { entry in
            guard let element = entry.value else { return .unreadable }
            return element.hasGeometry && !element.lostMembers ? .intact : .damaged
        }
    }

    let elements: [Element]
    /// True in cells built with the airport (landside) query, written by the bundle script.
    /// Absent in older and raw Overpass data; cells the app saves from such a query are marked by
    /// their `_L` file name instead (`IndoorMapService.cacheURL`).
    var landside: Bool? = nil
    /// Overpass's note when a query ran out of time or memory: the elements are then partial.
    var remark: String? = nil

    var features: [IndoorFeature] {
        var result = elements.flatMap { element -> [IndoorFeature] in
            guard let tags = element.tags, element.hasGeometry else { return [] }
            if Self.isInClosedTerminal(element) { return [] }
            if let place = Self.unflooredPlace(from: element) { return [place] }
            if fromVenueCell, element.type == "way", tags["shop"] != nil || tags["indoor"] == "room",
               !IndoorMapParsing.isPrivate(tags), let outline = Self.feature(from: element),
               outline.isArea, outline.levels.isEmpty, [.shop, .room].contains(outline.kind) {
                // Scripts/fetch_indoor_venues.py's `SITE_BUILDINGS`: a building on an open-air mall's property.
                let isSiteBuilding = tags["shop"] == "vacant" && tags["building"] != nil && tags["indoor"] == nil
                let background = IndoorFeature(id: outline.id, kind: outline.kind, name: nil, levels: [],
                                               coordinates: outline.coordinates, isArea: true,
                                               subtype: isSiteBuilding ? IndoorFeature.siteBuilding : outline.subtype, isPlanContext: true)
                // A named indoor shop or room is a place as well, listed with no floor: the shape
                // alone would take it out of the venue's directory.
                guard outline.name != nil, Self.wanted(element.type, tags) else { return [background] }
                return [outline, background]
            }
            guard Self.wanted(element.type, tags) else { return [] }
            if element.type == "relation" { return Self.footprints(from: element) }
            guard let feature = Self.feature(from: element) else { return [] }
            return [feature] + [Self.stationInside(feature, tags: element.tags)].compactMap { $0 }
        }
        if fromVenueCell {
            for index in result.indices { result[index].fromVenueCell = true }
        }
        return result
    }

    /// Match fetch_indoor_venues.wanted before classifying a raw Overpass result.
    private static func wanted(_ type: String, _ tags: [String: String]) -> Bool {
        if IndoorMapParsing.airportService(tags) != nil || tags["aeroway"] == "gate" { return true }
        if tags["aeroway"] == "jet_bridge" { return type == "way" && tags["level"] != nil }
        if type != "node", IndoorMapParsing.isVenueOutline(tags) { return true }
        if type == "node", tags["shop"] == "mall" { return false }
        if tags["indoor"] == nil {
            if let amenity = tags["amenity"], IndoorMapParsing.noiseAmenities.contains(amenity) { return false }
            if IndoorMapParsing.isPrivatePlace(tags) { return false }
        }
        let floored = tags["level"] != nil || tags["repeat_on"] != nil
        if IndoorMapParsing.landside(for: tags) != nil {
            guard !IndoorMapParsing.isPrivate(tags) else { return false }
            if tags["amenity"] == "parking" { return tags["name"] != nil || tags["parking"] == "multi-storey" }
            return tags["name"] != nil || floored || tags["amenity"] == "taxi"
                || tags["amenity"] == "car_rental" || tags["aeroway"] == "passenger_pickup"
        }
        if type != "node", tags["indoor"] != nil { return true }
        if floored && (tags["shop"] != nil || tags["amenity"] != nil) { return true }
        if type == "node", tags["craft"] == "electronics_repair", tags["indoor"] == "yes", tags["name"] != nil {
            return floored && !IndoorMapParsing.isPrivate(tags)
        }
        return tags["level"] != nil && (tags["highway"] == "elevator" || (type == "way" && tags["highway"] == "steps"))
    }

    /// Terminals no longer in use that OpenStreetMap still maps gate by gate (Lima's, shut in June 2025):
    /// south, west, north, east. The built cells leave them out; a live Overpass answer doesn't. Keep in
    /// step with `CLOSED` and `is_closed` in Scripts/fetch_indoor_venues.py (`AirportIndoorTests` checks).
    static let closedTerminals: [[Double]] = [[-12.0275, -77.1100, -12.0205, -77.1065]]

    /// A gate, shop, room or terminal wholly inside a closed terminal. A bus stop there still runs.
    static func isInClosedTerminal(_ element: Element) -> Bool {
        guard let tags = element.tags, ["gate", "terminal"].contains(tags["aeroway"] ?? "") || tags["indoor"] != nil || tags["level"] != nil
        else { return false }
        let points = if let lat = element.lat, let lon = element.lon { [Point(lat: lat, lon: lon)] }
            else { element.geometry ?? (element.members ?? []).flatMap { $0.geometry ?? [] } }
        return !points.isEmpty && closedTerminals.contains { box in
            points.allSatisfy { (box[0]...box[2]).contains($0.lat) && (box[1]...box[3]).contains($0.lon) }
        }
    }

    /// A place in a terminal that nobody has mapped a floor for (`unflooredIn`), as a point however
    /// it was drawn. One given a floor since is an ordinary place again.
    private static func unflooredPlace(from element: Element) -> IndoorFeature? {
        guard let tags = element.tags, let terminal = tags[IndoorMapParsing.withinTerminalTag], !terminal.isEmpty,
              IndoorMapParsing.floors(from: tags).isEmpty, !IndoorMapParsing.isPrivate(tags),
              let name = tags["name"].flatMap({ $0.isEmpty ? nil : $0 }) ?? IndoorMapParsing.genericName(forAmenity: tags["amenity"])
        else { return nil }
        let points: [Point]
        if let lat = element.lat, let lon = element.lon {
            points = [Point(lat: lat, lon: lon)]
        } else {
            points = element.geometry ?? (element.members ?? []).filter { $0.role != "inner" }.flatMap { $0.geometry ?? [] }
        }
        guard !points.isEmpty else { return nil }
        let centre = CLLocationCoordinate2D(latitude: points.map(\.lat).reduce(0, +) / Double(points.count),
                                            longitude: points.map(\.lon).reduce(0, +) / Double(points.count))
        return IndoorFeature(id: element.type == "relation" ? element.id * 100 : element.id,
                             kind: tags["shop"] != nil ? .shop : .amenity, name: name, levels: [], coordinates: [centre],
                             isArea: false, subtype: tags["shop"] ?? tags["amenity"] ?? tags["tourism"], unflooredIn: terminal)
    }

    /// Terminal and station outlines are often multipolygon relations: big buildings get split
    /// into several ways, which have to be joined back into closed rings. Garages, and the odd
    /// shop or room mapped the same way, come through here too. Inner rings (courtyards) are
    /// not cut out: nothing drawn or labelled here falls inside one in the bundled airports.
    private static func footprints(from element: Element) -> [IndoorFeature] {
        guard let tags = element.tags, let kind = IndoorMapParsing.kind(for: tags, isClosed: true),
              ![.wall, .stairs, .gate].contains(kind) else { return [] }
        let isPlace = kind == .footprint
        let landside = kind == .landside ? IndoorMapParsing.landside(for: tags) : nil
        // A missing or blank role counts as outline too: Penn Station is a `site` relation whose
        // member ways all have role "".
        let outers = (element.members ?? []).filter { ["outer", ""].contains($0.role ?? "") }.compactMap(\.geometry)
        return stitch(outers).enumerated().map { index, ring in
            var outline = IndoorFeature(
                id: element.id * 100 + Int64(index),
                kind: kind,
                name: isPlace ? tags["name"] : IndoorMapParsing.placeName(for: tags),
                levels: isPlace ? [0] : (landside != nil ? [] : IndoorMapParsing.floors(from: tags)),
                coordinates: ring.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) },
                isArea: true,
                subtype: subtype(kind: kind, tags: tags),
                detail: IndoorMapParsing.transitDetail(for: tags),
                floorRefs: isPlace || landside != nil ? [:] : IndoorFloorNames.refs(from: tags))
            outline.isPublicBuilding = isPlace && IndoorMapParsing.isPublicBuilding(tags)
            outline.isSite = isPlace && IndoorMapParsing.isMallSite(tags)
            outline.nameIsRef = IndoorMapParsing.hasOnlyRef(tags)
            return outline
        }
    }

    /// A station mapped as its building ("TBIT, Terminals 3 & 4" on LAX's people mover) is an
    /// outline and a stop at once: the outline for the plan, a ground place for the label.
    private static func stationInside(_ feature: IndoorFeature, tags: [String: String]?) -> IndoorFeature? {
        guard feature.kind == .footprint, let tags, IndoorMapParsing.landside(for: tags) == .railStation,
              !IndoorMapParsing.isPrivate(tags), !IndoorMapParsing.isIndoorLandside(tags) else { return nil }
        return IndoorFeature(id: -feature.id, kind: .landside, name: IndoorMapParsing.placeName(for: tags), levels: [],
                             coordinates: feature.coordinates, isArea: true,
                             subtype: IndoorMapParsing.Landside.railStation.rawValue,
                             detail: IndoorMapParsing.transitDetail(for: tags))
    }

    /// Joins way segments end to end until each ring closes; segments that never close are dropped.
    static func stitch(_ segments: [[Point]]) -> [[Point]] {
        func same(_ a: Point, _ b: Point) -> Bool { a.lat == b.lat && a.lon == b.lon }
        var remaining = segments.filter { $0.count >= 2 }
        var rings: [[Point]] = []
        while var ring = remaining.first {
            remaining.removeFirst()
            var grew = true
            while !same(ring.first!, ring.last!) && grew {
                grew = false
                for (index, segment) in remaining.enumerated() {
                    if same(ring.last!, segment.first!) { ring += segment.dropFirst() }
                    else if same(ring.last!, segment.last!) { ring += segment.reversed().dropFirst() }
                    else { continue }
                    remaining.remove(at: index)
                    grew = true
                    break
                }
            }
            if ring.count >= 4 && same(ring.first!, ring.last!) { rings.append(ring) }
        }
        return rings
    }

    private static func feature(from element: Element) -> IndoorFeature? {
        if element.type == "node" { return Self.point(from: element) }
        guard element.type == "way", let tags = element.tags, let points = element.geometry, points.count >= 2 else { return nil }
        let first = points.first!, last = points.last!
        let closed = points.count >= 4 && first.lat == last.lat && first.lon == last.lon
        guard let kind = IndoorMapParsing.kind(for: tags, isClosed: closed) else { return nil }
        // Missing floor information stays unknown rather than inventing a ground floor.
        var feature = IndoorFeature(
            id: element.id,
            kind: kind,
            name: kind == .gate ? IndoorMapParsing.gateLabel(for: tags) : IndoorMapParsing.placeName(for: tags),
            levels: kind == .landside ? [] : IndoorMapParsing.floors(from: tags),
            coordinates: points.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) },
            isArea: closed && kind != .wall && kind != .stairs,
            subtype: Self.subtype(kind: kind, tags: tags)
        )
        feature.floorIsGuess = IndoorMapParsing.gateFloorIsGuess(tags, at: feature.centroid)
        if !feature.levels.isEmpty { feature.floorRefs = IndoorFloorNames.refs(from: tags) }
        feature.detail = IndoorMapParsing.transitDetail(for: tags)
        feature.isPublicBuilding = kind == .footprint && IndoorMapParsing.isPublicBuilding(tags)
        feature.isSite = kind == .footprint && IndoorMapParsing.isMallSite(tags)
        feature.nameIsRef = IndoorMapParsing.hasOnlyRef(tags)
        return feature
    }

    private static func subtype(kind: IndoorFeature.Kind, tags: [String: String]) -> String? {
        // Which kind of building: an airport terminal, or a station / transport hall (whose
        // outline mustn't count as "inside the terminal" for a train stop).
        if kind == .footprint {
            if tags["aeroway"] == "terminal" { return "terminal" }
            return tags["shop"] == "mall" || IndoorMapParsing.isHall(tags) ? "mall" : "station"
        }
        if kind == .landside || IndoorMapParsing.isIndoorLandside(tags) { return IndoorMapParsing.landside(for: tags)?.rawValue }
        if tags["aeroway"] == "jet_bridge" { return "jet_bridge" }
        if let service = IndoorMapParsing.airportService(tags) { return service }
        if tags["highway"] == "elevator" { return "elevator" }
        // Only the electronics repair kiosks the bundle imports carry a craft subtype.
        return tags["shop"] ?? tags["amenity"] ?? tags["room"]
            ?? (tags["craft"] == "electronics_repair" ? "electronics_repair" : nil)
    }

    /// Shops, cafés and gates are usually mapped as single points rather than outlines.
    private static func point(from element: Element) -> IndoorFeature? {
        guard let tags = element.tags, let lat = element.lat, let lon = element.lon else { return nil }
        let kind: IndoorFeature.Kind
        if tags["aeroway"] == "gate" { kind = .gate }
        else if IndoorMapParsing.airportService(tags) != nil { kind = .amenity }
        else if (IndoorMapParsing.isPrivatePlace(tags) && tags["indoor"] == nil) || tags["shop"] == "mall" { return nil }
        else if tags["shop"] != nil { kind = .shop }
        else if tags["craft"] == "electronics_repair", tags["indoor"] == "yes",
                tags["name"] != nil, !IndoorMapParsing.isPrivate(tags) { kind = .shop }
        else if let amenity = tags["amenity"], IndoorMapParsing.noiseAmenities.contains(amenity) { return nil }
        else if IndoorMapParsing.landside(for: tags) != nil, tags["indoor"] == nil {
            guard !IndoorMapParsing.isPrivate(tags) else { return nil }
            kind = IndoorMapParsing.isIndoorLandside(tags) ? .amenity : .landside
        }
        else if tags["amenity"] != nil || tags["highway"] == "elevator" { kind = .amenity }
        else { return nil }
        let levels = kind == .landside ? [] : IndoorMapParsing.floors(from: tags)
        // Gates with no floor stay for the directory and the plan's gate tags; a shop with no
        // floor could be on any of them, so it's left to Apple's places.
        guard !levels.isEmpty || kind == .gate || kind == .landside || IndoorMapParsing.airportService(tags) != nil else { return nil }
        let name = kind == .gate ? IndoorMapParsing.gateLabel(for: tags) : IndoorMapParsing.placeName(for: tags)
        return IndoorFeature(
            id: element.id,
            kind: kind,
            name: name,
            levels: levels,
            coordinates: [CLLocationCoordinate2D(latitude: lat, longitude: lon)],
            isArea: false,
            subtype: subtype(kind: kind, tags: tags),
            floorIsGuess: IndoorMapParsing.gateFloorIsGuess(tags, at: CLLocationCoordinate2D(latitude: lat, longitude: lon)),
            detail: IndoorMapParsing.transitDetail(for: tags),
            floorRefs: levels.isEmpty ? [:] : IndoorFloorNames.refs(from: tags)
        )
    }
}

/// A place inside a venue, as a dot or a named badge on the floor plan.
struct IndoorPOI: Identifiable, Sendable {
    enum Category: String, CaseIterable, Sendable {
        // Directory order: what people browse an airport for first, then getting in and out.
        case gate, food, shop, lounge, attraction, checkIn, security, baggage, restroom, info
        case transit, ground, parking, service, other

        var title: String {
            switch self {
            case .food: "Food & Drink"
            case .shop: "Shops"
            case .lounge: "Lounges"
            case .attraction: "Rides & Attractions"
            case .checkIn: "Check-in"
            case .security: "Security"
            case .baggage: "Baggage Claim"
            case .restroom: "Restrooms"
            case .transit: "Trains & Transit"
            case .ground: "Taxis, Pick-up & Rental Cars"
            case .parking: "Parking"
            case .gate: "Gates"
            case .info: "Information"
            case .service: "Services"
            case .other: "Other"
            }
        }

        /// One such place, on its card. Nil where a name says it better.
        var singular: String? {
            switch self {
            case .food: "Restaurant"
            case .shop: "Shop"
            case .lounge: "Airport Lounge"
            case .attraction: "Attraction"
            case .gate: "Gate"
            case .parking: "Parking"
            case .transit: "Transit"
            case .service: "Service"
            case .checkIn, .security, .baggage, .restroom, .ground, .info, .other: nil
            }
        }
    }

    let id: String
    let name: String
    let category: Category
    /// Nil when the source didn't say which floor (Apple's place data has no floor field).
    let level: Double?
    var coordinate: CLLocationCoordinate2D
    var additionalLevels: [Double] = []
    /// Apple's raw category or OSM's `shop`/`amenity` value — picks the icon (shirt, cocktail…).
    var hint: String? = nil
    /// The floor the place's own address states ("Level 2"), counted from 1. See `StatedFloor`.
    var statedFloor: Int? = nil
    /// The street number and unit in an Apple listing's address, for telling one store listed twice from two.
    var address: ListedAddress? = nil
    /// A shorter name for the map where the full one repeats what's around it: "Pick-Up B" beside
    /// Terminal 4 for "Terminal 4 Pick-Up B". The directory keeps `name`.
    var label: String? = nil

    var mapLabel: String { label ?? name }
    /// True when nothing said which floor this is on and it was put on the venue's main floor
    /// so it isn't left off the plan (`IndoorViewModel.FloorSource.mainFloor` in a venue with
    /// more than one floor). The directory then states no floor, and picking it doesn't switch.
    var floorIsGuess = false
    /// True when the category is the mall-tenant default (`.shop` for a bare named room, or
    /// `.service` for a hall's lab or office): a twin's real category (Apple's "Restaurant") is kept over it.
    var categoryIsGuess = false
    /// The terminal it's in at an airport, as signs name it ("Terminal 4"): the directory's second line.
    var terminal: String? = nil
    /// What a station or stop is on ("AirTrain JFK", "M60 SBS, Q70 SBS").
    var detail: String? = nil
    /// The terminals a way in or out is named for: "Terminal C Bus Stop", or both of JFK's
    /// "Terminals 5 6". It isn't in them (`terminal`), but belongs under each.
    var serves: [String] = []
    /// What its building's signs call its floors, where that isn't the number ("3A" for 3.5).
    var floorNames: [Double: String] = [:]
    /// The mapped place an Apple listing was matched to (`IndoorViewModel.mappedTwin`), so the
    /// airport's directory leaves out that one and not another of the same name, and a tap on its outline opens the
    /// listing wherever Apple pins it (`IndoorPlanLayers.seated`).
    var mappedID: String? = nil

    /// A cash machine, as OpenStreetMap or Apple says it (Apple's word is kept when the two are
    /// merged). A bank's own ("Chase ATM") counts too: a machine in the building, not a branch.
    private var isATM: Bool { hint == "atm" || hint == MKPointOfInterestCategory.atm.rawValue }

    /// Part of the building rather than a business (`SearchResult.isFacility`).
    var isFacility: Bool {
        // Whatever category a mapped twin gave it.
        if isATM { return true }
        return switch category {
        case .gate, .checkIn, .security, .baggage, .restroom, .info: true
        case .service: ["elevator", "dog_toilet"].contains(hint ?? "")
        case .transit, .ground, .parking, .food, .shop, .lounge, .attraction, .other: false
        }
    }

    func isListed(under name: String) -> Bool { terminal == name || serves.contains(name) }

    /// Whether the directory's search finds this place: every word of the query in its name, its
    /// kind ("coffee", "restroom", "lounge") or its category. "gate b22" finds the gate labelled
    /// "B22"; "coffee" finds a café whose name doesn't say so. At an airport a terminal narrows it:
    /// "coffee terminal 4" and "coffee t4" find only Terminal 4's.
    func matches(query: String) -> Bool {
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return true }
        if matches(words: words) { return true }
        return ([terminal].compactMap { $0 } + serves).compactMap(IndoorViewModel.terminalDesignation).contains { own in
            var rest = words
            if let index = rest.firstIndex(of: "terminal"), index + 1 < rest.count, rest[index + 1] == own {
                rest.removeSubrange(index...(index + 1))
            } else if let index = rest.firstIndex(of: "t" + own) {
                rest.remove(at: index)
            } else {
                return false
            }
            return rest.isEmpty || matches(words: rest)
        }
    }

    private func matches(words: [String]) -> Bool {
        let kind = (hint ?? "").replacingOccurrences(of: "MKPOICategory", with: "")
            .replacingOccurrences(of: "_", with: " ").lowercased()
        let synonyms: [String: String] = ["bus station": "bus stop", "rail station": "train airtrain", "atm": "cash",
                                          "bureau de change": "currency money", "cafe": "coffee", "fast food": "food", "restaurant": "food",
                                          "toilets": "restroom bathroom", "restroom": "bathroom toilet"]
        let haystack = [name, mapLabel, category.title, category == .gate ? "gate" : "", kind, synonyms[kind] ?? "", detail ?? ""]
            .joined(separator: " ").lowercased()
        return words.allSatisfy { haystack.contains($0) }
    }

    var floors: [Double] { Array(Set(additionalLevels + (level.map { [$0] } ?? []))).sorted() }

    /// Named food, shops and stations get an icon and a label; the rest are dots, as in Apple Maps.
    var isProminent: Bool {
        ([.food, .shop, .lounge, .attraction, .transit, .security, .baggage, .checkIn, .ground, .parking].contains(category)
            || (category == .service && categoryIsGuess))
            && !Self.genericNames.contains(name.lowercased())
    }

    static let genericNames: Set<String> = ["escalator", "stairs", "elevator", "restroom", "check-in desk"]

    /// Apple's category for a place, falling back to its name for the many indoor places
    /// (escalators, check-in desks) that come back without one.
    /// `isAirport` turns on the traveller categories (parking, rental cars, security, lounges):
    /// on a street or in a mall a parking garage stays a grey service dot and "Social Security
    /// Administration" isn't a checkpoint.
    static func category(appleRawCategory raw: String?, name: String, isAirport: Bool = false) -> Category {
        let raw = raw?.replacingOccurrences(of: "MKPOICategory", with: "") ?? ""
        switch raw {
        case "Restaurant", "Cafe", "Bakery", "Brewery", "FoodMarket", "Winery", "Distillery", "Nightlife":
            return .food
        case "Store", "Beauty", "Pharmacy":
            return .shop
        // What people come to a park, a pier or a district for: rides, shows, museums.
        case "AmusementPark", "Aquarium", "Zoo", "Museum", "Theater", "MovieTheater", "MusicVenue",
             "Planetarium", "Fairground", "GoKart", "MiniGolf", "Bowling", "Skating", "RockClimbing",
             "Landmark", "Castle", "Fortress", "NationalMonument", "Stadium", "ConventionCenter":
            return .attraction
        case "Restroom":
            return .restroom
        case "PublicTransport", "AirportTerminal", "Airport", "Airport Gate":
            return .transit
        case "Parking":
            return isAirport ? .parking : .service
        case "CarRental", "Taxi":
            return isAirport ? .ground : .service
        case "InformationBooth":
            return .info
        case "":
            break
        default:
            return .service
        }
        let lower = name.lowercased()
        if lower.contains("restroom") || lower.contains("bathroom") { return .restroom }
        if lower.hasPrefix("gate ") { return .gate }
        if lower.contains("information") { return .info }
        return (isAirport ? airportService(named: name) : nil) ?? .service
    }

    /// Security, baggage claim, check-in and lounges are rarely tagged as such in OpenStreetMap;
    /// mappers name the room instead ("TSA Checkpoint 2", "Baggage Claim 5", "Delta Sky Club").
    static func airportService(named name: String) -> Category? {
        let lower = name.lowercased()
        func has(_ words: String...) -> Bool { words.contains { lower.contains($0) } }
        if has("baggage claim", "baggage carousel", "bag claim", "baggage reclaim") { return .baggage }
        if has("security", "checkpoint", "tsa ", "tsa-", "screening") || lower == "tsa" { return .security }
        if has("check-in", "check in", "checkin", "ticketing", "ticket counter") { return .checkIn }
        if has("lounge", "sky club", "admirals club", "united club", "centurion", "clubhouse", "polaris") { return .lounge }
        return nil
    }

    static func category(osmKind kind: IndoorFeature.Kind, subtype: String?, name: String? = nil,
                         isAirport: Bool = false) -> Category {
        switch kind {
        case .gate: return .gate
        case .shop: return .shop
        default: break
        }
        // Outside, or a rental desk or station on a mapped floor inside.
        switch IndoorMapParsing.Landside(rawValue: subtype ?? "") {
        case .garage, .parking: return .parking
        case .railStation, .busStation: return .transit
        case .carRental, .taxi, .pickup: return isAirport || kind == .landside ? .ground : .service
        case nil: break
        }
        let named = isAirport ? name.flatMap(airportService(named:)) : nil
        switch subtype {
        case "lounge": return .lounge
        case "restaurant", "cafe", "fast_food", "bar", "pub", "food_court", "ice_cream", "biergarten":
            // "Air France Lounge" is tagged a restaurant at JFK; it's a lounge to a traveller.
            return named == .lounge ? .lounge : .food
        case "toilets", "toilet", "bathroom": return .restroom
        case "information": return .info
        case "security_check": return .security
        case "check-in_counter", "check_in": return .checkIn
        case "baggage_claim", "baggage_reclaim": return .baggage
        default: return named ?? .service
        }
    }
}
