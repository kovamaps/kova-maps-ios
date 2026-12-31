import CoreLocation
import MapKit

/// Apple's own places inside a venue — restrooms, escalators, check-in desks, shops — from
/// MapKit's points-of-interest search, which third-party apps may use even though Apple's indoor
/// floor plans are not public. These are the same places Apple Maps draws on its indoor maps.
enum AppleIndoorPlacesService {
    /// Most requests a venue may spend. MapKit throttles an app at roughly 50 searches a minute,
    /// and routing and search still need theirs.
    static let maxRequests = 24

    /// One request caps out around 50 results, so the building is covered by a grid of small
    /// searches sized to its outline — a 900m terminal needs far more than a station hall.
    ///
    /// The circles nearest `center` go first, and `progress` hears every place found so far
    /// after each batch, so the stores in view are named within seconds rather than after the
    /// last of forty searches. A search MapKit refused (throttled, offline) is tried again once
    /// the pacer allows; a venue answered in full is kept for the session (`ApplePlacesCache`), so
    /// going back to it costs no searches. Kept in memory only: nothing of Apple's is written to disk.
    ///
    /// `search` and `cache` stand in for MapKit and the session cache in tests.
    static func places(covering ring: [CLLocationCoordinate2D], around center: CLLocationCoordinate2D,
                       search: (@Sendable (CLLocationCoordinate2D, Double) async -> [IndoorPOI]?)? = nil,
                       cache: ApplePlacesCache = .shared,
                       progress: (@MainActor @Sendable ([IndoorPOI]) -> Void)? = nil) async -> [IndoorPOI] {
        let search = search ?? { await searchOrFail(at: $0, radius: $1) }
        let key = ApplePlacesCache.key(for: ring, around: center)
        if let cached = await cache.places(for: key) { return cached }
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        var points = searchCentres(covering: ring, around: center).sorted {
            CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude).distance(from: here)
                < CLLocation(latitude: $1.coordinate.latitude, longitude: $1.coordinate.longitude).distance(from: here)
        }
        var all: [IndoorPOI] = []
        var seen = Set<String>()
        var refinements = 0
        var failed: [(coordinate: CLLocationCoordinate2D, radius: Double)] = []
        var retries = 0
        var lastHeard = 0
        // A few at a time so a big terminal doesn't burn the whole per-minute allowance at once.
        while !Task.isCancelled {
            if points.isEmpty {
                // Refused searches go again, at most twice over, once the pacer has room.
                guard !failed.isEmpty, retries < maxRetryRounds else { break }
                retries += 1
                points = failed
                failed = []
            }
            let batch = Array(points.prefix(6))
            points.removeFirst(batch.count)
            let results = await withTaskGroup(of: (point: (coordinate: CLLocationCoordinate2D, radius: Double), found: [IndoorPOI]?).self) { group in
                for point in batch {
                    group.addTask { (point, await search(point.coordinate, point.radius)) }
                }
                var answers: [(point: (coordinate: CLLocationCoordinate2D, radius: Double), found: [IndoorPOI]?)] = []
                for await answer in group { answers.append(answer) }
                return answers
            }
            guard !Task.isCancelled else { break }
            for answer in results {
                guard let found = answer.found else {
                    failed.append(answer.point)
                    continue
                }
                all += found.filter { seen.insert($0.id).inserted }
                // A full answer was cut short (MapKit stops at about 50): the Oculus's 140 m
                // circles came back full, and the stores past the cut were missing from the
                // directory. Searched again as quarters while the extra allowance lasts.
                let quarters = refinedCentres(for: answer.point, answered: found.count)
                if !quarters.isEmpty, refinements + quarters.count <= maxRefinements {
                    refinements += quarters.count
                    points += quarters
                }
            }
            // Only news, and never the final answer (returned below): a batch that found nothing
            // new, or the last retry round, would rebuild the plan for the same places.
            let continues = !points.isEmpty || (!failed.isEmpty && retries < maxRetryRounds)
            if let progress, continues, all.count > lastHeard {
                lastHeard = all.count
                await progress(all)
            }
        }
        if !Task.isCancelled, failed.isEmpty { await cache.store(all, for: key) }
        return all
    }

    /// A venue's places if the session already holds them in full (`places(covering:around:)`).
    static func cachedPlaces(covering ring: [CLLocationCoordinate2D], around center: CLLocationCoordinate2D) async -> [IndoorPOI]? {
        await ApplePlacesCache.shared.places(for: ApplePlacesCache.key(for: ring, around: center))
    }

    /// How many times the searches MapKit refused are tried again.
    static let maxRetryRounds = 2

    /// Searches a venue may add on top of `maxRequests` to split full answers.
    static let maxRefinements = 16
    /// An answer with this many places was probably cut short.
    static let fullAnswer = 45

    /// Four searches over the quarters of a circle whose answer came back full: centred half a
    /// radius out on the diagonals, each reaching 0.75 of the radius (0.71 reaches the edge), so
    /// together they cover it. None for an answer that wasn't full or a circle already small.
    static func refinedCentres(for point: (coordinate: CLLocationCoordinate2D, radius: Double),
                               answered count: Int) -> [(coordinate: CLLocationCoordinate2D, radius: Double)] {
        guard count >= fullAnswer, point.radius >= 60 else { return [] }
        let half = point.radius / 2
        let dLat = half / 111_320, dLon = half / (111_320 * cos(point.coordinate.latitude * .pi / 180))
        return [(-1.0, -1.0), (-1, 1), (1, -1), (1, 1)].map { y, x in
            (coordinate: CLLocationCoordinate2D(latitude: point.coordinate.latitude + y * dLat,
                                                longitude: point.coordinate.longitude + x * dLon),
             radius: point.radius * 0.75)
        }
    }

    /// Search centres on a grid over the outline's bounding box, skipping cells that fall wholly
    /// outside the building (an L-shaped terminal leaves a lot of apron in its box).
    static func searchCentres(
        covering ring: [CLLocationCoordinate2D],
        around center: CLLocationCoordinate2D
    ) -> [(coordinate: CLLocationCoordinate2D, radius: Double)] {
        guard ring.count >= 3 else { return [(center, 200)] }
        let lats = ring.map(\.latitude), lons = ring.map(\.longitude)
        let south = lats.min()!, north = lats.max()!, west = lons.min()!, east = lons.max()!
        let metresPerDegreeLat = 111_320.0
        let metresPerDegreeLon = 111_320.0 * cos(center.latitude * .pi / 180)
        let height = (north - south) * metresPerDegreeLat
        let width = (east - west) * metresPerDegreeLon

        var spacing = 170.0
        func grid(_ spacing: Double) -> [(CLLocationCoordinate2D, Double)] {
            let rows = max(1, Int((height / spacing).rounded(.up)))
            let columns = max(1, Int((width / spacing).rounded(.up)))
            let radius = spacing * 0.75
            var points: [(CLLocationCoordinate2D, Double)] = []
            for row in 0..<rows {
                for column in 0..<columns {
                    let point = CLLocationCoordinate2D(
                        latitude: south + (Double(row) + 0.5) * (north - south) / Double(rows),
                        longitude: west + (Double(column) + 0.5) * (east - west) / Double(columns))
                    // Keep a cell if the building is anywhere within its search circle.
                    let reaches = IndoorViewModel.contains(ring, point) || ring.contains {
                        CLLocation(latitude: $0.latitude, longitude: $0.longitude)
                            .distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude)) < radius
                    }
                    if reaches { points.append((point, radius)) }
                }
            }
            return points
        }
        var points = grid(spacing)
        while points.count > maxRequests {
            spacing *= 1.25
            points = grid(spacing)
        }
        return points.isEmpty ? [(center, 200)] : points.map { (coordinate: $0.0, radius: $0.1) }
    }

    /// Apple's places around one point, for naming a street's storefronts outside any venue. Nil
    /// when the search failed (refused, offline, throttled), so it can be tried again rather
    /// than taken for a street with nothing on it.
    ///
    /// Not paced by `ApplePlacesPacer`: `StreetPlacesViewModel` keeps its own budget and retries a
    /// nil answer, and a street's names shouldn't queue for a minute behind a mall's searches.
    /// The two budgets together exceed MapKit's allowance; they rarely overlap because street
    /// places are off while a venue shows (`MapScreen.allowsStreetPlaces`), and a venue search
    /// MapKit refuses at the handover backs the pacer off.
    static func places(around point: CLLocationCoordinate2D, radius: Double) async -> [IndoorPOI]? {
        await searchOrFail(at: point, radius: radius, paced: false)
    }

    private static func searchOrFail(at point: CLLocationCoordinate2D, radius: Double,
                                     paced: Bool = true) async -> [IndoorPOI]? {
        // Waits for room in MapKit's per-minute allowance rather than spending a search MapKit
        // would refuse: a second venue right after a big mall used to get no places at all.
        if paced { guard await ApplePlacesPacer.shared.reserve() else { return nil } }
        let request = MKLocalPointsOfInterestRequest(center: point, radius: radius)
        // Converted here: MKMapItem isn't Sendable, the plain values are.
        let items: [MKMapItem]
        do {
            items = try await MKLocalSearch(request: request).start().mapItems
        } catch let error as MKError where error.code == .placemarkNotFound {
            items = []          // MapKit's way of saying "nothing here", not a failure
        } catch let error as MKError where error.code == .loadingThrottled {
            // Someone else (the search screen) spent the allowance: the venue holds off before
            // its next search.
            if paced { await ApplePlacesPacer.shared.backOff() }
            return nil
        } catch {
            // Offline or refused: the venue's retry waits a moment rather than spending its
            // allowance on the same failure at once.
            if paced, !Task.isCancelled { await ApplePlacesPacer.shared.backOff(seconds: ApplePlacesPacer.failurePause) }
            return nil
        }
        return items.compactMap { item in
            guard let name = item.name, !name.isEmpty else { return nil }
            let coordinate = item.location.coordinate
            let groundIsOne = VenueFloorSigns.groundIsOne(at: coordinate)
            let key = "\(name)|\((coordinate.latitude * 20_000).rounded())|\((coordinate.longitude * 20_000).rounded())"
            return IndoorPOI(
                id: "apple:" + key,
                name: name,
                category: IndoorPOI.category(appleRawCategory: item.pointOfInterestCategory?.rawValue, name: name),
                level: nil,
                coordinate: coordinate,
                hint: item.pointOfInterestCategory?.rawValue,
                statedFloor: StatedFloor.floor(in: item.address?.fullAddress, groundIsOne: groundIsOne)
                    ?? StatedFloor.floor(in: name, groundIsOne: groundIsOne),
                address: ListedAddress(item.address?.fullAddress))
        }
    }
}

/// Spaces MapKit's place searches to its allowance (about 50 a minute for an app). A search
/// waits for a free slot rather than being refused: a refused search used to leave the next venue
/// (Grand Central right after Aventura's forty) with no places but the handful OSM names.
actor ApplePlacesPacer {
    static let shared = ApplePlacesPacer()

    /// Searches a rolling minute may hold, a little under MapKit's limit so the search screen
    /// and routing keep some.
    static let perMinute = 42
    static let window: TimeInterval = 60

    private var stamps: [Date] = []
    private var blockedUntil = Date.distantPast

    /// Takes a slot, waiting for one if the minute is full. False when cancelled while waiting.
    func reserve(now: @Sendable () -> Date = { Date() }) async -> Bool {
        while !Task.isCancelled {
            let time = now()
            stamps.removeAll { time.timeIntervalSince($0) >= Self.window }
            let wait: TimeInterval
            if time < blockedUntil {
                wait = blockedUntil.timeIntervalSince(time)
            } else if stamps.count < Self.perMinute {
                stamps.append(time)
                return true
            } else {
                wait = Self.window - time.timeIntervalSince(stamps[0])
            }
            try? await Task.sleep(for: .seconds(max(0.05, wait)))
        }
        return false
    }

    /// How long a search that failed for another reason (offline) holds the next one.
    static let failurePause: TimeInterval = 4

    /// MapKit refused a search: nothing more for a while.
    func backOff(seconds: TimeInterval = 15, now: Date = Date()) {
        blockedUntil = max(blockedUntil, now.addingTimeInterval(seconds))
    }
}

/// A venue's places, kept for the session once answered in full: coming back to Grand Central
/// names its shops at once, with no searches spent. Memory only, gone when the app quits.
actor ApplePlacesCache {
    static let shared = ApplePlacesCache()
    static let lifetime: TimeInterval = 30 * 60
    static let capacity = 12

    private var entries: [String: (stored: Date, places: [IndoorPOI])] = [:]

    func places(for key: String, now: Date = Date()) -> [IndoorPOI]? {
        guard let entry = entries[key], now.timeIntervalSince(entry.stored) < Self.lifetime else { return nil }
        return entry.places
    }

    func store(_ places: [IndoorPOI], for key: String, now: Date = Date()) {
        entries[key] = (now, places)
        if entries.count > Self.capacity, let oldest = entries.min(by: { $0.value.stored < $1.value.stored })?.key {
            entries[oldest] = nil
        }
    }

    /// The area searched, to about 10 m.
    nonisolated static func key(for ring: [CLLocationCoordinate2D], around center: CLLocationCoordinate2D) -> String {
        func r(_ value: Double) -> String { String(format: "%.4f", value) }
        guard ring.count >= 3 else { return "c|\(r(center.latitude))|\(r(center.longitude))" }
        let lats = ring.map(\.latitude), lons = ring.map(\.longitude)
        return [lats.min()!, lats.max()!, lons.min()!, lons.max()!].map(r).joined(separator: "|") + "|\(ring.count)"
    }
}
