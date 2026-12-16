import Foundation
import OSLog

/// Live subway data from the MTA's GTFS-Realtime feeds: actual upcoming departures and current
/// service alerts.
///
/// Free, no API key, no per-request billing — the MTA dropped the key requirement in 2023. The
/// bundled schedule in `MTASubwayData` says when a train *should* come; this says when one
/// actually is. When the feed is unreachable (underground, most of the time you'd want it) or
/// stale, `status` says so and the UI labels the times it shows as scheduled instead of passing
/// old predictions off as live.
@MainActor
@Observable
final class MTARealtimeService {
    struct Departure: Identifiable, Equatable {
        let id = UUID()
        let time: Date

        var minutesAway: Int { max(0, Int(time.timeIntervalSinceNow / 60)) }

        static func == (lhs: Departure, rhs: Departure) -> Bool { lhs.time == rhs.time }
    }

    /// How much the departures can be trusted. Never "live" unless the feed itself says its
    /// predictions are recent.
    enum Status: Equatable {
        /// Nothing requested yet, or this line has no MTA feed.
        case idle
        case live(asOf: Date)
        /// The feed answered, but its own timestamp is too old to call these times live.
        case stale(asOf: Date)
        /// The feed couldn't be reached or parsed.
        case unavailable
    }

    private(set) var departures: [Departure] = []
    private(set) var alerts: [String] = []
    private(set) var status: Status = .idle
    /// False when the alerts feed failed, so "no alerts" isn't mistaken for "good service".
    private(set) var alertsAvailable = true
    /// True once a load has tried the alerts feed for this ride, so a note that alerts couldn't
    /// be fetched is never shown before anything was asked.
    private(set) var alertsChecked = false

    /// Where `load` gets the systemwide alerts feed: a fetch of its own, or the copy another
    /// ride's load already fetched in the same refresh (the feed is one file for every line).
    enum AlertsSource: Sendable {
        case fetch
        case shared(Data)
    }
    private(set) var isLoading = false

    /// A feed whose header timestamp is older than this is stale. The MTA publishes every ~30s,
    /// so three minutes means something upstream is stuck.
    nonisolated static let staleAfter: TimeInterval = 180

    /// Realtime is only meaningful for about a minute, so this is a short in-memory guard against
    /// re-fetching on every re-render rather than a real cache. Only a *successful* fetch starts
    /// the guard, so a failure can be retried straight away.
    private var lastSuccess: Date = .distantPast
    private var lastKey: String?

    /// One feed per line group, the way the MTA splits them. Express variants (6X, 7X, FX) ride
    /// in their base line's feed.
    nonisolated static func feedURL(routeID: String) -> URL? {
        let base = "https://api-endpoint.mta.info/Dataservice/mtagtfsfeeds/nyct%2F"
        let suffix: String
        switch baseRoute(routeID) {
        case "A", "C", "E", "H", "FS": suffix = "gtfs-ace"
        case "B", "D", "F", "M": suffix = "gtfs-bdfm"
        case "G": suffix = "gtfs-g"
        case "J", "Z": suffix = "gtfs-jz"
        case "N", "Q", "R", "W": suffix = "gtfs-nqrw"
        case "L": suffix = "gtfs-l"
        case "SI", "SIR": suffix = "gtfs-si"
        case "1", "2", "3", "4", "5", "6", "7", "GS": suffix = "gtfs"
        // Buses have their own realtime system (SIRI, not GTFS-RT) with a different shape, so
        // bus rides keep the scheduled times rather than getting wrong live ones.
        default: return nil
        }
        return URL(string: base + suffix)
    }

    /// "6X" → "6". The diamond express and the local share a feed and, for alerts, a route.
    nonisolated static func baseRoute(_ routeID: String) -> String {
        routeID.count == 2 && routeID.hasSuffix("X") ? String(routeID.dropLast()) : routeID
    }

    nonisolated static func status(feedTimestamp: Date?, now: Date) -> Status {
        guard let feedTimestamp else { return .unavailable }
        return now.timeIntervalSince(feedTimestamp) > staleAfter
            ? .stale(asOf: feedTimestamp)
            : .live(asOf: feedTimestamp)
    }

    /// Loads the ride's departures and alerts. With `wantsDepartures` false only the alerts are
    /// read (a later ride's departures would be for now, not for when the rider gets there), and
    /// with `.shared` alerts that costs no request at all. Returns the alerts payload it used, so
    /// the caller can hand it to the next ride.
    @discardableResult
    func load(line: String, boardingStop: String, exitStop: String, force: Bool = false,
              wantsDepartures: Bool = true, alertsFrom source: AlertsSource = .fetch) async -> Data? {
        guard let routeID = MTASubwayData.routeID(for: line),
              let stations = MTASubwayData.stationIDs(line: line, from: boardingStop, to: exitStop),
              let url = Self.feedURL(routeID: routeID) else {
            departures = []
            alerts = []
            status = .idle
            return nil
        }

        let key = "\(routeID)|\(stations.boarding)|\(stations.exit)"
        if !force, key == lastKey, Date().timeIntervalSince(lastSuccess) < 45 {
            if case .shared(let payload) = source { return payload }
            return nil
        }
        lastKey = key

        isLoading = true
        defer { isLoading = false }

        async let tripData: Data? = wantsDepartures ? Self.fetch(url) : nil
        async let alertData: Data? = {
            if case .shared(let payload) = source { return payload }
            return await Self.fetch(Self.alertsURL)
        }()
        let (trips, alertsPayload) = await (tripData, alertData)
        let now = Date()

        if !wantsDepartures {
            departures = []
            status = .idle
            lastSuccess = now
        } else if let trips, let parsed = Self.parseDepartures(
            trips, routeID: routeID, boarding: stations.boarding, exit: stations.exit, now: now
        ) {
            status = Self.status(feedTimestamp: parsed.feedTimestamp, now: now)
            // Stale predictions aren't shown at all: the schedule is a more honest fallback.
            if case .live = status {
                departures = parsed.times.prefix(4).map(Departure.init)
                lastSuccess = now
            } else {
                departures = []
            }
        } else {
            Logger.navigation.error("MTA realtime feed unreachable for \(routeID)")
            status = .unavailable
            departures = []
        }

        alertsChecked = true
        if let alertsPayload, let parsed = Self.parseAlerts(alertsPayload, routeID: routeID, stations: [stations.boarding, stations.exit], now: now) {
            alerts = parsed
            alertsAvailable = true
            return alertsPayload
        } else {
            alerts = []
            alertsAvailable = false
            return nil
        }
    }

    /// 10s rather than URLSession's 60s default: a departure board that arrives a minute late is
    /// a departure board nobody reads, and the scheduled times are a fine fallback.
    nonisolated static func fetch(_ url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode ?? 200 == 200 else { return nil }
        return data
    }

    // MARK: Trip updates

    struct ParsedDepartures: Equatable {
        /// FeedHeader.timestamp: when the MTA generated these predictions.
        let feedTimestamp: Date?
        let times: [Date]
    }

    /// Upcoming departures from `boarding` on trips that go on to stop at `exit`. Returns nil
    /// when the data isn't a GTFS-RT feed at all (no header), so a captive-portal HTML page
    /// reads as "unavailable" rather than "no trains".
    nonisolated static func parseDepartures(
        _ data: Data, routeID: String, boarding: String, exit: String, now: Date
    ) -> ParsedDepartures? {
        let acceptedRoutes: Set<String> = [baseRoute(routeID), baseRoute(routeID) + "X"]
        var times: [Date] = []
        var feedTimestamp: Date?
        var sawHeader = false
        var feed = ProtobufReader(data)

        while let field = feed.nextField() {
            // FeedMessage.header == 1 -> FeedHeader.timestamp == 3
            if field.number == 1, case .bytes(let headerRange) = field.value {
                sawHeader = true
                var header = feed.reader(for: headerRange)
                while let headerField = header.nextField() {
                    if headerField.number == 3, case .varint(let seconds) = headerField.value {
                        feedTimestamp = Date(timeIntervalSince1970: TimeInterval(seconds))
                    }
                }
                continue
            }
            // FeedMessage.entity == 2
            guard field.number == 2, case .bytes(let entityRange) = field.value else { continue }
            var entity = feed.reader(for: entityRange)

            // FeedEntity.trip_update == 3
            while let entityField = entity.nextField() {
                guard entityField.number == 3, case .bytes(let updateRange) = entityField.value else { continue }
                var update = feed.reader(for: updateRange)

                var tripRoute: String?
                var boardingTime: Date?
                var reachesExit = false
                var seenBoarding = false

                while let updateField = update.nextField() {
                    switch updateField.number {
                    case 1: // TripDescriptor
                        guard case .bytes(let tripRange) = updateField.value else { break }
                        var trip = feed.reader(for: tripRange)
                        while let tripField = trip.nextField() {
                            // TripDescriptor.route_id == 5
                            if tripField.number == 5, case .bytes(let r) = tripField.value {
                                tripRoute = feed.string(r)
                            }
                        }
                    case 2: // StopTimeUpdate
                        guard case .bytes(let stopRange) = updateField.value else { break }
                        var stop = feed.reader(for: stopRange)
                        var stopID: String?
                        var arrival: Date?
                        var departure: Date?
                        while let stopField = stop.nextField() {
                            switch stopField.number {
                            case 4: // stop_id, platform-level ("M19S")
                                if case .bytes(let s) = stopField.value { stopID = feed.string(s) }
                            case 2, 3: // arrival / departure -> StopTimeEvent.time == 2
                                guard case .bytes(let eventRange) = stopField.value else { break }
                                var event = feed.reader(for: eventRange)
                                while let eventField = event.nextField() {
                                    if eventField.number == 2, case .varint(let seconds) = eventField.value {
                                        let time = Date(timeIntervalSince1970: TimeInterval(seconds))
                                        if stopField.number == 2 { arrival = time } else { departure = time }
                                    }
                                }
                            default:
                                break
                            }
                        }
                        // Platform ids carry an N/S suffix; the bundled data is station-level.
                        let station = stopID.map { String($0.dropLast()) }
                        // Departure is when the doors close; fall back to arrival (origin
                        // terminals often publish only one).
                        if station == boarding, let time = departure ?? arrival {
                            seenBoarding = true
                            boardingTime = time
                        } else if seenBoarding, station == exit {
                            // The exit appears later in this same trip, so it genuinely serves
                            // this ride — which also settles direction (uptown vs downtown).
                            reachesExit = true
                        }
                    default:
                        break
                    }
                }

                if let tripRoute, acceptedRoutes.contains(tripRoute), reachesExit,
                   let boardingTime, boardingTime > now {
                    times.append(boardingTime)
                }
            }
        }
        guard sawHeader else { return nil }
        return ParsedDepartures(feedTimestamp: feedTimestamp, times: times.sorted())
    }

    // MARK: Alerts

    nonisolated static let alertsURL = URL(string: "https://api-endpoint.mta.info/Dataservice/mtagtfsfeeds/camsys%2Fsubway-alerts.json")!

    /// Header texts of alerts active at `now` that affect this line (any variant), or one of the
    /// ride's stations. Nil when the payload isn't an alerts feed.
    nonisolated static func parseAlerts(_ data: Data, routeID: String, stations: [String], now: Date) -> [String]? {
        guard let feed = try? JSONDecoder().decode(AlertFeed.self, from: data) else { return nil }
        let routes: Set<String> = [baseRoute(routeID), baseRoute(routeID) + "X"]
        let stationSet = Set(stations)
        var seen: Set<String> = []
        return feed.entity.compactMap { entity -> String? in
            guard let alert = entity.alert else { return nil }
            // An elevator notice is local even when the selector also names the line.
            if alert.isElevatorOutage {
                guard feed.isFresh(at: now), !alert.outageStations(at: now).isDisjoint(with: stationSet) else { return nil }
            } else {
                guard alert.isActive(at: now), alert.informed_entity?.contains(where: { informed in
                    if let route = informed.route_id { return routes.contains(route) }
                    return informed.station.map(stationSet.contains) ?? false
                }) == true else { return nil }
            }
            return alert.title
        }
        .filter { seen.insert($0).inserted }
        .prefix(3)
        .map { $0 }
    }

    struct AlertFeed: Decodable {
        let header: Header?
        struct Header: Decodable { let timestamp: Int? }
        let entity: [Entity]

        nonisolated func isFresh(at now: Date) -> Bool {
            guard let timestamp = header?.timestamp else { return false }
            return (-30...MTARealtimeService.staleAfter).contains(now.timeIntervalSince1970 - Double(timestamp))
        }

        struct Entity: Decodable { let alert: Alert? }

        struct Alert: Decodable {
            let active_period: [Period]?
            let informed_entity: [InformedEntity]?
            let header_text: Translated?

            nonisolated var title: String? {
                header_text?.translation?.first(where: { $0.language == "en" })?.text
                    ?? header_text?.translation?.first?.text
            }

            nonisolated var isElevatorOutage: Bool {
                guard let text = title?.lowercased(), text.contains("elevator"),
                      !text.contains("restored"), !text.contains("back in service") else { return false }
                return ["outage", "out of service", "not working", "unavailable", "elevator out "]
                    .contains(where: text.contains)
            }

            nonisolated func isActive(at now: Date) -> Bool {
                guard let periods = active_period, !periods.isEmpty else { return true }
                let t = now.timeIntervalSince1970
                return periods.contains { period in
                    (period.start.map { Double($0) <= t } ?? true)
                        && (period.end.map { $0 == 0 || Double($0) > t } ?? true)
                }
            }

            nonisolated func outageStations(at now: Date) -> Set<String> {
                guard isElevatorOutage, isActive(at: now) else { return [] }
                return Set(informed_entity?.compactMap(\.station) ?? [])
            }
        }

        struct Period: Decodable { let start: Int?; let end: Int? }
        struct InformedEntity: Decodable {
            let route_id: String?
            let stop_id: String?
            let agency_id: String?

            nonisolated var station: String? {
                guard agency_id == nil || agency_id == "MTASBWY", let stop_id else { return nil }
                return stop_id.count == 4 && (stop_id.hasSuffix("N") || stop_id.hasSuffix("S"))
                    ? String(stop_id.dropLast()) : stop_id
            }
        }
        struct Translated: Decodable { let translation: [Translation]? }
        struct Translation: Decodable { let text: String?; let language: String? }
    }
}
