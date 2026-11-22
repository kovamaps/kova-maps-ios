import CoreLocation
import Foundation
import MapKit
import Observation

/// Decides when the map is looking into a building that has floor plans, and which floor to show.
@MainActor
@Observable
final class IndoorViewModel {
    /// Floor plans only mean something once the building fills a decent part of the screen.
    static let maxCameraDistance = 1_400.0
    /// A venue must have this much mapped nearby to be worth switching the map into indoor mode.
    static let minimumFeatures = 8

    private(set) var features: [IndoorFeature] = []
    private(set) var levels: [IndoorLevel] = []
    var selectedLevel: Double?
    /// Every place in the venue: Apple's (no floor) merged with OpenStreetMap's (with floors).
    private(set) var pois: [IndoorPOI] = []
    /// What the "Browse" button calls the venue — "Grand Central Terminal", "Terminal 4".
    private(set) var venueName: String?
    private(set) var venueCenter: CLLocationCoordinate2D?
    private var applePlaces: [IndoorPOI] = []
    /// Not observed: it changes every frame of a pinch. `zoomStep` is the observed, coarse copy.
    @ObservationIgnored private var cameraDistance = Double.greatestFiniteMagnitude
    /// Camera distance rounded to steps of 1.4x, so labels re-declutter as you zoom without
    /// redrawing the whole floor on every frame.
    private(set) var zoomStep = 0
    /// The floor most of the venue is on — where places Apple gives no floor for are shown.
    private var mainLevel: Double?
    /// Mapped places with a floor inside a listed venue that has no outline of its own (a mall).
    private var looseFeatures: [IndoorFeature] = []
    private var applePlacesCenter: CLLocation?
    private var placesTask: Task<Void, Never>?

    private let service: IndoorMapService

    init(service: IndoorMapService = IndoorMapService()) {
        self.service = service
    }
    private var loadTask: Task<Void, Never>?
    private var lastCell: IndoorMapService.Cell?
    /// Whether the current cell's load asked for the airport's surroundings; turning true in the
    /// same cell (the airport recognised from Mapbox's tiles after the cell loaded) loads again.
    private var lastLandside = false
    private var loadGeneration = 0
    private var venueID: Int64?
    private var venueBoundary: [CLLocationCoordinate2D] = []
    private var latestCenter: CLLocationCoordinate2D?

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
    var mapboxStructureCenters: [CLLocationCoordinate2D]? = nil
    /// Where the camera was when Mapbox last reported. A report from more than a kilometre away
    /// (a search fly-to from a city block to JFK) says nothing about here: it counts as no report.
    var mapboxReportCenter: CLLocationCoordinate2D?

    private var currentMapboxReport: [CLLocationCoordinate2D]? {
        guard let centers = mapboxStructureCenters, let at = mapboxReportCenter, let here = latestCenter else { return nil }
        let moved = CLLocation(latitude: at.latitude, longitude: at.longitude)
            .distance(from: CLLocation(latitude: here.latitude, longitude: here.longitude))
        return moved <= 1_000 ? centers : nil
    }

    /// Whether Mapbox draws a plan of *this* venue. Whatever the venue list says, two plans must
    /// never draw over each other: SFO is listed without a Mapbox plan, yet on 2026-11-22 Mapbox's
    /// tiles had one and ours drew on top of it. Only a Mapbox building on our venue counts, so a
    /// mapped terminal a tile away doesn't switch off the plan of one Mapbox doesn't have.
    var mapboxDrawsPlan: Bool {
        (currentMapboxReport ?? []).contains { Self.mapboxCovers(structureCenter: $0, boundary: venueBoundary) }
    }

    /// A Mapbox building is ours when its centre is inside our outline, or just outside it (its
    /// outline may be cut differently, a pier or a hall more or less): within 60 m of the wall.
    nonisolated static func mapboxCovers(structureCenter: CLLocationCoordinate2D, boundary: [CLLocationCoordinate2D]) -> Bool {
        guard boundary.count >= 4 else { return false }
        return contains(boundary, structureCenter) || boundaryDistance(boundary, to: structureCenter) < 60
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

    /// Airport gates from OpenStreetMap, drawn as Apple's yellow tags over Apple's own venue:
    /// MapKit draws the terminal and its shops for apps, but not the gates.
    var gateTags: [IndoorPOI] {
        // Mapbox's airport floor plans carry their own gates.
        guard IndoorRendering.current == .appleMapKit, knownVenue != nil || isShowing, !drawsOwnFloorPlan else { return [] }
        return nearbyGates
    }
    /// Every named gate in the loaded map cells, whichever terminal outline it falls in.
    private(set) var nearbyGates: [IndoorPOI] = []

    /// Outside the terminals: garages and lots, rental cars, AirTrain and rail stations, bus
    /// stations, taxi ranks and pick-up curbs, from every loaded cell. Only airports show them
    /// (`groundPlaceLabels`); a taxi rank on a city street isn't a venue's.
    private(set) var groundPlaces: [IndoorPOI] = []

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

    /// The airport's ground places, thinned like any other labels. Shown with or without a floor
    /// plan: they're outside it, and they're what you look for arriving by car or train.
    var groundPlaceLabels: (badges: [IndoorPOI], dots: [IndoorPOI]) {
        guard isNearAirport else { return ([], []) }
        return Self.declutter(groundPlaces, cameraDistance: zoomDistance)
    }

    /// The directory: the terminal's places, plus how to get in and out at an airport.
    var directoryPOIs: [IndoorPOI] {
        guard isAtAirport else { return pois }
        return Self.directoryRows(pois: pois, gates: nearbyGates, ground: groundPlaces)
    }

    /// An airport's directory: one row per physical gate, from every gate in the loaded cells
    /// (`airportGates`, terminal-qualified where a name repeats), the terminal's other places,
    /// then the ways in and out, one row per name and kind. A gate row from the terminal's own
    /// places (OSM, or Apple's twin of one) gives way to the canonical row for the same gate:
    /// same name, within 150 m. An Apple gate with no mapped twin stays.
    static func directoryRows(pois: [IndoorPOI], gates: [IndoorPOI], ground: [IndoorPOI]) -> [IndoorPOI] {
        func base(_ name: String) -> String { name.components(separatedBy: " · ").first ?? name }
        let others = pois.filter { poi in
            guard poi.category == .gate else { return true }
            let here = CLLocation(latitude: poi.coordinate.latitude, longitude: poi.coordinate.longitude)
            return !gates.contains { gate in
                sameName(base(gate.name), base(poi.name))
                    && CLLocation(latitude: gate.coordinate.latitude, longitude: gate.coordinate.longitude).distance(from: here) < 150
            }
        }
        // One row per name and kind: two "Taxi" ranks are one entry to look up.
        var listed = Set((others + gates).map { "\($0.category.rawValue)|\($0.name)" })
        return gates + others + ground.filter { listed.insert("\($0.category.rawValue)|\($0.name)").inserted }
    }

    var visibleFeatures: [IndoorFeature] {
        guard let selectedLevel else { return [] }
        return features.filter {
            $0.kind != .landside && ($0.kind == .footprint || $0.levels.contains(selectedLevel)) && $0.coordinates.count > 1
        }
    }

    private var zoomDistance: Double { 100 * pow(1.4, Double(zoomStep)) }

    /// Places on the selected floor.
    var visiblePOIs: [IndoorPOI] {
        guard let selectedLevel else { return [] }
        // Escalators, check-in desks and the like only appear once you're close, as in Apple
        // Maps; from further out they're a grey speckle over the shops people are looking for.
        let showsServices = zoomDistance < 320
        return pois.filter {
            // A gate mapped with no floor is still at its stand: its tag shows on every floor
            // rather than vanishing from the plan.
            ($0.floors.contains(selectedLevel) || ($0.category == .gate && $0.floors.isEmpty))
                && (showsServices || !$0.category.isMinor)
        }
    }

    /// A listed venue with no floor plan to draw (a mall, an outdoor district, a theme park, an
    /// airport Mapbox doesn't map): its shops, restaurants and rides go straight on the map, the
    /// way Apple Maps and Google Maps name every storefront once you're close.
    var drawsVenuePlaces: Bool { knownVenue != nil && !isShowing && !pois.isEmpty }

    /// The same thinning as a floor plan's labels, with no floor to filter by.
    var venuePlaceLabels: (badges: [IndoorPOI], dots: [IndoorPOI]) {
        guard drawsVenuePlaces else { return ([], []) }
        return Self.venueLabels(pois, cameraDistance: zoomDistance)
    }

    /// Names for what people come for; plain dots for services until you're close.
    static func venueLabels(_ pois: [IndoorPOI], cameraDistance: Double) -> (badges: [IndoorPOI], dots: [IndoorPOI]) {
        let showsServices = cameraDistance < 320
        let shown = pois.filter { showsServices || !$0.category.isMinor }
        return declutter(shown, cameraDistance: cameraDistance)
    }

    /// Which places get an icon and a name, and which are just a dot, at the current zoom.
    var visibleLabels: (badges: [IndoorPOI], dots: [IndoorPOI]) {
        Self.declutter(visiblePOIs, cameraDistance: zoomDistance)
    }

    /// Apple Maps shows every shop's name once you're close enough and thins them out as you pull
    /// back, so names never pile on top of each other. Same here: the floor is cut into cells
    /// about one label wide at this zoom, and each cell names one place — the rest become dots.
    static func declutter(_ pois: [IndoorPOI], cameraDistance: Double) -> (badges: [IndoorPOI], dots: [IndoorPOI]) {
        // A label is ~90pt wide; on a phone the screen spans roughly the camera distance in metres.
        let cellWidth = max(6, cameraDistance * 0.2)
        let cellHeight = cellWidth * 0.4
        var taken = Set<String>()
        var badges: [IndoorPOI] = [], dots: [IndoorPOI] = []
        // Shops and food first: they're what people browse a terminal for.
        let ordered = pois.enumerated().sorted { a, b in
            let pa = priority(a.element), pb = priority(b.element)
            return pa == pb ? a.offset < b.offset : pa < pb
        }.map(\.element)
        for poi in ordered {
            guard poi.category != .gate else { badges.append(poi); continue }
            let point = MKMapPoint(poi.coordinate)
            let metres = MKMapPointsPerMeterAtLatitude(poi.coordinate.latitude)
            let column = Int((point.x / metres / cellWidth).rounded(.down))
            let row = Int((point.y / metres / cellHeight).rounded(.down))
            if poi.isProminent || cameraDistance < 160, taken.insert("\(row),\(column)").inserted {
                badges.append(poi)
            } else {
                dots.append(poi)
            }
        }
        return (badges, dots)
    }

    private static func priority(_ poi: IndoorPOI) -> Int {
        switch poi.category {
        case .food, .shop, .attraction, .lounge: poi.isProminent ? 0 : 2
        case .transit, .security, .baggage, .checkIn, .ground, .parking: 1
        case .restroom, .info: 3
        default: 4
        }
    }

    var currentLevel: IndoorLevel? { selectedLevel.map(IndoorLevel.init(value:)) }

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

    private func updateKnownVenue(center: CLLocationCoordinate2D, distance: Double) {
        let venue = distance <= Self.maxCameraDistance ? (KnownVenue.at(center) ?? airportHint) : nil
        if venue != knownVenue { knownVenue = venue }
        let airport = distance > Self.maxCameraDistance ? nil
            : (venue?.isAirport == true ? venue : KnownVenue.airport(near: center, reach: Self.groundReach))
        if airport != nearbyAirport { nearbyAirport = airport }
    }

    func cameraChanged(center: CLLocationCoordinate2D, distance: Double) {
        cameraDistance = distance
        updateKnownVenue(center: center, distance: distance)
        let step = Int((log(max(distance, 1) / 100) / log(1.4)).rounded())
        if step != zoomStep { zoomStep = step }
        latestCenter = center
        guard distance <= Self.maxCameraDistance else {
            loadGeneration += 1
            loadTask?.cancel()
            loadTask = nil
            lastCell = nil
            reset()
            if !groundPlaces.isEmpty { groundPlaces = [] }
            if mapboxStructureCenters != nil { mapboxStructureCenters = nil }
            if mapboxReportCenter != nil { mapboxReportCenter = nil }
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
            loadTask = Task { [service] in
                let neighbours = IndoorMapService.neighbours(of: cell)
                // Whatever's on hand (memory, disk, bundle), for this cell and the ones around it,
                // shows straight away, while the network or the airport's surroundings load.
                await service.loadStoredOnly(cell)
                for neighbour in neighbours { await service.loadStoredOnly(neighbour) }
                // Draws whatever is on hand for the cell and its neighbours: over an airport road
                // whose own cell has nothing (or failed), the bundled terminal next door still shows;
                // and over open water nothing is on hand, which clears the terminal just left (the
                // service never forgets a cell, so empty really means nothing near).
                @MainActor func show() async {
                    let all = await service.cachedFeatures(in: [cell] + neighbours)
                    // Checked after the read: a pan or zoom-out during it supersedes this load.
                    guard !Task.isCancelled, generation == self.loadGeneration,
                          let currentCenter = self.latestCenter else { return }
                    self.apply(all, around: currentCenter, distance: self.cameraDistance)
                }
                var loaded = await service.hasLoaded(cell, includesLandside: landside)
                if !loaded { await show() }
                var attempt = 0
                while !loaded, attempt < 3, !Task.isCancelled {
                    if attempt > 0 { try? await Task.sleep(for: .seconds(Double(attempt) * 3)) }
                    guard !Task.isCancelled else { return }
                    loaded = await service.load(cell, includesLandside: landside)
                    attempt += 1
                    // A CDN copy arrives before its landside upgrade: draw it meanwhile.
                    if !loaded { await show() }
                }
                guard !Task.isCancelled, generation == self.loadGeneration else { return }
                if !loaded { self.loadTask = nil }
                await show()
            }
        } else {
            let generation = loadGeneration
            Task { [service] in
                let all = await service.cachedFeatures(in: [cell] + IndoorMapService.neighbours(of: cell))
                guard generation == self.loadGeneration, let currentCenter = self.latestCenter else { return }
                self.apply(all, around: currentCenter, distance: self.cameraDistance)
            }
        }
    }

    /// Select one mapped building before deriving floors or directory entries from it.
    static func selectVenue(in all: [IndoorFeature], around center: CLLocationCoordinate2D,
                            radius: Double) -> (footprint: IndoorFeature, contents: [IndoorFeature])? {
        selectVenue(from: venueOutlines(in: all), around: center, radius: radius)
    }

    /// Every outline with enough inside it to be a venue, with what's inside.
    static func venueOutlines(in all: [IndoorFeature]) -> [(footprint: IndoorFeature, contents: [IndoorFeature])] {
        all.filter { $0.kind == .footprint && $0.coordinates.count >= 4 }.compactMap { footprint in
            let contents = all.filter { $0.kind != .footprint && $0.kind != .landside && isInside(footprint.coordinates, $0) }
            // Lifts are mapped on every floor of every building; they don't make one a venue.
            guard contents.filter({ $0.subtype != "elevator" }).count >= minimumFeatures else { return nil }
            return (footprint, contents)
        }
    }

    static func selectVenue(from outlines: [(footprint: IndoorFeature, contents: [IndoorFeature])],
                            around center: CLLocationCoordinate2D, radius: Double) -> (footprint: IndoorFeature, contents: [IndoorFeature])? {
        let candidates = outlines.compactMap { footprint, contents -> (IndoorFeature, [IndoorFeature], Double)? in
            let distance = contains(footprint.coordinates, center) ? 0 : boundaryDistance(footprint.coordinates, to: center)
            guard distance <= radius else { return nil }
            return (footprint, contents, distance)
        }
        guard let best = candidates.min(by: {
            $0.2 == $1.2 ? area(of: $0.0.coordinates) < area(of: $1.0.coordinates) : $0.2 < $1.2
        }) else { return nil }
        return (best.0, best.1)
    }

    /// Inside, or a point standing on the outline itself: BOS's Terminal A satellite gates are
    /// mapped exactly on its wall, where an even-odd test can fall either way.
    static func isInside(_ ring: [CLLocationCoordinate2D], _ feature: IndoorFeature) -> Bool {
        let point = feature.centroid
        if contains(ring, point) { return true }
        return feature.coordinates.count == 1 && boundaryDistance(ring, to: point) < 1.5
    }

    nonisolated private static func boundaryDistance(_ ring: [CLLocationCoordinate2D], to point: CLLocationCoordinate2D) -> Double {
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

    private func apply(_ all: [IndoorFeature], around center: CLLocationCoordinate2D, distance: Double) {
        var seen = Set<Int64>()
        let unique = all.filter { seen.insert($0.id).inserted }
        let gates = Self.airportGates(in: unique)
        // Only buildings that can be the venue own places: a sub-outline with too little in it
        // never becomes one, so a floor queued for it would never apply.
        let venues = Self.venueOutlines(in: unique)
        outlines = venues.map(\.footprint)
        // Compared by what's shown, not just ids: a twin arriving later adds floors to a gate
        // whose id doesn't change.
        if gates.map(Self.shownKey) != nearbyGates.map(Self.shownKey) { nearbyGates = gates }
        let ground = Self.groundPlaces(in: unique)
        if ground.map(Self.shownKey) != groundPlaces.map(Self.shownKey) { groundPlaces = ground }
        guard let venue = Self.selectVenue(from: venues, around: center, radius: Self.venueRadius(forCameraDistance: distance)) else {
            // Only clear what an OpenStreetMap venue left behind; resetting on every camera move
            // would cancel the Apple search below before it ever finished.
            if venueID != nil || !features.isEmpty { reset() }
            if let knownVenue {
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
        if venueID != venue.footprint.id { reset() }
        venueID = venue.footprint.id
        venueBoundary = venue.footprint.coordinates
        // Gates on the terminal's piers, drawn outside its outline but nearest its wall (ORD B22,
        // 55 m out), are its gates too: on its plan and its floor list.
        let contentIDs = Set(venue.contents.map(\.id))
        // Cheap box test first (150 m ≈ 0.0014° of latitude, wider in longitude away from the
        // equator), so the wall distances run only for gates near this terminal.
        let lats = venue.footprint.coordinates.map(\.latitude), lons = venue.footprint.coordinates.map(\.longitude)
        let pad = 0.0014, lonPad = pad / max(0.2, cos((lats.first ?? 0) * .pi / 180))
        let pierGates = unique.filter { feature in
            guard feature.kind == .gate, !contentIDs.contains(feature.id), feature.coordinates.count == 1 else { return false }
            let point = feature.centroid
            guard point.latitude > (lats.min() ?? 0) - pad, point.latitude < (lats.max() ?? 0) + pad,
                  point.longitude > (lons.min() ?? 0) - lonPad, point.longitude < (lons.max() ?? 0) + lonPad else { return false }
            return Self.owner(of: point, among: outlines) == venue.footprint.id
        }
        let scoped = [venue.footprint] + venue.contents + pierGates
        let values = Set((venue.contents + pierGates).flatMap(\.levels)).sorted()
        let newLevels = values.map(IndoorLevel.init(value:))
        let previous = selectedLevel
        features = scoped
        venueCenter = venue.footprint.centroid
        mainLevel = Self.defaultLevel(in: venue.contents)
        loadApplePlacesIfNeeded(around: venueCenter ?? center)
        rebuildPOIs()
        if newLevels != levels { levels = newLevels }
        // A pending row's floor applies in its own building; one with no outline to go by, when
        // the camera has landed on it.
        // Landing on the place settles it too: the venue chosen with the camera on it is the one
        // the traveller sees (SFO's C gates sit on the wall Terminal 1 shares with Boarding Area C).
        let pendingHere = pendingFocus.map { pending in
            isCameraAt(pending.coordinate)
                || (pending.owner.map({ $0 == venue.footprint.id }) ?? Self.belongs(pending.coordinate, to: venue.footprint.coordinates))
        } ?? false
        if pendingHere, let pending = pendingFocus, Date() < pending.expires,
           let floor = pending.floors.first(where: { values.contains($0) }) {
            // A directory row in another terminal: its floor, once that terminal is the venue.
            selectedLevel = floor
            pendingFocus = nil
        } else if let previous, values.contains(previous) {
            selectedLevel = previous
        } else {
            selectedLevel = Self.defaultLevel(in: venue.contents)
        }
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
        // Nearest wall; on a shared wall (a tie), the smaller building, as venue selection does.
        var bestArea = Double.infinity
        for outline in outlines {
            let distance = boundaryDistance(outline.coordinates, to: coordinate)
            guard distance < 150 else { continue }
            let outlineArea = area(of: outline.coordinates)
            if distance < (best?.distance ?? .infinity) || (distance == best?.distance && outlineArea < bestArea) {
                best = (outline.id, distance)
                bestArea = outlineArea
            }
        }
        return best?.id
    }

    nonisolated static func shownKey(_ poi: IndoorPOI) -> String {
        "\(poi.id)|\(poi.name)|\(poi.floors)|\(poi.coordinate.latitude),\(poi.coordinate.longitude)"
    }

    /// A place belongs to a terminal when it's inside the outline or within 150 m of its wall:
    /// piers and gates are often drawn just outside (285 of 727 floor-tagged bundled gates).
    nonisolated static func belongs(_ coordinate: CLLocationCoordinate2D, to ring: [CLLocationCoordinate2D]) -> Bool {
        guard ring.count >= 4 else { return false }
        return contains(ring, coordinate) || boundaryDistance(ring, to: coordinate) < 150
    }

    /// The camera flies to a tapped row's own coordinate, so arriving there settles which
    /// terminal it was in, whatever the outlines say.
    private func isCameraAt(_ coordinate: CLLocationCoordinate2D) -> Bool {
        guard let latestCenter else { return false }
        return CLLocation(latitude: latestCenter.latitude, longitude: latestCenter.longitude)
            .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)) < 50
    }

    /// Called when a directory row is tapped, before the camera flies there.
    func focus(on poi: IndoorPOI) {
        let owner = Self.owner(of: poi.coordinate, among: outlines)
        let inShowingBuilding = venueID.map { id in owner.map({ $0 == id }) ?? Self.belongs(poi.coordinate, to: venueBoundary) } ?? false
        if inShowingBuilding {
            pendingFocus = nil
            if let selectedLevel, poi.floors.contains(selectedLevel) { return }
            if let level = poi.floors.first(where: { Set(levels.map(\.value)).contains($0) }) { selectedLevel = level }
        } else {
            // Applied when that building is the venue (or, with no outline to go by, when the
            // camera lands on the place).
            pendingFocus = poi.floors.isEmpty ? nil : (poi.coordinate, poi.floors, owner, Date().addingTimeInterval(15))
        }
    }

    /// Every gate in the loaded cells, one per gate: the same name twice within 150 m is one
    /// gate mapped twice, further apart it's two (JFK has a Gate 1 in Terminal 7 and another in
    /// Terminal 8). Names shared by different gates carry their terminal: "1 · Terminal 7".
    static func airportGates(in features: [IndoorFeature]) -> [IndoorPOI] {
        let terminals = features.filter { $0.kind == .footprint && $0.subtype == "terminal" && $0.coordinates.count >= 4 }
        // One entry per physical gate; a twin mapped twice adds its floors (BOS E12 is mapped at
        // level 3 and again at 3;1). Twins in different terminals are different gates however close.
        // Which terminal a gate is in is only worked out when it matters (a possible twin, or a
        // repeated name), and once per gate: this runs on every camera move.
        var terminalOf: [Int64: String?] = [:]
        func terminal(of feature: IndoorFeature) -> String? {
            if let known = terminalOf[feature.id] { return known }
            let name = terminalName(for: feature, among: terminals)
            terminalOf[feature.id] = name
            return name
        }
        var kept: [(feature: IndoorFeature, name: String, levels: Set<Double>)] = []
        for feature in features where feature.kind == .gate {
            guard let name = feature.name, !name.isEmpty else { continue }
            let here = CLLocation(latitude: feature.centroid.latitude, longitude: feature.centroid.longitude)
            if let twin = kept.firstIndex(where: { $0.name == name
                && CLLocation(latitude: $0.feature.centroid.latitude, longitude: $0.feature.centroid.longitude).distance(from: here) < 150
                && terminal(of: $0.feature) == terminal(of: feature) }) {
                kept[twin].levels.formUnion(feature.levels)
                continue
            }
            kept.append((feature, name, Set(feature.levels)))
        }
        let counts = Dictionary(kept.map { ($0.name, 1) }, uniquingKeysWith: +)
        return kept.map { feature, name, levels in
            var label = name
            // The terminal it's in, else the nearest within 400 m (a pier mapped outside the
            // terminal's outline still belongs to it).
            if counts[name, default: 0] > 1, let terminal = terminal(of: feature) {
                label = "\(name) · \(terminal)"
            }
            let floors = levels.sorted()
            return IndoorPOI(id: "gate:\(feature.id)", name: label, category: .gate,
                             level: floors.first, coordinate: feature.centroid, additionalLevels: floors)
        }
    }

    private static func terminalName(for feature: IndoorFeature, among terminals: [IndoorFeature]) -> String? {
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
    static func groundPlaces(in features: [IndoorFeature]) -> [IndoorPOI] {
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
            if kept.contains(where: { $0.name == name && $0.category == category
                && CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude).distance(from: here) < 150 }) {
                continue
            }
            kept.append(IndoorPOI(id: "ground:\(feature.id)", name: name, category: category,
                                  level: nil, coordinate: coordinate, hint: feature.subtype))
        }
        return kept
    }

    /// Lots no traveller parks in: the impound, staff parking, the ride-hail drivers' holding lot.
    /// Mapped data seldom says `access=private` for these, but the name always does.
    static func isBehindTheScenes(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["impound", "employee", "staff", "police", "rikers", "staging", "hold lot", "holding lot",
                "livery", "crew", "authorized", "contractor", "(closed)", "closed)", "equipment", "tow ",
                "towing", "cargo", "permit"].contains { lower.contains($0) }
    }

    /// Where an outline's name goes: its centroid when that's inside it, else the vertex average
    /// nudged to the nearest corner (an L-shaped garage's centroid can sit in the road).
    static func labelPoint(of ring: [CLLocationCoordinate2D]) -> CLLocationCoordinate2D {
        let points = ring.count > 1 && ring.first?.latitude == ring.last?.latitude
            && ring.first?.longitude == ring.last?.longitude ? Array(ring.dropLast()) : ring
        guard !points.isEmpty else { return CLLocationCoordinate2D(latitude: 0, longitude: 0) }
        let mean = CLLocationCoordinate2D(latitude: points.map(\.latitude).reduce(0, +) / Double(points.count),
                                          longitude: points.map(\.longitude).reduce(0, +) / Double(points.count))
        if ring.count < 4 || contains(ring, mean) { return mean }
        let origin = MKMapPoint(mean)
        return points.min { MKMapPoint($0).distance(to: origin) < MKMapPoint($1).distance(to: origin) } ?? mean
    }

    static func defaultLevel(in features: [IndoorFeature]) -> Double? {
        // Prefer useful mapped content. Areas get extra weight, while gates, walls and
        // stairs still make a floor useful when a venue has no room polygons.
        let counts = Dictionary(features.filter { $0.kind != .footprint && $0.subtype != "elevator" }.flatMap { feature in
            feature.levels.map { ($0, feature.isArea ? 2 : 1) }
        }, uniquingKeysWith: +)
        return counts.keys.max { a, b in
            let ca = counts[a] ?? 0, cb = counts[b] ?? 0
            if ca != cb { return ca < cb }
            if abs(a) != abs(b) { return abs(a) > abs(b) }
            return a > b
        }
    }

    private func reset() {
        placesTask?.cancel()
        placesTask = nil
        applePlaces = []
        applePlacesCenter = nil
        applePlacesLoaded = false
        venueID = nil
        venueBoundary = []
        features = []
        looseFeatures = []
        levels = []
        selectedLevel = nil
        mainLevel = nil
        pois = []
        venueName = nil
        venueCenter = nil
    }

    private func loadApplePlacesIfNeeded(around center: CLLocationCoordinate2D) {
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        if let previous = applePlacesCenter, previous.distance(from: here) < 150 { return }
        applePlacesCenter = here
        applePlacesLoaded = false
        placesTask?.cancel()
        let requestedVenue = venueID
        let boundary = venueBoundary
        placesTask = Task {
            let places = await AppleIndoorPlacesService.places(covering: boundary, around: center)
            guard !Task.isCancelled, self.venueID == requestedVenue else { return }
            self.applePlaces = places.filter { Self.contains(self.venueBoundary, $0.coordinate) }
            self.applePlacesLoaded = true
            self.rebuildPOIs()
        }
    }

    /// OSM points carry floors; Apple's carry better names and coverage. An Apple place takes the
    /// floor of an OSM point with the same name nearby, and duplicates of it are dropped. One with
    /// no twin takes the floor of the room it stands in, then of the nearest mapped place, and
    /// failing both is shown on the venue's main floor — Apple's search has no floor field, and a
    /// store left off the map entirely is worse than one shown on the concourse.
    private func rebuildPOIs() {
        let mapped = features.isEmpty ? looseFeatures : features
        let venueLevels = Set(mapped.flatMap(\.levels)).sorted()
        let isAirport = isAtAirport
        // Gates come one per physical gate (twins merged, floors combined), the same rows the
        // directory and the plan's gate tags use.
        let osm: [IndoorPOI] = Self.airportGates(in: mapped) + mapped.compactMap { feature in
            guard feature.kind != .landside, feature.kind != .footprint, feature.kind != .gate,
                  let name = feature.name, !name.isEmpty else { return nil }
            // Rooms count when they're what a traveller looks for: "Baggage Claim 4", "TSA
            // Checkpoint", "Delta Sky Club" are mapped as named rooms more often than as tags.
            let roomCategory = IndoorPOI.category(osmKind: feature.kind, subtype: feature.subtype, name: name, isAirport: isAirport)
            let isServiceRoom = [.room, .area].contains(feature.kind) && feature.isArea && !feature.levels.isEmpty
                && [.restroom, .security, .checkIn, .baggage, .lounge].contains(roomCategory)
            guard feature.coordinates.count == 1 || feature.kind == .gate || feature.kind == .shop
                    || feature.kind == .amenity || isServiceRoom else { return nil }
            guard feature.coordinates.count == 1 || feature.isArea else { return nil }
            return IndoorPOI(
                id: "osm:\(feature.id)",
                name: name,
                category: roomCategory,
                level: feature.levels.first,
                coordinate: feature.centroid, additionalLevels: feature.levels, hint: feature.subtype)
        }
        var matchedOSM = Set<String>()
        var merged: [IndoorPOI] = []
        for place in applePlaces {
            let location = CLLocation(latitude: place.coordinate.latitude, longitude: place.coordinate.longitude)
            let twin = osm.first { candidate in
                // "Gate 1 · Terminal 7" is Apple's "Gate 1".
                Self.sameName(candidate.name.components(separatedBy: " · ").first ?? candidate.name, place.name)
                    && CLLocation(latitude: candidate.coordinate.latitude, longitude: candidate.coordinate.longitude)
                        .distance(from: location) < 60
            }
            if let twin { matchedOSM.insert(twin.id) }
            // A mapped twin knows best; then the address's own words ("Level 2"); then the room
            // it stands in and its neighbours.
            let floors = twin?.floors
                ?? place.statedFloor.map { [StatedFloor.level(forStatedFloor: $0, venueLevels: venueLevels)] }
                ?? floors(at: place.coordinate, among: osm)
            // At an airport Apple's parking, rental cars and named checkpoints get their traveller
            // categories; a mapped twin that says "lounge" or "security" outranks Apple's "food".
            var category = isAirport && place.category == .service
                ? IndoorPOI.category(appleRawCategory: place.hint, name: place.name, isAirport: true) : place.category
            if let twin, ![.service, .other].contains(twin.category) { category = twin.category }
            merged.append(IndoorPOI(id: place.id, name: place.name, category: category,
                                    level: floors.first, coordinate: place.coordinate, additionalLevels: floors,
                                    hint: place.hint ?? twin?.hint))
        }
        merged += osm.filter { !matchedOSM.contains($0.id) }
        pois = merged
        venueName = Self.venueName(from: applePlaces, osm: features, near: venueCenter)
    }

    /// Floors for a place with no floor of its own: the smallest room around it, else the nearest
    /// place within a shopfront's width, else the venue's main floor.
    private func floors(at coordinate: CLLocationCoordinate2D, among osm: [IndoorPOI]) -> [Double] {
        let room = (features.isEmpty ? looseFeatures : features)
            .filter { $0.isArea && $0.kind != .footprint && $0.kind != .corridor && $0.kind != .area && !$0.levels.isEmpty }
            .filter { Self.contains($0.coordinates, coordinate) }
            .min { Self.area(of: $0.coordinates) < Self.area(of: $1.coordinates) }
        if let room { return room.levels }
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let nearest = osm.filter { !$0.floors.isEmpty }.map { poi in
            (poi, CLLocation(latitude: poi.coordinate.latitude, longitude: poi.coordinate.longitude).distance(from: here))
        }.min { $0.1 < $1.1 }
        if let nearest, nearest.1 < 25 { return nearest.0.floors }
        return mainLevel.map { [$0] } ?? []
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

    static func sameName(_ a: String, _ b: String) -> Bool {
        // "Gate B22" (Apple) and "B22" (the sign, as the map labels it) are one gate.
        func key(_ text: String) -> String {
            let lower = text.lowercased()
            let bare = lower.hasPrefix("gate ") ? String(lower.dropFirst(5)) : lower
            return bare.filter { $0.isLetter || $0.isNumber }
        }
        let x = key(a), y = key(b)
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

