import Combine
import CoreLocation
import Foundation
import MapKit
import Observation
import UIKit

/// Decides when the map is looking into a building that has floor plans, and which floor to show.
@MainActor
@Observable
final class IndoorViewModel {
    /// Floor plans only mean something once the building fills a decent part of the screen.
    nonisolated static let maxCameraDistance = IndoorZoomGate.enterDistance
    /// A venue must have this much mapped nearby to be worth switching the map into indoor mode.
    nonisolated static let minimumFeatures = 8

    private(set) var features: [IndoorFeature] = [] {
        didSet { planRevision &+= 1 }
    }
    private(set) var levels: [IndoorLevel] = []
    var selectedLevel: Double? {
        didSet {
            guard selectedLevel != oldValue else { return }
            // A new venue starts on its floor with nothing fading out; within one, the floor
            // just left cross-fades into the new one.
            if oldValue == nil || selectedLevel == nil { planPhase = IndoorPlanLayers.Phase(current: selectedLevel) }
            else { planPhase.show(selectedLevel) }
        }
    }
    /// The floor button's binding: a floor picked by hand also ends a directory row's wait for its
    /// own, whose cell could land seconds later and switch it back. (The device's floor follower sets
    /// `selectedLevel` and leaves it.)
    var pickedLevel: Double? {
        get { selectedLevel }
        set {
            selectedLevel = newValue
            pendingFocus = nil
        }
    }
    /// Which of the plan's two layer sets shows the selected floor (`IndoorPlanLayers.Phase`).
    private(set) var planPhase = IndoorPlanLayers.Phase()
    /// Every place in the venue: Apple's (no floor) merged with OpenStreetMap's (with floors).
    private(set) var pois: [IndoorPOI] = [] {
        didSet { planRevision &+= 1 }
    }
    /// Bumped whenever the plan's shapes or places change, so `planContent` is built once per
    /// change and not on every SwiftUI pass. Observed: a view reading the cached plan must still
    /// redraw when Apple's places arrive after it.
    private(set) var planRevision = 0
    /// The same for the places around an airport.
    private(set) var groundRevision = 0

    nonisolated static let planPrefix = "kova-indoor"
    nonisolated static let venuePrefix = "kova-venue"
    nonisolated static let groundPrefix = "kova-ground"
    @ObservationIgnored private var planCache: (revision: Int, content: IndoorPlanLayers.Content)?
    @ObservationIgnored private var venuePlacesCache: (revision: Int, content: IndoorPlanLayers.Content)?
    @ObservationIgnored private var groundCache: (revision: Int, content: IndoorPlanLayers.Content)?
    /// What the "Browse" button calls the venue — "Grand Central Terminal", "Terminal 4".
    private(set) var venueName: String?
    private(set) var venueCenter: CLLocationCoordinate2D?
    private var applePlaces: [IndoorPOI] = []
    /// Not observed: it changes every frame of a pinch. Nothing drawn depends on it (the plan's
    /// layers thin their own labels by zoom), so a zoom doesn't redraw SwiftUI.
    @ObservationIgnored private var cameraDistance = Double.greatestFiniteMagnitude
    /// The floor most of the venue is on — where places Apple gives no floor for are shown.
    private var mainLevel: Double?
    /// Mapped places with a floor inside a listed venue that has no outline of its own (a mall).
    private var looseFeatures: [IndoorFeature] = []
    private var applePlacesCenter: CLLocation?
    private var placesTask: Task<Void, Never>?
    /// When Apple's places were last redrawn while still arriving.
    @ObservationIgnored private var lastApplePlacesShown = Date.distantPast

    private let service: IndoorMapService

    @ObservationIgnored private var memoryWarning: AnyCancellable?

    init(service: IndoorMapService = IndoorMapService()) {
        self.service = service
        memoryWarning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [service] _ in Task { await service.releaseMemory() } }
        // Each cell is drawn as it lands (a neighbour from R2 while the camera's own cell is still
        // stalled on Overpass), not when the whole batch is done.
        Task { [weak self] in
            await service.onChange { [weak self] in
                Task { @MainActor [weak self] in self?.cellsChanged() }
            }
            // R2's refreshed list answers a cell around the camera differently: load it again.
            await service.onRetry { [weak self] cells in
                Task { @MainActor [weak self] in self?.retry(cells) }
            }
        }
    }

    private func retry(_ cells: Set<IndoorMapService.Cell>) {
        guard let cell = lastCell, let center = latestCenter,
              !cells.isDisjoint(with: [cell] + IndoorMapService.neighbours(of: cell)) else { return }
        loadTask?.cancel()
        loadTask = nil
        cameraChanged(center: center, distance: cameraDistance)
    }

    @ObservationIgnored private var redrawScheduled = false
    /// A same-cell settle's check for a copy gone stale; cancelled when the camera moves on.
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    /// Coalesced: a burst of arrivals is one redraw, of the cells around the camera at that point,
    /// dropped if the camera moves to another cell (or zooms out) while it is worked out.
    private func cellsChanged() {
        guard !redrawScheduled else { return }
        redrawScheduled = true
        Task { [weak self, service] in
            try? await Task.sleep(for: .milliseconds(60))
            guard let self else { return }
            self.redrawScheduled = false
            guard let cell = self.lastCell else { return }
            let generation = self.loadGeneration
            let hood = await service.neighbourhood(in: [cell] + IndoorMapService.neighbours(of: cell))
            guard generation == self.loadGeneration, cell == self.lastCell, let center = self.latestCenter else { return }
            self.apply(hood, around: center, distance: self.cameraDistance)
            await self.refreshAirport(generation: generation)
        }
    }

    /// The whole airport, from what's on hand (bundle, disk, memory; never the network): the
    /// camera's own cells reach about 600 m, and JFK's Terminal 5 is 1 km from Terminal 8. For the
    /// directory and for flying to its rows only; the plan stays the camera's (`neighbourhood`).
    private var airport: Neighbourhood? {
        didSet { directoryRevision &+= 1 }
    }
    @ObservationIgnored private var airportName: String?

    private func refreshAirport(generation: Int) async {
        guard let venue = knownVenue, venue.isAirport, let cell = lastCell, generation == loadGeneration else { return }
        let cells = Self.airportCells(venue)
        // The airport may only have been recognised since the cells were asked for.
        await service.keepOnScreen(cellsInUse(around: cell), order: nextOrder())
        // One at a time, so the camera's own cells never wait behind all of them.
        for cell in cells {
            // Left the airport, or the cells, meanwhile: whoever came after does this again.
            guard !Task.isCancelled, generation == loadGeneration else { return }
            await service.loadStoredOnly(cell)
        }
        guard !Task.isCancelled, generation == loadGeneration else { return }
        let whole = await service.airportNeighbourhood(in: cells)
        guard !Task.isCancelled, generation == loadGeneration, knownVenue?.name == venue.name else { return }
        airportName = venue.name
        if airport?.revision != whole.revision { airport = whole }
    }

    private static func airportCells(_ venue: KnownVenue) -> [IndoorMapService.Cell] {
        IndoorMapService.cells(around: venue.center, within: venue.radius + groundReach)
    }

    /// What the screen draws from: the camera's cell and those around it, and at an airport all of
    /// the airport's, which its directory lists.
    private func cellsInUse(around cell: IndoorMapService.Cell) -> Set<IndoorMapService.Cell> {
        var cells = Set([cell] + IndoorMapService.neighbours(of: cell))
        if let venue = knownVenue, venue.isAirport { cells.formUnion(Self.airportCells(venue)) }
        return cells
    }

    /// Out of range, or no map: no cell is on screen any more.
    private func releaseCells() {
        let order = nextOrder()
        Task { [service] in await service.keepOnScreen([], order: order) }
    }

    /// Numbers what the service is told is on screen, so it can tell the latest.
    private func nextOrder() -> Int { cellsOrder += 1; return cellsOrder }
    @ObservationIgnored private var cellsOrder = 0
    private var loadTask: Task<Void, Never>?
    private var lastCell: IndoorMapService.Cell?
    /// Whether the current cell's load asked for the airport's surroundings; turning true in the
    /// same cell (the airport recognised from Mapbox's tiles after the cell loaded) loads again.
    private var lastLandside = false
    private var loadGeneration = 0
    private(set) var isLoadingDirectory = false
    private var venueID: Int64?
    private var venueBoundary: [CLLocationCoordinate2D] = []

    /// The outline of the floor plan on screen, for the venues' tap targets
    /// (`VenueTapTargets.planShown`); nil with no plan of ours drawn.
    var shownPlanOutline: [CLLocationCoordinate2D]? {
        venueID != nil && drawsOwnFloorPlan && venueBoundary.count >= 4 ? venueBoundary : nil
    }

    /// Whether the floor plan on screen holds `point` at `zoom`: inside any of its outlines (every
    /// wing, not only the largest), from where its floors take taps. A building tapped there is
    /// the plan's, between its rooms, and opens nothing.
    func planHolds(_ point: CLLocationCoordinate2D, zoom: Double) -> Bool {
        guard zoom >= IndoorPlanLayers.takesTapsFrom, shownPlanOutline != nil else { return false }
        return Self.holds(point, outlines: Self.planOutlines(features: features, level: selectedLevel, boundary: venueBoundary))
    }

    /// The outlines a building tap counts as the plan's on `level`: the footprints mapped on it
    /// (or on every floor), as the footprint's tap layer has them; the venue's boundary only
    /// when the plan has no footprints at all. Pure, for tests.
    nonisolated static func planOutlines(features: [IndoorFeature], level: Double?,
                                         boundary: [CLLocationCoordinate2D]) -> [[CLLocationCoordinate2D]] {
        let footprints = features.filter { $0.kind == .footprint && $0.coordinates.count >= 3 }
        guard !footprints.isEmpty else { return boundary.count >= 3 ? [boundary] : [] }
        guard let level else { return [] }
        return footprints.filter { $0.levels.isEmpty || $0.levels.contains(level) }.map(\.coordinates)
    }

    /// The venue's outline and the other outlines that are part of its plan: those overlapping
    /// it (a wing, a concourse building), not a separate building nearby. Pure, for tests.
    nonisolated static func planFootprints(of venue: IndoorFeature, among all: [IndoorFeature]) -> [IndoorFeature] {
        let ring = venue.coordinates
        let wings = all.filter { other in
            other.kind == .footprint && other.id != venue.id && other.coordinates.count >= 3
                // Never one bigger than the venue (a mall's copy of itself): the slab stays the venue's.
                && area(of: other.coordinates) < area(of: ring)
                // A point surely inside it lies in the venue: a neighbour sharing a wall has
                // corners on the venue's edge, where a corner test could go either way.
                && MapboxTapSelection.interiorPoint(of: [other.coordinates]).map { contains(ring, $0) } == true
        }
        return [venue] + wings
    }

    /// Whether any of `outlines` (with at least a triangle) holds `point`. Pure, for tests.
    nonisolated static func holds(_ point: CLLocationCoordinate2D, outlines: [[CLLocationCoordinate2D]]) -> Bool {
        outlines.contains { $0.count >= 3 && contains($0, point) }
    }

    /// A venue's outline from what is stored for its cell and the ones around it (bundled or
    /// already on disk; never the network), for its tap target (`VenueTapTargets`).
    func storedOutline(for venue: KnownVenue) async -> [CLLocationCoordinate2D]? {
        let cell = IndoorMapService.Cell(venue.center)
        let cells = [cell] + IndoorMapService.neighbours(of: cell)
        let features = await service.storedFeatures(in: cells)
        return await Task.detached(priority: .utility) { VenueTapTargets.outline(for: venue, in: features) }.value
    }
    /// Not observed: it changes with every camera move. What the screen needs from it is read
    /// through `reportIsNearby`.
    @ObservationIgnored private var latestCenter: CLLocationCoordinate2D? {
        didSet { refreshReportIsNearby() }
    }

    /// True while there's a venue under the camera worth drawing.
    var isShowing: Bool { !levels.isEmpty && selectedLevel != nil }

    /// Set once Apple's places for this venue have come back (or failed to).
    private(set) var applePlacesLoaded = false

    /// MapKit draws Apple's own indoor venues for any app — the building, every shop, gate and
    /// restroom with Apple's icons and label thinning — as long as the map's points of interest
    /// aren't switched off. Where Apple has mapped the venue (it answers with plenty of places
    /// inside it), that *is* Apple Maps' indoor view, so nothing of ours should cover it.
    var appleDrawsVenue: Bool { applePlaces.count >= Self.appleVenueMinimumPlaces }
    static let appleVenueMinimumPlaces = 12

    /// Our OpenStreetMap floor plan, only where the map doesn't already draw the venue: Apple's
    /// mapped venues on MapKit (waiting for Apple's answer so a mapped terminal doesn't flash our
    /// version first), the airports Mapbox has floor plans for on Mapbox.
    var drawsOwnFloorPlan: Bool {
        switch IndoorRendering.current {
        case .appleMapKit: isShowing && applePlacesLoaded && !appleDrawsVenue
        case .mapboxAirports:
            // Once the map has said which buildings Mapbox maps here, that decides. Until then
            // ours waits at any airport, so neither JFK nor SFO (listed without a Mapbox plan, but
            // Mapbox has one) flashes our plan before Mapbox's tiles arrive.
            isShowing && !(currentMapboxReport.map { _ in mapboxDrawsPlan } ?? (knownVenue?.isAirport ?? false))
        }
    }

    /// Centres of the buildings Mapbox has floor plans for in the loaded tiles, set by the map on
    /// each idle; nil until it has reported since the camera came close. An empty list means
    /// Mapbox has nothing here (or its tiles failed), and our plan draws.
    var mapboxStructureCenters: [CLLocationCoordinate2D]? = nil {
        didSet { assignMapboxBuildings() }
    }
    /// Where the camera was when Mapbox last reported. A report from more than a kilometre away
    /// (a search fly-to from a city block to JFK) says nothing about here: it counts as no report.
    var mapboxReportCenter: CLLocationCoordinate2D? {
        didSet { refreshReportIsNearby() }
    }
    /// Whether Mapbox's last report was taken within a kilometre of the camera. Kept as its own
    /// value, written only when the answer changes: the camera centre moves several times a
    /// second while the map follows the dot, and the screen reading it re-ran on every move.
    private var reportIsNearby = false

    private func refreshReportIsNearby() {
        var nearby = false
        if let at = mapboxReportCenter, let here = latestCenter {
            nearby = CLLocation(latitude: at.latitude, longitude: at.longitude)
                .distance(from: CLLocation(latitude: here.latitude, longitude: here.longitude)) <= 1_000
        }
        if nearby != reportIsNearby { reportIsNearby = nearby }
    }

    private var currentMapboxReport: [CLLocationCoordinate2D]? {
        guard let centers = mapboxStructureCenters, reportIsNearby else { return nil }
        return centers
    }

    /// Whether Mapbox draws a plan of *this* venue. Whatever the venue list says, two plans must
    /// never draw over each other: SFO is listed without a Mapbox plan, yet on 2026-11-22 Mapbox's
    /// tiles had one and ours drew on top of it. Each Mapbox building is given to one of our
    /// outlines (`outline(coveredByStructureAt:among:)`), so a mapped concourse next door doesn't
    /// switch off the plan of one Mapbox doesn't have.
    var mapboxDrawsPlan: Bool {
        guard let venueID, currentMapboxReport != nil else { return false }
        // Mapbox drawing rooms inside the venue settles it, whichever outline its building's
        // centre went to (a concourse of a terminal mapped in parts).
        return mapboxRendersInVenue == true || mapboxCoveredOutlines.contains(venueID)
    }

    /// Whether Mapbox's floor plan draws a room at one of the venue's probe points: nil until
    /// first answered for this venue. Only a definite answer replaces it: one with no point on
    /// screen (a fly-to the end of a pier) or a failed query leaves the last one standing, and so
    /// does a floor change until the new floors are asked. So a venue Mapbox was seen drawing
    /// never has ours drawn over it while the next answer is on its way.
    private(set) var mapboxRendersInVenue: Bool?
    /// A few points well inside the venue's outline, to ask the map about (`mapboxProbe`).
    private var venueProbePoints: [CLLocationCoordinate2D] = []
    /// The Mapbox floors drawn now, as last told (`mapboxFloorsChanged`): an answer asked on other
    /// floors is about rooms no longer drawn.
    @ObservationIgnored private var drawnMapboxFloorIDs: [String]?

    /// What to ask the map about the venue showing, with the Mapbox floors drawn now.
    func mapboxProbe(floorIDs: [String]) -> MapboxIndoorProbe? {
        guard let venueID, !venueProbePoints.isEmpty, isAtAirport else { return nil }
        return MapboxIndoorProbe(venueID: venueID, points: venueProbePoints, floorIDs: floorIDs)
    }

    func mapboxProbeAnswered(_ probe: MapboxIndoorProbe, drawn: Bool?) {
        // About this venue as it is now: its id, the points asked and the floors drawn.
        guard probe.venueID == venueID, probe.points.map(\.latitude) == venueProbePoints.map(\.latitude),
              probe.points.map(\.longitude) == venueProbePoints.map(\.longitude),
              drawnMapboxFloorIDs.map({ $0 == probe.floorIDs }) ?? true,
              let drawn, drawn != mapboxRendersInVenue else { return }
        mapboxRendersInVenue = drawn
    }

    /// Mapbox's floors changed: an answer still on its way about the old floors is dropped when
    /// it lands. The last definite answer stands until the new floors are asked (the probe
    /// changes with them, so it's asked at once).
    func mapboxFloorsChanged(to floorIDs: [String]) {
        drawnMapboxFloorIDs = floorIDs
    }

    /// The outline's label point and points a fifth of the way in from its corners, each kept
    /// only when inside the outline (a concave terminal's corners can point outside it).
    nonisolated static func probePoints(in ring: [CLLocationCoordinate2D], limit: Int = 6) -> [CLLocationCoordinate2D] {
        guard ring.count >= 4 else { return [] }
        let middle = labelPoint(of: ring)
        let corners = Array(ring.dropLast())
        let step = max(1, corners.count / max(1, limit - 1))
        var points = [middle]
        for index in stride(from: 0, to: corners.count, by: step) where points.count < limit {
            let corner = corners[index]
            let point = CLLocationCoordinate2D(latitude: corner.latitude + (middle.latitude - corner.latitude) * 0.2,
                                               longitude: corner.longitude + (middle.longitude - corner.longitude) * 0.2)
            if contains(ring, point) { points.append(point) }
        }
        let inside = contains(ring, middle) ? points : Array(points.dropFirst())
        // A very concave outline (LGA's Terminal C) can have its middle and every pulled-in corner
        // outside it: the spans across it along a few parallels always give points inside.
        guard inside.count < 3 else { return inside }
        return inside + scanlinePoints(in: ring).prefix(max(0, limit - inside.count))
    }

    /// The middle of the widest span across the ring along each of a few parallels: inside it by
    /// the even–odd rule, however concave the outline.
    nonisolated static func scanlinePoints(in ring: [CLLocationCoordinate2D], lines: Int = 5) -> [CLLocationCoordinate2D] {
        let latitudes = ring.map(\.latitude)
        guard ring.count >= 4, let low = latitudes.min(), let high = latitudes.max(), high > low else { return [] }
        var points: [CLLocationCoordinate2D] = []
        for line in 1...lines {
            let latitude = low + (high - low) * Double(line) / Double(lines + 1)
            var crossings: [Double] = []
            for (a, b) in zip(ring, Array(ring.dropFirst()) + [ring[0]]) where (a.latitude > latitude) != (b.latitude > latitude) {
                crossings.append(a.longitude + (latitude - a.latitude) / (b.latitude - a.latitude) * (b.longitude - a.longitude))
            }
            crossings.sort()
            var widest: (west: Double, east: Double)?
            for index in stride(from: 0, to: crossings.count - 1, by: 2) {
                let span = (west: crossings[index], east: crossings[index + 1])
                if span.east - span.west > (widest.map { $0.east - $0.west } ?? -1) { widest = span }
            }
            guard let widest else { continue }
            let point = CLLocationCoordinate2D(latitude: latitude, longitude: (widest.west + widest.east) / 2)
            if contains(ring, point) { points.append(point) }
        }
        return points
    }

    /// Which of our outlines the reported Mapbox buildings are, worked out when the report or the
    /// outlines change rather than on every read of `mapboxDrawsPlan` (each render).
    private(set) var mapboxCoveredOutlines: Set<Int64> = []

    private func assignMapboxBuildings() {
        // A Mapbox building covers the outline its centre goes to, and the same building mapped
        // again under the same name (`sameBuilding`).
        let covered = Set((mapboxStructureCenters ?? []).compactMap {
            Self.outline(coveredByStructureAt: $0, among: buildingOutlines, hulls: neighbourhood.hulls)
        }.flatMap { neighbourhood.sameBuilding[$0] ?? [$0] })
        if covered != mapboxCoveredOutlines { mapboxCoveredOutlines = covered }
    }

    /// Whether a Mapbox building's centre can be this outline's: inside the outline's convex hull
    /// or within 60 m of it. The hull, not the outline: Mapbox gives one centre per building, and a
    /// concave terminal's centre is outside its own walls (JFK Terminal 4's area centroid is 89 m
    /// outside its outline, DFW Terminal C's up to 119 m), so on the outline alone both plans drew.
    nonisolated static func mapboxCovers(structureCenter: CLLocationCoordinate2D, boundary: [CLLocationCoordinate2D]) -> Bool {
        guard boundary.count >= 4 else { return false }
        let hull = convexHull(boundary)
        guard hull.count >= 3 else { return false }
        return contains(hull, structureCenter) || boundaryDistance(hull, to: structureCenter) < 60
    }

    /// The one outline a Mapbox building stands for, among every terminal and station outline in
    /// the loaded cells: a terminal before a station (Mapbox maps terminals), then one whose walls
    /// hold the centre, then the nearest hull, then the smaller building. Two concourses side by
    /// side: the centre is inside one of them, so only that one hands its plan to Mapbox.
    nonisolated static func outline(coveredByStructureAt center: CLLocationCoordinate2D, among outlines: [IndoorFeature],
                                    hulls: [Int64: [CLLocationCoordinate2D]] = [:]) -> Int64? {
        let candidates = outlines.compactMap { outline -> (id: Int64, rank: [Double])? in
            guard outline.coordinates.count >= 4 else { return nil }
            let hull = hulls[outline.id] ?? convexHull(outline.coordinates)
            guard hull.count >= 3 else { return nil }
            let hullDistance = contains(hull, center) ? 0 : boundaryDistance(hull, to: center)
            guard hullDistance < 60 else { return nil }
            let inside = contains(outline.coordinates, center)
            return (outline.id, [outline.subtype == "terminal" ? 0 : 1, inside ? 0 : 1, hullDistance, area(of: outline.coordinates)])
        }
        return candidates.min { $0.rank.lexicographicallyPrecedes($1.rank) }?.id
    }

    /// Andrew's monotone chain, on raw degrees: scaling longitude doesn't change which points are
    /// on the hull. Counter-clockwise, not closed.
    nonisolated static func convexHull(_ ring: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        let points = ring.sorted { $0.longitude == $1.longitude ? $0.latitude < $1.latitude : $0.longitude < $1.longitude }
        guard points.count >= 3 else { return points }
        func cross(_ o: CLLocationCoordinate2D, _ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
            (a.longitude - o.longitude) * (b.latitude - o.latitude) - (a.latitude - o.latitude) * (b.longitude - o.longitude)
        }
        var lower: [CLLocationCoordinate2D] = [], upper: [CLLocationCoordinate2D] = []
        for point in points {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], point) <= 0 { lower.removeLast() }
            lower.append(point)
        }
        for point in points.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], point) <= 0 { upper.removeLast() }
            upper.append(point)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }

    /// The listed venue under the camera — what "Browse" offers even where OpenStreetMap has no
    /// floor plan to find it by.
    private(set) var knownVenue: KnownVenue?

    /// "JFK", "Brookfield Pl" — nil when there's no venue to browse.
    var browseTitle: String? {
        if let knownVenue { return knownVenue.shortName }
        guard isShowing, let venueName else { return nil }
        return IndoorBrowseButton.shortName(venueName)
    }

    var directoryTitle: String { knownVenue?.name ?? venueName ?? "Directory" }

    /// This venue's levels against the floors its addresses state (`StatedFloor.calibratedOffset`),
    /// nil when its places don't settle it. Worked out from the building showing; at an airport
    /// the directory's rows from other terminals are labelled by it too, which holds while an
    /// airport numbers its floors one way throughout.
    private(set) var statedFloorOffset: Double?

    /// Whether level 0 reads as the sign's "Level 1", in the floor button and the directory alike:
    /// settled by the venue's own places when they can, else by how the country counts
    /// (`VenueFloorSigns.groundIsOne`) and whether the venue has a floor 0. Nil with no plan to
    /// tell by: the directory then goes by its own rows.
    var directoryCountsFromZero: Bool? {
        if let statedFloorOffset { return statedFloorOffset == -1 }
        guard let place = venueCenter ?? knownVenue?.center else { return nil }
        guard VenueFloorSigns.groundIsOne(at: place) else { return false }
        guard venueID != nil else { return nil }
        // An airport numbers its floors one way throughout, whichever terminal is showing.
        return levels.contains { $0.value == 0 }
            || (isAtAirport && (nearbyGates + nearbyPlaces).contains { !$0.floorIsGuess && $0.floors.contains(0) })
    }

    /// The floors as the button shows them, by their signs or counted as the directory counts.
    private func nameLevels() {
        guard let venueID else { return }
        let signs = neighbourhood.floorNames[venueID] ?? [:]
        let purposes = VenueFloorSigns.venue(in: venueBoundary)?.purposes ?? [:]
        let names = Self.shownNames(signs: signs, floors: levels.map(\.value), countsFromZero: directoryCountsFromZero ?? false)
        let named = levels.map { IndoorLevel(value: $0.value, name: names[$0.value], purpose: purposes[$0.value]) }
        if named != levels { levels = named }
    }

    /// `signs`, and the ground floor and those above it counted from 1 where the venue counts so
    /// (`StatedFloor.label` words the directory's rows the same way).
    nonisolated static func shownNames(signs: [Double: String], floors: [Double], countsFromZero: Bool) -> [Double: String] {
        guard countsFromZero else { return signs }
        let counted = floors.filter { $0 >= 0 && signs[$0] == nil }.map { ($0, IndoorLevel(value: $0 + 1).label) }
        return signs.merging(counted) { sign, _ in sign }
    }

    /// Airport gates from OpenStreetMap, drawn as Apple's yellow tags over Apple's own venue:
    /// MapKit draws the terminal and its shops for apps, but not the gates.
    var gateTags: [IndoorPOI] {
        // Mapbox's airport floor plans carry their own gates.
        guard IndoorRendering.current == .appleMapKit, knownVenue != nil || isShowing, !drawsOwnFloorPlan else { return [] }
        return nearbyGates
    }
    /// Every named gate in the loaded map cells, whichever terminal outline it falls in.
    private(set) var nearbyGates: [IndoorPOI] = [] {
        didSet { directoryRevision &+= 1 }
    }
    /// Bumped with each part of the directory that `planRevision` and `groundRevision` don't cover.
    private var directoryRevision = 0
    @ObservationIgnored private var directoryCache: (key: [Int], rows: [IndoorPOI])?

    /// The named places of every terminal in the loaded cells, those with no mapped floor included
    /// (`Neighbourhood.places`): an airport's directory covers the airport, not only the terminal
    /// the camera is over.
    private(set) var nearbyPlaces: [IndoorPOI] = [] {
        didSet { directoryRevision &+= 1 }
    }
    /// The terminal showing, as the directory's rows name theirs.
    private(set) var currentTerminal: String?

    /// Outside the terminals: garages and lots, rental cars, AirTrain and rail stations, bus
    /// stations, taxi ranks and pick-up curbs, from every loaded cell. Only airports show them
    /// (`groundContent`, while `isNearAirport`); a taxi rank on a city street isn't a venue's.
    private(set) var groundPlaces: [IndoorPOI] = [] {
        didSet { groundRevision &+= 1 }
    }

    /// Whether the camera is at an airport: listed, or found from Mapbox's terminal names.
    var isAtAirport: Bool { knownVenue?.isAirport ?? false }

    /// How far past an airport's own radius its ground places still show: rail stations,
    /// economy lots and rental centres sit beyond the terminals (EWR's rail station is 1.9 km
    /// from the centre, ATL's Park-Ride Lot C 2.1 km).
    static let groundReach = 700.0

    /// The airport whose surroundings the camera is over: the one it's in, or a listed one whose
    /// radius plus `groundReach` covers the camera centre.
    private(set) var nearbyAirport: KnownVenue?
    var isNearAirport: Bool { nearbyAirport != nil }

    /// The directory: the terminal's places, plus how to get in and out at an airport.
    var directoryPOIs: [IndoorPOI] {
        guard isAtAirport else { return pois }
        // Matching every gate and place of an airport by name takes a while, and the map screen asks
        // on each pass while the directory or a place's card is up.
        let key = [planRevision, groundRevision, directoryRevision]
        if let directoryCache, directoryCache.key == key { return directoryCache.rows }
        let rows = if let airport {
            Self.directoryRows(pois: pois, gates: airport.gates.map(\.gate), ground: airport.ground, places: airport.places)
        } else {
            Self.directoryRows(pois: pois, gates: nearbyGates, ground: groundPlaces, places: nearbyPlaces)
        }
        directoryCache = (key, rows)
        return rows
    }

    /// An airport's directory: one row per physical gate, from every gate in the loaded cells
    /// (`airportGates`, terminal-qualified where a name repeats), the terminal's other places,
    /// then the ways in and out, one row per name and kind. A gate row from the terminal's own
    /// places (OSM, or Apple's twin of one) gives way to the canonical row for the same gate:
    /// same name, within 150 m. An Apple gate with no mapped twin stays. `places` are the rest of
    /// the airport's (`airportPlaces`), each giving way to a row already there for the same place.
    static func directoryRows(pois: [IndoorPOI], gates: [IndoorPOI], ground: [IndoorPOI], places: [IndoorPOI] = []) -> [IndoorPOI] {
        func base(_ name: String) -> String { name.components(separatedBy: " · ").first ?? name }
        let own = pois.filter { poi in
            guard poi.category == .gate else { return true }
            let here = CLLocation(latitude: poi.coordinate.latitude, longitude: poi.coordinate.longitude)
            return !gates.contains { gate in
                sameName(base(gate.name), base(poi.name))
                    && CLLocation(latitude: gate.coordinate.latitude, longitude: gate.coordinate.longitude).distance(from: here) < 150
            }
        }
        // The terminal showing has its own rows (with Apple's names and floors): the same place from
        // the airport-wide list isn't repeated. An Apple row stands for one mapped place, the
        // nearest: the next Hudson along is another.
        let byName = Dictionary(grouping: places, by: { nameKey($0.name) })
        var taken = Set<String>()
        // Rows that know their mapped place claim it first; then the listings with none on a mapped
        // floor take the nearest left.
        var unmatched: [IndoorPOI] = []
        for row in own {
            let namesakes = byName[nameKey(row.name)] ?? []
            if row.id.hasPrefix("osm:") {
                for twin in namesakes where isMappedTwice(row, twin) { taken.insert(twin.id) }
            } else if let id = row.mappedID, namesakes.contains(where: { $0.id == id }) {
                taken.insert(id)
            } else {
                unmatched.append(row)
            }
        }
        for row in unmatched {
            if let twin = mappedTwin(of: row, among: (byName[nameKey(row.name)] ?? []).filter { place in
                // One kept apart from it for its stated floor is another branch (#251).
                !taken.contains(place.id) && (row.statedFloor == nil || place.floors.isEmpty || !Set(row.floors).isDisjoint(with: place.floors))
            }) {
                taken.insert(twin.id)
            }
        }
        let others = own + places.filter { !taken.contains($0.id) }
        // One row per name, kind and line: two "Taxi" ranks are one entry to look up, but Newark's
        // AirTrain stop and the railway station of the same name are two.
        func entry(_ poi: IndoorPOI) -> String { "\(poi.category.rawValue)|\(poi.name)|\(poi.detail ?? "")" }
        var listed = Set((others + gates).map(entry))
        return gates + others + ground.filter { listed.insert(entry($0)).inserted }
    }

    /// The mapped place an Apple listing is: the nearest of its name within 60 m. The nearest, not
    /// the first: JFK's Terminal 4 has two Eatalys 20 m apart.
    /// Not one on another floor than its address states (`numbering`): that is another branch of it (#251).
    nonisolated static func mappedTwin(of place: IndoorPOI, among mapped: [IndoorPOI], numbering: FloorNumbering = .unknown) -> IndoorPOI? {
        mapped.lazy
            .filter { isWithin(60, $0.coordinate, place.coordinate) }
            .map { (poi: $0, distance: metres(from: $0.coordinate, to: place.coordinate)) }
            .filter { $0.distance < 60 }
            .filter { sameName(unqualified($0.poi.name), place.name) }
            .filter { numbering.allows($0.poi.floors, stated: place.statedFloor) }
            .map { (poi: $0.poi, rank: (numbering.prefers($0.poi.floors, stated: place.statedFloor) ? 0 : 1, $0.distance)) }
            .min { $0.rank < $1.rank }?.poi
    }

    /// The mapped stores a mall's listings stand for when Apple pins them more than 60 m away: Seabrook Commons'
    /// Yankee Candle is listed at the shopping center's street address, on the Walmart, 250 m from the store (#218).
    /// Only where the name is listed once and mapped once (two Starbucks are two), the pin is an address's and not
    /// a store's own (`addressPins`), and the listing's address doesn't name another floor: what Apple pins at a
    /// spot of its own may be a second branch OpenStreetMap doesn't have (#228). Nor may the pin be in a store that
    /// often has a branch of it inside (`branchesInside`). By the listing's index.
    nonisolated static func misplacedTwins(of places: [IndoorPOI], matched: [IndoorPOI?], addressPins: Set<Int>, branchesInside: Set<Int> = [],
                                           among mappedByName: [String: [IndoorPOI]], numbering: FloorNumbering = .unknown) -> [Int: IndoorPOI] {
        let listed = Dictionary(grouping: places.indices) { nameKey(places[$0].name) }
        var twins: [Int: IndoorPOI] = [:]
        for (key, indices) in listed where !key.isEmpty && indices.count == 1 {
            guard matched[indices[0]] == nil, addressPins.contains(indices[0]), !branchesInside.contains(indices[0]), let mapped = mappedByName[key], mapped.count == 1,
                  !IndoorPOI.genericNames.contains(places[indices[0]].name.lowercased()) else { continue }
            guard numbering.allows(mapped[0].floors, stated: places[indices[0]].statedFloor) else { continue }
            twins[indices[0]] = mapped[0]
        }
        return twins
    }

    /// "Gate 1 · Terminal 7" is Apple's "Gate 1".
    nonisolated private static func unqualified(_ name: String) -> String {
        name.components(separatedBy: " · ").first ?? name
    }

    /// Mapped places by the name `mappedTwin` goes by, each name spelled out once: comparing
    /// every listing with every mapped place, on the main thread, held up the map over a big
    /// airport.
    nonisolated static func twinsByName(_ mapped: [IndoorPOI]) -> [String: [IndoorPOI]] {
        Dictionary(grouping: mapped) { nameKey(unqualified($0.name)) }
    }

    /// One place mapped twice: the same element, or the same name a shopfront away. Two mapped
    /// further apart are two (JFK has a Hudson 26 m from a Hudson).
    nonisolated static func isMappedTwice(_ a: IndoorPOI, _ b: IndoorPOI) -> Bool {
        a.id == b.id || (sameName(a.name, b.name) && metres(from: a.coordinate, to: b.coordinate) < duplicateReach)
    }

    /// The venue's plan, every floor of it, as the map's layers draw it: built once per change of
    /// shapes or places, then only filtered by floor (`IndoorPlanLayers`).
    func planContent(isDark: Bool) -> IndoorPlanLayers.Content {
        // An airport tints and names rooms differently, and can be recognised after the plan is set.
        let revision = planRevision &* 4 &+ (isDark ? 1 : 0) &+ (isAtAirport ? 2 : 0)
        if let planCache, planCache.revision == revision { return planCache.content }
        // Keep unfloored outlines out of venue selection, floor votes and POI matching.
        let context = features.contains { $0.kind == .footprint && $0.subtype == "mall" }
            ? neighbourhood.planContext.filter { Self.isInside(venueBoundary, $0) } : []
        // Chosen by its property line: the mall buildings mapped inside it are its floor.
        let buildings = features.contains { $0.kind == .footprint && $0.isSite }
            ? neighbourhood.buildings.filter { $0.subtype == "mall" && !$0.isSite && Self.isInside(venueBoundary, $0) } : []
        let content = IndoorPlanLayers.content(features: features, pois: pois, isAirport: isAtAirport, isDark: isDark,
                                               context: context, buildings: buildings,
                                               key: "\(venueID ?? 0)-\(revision)", prefix: Self.planPrefix)
        planCache = (revision, content)
        return content
    }

    /// A listed venue with no plan: its places on the map, with no floor to filter by.
    func venuePlacesContent(isDark: Bool) -> IndoorPlanLayers.Content {
        let revision = planRevision &* 4 &+ (isDark ? 1 : 0) &+ (isAtAirport ? 2 : 0)
        if let venuePlacesCache, venuePlacesCache.revision == revision { return venuePlacesCache.content }
        let content = IndoorPlanLayers.content(features: [], pois: pois, isAirport: isAtAirport,
                                               isDark: isDark, key: "venue-\(revision)", prefix: Self.venuePrefix,
                                               everyFloor: true)
        venuePlacesCache = (revision, content)
        return content
    }

    /// Garages, stations, curbs and rental cars around an airport.
    func groundContent(isDark: Bool) -> IndoorPlanLayers.Content {
        let revision = groundRevision &* 2 &+ (isDark ? 1 : 0)
        if let groundCache, groundCache.revision == revision { return groundCache.content }
        let content = IndoorPlanLayers.content(features: [], pois: groundPlaces, isAirport: true, isDark: isDark,
                                               key: "ground-\(revision)", prefix: Self.groundPrefix, everyFloor: true)
        groundCache = (revision, content)
        return content
    }

    /// The place a tap on the map's indoor layers picked, by its id.
    func place(withID id: String) -> IndoorPOI? {
        pois.first { $0.id == id } ?? groundPlaces.first { $0.id == id } ?? nearbyGates.first { $0.id == id }
    }

    /// A listed venue with no floor plan to draw (a mall, an outdoor district, a theme park, an
    /// airport Mapbox doesn't map): its shops, restaurants and rides go straight on the map, the
    /// way Apple Maps and Google Maps name every storefront once you're close.
    var drawsVenuePlaces: Bool { knownVenue != nil && !isShowing && !pois.isEmpty }

    var currentLevel: IndoorLevel? {
        selectedLevel.map { value in levels.first { $0.value == value } ?? IndoorLevel(value: value) }
    }

    /// An airport the map found on its own from Mapbox's floor plans (see
    /// `KnownVenue.airport(fromStructureName:center:)`), used when the directory has no entry.
    var airportHint: KnownVenue? {
        didSet {
            guard airportHint != oldValue, let center = latestCenter else { return }
            // Recognising the airport can make the cell want its surroundings: go again now
            // rather than at the next camera move.
            cameraChanged(center: center, distance: cameraDistance)
        }
    }

    private func updateKnownVenue(center: CLLocationCoordinate2D) {
        let inside = zoomGate.isActive
        let venue = inside ? (IndoorZoomGate.venue(at: center, current: knownVenue, in: VenueDirectory.shared.venues) ?? airportHint) : nil
        if venue != knownVenue { knownVenue = venue }
        // Another airport, or none: the last one's directory isn't this one's.
        if self.airport != nil, venue?.name != airportName { self.airport = nil }
        let airport = !inside ? nil
            : (venue?.isAirport == true ? venue : KnownVenue.airport(near: center, reach: Self.groundReach))
        if airport != nearbyAirport { nearbyAirport = airport }
    }

    /// Inside or out, with hysteresis (`IndoorZoomGate`): read by the map screen instead of
    /// comparing the camera with `maxCameraDistance` itself.
    @ObservationIgnored private(set) var zoomGate = IndoorZoomGate()
    var isInIndoorRange: Bool { zoomGate.isActive }
    /// Whether the plan is actually visible (`IndoorZoomGate.planShown`): the floor picker shows,
    /// and answers, only then. Changes on crossings only, so a pinch doesn't redraw SwiftUI.
    private(set) var isPlanShown = false
    /// The map's height in points, for turning a camera distance back into the zoom it drew.
    @ObservationIgnored var viewportHeight = 844.0
    private func updatePlanShown(distance: Double, latitude: Double) {
        let shown = zoomGate.isActive && IndoorZoomGate.planShown(distance: distance, latitude: latitude,
                                                                  viewportHeight: viewportHeight, wasShown: isPlanShown)
        if shown != isPlanShown { isPlanShown = shown }
    }
    @ObservationIgnored private var lastLiveUpdate = Date.distantPast
    /// When the camera last moved under a gesture or animation: a partial redraw of Apple's
    /// places waits for it to settle, so a plan rebuild never lands mid-pinch.
    @ObservationIgnored private var lastCameraMotion = Date.distantPast

    /// The camera mid-move (`MapboxMapSurface.onLiveCamera`): passed on a few times a second, and
    /// at once when it crosses into or out of indoor range, so a venue comes up while you are
    /// still zooming in, as Apple Maps does, and goes when you zoom out.
    func cameraMoving(center: CLLocationCoordinate2D, distance: Double, now: Date = Date()) {
        lastCameraMotion = now
        // Measured against the gate the settled camera also moves, so the two never disagree.
        let isClose = zoomGate.wouldBeActive(distance: distance)
        let crossed = isClose != zoomGate.isActive
        updatePlanShown(distance: distance, latitude: center.latitude)
        // Far out there is nothing to load or draw: only the crossing back in matters.
        guard crossed || (isClose && now.timeIntervalSince(lastLiveUpdate) >= Self.liveCameraInterval) else { return }
        lastLiveUpdate = now
        cameraChanged(center: center, distance: distance)
    }

    nonisolated static let liveCameraInterval: TimeInterval = 0.3

    func cameraChanged(center: CLLocationCoordinate2D, distance: Double) {
        // The settled camera counts too: a route preview sends no live camera.
        lastCameraMotion = Date()
        cameraDistance = distance
        zoomGate.update(distance: distance)
        updatePlanShown(distance: distance, latitude: center.latitude)
        updateKnownVenue(center: center)
        latestCenter = center
        guard zoomGate.isActive else {
            loadGeneration += 1
            loadTask?.cancel()
            loadTask = nil
            isLoadingDirectory = false
            refreshTask?.cancel()
            lastCell = nil
            reset()
            if !groundPlaces.isEmpty { groundPlaces = [] }
            groundCache = nil
            if !nearbyPlaces.isEmpty { nearbyPlaces = [] }
            if airport != nil { airport = nil }
            // Coming back to the same cells applies them afresh (ground places were just cleared).
            neighbourhood = .empty
            if mapboxStructureCenters != nil { mapboxStructureCenters = nil }
            if mapboxReportCenter != nil { mapboxReportCenter = nil }
            // Out of range: no cell is on screen any more.
            releaseCells()
            return
        }
        let cell = IndoorMapService.Cell(center)
        let landside = isNearAirport
        if cell != lastCell || loadTask == nil || landside != lastLandside {
            lastCell = cell
            lastLandside = landside
            loadGeneration += 1
            let generation = loadGeneration
            loadTask?.cancel()
            refreshTask?.cancel()
            isLoadingDirectory = true
            // Numbered now, not when the task runs: one called off before it starts would otherwise
            // number itself after the camera (or `stop()`) that called it off.
            let inUse = cellsInUse(around: cell), order = nextOrder()
            loadTask = Task { [service] in
                let neighbours = IndoorMapService.neighbours(of: cell)
                // Before any of them loads, so a memory warning can't take one straight back.
                await service.keepOnScreen(inUse, order: order)
                guard !Task.isCancelled else { return }
                // Whatever's on hand (memory, disk, bundle), for this cell and the ones around it,
                // shows straight away, while the network or the airport's surroundings load.
                await service.loadStoredOnly(cell)
                for neighbour in neighbours where !Task.isCancelled { await service.loadStoredOnly(neighbour) }
                // Off the bundled core, a venue's other cells come from the CDN (Overpass is asked
                // for the camera's cell only), a few at a time, alongside the camera's own cell; each
                // is drawn as it lands (`cellsChanged`).
                async let cdnNeighbours: Void = service.loadNeighboursFromCDN(neighbours)
                // Draws whatever is on hand for the cell and its neighbours: over an airport road
                // whose own cell has nothing (or failed), the bundled terminal next door still shows;
                // and over open water nothing is on hand, which clears the terminal just left (the
                // service never lets go of a cell on screen, so empty really means nothing near).
                @MainActor func show() async {
                    // Worked out on the service's actor, off the main thread, and only again
                    // when these cells' contents change.
                    let hood = await service.neighbourhood(in: [cell] + neighbours)
                    // Checked after the read: a pan or zoom-out during it supersedes this load.
                    guard !Task.isCancelled, generation == self.loadGeneration,
                          let currentCenter = self.latestCenter else { return }
                    self.apply(hood, around: currentCenter, distance: self.cameraDistance)
                }
                var loaded = await service.hasLoaded(cell, includesLandside: landside)
                if !loaded { await show() }
                var attempt = 0
                // Whether the last attempt brought the cell's plan in (a CDN copy still waiting
                // for its airport surroundings): the upgrade goes straight on, with no back-off.
                var progressed = false
                while !loaded, attempt < 3, !Task.isCancelled {
                    if attempt > 0, !progressed { try? await Task.sleep(for: .seconds(Double(attempt) * 3)) }
                    guard !Task.isCancelled else { return }
                    let had = await service.hasLoaded(cell)
                    loaded = await service.load(cell, includesLandside: landside)
                    let has = await service.hasLoaded(cell)
                    progressed = !had && has
                    attempt += 1
                    // A CDN copy arrives before its landside upgrade: draw it meanwhile.
                    if !loaded { await show() }
                }
                guard !Task.isCancelled, generation == self.loadGeneration else { return }
                if !loaded { self.loadTask = nil }
                await show()
                await self.refreshAirport(generation: generation)
                await cdnNeighbours
                guard !Task.isCancelled, generation == self.loadGeneration else { return }
                await show()
                await self.refreshAirport(generation: generation)
                if generation == self.loadGeneration { self.isLoadingDirectory = false }
            }
        } else {
            let generation = loadGeneration
            refreshTask?.cancel()
            let inUse = cellsInUse(around: cell), order = nextOrder()
            refreshTask = Task { [service] in
                // Panned into or out of an airport, all of whose cells are kept, within one cell.
                await service.keepOnScreen(inUse, order: order)
                guard !Task.isCancelled else { return }
                // The same cells as last time: the service hands back the neighbourhood it already
                // worked out, and only the venue under the camera is picked again.
                let hood = await service.neighbourhood(in: [cell] + IndoorMapService.neighbours(of: cell))
                // A later settle in this cell has its own reading of where the camera is.
                guard !Task.isCancelled, generation == self.loadGeneration, let currentCenter = self.latestCenter else { return }
                self.apply(hood, around: currentCenter, distance: self.cameraDistance)
                // Panned into the airport within one cell: no load follows to bring the rest of it.
                if self.airport == nil { await self.refreshAirport(generation: generation) }
                guard !Task.isCancelled else { return }
                // Settled in the same cell: a copy that has gone stale, or a recheck that has come
                // due, is fetched now, for the cell and its neighbours alike (a neighbour can go
                // stale while the centre is current). `load` joins one already running, so this
                // never doubles up; a cell that just failed answers at once until its back-off
                // ends, so a drag (a camera every 0.3 s) asks nothing new meanwhile.
                if await !service.hasLoaded(cell, includesLandside: landside), !Task.isCancelled {
                    _ = await service.load(cell, includesLandside: landside)
                }
                guard !Task.isCancelled else { return }
                await service.loadNeighboursFromCDN(IndoorMapService.neighbours(of: cell))
            }
        }
    }

    /// Select one mapped building before deriving floors or directory entries from it.
    static func selectVenue(in all: [IndoorFeature], around center: CLLocationCoordinate2D,
                            radius: Double) -> (footprint: IndoorFeature, contents: [IndoorFeature])? {
        selectVenue(from: venueOutlines(in: all), around: center, radius: radius)
    }

    /// Every outline with enough inside it to be a venue, with what's inside.
    nonisolated static func venueOutlines(in all: [IndoorFeature]) -> [(footprint: IndoorFeature, contents: [IndoorFeature])] {
        let all = all.filter { $0.unflooredIn == nil }
        let footprints = withoutMallCopies(all.filter { $0.kind == .footprint && $0.coordinates.count >= 4 })
        return footprints.compactMap { footprint in
            let contents = all.filter { $0.kind != .footprint && $0.kind != .landside && isInside(footprint.coordinates, $0) }
            // Lifts are mapped on every floor of every building; they don't make one a venue.
            // Queens Place has three mapped anchors on separate floors, with no unit polygons.
            // Keep the normal threshold elsewhere and reject a partial cell missing an anchor.
            let queensPlace = footprint.id == 280494570 && footprint.subtype == "mall"
                && Set(contents.filter { $0.kind == .shop && $0.name != nil && $0.levels.count == 1 }
                    .flatMap(\.levels)).count >= minimumMallTenants
            let dense = contents.filter { $0.subtype != "elevator" }.count >= minimumFeatures
            let isHall = footprint.name.map(KnownVenue.hallNames.contains) ?? false
            if !queensPlace && (!dense || (footprint.subtype == "mall" && contents.filter { isMallTenant($0) || (isHall && isNumberedRoom($0)) }.count < minimumMallTenants)) {
                // Only published malls can use the sparse path. Keep Queens Place's three-anchor
                // completeness check, and never promote incidental floors from lifts or stairs.
                guard footprint.fromVenueCell, footprint.subtype == "mall", footprint.id != 280494570,
                      let anchors = sparseMallAnchors(in: contents) else { return nil }
                return (footprint, anchors)
            }
            return (footprint, contents)
        }
    }

    nonisolated static func sparseMallAnchors(in contents: [IndoorFeature]) -> [IndoorFeature]? {
        var seen = Set<Int64>()
        let anchors = contents.filter { place in
            guard place.fromVenueCell, !place.floorIsGuess, isMallTenant(place),
                  let name = place.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  isTenantName(name), tenantCategory(named: name) == .shop,
                  !place.levels.isEmpty, place.levels.count <= maxFloorsSpanned,
                  place.levels.count == 1 || place.kind == .shop,
                  place.levels.allSatisfy({ (-50...200).contains($0) }) else { return false }
            return seen.insert(place.id).inserted
        }
        guard Set(anchors.flatMap(\.levels)).count >= 2,
              Set(anchors.compactMap { $0.name?.lowercased() }).count >= 2 else { return nil }
        return anchors
    }

    /// Places a mall outline must hold to be a venue (`venueOutlines`).
    nonisolated static let minimumMallTenants = 3

    /// A room's name that names someone: not a unit number ("3").
    nonisolated static func isTenantName(_ name: String) -> Bool {
        // "150A" is a meeting room at Washington's convention center, and "203/204" is two units.
        !name.split(separator: "/").allSatisfy { part in
            let digits = part.prefix { $0.isNumber }, rest = part.dropFirst(digits.count)
            if !digits.isEmpty, rest.count == 1, rest.allSatisfy(\.isLetter) { return true }
            return part.allSatisfy { $0.isNumber || $0.isWhitespace }
        }
    }

    /// "207", "2117A", "203/204": a room of a hall known by its number alone. In a mall it's a unit, and "12" may be one anywhere.
    nonisolated static func isNumberedRoom(_ feature: IndoorFeature) -> Bool {
        feature.kind == .room && feature.name?.range(of: #"^\d{3,}[A-Za-z]?(/\d{3,}[A-Za-z]?)*$"#, options: .regularExpression) != nil
    }

    /// "Dry Lab L150", "SE04.1501 Classroom", "Office 138", "SE05.1706": a room of a public building.
    /// Asked only in a hall: in a mall "Sneaker Lab" is a store.
    nonisolated static func isRoomName(_ name: String) -> Bool {
        let words = Set(name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        let rooms: Set<String> = ["office", "offices", "lab", "laboratory", "classroom", "conference", "study", "huddle", "lecture",
                                  "research", "studio", "mechanical", "electrical", "custodial", "telecom", "storage", "stair",
                                  "stairs", "staircase", "stairwell", "courtroom", "department", "room", "lobby", "locker",
                                  "theater", "theatre", "auditorium", "stage", "vestibule", "gallery", "recital"]
        return !words.isDisjoint(with: rooms) || name.range(of: #"\d{3}"#, options: .regularExpression) != nil
    }

    /// An open area of a hall that is somewhere to go ("Caribbean Reef", "Teen Area"), not a way through it.
    nonisolated static func isNamedArea(_ name: String) -> Bool {
        let words = Set(name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        let passages: Set<String> = ["stairs", "stairwell", "staircase", "ramp", "corridor", "hallway", "walkway", "loading", "concourse", "seating"]
        return isTenantName(name) && words.isDisjoint(with: passages) && tenantCategory(named: name) != .other
    }

    /// Whether a hall's open area is labeled: by its name ("Teen Area", "O2"), or by a number like the rooms' around it
    /// ("208", UT Dallas's "2.202"). San Jose's convention center gives its areas codes ("1.1.04", "LL22.6") that are on no sign.
    nonisolated static func isLabeledArea(_ feature: IndoorFeature) -> Bool {
        guard feature.kind == .area, let name = feature.name else { return false }
        guard feature.nameIsRef else { return isNamedArea(name) }
        return name.range(of: #"^(\d{1,2}\.)?\d{3}[A-Za-z]?$"#, options: .regularExpression) != nil
    }

    /// An open area is a room unless its name says it sells things: the Shedd Aquarium's "Gift Store".
    nonisolated static func isStoreName(_ name: String) -> Bool {
        let words = Set(name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        return !words.isDisjoint(with: ["store", "shop", "bookstore", "giftshop"])
    }

    /// Whether OpenStreetMap's `room` says a hall's named room is no store: the Getty Villa's "Athenian Vases" is a
    /// gallery. `shop`, `retail` and places to eat keep theirs, and a bare room (`yes`) goes by its name.
    nonisolated static func isRoomKind(_ room: String?) -> Bool {
        guard let room, !room.isEmpty else { return false }
        return !["shop", "retail", "store", "restaurant", "cafeteria", "cafe", "bar", "food_court", "yes"].contains(room)
    }

    /// What a bare named room of a public building is (`IndoorFeature.isPublicBuilding`): food where its name says so ("Cafe
    /// Noliz", "Cafeteria"), a store where it says that ("Bookstore"), otherwise a room. A theater's "Scene Shop" and a
    /// college's "Wood Shop" are workshops.
    nonisolated static func publicRoomCategory(named name: String) -> IndoorPOI.Category {
        let words = Set(name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        if !words.isDisjoint(with: ["cafe", "café", "cafeteria", "coffee", "restaurant", "bistro", "grill", "deli", "bakery"]) { return .food }
        let workshops: Set<String> = ["scene", "wood", "woodworking", "machine", "metal", "costume", "paint", "auto", "welding", "carpentry", "electric"]
        return isStoreName(name) && words.isDisjoint(with: workshops) ? .shop : .service
    }

    /// What a mall's bare named room is: a restroom or an information desk when its name says so
    /// ("Restroom", "Family Restroom", "Toilets", "WC", "Information Desk"), otherwise a store.
    /// A way in or a way between floors ("Gate 3", "Entrance A", "Escalator") is neither: `.other`,
    /// listed but no tenant.
    nonisolated static func tenantCategory(named name: String) -> IndoorPOI.Category {
        let lower = name.lowercased()
        let words = Set(lower.split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init))
        if IndoorPOI.category(appleRawCategory: nil, name: name) == .restroom
            || !words.isDisjoint(with: ["toilet", "toilets", "wc", "baño", "baños"]) || lower.contains("men's room") {
            return .restroom
        }
        if lower.contains("information") { return .info }
        let passages: Set<String> = ["gate", "entrance", "exit", "door", "doors", "parking", "stairs", "escalator", "escalators", "elevator", "elevators"]
        return words.isDisjoint(with: passages) ? .shop : .other
    }

    /// A store, eatery or named room: not a lift, and not a station or taxi desk on a floor
    /// (Atlantic Terminal's mall holds the subway's and the LIRR's station nodes).
    nonisolated static func isMallTenant(_ feature: IndoorFeature) -> Bool {
        if feature.kind == .room { return feature.name.map { isTenantName($0) && tenantCategory(named: $0) == .shop } ?? false }
        guard [.shop, .amenity].contains(feature.kind), feature.subtype != "elevator" else { return false }
        return IndoorMapParsing.Landside(rawValue: feature.subtype ?? "") == nil
    }

    /// Mall outlines that repeat a terminal's or station's exact outline: Westfield WTC's relation
    /// takes Fulton Center's building as one of its rings, and the copy, first in the cell, won
    /// the tie for the venue. The station's own outline is kept.
    nonisolated static func withoutMallCopies(_ footprints: [IndoorFeature]) -> [IndoorFeature] {
        // By its set of corners: the copy at Fulton runs the other way round from another start.
        // Only exact copies; a near-copy (an extra corner) is left to `selectVenue`'s tie-break.
        func ring(_ feature: IndoorFeature) -> String {
            let points = feature.coordinates.count > 1 && feature.coordinates.first.map({ first in
                feature.coordinates.last.map { $0.latitude == first.latitude && $0.longitude == first.longitude } ?? false
            }) == true ? Array(feature.coordinates.dropLast()) : feature.coordinates
            return points.map { String(format: "%.6f,%.6f", $0.latitude, $0.longitude) }.sorted().joined(separator: ";")
        }
        let others = Set(footprints.filter { $0.subtype != "mall" }.map(ring))
        return footprints.filter { $0.subtype != "mall" || !others.contains(ring($0)) }
    }

    /// What the loaded cells around the camera hold that doesn't depend on where the camera is:
    /// every feature once, the outlines that can be a venue, the airport's gates and ground
    /// places. Worked out on the service's actor once per set of cells (`IndoorMapService.neighbourhood`),
    /// so a camera settle in the same cells only picks the venue and its floor.
    struct Neighbourhood: Sendable {
        /// Changes whenever the cells or what's loaded in them change.
        let revision: Int
        let features: [IndoorFeature]
        let venues: [(footprint: IndoorFeature, contents: [IndoorFeature])]
        /// Every terminal and station outline, venue or not: which one a Mapbox building is.
        let buildings: [IndoorFeature]
        let gates: [(gate: IndoorPOI, members: Set<Int64>)]
        let ground: [IndoorPOI]
        /// Each building outline's convex hull (`mapboxCovers`), by outline id.
        let hulls: [Int64: [CLLocationCoordinate2D]]
        /// Gates drawn outside a venue's outline whose building (`owner`) it is: a pier's gates,
        /// by venue outline id.
        let pierGates: [Int64: [IndoorFeature]]
        /// Each building outline's shape (`shapeKey`), by id, and all of them in order: worked out
        /// here so the main actor only compares strings when cells change.
        let shapeKeys: [Int64: String]
        let buildingsKey: String
        /// For each building outline, the others touching it (`touches`): LGA's Eastern Concourse
        /// touches only its bridge, which touches the Terminal B headhouse.
        let touching: [Int64: Set<Int64>]
        /// For each building outline, itself and the outlines of the same name within 400 m: one
        /// building mapped twice (JFK's Terminal 5 is a way and, again, a multipolygon) or in rings
        /// that don't touch (Terminal 8's hall and its satellite concourse).
        let sameBuilding: [Int64: Set<Int64>]
        /// Every terminal's named places (`airportPlaces`), gates and ground places aside. Empty
        /// away from an airport.
        let places: [IndoorPOI]
        /// What each terminal outline is called in the directory (`terminalLabels`), by outline id.
        let terminalLabels: [Int64: String]
        /// What the signs call the floors of each venue outline's building (`floorNames`), by outline id.
        let floorNames: [Int64: [Double: String]]
        var planContext: [IndoorFeature] = []

        static let empty = Neighbourhood(revision: -1, features: [], venues: [], buildings: [], gates: [], ground: [],
                                         hulls: [:], pierGates: [:], shapeKeys: [:], buildingsKey: "", touching: [:], sameBuilding: [:],
                                         places: [], terminalLabels: [:], floorNames: [:])
    }

    nonisolated static func makeNeighbourhood(from all: [IndoorFeature], revision: Int) -> Neighbourhood {
        // A raw camera cell may load before a published neighbour. Keep the published
        // copy for sparse malls, whose floor evidence must come from venue cells.
        var positions: [Int64: Int] = [:]
        var everything: [IndoorFeature] = []
        // Kept apart, since a background shape can share its id with the place it was drawn from.
        var planContext: [IndoorFeature] = []
        var contextIDs = Set<Int64>()
        for feature in all {
            if feature.isPlanContext {
                if contextIDs.insert(feature.id).inserted { planContext.append(feature) }
            } else if let index = positions[feature.id] {
                if feature.fromVenueCell && !everything[index].fromVenueCell && feature.kind == everything[index].kind {
                    everything[index] = feature
                }
            } else {
                positions[feature.id] = everything.count
                everything.append(feature)
            }
        }
        // A place with no floor is the directory's alone: kept away from everything that picks a
        // building, its floors or its plan.
        let unique = everything.filter { $0.unflooredIn == nil }
        let unfloored = everything.filter { $0.unflooredIn != nil }
        let venues = venueOutlines(in: unique)
        let buildings = withoutMallCopies(unique.filter { $0.kind == .footprint && $0.coordinates.count >= 4 })
        // Gates on a terminal's piers, drawn outside its outline but nearest its wall (ORD B22,
        // 55 m out), are its gates too: on its plan and its floor list. Only buildings that can be
        // the venue own them.
        let footprints = venues.map(\.footprint)
        let inside = Dictionary(venues.map { ($0.footprint.id, Set($0.contents.map(\.id))) }, uniquingKeysWith: { a, _ in a })
        var piers: [Int64: [IndoorFeature]] = [:]
        for gate in unique where gate.kind == .gate && gate.coordinates.count == 1 {
            guard let owner = owner(of: gate.centroid, among: footprints), inside[owner]?.contains(gate.id) == false else { continue }
            piers[owner, default: []].append(gate)
        }
        let keys = buildings.map { ($0.id, shapeKey($0)) }
        var touching: [Int64: Set<Int64>] = [:]
        for (index, a) in buildings.enumerated() {
            for b in buildings[(index + 1)...] where a.id != b.id && touches(a.coordinates, b.coordinates) {
                touching[a.id, default: []].insert(b.id)
                touching[b.id, default: []].insert(a.id)
            }
        }
        // The same name within 400 m, wall to wall (touching counts): one building.
        var sameBuilding: [Int64: Set<Int64>] = Dictionary(buildings.map { ($0.id, [$0.id]) }, uniquingKeysWith: { a, _ in a })
        for (index, a) in buildings.enumerated() {
            // Only names that say which terminal ("Terminal 8"): two outlines both called
            // "Concourse" or "Parking Garage" aren't one building for being near each other.
            guard let name = a.name, terminalDesignation(name) != nil else { continue }
            for b in buildings[(index + 1)...] where b.id != a.id && b.name == name {
                // Apart, only the same kind of building: EWR's "Terminal A" AirTrain station stands
                // 360 m from Terminal A and isn't it.
                let near = touching[a.id]?.contains(b.id) == true
                    || (a.subtype == b.subtype && a.coordinates.contains { boundaryDistance(b.coordinates, to: $0) < 400 })
                guard near else { continue }
                sameBuilding[a.id, default: [a.id]].insert(b.id)
                sameBuilding[b.id, default: [b.id]].insert(a.id)
            }
        }
        let terminals = buildings.filter { $0.subtype == "terminal" }
        let labels = terminalLabels(of: terminals, touching: touching)
        let floorNames = floorNames(of: venues, piers: piers, labels: labels)
        // Terminals with the same label share their floors' names, so any one of them will do.
        let namesByTerminal = Dictionary(floorNames.compactMap { id, names in labels[id].map { ($0, names) } },
                                         uniquingKeysWith: { a, _ in a })
        var gates = airportGateRows(in: unique)
        if !terminals.isEmpty {
            for index in gates.indices {
                let terminal = owner(of: gates[index].gate.coordinate, among: terminals).flatMap { labels[$0] }
                gates[index].gate.terminal = terminal
                gates[index].gate.floorNames = terminal.flatMap { namesByTerminal[$0] } ?? [:]
            }
        }
        var ground = groundPlaces(in: unique)
        var places = airportPlaces(in: unique, unfloored: unfloored, terminals: terminals, labels: labels)
        for index in places.indices { places[index].floorNames = places[index].terminal.flatMap { namesByTerminal[$0] } ?? [:] }
        let names = Set(labels.values)
        for index in ground.indices { ground[index].serves = terminalsServed(by: ground[index].name).filter(names.contains) }
        return Neighbourhood(
            revision: revision, features: unique, venues: venues, buildings: buildings,
            gates: gates, ground: ground,
            hulls: Dictionary(buildings.map { ($0.id, convexHull($0.coordinates)) }, uniquingKeysWith: { a, _ in a }),
            pierGates: piers,
            shapeKeys: Dictionary(keys, uniquingKeysWith: { a, _ in a }),
            buildingsKey: keys.map(\.1).joined(separator: "\n"),
            touching: touching, sameBuilding: sameBuilding,
            places: places, terminalLabels: labels, floorNames: floorNames,
            planContext: planContext)
    }

    /// Each venue's floors by their signs (`IndoorFloorNames`). A terminal mapped as several outlines
    /// (LGA's Terminal B: a headhouse and its concourses) is one building to its signs.
    nonisolated static func floorNames(of venues: [(footprint: IndoorFeature, contents: [IndoorFeature])],
                                       piers: [Int64: [IndoorFeature]], labels: [Int64: String]) -> [Int64: [Double: String]] {
        // Most cells carry no signs at all.
        let isSigned = venues.contains { $0.contents.contains { !$0.floorRefs.isEmpty } }
            || piers.values.contains { $0.contains { !$0.floorRefs.isEmpty } }
            || venues.contains { VenueFloorSigns.venue(in: $0.footprint.coordinates) != nil }
        guard isSigned || labels.values.contains(where: { label in AirportFloorSigns.terminals.contains { $0.name == label } }) else { return [:] }
        let buildings = Dictionary(grouping: venues) { labels[$0.footprint.id] ?? "\($0.footprint.id)" }
        var result: [Int64: [Double: String]] = [:]
        for outlines in buildings.values {
            let contents = outlines.flatMap { $0.contents + (piers[$0.footprint.id] ?? []) }
            let floors = floorValues(in: contents)
            var names = IndoorFloorNames.names(in: contents, floors: floors)
            if let outline = outlines.first?.footprint, let label = labels[outline.id], let place = outline.coordinates.first {
                names = AirportFloorSigns.adding(to: names, terminal: label, at: place, floors: floors)
            }
            if outlines.count == 1, let outline = outlines.first?.footprint {
                names = VenueFloorSigns.adding(to: names, outline: outline.coordinates, floors: floors)
            }
            for outline in outlines where !names.isEmpty { result[outline.footprint.id] = names }
        }
        return result
    }

    /// The terminals a stop, curb or car park is named for: "Terminal C Bus Stop" and "Terminals
    /// 5 6" say so themselves. By name only: the nearest terminal can be the wrong one.
    nonisolated static func terminalsServed(by name: String) -> [String] {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard let index = words.firstIndex(where: { ["terminal", "terminals"].contains($0.lowercased()) }) else { return [] }
        let rest = words[(index + 1)...]
        if words[index].lowercased() == "terminal" { return rest.first.map { ["Terminal \($0)"] } ?? [] }
        return rest.prefix { $0.count <= 2 }.map { "Terminal \($0)" }
    }

    /// What a traveller calls each terminal outline: the terminal a part of it belongs to where its
    /// own name doesn't say ("Eastern Concourse" and "Terminal B East Pedestrian Bridge" are
    /// Terminal B at LaGuardia, "Marine Air Terminal" is Terminal A), else its own name. A part
    /// touching two terminals keeps its own.
    nonisolated static func terminalLabels(of terminals: [IndoorFeature], touching: [Int64: Set<Int64>]) -> [Int64: String] {
        /// "Terminal B" from a name that starts with it; "New Terminal 1" is a building of its own.
        func own(_ outline: IndoorFeature) -> String? {
            guard let name = outline.name, let designation = terminalDesignation(name) else { return nil }
            let words = name.split(separator: " ")
            guard words.first?.lowercased() == "terminal", words.count >= 2,
                  words[1].lowercased() == designation else { return name }
            return "Terminal \(words[1])"
        }
        let named = Dictionary(terminals.compactMap { outline in own(outline).map { (outline.id, $0) } }, uniquingKeysWith: { a, _ in a })
        var labels = named
        for outline in terminals where named[outline.id] == nil {
            // Two steps, as `parts`: a concourse, its bridge, the headhouse.
            var reached = Set<Int64>(), names = Set<String>(), edge: Set<Int64> = [outline.id]
            for _ in 0..<2 where names.isEmpty {
                edge = edge.reduce(into: Set<Int64>()) { $0.formUnion(touching[$1] ?? []) }.subtracting(reached).subtracting([outline.id])
                reached.formUnion(edge)
                names = Set(edge.compactMap { named[$0] })
            }
            labels[outline.id] = names.count == 1 ? names.first : outline.name
        }
        return labels
    }

    /// Every terminal's named places, one row each: those on a mapped floor, then those with none
    /// that aren't one of them again. Not the gates or the ways in and out, which have their own rows.
    nonisolated static func airportPlaces(in features: [IndoorFeature], unfloored: [IndoorFeature], terminals: [IndoorFeature],
                                          labels: [Int64: String]) -> [IndoorPOI] {
        guard !terminals.isEmpty else { return [] }
        let candidates = features.filter { ![.footprint, .gate, .landside].contains($0.kind) && $0.name != nil }
        func placed(_ pois: [IndoorPOI]) -> [IndoorPOI] {
            pois.compactMap { poi in
                // In a terminal, or on its wall: not a shop across the road.
                guard let home = owner(of: poi.coordinate, among: terminals), let outline = terminals.first(where: { $0.id == home }),
                      contains(outline.coordinates, poi.coordinate) || boundaryDistance(outline.coordinates, to: poi.coordinate) < 1.5
                else { return nil }
                var poi = poi
                poi.terminal = labels[home]
                return poi
            }
        }
        // A lift is found on the plan, not looked up in an airport's directory.
        var kept = placed(mappedPlaces(in: candidates, isAirport: true)).filter { $0.hint != "elevator" }
        var byName = Dictionary(grouping: kept, by: { nameKey($0.name) })
        for place in placed(mappedPlaces(in: unfloored, isAirport: true)) {
            let key = nameKey(place.name)
            guard !(byName[key] ?? []).contains(where: { isMappedTwice($0, place) }) else { continue }
            byName[key, default: []].append(place)
            kept.append(place)
        }
        return kept
    }

    static func selectVenue(from outlines: [(footprint: IndoorFeature, contents: [IndoorFeature])],
                            around center: CLLocationCoordinate2D, radius: Double,
                            keeping current: Int64? = nil) -> (footprint: IndoorFeature, contents: [IndoorFeature])? {
        func distance(to footprint: IndoorFeature) -> Double {
            contains(footprint.coordinates, center) ? 0 : boundaryDistance(footprint.coordinates, to: center)
        }
        let candidates = outlines.compactMap { footprint, contents -> (IndoorFeature, [IndoorFeature], Double)? in
            let distance = distance(to: footprint)
            guard distance <= radius else { return nil }
            return (footprint, contents, distance)
        }
        // Hysteresis, as for the zoom: the plan already shown stays while the camera is still
        // near it (up to `venueKeepScale` times the radius) and no other building is clearly
        // nearer (by more than `venueSwitchMargin`). Panning along the wall between two
        // terminals then doesn't swap plans, clear the floor picker or drop a chosen floor.
        if let current, let kept = outlines.first(where: { $0.footprint.id == current }) {
            let keptDistance = distance(to: kept.footprint)
            let nearest = candidates.filter { $0.0.id != current }.map(\.2).min() ?? .greatestFiniteMagnitude
            if keptDistance <= radius * IndoorZoomGate.venueExitScale, keptDistance <= nearest + venueSwitchMargin {
                return kept
            }
        }
        // Nearest, then smallest; but a mall that is the same building as a terminal or station
        // as far away (within half a metre; its area within 1%: one building mapped twice) ranks
        // after it.
        // Ranked by a key, so the order the candidates come in doesn't matter.
        let areas = candidates.map { area(of: $0.0.coordinates) }
        let keyed = candidates.indices.map { index -> (Double, Int, Double, Int) in
            let (footprint, _, distance) = candidates[index]
            let isCopy = footprint.subtype == "mall" && candidates.indices.contains { other in
                candidates[other].0.subtype != "mall" && abs(candidates[other].2 - distance) < 0.5
                    && abs(areas[other] - areas[index]) <= 0.01 * max(areas[other], areas[index])
            }
            return (distance, isCopy ? 1 : 0, areas[index], index)
        }
        guard let index = keyed.min(by: { $0 < $1 })?.3 else { return nil }
        let best = candidates[index]
        return (best.0, best.1)
    }

    /// How much nearer another building must be before the shown plan switches to it, in metres.
    nonisolated static let venueSwitchMargin = 40.0

    /// Inside, or a point standing on the outline itself: BOS's Terminal A satellite gates are
    /// mapped exactly on its wall, where an even-odd test can fall either way.
    nonisolated static func isInside(_ ring: [CLLocationCoordinate2D], _ feature: IndoorFeature) -> Bool {
        let point = feature.centroid
        if contains(ring, point) { return true }
        return feature.coordinates.count == 1 && isNearBox(of: ring, point) && boundaryDistance(ring, to: point) < 1.5
    }

    /// Whether a point is in the ring's bounding box grown by over 2 m. Most points are nowhere near
    /// most buildings, and this skips measuring every wall for them.
    nonisolated private static func isNearBox(of ring: [CLLocationCoordinate2D], _ point: CLLocationCoordinate2D) -> Bool {
        // 0.00002° of latitude is 2.2 m; more degrees of longitude make the same distance.
        let latPad = 0.00002, lonPad = latPad / max(0.01, cos(point.latitude * .pi / 180))
        var south = false, north = false, west = false, east = false
        for corner in ring {
            if corner.latitude <= point.latitude + latPad { south = true }
            if corner.latitude >= point.latitude - latPad { north = true }
            if corner.longitude <= point.longitude + lonPad { west = true }
            if corner.longitude >= point.longitude - lonPad { east = true }
            if south, north, west, east { return true }
        }
        return false
    }

    nonisolated static func boundaryDistance(_ ring: [CLLocationCoordinate2D], to point: CLLocationCoordinate2D) -> Double {
        let origin = MKMapPoint(point)
        return zip(ring, ring.dropFirst() + [ring[0]]).map { a, b in
            let start = MKMapPoint(a), end = MKMapPoint(b)
            let dx = end.x - start.x, dy = end.y - start.y
            let t = min(1, max(0, ((origin.x - start.x) * dx + (origin.y - start.y) * dy) / max(dx * dx + dy * dy, 0.000001)))
            return origin.distance(to: MKMapPoint(x: start.x + t * dx, y: start.y + t * dy))
        }.min() ?? .greatestFiniteMagnitude
    }

    /// How far from the camera centre a venue still counts as on screen. The search sheet covers
    /// the bottom of the map, so the centre often sits above the building you're looking at.
    private static func venueRadius(forCameraDistance distance: Double) -> Double {
        min(600, max(220, distance * 0.45))
    }

    /// A feature on more floors than this is a shaft or a core (O'Hare's rooms tagged `-1-11`),
    /// not something on each of them.
    nonisolated static let maxFloorsSpanned = 4

    /// The floors the floor button lists: those something is actually on. Stairs and lifts reach
    /// floors the plan has nothing else on (a garage's upper decks), and a shaft tagged across a
    /// dozen floors would add each of them; a floor only they reach is an empty plan. When
    /// nothing else has a floor, theirs are all there is.
    nonisolated static func floorValues(in features: [IndoorFeature]) -> [Double] {
        // An outline's own level (a relation outline is given [0]) is no floor of the plan: it
        // made International Plaza (floors 1 and 2) look counted from 0.
        // A bridge's own level isn't evidence of a public terminal floor.
        let contents = features.filter { $0.kind != .footprint && $0.subtype != "jet_bridge" }
        let all = Set(contents.flatMap(\.levels))
        let specific = Set(contents.filter {
            $0.kind != .stairs && $0.subtype != "elevator" && $0.levels.count <= maxFloorsSpanned
        }.flatMap(\.levels))
        return (specific.isEmpty ? all : specific).sorted()
    }

    /// The neighbourhood last applied; its gates are the plan's and the directory's.
    @ObservationIgnored private var neighbourhood = Neighbourhood.empty
    /// Every terminal and station outline in the loaded cells (see `mapboxDrawsPlan`). Observed:
    /// a new cell can change which outline a Mapbox building is.
    private var buildingOutlines: [IndoorFeature] = []
    /// The shapes `buildingOutlines` and the venue's outline were taken from (`Neighbourhood`).
    @ObservationIgnored private var buildingOutlinesKey = ""
    @ObservationIgnored private var venueShapeKey: String?

    private func apply(_ hood: Neighbourhood, around center: CLLocationCoordinate2D, distance: Double) {
        let isNew = hood.revision != neighbourhood.revision
        neighbourhood = hood
        let unique = hood.features
        // Only buildings that can be the venue own places: a sub-outline with too little in it
        // never becomes one, so a floor queued for it would never apply.
        let venues = hood.venues
        if isNew {
            outlines = venues.map(\.footprint)
            // By shape, not just id: an upgraded cell can redraw an outline under the same id.
            if hood.buildingsKey != buildingOutlinesKey {
                buildingOutlinesKey = hood.buildingsKey
                buildingOutlines = hood.buildings
            }
            assignMapboxBuildings()
            // Compared by what's shown, not just ids: a twin arriving later adds floors to a gate
            // whose id doesn't change.
            let gates = hood.gates.map(\.gate)
            if gates.map(Self.shownKey) != nearbyGates.map(Self.shownKey) { nearbyGates = gates }
            if hood.ground.map(Self.shownKey) != groundPlaces.map(Self.shownKey) { groundPlaces = hood.ground }
            if hood.places.map(Self.shownKey) != nearbyPlaces.map(Self.shownKey) { nearbyPlaces = hood.places }
        }
        guard let venue = Self.selectVenue(from: venues, around: center, radius: Self.venueRadius(forCameraDistance: distance),
                                           keeping: Self.venueToKeep(current: venueID, pending: pendingOwnerReached)) else {
            // Only clear what an OpenStreetMap venue left behind; resetting on every camera move
            // would cancel the Apple search below before it ever finished.
            // Or another listed venue without a plan: with no outline on either, the last mall's
            // stores stayed in the next one's directory.
            if venueID != nil || !features.isEmpty || (listedVenue != nil && knownVenue?.name != listedVenue) { reset() }
            if let knownVenue {
                listedVenue = knownVenue.name
                // A mall has no terminal or station outline to draw a plan inside, but the
                // stores someone has mapped with a floor are still worth having: they give
                // their own floor, and their neighbours'.
                let boundary = Self.venueSearchArea(for: knownVenue).boundary
                let loose = unique.filter {
                    $0.kind != .footprint && $0.kind != .landside && !$0.levels.isEmpty && Self.contains(boundary, $0.centroid)
                }
                if loose.map(\.id) != looseFeatures.map(\.id) {
                    looseFeatures = loose
                    mainLevel = loose.count >= Self.minimumFeatures ? Self.defaultLevel(in: loose) : nil
                    if applePlacesLoaded { rebuildPOIs() }
                }
                // No floor plan here, but Apple has the venue: its places fill the directory and
                // are named on the map. Searched over the venue itself, not wherever the camera
                // happens to sit, so the list doesn't change as the map is nudged.
                let area = Self.venueSearchArea(for: knownVenue)
                venueBoundary = area.boundary
                loadApplePlacesIfNeeded(around: area.center)
            }
            return
        }
        let venueChanged = venueID != venue.footprint.id
        if venueChanged {
            reset()
            venueID = venue.footprint.id
        }
        let terminal = hood.terminalLabels[venue.footprint.id]
        if terminal != currentTerminal { currentTerminal = terminal }
        let shape = hood.shapeKeys[venue.footprint.id]
        if venueChanged || (isNew && shape != venueShapeKey) {
            venueShapeKey = shape
            venueBoundary = venue.footprint.coordinates
            // The last definite answer stands until the new points are asked (a new venue starts
            // from none: `reset`), so a redrawn outline doesn't let ours flash over Mapbox's.
            venueProbePoints = Self.probePoints(in: venue.footprint.coordinates)
        }
        let pierGates = hood.pierGates[venue.footprint.id] ?? []
        // Every outline of the plan (its wings too), so a building tapped between rooms in any of
        // them is the plan's (`planHolds`, the footprint's tap layer).
        let scoped = Self.planFootprints(of: venue.footprint, among: unique) + venue.contents + pierGates
        let values = Self.floorValues(in: venue.contents + pierGates)
        let previous = selectedLevel
        // Same building, same cells: the plan and its places are as they were, and redrawing
        // them on every settle only churns the map's annotations.
        if venueChanged || isNew || scoped.map(\.id) != features.map(\.id) {
            features = scoped
            venueCenter = venue.footprint.centroid
            // A listed floor, as the selected one is (below): places floored by it must be drawable.
            mainLevel = Self.defaultLevel(in: venue.contents).flatMap { values.contains($0) ? $0 : nil }
                ?? Self.defaultLevel(in: venue.contents + pierGates)
            loadApplePlacesIfNeeded(around: venueCenter ?? center)
            rebuildPOIs()
        } else if applePlacesCenter == nil {
            // The same plan, its search cut short when the car took the map (`stop`).
            loadApplePlacesIfNeeded(around: venueCenter ?? center)
        }
        if values != levels.map(\.value) { levels = values.map(IndoorLevel.init(value:)) }
        nameLevels()
        // A pending row's floor applies in its own building; one with no outline to go by, when
        // the camera has landed on it.
        let pendingHere = pendingFocus.map { pending in
            pending.owner.map({ $0 == venue.footprint.id })
                ?? (Self.belongs(pending.coordinate, to: venue.footprint.coordinates) || isCameraAt(pending.coordinate))
        } ?? false
        let live = pendingHere ? pendingFocus.flatMap { Date() < $0.expires ? $0.floors : nil } : nil
        let arrival = Self.floorOnArrival(pendingFloors: live, levels: values, previous: previous,
                                          defaultLevel: Self.openingLevel(in: venue.contents, isMall: venue.footprint.subtype == "mall",
                                                                            isHall: knownVenue?.kind == .other).flatMap { values.contains($0) ? $0 : nil }
                                              ?? Self.defaultLevel(in: venue.contents + pierGates))
        if arrival.level != selectedLevel { selectedLevel = arrival.level }
        if arrival.pendingDone { pendingFocus = nil }
        if let pending = pendingFocus, Date() >= pending.expires { pendingFocus = nil }
    }

    /// A directory row picked in another terminal than the one showing: where it is and its
    /// floors, applied when the flight there selects that terminal (`apply`). Forgotten after
    /// 15 s, so a later, unrelated arrival doesn't jump floors.
    private var pendingFocus: (coordinate: CLLocationCoordinate2D, floors: [Double], owner: Int64?, expires: Date)?
    /// Every building outline in the loaded cells, for working out which one a place is in.
    @ObservationIgnored private var outlines: [IndoorFeature] = []

    /// The building a place is in: the smallest outline containing it, else the one whose wall
    /// is nearest within 150 m (a pier or a gate drawn on the wall). A gate in Concourse B 60 m
    /// from the main terminal's wall is Concourse B's, not the main terminal's.
    nonisolated static func owner(of coordinate: CLLocationCoordinate2D, among outlines: [IndoorFeature]) -> Int64? {
        let containing = outlines.filter { contains($0.coordinates, coordinate) }
        if let smallest = containing.min(by: { area(of: $0.coordinates) < area(of: $1.coordinates) }) { return smallest.id }
        var best: (id: Int64, distance: Double)?
        for outline in outlines {
            let distance = boundaryDistance(outline.coordinates, to: coordinate)
            if distance < 150, distance < (best?.distance ?? .infinity) { best = (outline.id, distance) }
        }
        return best?.id
    }

    nonisolated static func shapeKey(_ feature: IndoorFeature) -> String {
        shapeKey(coordinates: feature.coordinates, id: feature.id)
    }

    nonisolated static func shapeKey(coordinates: [CLLocationCoordinate2D], id: Int64) -> String {
        "\(id)|" + coordinates.map { "\($0.latitude),\($0.longitude)" }.joined(separator: ";")
    }

    nonisolated static func metres(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    /// Whether two points could be within `metres` of each other, going by latitude alone: rules
    /// nearly everything out for the price of a subtraction. Never false for a pair that is
    /// (a degree of latitude is at least 110 km).
    nonisolated static func isWithin(_ metres: Double, _ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Bool {
        abs(a.latitude - b.latitude) <= metres / 110_000
    }

    nonisolated static func shownKey(_ poi: IndoorPOI) -> String {
        "\(poi.id)|\(poi.name)|\(poi.mapLabel)|\(poi.category.rawValue)|\(poi.floors)|\(poi.floorNames.sorted { $0.key < $1.key })|\(poi.terminal ?? "")|\(poi.detail ?? "")|\(poi.coordinate.latitude),\(poi.coordinate.longitude)"
    }

    /// A place belongs to a terminal when it's inside the outline or within 150 m of its wall:
    /// piers and gates are often drawn just outside it.
    nonisolated static func belongs(_ coordinate: CLLocationCoordinate2D, to ring: [CLLocationCoordinate2D]) -> Bool {
        guard ring.count >= 4 else { return false }
        return contains(ring, coordinate) || boundaryDistance(ring, to: coordinate) < 150
    }

    /// The camera flies to a tapped row's own coordinate, so arriving there settles which
    /// terminal it was in, whatever the outlines say.
    /// The owner of a directory row the camera has reached: it outranks the plan already shown.
    private var pendingOwnerReached: Int64? {
        guard let pending = pendingFocus, Date() < pending.expires, let owner = pending.owner,
              isCameraAt(pending.coordinate) else { return nil }
        return owner
    }

    /// Which plan `selectVenue` holds on to: a directory destination's building once the camera is
    /// there (an explicit choice, even 20 m inside the next terminal), else the plan shown, so
    /// ordinary panning along a wall still doesn't swap buildings.
    nonisolated static func venueToKeep(current: Int64?, pending: Int64?) -> Int64? { pending ?? current }

    private func isCameraAt(_ coordinate: CLLocationCoordinate2D) -> Bool {
        guard let latestCenter else { return false }
        return CLLocation(latitude: latestCenter.latitude, longitude: latestCenter.longitude)
            .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)) < 50
    }

    /// For a directory row where Mapbox draws the plan: how a Mapbox building (by its centre)
    /// stands to the row, going by our outline the row belongs to (`owner`) and the outline each
    /// Mapbox building is (`outline(coveredByStructureAt:)`). Nil when no outline holds the row;
    /// a pier gate far from its terminal's centre is still that terminal's (`.exact`).
    /// A terminal mapped in parts (LGA's Terminal B headhouse and its concourses, touching) is one
    /// Mapbox building whose centre goes to one of the parts: a building on a touching part is
    /// `.part`, which `MapboxIndoorViewModel` only settles on once the camera is at the row.
    func mapboxBuildingTest(for coordinate: CLLocationCoordinate2D) -> (@Sendable (MapboxIndoorStructure) -> MapboxBuildingMatch?)? {
        // The whole airport where it's known: a row in a far terminal, matched against the camera's
        // cells alone, would have no outline and take whichever building was nearest.
        let hood = airport ?? neighbourhood
        let outlines = airport?.buildings ?? buildingOutlines, hulls = hood.hulls
        let ownerID = Self.owner(of: coordinate, among: outlines)
        guard let owner = outlines.first(where: { $0.id == ownerID }) else { return nil }
        // `sameBuilding` and `touching` come worked out with the neighbourhood (off the main actor);
        // `parts` is a two-step walk over them, cheap here.
        let own = hood.sameBuilding[owner.id] ?? [owner.id]
        let parts = Self.parts(of: owner, among: outlines, touching: hood.touching).subtracting(own)
        return { structure in
            guard let outline = Self.outline(coveredByStructureAt: structure.center, among: outlines, hulls: hulls) else { return nil }
            if own.contains(outline) { return .exact }
            return parts.contains(outline) ? .part : nil
        }
    }

    /// The outlines that may be parts of the same terminal as `owner`: touching it, or touching one
    /// that does (LGA: concourse, bridge, headhouse), but not one named for another terminal. A
    /// whole airport is often one chain of touching outlines (LAX's terminals 1 to 8, ORD's), so
    /// the chain stops at two steps and "Terminal 1" is never a part of "Terminal 7".
    nonisolated static func parts(of owner: IndoorFeature, among outlines: [IndoorFeature],
                                  touching: [Int64: Set<Int64>]) -> Set<Int64> {
        let ownTerminal = terminalDesignation(owner.name)
        // A terminal named without a number ("Tom Bradley International Terminal") is a terminal
        // all the same: a numbered one beside it isn't its part. A concourse or bridge ("Eastern
        // Concourse") may belong to a numbered one ("Terminal B").
        let ownIsTerminal = (owner.name ?? "").lowercased().split(whereSeparator: { !$0.isLetter }).contains("terminal")
        let names = Dictionary(outlines.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        // Another terminal is a wall the chain doesn't cross: filtered before stepping through it,
        // so Terminal 6's unnamed concourse isn't reached from Terminal 7 by way of Terminal 6.
        func allowed(_ id: Int64) -> Bool {
            guard id != owner.id else { return false }
            guard let other = terminalDesignation(names[id] ?? nil) else { return true }
            if let ownTerminal { return other == ownTerminal }
            return !ownIsTerminal
        }
        let oneStep = (touching[owner.id] ?? []).filter(allowed)
        return oneStep.reduce(into: oneStep) { result, id in result.formUnion((touching[id] ?? []).filter(allowed)) }
    }

    /// "Terminal 7" → "7", "Terminal B" → "b", "Tom Bradley International Terminal" → nil: the
    /// terminal a building's name says it is, when it says.
    nonisolated static func terminalDesignation(_ name: String?) -> String? {
        guard let name else { return nil }
        let words = name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." })
        guard let index = words.firstIndex(of: "terminal"), index + 1 < words.count else { return nil }
        return String(words[index + 1])
    }

    /// Two outlines sharing a wall, or within 15 m of each other.
    nonisolated static func touches(_ a: [CLLocationCoordinate2D], _ b: [CLLocationCoordinate2D], within reach: Double = 15) -> Bool {
        guard a.count >= 4, b.count >= 4 else { return false }
        // Boxes grown by the reach (15 m is 0.00014° of latitude, more in longitude) that don't meet: they don't touch.
        let latPad = reach / 107_000, lonPad = latPad / max(0.2, cos(a[0].latitude * .pi / 180))
        let aLat = a.map(\.latitude), aLon = a.map(\.longitude), bLat = b.map(\.latitude), bLon = b.map(\.longitude)
        guard let aS = aLat.min(), let aN = aLat.max(), let aW = aLon.min(), let aE = aLon.max(),
              let bS = bLat.min(), let bN = bLat.max(), let bW = bLon.min(), let bE = bLon.max(),
              aS - latPad <= bN, bS - latPad <= aN, aW - lonPad <= bE, bW - lonPad <= aE else { return false }
        return b.contains { contains(a, $0) || boundaryDistance(a, to: $0) < reach }
            || a.contains { contains(b, $0) || boundaryDistance(b, to: $0) < reach }
    }

    /// Called when a directory row is tapped, before the camera flies there.
    func focus(on poi: IndoorPOI) {
        // The row can be in a terminal the camera's cells don't reach.
        let owner = Self.owner(of: poi.coordinate, among: airport?.venues.map(\.footprint) ?? outlines)
        let inShowingBuilding = venueID.map { id in owner.map({ $0 == id }) ?? Self.belongs(poi.coordinate, to: venueBoundary) } ?? false
        if inShowingBuilding {
            pendingFocus = nil
            // A guessed floor isn't worth leaving the floor you're on for.
            guard !poi.floorIsGuess else { return }
            if let selectedLevel, poi.floors.contains(selectedLevel) { return }
            if let level = poi.floors.first(where: { Set(levels.map(\.value)).contains($0) }) { selectedLevel = level }
        } else {
            // Applied when that building is the venue (or, with no outline to go by, when the
            // camera lands on the place).
            pendingFocus = Self.pendingFocus(for: poi, owner: owner, expires: Date().addingTimeInterval(15))
        }
    }

    /// The request a directory row in another building leaves. Its building is kept even when its
    /// floor is missing or only guessed, so the explicit pick still switches terminals
    /// (`venueToKeep`); only a confirmed floor is carried, so a guess is never selected.
    nonisolated static func pendingFocus(for poi: IndoorPOI, owner: Int64?, expires: Date)
        -> (coordinate: CLLocationCoordinate2D, floors: [Double], owner: Int64?, expires: Date)? {
        let floors = poi.floorIsGuess ? [] : poi.floors
        // With neither a building nor a floor there is nothing to apply.
        guard owner != nil || !floors.isEmpty else { return nil }
        return (poi.coordinate, floors, owner, expires)
    }

    /// The floor `apply` selects in the venue: a pending row's confirmed floor in this building,
    /// else the floor you were on, else the default. Also says whether the request is done.
    nonisolated static func floorOnArrival(pendingFloors: [Double]?, levels values: [Double], previous: Double?,
                                           defaultLevel: @autoclosure () -> Double?) -> (level: Double?, pendingDone: Bool) {
        if let pendingFloors {
            if let floor = pendingFloors.first(where: { values.contains($0) }) { return (floor, true) }
            // A pick with no confirmed floor here: its building is the venue now, so it is done,
            // and the floor is chosen as for any arrival.
            if pendingFloors.isEmpty {
                if let previous, values.contains(previous) { return (previous, true) }
                return (defaultLevel(), true)
            }
        }
        if let previous, values.contains(previous) { return (previous, false) }
        return (defaultLevel(), false)
    }

    /// Every gate in the loaded cells, one per gate: the same name twice within 150 m is one
    /// gate mapped twice, further apart it's two (JFK has a Gate 1 in Terminal 7 and another in
    /// Terminal 8). Names shared by different gates carry their terminal: "1 · Terminal 7".
    nonisolated static func airportGates(in features: [IndoorFeature]) -> [IndoorPOI] {
        airportGateRows(in: features).map(\.gate)
    }

    /// The gate rows, each with the ids of the mapped gates it stands for (a twin mapped twice is
    /// one row), so a terminal's plan can pick out its own gates from the neighbourhood's.
    nonisolated static func airportGateRows(in features: [IndoorFeature]) -> [(gate: IndoorPOI, members: Set<Int64>)] {
        let terminals = features.filter { $0.kind == .footprint && $0.subtype == "terminal" && $0.coordinates.count >= 4 }
        // One entry per physical gate; a twin mapped twice adds its floors (BOS E12 is mapped at
        // level 3 and again at 3;1). Twins in different terminals are different gates however close.
        // Which terminal a gate is in is only worked out when it matters (a possible twin, or a
        // repeated name), and once per gate.
        var terminalOf: [Int64: String?] = [:]
        func terminal(of feature: IndoorFeature) -> String? {
            if let known = terminalOf[feature.id] { return known }
            let name = terminalName(for: feature, among: terminals)
            terminalOf[feature.id] = name
            return name
        }
        // A gate's floors come from its reported mappings; inferred ones (`floorIsGuess`) only
        // when nothing reports one, and then the row's floor is a guess.
        var kept: [(feature: IndoorFeature, name: String, levels: Set<Double>, guessed: Set<Double>, members: Set<Int64>)] = []
        for feature in features where feature.kind == .gate {
            let levels = feature.floorIsGuess ? [] : Set(feature.levels)
            let guessed = feature.floorIsGuess ? Set(feature.levels) : []
            guard let name = feature.name, !name.isEmpty else { continue }
            let here = CLLocation(latitude: feature.centroid.latitude, longitude: feature.centroid.longitude)
            if let twin = kept.firstIndex(where: { $0.name == name
                && CLLocation(latitude: $0.feature.centroid.latitude, longitude: $0.feature.centroid.longitude).distance(from: here) < 150
                && terminal(of: $0.feature) == terminal(of: feature) }) {
                kept[twin].levels.formUnion(levels)
                kept[twin].guessed.formUnion(guessed)
                kept[twin].members.insert(feature.id)
                continue
            }
            kept.append((feature, name, levels, guessed, [feature.id]))
        }
        let counts = Dictionary(kept.map { ($0.name, 1) }, uniquingKeysWith: +)
        return kept.map { feature, name, levels, guessed, members in
            var label = name
            // The terminal it's in, else the nearest within 400 m (a pier mapped outside the
            // terminal's outline still belongs to it).
            if counts[name, default: 0] > 1, let terminal = terminal(of: feature) {
                label = "\(name) · \(terminal)"
            }
            let isGuess = levels.isEmpty && !guessed.isEmpty
            let floors = (isGuess ? guessed : levels).sorted()
            var gate = IndoorPOI(id: "gate:\(feature.id)", name: label, category: .gate,
                                 level: floors.first, coordinate: feature.centroid, additionalLevels: floors)
            gate.floorIsGuess = isGuess
            return (gate, members)
        }
    }

    nonisolated private static func terminalName(for feature: IndoorFeature, among terminals: [IndoorFeature]) -> String? {
        if let inside = terminals.first(where: { isInside($0.coordinates, feature) }) { return inside.name }
        var best: (name: String, distance: Double)?
        for terminal in terminals {
            guard let name = terminal.name else { continue }
            let distance = boundaryDistance(terminal.coordinates, to: feature.centroid)
            if distance < 400, distance < (best?.distance ?? .infinity) { best = (name, distance) }
        }
        return best?.name
    }

    /// Named ground places, one per name within a short walk: a garage is often both an outline
    /// and a point, and a station both a node and its building.
    nonisolated static func groundPlaces(in features: [IndoorFeature]) -> [IndoorPOI] {
        var kept: [IndoorPOI] = []
        let terminals = features.filter { $0.kind == .footprint && $0.subtype == "terminal" && $0.coordinates.count >= 4 }
        // A train station is placed by where it is, not by whether it has a floor tag: one
        // outside every terminal is how you arrive (O'Hare's Blue Line, mapped at level -2, sits
        // beyond the terminal outlines); one inside a terminal is on that terminal's plan.
        // Whatever it was drawn as (an amenity point, or a room: BOS's "Airport Station" is an
        // `indoor=yes` way), a station is a station.
        let stations = features.filter { feature in
            ![.landside, .footprint].contains(feature.kind) && ["rail_station", "bus_station"].contains(feature.subtype ?? "")
                && !terminals.contains { isInside($0.coordinates, feature) }
        }
        for feature in features.filter({ $0.kind == .landside }) + stations {
            let kind = IndoorMapParsing.Landside(rawValue: feature.subtype ?? "")
            // An unnamed taxi rank or pick-up point is still a real place to stand.
            let fallback: String? = switch kind {
            case .taxi: "Taxi"
            case .pickup: "Pick-up"
            case .carRental: "Rental Cars"
            // Only beside a terminal: an unnamed garage a kilometre out is as likely a hotel's.
            case .garage where terminals.contains(where: { isInside($0.coordinates, feature)
                || boundaryDistance($0.coordinates, to: feature.centroid) < 250 }): "Parking Garage"
            default: nil
            }
            guard let name = feature.name.flatMap({ $0.isEmpty ? nil : $0 }) ?? fallback,
                  !isBehindTheScenes(name) else { continue }
            // An outline's name goes inside it; a curb mapped as a line, on the line.
            let coordinate = feature.isArea ? Self.labelPoint(of: feature.coordinates)
                : feature.coordinates[feature.coordinates.count / 2]
            let category = IndoorPOI.category(osmKind: .landside, subtype: feature.subtype)
            let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            // SFO's "Garage A" is both a car park and the AirTrain stop beside it: same name,
            // different places, so only the same kind of place merges.
            // Different lines (Newark's AirTrain stop beside the NJ Transit platforms) are two.
            if kept.contains(where: { $0.name == name && $0.category == category
                && ($0.detail == nil || feature.detail == nil || $0.detail == feature.detail)
                && CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude).distance(from: here) < 150 }) {
                continue
            }
            kept.append(IndoorPOI(id: "ground:\(feature.id)", name: name, category: category,
                                  level: nil, coordinate: coordinate, hint: feature.subtype,
                                  label: shortLabel(name, at: coordinate, terminals: terminals), detail: feature.detail))
        }
        return kept
    }

    /// "Terminal 4 Pick-Up B" beside Terminal 4 is "Pick-Up B" on the map: the terminal's own
    /// name is on its outline, and repeated four times it pushed out the letters that tell the
    /// curbs apart. Only beside that terminal (within 250 m), and never down to nothing.
    nonisolated static func shortLabel(_ name: String, at coordinate: CLLocationCoordinate2D, terminals: [IndoorFeature]) -> String? {
        for terminal in terminals {
            guard let prefix = terminal.name, !prefix.isEmpty, name.count > prefix.count + 2,
                  name.lowercased().hasPrefix(prefix.lowercased()),
                  // "Terminal 4" isn't the start of "Terminal 40 Garage".
                  let next = name.dropFirst(prefix.count).first, " -–:,".contains(next) else { continue }
            let rest = String(name.dropFirst(prefix.count).drop { " -–:,".contains($0) })
            guard let first = rest.first, first.isLetter || first.isNumber,
                  contains(terminal.coordinates, coordinate) || boundaryDistance(terminal.coordinates, to: coordinate) < 250 else { continue }
            return first.isLowercase ? first.uppercased() + rest.dropFirst() : rest
        }
        return nil
    }

    /// Lots no traveller parks in: the impound, staff parking, the ride-hail drivers' holding lot.
    /// Mapped data seldom says `access=private` for these, but the name always does.
    nonisolated static func isBehindTheScenes(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["impound", "employee", "staff", "police", "rikers", "staging", "hold lot", "holding lot",
                "livery", "crew", "authorized", "contractor", "(closed)", "closed)", "equipment", "tow ",
                "towing", "cargo", "permit"].contains { lower.contains($0) }
    }

    /// Where an outline's name goes: its centroid when that's inside it, else the vertex average
    /// nudged to the nearest corner (an L-shaped garage's centroid can sit in the road).
    nonisolated static func labelPoint(of ring: [CLLocationCoordinate2D]) -> CLLocationCoordinate2D {
        let points = ring.count > 1 && ring.first?.latitude == ring.last?.latitude
            && ring.first?.longitude == ring.last?.longitude ? Array(ring.dropLast()) : ring
        guard !points.isEmpty else { return CLLocationCoordinate2D(latitude: 0, longitude: 0) }
        let mean = CLLocationCoordinate2D(latitude: points.map(\.latitude).reduce(0, +) / Double(points.count),
                                          longitude: points.map(\.longitude).reduce(0, +) / Double(points.count))
        if ring.count < 4 || contains(ring, mean) { return mean }
        let origin = MKMapPoint(mean)
        return points.min { MKMapPoint($0).distance(to: origin) < MKMapPoint($1).distance(to: origin) } ?? mean
    }

    static func defaultLevel(in features: [IndoorFeature]) -> Double? { fullestLevel(in: features).level }

    /// The floor a plan opens on. A mall opens on its street floor, as Apple's do, when the fullest floor
    /// is above it: Square One, Rideau Centre, VivoCity and Riem Arcaden have a few more stores mapped
    /// upstairs. Not when the street floor has under a quarter as much mapped, nor when the mall is
    /// mostly underground (the Oculus, the Forum des Halles).
    /// A public building opens on its ground floor too when the basement has more mapped but less than
    /// twice as much: a courthouse's jury rooms fill its basement, and its door is upstairs. It never opens
    /// above floor 0, however little of that is mapped: Bowling Green's Psychology Building has 11 of its 15
    /// rooms on the top floor (#229). A floor 0 with no room to show doesn't count: all Tarrant County College
    /// Southeast has on it, in the building with SE06's study rooms, is a book box. Then, and with no floor 0, the mall's rule stands: the lowest may be a lower level,
    /// as at Henderson's Multigenerational Center, entered on 2 with the outdoor pool's lockers on 1.
    static func openingLevel(in features: [IndoorFeature], isMall: Bool, isHall: Bool = false) -> Double? {
        let fullest = fullestLevel(in: features)
        if isHall, let main = fullest.level, main < 0, fullest.counts[0, default: 0] * 2 > fullest.counts[main, default: 0] { return 0 }
        if isHall, let main = fullest.level, main > 0, fullest.counts[0, default: 0] > 0,
           features.contains(where: { $0.levels.contains(0) && isSomewhereToGo($0) }) { return 0 }
        guard isMall, let main = fullest.level, main > 0, let street = fullest.counts.keys.filter({ $0 >= 0 }).min(), street < main,
              fullest.counts[street, default: 0] * 4 >= fullest.counts[main, default: 0] else { return fullest.level }
        return street
    }

    /// Whether a mapped feature is a room, store or desk, and not a passage or something standing in one.
    private static func isSomewhereToGo(_ feature: IndoorFeature) -> Bool {
        [.room, .area, .shop, .amenity].contains(feature.kind)
            && !["public_bookcase", "vending_machine", "atm", "toilets", "drinking_water", "bench", "elevator", "stairs", "steps",
                 "post_box", "letter_box", "parcel_locker", "waste_basket", "recycling", "telephone", "charging_station",
                 "bicycle_parking", "parking_space", "photo_booth"].contains(feature.subtype ?? "")
    }

    /// The listed floor with the most mapped, and how much each listed floor has.
    private static func fullestLevel(in features: [IndoorFeature]) -> (level: Double?, counts: [Double: Int]) {
        // Prefer useful mapped content. Areas get extra weight, while gates, walls and
        // stairs still make a floor useful when a venue has no room polygons. A mall's car park,
        // mapped space by space (Centro Colombo, 3,100 of them), is not the floor to open on.
        let counts = Dictionary(features.filter {
            $0.kind != .footprint && $0.subtype != "elevator" && $0.subtype != "jet_bridge" && $0.subtype != "parking_space"
        }.flatMap { feature in
            feature.levels.map { ($0, feature.isArea ? 2 : 1) }
        }, uniquingKeysWith: +)
        // Only a floor the floor button lists (`floorValues`).
        let listed = Set(floorValues(in: features))
        let level = counts.keys.filter(listed.contains).max { a, b in
            let ca = counts[a] ?? 0, cb = counts[b] ?? 0
            if ca != cb { return ca < cb }
            if abs(a) != abs(b) { return abs(a) > abs(b) }
            return a > b
        }
        return (level, counts.filter { listed.contains($0.key) })
    }

    /// The listed venue without a plan whose places are loaded, by name.
    @ObservationIgnored private var listedVenue: String?

    /// The map has gone (the car took it): what was loading for it stops. The camera of the map
    /// that comes back starts it again.
    func stop() {
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        refreshTask?.cancel()
        isLoadingDirectory = false
        lastCell = nil
        releaseCells()
        // A search cut short has no answer: asked again when the venue is next on screen.
        if let placesTask, !applePlacesLoaded {
            placesTask.cancel()
            self.placesTask = nil
            applePlacesCenter = nil
        }
    }

    /// Nothing of a venue is held, so there is nothing to `reset`.
    private var isEmpty: Bool {
        listedVenue == nil && placesTask == nil && applePlaces.isEmpty && applePlacesCenter == nil && venueID == nil
            && mapboxRendersInVenue == nil && features.isEmpty && looseFeatures.isEmpty && levels.isEmpty && selectedLevel == nil
            && mainLevel == nil && pois.isEmpty && venueName == nil && venueCenter == nil && currentTerminal == nil && statedFloorOffset == nil
            && venueBoundary.isEmpty && venueProbePoints.isEmpty
    }

    private func reset() {
        // Every settle of a map further out than a plan comes here: clearing what is already clear
        // told each view reading it to redraw.
        guard !isEmpty else { return }
        directoryCache = nil
        planCache = nil
        venuePlacesCache = nil
        listedVenue = nil
        placesTask?.cancel()
        placesTask = nil
        applePlaces = []
        applePlacesCenter = nil
        applePlacesLoaded = false
        venueID = nil
        venueBoundary = []
        venueShapeKey = nil
        venueProbePoints = []
        mapboxRendersInVenue = nil
        features = []
        looseFeatures = []
        levels = []
        selectedLevel = nil
        mainLevel = nil
        pois = []
        venueName = nil
        venueCenter = nil
        currentTerminal = nil
        statedFloorOffset = nil
    }

    private func loadApplePlacesIfNeeded(around center: CLLocationCoordinate2D) {
        #if DEBUG
        // `-WaypointNoApplePlaces YES`: only the bundled places, as on a first visit before
        // Apple's search answers (screenshots of what the bundle alone names).
        if UserDefaults.standard.bool(forKey: "WaypointNoApplePlaces") { return }
        #endif
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        if let previous = applePlacesCenter, previous.distance(from: here) < 150 { return }
        applePlacesCenter = here
        applePlacesLoaded = false
        placesTask?.cancel()
        let requestedVenue = venueID
        let boundary = venueBoundary
        placesTask = Task {
            // A venue the camera only passes over (a pinch through one mall to the next) spends
            // none of MapKit's allowance: the search starts once it has stayed a moment.
            // A venue already answered this session draws at once.
            if await AppleIndoorPlacesService.cachedPlaces(covering: boundary, around: center) == nil {
                try? await Task.sleep(for: .seconds(Self.applePlacesDelay))
            }
            guard !Task.isCancelled else { return }
            // Places found so far are drawn as the searches come in, nearest first, at most
            // every `applePlacesProgressInterval` and only with the camera still, so the whole
            // plan (every floor's shapes, tinted by these places) isn't rebuilt per answer or
            // mid-pinch. The last answer is always drawn, below.
            self.lastApplePlacesShown = .distantPast
            let places = await AppleIndoorPlacesService.places(covering: boundary, around: center, progress: { [weak self] found in
                guard let self, !Task.isCancelled, self.venueID == requestedVenue,
                      Self.showsPartialPlaces(now: Date(), lastShown: self.lastApplePlacesShown,
                                              lastCameraMotion: self.lastCameraMotion) else { return }
                self.lastApplePlacesShown = Date()
                self.show(applePlaces: found)
            })
            guard !Task.isCancelled, self.venueID == requestedVenue else { return }
            self.applePlacesLoaded = true
            self.show(applePlaces: places)
        }
    }

    /// Apple's listings inside the venue, merged with the mapped places.
    func show(applePlaces found: [IndoorPOI]) {
        applePlaces = found.filter { Self.contains(venueBoundary, $0.coordinate) }
        rebuildPOIs()
    }

    /// How long the camera stays on a venue before its places are searched (`loadApplePlacesIfNeeded`).
    nonisolated static let applePlacesDelay: TimeInterval = 0.35
    /// The shortest gap between two partial redraws of Apple's places as they arrive.
    nonisolated static let applePlacesProgressInterval: TimeInterval = 2.5
    /// How long the camera must have been still before a partial redraw.
    nonisolated static let applePlacesSettle: TimeInterval = 0.6

    /// Whether places still arriving are drawn now (`loadApplePlacesIfNeeded`).
    nonisolated static func showsPartialPlaces(now: Date, lastShown: Date, lastCameraMotion: Date) -> Bool {
        now.timeIntervalSince(lastShown) >= applePlacesProgressInterval
            && now.timeIntervalSince(lastCameraMotion) >= applePlacesSettle
    }

    /// OSM points carry floors; Apple's carry better names and coverage. An Apple place takes the
    /// floor of an OSM point with the same name nearby, and duplicates of it are dropped. One with
    /// no twin takes the floor of the room it stands in, then of the nearest mapped place, and
    /// failing both is shown on the venue's main floor — Apple's search has no floor field, and a
    /// store left off the map entirely is worse than one shown on the concourse.
    private func rebuildPOIs() {
        let mapped = features.isEmpty ? looseFeatures : features
        let venueLevels = Self.floorValues(in: mapped)
        let isAirport = isAtAirport
        // Gates come one per physical gate (twins merged, floors combined), the same rows the
        // directory and the plan's gate tags use.
        // Taken from the neighbourhood's rows rather than worked out again from this building
        // alone, so a gate is named the same ("1 · Terminal 7") on the plan and in the directory.
        let mappedIDs = Set(mapped.map(\.id))
        let gates = neighbourhood.gates.filter { !$0.members.isDisjoint(with: mappedIDs) }.map(\.gate)
        let isMall = knownVenue?.kind == .mall || mapped.contains { $0.kind == .footprint && $0.subtype == "mall" }
        // Its own outline's tags, or a listed building whose tags don't say (`KnownVenue.publicBuildings`).
        let isPublicBuilding = mapped.contains { $0.kind == .footprint && $0.isPublicBuilding && (venueID == nil || $0.id == venueID) }
            || (knownVenue.map { KnownVenue.publicBuildings.contains($0.name) } ?? false)
        let osm = gates + Self.mappedPlaces(in: mapped, isAirport: isAirport, isMall: isMall, isHall: knownVenue?.kind == .other,
                                                  isPublicBuilding: isPublicBuilding)
        var matchedOSM = Set<String>()
        var merged: [IndoorPOI] = []
        let osmByName = Self.twinsByName(osm)
        let fixesListings = isMall && !isAirport
        // One store Apple lists twice is dropped here, not in `applePlaces`: the next answer may bring the better one.
        let repeated = fixesListings && venueLevels.count < 2 ? Self.repeatedListings(in: self.applePlaces, mappedByName: osmByName) : []
        let applePlaces = self.applePlaces.indices.filter { !repeated.contains($0) }.map { self.applePlaces[$0] }
        let addressPins = fixesListings ? Self.addressPins(of: applePlaces, stores: mapped) : []
        let branchesInside = fixesListings ? Self.branchesInside(of: applePlaces, stores: mapped) : []
        let venueNames = venueNames(in: mapped)
        func match(_ numbering: FloorNumbering) -> (far: [Int: IndoorPOI], covered: Set<Int>, twins: [IndoorPOI?]) {
            let near = applePlaces.map { Self.mappedTwin(of: $0, among: osmByName[Self.nameKey($0.name)] ?? [], numbering: numbering) }
            let far = fixesListings ? Self.misplacedTwins(of: applePlaces, matched: near, addressPins: addressPins,
                                                          branchesInside: branchesInside, among: osmByName, numbering: numbering) : [:]
            // Then the ones the two maps name a little differently (#235).
            let loose = fixesListings ? Self.looseTwins(of: applePlaces, matched: applePlaces.indices.map { near[$0] ?? far[$0] },
                                                        among: osm, venueNames: venueNames, numbering: numbering) : (twins: [:], covered: [])
            return (far, loose.covered, applePlaces.indices.map { near[$0] ?? far[$0] ?? loose.twins[$0] })
        }
        var matches = match(.unknown)
        // How this venue numbers its floors against the addresses' "Level 2", from the places that have both.
        let calibrated = Self.calibratedOffset(zip(applePlaces, matches.twins), mapped: osmByName, venueLevels: venueLevels)
        let offset = VenueFloorSigns.statedOffset(in: venueBoundary, calibrated: calibrated)
        statedFloorOffset = offset
        // Where the ground floor is 0, an address's "Level 2" is the map's 2 (`StatedFloor.level`).
        let place = venueCenter ?? knownVenue?.center
        let countsGroundAsOne = place.map(VenueFloorSigns.groundIsOne) ?? true
        let statedOffset = offset ?? (countsGroundAsOne ? nil : 0)
        // A mall's stores with no outline round them have only each other to go by.
        let floorNames = venueID.map { neighbourhood.floorNames[$0] ?? [:] } ?? IndoorFloorNames.names(in: mapped, floors: venueLevels)
        // Once that is known, a listing is only ever the mapped store on its own floor (#251). How the country counts isn't
        // knowing it (#253), except at the airports whose numbers were checked.
        let isChecked = place.map(VenueFloorSigns.isNumberedAsSigned) ?? false
        let numbering = FloorNumbering(venueLevels: venueLevels, offset: offset ?? (isChecked ? 0 : nil),
                                       assumed: countsGroundAsOne ? nil : 0, names: floorNames)
        if applePlaces.contains(where: { $0.statedFloor != nil }) { matches = match(numbering) }
        let (far, covered, twins) = matches
        for (index, (place, twin)) in zip(applePlaces, twins).enumerated() where !covered.contains(index) {
            if twin == nil, Self.isAboveVenue(place, venueLevels: venueLevels, offset: statedOffset, names: floorNames) { continue }
            if let twin { matchedOSM.insert(twin.id) }
            let resolved = Self.resolvedFloors(for: place, twin: twin, mapped: mapped, osm: osm,
                                               venueLevels: venueLevels, mainLevel: mainLevel, statedOffset: statedOffset, names: floorNames)
            // A brand's counter pinned at the center's address goes in the store that has it, on that store's floors.
            let host = twin == nil && addressPins.contains(index) ? Self.counterHost(of: place, among: osmByName, listed: applePlaces) : nil
            let floors = host?.floors ?? resolved.floors
            // At an airport Apple's parking, rental cars and named checkpoints get their traveller
            // categories; a mapped twin that says "lounge" or "security" outranks Apple's "food".
            var category = isAirport && place.category == .service
                ? IndoorPOI.category(appleRawCategory: place.hint, name: place.name, isAirport: true) : place.category
            let isRoom = twin.map { Self.isGuessedRoom($0, listedAs: category) } ?? false
            // A twin's guessed shop doesn't override Apple's own category, only a generic one.
            if let twin, isRoom || ![.service, .other].contains(twin.category),
               !twin.categoryIsGuess || [.service, .other].contains(category) { category = twin.category }
            var poi = IndoorPOI(id: place.id, name: place.name, category: category,
                                level: floors.first, coordinate: far[index]?.coordinate ?? host.map { Self.counterSpot(in: $0, outlines: mapped) } ?? place.coordinate,
                                additionalLevels: floors,
                                hint: place.hint ?? twin?.hint)
            poi.floorIsGuess = host == nil && resolved.source == .mainFloor && venueLevels.count > 1
            poi.mappedID = twin?.id
            poi.statedFloor = place.statedFloor
            poi.categoryIsGuess = isRoom
            merged.append(poi)
        }
        merged += osm.filter { !matchedOSM.contains($0.id) }
        if !floorNames.isEmpty {
            for index in merged.indices { merged[index].floorNames = floorNames }
        }
        if let currentTerminal {
            for index in merged.indices where merged[index].terminal == nil { merged[index].terminal = currentTerminal }
        }
        pois = merged
        venueName = Self.venueName(from: applePlaces, osm: features, near: venueCenter)
        nameLevels()
    }

    /// What this center is called, by the list of venues and by its own outline.
    private func venueNames(in mapped: [IndoorFeature]) -> [String] {
        [knownVenue?.name, knownVenue?.shortName].compactMap { $0 }
            + mapped.filter { $0.kind == .footprint && $0.id == venueID }.compactMap(\.name)
    }

    /// `StatedFloor.calibratedOffset` from listings and their mapped twins. One vote per mapped place: two Apple listings of
    /// one store are one piece of evidence, and none when they state different floors, since one of them is another branch.
    /// A name mapped (`mapped`, as `twinsByName`) on both floors the address could mean is none either: the twin is only the branch nearer the
    /// pin (#253). Nor is a "Lower Level" in a venue with floors below the ground, where it needn't be floor 1.
    nonisolated static func calibratedOffset(_ pairs: some Sequence<(IndoorPOI, IndoorPOI?)>, mapped: [String: [IndoorPOI]] = [:],
                                             venueLevels: [Double] = []) -> Double? {
        var votes: [String: (stated: Set<Int>, levels: [Double])] = [:]
        for (place, twin) in pairs {
            guard var stated = place.statedFloor, let twin, !twin.floors.isEmpty else { continue }
            if stated < 0 {
                guard stated == -1, !venueLevels.contains(where: { $0 < 0 }) else { continue }
                stated = 1
            }
            // `StatedFloor.calibratedOffset` drops a place on both candidate floors, so a name's branches count as one place.
            let name = nameKey(unqualified(twin.name))
            var branches = mapped[name] ?? []
            if name != nameKey(place.name) {
                branches += mapped.values.joined().filter { [.food, .shop].contains($0.category) && isLooselySame($0.name, place.name) }
            }
            votes[twin.id, default: ([], twin.floors)].stated.insert(stated)
            votes[twin.id]?.levels += branches.flatMap(\.floors)
        }
        return StatedFloor.calibratedOffset(votes.values.compactMap { vote in
            vote.stated.count == 1 ? vote.stated.first.map { ($0, vote.levels) } : nil
        })
    }

    /// Whether an Apple place is a hall's room (`isRoomName`) that Apple lists under nothing better: it keeps
    /// the room's icon and label. A room Apple knows as a café or a museum is that.
    nonisolated static func isGuessedRoom(_ twin: IndoorPOI, listedAs category: IndoorPOI.Category) -> Bool {
        twin.categoryIsGuess && twin.category == .service && [.service, .other].contains(category)
    }

    /// The mapped (OpenStreetMap) places in a plan, gates aside: named shops, eateries and
    /// amenities, and the named rooms a traveller looks for. In a mall, every named room with a
    /// floor is a tenant: anchors are often mapped as a bare `indoor=room` named "Macy's" or
    /// "Bloomingdales" (Aventura), with no `shop` tag.
    nonisolated static func mappedPlaces(in mapped: [IndoorFeature], isAirport: Bool, isMall: Bool = false,
                                         isHall: Bool = false, isPublicBuilding: Bool = false) -> [IndoorPOI] {
        deduplicated(mapped.compactMap { feature in
            guard feature.kind != .landside, feature.kind != .footprint, feature.kind != .gate,
                  let name = feature.name, !name.isEmpty else { return nil }
            // Rooms count when they're what a traveller looks for: "Baggage Claim 4", "TSA
            // Checkpoint", "Delta Sky Club" are mapped as named rooms more often than as tags.
            var roomCategory = IndoorPOI.category(osmKind: feature.kind, subtype: feature.subtype, name: name, isAirport: isAirport)
            let isRoom = [.room, .area].contains(feature.kind) && feature.isArea && !feature.levels.isEmpty
            let isServiceRoom = isRoom && [.restroom, .security, .checkIn, .baggage, .lounge].contains(roomCategory)
            // A room numbered "3" is a unit, not a name; a mall's `indoor=area` is a hall, not a tenant.
            // A college's or a hotel's "207" is what its door says.
            // In an aquarium, a library or a church the areas are its exhibits, collections and classes.
            let isHallArea = isHall && isRoom && isLabeledArea(feature)
            let isTenant = isMall && isRoom && (isHallArea || (feature.kind == .room && isTenantName(name)) || (isHall && isNumberedRoom(feature)))
            // A tenant is a shop unless its name says it's a restroom or an information desk.
            let guessesCategory = isTenant && roomCategory == .service && tenantCategory(named: name) == .shop
            if isTenant, roomCategory == .service { roomCategory = tenantCategory(named: name) }
            // A campus or courthouse's labs, offices and numbered rooms aren't shops.
            if isHall, guessesCategory, isRoomName(name) || isRoomKind(feature.subtype) || (isHallArea && !isStoreName(name)) {
                roomCategory = .service
            } else if isHall, isPublicBuilding, guessesCategory, !["shop", "retail", "store"].contains(feature.subtype ?? "") {
                roomCategory = publicRoomCategory(named: name)
            }
            guard feature.coordinates.count == 1 || feature.kind == .gate || feature.kind == .shop
                    || feature.kind == .amenity || isServiceRoom || isTenant else { return nil }
            guard feature.coordinates.count == 1 || feature.isArea || feature.subtype == "security_check" else { return nil }
            return IndoorPOI(
                id: "osm:\(feature.id)",
                name: name,
                category: roomCategory,
                level: feature.levels.first,
                coordinate: feature.centroid, additionalLevels: feature.levels, hint: feature.subtype,
                categoryIsGuess: guessesCategory)
        })
    }

    /// One place mapped twice (a point and an outline, or a stale copy beside the new one):
    /// the same name on the same floors within `duplicateReach`. DFW's "Texas Rodeo Bar" is
    /// mapped twice 3 m apart, Dolphin Mall's H&M 10 m apart. The first is kept (the bundle lists
    /// outlines before points).
    nonisolated static let duplicateReach = 15.0

    nonisolated static func deduplicated(_ places: [IndoorPOI]) -> [IndoorPOI] {
        var kept: [IndoorPOI] = []
        // Compared only with those of its own name; one with no letters or numbers matches none.
        var byName: [String: [IndoorPOI]] = [:]
        for place in places {
            let key = nameKey(place.name)
            if !key.isEmpty, byName[key, default: []].contains(where: { other in
                other.floors == place.floors && metres(from: other.coordinate, to: place.coordinate) < duplicateReach
            }) { continue }
            byName[key, default: []].append(place)
            kept.append(place)
        }
        return kept
    }

    /// An Apple place whose own address puts it well above every mapped floor: an office in the
    /// tower over the mall (a high floor over the Oculus, whose plan stops at 3). It isn't in the
    /// venue, and would otherwise be listed on a floor the plan doesn't have.
    nonisolated static func isAboveVenue(_ place: IndoorPOI, venueLevels: [Double], offset: Double? = nil,
                                         names: [Double: String] = [:]) -> Bool {
        // A venue entirely underground (a station's platforms) says nothing about a building above.
        guard let stated = place.statedFloor, let top = venueLevels.max(), venueLevels.count > 1, top >= 0 else { return false }
        return StatedFloor.level(forStatedFloor: stated, venueLevels: venueLevels, offset: offset, names: names) > top + 1
    }

    /// Where a floor for one of Apple's places (which carry none) comes from, best first.
    enum FloorSource: String, Sendable {
        /// An OpenStreetMap place of the same name within 60 m.
        case twin
        /// The address's own words ("Level 2").
        case stated
        /// The smallest mapped room or shop outline it stands in.
        case room
        /// The nearest mapped place with a floor, within a shopfront's width (25 m).
        case neighbour
        /// Nothing says: the venue's busiest floor, a guess.
        case mainFloor
        /// Nothing says and the venue has no main floor.
        case none
    }

    /// A mapped twin knows best; then the address's own words ("Level 2"); then the room it stands
    /// in and its neighbours; failing all of them, the venue's main floor. Static so the Apple
    /// Maps audit (`IndoorAppleAuditTests`) grades places exactly as the map places them.
    nonisolated static func resolvedFloors(for place: IndoorPOI, twin: IndoorPOI?, mapped: [IndoorFeature],
                                           osm: [IndoorPOI], venueLevels: [Double],
                                           mainLevel: Double?, statedOffset: Double? = nil,
                                           names: [Double: String] = [:]) -> (floors: [Double], source: FloorSource) {
        if let twin { return (twin.floors, .twin) }
        if let stated = place.statedFloor {
            return ([StatedFloor.level(forStatedFloor: stated, venueLevels: venueLevels, offset: statedOffset, names: names)], .stated)
        }
        let coordinate = place.coordinate
        let room = mapped
            .filter { $0.isArea && $0.kind != .footprint && $0.kind != .corridor && $0.kind != .area && !$0.levels.isEmpty }
            .filter { contains($0.coordinates, coordinate) }
            .min { area(of: $0.coordinates) < area(of: $1.coordinates) }
        if let room { return (room.levels, .room) }
        let nearest = osm.lazy.filter { isWithin(25, $0.coordinate, coordinate) && !$0.floors.isEmpty }
            .map { ($0, metres(from: $0.coordinate, to: coordinate)) }
            .min { $0.1 < $1.1 }
        if let nearest, nearest.1 < 25 { return (nearest.0.floors, .neighbour) }
        return mainLevel.map { ([$0], .mainFloor) } ?? ([], .none)
    }

    /// The square searched for a listed venue's places: the venue's own circle, kept between a
    /// small plaza and a large park so one venue can't spend every search the app is allowed.
    static func venueSearchArea(for venue: KnownVenue) -> (center: CLLocationCoordinate2D, boundary: [CLLocationCoordinate2D]) {
        (venue.center, square(around: venue.center, halfSide: min(max(venue.radius, 150), 800)))
    }

    static func square(around center: CLLocationCoordinate2D, halfSide metres: Double) -> [CLLocationCoordinate2D] {
        let dLat = metres / 111_320, dLon = metres / (111_320 * cos(center.latitude * .pi / 180))
        return [(-1, -1), (-1, 1), (1, 1), (1, -1), (-1, -1)].map {
            CLLocationCoordinate2D(latitude: center.latitude + Double($0.0) * dLat, longitude: center.longitude + Double($0.1) * dLon)
        }
    }

    /// Even-odd ray cast; fine at building scale where the earth is flat.
    nonisolated static func contains(_ ring: [CLLocationCoordinate2D], _ point: CLLocationCoordinate2D) -> Bool {
        var inside = false
        var j = ring.count - 1
        for i in 0..<ring.count {
            let a = ring[i], b = ring[j]
            if (a.latitude > point.latitude) != (b.latitude > point.latitude),
               point.longitude < (b.longitude - a.longitude) * (point.latitude - a.latitude) / (b.latitude - a.latitude) + a.longitude {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// Square metres, near enough for comparing buildings with each other.
    nonisolated static func area(of ring: [CLLocationCoordinate2D]) -> Double {
        guard ring.count > 2 else { return 0 }
        let metresPerDegreeLat = 111_320.0
        let metresPerDegreeLon = 111_320.0 * cos(ring[0].latitude * .pi / 180)
        var sum = 0.0
        for (a, b) in zip(ring, ring.dropFirst() + [ring[0]]) {
            sum += (a.longitude * metresPerDegreeLon) * (b.latitude * metresPerDegreeLat)
                - (b.longitude * metresPerDegreeLon) * (a.latitude * metresPerDegreeLat)
        }
        return abs(sum) / 2
    }

    /// A name's letters and digits, for comparing. "Gate B22" (Apple) and "B22" (the sign, as the
    /// map labels it) are one gate.
    nonisolated static func nameKey(_ text: String) -> String {
        let lower = text.lowercased()
        let bare = lower.hasPrefix("gate ") ? String(lower.dropFirst(5)) : lower
        return bare.filter { $0.isLetter || $0.isNumber }
    }

    nonisolated static func sameName(_ a: String, _ b: String) -> Bool {
        let x = nameKey(a), y = nameKey(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        return x == y
    }

    /// The venue's own name, in order of how reliably it names the building rather than
    /// something inside or beside it: the terminal/station outline's name, then Apple's station
    /// or terminal place, then the largest named indoor area.
    private static func venueName(from apple: [IndoorPOI], osm: [IndoorFeature], near center: CLLocationCoordinate2D?) -> String? {
        let here = center.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        func distance(_ coordinate: CLLocationCoordinate2D) -> Double {
            guard let here else { return 0 }
            return CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude).distance(from: here)
        }
        // The building that holds most of the floor plan. Around the World Trade Center a dozen
        // station outlines overlap: the nearest is a doorway (Dey Street), the biggest is the
        // next station over (Chambers Street), and the one holding the shops is the Oculus.
        let footprints = osm.filter { $0.kind == .footprint && $0.name != nil && distance($0.centroid) < 350 }
        let inside = osm.filter { $0.kind != .footprint && distance($0.centroid) < 350 }
        let scored = footprints.map { footprint in
            (footprint, inside.filter { Self.contains(footprint.coordinates, $0.centroid) }.count)
        }
        if let best = scored.filter({ $0.1 > 0 }).max(by: { a, b in
            a.1 == b.1 ? Self.area(of: a.0.coordinates) > Self.area(of: b.0.coordinates) : a.1 < b.1
        }) {
            return best.0.name
        }
        let stations = apple.filter { place in
            let name = place.name.lowercased()
            return place.category == .transit && !name.contains("stop") && distance(place.coordinate) < 400
        }
        if let station = stations.min(by: { distance($0.coordinate) < distance($1.coordinate) }) {
            return station.name
        }
        return osm.filter { $0.isArea && $0.name != nil }
            .max { $0.coordinates.count < $1.coordinates.count }?.name
    }
}

