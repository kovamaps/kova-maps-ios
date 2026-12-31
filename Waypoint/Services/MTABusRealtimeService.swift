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

        var minutesAway: Int { max(0, Int(time.timeIntervalSinceNow / 60)) }

        static func == (lhs: Arrival, rhs: Arrival) -> Bool {
            lhs.time == rhs.time && lhs.stopsAway == rhs.stopsAway
        }
    }

    private(set) var arrivals: [Arrival] = []
    /// The buses the last answer placed, for the map. They outlive a change of stop on the same
    /// line, so the buses don't blink out as the rider boards.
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
            if lastKey?.split(separator: "|").first != key.split(separator: "|").first { buses = [] }
        }
        lastKey = key
        generation += 1
        return generation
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
        let due = arrivals.filter { $0.time > now.addingTimeInterval(-60) }
        if due.count != arrivals.count || now.timeIntervalSince(lastFetch) > MTARealtimeService.staleAfter {
            arrivals = now.timeIntervalSince(lastFetch) > MTARealtimeService.staleAfter ? [] : due
        }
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
        /// How many buses to ask for. At the stop being waited at the next few are enough; at the
        /// exit, the rider's own may be behind several others.
        let visits: Int
    }

    /// Keeps `watch` current until cancelled. Every 30 s, the most often the MTA asks to be polled.
    func follow(_ watch: Watch?) async {
        guard let watch, isConfigured else { return stop() }
        while !Task.isCancelled {
            dropStale()
            await load(line: watch.line, boardingStopID: "MTA_\(watch.stopID)", visits: watch.visits, force: true)
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    nonisolated static func fetch(proxy: GoogleProxy, line: String, stopID: String, visits: Int = 4) async -> Data? {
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

    /// `force` asks even where the last answer is recent, for a board coming back on screen.
    func load(line: String, boardingStopID: String, visits: Int = 4, force: Bool = false) async {
        guard let proxy, isConfigured else { return }

        let key = "\(line)|\(boardingStopID)"
        if !force, key == lastKey, Date().timeIntervalSince(lastFetch) < 45 { return }
        let request = beginRequest(key: key)

        // The proxy namespaces the line by operator (`MTA NYCT_<line>`) and adds the key.
        guard let data = await Self.fetch(proxy: proxy, line: line, stopID: boardingStopID, visits: visits) else {
            Logger.navigation.error("Bus Time unreachable for \(line)")
            return
        }

        guard let parsed = Self.arrivals(from: data) else {
            Logger.navigation.error("Bus Time response didn't decode for \(line)")
            return
        }
        accept(parsed, buses: Self.buses(from: data), key: key, request: request)
    }

    /// Split out from `load` so the part that can actually be wrong — SIRI's nesting, its two
    /// timestamp formats, the drop of buses that have already gone — is testable against a
    /// recorded response instead of only against whatever the MTA happens to be returning today.
    /// Returns nil for a body that isn't SIRI at all, which is different from a stop with no
    /// buses due: the first is a bug, the second is 11pm on a Sunday.
    static func arrivals(from data: Data, now: Date = Date()) -> [Arrival]? {
        guard let delivery = delivery(from: data) else { return nil }

        let visits = delivery.StopMonitoringDelivery?
            .flatMap { $0.MonitoredStopVisit ?? [] } ?? []

        let dates = BusDates()

        return visits.compactMap { visit -> Arrival? in
            let journey = visit.MonitoredVehicleJourney
            let call = journey?.MonitoredCall
            guard let raw = call?.ExpectedArrivalTime ?? call?.AimedArrivalTime,
                  let date = dates.parse(raw),
                  date > now.addingTimeInterval(-60) else { return nil }
            return Arrival(time: date, stopsAway: call?.stopsAway)
        }
        .sorted { $0.time < $1.time }
    }

    /// The buses in the same answer that say where they are, soonest first. Kova's proxy sends no
    /// positions, so through it there are none and the card shows times alone.
    static func buses(from data: Data, now: Date = Date()) -> [LiveBus] {
        guard let delivery = delivery(from: data) else { return [] }
        let dates = BusDates()
        var seen = Set<String>()
        return (delivery.StopMonitoringDelivery?.flatMap { $0.MonitoredStopVisit ?? [] } ?? []).compactMap { visit in
            guard let journey = visit.MonitoredVehicleJourney, journey.Monitored != false,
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
    /// Kova's proxy (`KOVA_SERVICE_ROUTE = proxy`) sends only each call's expected and aimed
    /// arrival and stops away; a direct call gets Bus Time's full SIRI reply.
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

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                VehicleRef = try? c.decodeIfPresent(String.self, forKey: .VehicleRef)
                VehicleLocation = try? c.decodeIfPresent(Place.self, forKey: .VehicleLocation)
                Bearing = try? c.decodeIfPresent(Double.self, forKey: .Bearing)
                Monitored = try? c.decodeIfPresent(Bool.self, forKey: .Monitored)
                DestinationName = try? c.decodeIfPresent(Text.self, forKey: .DestinationName)
                MonitoredCall = try c.decodeIfPresent(Call.self, forKey: .MonitoredCall)
            }
            private enum CodingKeys: String, CodingKey { case Monitored, DestinationName, MonitoredCall, VehicleRef, VehicleLocation, Bearing }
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
