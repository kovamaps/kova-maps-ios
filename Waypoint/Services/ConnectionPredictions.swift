import Foundation

/// Use the timetable only to identify a train the first time. A delay can move the
/// same trip outside that window, or put a different train in its original slot.
struct ConnectionPredictions: Sendable {
    struct Match: Sendable {
        let board: Date
        let arrival: Date?
        let asOf: Date
        var identity: String?

        func current(at now: Date) -> Bool {
            Self.isFresh(asOf, at: now)
        }

        static func isFresh(_ stamp: Date, at now: Date) -> Bool {
            (-30...MTARealtimeService.staleAfter).contains(now.timeIntervalSince(stamp))
        }
    }

    // Keep identity separate from freshness. A stale prediction cannot supply a
    // margin, but a later feed can still identify the train after boarding.
    private struct Pin: Sendable {
        let identity: String
        let board: Date
    }

    private var pins: [UUID: Pin] = [:]
    private var matches: [UUID: Match] = [:]

    subscript(id: UUID) -> Match? { matches[id] }

    private struct Request: Sendable {
        let id: UUID
        let line: String
        let boarding: String
        let exit: String
        let scheduled: Date
    }

    private mutating func update(_ request: Request, from feed: MTARealtimeService.TripFeed, now: Date) {
        let id = request.id
        let previous = matches[id]
        guard let stamp = feed.timestamp, Match.isFresh(stamp, at: now),
              stamp >= (previous?.asOf ?? .distantPast) else { return }

        let pin = pins[id]
        let line = MTARealtimeService.baseRoute(request.line)
        var candidate: Match?
        for trip in feed.trips {
            if let pin {
                guard trip.identity == pin.identity else { continue }
                // An explicit withdrawal supersedes even a fresh estimate. A missing
                // train or a missing passed platform alone is not a withdrawal.
                if trip.cancelled || !trip.assigned || trip.stops.contains(where: {
                    !$0.usable && ($0.station == request.boarding || $0.station == request.exit)
                }) {
                    matches[id] = nil
                    return
                }
            }
            guard MTARealtimeService.baseRoute(trip.line) == line,
                  let ride = trip.ride(boarding: request.boarding, exit: request.exit, priorBoard: pin?.board),
                  pin != nil || abs(ride.board.timeIntervalSince(request.scheduled)) <= 120 else { continue }
            guard candidate == nil, ride.hasDeparture else { return }
            candidate = Match(board: ride.board, arrival: ride.arrival, asOf: stamp, identity: trip.identity)
        }
        guard let candidate else { return }
        // A partial update can repeat the board time but omit the exit time.
        // Preserve that last arrival without giving it a new timestamp.
        if candidate.arrival == nil, previous?.arrival != nil, previous?.board == candidate.board { return }
        matches[id] = candidate
        if let identity = candidate.identity { pins[id] = Pin(identity: identity, board: candidate.board) }
    }

    static func load(_ route: RouteOption, previous: Self = .init(), now: Date = Date(),
                     fetch: @Sendable @escaping (URL) async -> Data? = MTARealtimeService.fetch) async -> Self {
        guard route.transitSteps.count > 1, !Task.isCancelled else { return Self() }
        var groups: [URL: [Request]] = [:]
        var result = Self()
        for (index, step) in route.transitSteps.enumerated() {
            let last = previous[step.id]
            // Keep a recent exit during the walk without refreshing its timestamp.
            if last?.current(at: now) == true { result.matches[step.id] = last }
            result.pins[step.id] = previous.pins[step.id]
            let inbound = index + 1 < route.transitSteps.count
            let arrival = last?.arrival ?? MapboxConnectionLab.date(step.arrivalISO)
            let onboard = inbound && (arrival ?? .distantPast) > now
            guard step.usesMTAData, (step.vehicle.uppercased().contains("SUBWAY") || step.vehicle.uppercased().contains("METRO")),
                  let scheduled = MapboxConnectionLab.date(step.departureISO),
                  scheduled.timeIntervalSince(now) <= 3600,
                  scheduled.timeIntervalSince(now) >= -120 || (last?.board ?? .distantPast) > now || onboard,
                  let line = MTASubwayData.routeID(for: step.displayLine),
                  let url = MTARealtimeService.feedURL(routeID: line),
                  let stops = MTASubwayData.connectionStations(line: line, from: step.departureStop,
                                                               to: step.arrivalStop) else { continue }
            groups[url, default: []].append(Request(id: step.id, line: line, boarding: stops.boarding,
                                                    exit: stops.exit, scheduled: scheduled))
        }

        return await withTaskGroup(of: (URL, MTARealtimeService.TripFeed?).self) { group in
            for url in groups.keys {
                group.addTask {
                    guard !Task.isCancelled, let data = await fetch(url), !Task.isCancelled else { return (url, nil) }
                    return (url, MTARealtimeService.parseTrips(data))
                }
            }
            for await (url, feed) in group {
                guard let feed, !Task.isCancelled else { continue }
                for request in groups[url, default: []] {
                    result.update(request, from: feed, now: now)
                }
            }
            return Task.isCancelled ? Self() : result
        }
    }
}
