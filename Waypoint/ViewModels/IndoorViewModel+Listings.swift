import CoreLocation
import Foundation

/// Where Apple's listings in a shopping center go when their pins are wrong. Apple pins a listing it has no exact
/// spot for at the center's street address, which is one store's front door or another's roof.
extension IndoorViewModel {
    /// Listings pinned at an address and not at a store: another name stands on the very same spot, or the pin is on
    /// a differently named store's outline. By index.
    nonisolated static func addressPins(of places: [IndoorPOI], stores: [IndoorFeature]) -> Set<Int> {
        func spot(_ place: IndoorPOI) -> String {
            String(format: "%.5f,%.5f", place.coordinate.latitude, place.coordinate.longitude)
        }
        let bySpot = Dictionary(grouping: places.indices) { spot(places[$0]) }
        return Set(places.indices.filter { index in
            let place = places[index]
            if bySpot[spot(place), default: []].contains(where: { !sameName(places[$0].name, place.name) }) { return true }
            return stores.contains { store in
                store.isArea && (store.kind == .shop || store.kind == .amenity || store.kind == .room)
                    && store.name.map { !sameName($0, place.name) } ?? false && contains(store.coordinates, place.coordinate)
            }
        })
    }

    /// The listings to leave out because Apple has one store twice: Magnolia Shopping Center's Starbucks is listed at
    /// its own address, in the Ralphs, and 19 m away at the liquor store's (#228). Only where every place is on one
    /// floor, within `twinListingReach`, and OpenStreetMap doesn't map two. Two branches are kept when each one's
    /// street number is also that of another place beside it, or when they give different units or floors. The one kept is the
    /// one whose street number the places beside it share. By index.
    nonisolated static func repeatedListings(in places: [IndoorPOI], mappedByName: [String: [IndoorPOI]]) -> Set<Int> {
        func number(_ index: Int) -> String? { places[index].address?.number }
        // How many other names beside it have this street number. The liquor store's is 130 m from the pin that has it.
        func company(_ index: Int) -> Int {
            guard let own = number(index) else { return 0 }
            return places.indices.count {
                number($0) == own && !sameName(places[$0].name, places[index].name)
                    && metres(from: places[$0].coordinate, to: places[index].coordinate) < neighbourReach
            }
        }
        var dropped = Set<Int>()
        for (key, group) in Dictionary(grouping: places.indices, by: { nameKey(places[$0].name) })
        where !key.isEmpty && group.count > 1 && mappedByName[key, default: []].count < 2 {
            // Best address first; then by id, so the answer doesn't turn on which search came back first.
            let ranked = group.filter { [.food, .shop].contains(places[$0].category) }
                .sorted { (company($0), places[$1].id) > (company($1), places[$0].id) }
            var kept: [Int] = []
            for index in ranked {
                let isRepeat = kept.contains { other in
                    guard metres(from: places[index].coordinate, to: places[other].coordinate) < twinListingReach else { return false }
                    if let a = places[index].address?.unit, let b = places[other].address?.unit, a != b { return false }
                    // OpenStreetMap having one floor here doesn't mean the building does.
                    if let a = places[index].statedFloor, let b = places[other].statedFloor, !StatedFloor.canAgree(a, b) { return false }
                    if number(index) != number(other), company(index) > 0, company(other) > 0 { return false }
                    return true
                }
                if isRepeat { dropped.insert(index) } else { kept.append(index) }
            }
        }
        return dropped
    }

    /// How far a listing's pin may be from the mapped store it names a little differently (`looseTwins`), in metres:
    /// Apple pins the storefront, OpenStreetMap the middle of the unit behind it.
    nonisolated static let looseReach = 40.0

    /// The mapped stores that listings stand for under a slightly different name (#235): "Paik's Noodle" is mapped as
    /// "Paik's Noodle Hong Kong Banjeom", "CAO Bakery & Cafe" as "CAO" (`isLooselySame`). Asked only of listings and
    /// mapped places that have no match of their own name, within `looseReach`, of one kind, on no conflicting floor.
    /// Each mapped store is one listing's, the nearest. By the listing's index.
    ///
    /// `covered`: listings to leave out, because the map has their parts on their own ("3 Rivers Restaurant And Lounge" is
    /// mapped as "3 Rivers Restaurant" and "3 Rivers Lounge"), or because the listing is the center itself.
    nonisolated static func looseTwins(of places: [IndoorPOI], matched: [IndoorPOI?], among mapped: [IndoorPOI],
                                       venueNames: [String], numbering: FloorNumbering = .unknown) -> (twins: [Int: IndoorPOI], covered: Set<Int>) {
        let taken = Set(matched.compactMap { $0?.id }), listed = Set(places.map { nameKey($0.name) })
        // A mapped store that Apple lists by its very name elsewhere is that one.
        let free = mapped.filter { [.food, .shop].contains($0.category) && !taken.contains($0.id) && !listed.contains(nameKey($0.name)) }
        let others = Set((places + mapped).map { nameKey($0.name) })
        var twins: [Int: IndoorPOI] = [:], covered = Set<Int>()
        var pairs: [(index: Int, twin: IndoorPOI, unlikely: Int, distance: Double)] = []
        for index in places.indices where matched[index] == nil {
            let place = places[index]
            // Apple lists a shopping center among its own stores. A venue that is one store (Jungle Jim's) has it mapped too.
            if venueNames.contains(where: { sameName($0, place.name) }), places.count > 1, [.shop, .service, .other].contains(place.category) {
                covered.insert(index)
                continue
            }
            guard [.food, .shop].contains(place.category) else { continue }
            let name = withoutVenue(place.name, venueNames: venueNames)
            let near = free.compactMap { store -> (store: IndoorPOI, distance: Double)? in
                let distance = metres(from: store.coordinate, to: place.coordinate)
                guard distance < looseReach, isOneKind(place, store), isLooselySame(name, store.name, others: others) else { return nil }
                guard numbering.allows(store.floors, stated: place.statedFloor) else { return nil }
                return (store, distance)
            }
            if near.count > 1, Set(near.map { nameKey($0.store.name) }).count > 1 {
                let words = Set(nameWords(name))
                if near.allSatisfy({ words.isSuperset(of: nameWords($0.store.name)) }) { covered.insert(index); continue }
            }
            pairs += near.map { (index, $0.store, numbering.prefers($0.store.floors, stated: place.statedFloor) ? 0 : 1, $0.distance) }
        }
        var used = Set<String>()
        for pair in pairs.sorted(by: { ($0.unlikely, $0.distance, places[$0.index].id, $0.twin.id) < ($1.unlikely, $1.distance, places[$1.index].id, $1.twin.id) })
        where twins[pair.index] == nil && used.insert(pair.twin.id).inserted {
            twins[pair.index] = pair.twin
        }
        return (twins, covered)
    }

    /// Food or a shop, both of them. A grocery or a bakery is food to Apple and a shop to OpenStreetMap.
    nonisolated private static func isOneKind(_ place: IndoorPOI, _ store: IndoorPOI) -> Bool {
        if place.category == store.category { return true }
        let apple: Set<String> = ["MKPOICategoryFoodMarket", "MKPOICategoryBakery"]
        let mapped: Set<String> = ["supermarket", "grocery", "convenience", "deli", "bakery", "pastry", "confectionery", "greengrocer", "butcher", "frozen_food"]
        return apple.contains(place.hint ?? "") && mapped.contains(store.hint ?? "")
    }

    /// "Wyndham Grand - 3 Rivers Restaurant And Lounge" in the Wyndham Grand is the "3 Rivers Restaurant And Lounge".
    nonisolated private static func withoutVenue(_ name: String, venueNames: [String]) -> String {
        guard let dash = name.range(of: " - ") else { return name }
        let front = nameKey(String(name[..<dash.lowerBound])), rest = String(name[dash.upperBound...])
        return front.count >= 4 && !nameKey(rest).isEmpty && venueNames.contains { nameKey($0).hasPrefix(front) } ? rest : name
    }

    /// A name's words, for comparing: "Papa John's" is papa, johns.
    nonisolated private static func nameWords(_ name: String) -> [String] {
        name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
            .filter { !["'", "’", "‘", "`", "."].contains($0) }
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { !["and", "the", "at", "of", "inc", "llc"].contains($0) }
    }

    /// Words that say what sort of place it is and nothing about which one.
    nonisolated private static let kindWords: Set<String> = [
        "restaurant", "restaurants", "ristorante", "lounge", "bar", "grill", "grille", "cafe", "coffee", "bakery", "pizza", "pizzeria",
        "kitchen", "eatery", "bistro", "diner", "cuisine", "noodle", "noodles", "bbq", "sushi", "market", "supermarket", "grocery", "store",
        "stores", "shop", "shoppe", "shops", "boutique"
    ]
    /// Words that make another business of it: a store's own counter or department, or a sister brand next door.
    nonisolated private static let separateWords: Set<String> = [
        "grooming", "pharmacy", "optical", "vision", "hearing", "photo", "garden", "tire", "tires", "auto", "gas", "fuel", "clinic", "minuteclinic",
        "vet", "veterinary", "hospital", "bank", "atm", "salon", "spa", "nails", "pickup", "delivery", "returns", "rental", "service", "services",
        "repair", "kids", "baby", "babies", "men", "mens", "women", "womens", "home", "pets", "outlet", "factory", "express", "warehouse", "rack",
        "pink", "liquor", "liquors", "wine", "spirits", "jewelry", "beauty", "mobile", "portrait", "studio", "travel", "money", "geek", "center", "north",
        "south", "east", "west", "upstairs", "downstairs",
        // Sister brands and a brand's own lines (#249): Ann Taylor LOFT, Saks Fifth Avenue OFF 5TH, Pottery Barn Teen.
        "loft", "off", "outlets", "clearance", "aerie", "offline", "underwear", "child", "children", "childrens", "kid", "teen", "teens",
        "junior", "juniors", "boys", "girl", "girls", "toddler", "infant", "petite", "petites"
    ]

    /// Whether two names are one business's, told apart by a few words: one begins with all of the other. The words it adds
    /// say only what sort of place it is ("Papa Johns Pizza"), or follow at least two shared ones that name it
    /// ("Paik's Noodle Hong Kong Banjeom"). Never where they name a department or a sister store ("Petco Grooming",
    /// "Gap Kids"). An owner's name in front is one's too ("Pam's Hallmark Shoppe"), unless `others`, the names of the
    /// other places here, has it as a store: "Macy's Sunglass Hut" is a counter.
    nonisolated static func isLooselySame(_ a: String, _ b: String, others: Set<String> = []) -> Bool {
        let one = nameWords(a), two = nameWords(b)
        var (long, longName, short) = one.count >= two.count ? (one, a, two) : (two, b, one)
        guard !short.isEmpty, !short.allSatisfy({ kindWords.contains($0) }) else { return false }
        if long[0] != short[0], long.count > short.count,
           longName.range(of: #"^\p{L}+['’]s\s"#, options: .regularExpression) != nil, !others.contains(long[0]) {
            long.removeFirst()
        }
        let extras: [String]
        if long.starts(with: short) {
            extras = Array(long.dropFirst(short.count))
        } else {
            // "3 Rivers Lounge" and "3 Rivers Restaurant And Lounge": the kinds are listed in another order.
            let core = short.filter { !kindWords.contains($0) }
            guard Set(short).isSubset(of: long), core == long.filter({ !kindWords.contains($0) }), long.starts(with: core) else { return false }
            extras = long.filter { !short.contains($0) }
        }
        guard Set(extras).isDisjoint(with: separateWords) else { return false }
        return extras.allSatisfy { kindWords.contains($0) } || (short.count >= 2 && short.joined().count >= 8)
    }

    /// How near two listings of one name are to be one store (`repeatedListings`), in metres.
    nonisolated static let twinListingReach = 25.0
    /// How near another place has to be for its street number to back a listing's (`repeatedListings`), in metres.
    nonisolated private static let neighbourReach = 50.0

    /// Stores with room for other businesses inside.
    nonisolated private static let bigStores: Set<String> = ["supermarket", "department_store", "wholesale", "general", "variety_store"]
    /// Big stores by name, for an outline whose tags don't say it is one (`isCounter`).
    nonisolated private static let departmentStores = [
        "Macy's", "Bloomingdale's", "Nordstrom", "Dillard's", "JCPenney", "Kohl's", "Belk", "Von Maur", "Boscov's", "Saks Fifth Avenue",
        "Neiman Marcus", "Bergdorf Goodman", "Hudson's Bay", "La Maison Simons", "Target", "Walmart", "Costco", "IKEA", "John Lewis",
        "Marks & Spencer", "Selfridges", "Harrods", "El Corte Inglés", "Galeries Lafayette", "Printemps", "Liverpool", "El Palacio de Hierro"
    ]
    /// Shops that have branches inside another store, beside the cafés, banks and the like that any big one may have.
    nonisolated private static let branchHosts: [String: [String]] = [
        "Ulta Beauty": ["Target"], "CVS Pharmacy": ["Target"], "CVS": ["Target"], "Sephora": ["Kohl's", "JCPenney"]
    ]

    /// Listings that may be a branch inside the store they're pinned on: the Starbucks in a Target is not the one
    /// across the car park, even when that is the only one OpenStreetMap has. A plain shop's isn't: Seabrook
    /// Commons' Yankee Candle on the Walmart is an address pin (#218). By index.
    nonisolated static func branchesInside(of places: [IndoorPOI], stores: [IndoorFeature]) -> Set<Int> {
        let hosts = stores.filter { $0.isArea && $0.kind == .shop && $0.name != nil }
        return Set(places.indices.filter { index in
            hosts.contains { isBranch(places[index], in: $0) && contains($0.coordinates, places[index].coordinate) }
        })
    }

    /// Whether a place is of a kind that has branches inside that store: a café in any big one, CVS in Target.
    nonisolated private static func isBranch(_ place: IndoorPOI, in host: IndoorFeature) -> Bool {
        guard let name = host.name, !sameName(name, place.name) else { return false }
        return (place.category != .shop && bigStores.contains(host.subtype ?? ""))
            || branchHosts.contains { sameName($0.key, place.name) && $0.value.contains { sameName($0, name) } }
    }

    /// Whether a place pinned in a store's outline is a counter in that store, and not the store that has replaced it (#255):
    /// the café in a department store, Lancôme in Macy's. A department store is often mapped as a bare room, or as a shop of
    /// no kind, so those go by their names (`departmentStores`).
    nonisolated static func isCounter(_ place: IndoorPOI, in host: IndoorFeature) -> Bool {
        guard let name = host.name, !sameName(name, place.name) else { return false }
        return isBranch(place, in: host)
            || (place.category != .shop && departmentStores.contains { sameName($0, name) })
            || counterHosts.contains { sameName($0.key, place.name) && $0.value.contains { sameName($0, name) } }
    }

    /// Brands sold at a counter inside another store, and the stores that have them.
    nonisolated private static let counterHosts: [String: [String]] = [
        // Lancôme's own list of US retailers (lancome-usa.com, customer service FAQs).
        "Lancôme": ["Ulta Beauty", "Macy's", "Nordstrom", "Dillard's", "Bloomingdale's", "Sephora"]
    ]

    /// Where a brand's counter is when Apple pins it at the center's address: in the one mapped store there that sells
    /// it. Seabrook Commons' Lancôme is in its Ulta, not on the Walmart (#227). Nil where none or several could have
    /// it, counting stores only Apple lists: OpenStreetMap may be missing the Macy's.
    nonisolated static func counterHost(of place: IndoorPOI, among mappedByName: [String: [IndoorPOI]], listed: [IndoorPOI] = []) -> IndoorPOI? {
        guard let stores = counterHosts.first(where: { sameName($0.key, place.name) })?.value else { return nil }
        let hosts = stores.flatMap { mappedByName[nameKey($0), default: []] }
        guard hosts.count == 1 else { return nil }
        let another = listed.contains { listing in
            !sameName(listing.name, hosts[0].name) && stores.contains { sameName($0, listing.name) }
        }
        return another ? nil : hosts[0]
    }

    /// A spot for a counter inside its host, off the host's own label: halfway from the middle to the corner furthest
    /// from it. The host's own place when it is a point, or that spot is outside.
    nonisolated static func counterSpot(in host: IndoorPOI, outlines: [IndoorFeature]) -> CLLocationCoordinate2D {
        guard let outline = outlines.first(where: { "osm:\($0.id)" == host.id && $0.isArea }),
              let corner = outline.coordinates.max(by: { metres(from: host.coordinate, to: $0) < metres(from: host.coordinate, to: $1) })
        else { return host.coordinate }
        let spot = CLLocationCoordinate2D(latitude: (host.coordinate.latitude + corner.latitude) / 2,
                                          longitude: (host.coordinate.longitude + corner.longitude) / 2)
        return contains(outline.coordinates, spot) ? spot : host.coordinate
    }
}

/// The street number and unit in a US address: "700 Lafayette Rd, Unit 120, Seabrook, NH" is 700 and 120.
struct ListedAddress: Equatable, Sendable {
    var number: String?
    var unit: String?

    init?(_ text: String?) {
        guard let text else { return nil }
        number = text.firstMatch(of: #/(?:^|,\ )(\d+[A-Za-z]?)\ /#).map { String($0.1) }
        unit = text.firstMatch(of: #/(?i)(?:\b(?:ste|suite|unit|spc|space)\.?\ |#)([A-Z0-9-]+)/#).map { $0.1.uppercased() }
        if number == nil, unit == nil { return nil }
    }
}
