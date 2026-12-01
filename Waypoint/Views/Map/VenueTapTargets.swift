import CoreLocation
import MapboxMaps
import MapKit
import Observation
import UIKit

/// The venues' own tap targets, so a mall, a station or a market opens its card from across the
/// neighbourhood (from zoom 14) as Apple Maps' do, not only in the sliver of zoom after its
/// floor plan loads.
///
/// Kept apart from the floor plan (`IndoorPlanLayers`). Each venue has two targets:
/// - from afar (`minZoom` to `handOverZoom`): its outline, from its stored
///   indoor cell (bundled or already on disk, never the network) or the plan's, else a disc,
///   never narrower than a finger (`minimumWidth`) at zoom 14;
/// - up close (to `nearMaxZoom`, where the "Look Inside" badge goes): its outline, or a disc of
///   its own listed size, so the buildings around a small venue keep their own taps. Dropped
///   while the venue's floor plan is actually on screen: its units take the taps then. A plan
///   still loading, or one that never draws, leaves the target up.
///
/// A tap opens the venue's card like any map place (its Google lookup as any card's). Airports are left to their
/// terminals (Mapbox's plans and "Look Inside" spots).
@MainActor
@Observable
final class VenueTapTargets {
    typealias Ring = [CLLocationCoordinate2D]

    /// What the layers draw. Equal by `key`, so an unchanged set uploads nothing.
    struct Content: Equatable {
        let key: String
        let features: [Feature]
        static let empty = Content(key: "", features: [])
        static func == (a: Content, b: Content) -> Bool { a.key == b.key }
    }

    nonisolated static let sourceID = "waypoint-venue-targets"
    /// The targets from afar.
    nonisolated static let farLayerID = "waypoint-venue-target-far"
    /// The targets up close.
    nonisolated static let nearLayerID = "waypoint-venue-target-near"
    /// From here a venue opens its card (Apple's venues do from about this far out).
    nonisolated static let minZoom = 14.0
    /// The close-up targets last until here (`IndoorLookInsideLayer.zoomRange.end`).
    nonisolated static let nearMaxZoom = IndoorLookInsideLayer.zoomRange.end
    /// Where far targets give way to near ones: a little past where the plan starts coming in
    /// (`MapboxTapSelection.venueTapMaxZoom`), since the plan's floor is still all but transparent
    /// there and may not take taps yet.
    nonisolated static let handOverZoom = MapboxTapSelection.venueTapMaxZoom + 0.2

    /// The visible map, in degrees of latitude, past which no target is worked out: about zoom 12
    /// on the tallest phone (Pro Max), well before any target's own `minZoom`. Targets are kept by
    /// zoom, not by camera distance, so a smaller screen (SE) shows them at the same zoom.
    nonisolated static let maxRegionSpan = 0.12
    /// Venues given a target at once: those on screen first, nearest the middle.
    nonisolated static let maxVenues = 16
    /// The far disc's widest: never wider than a big mall, so the streets round a venue listed
    /// with a generous radius keep their own taps. Its narrowest is a finger's width at zoom 14
    /// where the venue stands (`fingerRadius`).
    nonisolated static let maxDiscRadius = 150.0
    /// The near disc's: the venue's own size, within reason.
    nonisolated static let nearDiscRadius: ClosedRange<Double> = 25...220
    /// The narrowest a far target may be at `minZoom`, in points: Apple's smallest tap target.
    nonisolated static let minimumWidth = 44.0

    private(set) var content: Content = .empty

    /// Stored outlines found, by venue (`key(of:)`; nil: looked for, none stored).
    @ObservationIgnored private var found: [String: Ring?] = [:]
    /// When a venue was found to have no stored outline, and how many times in a row: looked for
    /// again after `missRetry(after:)`, since its indoor cell may have come down since. Each look
    /// reads its cells' features, so a venue that keeps missing is looked at less and less.
    @ObservationIgnored private var missedAt: [String: (at: Date, count: Int)] = [:]
    nonisolated static let missRetry: TimeInterval = 60
    nonisolated static let maxMissRetry: TimeInterval = 900

    /// The wait before looking again after `misses` misses in a row: 1, 2, 4… minutes, to 15.
    nonisolated static func missRetry(after misses: Int) -> TimeInterval {
        min(missRetry * pow(2, Double(max(misses - 1, 0))), maxMissRetry)
    }
    /// The clock (tests).
    @ObservationIgnored var now: () -> Date = Date.init
    /// Outlines being looked for.
    @ObservationIgnored private var looking: Set<String> = []
    @ObservationIgnored private var shown: [KnownVenue] = []
    /// The floor plan on screen: its outline, and the listed venue it is of (nil: one the
    /// directory doesn't list, or an airport drawing our own plan; it gets a target of its own).
    @ObservationIgnored private var plan: (venue: String?, ring: Ring, name: String?)?

    /// A venue's identity: its name and where it is, since two cities have a "Union Station".
    nonisolated static func key(of venue: KnownVenue) -> String {
        "\(venue.name)@\((venue.center.latitude * 1000).rounded()),\((venue.center.longitude * 1000).rounded())"
    }

    /// Whether the visible map is close enough to work out targets for. Pure, for tests.
    nonisolated static func isCloseEnough(_ region: MKCoordinateRegion) -> Bool {
        region.span.latitudeDelta > 0 && region.span.latitudeDelta <= maxRegionSpan
    }

    /// The venues to give targets to: not airports, on screen or within half a screen of it,
    /// those on screen first, each group nearest the middle first. Pure, for tests.
    nonisolated static func candidates(in region: MKCoordinateRegion, venues: [KnownVenue]) -> [KnownVenue] {
        guard isCloseEnough(region) else { return [] }
        let center = region.center
        let halfLat = region.span.latitudeDelta / 2, halfLon = region.span.longitudeDelta / 2
        func offset(_ venue: KnownVenue) -> (lat: Double, lon: Double) {
            (abs(venue.center.latitude - center.latitude), abs(venue.center.longitude - center.longitude))
        }
        func onScreen(_ venue: KnownVenue) -> Bool { offset(venue).lat <= halfLat && offset(venue).lon <= halfLon }
        func distance(_ venue: KnownVenue) -> Double { IndoorViewModel.metres(from: venue.center, to: center) }
        // Half a screen past each edge: a venue just off screen has its target when panned to.
        return venues
            .filter { !$0.isAirport && offset($0).lat <= 2 * halfLat && offset($0).lon <= 2 * halfLon }
            .sorted { a, b in
                let (left, right) = (onScreen(a), onScreen(b))
                return left != right ? left : distance(a) < distance(b)
            }
            .prefix(maxVenues)
            .map { $0 }
    }

    /// The camera settled. `lookUp` finds a venue's outline in what's stored (`IndoorViewModel`);
    /// each venue is looked for once a session.
    func cameraChanged(region: MKCoordinateRegion, venues: [KnownVenue], enabled: Bool,
                       lookUp: @escaping @MainActor (KnownVenue) async -> Ring?) {
        shown = enabled ? Self.candidates(in: region, venues: venues) : []
        rebuild()
        for venue in shown {
            let key = Self.key(of: venue)
            guard !looking.contains(key) else { continue }
            if let known = found[key] {
                // Found, or missed a moment ago: nothing to do. (Stored outlines are local reads.)
                if known != nil { continue }
                if let miss = missedAt[key], now().timeIntervalSince(miss.at) < Self.missRetry(after: miss.count) { continue }
            }
            looking.insert(key)
            Task { @MainActor [weak self] in
                let ring = await lookUp(venue)
                guard let self else { return }
                self.looking.remove(key)
                // A miss doesn't replace an outline the plan's own may have filled meanwhile.
                if ring != nil || self.found[key] == nil { self.found[key] = .some(ring) }
                if ring == nil {
                    self.missedAt[key] = (self.now(), (self.missedAt[key]?.count ?? 0) + 1)
                } else {
                    self.missedAt[key] = nil
                }
                self.rebuild()
            }
        }
    }

    /// The floor plan on screen, by its outline and the venue's name, or nil when none is. It is
    /// the outline of the one listed venue it is the plan of, whose close-up target gives way to
    /// it; a plan of no listed venue gets a target of its own, from afar.
    func planShown(_ ring: Ring?, name: String?, venues: [KnownVenue]) {
        if let ring, ring.count >= 4 {
            plan = (Self.venue(ofPlan: ring, named: name, among: venues).map(Self.key(of:)), ring, name)
        } else {
            plan = nil
        }
        rebuild()
    }

    /// The venue a plan's outline is of, among the listed venues (not airports) whose centre it
    /// holds: the one the plan is named for, else the one whose size is nearest the outline's.
    /// Never simply the smallest: a mall's footprint holds the station under it, and is the
    /// mall's. Pure, for tests.
    nonisolated static func venue(ofPlan ring: Ring, named name: String?, among venues: [KnownVenue]) -> KnownVenue? {
        guard ring.count >= 4 else { return nil }
        let holding = venues.filter { !$0.isAirport && IndoorViewModel.contains(ring, $0.center) }
        func plain(_ text: String) -> String {
            text.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber }
        }
        if let name, !plain(name).isEmpty,
           let named = holding.first(where: { plain($0.name) == plain(name) || plain($0.shortName) == plain(name) }) {
            return named
        }
        // The outline's size as a disc's radius, against each venue's listed radius.
        let radius = (IndoorViewModel.area(of: ring) / .pi).squareRoot()
        return holding.min { abs(log(max($0.radius, 1) / max(radius, 1))) < abs(log(max($1.radius, 1) / max(radius, 1))) }
    }

    private func rebuild() {
        var features: [Feature] = []
        var key: [String] = []
        for venue in shown {
            let id = Self.key(of: venue)
            let planRing = plan?.venue == id ? plan?.ring : nil
            let outline = planRing ?? (found[id] ?? nil)
            let far = Self.farTarget(for: venue, outline: outline)
            let farIsOutline = outline.map { Self.widthInPoints($0, atZoom: Self.minZoom) >= Self.minimumWidth } ?? false
            features.append(Self.feature(venue: venue, ring: far, reach: "far", isOutline: farIsOutline,
                                         isPlan: planRing != nil && farIsOutline))
            key.append("\(id)|f\(far.count)|\(far.first?.latitude ?? 0)")
            // Up close, the plan on screen takes the taps.
            guard planRing == nil else { continue }
            let near = Self.nearTarget(for: venue, outline: outline)
            features.append(Self.feature(venue: venue, ring: near, reach: "near", isOutline: (outline?.count ?? 0) >= 3))
            key.append("n\(near.count)|\(near.first?.latitude ?? 0)")
        }
        // A plan no listed venue owns: its outline opens it from afar; up close its units do.
        if let plan, plan.venue == nil, let name = plan.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
           let middle = MapboxTapSelection.interiorPoint(of: [plan.ring]) {
            let venue = KnownVenue(name: name, shortName: name, center: middle, radius: 0)
            features.append(Self.feature(venue: venue, ring: plan.ring, reach: "far", isOutline: true, isPlan: true))
            key.append("plan|\(name)|\(plan.ring.count)|\(plan.ring.first?.latitude ?? 0)")
        }
        let joined = key.joined(separator: ";")
        guard joined != content.key else { return }
        content = Content(key: joined, features: features)
    }

    /// The target from afar: the outline, or a disc where there is none or where the outline is
    /// too small to hit from `minZoom` (a station's entrance hall). Pure, for tests.
    nonisolated static func farTarget(for venue: KnownVenue, outline: Ring?) -> Ring {
        guard let outline, widthInPoints(outline, atZoom: minZoom) >= minimumWidth else {
            // No wider than it must be: a finger's width at zoom 14 where it stands (every tap
            // in it that misses a place or building buys the venue's card), else its own size.
            let finger = fingerRadius(at: venue.center)
            return disc(around: venue.center, radius: venue.radius,
                        within: finger...max(finger, maxDiscRadius))
        }
        return outline
    }

    /// The target up close: the outline, else a disc of the venue's own size. Pure, for tests.
    nonisolated static func nearTarget(for venue: KnownVenue, outline: Ring?) -> Ring {
        guard let outline, outline.count >= 3 else {
            return disc(around: venue.center, radius: venue.radius, within: nearDiscRadius)
        }
        return outline
    }

    /// A target's feature: the venue's name and listed centre (where its card opens), and which
    /// layer draws it (`reach`: "far" or "near").
    nonisolated static func feature(venue: KnownVenue, ring: Ring, reach: String, isOutline: Bool = false,
                                    isPlan: Bool = false) -> Feature {
        var ring = ring
        if let first = ring.first, let last = ring.last, first.latitude != last.latitude || first.longitude != last.longitude {
            ring.append(first)
        }
        var feature = Feature(geometry: .polygon(Polygon([ring])))
        feature.identifier = .string("\(key(of: venue))|\(reach)")
        feature.properties = [
            "name": .string(venue.name),
            "latitude": .number(venue.center.latitude),
            "longitude": .number(venue.center.longitude),
            "reach": .string(reach),
            "outline": .boolean(isOutline),
            "plan": .boolean(isPlan),
        ]
        return feature
    }

    /// The venue whose real outline (not a stand-in disc) holds `point`, for a building tap
    /// there at `zoom`: the mall's own building opens the mall, while the buildings a disc spills
    /// over keep their own taps (the targets lie under buildings and places, `slot`). Up close a
    /// shown plan has no target of its own: its floor takes the taps from the hand-over
    /// (`IndoorPlanLayers.takesTapsFrom`), so a tap there isn't the venue's.
    func venue(at point: CLLocationCoordinate2D, zoom: Double) -> MKMapItem? {
        // Only the targets taking taps at this zoom, as their layers do (`VenueTargetLayers`).
        guard zoom >= Self.minZoom, zoom < Self.nearMaxZoom else { return nil }
        let reach = zoom < Self.handOverZoom ? "far" : "near"
        for feature in content.features {
            guard feature.properties?["reach"] == .string(reach),
                  feature.properties?["outline"] == .boolean(true),
                  case .polygon(let polygon) = feature.geometry,
                  let ring = polygon.coordinates.first,
                  IndoorViewModel.contains(ring, point) else { continue }
            return MapboxTapSelection.venueItem(properties: feature.properties ?? [:], geometry: feature.geometry!)
        }
        // From afar a small venue's target is a disc (its outline too small to hit), but a
        // building tapped inside its real stored outline is still the venue.
        if reach == "far" {
            for venue in shown {
                guard let ring = found[Self.key(of: venue)] ?? nil, ring.count >= 3,
                      IndoorViewModel.contains(ring, point) else { continue }
                return MapboxTapSelection.venueItem(
                    properties: Self.feature(venue: venue, ring: ring, reach: "far").properties ?? [:],
                    geometry: .polygon(Polygon([ring])))
            }
        }
        return nil
    }

    /// Under 3D buildings, landmark icons and place labels, which win a tap over a target.
    nonisolated static let slot: MapboxMaps.Slot? = .middle

    /// The radius in metres of a disc `minimumWidth` points across at `minZoom`, here. Pure.
    nonisolated static func fingerRadius(at center: CLLocationCoordinate2D) -> Double {
        let metresPerPoint = 40_075_016.686 * cos(center.latitude * .pi / 180) / (512 * pow(2, minZoom))
        // A 32-gon's narrowest width is a little under its diameter.
        return minimumWidth / 2 * metresPerPoint * 1.02
    }

    /// A 32-sided stand-in for a venue with no outline on hand, its radius kept `within`.
    nonisolated static func disc(around center: CLLocationCoordinate2D, radius: Double,
                                 within bounds: ClosedRange<Double>) -> Ring {
        let metres = min(max(radius, bounds.lowerBound), bounds.upperBound)
        let dLat = metres / 111_320
        let dLon = metres / (111_320 * max(cos(center.latitude * .pi / 180), 0.01))
        return (0..<32).map { step in
            let angle = Double(step) / 32 * 2 * .pi
            return CLLocationCoordinate2D(latitude: center.latitude + dLat * sin(angle),
                                          longitude: center.longitude + dLon * cos(angle))
        }
    }

    /// The venue's outline among stored indoor features: the venue outline (with enough inside
    /// it to be one) holding its listed centre, the smallest when they nest. Pure, for tests.
    nonisolated static func outline(for venue: KnownVenue, in features: [IndoorFeature]) -> Ring? {
        IndoorViewModel.venueOutlines(in: features).map(\.footprint)
            .filter { IndoorViewModel.contains($0.coordinates, venue.center) }
            .min { IndoorViewModel.area(of: $0.coordinates) < IndoorViewModel.area(of: $1.coordinates) }?
            .coordinates
    }

    /// The target's width on screen at `zoom`, in points (Mapbox's 512-point tiles): what a
    /// finger has to hit. Pure, for tests.
    nonisolated static func widthInPoints(_ ring: [CLLocationCoordinate2D], atZoom zoom: Double) -> Double {
        guard let first = ring.first else { return 0 }
        let lons = ring.map(\.longitude), lats = ring.map(\.latitude)
        let metresPerPoint = 40_075_016.686 * cos(first.latitude * .pi / 180) / (512 * pow(2, zoom))
        let wide = ((lons.max() ?? 0) - (lons.min() ?? 0)) * 111_320 * cos(first.latitude * .pi / 180)
        let tall = ((lats.max() ?? 0) - (lats.min() ?? 0)) * 111_320
        return min(wide, tall) / metresPerPoint
    }
}

/// The targets' layers: all but invisible (a fully transparent layer can drop out of
/// hit-testing), in the middle slot (`VenueTapTargets.slot`) so Standard's buildings, landmark
/// icons and place labels are hit before them, and added before the floor plan and places so
/// those are hit before them too.
struct VenueTargetLayers: MapboxMaps.MapContent {
    let content: VenueTapTargets.Content

    var body: some MapboxMaps.MapContent {
        GeoJSONSource(id: VenueTapTargets.sourceID)
            .data(.featureCollection(FeatureCollection(features: content.features)))
        FillLayer(id: VenueTapTargets.farLayerID, source: VenueTapTargets.sourceID)
            .filter(Exp(.eq) { Exp(.get) { "reach" }; "far" })
            .fillColor(UIColor.black)
            .fillOpacity(0.004)
            .minZoom(VenueTapTargets.minZoom)
            .maxZoom(VenueTapTargets.handOverZoom)
            .slot(VenueTapTargets.slot)
        FillLayer(id: VenueTapTargets.nearLayerID, source: VenueTapTargets.sourceID)
            .filter(Exp(.eq) { Exp(.get) { "reach" }; "near" })
            .fillColor(UIColor.black)
            .fillOpacity(0.004)
            .minZoom(VenueTapTargets.handOverZoom)
            .maxZoom(VenueTapTargets.nearMaxZoom)
            .slot(VenueTapTargets.slot)
    }
}
