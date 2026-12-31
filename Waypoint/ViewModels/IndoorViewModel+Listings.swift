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
                    if let a = places[index].statedFloor, let b = places[other].statedFloor, a != b { return false }
                    if number(index) != number(other), company(index) > 0, company(other) > 0 { return false }
                    return true
                }
                if isRepeat { dropped.insert(index) } else { kept.append(index) }
            }
        }
        return dropped
    }

    /// How near two listings of one name are to be one store (`repeatedListings`), in metres.
    nonisolated static let twinListingReach = 25.0
    /// How near another place has to be for its street number to back a listing's (`repeatedListings`), in metres.
    nonisolated private static let neighbourReach = 50.0

    /// Stores with room for other businesses inside.
    nonisolated private static let bigStores: Set<String> = ["supermarket", "department_store", "wholesale", "general", "variety_store"]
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
            let place = places[index]
            return hosts.contains { host in
                guard let name = host.name, !sameName(name, place.name) else { return false }
                let known = branchHosts.contains { sameName($0.key, place.name) && $0.value.contains { sameName($0, name) } }
                return (known || (place.category != .shop && bigStores.contains(host.subtype ?? "")))
                    && contains(host.coordinates, place.coordinate)
            }
        })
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
