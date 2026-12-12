import Foundation

/// Google supplies no MTA trip ID. Require a unique train near the planned boarding
/// time, serving both stations in order. Never substitute the next unrelated train.
enum ConnectionPredictions {
    struct Match: Sendable {
        let board: Date
        let arrival: Date?
        let asOf: Date

        func current(at now: Date) -> Bool {
            (0...MTARealtimeService.staleAfter).contains(now.timeIntervalSince(asOf)) && board > now
        }
    }

    static func match(_ data: Data, line: String, boarding: String, exit: String,
                      scheduled: Date, now: Date) -> Match? {
        guard let parsed = MTARealtimeService.parseRides(data, boarding: boarding, exit: exit),
              let stamp = parsed.feedTimestamp else { return nil }
        let candidates = parsed.rides.filter {
            $0.line == line && abs($0.board.timeIntervalSince(scheduled)) <= 120
        }
        guard candidates.count == 1, let ride = candidates.first, ride.hasDeparture else { return nil }
        let result = Match(board: ride.board, arrival: ride.arrival, asOf: stamp)
        return result.current(at: now) ? result : nil
    }

    static func load(_ routes: [RouteOption],
                     fetch: @Sendable @escaping (URL) async -> Data? = MTARealtimeService.fetch) async -> [UUID: Match] {
        struct Request: Sendable {
            let id: UUID
            let line: String
            let boarding: String
            let exit: String
            let scheduled: Date
        }
        var groups: [URL: [Request]] = [:]
        for route in routes where route.transitSteps.count > 1 {
            for step in route.transitSteps {
                guard !Task.isCancelled, step.usesMTAData, step.vehicle.uppercased() == "SUBWAY",
                      let scheduled = MapboxConnectionLab.date(step.departureISO),
                      (-120...3600).contains(scheduled.timeIntervalSinceNow),
                      let line = MTASubwayData.routeID(for: step.displayLine),
                      let url = MTARealtimeService.feedURL(routeID: line),
                      let stops = MTASubwayData.connectionStations(line: line, from: step.departureStop,
                                                          to: step.arrivalStop) else { continue }
                groups[url, default: []].append(Request(id: step.id, line: line, boarding: stops.boarding,
                                                        exit: stops.exit, scheduled: scheduled))
            }
        }
        return await withTaskGroup(of: [UUID: Match].self) { group in
            for (url, requests) in groups {
                group.addTask {
                    guard !Task.isCancelled, let data = await fetch(url) else { return [:] }
                    var matches: [UUID: Match] = [:]
                    for request in requests where !Task.isCancelled {
                        matches[request.id] = match(data, line: request.line, boarding: request.boarding,
                                                    exit: request.exit, scheduled: request.scheduled, now: Date())
                    }
                    return matches
                }
            }
            var results: [UUID: Match] = [:]
            for await batch in group { results.merge(batch) { _, new in new } }
            return Task.isCancelled ? [:] : results
        }
    }
}
