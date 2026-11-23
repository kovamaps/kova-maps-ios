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

        /// The name's colour: the disc's, lifted towards white on a dark map and taken darker on
        /// a light one so it reads against the halo, as Standard colours its own place names.
        func textRGB(dark: Bool) -> (red: Double, green: Double, blue: Double) {
            let c = rgb
            return dark
                ? (c.red + (1 - c.red) * 0.25, c.green + (1 - c.green) * 0.25, c.blue + (1 - c.blue) * 0.25)
                : (c.red * 0.68, c.green * 0.68, c.blue * 0.68)
        }

        /// `textRGB` as a `#rrggbb` string, the form a feature property can carry to the layer.
        func textHex(dark: Bool) -> String {
            let c = textRGB(dark: dark)
            func byte(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
            return String(format: "#%02x%02x%02x", byte(c.red), byte(c.green), byte(c.blue))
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

    /// Nil for what isn't a storefront, or what the map already draws its own way: transit stops
    /// (our transit layers), parks and beaches (the base map's green and its own names), restrooms,
    /// mailboxes, parking and ATMs (a speckle at street level that Apple also leaves for search).
    static func look(forHint hint: String?, name: String) -> Look? {
        let key = "\(hint ?? "")|\(name)" as NSString
        if let known = lookCache.object(forKey: key) { return known.look }
        let found = workOutLook(forHint: hint, name: name)
        lookCache.setObject(LookBox(found), forKey: key)
        return found
    }

    /// Whether a place's look has already been worked out (and so costs nothing to ask again).
    static func isLookCached(forHint hint: String?, name: String) -> Bool {
        lookCache.object(forKey: "\(hint ?? "")|\(name)" as NSString) != nil
    }

    private final class LookBox {
        let look: Look?
        init(_ look: Look?) { self.look = look }
    }

    /// Every place's look is asked for at every settle: worked out once per category and name.
    /// NSCache is thread-safe; Swift just cannot see that.
    nonisolated(unsafe) private static let lookCache: NSCache<NSString, LookBox> = {
        let cache = NSCache<NSString, LookBox>()
        cache.countLimit = 20_000
        return cache
    }()

    private static func workOutLook(forHint hint: String?, name: String) -> Look? {
        let raw = (hint ?? "").replacingOccurrences(of: "MKPOICategory", with: "")
        switch raw {
        case "Restaurant": return Look(family: .food, symbol: "fork.knife", rank: 1)
        case "Cafe": return Look(family: .food, symbol: "cup.and.saucer.fill", rank: 1)
        case "Bakery": return Look(family: .food, symbol: "birthday.cake.fill", rank: 2)
        case "Brewery", "Winery", "Distillery", "Nightlife": return Look(family: .drink, symbol: "wineglass.fill", rank: 2)
        case "FoodMarket": return Look(family: .grocery, symbol: "cart.fill", rank: 0)
        case "Store":
            let kind = storeKind(name)
            return Look(family: kind.family, symbol: kind.symbol, rank: 1)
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
            // No category from Apple, or one not listed: still a named place on the street,
            // drawn plain and last.
            return Look(family: .service, symbol: genericSymbol, rank: 3)
        }
    }

    /// What a store's name can say it sells, and the glyph for it. Whole words and brand
    /// phrases only, so "Petite Boutique" isn't a pet shop and "Booking Office" isn't a bookshop.
    private static let storeCues: [(symbol: String, family: Family, terms: [String])] = [
        ("cart.fill", .grocery, ["grocery", "groceries", "grocer", "grocers", "supermarket", "supermarkets", "bodega",
                       "trader joes", "whole foods", "key food", "c town", "ctown", "fairway market", "aldi", "food bazaar",
                       "foodtown", "stop and shop", "western beef", "met foods"]),
        ("cross.case.fill", .health, ["pharmacy", "pharmacies", "pharmacie", "cvs", "walgreens", "duane reade", "rite aid", "chemist"]),
        ("wineglass.fill", .drink, ["wine", "wines", "liquor", "liquors", "spirits", "beer and wine"]),
        ("book.fill", .shopping, ["book", "books", "bookstore", "bookshop", "bookseller", "booksellers", "comics"]),
        ("hammer.fill", .shopping, ["hardware", "home depot", "lowes", "ace hardware", "true value"]),
        ("camera.macro", .shopping, ["flower", "flowers", "florist", "florists", "floral"]),
        ("iphone", .shopping, ["phone", "phones", "wireless", "verizon", "t mobile", "at and t", "apple store", "best buy",
                    "electronics", "cellular"]),
        ("diamond.fill", .shopping, ["jewelry", "jewellery", "jeweler", "jewelers", "jeweller", "jewellers"]),
        ("shoe.fill", .shopping, ["shoe", "shoes", "sneaker", "sneakers", "foot locker", "footwear"]),
        ("teddybear.fill", .shopping, ["toy", "toys", "lego", "toys r us"]),
        ("pawprint.fill", .shopping, ["pet", "pets", "petco", "petsmart", "pet supply", "pet supplies"]),
        ("bicycle", .shopping, ["bike", "bikes", "bicycle", "bicycles", "cyclery", "bike shop"]),
        ("eyeglasses", .shopping, ["optical", "optician", "opticians", "optometrist", "optometry", "eyewear", "eyeglasses"]),
        ("tshirt.fill", .shopping, ["clothing", "clothes", "apparel", "fashion", "fashions", "boutique", "uniqlo", "zara",
                         "h and m", "urban outfitters", "outfitters", "thrift"]),
        // Brand names that are also ordinary words ("Gap") are left out: "The Gap Gift Shop".
    ]

    /// Words that make a store a deli or a food shop whatever else its name says. "Market" isn't
    /// one ("Market Street Gifts").
    private static let weakGroceryCues = ["deli", "delis", "foods"]

    /// The store glyph from what the name says it sells, as Apple Maps varies its shopping bag:
    /// the one thing it clearly says; the plain bag when it says nothing, or two things at once.
    /// The colour goes with the glyph, so a CVS filed as a store is as red as the pharmacy next door.
    static func storeKind(_ name: String) -> (symbol: String, family: Family) {
        let text = " " + normalized(name) + " "
        func has(_ term: String) -> Bool { text.contains(" \(term) ") }
        let said = storeCues.filter { $0.terms.contains(where: has) }
        // A pharmacy is a pharmacy, whatever else it sells ("Fresh Foods Pharmacy").
        if let pharmacy = said.first(where: { $0.symbol == "cross.case.fill" }) { return (pharmacy.symbol, pharmacy.family) }
        // "Flower Deli", "Diamond Deli": a deli named after something else is still a deli.
        if ["deli", "delis"].contains(where: has) { return ("cart.fill", .grocery) }
        if Set(said.map(\.symbol)).count == 1, let only = said.first { return (only.symbol, only.family) }
        // "Foods" only when nothing clearer is said ("Natural Foods Pet Supply" sells pet food).
        if said.isEmpty, weakGroceryCues.contains(where: has) { return ("cart.fill", .grocery) }
        return ("bag.fill", .shopping)
    }

    static func storeSymbol(_ name: String) -> String { storeKind(name).symbol }

    /// A place label the base map drew: its name, where, and Standard's icon for it (`maki`),
    /// which says what kind of place it is.
    struct BaseLabel: Sendable {
        let name: String
        let coordinate: CLLocationCoordinate2D
        var category: String?
        /// From Standard's landmark icons rather than its POIs.
        var isLandmark = false

        init(name: String, coordinate: CLLocationCoordinate2D, category: String? = nil, isLandmark: Bool = false) {
            self.name = name
            self.coordinate = coordinate
            self.category = category
            self.isLandmark = isLandmark
        }
    }

    /// One read of the base map: its labels, and whether the landmark icons were read too (the
    /// POIs always are, or the read failed).
    struct BaseRead: Sendable, ExpressibleByArrayLiteral {
        var labels: [BaseLabel]
        var landmarksRead = true

        init(labels: [BaseLabel], landmarksRead: Bool = true) {
            self.labels = labels
            self.landmarksRead = landmarksRead
        }

        init(arrayLiteral labels: BaseLabel...) { self.init(labels: labels) }
    }

    /// Apple categories Standard may name as a landmark icon instead of a POI.
    static func isLandmarkLike(hint: String?) -> Bool {
        let raw = (hint ?? "").replacingOccurrences(of: "MKPOICategory", with: "")
        return ["Landmark", "NationalMonument", "Castle", "Fortress", "Museum", "Library", "Stadium", "ConventionCenter",
                "University", "Planetarium", "Aquarium", "Theater", "MusicVenue"].contains(raw)
    }

    /// The family an Apple place counts as when matching: its look's, except the plain pin for a
    /// category Apple didn't give or we don't list, which says nothing about what it is.
    static func matchFamily(forHint hint: String?, name: String) -> Family? {
        guard let look = look(forHint: hint, name: name), look.symbol != genericSymbol else { return nil }
        return look.family
    }

    /// Whether Apple filed the place only as a "Store": then its family is a guess from its name
    /// (or plain shopping), never a category Apple gave, and may not be how Standard files it.
    static func isAppleStore(hint: String?) -> Bool {
        (hint ?? "").replacingOccurrences(of: "MKPOICategory", with: "") == "Store"
    }

    /// Exactly the same name this close is one business even when an Apple Store's family (a
    /// guess from its name) disagrees with Standard's ("Bakery Pharmacy", a Store to Apple, a bakery to Standard).
    static let exactNameCueRadius = 15.0

    /// The glyph of a place whose kind isn't known.
    static let genericSymbol = "mappin"

    /// The family a Standard place icon (`maki`) belongs to, where it says.
    static func family(forMaki maki: String?) -> Family? {
        guard let maki = maki?.lowercased(), !maki.isEmpty else { return nil }
        let key = maki.hasPrefix("restaurant") ? "restaurant" : maki
        switch key {
        case "restaurant", "fast-food", "cafe", "bakery", "ice-cream", "confectionery": return .food
        case "bar", "beer", "wine", "nightclub", "alcohol-shop": return .drink
        case "grocery", "convenience", "supermarket", "farm": return .grocery
        case "shop", "clothing-store", "shoe", "jewelry-store", "mobile-phone", "hardware", "florist", "furniture",
             "garden-centre", "bicycle", "gift", "optician", "watch", "toy", "music-store",
             "bookstore", "books", "stationery", "electronics", "laptop", "art-gallery-shop", "department-store":
            return .shopping
        case "pharmacy", "hospital", "doctor", "dentist", "veterinary": return .health
        case "bank": return .money
        case "fuel", "charging-station", "car-rental", "car": return .fuel
        case "lodging": return .lodging
        case "cinema", "theatre", "music", "museum", "art-gallery", "attraction", "stadium", "monument", "castle",
             "zoo", "aquarium", "amusement-park", "bowling-alley", "casino": return .entertainment
        case "fitness-centre", "swimming", "golf", "pitch", "tennis", "basketball", "baseball", "soccer",
             "american-football": return .fitness
        case "hairdresser", "beauty-salon", "beauty": return .beauty
        case "school", "college", "library": return .education
        case "post", "police", "fire-station", "town-hall", "embassy": return .civic
        case "laundry", "dry-cleaning", "car-repair": return .service
        case "campsite", "park", "garden": return .outdoors
        default: return nil
        }
    }

    /// Kinds of place one business can be filed under on the two maps (a deli is a shop to one
    /// and a restaurant to the other; CVS a store and a pharmacy).
    private static let kin: [Set<Family>] = [
        [.food, .drink, .grocery], [.shopping, .grocery, .health], [.drink, .shopping], [.beauty, .service, .health],
        // A cosmetics shop, a chocolatier, a dry cleaner: filed as a shop on one map.
        [.shopping, .beauty], [.shopping, .food], [.shopping, .service],
        [.entertainment, .education, .civic], [.fitness, .entertainment, .outdoors], [.fuel, .service],
    ]

    /// Whether two families can be one business: the same, or kin. Nil when either is unknown.
    static func compatible(_ a: Family?, _ b: Family?) -> Bool? {
        guard let a, let b else { return nil }
        return a == b || kin.contains { $0.contains(a) && $0.contains(b) }
    }

    /// Narrower kin for a name only spelled out further on one map, where the name alone says
    /// less: a shop is kin to a restaurant, salon or service only when the names match outright.
    /// ("Lucien" the restaurant isn't "Lucien Pellat Finet" the clothes shop next door.)
    private static let spelledOutKin: [Set<Family>] = [
        [.food, .drink, .grocery], [.shopping, .grocery, .health], [.drink, .shopping], [.beauty, .service, .health],
        [.entertainment, .education, .civic], [.fitness, .entertainment, .outdoors], [.fuel, .service],
    ]

    static func compatibleWhenSpelledOut(_ a: Family?, _ b: Family?) -> Bool? {
        guard let a, let b else { return nil }
        return a == b || spelledOutKin.contains { $0.contains(a) && $0.contains(b) }
    }

    /// The ground on screen when the base map's labels were read: the four corners of the map
    /// view, in order round it, so a turned or tilted map is held by the ground it showed and
    /// not a north-up box. With it, how the map was drawn then, which decides whether the read
    /// still speaks for the map now (`speaks(for:)`).
    struct Coverage: Equatable, Sendable {
        struct Corner: Equatable, Sendable {
            let latitude: Double
            let longitude: Double
        }

        let corners: [Corner]
        /// All the ground the labels were read over (the whole view; `corners` is the part of it
        /// that vouches for fill-ins).
        let viewed: [Corner]
        /// The camera's distance when read: Standard names more places the closer in it's drawn.
        let distance: Double
        /// Which way the map faced: labels are laid out on the screen, so turning it changes
        /// which ones fit.
        let bearing: Double
        /// How far the map was tilted: tilting thins the labels towards the top of the screen.
        let pitch: Double
        /// Which place labels the style was drawing (mode, density).
        let style: String
        /// The map's zoom when read, for keeping fill-ins to the zoom band they were chosen for.
        let zoom: Double
        /// The zoom the street search stops at on this map (its 450 m): fill-ins never show
        /// further out than that, even mid-pinch.
        let reachZoom: Double
        /// Whether Standard's landmark icons were read as well as its POIs.
        var landmarksRead = true
        /// When the read was sent (system uptime, which a clock change can't move), so one sent
        /// before street places were last turned off is known for what it is. Not part of what
        /// makes two reads the same read.
        var readAt = TimeInterval.greatestFiniteMagnitude

        /// The same read: same ground, drawn the same way, whenever it was sent.
        static func == (a: Coverage, b: Coverage) -> Bool {
            a.corners == b.corners && a.viewed == b.viewed && a.distance == b.distance && a.bearing == b.bearing
                && a.pitch == b.pitch && a.style == b.style && a.zoom == b.zoom && a.reachZoom == b.reachZoom
                && a.landmarksRead == b.landmarksRead
        }

        init(corners: [CLLocationCoordinate2D], viewed: [CLLocationCoordinate2D]? = nil, distance: Double,
             bearing: Double = 0, pitch: Double = 0, zoom: Double = 17, reachZoom: Double = 0, style: String,
             landmarksRead: Bool = true, readAt: TimeInterval = .greatestFiniteMagnitude) {
            self.reachZoom = reachZoom
            self.landmarksRead = landmarksRead
            self.readAt = readAt
            self.corners = corners.map { Corner(latitude: $0.latitude, longitude: $0.longitude) }
            self.viewed = (viewed ?? corners).map { Corner(latitude: $0.latitude, longitude: $0.longitude) }
            self.distance = distance
            self.bearing = bearing
            self.pitch = pitch
            self.zoom = zoom
            self.style = style
            let reference = corners.first?.longitude
            points = self.corners.map { (x: Self.unwrap($0.longitude, round: reference), y: $0.latitude) }
            viewedPoints = self.viewed.map { (x: Self.unwrap($0.longitude, round: reference), y: $0.latitude) }
        }

        /// A quarter of a zoom level either way.
        static let distanceReach = pow(2, 0.25)
        static let bearingReach = 30.0
        static let pitchReach = 10.0

        /// Whether what this read saw still holds for a map drawn like `now`: the same style,
        /// within a quarter zoom level, 30° of turn and 10° of tilt. Closer in Standard names places it drops
        /// further out, and further out it names fewer, so only a read drawn nearly the same way
        /// says what's named and where it was looked at.
        func speaks(for now: Coverage) -> Bool {
            guard style == now.style, distance > 0, now.distance > 0 else { return false }
            let ratio = distance / now.distance
            let turn = abs((bearing - now.bearing + 540).truncatingRemainder(dividingBy: 360) - 180)
            return ratio <= Self.distanceReach * 1.000_001 && ratio >= 1 / (Self.distanceReach * 1.000_001)
                && turn <= Self.bearingReach && abs(pitch - now.pitch) <= Self.pitchReach
        }

        /// Longitudes taken round the first corner, so a view across the antimeridian holds.
        private func unwrap(_ longitude: Double) -> Double { Self.unwrap(longitude, round: corners.first?.longitude) }

        private static func unwrap(_ longitude: Double, round reference: Double?) -> Double {
            guard let reference else { return longitude }
            let delta = longitude - reference
            return reference + delta - 360 * (delta / 360).rounded()
        }

        /// `corners` and `viewed` unwrapped, worked out once: every place is tested against them
        /// at each settle. Not part of what makes two reads the same read (they follow from the corners).
        private let points: [(x: Double, y: Double)]
        private let viewedPoints: [(x: Double, y: Double)]

        func contains(_ c: CLLocationCoordinate2D) -> Bool {
            Self.convex(points, contains: (x: unwrap(c.longitude), y: c.latitude))
        }

        /// Whether the labels were read over this spot at all.
        func viewed(_ c: CLLocationCoordinate2D) -> Bool {
            Self.convex(viewedPoints, contains: (x: unwrap(c.longitude), y: c.latitude))
        }

        /// Whether this ground and a north-up box meet at all: a corner of either inside the
        /// other, or two edges crossing.
        func meets(south: Double, west: Double, north: Double, east: Double) -> Bool {
            let mine = points
            guard mine.count >= 3 else { return false }
            let left = unwrap(west), right = unwrap(east)
            let box: [(x: Double, y: Double)] = [(x: left, y: north), (x: right, y: north), (x: right, y: south), (x: left, y: south)]
            if box.contains(where: { Self.convex(mine, contains: $0) }) { return true }
            if mine.contains(where: { Self.convex(box, contains: $0) }) { return true }
            for i in mine.indices {
                for j in box.indices where Self.cross(mine[i], mine[(i + 1) % mine.count], box[j], box[(j + 1) % box.count]) {
                    return true
                }
            }
            return false
        }

        private static func side(_ a: (x: Double, y: Double), _ b: (x: Double, y: Double), _ p: (x: Double, y: Double)) -> Double {
            (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
        }

        /// Twice the polygon's area (shoelace), in square degrees.
        private static func doubledArea(_ polygon: [(x: Double, y: Double)]) -> Double {
            abs(polygon.indices.reduce(0.0) { sum, i in
                let a = polygon[i], b = polygon[(i + 1) % polygon.count]
                return sum + a.x * b.y - b.x * a.y
            })
        }

        /// Inside a convex polygon. One with next to no area (corners clamped to one point or a
        /// line) holds nothing, rather than everything.
        private static func convex(_ polygon: [(x: Double, y: Double)], contains p: (x: Double, y: Double)) -> Bool {
            guard polygon.count >= 3, doubledArea(polygon) > 2e-10 else { return false }
            var sign = 0.0
            for index in polygon.indices {
                let turn = side(polygon[index], polygon[(index + 1) % polygon.count], p)
                if turn == 0 { continue }
                if sign == 0 { sign = turn } else if (turn > 0) != (sign > 0) { return false }
            }
            return sign != 0
        }

        /// Whether segments ab and cd cross.
        private static func cross(_ a: (x: Double, y: Double), _ b: (x: Double, y: Double),
                                  _ c: (x: Double, y: Double), _ d: (x: Double, y: Double)) -> Bool {
            let d1 = side(c, d, a), d2 = side(c, d, b), d3 = side(a, b, c), d4 = side(a, b, d)
            return ((d1 > 0) != (d2 > 0)) && ((d3 > 0) != (d4 > 0)) && d1 != 0 && d2 != 0 && d3 != 0 && d4 != 0
        }
    }

    /// Words a name carries on one map and not the other without being another business:
    /// "Starbucks" and "Starbucks Coffee", "Chase" and "Chase Bank".
    static let qualifiers: Set<String> = [
        "coffee", "cafe", "restaurant", "bar", "grill", "kitchen", "bakery", "pizzeria", "deli", "market",
        "pharmacy", "store", "shop", "bank", "hotel", "inc", "llc", "co", "company", "nyc", "ny",
    ]

    /// What kind of place a qualifier says the business is (none for "Inc", "NYC"…). "Union Bar"
    /// is a bar: it isn't the café "Union" across the street.
    static func family(forQualifier word: String) -> Family? {
        switch word {
        case "coffee", "cafe", "restaurant", "grill", "kitchen", "bakery", "pizzeria": .food
        case "bar": .drink
        case "deli", "market": .grocery
        case "pharmacy": .health
        case "bank": .money
        case "hotel": .lodging
        case "store", "shop": .shopping
        default: nil
        }
    }

    /// Whether the qualifiers one name adds to the other agree with what the plain-named place
    /// is (when that is known): "Chase Bank" and the bank "Chase", yes; "Union Bar" and the café
    /// "Union", no.
    static func qualifiersAgree(_ a: String, _ b: String, plainFamily: Family?) -> Bool {
        guard let plainFamily else { return true }
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        let said = long.dropFirst(short.count).split(separator: " ").compactMap { family(forQualifier: String($0)) }
        guard !said.isEmpty else { return true }
        // A shop on one map can be a bakery or a café on the other ("Levain", "Levain Bakery").
        return said.contains { $0 == plainFamily || (plainFamily == .shopping && [.grocery, .food].contains($0))
            || ($0 == .shopping && plainFamily == .grocery) }
    }

    /// Whether two normalised names are one business: the same words, or one is the other with
    /// only `qualifiers` added ("TD", "TD Bank"). "Joes Pizza" and "Joes Pizza and Pasta" are two.
    static func sameBusiness(_ a: String, _ b: String) -> Bool {
        if a == b { return !a.isEmpty }
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard short.count >= 2, long.hasPrefix(short + " ") else { return false }
        return long.dropFirst(short.count + 1).split(separator: " ").allSatisfy { qualifiers.contains(String($0)) }
    }

    /// First words too common to start a name that `spellsOut` another ("Golden", "New").
    static let commonFirstWords: Set<String> = [
        "new", "east", "west", "north", "south", "grand", "royal", "golden", "china", "little", "big", "first",
        "best", "super", "city", "great", "happy", "lucky", "brooklyn", "manhattan", "queens", "bronx", "york",
        "park", "main", "union", "metro", "american", "national", "united",
    ]

    /// One name spelled out further on the other map: the shorter one's words begin the longer,
    /// and its first word is distinctive ("Chipotle", "Chipotle Mexican Grill"). Two names that
    /// part after a shared start ("Marlow & Sons", "Marlow & Daughters"), or where one adds
    /// "& …" ("Joe's Pizza & Pasta"), are two businesses.
    static func spellsOut(_ a: String, _ b: String) -> Bool {
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        let first = short.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        guard first.count >= 4, !commonFirstWords.contains(first) else { return false }
        if long == short { return true }
        guard long.hasPrefix(short + " ") else { return false }
        return long.dropFirst(short.count + 1).split(separator: " ").first != "and"
    }

    /// How close a label and a place with the same name (or one with qualifiers) must be to be
    /// one shop. Apple's and Mapbox's pins for one shop usually sit within 10–40 m; past 50 m a
    /// same-named pin is as likely the chain's next branch (whose own label Standard may not
    /// draw), so it's kept.
    static let matchRadius = 50.0

    /// How close a label and a place must be to pair on a name spelled out (`spellsOut`).
    static let spelledOutRadius = 35.0

    /// One key per label per spot (to about 11 m), so the same label read twice counts once.
    static func labelKey(_ label: BaseLabel) -> String? {
        let name = normalized(label.name)
        guard !name.isEmpty else { return nil }
        let lat = Int((label.coordinate.latitude * 10_000).rounded()), lon = Int((label.coordinate.longitude * 10_000).rounded())
        return "\(name)|\(lat)|\(lon)"
    }

    /// The street search's places that the base map isn't already naming, and that have a look
    /// at all. A label within `radius` with the same name is the same place; so is one that adds only `qualifiers` and
    /// isn't plainly another kind of place; and one within `spelledOutRadius` whose name the
    /// other spells out, if both maps file it as the same kind of place (`spelledOutKin`). Each label stands for
    /// one place at most, matched tier by tier (exact names, then qualifiers, then spelled out)
    /// so that as many as possible are paired within each tier, nearest first: one Starbucks on
    /// the map doesn't hide the next branch across the plaza, nor leave a second label without
    /// its shop.
    static func fillIns(_ places: [IndoorPOI], baseMap: [BaseLabel], radius: Double = matchRadius) -> [IndoorPOI] {
        let candidates = places.filter { look(forHint: $0.hint, name: $0.name) != nil && !normalized($0.name).isEmpty }
        guard !baseMap.isEmpty else { return candidates }
        let keys = candidates.map { normalized($0.name) }
        let locations = candidates.map { CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
        // A match shares its first word, so only those are compared.
        func firstWord(_ key: String) -> Substring { key.split(separator: " ", maxSplits: 1).first ?? "" }
        var byFirstWord: [Substring: [Int]] = [:]
        for (index, key) in keys.enumerated() { byFirstWord[firstWord(key), default: []].append(index) }

        let families = candidates.map { matchFamily(forHint: $0.hint, name: $0.name) }
        let nameCued = candidates.map { isAppleStore(hint: $0.hint) }
        struct Pair { let label: Int; let place: Int; let tier: Int; let distance: Double }
        var pairs: [Pair] = []
        var seen = Set<String>()
        for (index, label) in baseMap.enumerated() {
            guard let id = labelKey(label), seen.insert(id).inserted else { continue }
            let key = normalized(label.name)
            let kind = family(forMaki: label.category)
            let there = CLLocation(latitude: label.coordinate.latitude, longitude: label.coordinate.longitude)
            for place in byFirstWord[firstWord(key)] ?? [] {
                let distance = locations[place].distance(from: there)
                let fits = compatible(families[place], kind)
                let tier: Int
                if keys[place] == key, distance <= radius,
                   fits != false || (nameCued[place] && distance <= exactNameCueRadius) { tier = 0 }
                else if sameBusiness(keys[place], key), distance <= radius, fits != false,
                        qualifiersAgree(keys[place], key,
                                        plainFamily: keys[place].count <= key.count ? families[place] : kind) { tier = 1 }
                else if spellsOut(keys[place], key), distance <= spelledOutRadius,
                        compatibleWhenSpelledOut(families[place], kind) == true,
                        qualifiersAgree(keys[place], key,
                                        plainFamily: keys[place].count <= key.count ? families[place] : kind) { tier = 2 }
                else { continue }
                pairs.append(Pair(label: index, place: place, tier: tier, distance: distance))
            }
        }
        // Tier by tier: as many pairs as possible, and of those the set with the least total
        // distance between pins. A pair made in a better tier is never undone by a worse one.
        var labelOf: [Int: Int] = [:]          // place → label
        var pairedLabels = Set<Int>()
        for tier in 0...2 {
            let edges = pairs.filter { $0.tier == tier && !pairedLabels.contains($0.label) && labelOf[$0.place] == nil }
                .map { (left: $0.label, right: $0.place, cost: $0.distance) }
            for (label, place) in cheapestMostPairs(edges) {
                labelOf[place] = label
                pairedLabels.insert(label)
            }
        }
        let named = Set(labelOf.keys)
        return candidates.indices.filter { !named.contains($0) }.map { candidates[$0] }
    }

    /// The most pairs a set of left–right edges allows, and of those the cheapest in total
    /// (successive shortest paths on a unit-capacity flow). Left → right. Small inputs only: a
    /// street's same-name pins.
    static func cheapestMostPairs(_ edges: [(left: Int, right: Int, cost: Double)]) -> [Int: Int] {
        guard !edges.isEmpty else { return [:] }
        // Almost every label meets one place only: solve each connected group on its own, and a
        // lone edge without the flow at all, so a dense block costs next to nothing.
        var parent: [Int: Int] = [:]                  // lefts as l, rights as ~r
        func root(_ x: Int) -> Int {
            var x = x
            while let p = parent[x], p != x { parent[x] = parent[p] ?? p; x = p }
            return x
        }
        for edge in edges {
            let a = root(edge.left), b = root(~edge.right)
            parent[a] = a; parent[b] = b
            if a != b { parent[a] = b }
        }
        var groups: [Int: [(left: Int, right: Int, cost: Double)]] = [:]
        for edge in edges { groups[root(edge.left), default: []].append(edge) }
        var result: [Int: Int] = [:]
        for group in groups.values {
            if group.count == 1 { result[group[0].left] = group[0].right; continue }
            result.merge(flowPairs(group)) { a, _ in a }
        }
        return result
    }

    /// `cheapestMostPairs` for one connected group.
    private static func flowPairs(_ edges: [(left: Int, right: Int, cost: Double)]) -> [Int: Int] {
        let lefts = Set(edges.map { $0.left }).sorted(), rights = Set(edges.map { $0.right }).sorted()
        var leftNode: [Int: Int] = [:], rightNode: [Int: Int] = [:]
        for (i, l) in lefts.enumerated() { leftNode[l] = 1 + i }
        for (i, r) in rights.enumerated() { rightNode[r] = 1 + lefts.count + i }
        let sink = 1 + lefts.count + rights.count, count = sink + 1
        var to: [Int] = [], capacity: [Int] = [], cost: [Double] = []
        var outgoing = [[Int]](repeating: [], count: count)
        func add(_ u: Int, _ v: Int, _ c: Double) {
            outgoing[u].append(to.count); to.append(v); capacity.append(1); cost.append(c)
            outgoing[v].append(to.count); to.append(u); capacity.append(0); cost.append(-c)
        }
        for l in lefts { add(0, leftNode[l]!, 0) }
        for r in rights { add(rightNode[r]!, sink, 0) }
        let ordered = edges.sorted { a, b in
            if a.cost != b.cost { return a.cost < b.cost }
            return a.left != b.left ? a.left < b.left : a.right < b.right
        }
        for edge in ordered { add(leftNode[edge.left]!, rightNode[edge.right]!, edge.cost) }
        while true {
            var distance = [Double](repeating: .infinity, count: count)
            var via = [Int](repeating: -1, count: count)
            distance[0] = 0
            for _ in 0..<count {
                var changed = false
                for u in 0..<count where distance[u] < .infinity {
                    for e in outgoing[u] where capacity[e] > 0 && distance[u] + cost[e] < distance[to[e]] - 1e-9 {
                        distance[to[e]] = distance[u] + cost[e]
                        via[to[e]] = e
                        changed = true
                    }
                }
                if !changed { break }
            }
            guard distance[sink] < .infinity else { break }
            var node = sink
            while node != 0 {
                let e = via[node]
                capacity[e] -= 1
                capacity[e ^ 1] += 1
                node = to[e ^ 1]
            }
        }
        var result: [Int: Int] = [:]
        for l in lefts {
            for e in outgoing[leftNode[l]!] where e % 2 == 0 && capacity[e] == 0 {
                result[l] = rights[to[e] - 1 - lefts.count]
            }
        }
        return result
    }

    /// Lowercased, accents and punctuation gone, apostrophes closed up ("Joe's" is "joes", as
    /// one map or the other often spells it), "&" read as "and", a leading "the" dropped: "The
    /// Bean & Leaf Café" and "bean and leaf cafe" are one name.
    static func normalized(_ name: String) -> String {
        if let known = normalizedCache.object(forKey: name as NSString) { return known as String }
        let result = normalizing(name)
        normalizedCache.setObject(result as NSString, forKey: name as NSString)
        return result
    }

    /// Names are normalised at every settle for every place on the block: worked out once each.
    /// NSCache is thread-safe; Swift just cannot see that.
    nonisolated(unsafe) private static let normalizedCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 20_000
        return cache
    }()

    private static func normalizing(_ name: String) -> String {
        var text = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
        for apostrophe in ["'", "\u{2019}", "\u{2018}", "`", "\u{02BC}"] { text = text.replacingOccurrences(of: apostrophe, with: "") }
        text = text.replacingOccurrences(of: "&", with: " and ")
        let kept = text.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        var words: [String] = []
        // Dotted initials run together, as the other map often writes them: "T.J. Maxx" is
        // "tj maxx", "A.P.C." is "apc". ("H&M" stays "h and m": the "and" breaks the run.)
        var joining = false
        for word in String(kept).split(separator: " ").map(String.init) {
            let initial = word.count == 1 && word.first?.isLetter == true
            if initial, joining, let last = words.last {
                words[words.count - 1] = last + word
            } else {
                words.append(word)
            }
            joining = initial
        }
        if words.first == "the", words.count > 1 { words.removeFirst() }
        return words.joined(separator: " ")
    }
}
