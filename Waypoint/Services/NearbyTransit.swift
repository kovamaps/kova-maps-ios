import CoreLocation
import Foundation

enum NearbyTransit {
    struct Stop: Identifiable, Hashable {
        let id: String
        let name: String
        let meters: Int
        let lines: [String]
        let bus: Bool
    }

    struct Prediction: Hashable {
        let line: String
        enum Destination: Hashable {
            case nextStop(String)
            case toward(String)
        }
        /// Nil when the feed names none: Kova's proxy sends no bus destinations.
        let destination: Destination?
        let time: Date
    }

    enum Board: Equatable {
        case unavailable, unconfigured, stale
        case received(Date, [Prediction])

        func current(at now: Date) -> Board {
            guard case let .received(timestamp, predictions) = self else { return self }
            guard timestamp.timeIntervalSince(now) <= 60 else { return .unavailable }
            guard now.timeIntervalSince(timestamp) <= MTARealtimeService.staleAfter else { return .stale }
            return .received(timestamp, predictions.filter { $0.time > now }.sorted { $0.time < $1.time })
        }
    }

    @concurrent static func stops(near center: CLLocationCoordinate2D, bus: Bool) async -> [Stop] {
        let origin = CLLocation(latitude: center.latitude, longitude: center.longitude)
        func candidate(_ id: String, _ name: String, _ coordinate: CLLocationCoordinate2D, _ lines: [String]) -> Stop? {
            let distance = origin.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
            guard distance <= 1200, !lines.isEmpty else { return nil }
            return Stop(id: id, name: name, meters: Int(distance.rounded()), lines: lines, bus: bus)
        }
        let nearby = bus
            ? MTASubwayData.busStops.compactMap { candidate($0.id, $0.name, $0.coordinate, $0.routes) }
            : MTASubwayData.boardingStations.compactMap { candidate($0.id, $0.name, $0.coordinate, $0.lines) }
        return Array(nearby.sorted { ($0.meters, $0.id) < ($1.meters, $1.id) }.prefix(12))
    }

    @concurrent static func load(stop: Stop, line: String, proxy: GoogleProxy? = .shared) async -> Board {
        guard !Task.isCancelled, stop.lines.contains(line) else { return .unavailable }
        if stop.bus {
            guard let proxy, MTABusRealtimeService.canFetch(with: proxy) else { return .unconfigured }
            guard let answer = await MTABusRealtimeService.fetch(proxy: proxy, line: line, stopID: stop.id),
                  !Task.isCancelled else { return .unavailable }
            return busBoard(answer.data, line: line, now: Date())
        }
        guard let url = MTARealtimeService.feedURL(routeID: line),
              let data = await MTARealtimeService.fetch(url), !Task.isCancelled else { return .unavailable }
        let names = Dictionary(uniqueKeysWithValues: MTASubwayData.boardingStations.map { ($0.id, $0.name) })
        return subwayBoard(data, line: line, stop: stop.id, now: Date(), names: names)
    }

    // A board has no exit station. Use the next served stop on each actual trip,
    // including express trips and short turns, instead of guessing a terminus.
    static func subwayBoard(_ data: Data, line: String, stop: String, now: Date, names: [String: String]) -> Board {
        guard let feed = MTARealtimeService.parseTrips(data),
              let timestamp = feed.timestamp else { return .unavailable }
        let base = MTARealtimeService.baseRoute(line)
        let predictions = feed.trips.compactMap { trip -> Prediction? in
            guard MTARealtimeService.baseRoute(trip.line) == base,
                  let ride = trip.departure(boarding: stop), let name = names[ride.nextStation] else { return nil }
            return Prediction(line: trip.line, destination: .nextStop(name), time: ride.board)
        }
        return Board.received(timestamp, predictions).current(at: now)
    }

    // StopMonitoring is scoped to one line and physical stop by the request. Two shapes reach
    // here: Bus Time's full SIRI reply (direct, the default) and the proxy's trimmed one
    // (`KOVA_SERVICE_ROUTE = proxy`), which may keep only each call's expected and aimed arrival.
    // AimedArrivalTime is scheduled, so never use it on this board.
    static func busBoard(_ data: Data, line: String, now: Date) -> Board {
        let dates = MTABusRealtimeService.BusDates()
        guard let delivery = MTABusRealtimeService.delivery(from: data),
              let monitor = delivery.StopMonitoringDelivery?.first,
              !monitor.hasError, monitor.Status != false else { return .unavailable }
        let visits = monitor.MonitoredStopVisit ?? []
        // An older proxy drops ResponseTimestamp and RecordedAtTime and shares an answer for at
        // most 30 s, so without either the fetch time stands in for the reply's.
        let timestamp = dates.parse(monitor.ResponseTimestamp ?? delivery.ResponseTimestamp)
            ?? visits.compactMap { dates.parse($0.RecordedAtTime) }.max()
            ?? now
        var predictions = [Prediction]()
        var unreadable = 0, stale = 0
        for visit in visits {
            guard let journey = visit.MonitoredVehicleJourney, let call = journey.MonitoredCall else {
                unreadable += 1
                continue
            }
            // An untracked bus, or one with only its schedule, has no live departure to show.
            guard journey.Monitored != false else { continue }
            guard let time = dates.parse(call.ExpectedDepartureTime) ?? dates.parse(call.ExpectedArrivalTime) else {
                if dates.parse(call.AimedArrivalTime) == nil { unreadable += 1 }
                continue
            }
            // A bus that hasn't reported its position lately is dropped on its own; the others stay.
            if let recorded = dates.parse(visit.RecordedAtTime),
               timestamp.timeIntervalSince(recorded) > MTARealtimeService.staleAfter {
                stale += 1
                continue
            }
            let destination = journey.DestinationName?.value.map(Prediction.Destination.toward)
            predictions.append(Prediction(line: line, destination: destination, time: time))
        }
        if predictions.isEmpty, !visits.isEmpty {
            // Buses were listed but none could be read: that's not "nothing due".
            if unreadable == visits.count { return .unavailable }
            if stale > 0, stale + unreadable == visits.count { return .stale }
        }
        return Board.received(timestamp, predictions).current(at: now)
    }
}
