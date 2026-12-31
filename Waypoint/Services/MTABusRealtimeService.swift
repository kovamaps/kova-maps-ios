import CoreLocation
import Foundation
import OSLog

/// Live bus arrivals from MTA Bus Time (SIRI).
///
/// Buses don't ride the GTFS-Realtime feeds the subway uses — the MTA runs them on SIRI, a
/// different protocol with a different shape, which is why wiring buses into the subway realtime
/// path would have produced wrong times rather than no times.
///
/// Bus Time needs a key. With `KOVA_SERVICE_ROUTE` direct (the default while Kova's server lacks
/// the route) the app calls Bus Time itself with `MTA_BUS_TIME_API_KEY`; with `proxy`, requests go
/// through the proxy's `POST /mta/bus-arrivals`, which adds the server's key (both through
/// `GoogleProxy.busArrivals`). Without either, or when it can't answer, the service stays silent
/// and bus rides keep their scheduled times, rather than showing an error for something the rider
/// can't act on.
@MainActor
@Observable
final class MTABusRealtimeService {
    struct Arrival: Identifiable, Equatable {
        let id = UUID()
        let time: Date
        /// Stops away, when SIRI reports it — "2 stops away" is what riders actually look at.
        let stopsAway: Int?
        /// A prediction from a bus that is reporting, not a timetable's time.
        var isLive = true

        var minutesAway: Int { max(0, Int(time.timeIntervalSinceNow / 60)) }

        static func == (lhs: Arrival, rhs: Arrival) -> Bool {
            lhs.time == rhs.time && lhs.stopsAway == rhs.stopsAway && lhs.isLive == rhs.isLive
        }
    }

    private(set) var arrivals: [Arrival] = []
    /// The buses the last answer placed, for the map. They outlive a change of stop on the same
    /// line and way, so the buses don't blink out as the rider boards.
    private(set) var buses: [LiveBus] = []

    private let proxy: GoogleProxy?
    var isConfigured: Bool { proxy.map(Self.canFetch(with:)) ?? false }

    init(proxy: GoogleProxy? = GoogleProxy.shared) {
        self.proxy = proxy
    }

    private var lastFetch: Date = .distantPast
    private var lastKey: String?
    private var generation = 0

    func beginRequest(key: String) -> Int {
        if lastKey != key {
            arrivals = []
            lastFetch = .distantPast
            if lastKey.map(Self.lineAndWay) != Self.lineAndWay(key) { buses = [] }
        }
        lastKey = key
        generation += 1
        return generation
    }

    /// "M15|1" of "M15|MTA_401921|1".
    private static func lineAndWay(_ key: String) -> String {
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        return "\(parts[0])|\(parts.count > 2 ? parts[2] : "")"
    }

    func accept(_ parsed: [Arrival], buses placed: [LiveBus] = [], key: String, request: Int) {
        guard key == lastKey, request == generation, !Task.isCancelled else { return }
        arrivals = parsed
        if placed != buses { buses = placed }
        lastFetch = Date()
    }

    /// Bus Time is configured: through Kova's proxy, or direct with an MTA key.
    nonisolated static func canFetch(with proxy: GoogleProxy) -> Bool {
        !proxy.isDirect || proxy.directKeys?.mta != nil
    }

    /// Drops buses that haven't reported lately, so one the feed lost, or a phone with no signal,
    /// doesn't leave a bus standing where it no longer is.
    func dropStale(now: Date = Date()) {
        let kept = buses.filter { $0.isFresh(at: now) }
        if kept.count != buses.count { buses = kept }
        let isOld = now.timeIntervalSince(lastFetch) > MTARealtimeService.staleAfter
        let due = isOld ? [] : arrivals.filter { $0.time > now.addingTimeInterval(-60) }
        if due.count != arrivals.count { arrivals = due }
    }

    /// The end of the ride, or of the trip: nothing left to show.
    func stop() {
        generation += 1
        lastKey = nil
        lastFetch = .distantPast
        if !arrivals.isEmpty { arrivals = [] }
        if !buses.isEmpty { buses = [] }
    }

    /// What Bus Time is asked while a ride is on: the buses due at one stop of its line, which are
    /// the ones going the rider's way.
    struct Watch: Equatable {
        let line: String
        let stopID: String
        var direction: String?
        /// How many buses to ask for. At the stop being waited at the next few are enough; at the
        /// exit, the rider's own may be behind several others.
        let visits: Int
    }

    /// How long to wait before asking again: just past the end of the answer's life, so every ask
    /// gets a new one. That is 30 s for a direct call, the most often the MTA asks to be polled.
    /// Through the proxy the first answer may be one another rider asked for, with less left.
    nonisolated static func pollDelay(freshFor: TimeInterval?) -> TimeInterval {
        max(10, (freshFor ?? GoogleProxy.BusAnswer.interval) + 1)
    }

    /// Keeps `watch` current until cancelled.
    func follow(_ watch: Watch?) async {
        guard let watch, isConfigured else { return stop() }
        // Back from the lock screen the buses may be long gone, and a request can take a while
        // to fail: they are cleared first, and on their own clock, not after an answer.
        dropStale()
        let sweep = Task { [weak self] in
            while true {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                self?.dropStale()
            }
        }
        defer { sweep.cancel() }
        while !Task.isCancelled {
            let freshFor = await load(line: watch.line, boardingStopID: "MTA_\(watch.stopID)", direction: watch.direction, visits: watch.visits, force: true)
            do { try await Task.sleep(for: .seconds(Self.pollDelay(freshFor: freshFor))) } catch { return }
        }
    }

    nonisolated static func fetch(proxy: GoogleProxy, line: String, stopID: String, visits: Int = 4) async -> GoogleProxy.BusAnswer? {
        let session = fetchSession()
        defer { session.invalidateAndCancel() }
        return try? await proxy.busArrivals(line: line, stopID: stopID, maxVisits: visits, session: session)
    }

    /// One request's session: `GoogleProxy.busTimeSession`'s settings (a direct call's URL
    /// carries the key, so nothing is cached or stored) with a 12 s limit on the whole fetch.
    nonisolated static func fetchSession() -> URLSession {
        let configuration = GoogleProxy.busTimeSession.configuration
        configuration.timeoutIntervalForResource = 12
        return URLSession(configuration: configuration)
    }

    /// Bus Time's answers, whichever screen asked, so one stop isn't asked about twice while its
    /// answer is current: the trip card and its sheet can both want it, even at the same moment.
    /// An answer is kept only for its `freshFor`, so the app adds no age to one the proxy shared.
    @MainActor
    final class Answers {
        static let shared = Answers()
        typealias Answer = GoogleProxy.BusAnswer

        private var kept: [String: (visits: Int, until: Date, data: Data)] = [:]
        private var underway: [String: (visits: Int, task: Task<Answer?, Never>)] = [:]

        /// The answer about `stop`: a current one, with what is left of its time, the one already
        /// on its way, or a new one.
        func answer(about stop: String, visits: Int, now: () -> Date = Date.init,
                    fetch: @escaping @Sendable () async -> Answer?) async -> Answer? {
            let asking = now()
            kept = kept.filter { $0.value.until > asking }
            if let recent = kept[stop], recent.visits >= visits {
                return Answer(data: recent.data, freshFor: recent.until.timeIntervalSince(asking))
            }
            if let asked = underway[stop], asked.visits >= visits { return await asked.task.value }
            // Not a child of whoever asked first: the other screen still wants it if they leave.
            let task = Task { await fetch() }
            underway[stop] = (visits, task)
            let answer = await task.value
            // Asked again since, for more buses: that answer is the one to keep, whichever lands last.
            guard underway[stop]?.task == task else { return answer }
            underway[stop] = nil
            // Something that isn't an answer is asked for again.
            if let answer, answer.freshFor > 0, MTABusRealtimeService.arrivals(from: answer.data) != nil {
                kept[stop] = (visits, now().addingTimeInterval(answer.freshFor), answer.data)
            }
            return answer
        }
    }

    /// `force` asks even where the last answer is recent, for a board coming back on screen.
    /// Returns how long the answer stays current, nil without one.
    @discardableResult
    func load(line: String, boardingStopID: String, direction: String? = nil, visits: Int = 4, force: Bool = false) async -> TimeInterval? {
        guard let proxy, isConfigured else { return nil }

        let key = "\(line)|\(boardingStopID)|\(direction ?? "")"
        if !force, key == lastKey, Date().timeIntervalSince(lastFetch) < 45 { return nil }
        let request = beginRequest(key: key)

        // The proxy namespaces the line by operator (`MTA NYCT_<line>`) and adds the key.
        let answer = await Answers.shared.answer(about: "\(line)|\(boardingStopID)", visits: visits) {
            await Self.fetch(proxy: proxy, line: line, stopID: boardingStopID, visits: visits)
        }
        guard let answer else {
            Logger.navigation.error("Bus Time unreachable for \(line)")
            return nil
        }

        guard let parsed = Self.arrivals(from: answer.data, direction: direction) else {
            Logger.navigation.error("Bus Time response didn't decode for \(line)")
            return nil
        }
        accept(parsed, buses: Self.buses(from: answer.data, direction: direction), key: key, request: request)
        return answer.freshFor
    }

    /// Split out from `load` so the part that can actually be wrong — SIRI's nesting, its two
    /// timestamp formats, the drop of buses that have already gone — is testable against a
    /// recorded response instead of only against whatever the MTA happens to be returning today.
    /// Returns nil for a body that isn't SIRI at all, which is different from a stop with no
    /// buses due: the first is a bug, the second is 11pm on a Sunday.
    static func arrivals(from data: Data, direction: String? = nil, now: Date = Date()) -> [Arrival]? {
        guard let delivery = delivery(from: data) else { return nil }

        let visits = delivery.StopMonitoringDelivery?
            .flatMap { $0.MonitoredStopVisit ?? [] } ?? []

        let dates = BusDates()

        return visits.compactMap { visit -> Arrival? in
            let journey = visit.MonitoredVehicleJourney
            let call = journey?.MonitoredCall
            guard journey?.goes(direction) != false else { return nil }
            guard let raw = call?.ExpectedArrivalTime ?? call?.AimedArrivalTime,
                  let date = dates.parse(raw),
                  date > now.addingTimeInterval(-60) else { return nil }
            // A proxy from before live positions sends no report time; its answers are a minute old at most.
            let isRecent = dates.parse(visit.RecordedAtTime).map { now.timeIntervalSince($0) <= LiveBus.staleAfter } ?? true
            return Arrival(time: date,
                           // Counted along this trip, which a bus still on its last one isn't on.
                           stopsAway: journey?.isOnEarlierTrip == true ? nil : call?.stopsAway,
                           isLive: call?.ExpectedArrivalTime != nil && journey?.Monitored != false && isRecent)
        }
        .sorted { $0.time < $1.time }
    }

    /// The buses in the same answer that say where they are, soonest first. A proxy from before
    /// live positions sends none, and the card then shows times alone.
    static func buses(from data: Data, direction: String? = nil, now: Date = Date()) -> [LiveBus] {
        guard let delivery = delivery(from: data) else { return [] }
        let dates = BusDates()
        var seen = Set<String>()
        return (delivery.StopMonitoringDelivery?.flatMap { $0.MonitoredStopVisit ?? [] } ?? []).compactMap { visit in
            guard let journey = visit.MonitoredVehicleJourney, journey.Monitored != false, journey.goes(direction),
                  // Still finishing the trip before, often on another street going the other way.
                  !journey.isOnEarlierTrip,
                  let id = journey.VehicleRef, let place = journey.VehicleLocation,
                  let latitude = place.Latitude, let longitude = place.Longitude,
                  let recorded = dates.parse(visit.RecordedAtTime) else { return nil }
            let bus = LiveBus(id: id, coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                              // Bus Time counts anticlockwise from east; a map, clockwise from north.
                              heading: journey.Bearing.map { LiveBus.compass(fromEast: $0) }, recordedAt: recorded)
            guard bus.isPlaced, bus.isFresh(at: now), seen.insert(id).inserted else { return nil }
            return bus
        }
    }

    // MARK: Wire format

    struct BusDates {
        private let fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let plain = ISO8601DateFormatter()

        func parse(_ raw: String?) -> Date? {
            guard let raw else { return nil }
            return fractional.date(from: raw) ?? plain.date(from: raw)
        }
    }

    nonisolated static func delivery(from data: Data) -> SiriFeed.Delivery? {
        try? JSONDecoder().decode(SiriFeed.self, from: data).Siri.ServiceDelivery
    }

    /// The fields the nearby departures board added are read leniently (`try?`), so a shape the
    /// board doesn't expect never fails the whole decode and takes the ride ETA's arrivals with it.
    /// Kova's proxy (`KOVA_SERVICE_ROUTE = proxy`) sends the same names cut down to what the app
    /// reads, leaving out what Bus Time didn't give. Before live positions it sent only each
    /// call's expected and aimed arrival and stops away.
    struct SiriFeed: Decodable {
        let Siri: SiriBody

        struct SiriBody: Decodable { let ServiceDelivery: Delivery }
        struct Delivery: Decodable {
            let ResponseTimestamp: String?
            let StopMonitoringDelivery: [StopMonitoring]?

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                ResponseTimestamp = try? c.decodeIfPresent(String.self, forKey: .ResponseTimestamp)
                StopMonitoringDelivery = try c.decodeIfPresent([StopMonitoring].self, forKey: .StopMonitoringDelivery)
            }
            private enum CodingKeys: String, CodingKey { case ResponseTimestamp, StopMonitoringDelivery }
        }
        struct StopMonitoring: Decodable {
            /// Bus Time reports a bad stop or line here, whatever shape the condition takes.
            let hasError: Bool
            let Status: Bool?
            let ResponseTimestamp: String?
            let MonitoredStopVisit: [Visit]?

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                hasError = c.contains(.ErrorCondition) && (try? c.decodeNil(forKey: .ErrorCondition)) != true
                Status = try? c.decodeIfPresent(Bool.self, forKey: .Status)
                ResponseTimestamp = try? c.decodeIfPresent(String.self, forKey: .ResponseTimestamp)
                MonitoredStopVisit = try c.decodeIfPresent([Visit].self, forKey: .MonitoredStopVisit)
            }
            private enum CodingKeys: String, CodingKey { case ErrorCondition, Status, ResponseTimestamp, MonitoredStopVisit }
        }
        struct Visit: Decodable {
            let RecordedAtTime: String?
            let MonitoredVehicleJourney: Journey?

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                RecordedAtTime = try? c.decodeIfPresent(String.self, forKey: .RecordedAtTime)
                MonitoredVehicleJourney = try c.decodeIfPresent(Journey.self, forKey: .MonitoredVehicleJourney)
            }
            private enum CodingKeys: String, CodingKey { case RecordedAtTime, MonitoredVehicleJourney }
        }
        struct Journey: Decodable {
            let Monitored: Bool?
            /// SIRI v2 (what both the app and the proxy ask for) sends `["Pier"]`; v1 sends `"Pier"`.
            let DestinationName: Text?
            let MonitoredCall: Call?
            let VehicleRef: String?
            let VehicleLocation: Place?
            let Bearing: Double?
            let DirectionRef: String?
            /// "prevTrip", "layover"… A list in v2, a string in v1, and either can hold both in one
            /// string ("layover,prevTrip").
            let ProgressStatus: [String]

            var isOnEarlierTrip: Bool { ProgressStatus.contains { $0.contains("prevTrip") } }
            func goes(_ direction: String?) -> Bool {
                guard let direction, let DirectionRef else { return true }
                return direction == DirectionRef
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                VehicleRef = try? c.decodeIfPresent(String.self, forKey: .VehicleRef)
                VehicleLocation = try? c.decodeIfPresent(Place.self, forKey: .VehicleLocation)
                DirectionRef = try? c.decodeIfPresent(String.self, forKey: .DirectionRef)
                ProgressStatus = (try? c.decode([String].self, forKey: .ProgressStatus))
                    ?? (try? c.decode(String.self, forKey: .ProgressStatus)).map { [$0] } ?? []
                Bearing = try? c.decodeIfPresent(Double.self, forKey: .Bearing)
                Monitored = try? c.decodeIfPresent(Bool.self, forKey: .Monitored)
                DestinationName = try? c.decodeIfPresent(Text.self, forKey: .DestinationName)
                MonitoredCall = try c.decodeIfPresent(Call.self, forKey: .MonitoredCall)
            }
            private enum CodingKeys: String, CodingKey { case Monitored, DestinationName, MonitoredCall, VehicleRef, VehicleLocation, Bearing, DirectionRef, ProgressStatus }
        }

        struct Place: Decodable {
            let Latitude: Double?
            let Longitude: Double?
        }

        /// A SIRI text: a string, a list of strings, or `{"value": …}` objects. The first
        /// non-empty one wins; anything else is no text, never a decoding failure.
        struct Text: Decodable {
            let value: String?

            init(from decoder: Decoder) throws {
                struct Tagged: Decodable { let value: String }
                let c = try decoder.singleValueContainer()
                let candidates: [String] = (try? c.decode(String.self)).map { [$0] }
                    ?? (try? c.decode([String].self))
                    ?? (try? c.decode([Tagged].self)).map { $0.map(\.value) }
                    ?? (try? c.decode(Tagged.self)).map { [$0.value] }
                    ?? []
                value = candidates.lazy
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
            }
        }

        struct Call: Decodable {
            let ExpectedDepartureTime: String?
            let ExpectedArrivalTime: String?
            let AimedArrivalTime: String?
            let Extensions: CallExtensions?
            /// Where SIRI v2 puts it; v1 and the proxy have it in the extensions.
            let NumberOfStopsAway: Int?
            var stopsAway: Int? { Extensions?.Distances?.StopsFromCall ?? NumberOfStopsAway }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                ExpectedDepartureTime = try? c.decodeIfPresent(String.self, forKey: .ExpectedDepartureTime)
                ExpectedArrivalTime = try c.decodeIfPresent(String.self, forKey: .ExpectedArrivalTime)
                AimedArrivalTime = try c.decodeIfPresent(String.self, forKey: .AimedArrivalTime)
                Extensions = try c.decodeIfPresent(CallExtensions.self, forKey: .Extensions)
                NumberOfStopsAway = try? c.decodeIfPresent(Int.self, forKey: .NumberOfStopsAway)
            }
            private enum CodingKeys: String, CodingKey {
                case ExpectedDepartureTime, ExpectedArrivalTime, AimedArrivalTime, Extensions, NumberOfStopsAway
            }
        }

        struct CallExtensions: Decodable { let Distances: Distances? }
        struct Distances: Decodable { let StopsFromCall: Int? }
    }
}
