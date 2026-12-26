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
    /// Counts loads, so one called off or overtaken doesn't clean up after the one that took its
    /// place.
    private var generation = 0
    private let fetchFeed: @Sendable (URL) async -> Data?

    /// `fetch` is something else only in tests.
    init(fetch: @escaping @Sendable (URL) async -> Data? = MTARealtimeService.fetch) {
        fetchFeed = fetch
    }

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
            generation += 1
            isLoading = false
            lastKey = nil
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
        // Another ride's recent answer says nothing of this one.
        if key != lastKey { lastSuccess = .distantPast }
        lastKey = key
        generation += 1
        let request = generation

        isLoading = true
        defer { if request == generation { isLoading = false } }

        let fetchFeed = fetchFeed
        async let tripData: Data? = wantsDepartures ? fetchFeed(url) : nil
        async let alertData: Data? = {
            if case .shared(let payload) = source { return payload }
            return await fetchFeed(Self.alertsURL)
        }()
        let (trips, alertsPayload) = await (tripData, alertData)
        guard request == generation else { return nil }
        // Called off (the sheet closed, the phone locked), not unreachable: the board stays.
        // Nor does the next load take what's here as this ride's.
        guard !Task.isCancelled else { lastKey = nil; return nil }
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
        guard let feed = parseTrips(data) else { return nil }
        let base = baseRoute(routeID)
        let times = feed.trips.compactMap { trip -> Date? in
            guard baseRoute(trip.line) == base, let ride = trip.ride(boarding: boarding, exit: exit),
                  ride.board > now else { return nil }
            return ride.board
        }.sorted()
        return ParsedDepartures(feedTimestamp: feed.timestamp, times: times)
    }

    struct TripFeed: Sendable {
        let timestamp: Date?
        let trips: [Trip]
    }

    struct Trip: Sendable {
        struct Stop: Sendable {
            let station: String
            let usable: Bool
            let arrival: Date?
            let departure: Date?
        }

        let line: String
        let identity: String?
        let assigned: Bool
        let cancelled: Bool
        let stops: [Stop]

        /// Only a previously identified train can outlive its boarding platform in the feed.
        /// An explicit skip or an exit before boarding must never look like a passed platform.
        func ride(boarding: String, exit: String, priorBoard: Date? = nil) -> RidePrediction? {
            guard assigned, !cancelled else { return nil }
            let board: Date
            let hasDeparture: Bool
            let remaining: ArraySlice<Stop>
            if let index = stops.firstIndex(where: { $0.station == boarding }) {
                let stop = stops[index]
                guard stop.usable, let time = stop.departure ?? stop.arrival else { return nil }
                board = time
                hasDeparture = stop.departure != nil
                remaining = stops[(index + 1)...]
            } else if let priorBoard {
                board = priorBoard
                hasDeparture = true
                remaining = stops[...]
            } else {
                return nil
            }
            guard let destination = remaining.first(where: { $0.station == exit }), destination.usable else { return nil }
            return RidePrediction(board: board, arrival: destination.arrival, hasDeparture: hasDeparture,
                                  nextStation: remaining.first(where: \.usable)?.station)
        }

        /// A station board has no exit: the first served stop after the platform stands in for
        /// one, so a trip that terminates here or skips every later stop is never shown.
        func departure(boarding: String) -> (board: Date, nextStation: String)? {
            guard assigned, !cancelled,
                  let index = stops.firstIndex(where: { $0.station == boarding }) else { return nil }
            let stop = stops[index]
            guard stop.usable, let time = stop.departure ?? stop.arrival,
                  let next = stops[(index + 1)...].first(where: \.usable) else { return nil }
            return (time, next.station)
        }
    }

    struct RidePrediction {
        let board: Date
        let arrival: Date?
        let hasDeparture: Bool
        let nextStation: String?
    }

    /// Decode the protobuf once, even when several rides use the same group of lines.
    nonisolated static func parseTrips(_ data: Data) -> TripFeed? {
        var trips: [Trip] = []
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
            if Task.isCancelled { return nil }
            // FeedMessage.entity == 2
            guard field.number == 2, case .bytes(let entityRange) = field.value else { continue }
            var entity = feed.reader(for: entityRange)

            var flags = entity
            var deleted = false
            while let flag = flags.nextField() {
                if flag.number == 2, case .varint(let value) = flag.value { deleted = value != 0 }
            }
            if deleted { continue }

            // FeedEntity.trip_update == 3
            while let entityField = entity.nextField() {
                guard entityField.number == 3, case .bytes(let updateRange) = entityField.value else { continue }
                var update = feed.reader(for: updateRange)

                var tripRoute: String?
                var tripID = "", serviceDate = ""
                var stops: [Trip.Stop] = []
                var assigned = false
                var cancelled = false

                while let updateField = update.nextField() {
                    switch updateField.number {
                    case 1: // TripDescriptor
                        guard case .bytes(let tripRange) = updateField.value else { break }
                        var trip = feed.reader(for: tripRange)
                        while let tripField = trip.nextField() {
                            if case .bytes(let value) = tripField.value {
                                if tripField.number == 1 { tripID = feed.string(value) }
                                if tripField.number == 3 { serviceDate = feed.string(value) }
                                if tripField.number == 1001 { // NyctTripDescriptor.is_assigned
                                    var nyct = feed.reader(for: value)
                                    while let field = nyct.nextField() {
                                        if field.number == 2, case .varint(let flag) = field.value { assigned = flag == 1 }
                                    }
                                }
                            }
                            if tripField.number == 4, case .varint(let relationship) = tripField.value {
                                cancelled = relationship == 3 || relationship == 7
                            }
                            // TripDescriptor.route_id == 5
                            if tripField.number == 5, case .bytes(let r) = tripField.value {
                                tripRoute = feed.string(r)
                            }
                        }
                    case 2: // StopTimeUpdate
                        guard case .bytes(let stopRange) = updateField.value else { break }
                        var stop = feed.reader(for: stopRange)
                        var stopID: String?
                        var usable = true
                        var arrival: Date?
                        var departure: Date?
                        while let stopField = stop.nextField() {
                            switch stopField.number {
                            case 5: // Skipped or no prediction for this stop.
                                if case .varint(let relationship) = stopField.value { usable = relationship == 0 }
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
                        guard let stopID, let suffix = stopID.last, "NS".contains(suffix) else { continue }
                        stops.append(Trip.Stop(station: String(stopID.dropLast()), usable: usable,
                                               arrival: arrival, departure: departure))
                    default:
                        break
                    }
                }

                let identity = tripID.isEmpty || serviceDate.count != 8 ? nil : serviceDate + tripID
                trips.append(Trip(line: tripRoute ?? "", identity: identity, assigned: assigned,
                                  cancelled: cancelled, stops: stops))
            }
        }
        guard sawHeader else { return nil }
        return TripFeed(timestamp: feedTimestamp, trips: trips)
    }

    // MARK: Alerts

    nonisolated static let alertsURL = URL(string: "https://api-endpoint.mta.info/Dataservice/mtagtfsfeeds/camsys%2Fsubway-alerts.json")!

    /// Header texts of alerts active at `now` that affect this line (any variant), or one of the
    /// ride's stations. Nil when the payload isn't an alerts feed.
    nonisolated static func parseAlerts(_ data: Data, routeID: String, stations: [String], now: Date) -> [String]? {
        guard let feed = try? JSONDecoder().decode(AlertFeed.self, from: data) else { return nil }
        let routes: Set<String> = [baseRoute(routeID), baseRoute(routeID) + "X"]
        let stationSet = Set(stations)
        let nowSeconds = now.timeIntervalSince1970

        var seen: Set<String> = []
        return feed.entity.compactMap { entity -> String? in
            guard let alert = entity.alert else { return nil }
            let affects = alert.informed_entity?.contains { informed in
                if let route = informed.route_id { return routes.contains(route) }
                // Station-only entities (elevator outages, closures) use parent station ids.
                if let stop = informed.stop_id {
                    let station = stop.last.map { "NS".contains($0) } == true ? String(stop.dropLast()) : stop
                    return stationSet.contains(station)
                }
                return false
            } ?? false
            guard affects else { return nil }
            if let periods = alert.active_period, !periods.isEmpty {
                let active = periods.contains { period in
                    let started = period.start.map { Double($0) <= nowSeconds } ?? true
                    // end == 0 is how some producers spell "open-ended".
                    let notEnded = period.end.map { $0 == 0 || Double($0) >= nowSeconds } ?? true
                    return started && notEnded
                }
                guard active else { return nil }
            }
            return alert.header_text?.translation?.first(where: { $0.language == "en" })?.text
                ?? alert.header_text?.translation?.first?.text
        }
        .filter { seen.insert($0).inserted }
        .prefix(3)
        .map { $0 }
    }

    private struct AlertFeed: Decodable {
        let entity: [Entity]

        struct Entity: Decodable { let alert: Alert? }

        struct Alert: Decodable {
            let active_period: [Period]?
            let informed_entity: [InformedEntity]?
            let header_text: Translated?
        }

        struct Period: Decodable { let start: Int?; let end: Int? }
        struct InformedEntity: Decodable { let route_id: String?; let stop_id: String? }
        struct Translated: Decodable { let translation: [Translation]? }
        struct Translation: Decodable { let text: String?; let language: String? }
    }
}
