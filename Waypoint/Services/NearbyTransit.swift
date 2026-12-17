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
        let destination: Destination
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
            guard let proxy else { return .unconfigured }
            guard let data = await MTABusRealtimeService.fetch(proxy: proxy, line: line, stopID: stop.id),
                  !Task.isCancelled else { return .unavailable }
            return busBoard(data, line: line, now: Date())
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

    // StopMonitoring is scoped to one line and physical stop by the existing proxy.
    // AimedArrivalTime is scheduled, so never use it on this board.
    static func busBoard(_ data: Data, line: String, now: Date) -> Board {
        let dates = MTABusRealtimeService.BusDates()
        guard let delivery = MTABusRealtimeService.delivery(from: data),
              let monitor = delivery.StopMonitoringDelivery?.first,
              monitor.ErrorCondition == nil, monitor.Status != false,
              var timestamp = dates.parse(monitor.ResponseTimestamp ?? delivery.ResponseTimestamp),
              let visits = monitor.MonitoredStopVisit else { return .unavailable }
        var predictions = [Prediction]()
        for visit in visits {
            guard let journey = visit.MonitoredVehicleJourney, journey.Monitored != false,
                  let destination = journey.DestinationName, !destination.isEmpty,
                  let call = journey.MonitoredCall,
                  let time = dates.parse(call.ExpectedDepartureTime) ?? dates.parse(call.ExpectedArrivalTime) else { continue }
            if let recorded = dates.parse(visit.RecordedAtTime) { timestamp = min(timestamp, recorded) }
            predictions.append(Prediction(line: line, destination: .toward(destination), time: time))
        }
        return Board.received(timestamp, predictions).current(at: now)
    }
}
