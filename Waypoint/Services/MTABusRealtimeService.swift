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
        }
        lastKey = key
        generation += 1
        return generation
    }

    func accept(_ parsed: [Arrival], key: String, request: Int) {
        guard key == lastKey, request == generation, !Task.isCancelled else { return }
        arrivals = parsed
        lastFetch = Date()
    }

    /// Bus Time is configured: through Kova's proxy, or direct with an MTA key.
    nonisolated static func canFetch(with proxy: GoogleProxy) -> Bool {
        !proxy.isDirect || proxy.directKeys?.mta != nil
    }

    nonisolated static func fetch(proxy: GoogleProxy, line: String, stopID: String) async -> Data? {
        let session = fetchSession()
        defer { session.invalidateAndCancel() }
        return try? await proxy.busArrivals(line: line, stopID: stopID, session: session)
    }

    /// One request's session: `GoogleProxy.busTimeSession`'s settings (a direct call's URL
    /// carries the key, so nothing is cached or stored) with a 12 s limit on the whole fetch.
    nonisolated static func fetchSession() -> URLSession {
        let configuration = GoogleProxy.busTimeSession.configuration
        configuration.timeoutIntervalForResource = 12
        return URLSession(configuration: configuration)
    }

    /// `force` asks even where the last answer is recent, for a board coming back on screen.
    func load(line: String, boardingStopID: String, force: Bool = false) async {
        guard let proxy, isConfigured else { return }

        let key = "\(line)|\(boardingStopID)"
        if !force, key == lastKey, Date().timeIntervalSince(lastFetch) < 45 { return }
        let request = beginRequest(key: key)

        // The proxy namespaces the line by operator (`MTA NYCT_<line>`) and adds the key.
        guard let data = await Self.fetch(proxy: proxy, line: line, stopID: boardingStopID) else {
            Logger.navigation.error("Bus Time unreachable for \(line)")
            return
        }

        guard let parsed = Self.arrivals(from: data) else {
            Logger.navigation.error("Bus Time response didn't decode for \(line)")
            return
        }
        accept(parsed, key: key, request: request)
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
            return Arrival(time: date, stopsAway: call?.Extensions?.Distances?.StopsFromCall)
        }
        .sorted { $0.time < $1.time }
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

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                Monitored = try? c.decodeIfPresent(Bool.self, forKey: .Monitored)
                DestinationName = try? c.decodeIfPresent(Text.self, forKey: .DestinationName)
                MonitoredCall = try c.decodeIfPresent(Call.self, forKey: .MonitoredCall)
            }
            private enum CodingKeys: String, CodingKey { case Monitored, DestinationName, MonitoredCall }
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

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                ExpectedDepartureTime = try? c.decodeIfPresent(String.self, forKey: .ExpectedDepartureTime)
                ExpectedArrivalTime = try c.decodeIfPresent(String.self, forKey: .ExpectedArrivalTime)
                AimedArrivalTime = try c.decodeIfPresent(String.self, forKey: .AimedArrivalTime)
                Extensions = try c.decodeIfPresent(CallExtensions.self, forKey: .Extensions)
            }
            private enum CodingKeys: String, CodingKey {
                case ExpectedDepartureTime, ExpectedArrivalTime, AimedArrivalTime, Extensions
            }
        }

        struct CallExtensions: Decodable { let Distances: Distances? }
        struct Distances: Decodable { let StopsFromCall: Int? }
    }
}
