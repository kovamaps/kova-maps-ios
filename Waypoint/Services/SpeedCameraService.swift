import CoreLocation
import Foundation
import Observation
import OSLog

/// Speed, red-light and toll cameras around the driver, plus traffic webcams, from real
/// sources — never invented.
///
/// 1. **OpenStreetMap** (Overpass API), the same free, keyless endpoint the speed limit sign
///    already uses. Cameras are mapped as `highway=speed_camera` nodes and as the `device` of an
///    `type=enforcement` relation, which is also where red-light and average-speed cameras live.
///    OSM records where the pole is and often which way it faces (`direction`); it never records
///    beam width or reach, so those are the type's typical coverage — see `SpeedCamera`.
/// 2. **This driver's own reports** of mobile speed traps. Nothing public maps those because
///    they move. The marker here is kept on this phone and expires after a couple of hours
///    rather than haunting a road the police left at lunchtime. `MapScreen.reportSpeedTrap`
///    also files the report through `TrafficReportsService` (kind, coordinates and, signed in,
///    the account ID), so other drivers see it for the same two hours as any traffic report.
///    Neither happens where camera warnings are illegal (`CameraWarningLaw`).
///
/// 3. **Toll points** from OSM too: cashless gantries (`highway=toll_gantry`, or the device of an
///    `enforcement=toll` relation) and plazas (`barrier=toll_booth`).
/// 4. **NYC DOT's traffic cameras** (webcams.nyctmc.org, public and keyless), with a live still
///    for each. Drawn on the map, never alerted on — see `CameraType.alertsDriver`.
///
/// 5. **The cameras bundled with the app** (`SpeedCameraBundle`): the same OpenStreetMap cameras
///    for the whole world as of the build, shown at once and kept until a live answer replaces
///    them, plus the sites cities, states and two countries list themselves, which no live source has.
///
/// Where none of them has anything, the map simply shows nothing. There are no guesses.
@Observable
@MainActor
final class SpeedCameraService {
    /// One set of cameras for the phone's screen and the car's, so each area is fetched once.
    static let shared = SpeedCameraService()

    enum Status: Equatable {
        case idle, loading, loaded, failed
    }

    /// Everything to draw: mapped cameras for the recently viewed areas, plus live reports.
    private(set) var revision = 0
    private(set) var cameras: [SpeedCamera] = [] {
        didSet { revision &+= 1 }
    }
    private(set) var status: Status = .idle

    private let session: URLSession
    private let reportStore: KeyValueStore
    private let now: () -> Date

    /// Mapped cameras for the last few areas looked at, newest first. Kept as a short list rather
    /// than only the latest so panning back and forth doesn't blink markers in and out.
    /// Each area's OpenStreetMap and agency cameras kept apart, merged across every held area
    /// when published, so a camera in two overlapping areas is one marker.
    private var areas: [(key: String, cameras: [SpeedCamera], official: [SpeedCamera], city: [SpeedCamera])] = []
    /// The areas `cameras` answers for; elsewhere the bundle does (`CameraPinsModel`).
    var heldAreaKeys: [String] { areas.map(\.key) }
    private var reports: [SpeedCamera] = []
    private var inFlightKey: String?
    /// The current load's own token: an older, cancelled load of the same area finishing late
    /// never clears the newer one's in-flight marker or publishes over it.
    private var inFlightToken: UUID?
    private var inFlight: Task<Void, Never>?

    /// Cameras get added and removed on the scale of months, so a week-old answer is still a
    /// good one, and a two-month-old one beats a blank map in a dead zone.
    /// v2: tolls joined the query; caches from before them would hide every toll for a week.
    /// v3: merged tolls keep their lanes' points (route checks and cross-area merging use them).
    /// v4: combined kinds (`maxspeed;traffic_signals`) and `red_light_camera` are cameras too.
    private static let cache = DiskCache<[StoredCamera]>(
        // OpenStreetMap's cameras only; the agency lists have their own cache below, so one
        // source failing never writes the other's absence down for a week.
        name: "speed-cameras-v4",
        ttl: 7 * 24 * 3600,
        retention: 60 * 24 * 3600
    )

    /// The agency lists (our own table), per area. Fresh for an hour, so a source switched off
    /// in Tower leaves the map within the hour; a month-old copy still beats none offline.
    /// v2: remembers that a row names the traffic it watches.
    private static let officialCache = DiskCache<[StoredCamera]>(
        name: "official-cameras-v2",
        ttl: 3600,
        retention: 30 * 24 * 3600
    )
    /// Areas shown with one source missing, and when: asked again after `partialRetry`, not
    /// left incomplete until the driver leaves the area.
    private var partialAreas: [String: Date] = [:]
    nonisolated static let partialRetry: TimeInterval = 90

    /// ~2.2km of latitude per tile; each fetch covers the 3×3 block around the driver's tile,
    /// so there's always at least one tile of warning in every direction.
    nonisolated static let tileDegrees = 0.02
    private static let maxRememberedAreas = 4

    /// NYC's camera list changes rarely; a day-old copy is fine and a week-old one beats none.
    private static let trafficCameraCache = DiskCache<[StoredCamera]>(
        name: "nyc-traffic-cameras",
        ttl: 24 * 3600,
        retention: 7 * 24 * 3600
    )
    private static let trafficCameraKey = "all"
    private static let nycTrafficCameraList = URL(string: "https://webcams.nyctmc.org/api/cameras")!
    /// Roughly the five boroughs plus a margin; outside it the list has nothing to offer.
    nonisolated static func isNearNewYorkCity(_ coordinate: CLLocationCoordinate2D) -> Bool {
        (40.40...41.00).contains(coordinate.latitude) && (-74.35...(-73.60)).contains(coordinate.longitude)
    }
    private var trafficCameras: [SpeedCamera] = []
    private var trafficCameraTask: Task<Void, Never>?
    private var trafficCamerasLoaded = false
    /// The last few areas asked about near New York, kept apart from `areas`: traffic cameras
    /// show around the driver whether or not Overpass answered for the speed cameras there.
    private var trafficAreas: [String] = []
    /// After a failed list fetch: the next try waits a minute, then ten.
    private var trafficRetryAt: Date = .distantPast
    private var trafficFailures = 0

    /// The public Overpass servers, tried in turn. One busy server (they answer 429/504 at
    /// rush hour) left the map without cameras; the next one usually has room.
    nonisolated static let overpassEndpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
    ]
    /// The longest the fallback through every server may take in all.
    nonisolated static let overpassBudget: TimeInterval = 20
    nonisolated static let reportLifetime: TimeInterval = 2 * 3600
    private static let reportsKey = "drive.reportedSpeedTraps"

    private let bundle: @Sendable () -> SpeedCameraBundle

    init(
        session: URLSession = .shared,
        bundle: @escaping @Sendable () -> SpeedCameraBundle = { .shared },
        reportStore: KeyValueStore = UserDefaults.standard,
        now: @escaping () -> Date = Date.init
    ) {
        self.session = session
        self.bundle = bundle
        self.reportStore = reportStore
        self.now = now
        if !AccountStore.purgeIsPending(in: reportStore) {
            reports = Self.loadReports(from: reportStore, now: now())
        }
        publish()
        // Tower's switch flipped: the list made again at once, so tolls and webcams go (or come
        // back) while parked too, not on the next fix.
        flagObserver = NotificationCenter.default.addObserver(forName: RemoteFlags.didChange, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.publishedTollsAndTraffic != RemoteFlags.allows(.tollTrafficCameras) else { return }
                self.publish()
            }
        }
    }

    @ObservationIgnored nonisolated(unsafe) private var flagObserver: NSObjectProtocol?

    deinit {
        if let flagObserver { NotificationCenter.default.removeObserver(flagObserver) }
    }

    // MARK: Mapped cameras

    nonisolated static func tileKey(for coordinate: CLLocationCoordinate2D) -> String {
        let latitude = Int((coordinate.latitude / tileDegrees).rounded(.down))
        let longitude = Int((coordinate.longitude / tileDegrees).rounded(.down))
        return "\(latitude),\(longitude)"
    }

    /// Pulls the cameras around `coordinate` unless that area is already on the map. Cheap to
    /// call on every fix and every camera settle: moving within the same tile is a dictionary
    /// lookup.
    func refresh(around coordinate: CLLocationCoordinate2D) {
        // Tower's toll/traffic switch flipped since the list was made: made again now, so tolls
        // come back (or go) on this fix, not when the car next crosses into a new area.
        if publishedTollsAndTraffic != RemoteFlags.allows(.tollTrafficCameras) { publish() }
        let key = Self.tileKey(for: coordinate)
        if Self.isNearNewYorkCity(coordinate), RemoteFlags.allows(.tollTrafficCameras) {
            loadTrafficCamerasIfNeeded()
            if trafficAreas.first != key {
                trafficAreas.removeAll { $0 == key }
                trafficAreas.insert(key, at: 0)
                if trafficAreas.count > Self.maxRememberedAreas { trafficAreas.removeLast(trafficAreas.count - Self.maxRememberedAreas) }
                publish()
            }
        }
        if inFlightKey == key { return }
        // A partial area is asked again, with its cameras left up until the answer replaces them.
        var retrying = false
        if let partial = partialAreas[key], now().timeIntervalSince(partial) >= Self.partialRetry {
            partialAreas[key] = nil
            retrying = true
        }
        partialAreas = partialAreas.filter { entry in areas.contains { $0.key == entry.key } }
        if !retrying, areas.first?.key == key { return }
        if !retrying, let index = areas.firstIndex(where: { $0.key == key }) {
            areas.insert(areas.remove(at: index), at: 0)
            publish()
            return
        }

        inFlight?.cancel()
        inFlightKey = key
        let token = UUID()
        inFlightToken = token
        status = .loading
        inFlight = Task { [weak self] in
            await self?.load(key: key, token: token)
        }
    }

    private func load(key: String, token: UUID) async {
        defer {
            if inFlightToken == token { inFlightKey = nil; inFlightToken = nil }
        }

        // What ships with the app goes up first, so there are cameras while the servers think
        // (up to 20 s) and when none answers. Marked partial: if this load is cut short by the
        // car leaving the area, coming back asks again.
        let bundled = await Self.bundled(bundle, key: key)
        guard !Task.isCancelled, inFlightToken == token else { return }
        if !areas.contains(where: { $0.key == key }), !(bundled.world.isEmpty && bundled.city.isEmpty) {
            remember(bundled.world, city: bundled.city, for: key)
            partialAreas[key] = now()
        }

        // Each source on its own: fresh from disk, else asked, else last month's copy.
        async let officialAnswer = loadOfficial(key: key)
        let mappedAnswer = await loadMapped(key: key)
        let agency = await officialAnswer
        guard !Task.isCancelled, inFlightToken == token else { return }
        guard mappedAnswer.cameras != nil || agency.cameras != nil || !bundled.world.isEmpty || !bundled.city.isEmpty else {
            status = .failed
            return
        }
        if mappedAnswer.isComplete && agency.isComplete {
            partialAreas[key] = nil
        } else {
            partialAreas[key] = now()
        }
        remember(mappedAnswer.cameras ?? bundled.world, official: agency.cameras ?? [], city: bundled.city, for: key)
        status = .loaded
    }

    /// One source's cameras for an area, and whether that is a real answer rather than a
    /// stale copy or nothing.
    private struct SourceAnswer {
        var cameras: [SpeedCamera]?
        var isComplete: Bool
    }

    private func loadMapped(key: String) async -> SourceAnswer {
        if let cached = await Self.cache.cached(forKey: key), cached.isFresh {
            return SourceAnswer(cameras: cached.value.map(\.camera), isComplete: true)
        }
        if let fetched = await fetchFromOpenStreetMap(aroundTile: key) {
            await Self.cache.store(fetched.map(StoredCamera.init), forKey: key)
            return SourceAnswer(cameras: fetched, isComplete: true)
        }
        // Overpass is a shared, rate-limited endpoint. Last month's cameras are still where
        // they were; a blank map because a busy server said 429 is the worse answer.
        return SourceAnswer(cameras: await Self.cache.cached(forKey: key)?.value.map(\.camera), isComplete: false)
    }

    private func loadOfficial(key: String) async -> SourceAnswer {
        if let cached = await Self.officialCache.cached(forKey: key), cached.isFresh {
            return SourceAnswer(cameras: cached.value.map(\.camera), isComplete: true)
        }
        if let fetched = await fetchOfficial(aroundTile: key) {
            await Self.officialCache.store(fetched.map(StoredCamera.init), forKey: key)
            return SourceAnswer(cameras: fetched, isComplete: true)
        }
        return SourceAnswer(cameras: await Self.officialCache.cached(forKey: key)?.value.map(\.camera), isComplete: false)
    }

    /// The bundle's cameras for an area, read off the main thread.
    private nonisolated static func bundled(_ bundle: @escaping @Sendable () -> SpeedCameraBundle,
                                            key: String) async -> (world: [SpeedCamera], city: [SpeedCamera]) {
        guard let box = box(ofTile: key) else { return ([], []) }
        return await Task.detached(priority: .userInitiated) {
            let bundle = bundle()
            return (bundle.cameras(in: box), bundle.citySites(in: box))
        }.value
    }

    /// The 3×3 block of tiles an area key fetches.
    nonisolated static func box(ofTile key: String) -> CameraBox? {
        let parts = key.split(separator: ",").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        return CameraBox(south: Double(parts[0] - 1) * tileDegrees, west: Double(parts[1] - 1) * tileDegrees,
                         north: Double(parts[0] + 2) * tileDegrees, east: Double(parts[1] + 2) * tileDegrees)
    }

    private func remember(_ cameras: [SpeedCamera], official: [SpeedCamera] = [], city: [SpeedCamera] = [], for key: String) {
        areas.removeAll { $0.key == key }
        areas.insert((key, cameras, official, city), at: 0)
        if areas.count > Self.maxRememberedAreas { areas.removeLast(areas.count - Self.maxRememberedAreas) }
        publish()
    }

    private func fetchFromOpenStreetMap(aroundTile key: String) async -> [SpeedCamera]? {
        guard let tile = Self.box(ofTile: key) else { return nil }
        let box = "\(tile.south),\(tile.west),\(tile.north),\(tile.east)"

        // Relations first, so their device nodes can be pulled in by reference: a camera that's
        // only mapped as a relation member carries no `highway=speed_camera` tag of its own.
        // Toll plazas are sometimes drawn as a short way across the road; `center` gives those
        // a point.
        let query = """
        [out:json][timeout:25];
        rel["type"="enforcement"](\(box))->.r;
        (node["highway"="speed_camera"](\(box));node["highway"="toll_gantry"](\(box));\
        node["barrier"="toll_booth"](\(box));way["barrier"="toll_booth"](\(box));node(r.r:"device");node(r.r:"force");.r;);
        out body center;
        """
        let body = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")".data(using: .utf8)

        let started = Date()
        for endpoint in Self.overpassEndpoints {
            guard !Task.isCancelled, let url = URL(string: endpoint) else { return nil }
            // Twenty seconds for the whole fallback: past that the drive has moved on.
            let left = Self.overpassBudget - Date().timeIntervalSince(started)
            guard left > 2 else { break }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = min(12, left)
            request.setValue("KovaMaps/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
            request.httpBody = body
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    Logger.speedCameras.error("Overpass \(endpoint, privacy: .public) answered \((response as? HTTPURLResponse)?.statusCode ?? -1)")
                    continue
                }
                // A busy server can answer 200 with an HTML error page; that's a miss, not "no cameras".
                if let cameras = try? Self.parseOverpass(data) { return cameras }
            } catch {
                if Task.isCancelled { return nil }
                Logger.speedCameras.error("Camera fetch failed: \(error.localizedDescription)")
            }
        }
        return nil
    }

    // MARK: Official camera lists (our own table)

    /// Cameras from city and state open data (DC DDOT and others, see
    /// `supabase/imports/cameras_import.py`), through the `cameras_in_box` function. Nil when
    /// the app has no backend or the call failed: that source just has nothing to add.
    private func fetchOfficial(aroundTile key: String) async -> [SpeedCamera]? {
        let parts = key.split(separator: ",").compactMap { Int($0) }
        guard parts.count == 2,
              let base = SupabaseBackend.configuredProjectURL, let anonKey = SupabaseBackend.configuredAnonKey,
              let url = SupabaseBackend.restURL("rpc/cameras_in_box", base: base),
              let body = try? JSONSerialization.data(withJSONObject: [
                "p_south": Double(parts[0] - 1) * Self.tileDegrees, "p_west": Double(parts[1] - 1) * Self.tileDegrees,
                "p_north": Double(parts[0] + 2) * Self.tileDegrees, "p_east": Double(parts[1] + 2) * Self.tileDegrees,
              ]) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        SupabaseBackend.applyPublicKey(anonKey, to: &request)
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return Self.parseOfficial(data)
    }

    private struct OfficialRow: Decodable {
        let id: String
        let kind: String
        let lat: Double
        let lon: Double
        /// The direction of the traffic it enforces; the beam points back at it.
        let bearing: Double?
        let mph: Int?
        /// Instead of `mph`, where signs are metric.
        let kph: Int?
        let name: String?
    }

    /// The table's rows as cameras. Stop-sign and other kinds the app has no marker for are left
    /// out. Nil when the reply isn't the table's shape.
    nonisolated static func parseOfficial(_ data: Data) -> [SpeedCamera]? {
        guard let rows = try? JSONDecoder().decode([OfficialRow].self, from: data) else { return nil }
        return rows.compactMap { row in
            let type: SpeedCamera.CameraType
            switch row.kind {
            case "speed": type = .fixedRadar
            case "red_light": type = .redLight
            case "average_speed": type = .averageSpeed
            case "red_light_speed": type = .redLightSpeed
            default: return nil
            }
            let heading = row.bearing.map { RadarGeometry.normalizedBearing($0 + 180) }
            var camera = SpeedCamera(id: stableID(officialID: row.id),
                               coordinate: CLLocationCoordinate2D(latitude: row.lat, longitude: row.lon),
                               headingDegrees: heading ?? 0, beamAngle: heading == nil ? 360 : type.defaultBeamAngle,
                               rangeMeters: type.defaultRangeMeters, type: type,
                               maxSpeedKph: row.mph.flatMap { SpeedLimitService.postedSpeeds.contains(Double($0)) ? Int((Double($0) * 1.609344).rounded()) : nil } ?? row.kph,
                               name: row.name)
            camera.watchesNamedTraffic = heading != nil
            return camera
        }
    }

    /// The agency's cameras added to OpenStreetMap's, without a second marker where OSM already
    /// maps the same kind of camera within 40 m: the agency's position and direction win there.
    ///
    /// Only the same approach counts as the same camera: two directional cameras facing more than
    /// 60° apart are both kept (opposite sides of a junction). Where the agency gives no
    /// direction but OSM does, OSM's camera is kept and the agency's dropped, so a directional
    /// alert never becomes an all-round one.
    ///
    /// A camera for both the light and speed that gives way to one listed for only one of them hands
    /// over the other (`handOver`), whichever list has it.
    nonisolated static func addingOfficial(_ official: [SpeedCamera], to mapped: [SpeedCamera],
                                           within reach: (SpeedCamera.CameraType) -> Double = { _ in 40 }) -> [SpeedCamera] {
        guard !official.isEmpty else { return mapped }
        func same(_ a: SpeedCamera, _ b: SpeedCamera) -> Bool {
            // Every camera of one list is held against every one of the other: far apart is told cheaply.
            guard abs(a.coordinate.latitude - b.coordinate.latitude) < 0.002, a.type.matches(b.type), RadarGeometry.distance(from: a.coordinate, to: b.coordinate) < reach(a.type) else { return false }
            if a.isOmnidirectional || b.isOmnidirectional { return true }
            return abs(RadarGeometry.angularDifference(from: a.headingDegrees, to: b.headingDegrees)) <= 60
        }
        var keptMapped: [SpeedCamera] = []
        var droppedOfficial = Set<UUID>()
        /// Each mapped camera that gave way with the agency's for it, and what stands for each of the
        /// agency's own that did.
        var replaced: [(camera: SpeedCamera, by: [UUID])] = []
        var covering: [UUID: Set<UUID>] = [:]
        for camera in mapped {
            let matches = official.filter { same($0, camera) }
            let allRound = matches.filter(\.isOmnidirectional)
            if matches.isEmpty {
                keptMapped.append(camera)
            } else if !camera.isOmnidirectional, allRound.count == matches.count {
                keptMapped.append(camera)
                for match in matches {
                    droppedOfficial.insert(match.id)
                    covering[match.id, default: []].insert(camera.id)
                }
            } else {
                replaced.append((camera, matches.map(\.id)))
                // A directional agency row covers this camera: the all-round ones beside it go.
                if !camera.isOmnidirectional {
                    let directional = matches.filter { !$0.isOmnidirectional }.map(\.id)
                    for match in allRound {
                        droppedOfficial.insert(match.id)
                        covering[match.id, default: []].formUnion(directional)
                    }
                }
            }
        }
        var kept = keptMapped + official.filter { !droppedOfficial.contains($0.id) }
        let index = Dictionary(kept.indices.map { (kept[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        /// Who stands for these in the end: an agency row that gave way too has what covers it.
        func standing(for ids: some Sequence<UUID>) -> [Int] {
            var left = Array(ids), seen = Set<UUID>(), found = Set<Int>()
            while let id = left.popLast() {
                guard seen.insert(id).inserted else { continue }
                if let place = index[id] { found.insert(place) } else { left += covering[id] ?? [] }
            }
            return found.sorted()
        }
        for (camera, ids) in replaced { handOver(camera, to: standing(for: ids), in: &kept, within: reach) }
        for camera in official where droppedOfficial.contains(camera.id) {
            handOver(camera, to: standing(for: covering[camera.id] ?? []), in: &kept, within: reach)
        }
        return kept
    }

    /// Gives what a camera left out of `kept` says to those standing for it there (`standing`). A
    /// combined one's kind that none of them enforces goes to the nearest, with the limit, when they
    /// all watch one approach and it is near enough to be the same device; otherwise the camera stays,
    /// for that alone, where its own source has it, so no other approach is said to have what isn't
    /// known of it.
    private nonisolated static func handOver(_ camera: SpeedCamera, to standing: [Int], in kept: inout [SpeedCamera],
                                             within reach: (SpeedCamera.CameraType) -> Double) {
        func metres(_ index: Int) -> Double { RadarGeometry.distance(from: kept[index].coordinate, to: camera.coordinate) }
        // A record with no direction can lead to a camera on another approach, which says nothing of this one.
        let standing = camera.isOmnidirectional ? standing : standing.filter {
            kept[$0].isOmnidirectional || abs(RadarGeometry.angularDifference(from: kept[$0].headingDegrees, to: camera.headingDegrees)) <= 60
        }
        guard camera.type == .redLightSpeed || camera.type == .fixedRadar,
              let nearest = standing.min(by: { metres($0) < metres($1) }) else { return }
        let headings = standing.filter { !kept[$0].isOmnidirectional }.map { kept[$0].headingDegrees }
        let isOneApproach = headings.allSatisfy { a in headings.allSatisfy { abs(RadarGeometry.angularDifference(from: a, to: $0)) <= 60 } }
        let types = Set(standing.map { kept[$0].type })
        if camera.type == .redLightSpeed, types == [.redLight] || types == [.fixedRadar] {
            let missing: SpeedCamera.CameraType = types == [.redLight] ? .fixedRadar : .redLight
            if isOneApproach, metres(nearest) < reach(missing) {
                kept[nearest] = kept[nearest].enforcing(.redLightSpeed, maxSpeedKph: camera.maxSpeedKph)
            } else {
                kept.append(camera.only(missing))
            }
        } else if isOneApproach, let limit = camera.maxSpeedKph,
                  // Two of one kind are one source against another, and the agency's word stands.
                  let bare = standing.filter({ kept[$0].type != .redLight && kept[$0].type != camera.type && kept[$0].maxSpeedKph == nil
                      && metres($0) < max(reach(camera.type), reach(kept[$0].type)) })
                      .min(by: { metres($0) < metres($1) }) {
            kept[bare].maxSpeedKph = limit
        }
    }

    /// How far a city site may be from the camera OpenStreetMap has for it: the city names the
    /// nearest corner, and a speed camera stands somewhere along the block.
    nonisolated static func cityReach(_ type: SpeedCamera.CameraType) -> Double { type == .redLight ? 60 : 120 }

    /// A fixed UUID for a table row, so the same camera keeps its marker and alert state.
    nonisolated static func stableID(officialID: String) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        var a: UInt64 = 0xcbf29ce484222325, b: UInt64 = 0x84222325cbf29ce4
        for byte in officialID.utf8 {
            a = (a ^ UInt64(byte)) &* 0x100000001b3
            b = (b ^ UInt64(byte)) &* 0x1000193
        }
        for i in 0..<8 { bytes[i] = UInt8(truncatingIfNeeded: a >> (8 * i)); bytes[8 + i] = UInt8(truncatingIfNeeded: b >> (8 * i)) }
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    // MARK: Traffic cameras (NYC DOT)

    private func loadTrafficCamerasIfNeeded() {
        guard !trafficCamerasLoaded, trafficCameraTask == nil, now() >= trafficRetryAt else { return }
        trafficCameraTask = Task { [weak self] in
            await self?.loadTrafficCameras()
            self?.trafficCameraTask = nil
        }
    }

    private func loadTrafficCameras() async {
        let cached = await Self.trafficCameraCache.cached(forKey: Self.trafficCameraKey)
        if let cached { trafficCameras = cached.value.map(\.camera); publish() }
        if let cached, cached.isFresh { trafficCamerasLoaded = true; return }
        var request = URLRequest(url: Self.nycTrafficCameraList)
        request.timeoutInterval = 20
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let cameras = try? Self.parseNYCTrafficCameras(data) else {
            Logger.speedCameras.error("NYC traffic camera list unavailable")
            trafficRetryAt = now().addingTimeInterval(trafficFailures == 0 ? 60 : 600)
            trafficFailures += 1
            return
        }
        trafficFailures = 0
        trafficCamerasLoaded = true
        trafficCameras = cameras
        await Self.trafficCameraCache.store(cameras.map(StoredCamera.init), forKey: Self.trafficCameraKey)
        publish()
    }

    private struct NYCCamera: Decodable {
        let id: String
        let name: String?
        let latitude: Double?
        let longitude: Double?
        let isOnline: String?
        let imageUrl: String?
    }

    /// The NYC DOT list, online cameras only: an offline one would open on a dead picture.
    nonisolated static func parseNYCTrafficCameras(_ data: Data) throws -> [SpeedCamera] {
        try JSONDecoder().decode([NYCCamera].self, from: data).compactMap { camera in
            guard camera.isOnline?.lowercased() == "true",
                  let lat = camera.latitude, let lon = camera.longitude,
                  (-90...90).contains(lat), (-180...180).contains(lon),
                  let image = camera.imageUrl.flatMap(URL.init(string:)), image.scheme == "https",
                  let uuid = UUID(uuidString: camera.id) else { return nil }
            let type = SpeedCamera.CameraType.trafficCamera
            return SpeedCamera(id: uuid, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                               headingDegrees: 0, beamAngle: 360, rangeMeters: type.defaultRangeMeters,
                               type: type, name: camera.name, liveImageURL: image)
        }
    }

    // MARK: Parsing

    private struct OverpassResponse: Decodable {
        let elements: [Element]
        /// Set when the query ran out of time or memory: what came back is not the whole area.
        let remark: String?

        struct Element: Decodable {
            let type: String
            let id: Int64
            let lat: Double?
            let lon: Double?
            let center: Center?
            let tags: [String: String]?
            let members: [Member]?
        }

        struct Center: Decodable {
            let lat: Double
            let lon: Double
        }

        struct Member: Decodable {
            let type: String
            let ref: Int64
            let role: String
        }
    }

    /// Turns an Overpass reply into cameras. Static and separate from the network call so the
    /// tagging rules can be tested against real-shaped JSON.
    nonisolated static func parseOverpass(_ data: Data) throws -> [SpeedCamera] {
        let response = try JSONDecoder().decode(OverpassResponse.self, from: data)
        // A 200 that says the query failed is a miss, never a week of "no cameras here".
        if let remark = response.remark, ["error", "timed out", "runtime"].contains(where: { remark.localizedCaseInsensitiveContains($0) }) {
            throw CocoaError(.coderReadCorrupt)
        }
        let elements = response.elements
        let nodes = Dictionary(
            elements.filter { $0.type == "node" }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        // Plazas drawn as a way across the road, at the way's centre.
        let tollWays = elements.filter { $0.type == "way" && $0.tags?["barrier"] == "toll_booth" && $0.center != nil }

        // What each relation says about the devices it lists. A device's own tags win where
        // both say something — they're the more specific statement.
        var enforcementByDevice: [Int64: (type: SpeedCamera.CameraType, maxspeed: String?)] = [:]
        for relation in elements where relation.type == "relation" {
            // One that doesn't say what it enforces says nothing about its devices.
            guard let value = relation.tags?["enforcement"], let type = cameraType(forEnforcement: value) else { continue }
            let points = (relation.members ?? []).filter { $0.type == "node" }
            var devices = points.filter { $0.role == "device" }
            // A red light mapped without its camera: the light it guards is where it is.
            if devices.isEmpty, type == .redLight || type == .redLightSpeed { devices = points.filter { $0.role == "force" } }
            for member in devices {
                let known = enforcementByDevice[member.ref]
                enforcementByDevice[member.ref] = (known.map { combinedType($0.type, type) } ?? type,
                                                   known?.maxspeed ?? relation.tags?["maxspeed"])
            }
        }

        var cameras: [SpeedCamera] = []
        for node in nodes.values.sorted(by: { $0.id < $1.id }) {
            guard let lat = node.lat, let lon = node.lon else { continue }
            let tags = node.tags ?? [:]
            let relation = enforcementByDevice[node.id]

            let type: SpeedCamera.CameraType
            if let relation {
                type = relation.type
            } else if tags["highway"] == "toll_gantry" {
                type = .tollGantry
            } else if tags["barrier"] == "toll_booth" {
                type = .tollBooth
            } else if tags["highway"] == "speed_camera" {
                // A bare speed camera node. Some mappers put the enforcement kind on the node
                // itself rather than a relation; anything that isn't a speed kind is dropped.
                guard let tagged = cameraType(forEnforcement: tags["enforcement"]) else { continue }
                type = tagged
            } else {
                continue
            }

            let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            // A toll bills the plate at any speed and spans the road: no limit, no cone. A
            // `maxspeed` on a gantry node is the road's, not something the gantry enforces.
            if type.isToll {
                cameras.append(SpeedCamera(
                    id: SpeedCamera.stableID(osmNodeID: node.id),
                    coordinate: coordinate, headingDegrees: 0, beamAngle: 360,
                    rangeMeters: type.defaultRangeMeters, type: type,
                    name: tags["name"] ?? tags["operator"]
                ))
                continue
            }
            let maxSpeed = (tags["maxspeed"] ?? relation?.maxspeed).flatMap(SpeedLimitService.parseMaxspeed)
            let directions = parseDirections(tags["direction"] ?? tags["camera:direction"])

            if directions.isEmpty {
                cameras.append(SpeedCamera(
                    id: SpeedCamera.stableID(osmNodeID: node.id),
                    coordinate: coordinate,
                    headingDegrees: 0,
                    beamAngle: 360,
                    rangeMeters: type.defaultRangeMeters,
                    type: type,
                    maxSpeedKph: maxSpeed
                ))
            } else {
                for (index, heading) in directions.enumerated() {
                    cameras.append(SpeedCamera(
                        id: SpeedCamera.stableID(osmNodeID: node.id, index: index),
                        coordinate: coordinate,
                        headingDegrees: heading,
                        beamAngle: type.defaultBeamAngle,
                        rangeMeters: type.defaultRangeMeters,
                        type: type,
                        maxSpeedKph: maxSpeed
                    ))
                }
            }
        }
        for way in tollWays.sorted(by: { $0.id < $1.id }) {
            guard let center = way.center else { continue }
            let type = SpeedCamera.CameraType.tollBooth
            cameras.append(SpeedCamera(
                // Way and node ids are separate number spaces; the index keeps them apart.
                id: SpeedCamera.stableID(osmNodeID: way.id, index: wayIDIndex),
                coordinate: CLLocationCoordinate2D(latitude: center.lat, longitude: center.lon),
                headingDegrees: 0, beamAngle: 360, rangeMeters: type.defaultRangeMeters, type: type,
                name: way.tags?["name"] ?? way.tags?["operator"]
            ))
        }
        return mergingTollLanes(cameras)
    }

    /// Mappers often put one toll point on every lane or carriageway: the Verrazzano gantry is
    /// seven nodes within 100 m. Each would be its own warning, so the driver would hear "Toll
    /// camera ahead" over and over across one gantry. Points of the same toll kind this close
    /// are one toll; the first (lowest id, so stable between fetches) stands for the group.
    nonisolated static let tollMergeMeters: Double = 150
    /// The furthest any point of a merged toll may be from its representative.
    nonisolated static let tollGroupMetres: Double = 400

    nonisolated static func mergingTollLanes(_ cameras: [SpeedCamera]) -> [SpeedCamera] {
        // Tolls in OSM id order, so the group's representative is always its lowest id,
        // whichever areas are held and in whatever order they arrived.
        let tolls = cameras.filter(\.type.isToll).sorted { $0.osmOrder < $1.osmOrder }
        var kept = cameras.filter { !$0.type.isToll }
        for camera in tolls {
            // Judged on every point of both (a group from another area keeps its lanes as
            // members): two halves of a gantry whose representatives are 180 m apart still meet
            // where their lanes are 80 m apart.
            let points = camera.points
            // Never wider than `tollGroupMetres` from the group's representative: lanes 140 m
            // apart chain, but a run of gantries along a ramp is not one toll.
            func fits(_ more: [CLLocationCoordinate2D], into group: SpeedCamera) -> Bool {
                more.allSatisfy { RadarGeometry.distance(from: group.coordinate, to: $0) <= tollGroupMetres }
            }
            let touching = kept.indices.filter { index in
                kept[index].type == camera.type && fits(points, into: kept[index]) && kept[index].points.contains { a in
                    points.contains { RadarGeometry.distance(from: a, to: $0) <= tollMergeMeters }
                }
            }
            guard let first = touching.first else {
                kept.append(camera)
                continue
            }
            // Into the first group it meets (the lowest id, as tolls are taken in id order),
            // and a toll that bridges two groups joins them: the gantry's lanes, however they
            // arrived, end as one toll.
            if kept[first].name == nil, let name = camera.name { kept[first].name = name }
            kept[first].members += points
            for other in touching.dropFirst().reversed() where fits(kept[other].points, into: kept[first]) {
                if kept[first].name == nil, let name = kept[other].name { kept[first].name = name }
                kept[first].members += kept[other].points
                kept.remove(at: other)
            }
        }
        return kept.map { camera in
            var camera = camera
            camera.members = uniquePoints(camera.members, except: camera.coordinate)
            return camera
        }
    }

    /// The points once each, without the camera's own.
    private nonisolated static func uniquePoints(_ points: [CLLocationCoordinate2D], except own: CLLocationCoordinate2D) -> [CLLocationCoordinate2D] {
        var seen = Set<[Double]>([[own.latitude, own.longitude]])
        return points.filter { seen.insert([$0.latitude, $0.longitude]).inserted }
    }

    private nonisolated static let wayIDIndex = 0x5741_5900

    /// Speed-related enforcement and tolls become cameras. `check` (police checkpoints),
    /// `mindistance` and friends are real OSM values, but a driver-facing camera alert isn't
    /// the place for them.
    ///
    /// Several can be listed ("maxspeed;traffic_signals"). `Scripts/speed_cameras.py` follows the
    /// same rules for the bundled cameras.
    nonisolated static func cameraType(forEnforcement value: String?) -> SpeedCamera.CameraType? {
        guard let value else { return .fixedRadar }
        let words = Set(value.split(whereSeparator: { ";,/".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        let speed = !words.isDisjoint(with: ["maxspeed", "speed", "speed_camera"])
        let light = !words.isDisjoint(with: ["traffic_signals", "red_light", "red_light_camera", "traffic_lights"])
        if speed, light { return .redLightSpeed }
        if words.contains("average_speed") { return .averageSpeed }
        if light { return .redLight }
        if speed { return .fixedRadar }
        return words.contains("toll") ? .tollGantry : nil
    }

    /// The kind of a camera two relations describe: one for speed and one for the light is both.
    nonisolated static func combinedType(_ a: SpeedCamera.CameraType, _ b: SpeedCamera.CameraType) -> SpeedCamera.CameraType {
        if a == b || a.isToll || b.isToll { return a.isToll ? b : a }
        let both: Set<SpeedCamera.CameraType> = [a, b]
        return both.isDisjoint(with: [.redLight, .redLightSpeed]) ? .averageSpeed : .redLightSpeed
    }

    private nonisolated static let cardinalBearings: [String: Double] = [
        "N": 0, "NNE": 22.5, "NE": 45, "ENE": 67.5, "E": 90, "ESE": 112.5, "SE": 135, "SSE": 157.5,
        "S": 180, "SSW": 202.5, "SW": 225, "WSW": 247.5, "W": 270, "WNW": 292.5, "NW": 315, "NNW": 337.5,
    ]

    /// OSM's `direction` takes degrees, compass points, or several of either separated by `;`
    /// for a camera that watches both ways. `forward`/`backward` are relative to a way this node
    /// doesn't carry, so they're treated as unknown — an honest disc beats a guessed cone.
    nonisolated static func parseDirections(_ raw: String?) -> [Double] {
        guard let raw else { return [] }
        return raw.split(separator: ";").compactMap { part in
            let token = part.trimmingCharacters(in: .whitespaces)
            if let degrees = Double(token), degrees.isFinite {
                return RadarGeometry.normalizedBearing(degrees)
            }
            return cardinalBearings[token.uppercased()]
        }
    }

    func clearReports() {
        reports.removeAll()
        reportStore.removeObject(forKey: Self.reportsKey)
        publish()
    }

    // MARK: Driver reports

    /// Drops a speed trap where the car is, pointed back down the road it came along — a radar
    /// gun faces the traffic it's measuring.
    func reportSpeedTrap(at location: CLLocation) {
        let hasCourse = location.course >= 0 && location.speed >= SpeedCameraAlertEvaluator.minimumSpeedForCourse
        let type = SpeedCamera.CameraType.speedTrap
        reports.insert(SpeedCamera(
            id: UUID(),
            coordinate: location.coordinate,
            headingDegrees: hasCourse ? RadarGeometry.normalizedBearing(location.course + 180) : 0,
            beamAngle: hasCourse ? type.defaultBeamAngle : 360,
            rangeMeters: type.defaultRangeMeters,
            type: type,
            reportedAt: now()
        ), at: 0)
        saveReports()
        publish()
    }

    /// Reports age out while the app is open, not just on the next launch.
    func pruneExpiredReports() {
        let before = reports.count
        reports = reports.filter { Self.isLive($0, now: now()) }
        guard reports.count != before else { return }
        saveReports()
        publish()
    }

    private nonisolated static func isLive(_ camera: SpeedCamera, now: Date) -> Bool {
        guard let reportedAt = camera.reportedAt else { return true }
        return now.timeIntervalSince(reportedAt) < reportLifetime
    }

    private static func loadReports(from store: KeyValueStore, now: Date) -> [SpeedCamera] {
        guard let data = store.data(forKey: reportsKey),
              let stored = try? JSONDecoder().decode([StoredCamera].self, from: data) else { return [] }
        return stored.map(\.camera).filter { isLive($0, now: now) }
    }

    private func saveReports() {
        let data = try? JSONEncoder().encode(reports.map(StoredCamera.init))
        reportStore.set(data, forKey: Self.reportsKey)
    }

    /// The switch as it stood when `cameras` was last made.
    private var publishedTollsAndTraffic = true

    private func publish() {
        publishedTollsAndTraffic = RemoteFlags.allows(.tollTrafficCameras)
        cameras = Self.combined(reports: reports, areas: areas.map(\.cameras), official: areas.map(\.official), city: areas.map(\.city),
                                traffic: trafficCameras, trafficAreas: trafficAreas,
                                tollsAndTraffic: publishedTollsAndTraffic)
    }

    #if DEBUG
    /// Holds `cameras` as a fetched area, for tests.
    func holdAreaForTesting(_ cameras: [SpeedCamera], key: String) {
        remember(cameras, for: key)
    }
    #endif

    /// What to draw from what is held. Each area merges its own toll lanes, but a gantry on an
    /// area's edge has nodes in two areas, each with its own representative: merged again across
    /// all of them, so it is one camera with one id (the lowest OSM id in the group) and its
    /// warning is said once. Traffic cameras only around the areas asked about, not all of New
    /// York's at once. With Tower's switch off, no tolls and no traffic cameras.
    nonisolated static func combined(reports: [SpeedCamera], areas: [[SpeedCamera]], official: [[SpeedCamera]] = [],
                                     city: [[SpeedCamera]] = [], traffic: [SpeedCamera],
                                     trafficAreas: [String], tollsAndTraffic: Bool) -> [SpeedCamera] {
        // Areas overlap: the same camera can be held twice. A toll held twice may carry different
        // lanes in each (each area saw its own share of the gantry): its points are pooled, not
        // the second copy dropped, whichever area came first.
        var mapped: [SpeedCamera] = []
        var index: [UUID: Int] = [:]
        for camera in areas.flatMap({ $0 }) where tollsAndTraffic || !camera.type.isToll {
            if let at = index[camera.id] {
                if camera.type.isToll { mapped[at].members += camera.points }
            } else {
                index[camera.id] = mapped.count
                mapped.append(camera)
            }
        }
        let nearby = tollsAndTraffic ? traffic.filter { camera in
            trafficAreas.contains { areaContains($0, camera.coordinate) }
        } : []
        var seenOfficial = Set<UUID>()
        let agency = official.flatMap { $0 }.filter { seenOfficial.insert($0.id).inserted }
        var seenCity = Set<UUID>()
        let sites = city.flatMap { $0 }.filter { seenCity.insert($0.id).inserted }
        let fixed = addingOfficial(agency, to: addingOfficial(sites, to: mergingTollLanes(mapped), within: cityReach))
        var shown = Set<UUID>()
        return (reports + fixed + nearby).filter { shown.insert($0.id).inserted }
    }

    /// Whether `coordinate` is in the 3×3 block of tiles an area key fetched.
    nonisolated static func areaContains(_ key: String, _ coordinate: CLLocationCoordinate2D) -> Bool {
        let parts = key.split(separator: ",").compactMap { Int($0) }
        // A coordinate off the globe (a bad row, a cache from an older build) would trap in the
        // Int conversion below; it is in no area.
        guard parts.count == 2, (-90...90).contains(coordinate.latitude),
              (-180...180).contains(coordinate.longitude) else { return false }
        let latitude = Int((coordinate.latitude / tileDegrees).rounded(.down))
        let longitude = Int((coordinate.longitude / tileDegrees).rounded(.down))
        return abs(latitude - parts[0]) <= 1 && abs(longitude - parts[1]) <= 1
    }
}

/// `SpeedCamera` in a form that survives disk. Kept separate so the in-app model stays free to
/// carry things (like SwiftUI colours on its type) that have no business being persisted.
private struct StoredCamera: Codable {
    let id: UUID
    let latitude: Double
    let longitude: Double
    let headingDegrees: Double
    let beamAngle: Double
    let rangeMeters: Double
    let type: SpeedCamera.CameraType
    let maxSpeedKph: Int?
    let reportedAt: Date?
    let name: String?
    let liveImageURL: URL?
    /// A merged toll's other points as [latitude, longitude]; absent in caches from before.
    let members: [[Double]]?
    let watchesNamedTraffic: Bool?

    init(_ camera: SpeedCamera) {
        id = camera.id
        latitude = camera.coordinate.latitude
        longitude = camera.coordinate.longitude
        headingDegrees = camera.headingDegrees
        beamAngle = camera.beamAngle
        rangeMeters = camera.rangeMeters
        type = camera.type
        maxSpeedKph = camera.maxSpeedKph
        reportedAt = camera.reportedAt
        name = camera.name
        liveImageURL = camera.liveImageURL
        watchesNamedTraffic = camera.watchesNamedTraffic ? true : nil
        members = camera.members.isEmpty ? nil : camera.members.map { [$0.latitude, $0.longitude] }
    }

    var camera: SpeedCamera {
        var camera = SpeedCamera(
            id: id,
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            headingDegrees: headingDegrees,
            beamAngle: beamAngle,
            rangeMeters: rangeMeters,
            type: type,
            maxSpeedKph: maxSpeedKph,
            reportedAt: reportedAt,
            name: name,
            liveImageURL: liveImageURL
        )
        camera.watchesNamedTraffic = watchesNamedTraffic ?? false
        camera.members = (members ?? []).compactMap { $0.count == 2 ? CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) : nil }
        return camera
    }
}
