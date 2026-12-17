import Foundation
import OSLog

/// Live bus arrivals from MTA Bus Time (SIRI).
///
/// Buses don't ride the GTFS-Realtime feeds the subway uses — the MTA runs them on SIRI, a
/// different protocol with a different shape, which is why wiring buses into the subway realtime
/// path would have produced wrong times rather than no times.
///
/// Bus Time needs a key, which stays on Kova's server: requests go through the proxy's
/// `POST /mta/bus-arrivals` (`GoogleProxy.busArrivals`), which adds it. Without the proxy (no
/// Supabase configured) or when it can't answer, the service stays silent and bus rides keep
/// their scheduled times, rather than showing an error for something the rider can't act on.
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
    var isConfigured: Bool { proxy != nil }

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

    func load(line: String, boardingStopID: String) async {
        guard let proxy else { return }

        let key = "\(line)|\(boardingStopID)"
        if key == lastKey, Date().timeIntervalSince(lastFetch) < 45 { return }
        let request = beginRequest(key: key)

        // The proxy namespaces the line by operator (`MTA NYCT_<line>`) and adds the key.
        guard let data = try? await proxy.busArrivals(line: line, stopID: boardingStopID) else {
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
        guard let feed = try? JSONDecoder().decode(SiriFeed.self, from: data) else { return nil }

        let visits = feed.Siri.ServiceDelivery.StopMonitoringDelivery?
            .flatMap { $0.MonitoredStopVisit ?? [] } ?? []

        let formatter = Formatters.iso8601FractionalSeconds
        let plain = Formatters.iso8601

        return visits.compactMap { visit -> Arrival? in
            let journey = visit.MonitoredVehicleJourney
            let call = journey?.MonitoredCall
            guard let raw = call?.ExpectedArrivalTime ?? call?.AimedArrivalTime,
                  let date = formatter.date(from: raw) ?? plain.date(from: raw),
                  date > now.addingTimeInterval(-60) else { return nil }
            return Arrival(time: date, stopsAway: call?.Extensions?.Distances?.StopsFromCall)
        }
        .sorted { $0.time < $1.time }
    }

    // MARK: Wire format

    fileprivate struct SiriFeed: Decodable {
        let Siri: SiriBody

        struct SiriBody: Decodable { let ServiceDelivery: Delivery }
        struct Delivery: Decodable { let StopMonitoringDelivery: [StopMonitoring]? }
        struct StopMonitoring: Decodable { let MonitoredStopVisit: [Visit]? }
        struct Visit: Decodable { let MonitoredVehicleJourney: Journey? }
        struct Journey: Decodable { let MonitoredCall: Call? }

        struct Call: Decodable {
            let ExpectedArrivalTime: String?
            let AimedArrivalTime: String?
            let Extensions: CallExtensions?
        }

        struct CallExtensions: Decodable { let Distances: Distances? }
        struct Distances: Decodable { let StopsFromCall: Int? }
    }
}
