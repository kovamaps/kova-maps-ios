import CoreLocation
import Foundation

/// How a storefront found by Apple's place search is drawn among the base map's own labels:
/// which places earn a label at all, the glyph and colour of its disc, and which go first when
/// labels compete for room. Keyed on Apple's raw category (`MKPOICategoryCafe`), which the street
/// search keeps in `IndoorPOI.hint`.
///
/// The colours follow the families Apple Maps and Google Maps both use, so the map reads the
/// same way: orange food, gold shopping, red health, blue travel and fuel, purple hotels,
/// pink entertainment, teal fitness, green money, grey everything else.
enum StreetPlaceStyle {
    enum Family: String, CaseIterable, Sendable {
        case food, drink, shopping, grocery, health, money, fuel, lodging, entertainment, fitness, beauty,
             education, civic, service, outdoors

        /// The disc colour as RGB, shared by light and dark maps (the white glyph reads on both).
        var rgb: (red: Double, green: Double, blue: Double) {
            switch self {
            case .food: (0.96, 0.52, 0.18)
            case .drink: (0.93, 0.42, 0.20)
            case .shopping: (0.93, 0.68, 0.10)
            case .grocery: (0.90, 0.60, 0.08)
            case .health: (0.91, 0.30, 0.33)
            case .money: (0.27, 0.62, 0.40)
            case .fuel: (0.20, 0.50, 0.90)
            case .lodging: (0.56, 0.38, 0.86)
            case .entertainment: (0.88, 0.33, 0.62)
            case .fitness: (0.15, 0.64, 0.70)
            case .beauty: (0.84, 0.40, 0.72)
            case .education: (0.60, 0.46, 0.33)
            case .civic: (0.45, 0.52, 0.62)
            case .service: (0.50, 0.53, 0.58)
            case .outdoors: (0.30, 0.65, 0.35)
            }
        }

        /// The name's colour, as Standard tints its own place names: the family colour lifted
        /// toward white on a dark map, taken down toward black on a light one, so it reads
        /// against the halo. A CSS `rgb()` string for the symbol layer.
        func textColor(isDark: Bool) -> String {
            let colour = rgb
            func channel(_ value: Double) -> Int {
                let lifted: Double = value + (1 - value) * 0.35
                let lowered: Double = value * 0.62
                let mixed: Double = isDark ? lifted : lowered
                return Int((mixed * 255).rounded())
            }
            let red = channel(colour.red)
            let green = channel(colour.green)
            let blue = channel(colour.blue)
            return "rgb(\(red), \(green), \(blue))"
        }
    }

    struct Look: Equatable, Sendable {
        let family: Family
        /// An SF Symbol, drawn white on the family's disc.
        let symbol: String
        /// Lower names are placed first where labels would collide: the big anchors (a hotel, a
        /// supermarket, a cinema) before a nail salon.
        let rank: Int

        /// The map image the symbol layer draws: one per glyph and colour.
        var imageID: String { "kova-place-\(family.rawValue)-\(symbol)" }
    }

    /// Nil for what isn't a storefront, or what the map already draws its own way: places with no
    /// or an unknown category (offices, agencies, events), transit stops
    /// (our transit layers), parks and beaches (the base map's green and its own names), restrooms,
    /// mailboxes, parking and ATMs (a speckle at street level that Apple also leaves for search).
    static func look(forHint hint: String?, name: String) -> Look? {
        let raw = (hint ?? "").replacingOccurrences(of: "MKPOICategory", with: "")
        let lower = name.lowercased()
        switch raw {
        case "Restaurant": return Look(family: .food, symbol: "fork.knife", rank: 1)
        case "Cafe": return Look(family: .food, symbol: "cup.and.saucer.fill", rank: 1)
        case "Bakery": return Look(family: .food, symbol: "birthday.cake.fill", rank: 2)
        case "Brewery", "Winery", "Distillery", "Nightlife": return Look(family: .drink, symbol: "wineglass.fill", rank: 2)
        case "FoodMarket": return Look(family: .grocery, symbol: "cart.fill", rank: 0)
        case "Store": return Look(family: .shopping, symbol: storeSymbol(lower), rank: 1)
        case "Pharmacy": return Look(family: .health, symbol: "cross.case.fill", rank: 0)
        case "Hospital": return Look(family: .health, symbol: "cross.fill", rank: 0)
        case "AnimalService": return Look(family: .service, symbol: "pawprint.fill", rank: 2)
        case "Bank": return Look(family: .money, symbol: "dollarsign", rank: 1)
        case "GasStation": return Look(family: .fuel, symbol: "fuelpump.fill", rank: 0)
        case "EVCharger": return Look(family: .fuel, symbol: "bolt.car.fill", rank: 2)
        case "CarRental": return Look(family: .fuel, symbol: "car.fill", rank: 2)
        case "AutomotiveRepair": return Look(family: .service, symbol: "wrench.and.screwdriver.fill", rank: 2)
        case "Hotel": return Look(family: .lodging, symbol: "bed.double.fill", rank: 0)
        case "MovieTheater": return Look(family: .entertainment, symbol: "film.fill", rank: 0)
        case "Theater", "MusicVenue": return Look(family: .entertainment, symbol: "theatermasks.fill", rank: 0)
        case "Museum", "Planetarium", "Aquarium", "Zoo", "Castle", "Fortress", "Landmark", "NationalMonument":
            return Look(family: .entertainment, symbol: "building.columns.fill", rank: 0)
        case "Stadium", "ConventionCenter", "AmusementPark", "Fairground":
            return Look(family: .entertainment, symbol: "star.fill", rank: 0)
        case "Bowling", "GoKart", "MiniGolf", "RockClimbing", "Skating", "SkatePark":
            return Look(family: .entertainment, symbol: "figure.play", rank: 2)
        case "FitnessCenter", "Swimming", "Tennis", "Basketball", "Baseball", "Soccer", "Volleyball", "Golf":
            return Look(family: .fitness, symbol: "figure.run", rank: 2)
        case "Beauty": return Look(family: .beauty, symbol: "scissors", rank: 2)
        case "Spa": return Look(family: .beauty, symbol: "leaf.fill", rank: 2)
        case "Laundry": return Look(family: .service, symbol: "washer.fill", rank: 3)
        case "School", "University": return Look(family: .education, symbol: "graduationcap.fill", rank: 1)
        case "Library": return Look(family: .education, symbol: "books.vertical.fill", rank: 1)
        case "PostOffice": return Look(family: .civic, symbol: "envelope.fill", rank: 1)
        case "Police": return Look(family: .civic, symbol: "shield.fill", rank: 1)
        case "FireStation": return Look(family: .civic, symbol: "flame.fill", rank: 2)
        case "Campground", "RVPark", "Marina": return Look(family: .outdoors, symbol: "tent.fill", rank: 2)
        case "PublicTransport", "Airport", "Restroom", "Mailbox", "Parking", "ATM",
             "Park", "NationalPark", "Beach", "Hiking", "Fishing", "Kayaking", "Skiing", "Surfing":
            return nil
        default:
            // No category, or one not listed above. On a street that is mostly offices,
            // agencies, people and one-off events ("Brooklyn Pride Festival", "VIVIV Marketing"),
            // not something you can walk into, and Mapbox already names the real exceptions.
            return nil
        }
    }

    /// The store glyph from what the name says it sells, as Apple Maps varies its shopping bag.
    /// Whole words only: "Carpet One" sells no pets and "Fireplace Shop" is not an Ace.
    private static func storeSymbol(_ name: String) -> String {
        let words = " " + normalized(name) + " "
        func has(_ phrases: String...) -> Bool { phrases.contains { words.contains(" \($0) ") } }
        if has("deli", "grocery", "groceries", "market", "bodega", "supermarket", "foods", "trader joes",
               "key food", "c town", "ctown", "associated", "fairway", "aldi", "food bazaar") { return "cart.fill" }
        if has("pharmacy", "cvs", "walgreens", "duane reade", "rite aid", "chemist") { return "cross.case.fill" }
        if has("wine", "wines", "liquor", "liquors", "spirits") { return "wineglass.fill" }
        if has("book", "books", "bookstore", "bookshop") { return "book.fill" }
        if has("hardware", "home depot", "lowes", "ace hardware") { return "hammer.fill" }
        if has("flower", "flowers", "florist", "garden") { return "camera.macro" }
        if has("phone", "phones", "wireless", "verizon", "t mobile", "at and t", "apple store", "best buy",
               "electronics") { return "iphone" }
        if has("jewelry", "jewelers", "jeweler", "jewellery", "gold", "diamond", "diamonds") { return "diamond.fill" }
        if has("shoe", "shoes", "sneaker", "sneakers", "foot locker") { return "shoe.fill" }
        if has("toy", "toys", "lego") { return "teddybear.fill" }
        if has("pet", "pets", "petco", "petsmart") { return "pawprint.fill" }
        if has("bike", "bikes", "bicycle", "bicycles", "cycle", "cycles", "cycling") { return "bicycle" }
        if has("optical", "optician", "opticians", "eyewear", "glasses") { return "eyeglasses" }
        if has("clothing", "apparel", "fashion", "boutique", "uniqlo", "zara", "gap", "h and m", "outfitters") {
            return "tshirt.fill"
        }
        return "bag.fill"
    }

    /// A place label the base map is drawing (or drew a moment ago), its name normalized once.
    struct BasePlace: Sendable {
        let name: String
        let coordinate: CLLocationCoordinate2D
        var key: String = ""
        let normalizedName: String

        init(name: String, coordinate: CLLocationCoordinate2D, key: String = "") {
            self.name = name
            self.coordinate = coordinate
            self.key = key
            normalizedName = StreetPlaceStyle.normalized(name)
        }
    }

    /// How far a fill-in keeps from any base label: about a disc and a half on screen. From the
    /// street search's furthest (450 m camera, zoom ~17) that is 20 m; close in, where a block
    /// fills the screen, it shrinks toward 6 m so two shops side by side can both be named.
    static func clearance(cameraDistance: Double) -> Double {
        min(20, max(6, 20 * cameraDistance / StreetPlacesViewModel.maxCameraDistance))
    }

    /// The street search's places that the base map isn't already naming, and that have a look
    /// at all. Apple's and Mapbox's pins for one shop can sit 10–60 m apart, so:
    /// - the same name within `radius` is the same place (a chain's next branch is further on);
    /// - one name running on from the other ("CVS" / "CVS Pharmacy", "Joe's Pizza" / "Joe's
    ///   Pizza Broadway") is the same place only within `prefixRadius`, as that also catches a
    ///   different shop that happens to share a first word;
    /// - anything within `clearance` of any base label is dropped: the two would collide, and
    ///   the base map's goes first.
    /// Only base labels in the grid cells around each place are compared, so a street's worth of
    /// remembered labels costs no more than a block's.
    static func fillIns(_ places: [IndoorPOI], baseMap: [BasePlace],
                        radius: Double = 90, prefixRadius: Double = 40, clearance: Double = 20) -> [IndoorPOI] {
        guard let reference = places.first?.coordinate ?? baseMap.first?.coordinate else { return [] }
        let grid = MetricGrid(latitude: reference.latitude, cellMetres: 30)
        let reach = Int((max(radius, prefixRadius, clearance) / grid.cellMetres).rounded(.up)) + 1
        var cells: [MetricGrid.Cell: [BasePlace]] = [:]
        for base in baseMap { cells[grid.cell(base.coordinate), default: []].append(base) }
        return places.filter { poi in
            guard look(forHint: poi.hint, name: poi.name) != nil else { return false }
            let key = normalized(poi.name)
            guard !key.isEmpty else { return false }
            let near = grid.cells(around: grid.cell(poi.coordinate), reach: reach).flatMap { cells[$0] ?? [] }
            return !near.contains { base in
                let metres = distance(poi.coordinate, base.coordinate)
                if metres <= clearance { return true }
                if metres <= radius, base.normalizedName == key { return true }
                if metres <= prefixRadius, !base.normalizedName.isEmpty,
                   base.normalizedName.hasPrefix(key + " ") || key.hasPrefix(base.normalizedName + " ") { return true }
                return false
            }
        }
    }

    /// Square cells of `cellMetres` a side near `latitude`: the longitude step widens with the
    /// latitude, so the cells stay square from the equator to Oslo.
    struct MetricGrid {
        struct Cell: Hashable {
            let row: Int
            let column: Int
        }

        let cellMetres: Double
        private let latitudeStep: Double
        private let longitudeStep: Double

        init(latitude: Double, cellMetres: Double) {
            self.cellMetres = cellMetres
            latitudeStep = cellMetres / 111_195
            longitudeStep = latitudeStep / max(0.05, cos(latitude * .pi / 180))
        }

        func cell(_ coordinate: CLLocationCoordinate2D) -> Cell {
            Cell(row: Int((coordinate.latitude / latitudeStep).rounded(.down)),
                 column: Int((coordinate.longitude / longitudeStep).rounded(.down)))
        }

        func cells(around cell: Cell, reach: Int) -> [Cell] {
            (-reach...reach).flatMap { dr in (-reach...reach).map { dc in Cell(row: cell.row + dr, column: cell.column + dc) } }
        }
    }

    /// Metres between two points a street apart; flat-earth is exact enough and much cheaper
    /// than `CLLocation` for every place against every label.
    static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let metresPerDegree = 111_195.0
        let dLat = (a.latitude - b.latitude) * metresPerDegree
        let dLon = (a.longitude - b.longitude) * metresPerDegree * cos((a.latitude + b.latitude) / 2 * .pi / 180)
        return (dLat * dLat + dLon * dLon).squareRoot()
    }

    /// Lowercased, accents gone, apostrophes and full stops dropped, other punctuation a space,
    /// "&" read as "and", a leading "the" dropped: "The Bean & Leaf Café", "bean and leaf cafe";
    /// "McDonald's", "McDonalds".
    static func normalized(_ name: String) -> String {
        var text = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
        text = text.replacingOccurrences(of: "&", with: " and ")
        text.removeAll { $0 == "'" || $0 == "\u{2019}" || $0 == "\u{2018}" || $0 == "." }
        let kept = text.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        var words = String(kept).split(separator: " ").map(String.init)
        if words.first == "the", words.count > 1 { words.removeFirst() }
        return words.joined(separator: " ")
    }
}
