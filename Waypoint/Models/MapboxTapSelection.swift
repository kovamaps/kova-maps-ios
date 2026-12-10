import MapboxMaps
import MapKit

/// What a tap on one of Mapbox Standard's own features, or on our venue's outline, opens: the
/// place card for it, as Apple Maps opens one for a landmark, a building or a mall.
enum MapboxTapSelection {
    /// A venue with a floor plan opens its card from its target (`VenueTapTargets`) only until
    /// its plan starts coming in (`IndoorPlanLayers.fadeIn`); from there, taps are the floor's.
    static let venueTapMaxZoom = IndoorPlanLayers.fadeIn.start

    /// Whether a tap on a building opens its address: not over another card (a near-miss on a
    /// store would swap its card for a street address), not on a trip or route preview.
    static func buildingOpens(hasOpenCard: Bool, allowsBuildingTaps: Bool) -> Bool {
        !hasOpenCard && allowsBuildingTaps
    }

    /// Whether a gesture moves the map (and so outdates a building lookup). A single tap is
    /// reported after its tap handlers ran, so it would cancel the lookup it just started.
    static func movesMap(_ gesture: GestureType) -> Bool { gesture != .singleTap }

    /// Whether a tap on a venue's target opens the venue: only with no card up, so a near-miss
    /// on a store beside a mall doesn't swap its card for the mall's.
    static func venueOpens(hasOpenCard: Bool) -> Bool { !hasOpenCard }

    /// How near a result pin, in points, a tap counts as meant for it: about a pin's width.
    static let pinSlack: CGFloat = 28

    /// Whether a tap at `tap` (screen points) is a near-miss on one of the result pins at `pins`:
    /// then the building or venue under it doesn't open, and the search stays up. Elsewhere on the
    /// map, a list being loaded doesn't stop a building or venue opening.
    /// `visible` is the map's own rect: a pin off screen (Mapbox projects it to about (-1,-1))
    /// is no pin to miss, and would otherwise swallow taps near the top-left corner.
    static func isNearPin(_ tap: CGPoint, pins: [CGPoint], visible: CGRect) -> Bool {
        pins.contains { pin in
            pin.x.isFinite && pin.y.isFinite && visible.contains(pin) && hypot(pin.x - tap.x, pin.y - tap.y) <= pinSlack
        }
    }

    /// What a tap on a Standard building does, in order: a near-miss on a result pin opens
    /// nothing; inside a shown floor plan it is the plan's; inside a venue's real outline it is
    /// the venue; else the building's address.
    enum BuildingTap: Equatable {
        case nearPin, plan, venue(String), building
    }

    static func buildingTap(nearPin: Bool, inPlan: Bool, venue: String?) -> BuildingTap {
        if nearPin { return .nearPin }
        if inPlan { return .plan }
        if let venue { return .venue(venue) }
        return .building
    }

    /// A landmark icon (a library, a tower): its name, where it stands.
    static func landmarkItem(name: String?, shortName: String?, geometry: Geometry) -> MKMapItem? {
        guard let title = [name, shortName].lazy.compactMap(trimmed).first,
              let at = MapboxBaseMapQuery.anchor(of: geometry) else { return nil }
        return item(named: title, at: at)
    }

    /// A venue's tap target (`VenueTapTargets`): the venue's name, at its listed centre, else
    /// the outline's middle. An unnamed outline lets the tap through to whatever is under it.
    static func venueItem(properties: JSONObject, geometry: Geometry) -> MKMapItem? {
        guard let name = trimmed(properties["name"]??.string) else { return nil }
        if let latitude = properties["latitude"]??.number, let longitude = properties["longitude"]??.number {
            return item(named: name, at: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
        }
        guard let at = MapboxBaseMapQuery.anchor(of: geometry) else { return nil }
        return item(named: name, at: at)
    }

    /// A building has no name in Standard, so its card is the address found there: the
    /// geocoder's name for it, else its short address. Nil when neither came back.
    static func buildingItem(at coordinate: CLLocationCoordinate2D, found: BuildingAddress?) -> MKMapItem? {
        // MapKit's stand-in for a name it doesn't have says nothing: the address is the title.
        let name = trimmed(found?.name).flatMap { SearchViewModel.isPlaceholderName($0) ? nil : $0 }
        guard let found, let title = name ?? trimmed(found.address) else { return nil }
        let at = CLLocationCoordinate2DIsValid(found.coordinate) ? found.coordinate : coordinate
        guard CLLocationCoordinate2DIsValid(at) else { return nil }
        // The full address rides along, so the card shows street and city under a name too.
        let address = trimmed(found.fullAddress).flatMap { MKAddress(fullAddress: $0, shortAddress: trimmed(found.address)) }
        let item = MKMapItem(location: CLLocation(latitude: at.latitude, longitude: at.longitude), address: address)
        item.name = title
        return item
    }

    /// Where a building's card opens: the tap, when it is inside one of the building's outlines
    /// (a building can be several); else a point certainly inside its nearest outline, never the
    /// average of its corners, which falls outside an L or a U. The tap when there is no outline.
    static func buildingAnchor(of geometry: Geometry, tappedAt tap: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let parts: [[[CLLocationCoordinate2D]]]
        switch geometry {
        case let .polygon(polygon): parts = [polygon.coordinates]
        case let .multiPolygon(multi): parts = multi.coordinates
        default: parts = []
        }
        let usable = parts.filter { ($0.first?.count ?? 0) >= 3 }
        // The finger landed inside: that is the building's point, as near the tap as it gets.
        if let part = usable.first(where: { contains($0, tap) }) { return CLLocationCoordinate2DIsValid(tap) ? tap : interiorPoint(of: part) ?? tap }
        // Just outside (the hit radius): the part whose wall is nearest the finger, at its own
        // inside point. Measured to the wall, not the middle: beside a long wing, the middle of
        // a small shed next door is nearer than the wing's.
        let nearest = usable.min { edgeDistance($0, to: tap) < edgeDistance($1, to: tap) }
        return nearest.flatMap(interiorPoint(of:)) ?? tap
    }

    /// The squared distance (in degrees, longitude scaled for latitude) from `point` to the
    /// nearest wall of `rings`.
    static func edgeDistance(_ rings: [[CLLocationCoordinate2D]], to point: CLLocationCoordinate2D) -> Double {
        let scale = cos(point.latitude * .pi / 180)
        var best = Double.infinity
        for ring in rings where ring.count >= 2 {
            for (a, b) in zip(ring, ring.dropFirst() + [ring[0]]) {
                let ax = (a.longitude - point.longitude) * scale, ay = a.latitude - point.latitude
                let bx = (b.longitude - point.longitude) * scale, by = b.latitude - point.latitude
                let dx = bx - ax, dy = by - ay
                let length = dx * dx + dy * dy
                let t = length > 0 ? max(0, min(1, -(ax * dx + ay * dy) / length)) : 0
                let x = ax + t * dx, y = ay + t * dy
                best = min(best, x * x + y * y)
            }
        }
        return best
    }

    /// The area centroid when it lies inside (holes count), else the middle of the widest stretch
    /// of the outline along the centroid's latitude.
    static func interiorPoint(of rings: [[CLLocationCoordinate2D]]) -> CLLocationCoordinate2D? {
        guard let outer = rings.first, outer.count >= 3 else { return nil }
        // Measured from the first corner: at real coordinates (-73.97, 40.68) a 10 m building's
        // cross products are differences of numbers near 3,000, and its area was lost to
        // rounding. Relative to a corner they are a few millionths, and exact enough.
        let origin = outer[0]
        var area = 0.0, cx = 0.0, cy = 0.0
        for (a, b) in zip(outer, outer.dropFirst() + [outer[0]]) {
            let ax = a.longitude - origin.longitude, ay = a.latitude - origin.latitude
            let bx = b.longitude - origin.longitude, by = b.latitude - origin.latitude
            let cross = ax * by - bx * ay
            area += cross
            cx += (ax + bx) * cross
            cy += (ay + by) * cross
        }
        let latitude: Double
        if area != 0 {
            let centroid = CLLocationCoordinate2D(latitude: origin.latitude + cy / (3 * area),
                                                  longitude: origin.longitude + cx / (3 * area))
            if contains(rings, centroid) { return centroid }
            latitude = centroid.latitude
        } else {
            latitude = outer.map(\.latitude).reduce(0, +) / Double(outer.count)
        }
        // Where every ring crosses that latitude, in order: inside runs between pairs.
        var crossings: [Double] = []
        for ring in rings {
            for (a, b) in zip(ring, ring.dropFirst() + [ring[0]]) where (a.latitude > latitude) != (b.latitude > latitude) {
                crossings.append(a.longitude + (latitude - a.latitude) / (b.latitude - a.latitude) * (b.longitude - a.longitude))
            }
        }
        crossings.sort()
        var best: (west: Double, east: Double)?
        for i in stride(from: 0, to: crossings.count - 1, by: 2) where crossings[i + 1] - crossings[i] > (best.map { $0.east - $0.west } ?? 0) {
            best = (crossings[i], crossings[i + 1])
        }
        guard let best else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: (best.west + best.east) / 2)
    }

    /// Inside the outer ring and outside its holes (even-odd over every ring).
    static func contains(_ rings: [[CLLocationCoordinate2D]], _ point: CLLocationCoordinate2D) -> Bool {
        var inside = false
        for ring in rings where ring.count >= 3 {
            for (a, b) in zip(ring, ring.dropFirst() + [ring[0]])
            where (a.latitude > point.latitude) != (b.latitude > point.latitude)
                && point.longitude < a.longitude + (point.latitude - a.latitude) / (b.latitude - a.latitude) * (b.longitude - a.longitude) {
                inside.toggle()
            }
        }
        return inside
    }

    private static func item(named name: String, at at: CLLocationCoordinate2D) -> MKMapItem? {
        guard CLLocationCoordinate2DIsValid(at) else { return nil }
        let item = MKMapItem(location: CLLocation(latitude: at.latitude, longitude: at.longitude), address: nil)
        item.name = name
        return item
    }

    private static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

/// What a reverse lookup found at a tapped building.
struct BuildingAddress: Sendable, Equatable {
    var name: String?
    /// The short address ("625 Atlantic Ave"): the card's title when there is no name.
    var address: String?
    var coordinate: CLLocationCoordinate2D
    /// Street, city and the rest, for the card's address line.
    var fullAddress: String? = nil

    static func == (a: Self, b: Self) -> Bool {
        a.name == b.name && a.address == b.address && a.fullAddress == b.fullAddress
            && a.coordinate.latitude == b.coordinate.latitude && a.coordinate.longitude == b.coordinate.longitude
    }
}

/// Finds a tapped building's address. Cancelling the calling task cancels the lookup itself.
protocol BuildingGeocoder: Sendable {
    func address(at coordinate: CLLocationCoordinate2D) async -> BuildingAddress?
}

/// Apple's reverse geocoder: free, and the address Apple Maps' own building cards show.
struct AppleBuildingGeocoder: BuildingGeocoder {
    /// `MKReverseGeocodingRequest` isn't Sendable; it is only started and cancelled here.
    private final class Box: @unchecked Sendable {
        let request: MKReverseGeocodingRequest
        init(_ request: MKReverseGeocodingRequest) { self.request = request }
    }

    func address(at coordinate: CLLocationCoordinate2D) async -> BuildingAddress? {
        guard let request = MKReverseGeocodingRequest(location: CLLocation(latitude: coordinate.latitude,
                                                                           longitude: coordinate.longitude))
        else { return nil }
        let box = Box(request)
        return await withTaskCancellationHandler {
            guard let item = try? await box.request.mapItems.first else { return nil }
            return BuildingAddress(name: item.name,
                                   address: item.address?.shortAddress ?? item.address?.fullAddress,
                                   coordinate: item.location.coordinate,
                                   fullAddress: item.address?.fullAddress)
        } onCancel: {
            box.request.cancel()
        }
    }
}
