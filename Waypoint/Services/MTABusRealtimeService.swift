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
    var isConfigured: Bool { proxy.map { !$0.isDirect || $0.directKeys?.mta != nil } ?? false }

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

    nonisolated static func fetch(proxy: GoogleProxy, line: String, stopID: String) async -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return try? await proxy.busArrivals(line: line, stopID: stopID, session: session)
    }

    func load(line: String, boardingStopID: String) async {
        guard let proxy, isConfigured else { return }

        let key = "\(line)|\(boardingStopID)"
        if key == lastKey, Date().timeIntervalSince(lastFetch) < 45 { return }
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

    struct SiriFeed: Decodable {
        let Siri: SiriBody

        struct SiriBody: Decodable { let ServiceDelivery: Delivery }
        struct Delivery: Decodable {
            let ResponseTimestamp: String?
            let StopMonitoringDelivery: [StopMonitoring]?
        }
        struct StopMonitoring: Decodable {
            struct Failure: Decodable {}
            let ErrorCondition: Failure?
            let Status: Bool?
            let ResponseTimestamp: String?
            let MonitoredStopVisit: [Visit]?
        }
        struct Visit: Decodable {
            let RecordedAtTime: String?
            let MonitoredVehicleJourney: Journey?
        }
        struct Journey: Decodable {
            let Monitored: Bool?
            let DestinationName: String?
            let MonitoredCall: Call?
        }

        struct Call: Decodable {
            let ExpectedDepartureTime: String?
            let ExpectedArrivalTime: String?
            let AimedArrivalTime: String?
            let Extensions: CallExtensions?
        }

        struct CallExtensions: Decodable { let Distances: Distances? }
        struct Distances: Decodable { let StopsFromCall: Int? }
    }
}
