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
        let direction: String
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
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForResource = 12
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            guard let data = try? await proxy.busArrivals(line: line, stopID: stop.id, session: session),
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
        let feed = ProtobufReader(data)
        guard let timestamp = feed.message(1)?.date(3) else { return .unavailable }
        var predictions = [Prediction]()
        var entities = feed
        while let entity = entities.nextMessage(2) {
            guard !Task.isCancelled else { return .unavailable }
            guard entity.number(2) != 1, var update = entity.message(3),
                  let trip = update.message(1), let route = trip.text(5),
                  MTARealtimeService.baseRoute(route) == line,
                  ![3, 7].contains(trip.number(4) ?? 0) else { continue }
            var boarding: Date?
            while let call = update.nextMessage(2) {
                guard ![1, 2].contains(call.number(5) ?? 0),
                      let platform = call.text(4), let suffix = platform.last, "NS".contains(suffix) else { continue }
                let station = String(platform.dropLast())
                if station == stop {
                    boarding = call.message(3)?.date(2) ?? call.message(2)?.date(2)
                } else if let boarding {
                    if boarding > now, let name = names[station] {
                        predictions.append(Prediction(line: route, direction: name, time: boarding))
                    }
                    break
                }
            }
        }
        return Board.received(timestamp, predictions).current(at: now)
    }

    // StopMonitoring is scoped to one line and physical stop by the existing proxy.
    // AimedArrivalTime is scheduled, so never use it on this board.
    static func busBoard(_ data: Data, line: String, now: Date) -> Board {
        typealias Object = [String: Any]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        func date(_ value: Any?) -> Date? {
            guard let raw = value as? String else { return nil }
            return fractional.date(from: raw) ?? plain.date(from: raw)
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let siri = root["Siri"] as? Object, let delivery = siri["ServiceDelivery"] as? Object,
              let monitor = (delivery["StopMonitoringDelivery"] as? [Object])?.first,
              monitor["ErrorCondition"] == nil, monitor["Status"] as? Bool != false,
              var timestamp = date(monitor["ResponseTimestamp"] ?? delivery["ResponseTimestamp"]),
              let visits = monitor["MonitoredStopVisit"] as? [Object] else { return .unavailable }
        var predictions = [Prediction]()
        for visit in visits {
            guard let journey = visit["MonitoredVehicleJourney"] as? Object,
                  journey["Monitored"] as? Bool != false,
                  let destination = journey["DestinationName"] as? String, !destination.isEmpty,
                  let call = journey["MonitoredCall"] as? Object,
                  let time = date(call["ExpectedDepartureTime"]) ?? date(call["ExpectedArrivalTime"]) else { continue }
            if let recorded = date(visit["RecordedAtTime"]) { timestamp = min(timestamp, recorded) }
            predictions.append(Prediction(line: line, direction: destination, time: time))
        }
        return Board.received(timestamp, predictions).current(at: now)
    }
}

// Singular lookups leave the cursor intact because protobuf field order is arbitrary.
private extension ProtobufReader {
    mutating func nextMessage(_ tag: Int) -> ProtobufReader? {
        while let field = nextField() {
            if field.number == tag, case .bytes(let range) = field.value { return reader(for: range) }
        }
        return nil
    }

    func message(_ tag: Int) -> ProtobufReader? {
        var copy = self
        return copy.nextMessage(tag)
    }

    func number(_ tag: Int) -> UInt64? {
        var copy = self
        while let field = copy.nextField() {
            if field.number == tag, case .varint(let value) = field.value { return value }
        }
        return nil
    }

    func date(_ tag: Int) -> Date? {
        number(tag).map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    func text(_ tag: Int) -> String? {
        guard let value = message(tag) else { return nil }
        return string(value.index..<value.end)
    }
}
