import CoreLocation
import MapboxMaps
import MapKit
import Observation
import UIKit

/// The venues' own tap targets, so a mall, a station or a market opens its card from across the
/// neighbourhood (from zoom 14) as Apple Maps' do, not only in the sliver of zoom after its
/// floor plan loads.
///
/// Kept apart from the floor plan (`IndoorPlanLayers`): its outline comes from the venue's stored
/// indoor cell (bundled or already on disk, never the network) or, failing that, a disc of the
/// venue's size around its listed centre, and later the plan's own outline once the plan shows.
/// Where a venue has a floor plan, the target stops at `MapboxTapSelection.venueTapMaxZoom`, as the
/// plan starts coming in, and its units take the taps from there; a venue with no plan (a mall
/// Apple's places alone describe) keeps its target until the "Look Inside" badge goes.
///
/// Costs nothing: a tap opens the venue's card like any map place. Airports are left to their
/// terminals (Mapbox's plans and "Look Inside" spots).
@MainActor
@Observable
final class VenueTapTargets {
    /// A venue's outline and whether it is its floor plan's (the plan takes over from it).
    struct Outline: Equatable, Sendable {
        var ring: [CLLocationCoordinate2D]
        var hasPlan: Bool

        static func == (a: Outline, b: Outline) -> Bool {
            a.hasPlan == b.hasPlan && a.ring.count == b.ring.count
                && zip(a.ring, b.ring).allSatisfy { $0.latitude == $1.latitude && $0.longitude == $1.longitude }
        }
    }

    /// What the layers draw. Equal by `key`, so an unchanged set uploads nothing.
    struct Content: Equatable {
        let key: String
        let features: [Feature]
        static let empty = Content(key: "", features: [])
        static func == (a: Content, b: Content) -> Bool { a.key == b.key }
    }

    nonisolated static let sourceID = "waypoint-venue-targets"
    /// The target of a venue with a floor plan: handed to the plan as it comes in.
    nonisolated static let plannedLayerID = "waypoint-venue-target-plan"
    /// The target of a venue with no plan of its own: up until the "Look Inside" badge goes.
    nonisolated static let unplannedLayerID = "waypoint-venue-target"
    /// From here a venue opens its card (Apple's venues do from about this far out).
    nonisolated static let minZoom = 14.0
    /// A venue with no plan keeps its target until here (`IndoorLookInsideLayer.zoomRange.end`).
    nonisolated static let unplannedMaxZoom = IndoorLookInsideLayer.zoomRange.end

    /// The visible map, in degrees of latitude, past which no target is worked out: about zoom 12
    /// on the tallest phone (Pro Max), well before any target's own `minZoom`. Targets are kept by
    /// zoom, not by camera distance, so a smaller screen (SE) shows them at the same zoom.
    nonisolated static let maxRegionSpan = 0.12
    /// Venues given a target at once, nearest the middle of the map first.
    nonisolated static let maxVenues = 8
    /// A disc stand-in's radius bounds: wide enough to hit from zoom 14 anywhere (44 pt across at
    /// the equator's 4.8 m a point), and never wider than a big mall, so the streets round a
    /// venue listed with a generous radius keep their own building taps.
    nonisolated static let discRadius: ClosedRange<Double> = 110...220
    /// The narrowest a target may be at `minZoom`, in points: Apple's smallest tap target.
    nonisolated static let minimumWidth = 44.0

    private(set) var content: Content = .empty

    /// Outlines found, by venue name (nil: looked for in the stored cells, none there).
    @ObservationIgnored private var found: [String: Outline?] = [:]
    /// Outlines being looked for.
    @ObservationIgnored private var looking: Set<String> = []
    @ObservationIgnored private var shown: [KnownVenue] = []
    @ObservationIgnored private var enabled = true

    /// Whether the visible map is close enough to work out targets for. Pure, for tests.
    nonisolated static func isCloseEnough(_ region: MKCoordinateRegion) -> Bool {
        region.span.latitudeDelta > 0 && region.span.latitudeDelta <= maxRegionSpan
    }

    /// The venues to give targets to: not airports, inside the visible map (with a margin of
    /// half a screen), nearest the middle first. Pure, for tests.
    nonisolated static func candidates(in region: MKCoordinateRegion, venues: [KnownVenue]) -> [KnownVenue] {
        guard isCloseEnough(region) else { return [] }
        // Half a screen past each edge: a venue just off screen has its target when panned to.
        let reachLat = region.span.latitudeDelta, reachLon = region.span.longitudeDelta
        let center = region.center
        func distance(_ venue: KnownVenue) -> Double {
            IndoorViewModel.metres(from: venue.center, to: center)
        }
        return venues
            .filter { !$0.isAirport && abs($0.center.latitude - center.latitude) <= reachLat
                && abs($0.center.longitude - center.longitude) <= reachLon }
            .sorted { distance($0) < distance($1) }
            .prefix(maxVenues)
            .map { $0 }
    }

    /// The camera settled. `lookUp` finds a venue's outline in what's stored (`IndoorViewModel`);
    /// each venue is looked for once a session.
    func cameraChanged(region: MKCoordinateRegion, venues: [KnownVenue], enabled: Bool,
                       lookUp: @escaping @MainActor (KnownVenue) async -> Outline?) {
        self.enabled = enabled
        let nearby = enabled ? Self.candidates(in: region, venues: venues) : []
        shown = nearby
        rebuild()
        for venue in nearby where found[venue.name] == nil && !looking.contains(venue.name) {
            looking.insert(venue.name)
            Task { @MainActor [weak self] in
                let outline = await lookUp(venue)
                guard let self else { return }
                self.looking.remove(venue.name)
                // The plan's own outline may have come in meanwhile: it is the better one.
                if case .some(.some(let known)) = self.found[venue.name], known.hasPlan { return }
                self.found[venue.name] = .some(outline)
                self.rebuild()
            }
        }
    }

    /// The floor plan on screen, by its outline: the venues it holds have a plan, and that is
    /// their outline from now on.
    func planShown(_ ring: [CLLocationCoordinate2D], venues: [KnownVenue]) {
        guard ring.count >= 4 else { return }
        var changed = false
        for venue in venues where !venue.isAirport && IndoorViewModel.contains(ring, venue.center) {
            let outline = Outline(ring: ring, hasPlan: true)
            if case .some(.some(let known)) = found[venue.name], known == outline { continue }
            found[venue.name] = .some(outline)
            changed = true
        }
        if changed { rebuild() }
    }

    private func rebuild() {
        let targets = shown.map { venue in (venue, Self.target(for: venue, outline: found[venue.name] ?? nil)) }
        let key = targets.map { venue, outline in
            "\(venue.name)|\(outline.hasPlan)|\(outline.ring.count)|\(outline.ring.first?.latitude ?? 0)"
        }.joined(separator: ";")
        guard key != content.key else { return }
        content = Content(key: key, features: targets.map { Self.feature(venue: $0, outline: $1) })
    }

    /// What a venue's target is: its outline, or a disc of its size where there is none or where
    /// the outline is too small to hit from `minZoom` (a station's entrance hall). Pure, for tests.
    nonisolated static func target(for venue: KnownVenue, outline: Outline?) -> Outline {
        guard let outline, widthInPoints(outline.ring, atZoom: minZoom) >= minimumWidth else {
            return Outline(ring: disc(around: venue.center, radius: venue.radius), hasPlan: outline?.hasPlan ?? false)
        }
        return outline
    }

    /// The target's feature: the venue's name and listed centre (where its card opens), and
    /// which layer it is in.
    nonisolated static func feature(venue: KnownVenue, outline: Outline) -> Feature {
        var ring = outline.ring
        if let first = ring.first, let last = ring.last, first.latitude != last.latitude || first.longitude != last.longitude {
            ring.append(first)
        }
        var feature = Feature(geometry: .polygon(Polygon([ring])))
        feature.identifier = .string(venue.name)
        feature.properties = [
            "name": .string(venue.name),
            "latitude": .number(venue.center.latitude),
            "longitude": .number(venue.center.longitude),
            "plan": .boolean(outline.hasPlan),
        ]
        return feature
    }

    /// A 32-sided stand-in for a venue with no outline on hand.
    nonisolated static func disc(around center: CLLocationCoordinate2D, radius: Double) -> [CLLocationCoordinate2D] {
        let metres = min(max(radius, discRadius.lowerBound), discRadius.upperBound)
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
    nonisolated static func outline(for venue: KnownVenue, in features: [IndoorFeature]) -> Outline? {
        let outlines = IndoorViewModel.venueOutlines(in: features).map(\.footprint)
        if let holding = outlines.filter({ IndoorViewModel.contains($0.coordinates, venue.center) })
            .min(by: { IndoorViewModel.area(of: $0.coordinates) < IndoorViewModel.area(of: $1.coordinates) }) {
            return Outline(ring: holding.coordinates, hasPlan: true)
        }
        return nil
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
/// hit-testing), in the top slot so they are hit before Standard's buildings, and added before
/// the floor plan and places so those are hit before them.
struct VenueTargetLayers: MapboxMaps.MapContent {
    let content: VenueTapTargets.Content

    var body: some MapboxMaps.MapContent {
        GeoJSONSource(id: VenueTapTargets.sourceID)
            .data(.featureCollection(FeatureCollection(features: content.features)))
        FillLayer(id: VenueTapTargets.plannedLayerID, source: VenueTapTargets.sourceID)
            .filter(Exp(.eq) { Exp(.get) { "plan" }; true })
            .fillColor(UIColor.black)
            .fillOpacity(0.004)
            .minZoom(VenueTapTargets.minZoom)
            .maxZoom(MapboxTapSelection.venueTapMaxZoom)
            .slot(.top)
        FillLayer(id: VenueTapTargets.unplannedLayerID, source: VenueTapTargets.sourceID)
            .filter(Exp(.eq) { Exp(.get) { "plan" }; false })
            .fillColor(UIColor.black)
            .fillOpacity(0.004)
            .minZoom(VenueTapTargets.minZoom)
            .maxZoom(VenueTapTargets.unplannedMaxZoom)
            .slot(.top)
    }
}
