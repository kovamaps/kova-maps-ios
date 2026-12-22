import CoreLocation
import Foundation
import OSLog

/// Puts a driving route from Apple onto the roads the map draws.
///
/// Routes come from Apple (MapKit) and are drawn on Mapbox's map, which is built from different
/// road data. Almost everywhere the two agree to a few metres. On a divided highway they can
/// disagree about where each carriageway is: on Florida's Turnpike near US-27 (seen 2026-11-18)
/// Apple's line ran 20 m to the left for 2.4 km, which on Mapbox's map is the carriageway coming
/// the other way. The dot is matched to the route, so the car was drawn on the wrong side of the
/// highway too, a picture that tells a driver to cross into oncoming traffic.
///
/// Mapbox Map Matching walks the same route over Mapbox's own road graph, which knows which way
/// each carriageway runs, so the line lands on the side the car is really driving. Each stretch
/// is checked against Apple's before it is used, and wherever the match is doubtful, the request
/// fails or there is no network, Apple's line is kept as it was.
enum RouteRoadMatcher {
    private static let log = Logger(subsystem: "com.danielguzman.waypoint", category: "RouteRoadMatcher")

    /// Map Matching takes at most 100 coordinates per request.
    nonisolated static let maxCoordinates = 100
    /// Samples along Apple's line, about this far apart, plus every corner.
    nonisolated static let sampleSpacing: CLLocationDistance = 150
    /// How far Mapbox may look from each sample for a road. Wider than the gap between two
    /// carriageways, so the matcher can choose the right one; the checks below keep it honest.
    nonisolated static let searchRadius: CLLocationDistance = 35
    /// A matched stretch may stray this far from Apple's line and no more.
    /// Under navigation's 45 m off-route distance, so a road this far off is never taken for
    /// the route while the car drives past it on the real one.
    nonisolated static let maxDeviation: CLLocationDistance = 30
    /// A turn Apple describes must be on the matched line, this close.
    nonisolated static let maneuverTolerance: CLLocationDistance = 25
    /// Two stretches' ends where they meet may be this far apart and no more.
    nonisolated static let maxJoinGap: CLLocationDistance = 5
    /// Over any `windowLength` of Apple's line the match may run this much further.
    nonisolated static let maxWindowExcess: CLLocationDistance = 40
    nonisolated static let windowLength: CLLocationDistance = 200
    /// Requests in flight at once for one route.
    nonisolated static let maxConcurrentRequests = 6
    /// The whole matching may take this long before Apple's line is used as it is.
    nonisolated static let timeout: TimeInterval = 4

    private static let token: String = Bundle.main.object(forInfoDictionaryKey: "MBXAccessToken") as? String ?? ""

    /// Each route with its line on Mapbox's roads where that could be done safely.
    /// Which routes of an answer to match, so no requests go on routes nobody will see.
    enum Scope: Sendable {
        /// Every alternative: they are all drawn when planning.
        case all
        /// The first only, within `budget` seconds: a reroute takes the first and is in a hurry.
        case firstOnly(budget: TimeInterval)
        /// None: compared on time only (the faster-route check); the one used is matched later.
        case none
    }

    static func matched(_ routes: [RouteOption], scope: Scope = .all) async -> [RouteOption] {
        let indices: [Int], budget: TimeInterval
        switch scope {
        case .all: indices = Array(routes.indices); budget = timeout
        case let .firstOnly(seconds): indices = routes.isEmpty ? [] : [0]; budget = seconds
        case .none: return routes
        }
        return await withTaskGroup(of: (Int, RouteOption).self) { group in
            for index in indices {
                let route = routes[index]
                group.addTask { (index, await matched(route, budget: budget)) }
            }
            var out = routes
            for await (index, route) in group { out[index] = route }
            return out
        }
    }

    /// - Parameter skippingBefore: an index into `route.coordinates` (the car's progress on a
    ///   retry): stretches wholly behind it are not requested on a first try. A retry asks for
    ///   the whole waiting run, behind the car as well, so the run can join up.
    static func matched(_ route: RouteOption, budget: TimeInterval, skippingBefore: Int = 0) async -> RouteOption {
        guard RemoteFlags.allows(.routeRoadMatching), !token.isEmpty, !token.hasPrefix("$(") else { return route }
        let token = Self.token
        return await matched(route, budget: budget, skippingBefore: skippingBefore) { points in
            await fetch(points, token: token)
        }
    }

    /// The same, with the request for one stretch supplied (tests stand in for Mapbox here).
    static func matched(_ route: RouteOption, budget: TimeInterval, skippingBefore: Int = 0,
                        fetching: @escaping @Sendable ([CLLocationCoordinate2D]) async -> Outcome) async -> RouteOption {
        // Points added along long straights first, so the matcher has a sample every
        // `sampleSpacing` and not only Apple's vertices, which can be kilometres apart.
        let (original, newIndex) = Self.densifiedKeepingVertices(route.coordinates, every: sampleSpacing)
        guard original.count > 1 else { return route }
        // Stops are where legs join and where the trip pauses: each one ends a stretch, and is
        // put back on the new line by `replacingCoordinates`.
        let stops = Set(route.stopIndices.filter { newIndex.indices.contains($0) }.map { newIndex[$0] })
        let samples = Array(Set(Self.samples(of: original)).union(stops)).sorted()
        let chunks = Self.chunks(of: samples, breakingAt: stops)
        let behind = newIndex.indices.contains(skippingBefore) ? newIndex[skippingBefore] : 0
        var alongOriginal = [0.0]
        for (a, b) in zip(original, original.dropFirst()) { alongOriginal.append(alongOriginal[alongOriginal.count - 1] + distance(a, b)) }
        func span(_ chunk: [Int]) -> ClosedRange<Double> {
            alongOriginal[chunk.first ?? 0]...alongOriginal[chunk.last ?? 0]
        }
        // A first try asks for everything ahead of the car; a retry for the whole waiting run
        // (behind the car too, with 200 m to spare and one neighbour each side).
        let waiting = route.roadMatchPendingSpans
        // The stretch just behind the car is asked for too: if it were left as it is and did not
        // line up with the car's own, the join check would undo the car's stretch for good.
        let firstAhead = chunks.firstIndex { ($0.last ?? 0) > behind } ?? chunks.count
        var wantedSet = Set<Int>()
        if !route.roadMatchPending || waiting.isEmpty {
            // First try: everything ahead of the car.
            wantedSet.formUnion(chunks.indices.filter { $0 >= firstAhead - 1 })
        } else {
            // A retry: the whole waiting run, behind the car as well as ahead. A run is waiting
            // together because its stretches only join each other; leaving the part the car has
            // already reached as it was would make the stretch ahead give way at that join.
            // A run that ends behind the car is no longer worth a swap (each clears the traffic
            // colours); only runs still reaching the road ahead are asked for.
            let carAt = alongOriginal[min(behind, alongOriginal.count - 1)]
            let live = waiting.filter { $0.upperBound + 200 >= carAt }
            for index in chunks.indices {
                let s = span(chunks[index])
                guard live.contains(where: { $0.lowerBound - 200 <= s.upperBound && s.lowerBound <= $0.upperBound + 200 }) else { continue }
                // And one neighbour each side, so where the run meets the line already there,
                // the stretch across the join is asked for again too.
                wantedSet.formUnion([index - 1, index, index + 1].filter { chunks.indices.contains($0) })
            }
        }
        // The stretch just behind the car, always.
        if chunks.indices.contains(firstAhead - 1) { wantedSet.insert(firstAhead - 1) }
        // The road ahead first, nearest first, then what is behind: if time runs out, it is the
        // stretches the car has passed that go without.
        let wanted = wantedSet.sorted { a, b in
            let aAhead = a >= firstAhead - 1, bAhead = b >= firstAhead - 1
            return aAhead != bAhead ? aAhead : (aAhead ? a < b : a > b)
        }
        let outcomes = await fetchAll(wanted.map { chunks[$0].map { original[$0] } }, budget: budget, fetching: fetching)
        var pieces = [[CLLocationCoordinate2D]?](repeating: nil, count: chunks.count)
        // Pending: a stretch that got no answer (no network, timed out, rate limited).
        // One Mapbox answered and the checks refused will not change on asking again.
        var failed = Set<Int>()
        for (n, index) in wanted.enumerated() {
            switch outcomes[n] {
            case let .matched(line)?: pieces[index] = line
            case .refused?: break
            case .failed?, nil: failed.insert(index)
            }
        }
        let maneuvers = route.steps.compactMap(\.startCoordinate)
        let assembly = assembleDetailed(original: original, chunks: chunks, pieces: pieces, maneuvers: maneuvers)
        let assembled = assembly.line
        // What waits for a retry: each stretch that got no answer, together with the run of
        // neighbours whose good matches were given up only because they could not join it.
        // They are asked for again together, so they can join each other next time.
        var waitingChunks = failed
        for index in failed {
            var left = index - 1
            while left >= 0, assembly.passed[left], !assembly.used[left] { waitingChunks.insert(left); left -= 1 }
            var right = index + 1
            while right < chunks.count, assembly.passed[right], !assembly.used[right] { waitingChunks.insert(right); right += 1 }
        }
        // In metres along the line handed back, which is what the retry will measure against.
        var pendingSpans: [ClosedRange<Double>] = []
        for index in waitingChunks.sorted() {
            guard let s = assembly.spans[index] else { continue }
            if let last = pendingSpans.last, last.upperBound >= s.lowerBound - 1 {
                pendingSpans[pendingSpans.count - 1] = last.lowerBound...max(last.upperBound, s.upperBound)
            } else {
                pendingSpans.append(s)
            }
        }
        let pending = !pendingSpans.isEmpty
        var result = route
        var replaced = false
        if assembled.count > 1, assembled != original, assembled != route.coordinates,
           let moved = route.replacingCoordinates(with: assembled) {
            result = moved
            replaced = true
        }
        if !replaced {
            // The route keeps its own line, so the waiting stretches are measured along that.
            pendingSpans = waitingChunks.sorted().map { span(chunks[$0]) }
        }
        result.roadMatchPending = pending
        // Measured along `assembled`. `replacingCoordinates` only inserts turn and stop points
        // on the line, which adds no length, so they hold for the route handed back.
        result.roadMatchPendingSpans = pendingSpans
        if pending { log.info("Route matching: stretches left as Apple's for now") }
        return result
    }

    // MARK: Pure steps (tested)

    /// Points along `line` about `sampleSpacing` apart, with every vertex where the line turns
    /// by more than 30 degrees, and always the first and last.
    nonisolated static func samples(of line: [CLLocationCoordinate2D]) -> [Int] {
        guard line.count > 2 else { return Array(line.indices) }
        var picked = [0]
        var travelled = 0.0
        for index in 1..<line.count {
            travelled += distance(line[index - 1], line[index])
            var turns = false
            if index < line.count - 1 {
                let before = bearing(line[index - 1], line[index]), after = bearing(line[index], line[index + 1])
                turns = abs((after - before + 540).truncatingRemainder(dividingBy: 360) - 180) > 30
            }
            // Taken before the next gap would carry it past the spacing, so no two samples are
            // further apart than `sampleSpacing` on a line already densified to that.
            let next = index < line.count - 1 ? distance(line[index], line[index + 1]) : 0
            if travelled + next > sampleSpacing || turns || index == line.count - 1 {
                picked.append(index)
                travelled = 0
            }
        }
        return picked
    }

    /// Runs of samples, at most `maxCoordinates` each, every run starting where the last ended.
    nonisolated static func chunks(of samples: [Int], breakingAt stops: Set<Int> = []) -> [[Int]] {
        guard samples.count > 1 else { return [] }
        var out: [[Int]] = []
        var start = 0
        while start < samples.count - 1 {
            var end = min(start + maxCoordinates - 1, samples.count - 1)
            if let stop = samples[(start + 1)...end].firstIndex(where: { stops.contains($0) }), stop < end { end = stop }
            out.append(Array(samples[start...end]))
            start = end
        }
        return out
    }

    /// Apple's line with each stretch that matched well replaced by Mapbox's. A stretch keeps
    /// Apple's vertices when its match is missing or fails `accepts`.
    ///
    /// A matched stretch is used whole, its own ends included: Apple's end point may be the very
    /// point that sits across the median, and putting it back drew a kink over to the wrong side
    /// at every join. Two matched neighbours both end on the matcher's place for their shared
    /// sample, so they meet on the right carriageway.
    nonisolated static func assemble(original: [CLLocationCoordinate2D], samples: [Int], chunks: [[Int]],
                                     pieces: [[CLLocationCoordinate2D]?],
                                     maneuvers: [CLLocationCoordinate2D] = []) -> [CLLocationCoordinate2D] {
        assembleDetailed(original: original, chunks: chunks, pieces: pieces, maneuvers: maneuvers).line
    }

    /// What `assemble` built: the line, whether each stretch's match passed its own checks,
    /// whether it was used, and where each stretch lies along the line, in metres.
    struct Assembly {
        var line: [CLLocationCoordinate2D]
        var passed: [Bool]
        var used: [Bool]
        var spans: [ClosedRange<Double>?]
    }

    nonisolated static func assembleDetailed(original: [CLLocationCoordinate2D], chunks: [[Int]],
                                             pieces: [[CLLocationCoordinate2D]?],
                                             maneuvers: [CLLocationCoordinate2D] = []) -> Assembly {
        let apples: [[CLLocationCoordinate2D]] = chunks.map { chunk in
            guard let first = chunk.first, let last = chunk.last, last > first else { return [] }
            return Array(original[first...last])
        }
        // Each stretch on its own: matched if its match passes every check.
        let passed: [Bool] = apples.indices.map { index in
            guard apples[index].count > 1, index < pieces.count, let matched = pieces[index] else { return false }
            // The turns Apple will announce on this stretch must lie on the matched line.
            let turnsHere = maneuvers.filter { distance(from: $0, to: apples[index]) <= 5 }
            return accepts(matched, against: apples[index], maneuvers: turnsHere)
        }
        var useMatch = passed
        func piece(_ index: Int) -> [CLLocationCoordinate2D] {
            useMatch[index] ? (pieces[index] ?? apples[index]) : apples[index]
        }
        // Then the joins. Two stretches meet where they share a sample; if their ends there are
        // more than `maxJoinGap` apart, joining them would draw a straight line between, which
        // beside a stretch kept as Apple's can cross the median. The matched side gives way
        // (both, if both were matched) until every join is tight: the line is then either the
        // map's roads or Apple's, never a jump from one to the other.
        var changed = true
        while changed {
            changed = false
            for index in 0..<max(0, apples.count - 1) where !apples[index].isEmpty && !apples[index + 1].isEmpty {
                guard let end = piece(index).last, let start = piece(index + 1).first,
                      distance(end, start) > maxJoinGap else { continue }
                if useMatch[index] { useMatch[index] = false; changed = true }
                if useMatch[index + 1] { useMatch[index + 1] = false; changed = true }
            }
        }
        var out: [CLLocationCoordinate2D] = []
        var spans = [ClosedRange<Double>?](repeating: nil, count: apples.count)
        var travelled = 0.0
        for index in apples.indices where !apples[index].isEmpty {
            let next = piece(index)
            let start = travelled
            if let previous = out.last, let head = next.first, distance(previous, head) <= maxJoinGap {
                // The head is dropped: the line runs from `previous` straight to the next point.
                if next.count > 1 { travelled += distance(previous, next[1]) - distance(head, next[1]) }
                out.append(contentsOf: next.dropFirst())
            } else {
                if let previous = out.last, let head = next.first { travelled += distance(previous, head) }
                out.append(contentsOf: next)
            }
            travelled += length(next)
            spans[index] = start...max(start, travelled)
        }
        return Assembly(line: out, passed: passed, used: useMatch, spans: spans)
    }

    /// A match is used only if:
    /// - it never strays more than `maxDeviation` from Apple's line, and Apple's never strays that
    ///   far from it (nothing skipped, no detour);
    /// - it runs the same way, in the same order: walked along, its place on Apple's line never
    ///   goes back by more than 25 m (no out-and-back, no loop taken twice);
    /// - it is about as long (within 60 m or 5%);
    /// - every turn Apple will announce on the stretch is on it.
    /// The matcher does not cross a one-way the wrong way, so a stretch that passes is Apple's
    /// route on the map's own carriageways. A parallel road 35 m off is refused; one nearer than
    /// that is chosen only if Apple's own line was nearer to it than to the road it means.
    nonisolated static func accepts(_ matched: [CLLocationCoordinate2D], against apple: [CLLocationCoordinate2D],
                                    maneuvers: [CLLocationCoordinate2D] = []) -> Bool {
        guard matched.count > 1, apple.count > 1 else { return false }
        let appleLength = length(apple), matchedLength = length(matched)
        guard appleLength > 0, abs(matchedLength - appleLength) <= max(60, appleLength * 0.05) else { return false }
        let densMatched = densified(matched, every: 20), densApple = densified(apple, every: 20)
        guard densApple.allSatisfy({ distance(from: $0, to: matched) <= maxDeviation }) else { return false }
        var furthest = -Double.infinity
        for point in densMatched {
            // Looked for near where the walk has got to, so a stretch that crosses itself (a
            // cloverleaf) is not read as going backwards.
            let (off, along) = furthest.isFinite
                ? project(point, onto: apple, near: furthest, window: 300)
                : project(point, onto: apple)
            guard off <= maxDeviation, along >= furthest - 25 else { return false }
            furthest = max(furthest, along)
        }
        guard maneuvers.allSatisfy({ distance(from: $0, to: matched) <= maneuverTolerance }) else { return false }
        guard !addsDetour(matched, against: apple) else { return false }
        // No about-turn Apple's line does not make too: a spur into a side street and back stays
        // close and keeps its place along the line, so only its turning gives it away.
        let appleReversals = reversals(in: apple)
        return reversals(in: matched).allSatisfy { turn in appleReversals.contains { distance($0, turn) <= 60 } }
    }

    /// True when, over some `windowLength` of Apple's line, the match runs more than
    /// `maxWindowExcess` further than Apple, or turns through over 150 degrees more: a loop round
    /// a service road or a gentle turnaround, which no single corner or the overall length shows.
    nonisolated static func addsDetour(_ matched: [CLLocationCoordinate2D], against apple: [CLLocationCoordinate2D]) -> Bool {
        let appleLength = length(apple)
        guard appleLength > 0 else { return false }
        // 50 m bins, summed over every run of four: any 200 m, not fixed blocks a detour could
        // straddle.
        let bin = windowLength / 4
        let windows = max(1, Int((appleLength / bin).rounded(.up)))
        func perWindow(_ line: [CLLocationCoordinate2D]) -> (length: [Double], turning: [Double]) {
            var lengths = [Double](repeating: 0, count: windows), turning = [Double](repeating: 0, count: windows)
            let points = densified(line, every: 10)
            var previous: Double?
            var reached = -Double.infinity
            for (a, b) in zip(points, points.dropFirst()) where distance(a, b) > 1 {
                // Walked forward, as in `accepts`, so a stretch that comes back past itself
                // (a U-turn) is not counted twice in the same bins.
                let along = reached.isFinite ? project(a, onto: apple, near: reached, window: 300).along : project(a, onto: apple).along
                reached = max(reached, along)
                let w = min(windows - 1, max(0, Int(along / bin)))
                lengths[w] += distance(a, b)
                let heading = bearing(a, b)
                if let previous { turning[w] += abs((heading - previous + 540).truncatingRemainder(dividingBy: 360) - 180) }
                previous = heading
            }
            return (lengths, turning)
        }
        let m = perWindow(matched), a = perWindow(apple)
        for start in 0..<windows {
            let run = start..<min(windows, start + 4)
            let mLength = run.reduce(0) { $0 + m.length[$1] }, aLength = run.reduce(0) { $0 + a.length[$1] }
            let mTurn = run.reduce(0) { $0 + m.turning[$1] }, aTurn = run.reduce(0) { $0 + a.turning[$1] }
            if mLength > aLength + maxWindowExcess || mTurn > aTurn + 150 { return true }
        }
        return false
    }

    /// Where a line turns back on itself by more than 135 degrees, measured over 10 m pieces.
    nonisolated static func reversals(in line: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        let points = densified(line, every: 10)
        guard points.count > 2 else { return [] }
        var out: [CLLocationCoordinate2D] = []
        var previous: Double?
        var previousPoint = points[0]
        for (a, b) in zip(points, points.dropFirst()) where distance(a, b) > 1 {
            let heading = bearing(a, b)
            if let previous, abs((heading - previous + 540).truncatingRemainder(dividingBy: 360) - 180) > 135 {
                out.append(previousPoint)
            }
            previous = heading
            previousPoint = b
        }
        return out
    }

    /// Metres off `line` and metres along it to the nearest place within `window` metres
    /// (along the line) of `near`; anywhere if nothing is that close.
    nonisolated static func project(_ p: CLLocationCoordinate2D, onto line: [CLLocationCoordinate2D],
                                    near: CLLocationDistance, window: CLLocationDistance)
        -> (off: CLLocationDistance, along: CLLocationDistance) {
        let k = cos(p.latitude * .pi / 180)
        var best = (off: CLLocationDistance.infinity, along: 0.0)
        var travelled = 0.0
        for (a, b) in zip(line, line.dropFirst()) {
            let ax = (a.longitude - p.longitude) * 111_320 * k, ay = (a.latitude - p.latitude) * 111_320
            let bx = (b.longitude - p.longitude) * 111_320 * k, by = (b.latitude - p.latitude) * 111_320
            let vx = bx - ax, vy = by - ay, l = vx * vx + vy * vy, segment = l.squareRoot()
            defer { travelled += segment }
            guard travelled + segment >= near - window, travelled <= near + window else { continue }
            let t = l == 0 ? 0 : max(0, min(1, -(ax * vx + ay * vy) / l))
            let off = ((ax + t * vx) * (ax + t * vx) + (ay + t * vy) * (ay + t * vy)).squareRoot()
            if off < best.off { best = (off, travelled + t * segment) }
        }
        return best.off.isFinite ? best : project(p, onto: line)
    }

    /// Metres off `line` and metres along it to the nearest place.
    nonisolated static func project(_ p: CLLocationCoordinate2D, onto line: [CLLocationCoordinate2D])
        -> (off: CLLocationDistance, along: CLLocationDistance) {
        let k = cos(p.latitude * .pi / 180)
        var best = (off: CLLocationDistance.infinity, along: 0.0)
        var travelled = 0.0
        for (a, b) in zip(line, line.dropFirst()) {
            let ax = (a.longitude - p.longitude) * 111_320 * k, ay = (a.latitude - p.latitude) * 111_320
            let bx = (b.longitude - p.longitude) * 111_320 * k, by = (b.latitude - p.latitude) * 111_320
            let vx = bx - ax, vy = by - ay, l = vx * vx + vy * vy
            let t = l == 0 ? 0 : max(0, min(1, -(ax * vx + ay * vy) / l))
            let off = ((ax + t * vx) * (ax + t * vx) + (ay + t * vy) * (ay + t * vy)).squareRoot()
            if off < best.off { best = (off, travelled + t * l.squareRoot()) }
            travelled += l.squareRoot()
        }
        return best
    }

    // MARK: Network

    nonisolated static func url(for points: [CLLocationCoordinate2D], token: String) -> URL? {
        guard points.count >= 2, points.count <= maxCoordinates else { return nil }
        let path = points.map { String(format: "%.6f,%.6f", $0.longitude, $0.latitude) }.joined(separator: ";")
        var components = URLComponents(string: "https://api.mapbox.com/matching/v5/mapbox/driving/\(path)")
        components?.queryItems = [
            URLQueryItem(name: "geometries", value: "geojson"),
            URLQueryItem(name: "overview", value: "full"),
            // Every sample kept: tidying drops points and lets the match cut across.
            URLQueryItem(name: "tidy", value: "false"),
            URLQueryItem(name: "radiuses", value: Array(repeating: String(Int(searchRadius)), count: points.count).joined(separator: ";")),
            URLQueryItem(name: "access_token", value: token),
        ]
        return components?.url
    }

    private struct Response: Decodable {
        struct Matching: Decodable {
            struct Geometry: Decodable { let coordinates: [[Double]] }
            let geometry: Geometry
            let confidence: Double
        }
        let code: String
        let matchings: [Matching]?
    }

    /// Every stretch's match, at most `maxConcurrentRequests` at a time, all within `timeout`.
    /// At the deadline the requests still out are cancelled and their stretches stay Apple's.
    private static func fetchAll(_ requests: [[CLLocationCoordinate2D]], budget: TimeInterval,
                                 fetching: @escaping @Sendable ([CLLocationCoordinate2D]) async -> Outcome) async -> [Outcome?] {
        enum Event: Sendable { case piece(Int, Outcome), deadline }
        return await withTaskGroup(of: Event.self) { group in
            var pieces = [Outcome?](repeating: nil, count: requests.count)
            group.addTask {
                try? await Task.sleep(for: .seconds(budget))
                return .deadline
            }
            var next = 0
            func launch() {
                guard next < requests.count else { return }
                let index = next, points = requests[index]
                next += 1
                group.addTask { .piece(index, await fetching(points)) }
            }
            for _ in 0..<min(maxConcurrentRequests, requests.count) { launch() }
            var done = 0
            while done < requests.count, let event = await group.next() {
                switch event {
                case .deadline:
                    group.cancelAll()
                    return pieces
                case let .piece(index, piece):
                    pieces[index] = piece
                    done += 1
                    launch()
                }
            }
            group.cancelAll()
            return pieces
        }
    }

    enum Outcome: Sendable {
        /// One unbroken, confident match.
        case matched([CLLocationCoordinate2D])
        /// Mapbox answered, and there is no usable match: asking again won't change it.
        case refused
        /// No answer: network, timeout, rate limit or a server error. Worth asking again.
        case failed
    }

    private static func fetch(_ points: [CLLocationCoordinate2D], token: String) async -> Outcome {
        guard let url = url(for: points, token: token) else { return .refused }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        do {
            let (data, response) = try await MapMatchingSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                // 429 is the rate limit: the fix is off for this stretch, which should be seen.
                log.error("Route matching HTTP \(status, privacy: .public); keeping Apple's line")
                return status == 429 || status >= 500 ? .failed : .refused
            }
            let decoded = try JSONDecoder().decode(Response.self, from: data)
            // Split into several matchings means a gap Mapbox could not join: keep Apple's.
            guard decoded.code == "Ok", let matchings = decoded.matchings, matchings.count == 1,
                  matchings[0].confidence >= 0.2 else { return .refused }
            let line = matchings[0].geometry.coordinates.compactMap { pair -> CLLocationCoordinate2D? in
                pair.count >= 2 ? CLLocationCoordinate2D(latitude: pair[1], longitude: pair[0]) : nil
            }
            return line.count > 1 ? .matched(line) : .refused
        } catch {
            log.info("Route matching failed: \(error.localizedDescription, privacy: .private)")
            return .failed
        }
    }

    // MARK: Geometry

    nonisolated static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        let dLat = (b.latitude - a.latitude) * 111_320
        let dLon = (b.longitude - a.longitude) * 111_320 * cos(a.latitude * .pi / 180)
        return (dLat * dLat + dLon * dLon).squareRoot()
    }

    nonisolated static func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dLat = b.latitude - a.latitude
        let dLon = (b.longitude - a.longitude) * cos(a.latitude * .pi / 180)
        return (atan2(dLon, dLat) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    nonisolated static func length(_ line: [CLLocationCoordinate2D]) -> CLLocationDistance {
        zip(line, line.dropFirst()).reduce(0) { $0 + distance($1.0, $1.1) }
    }

    /// `line` with points added so no gap is over `step`, and where each old vertex now is.
    nonisolated static func densifiedKeepingVertices(_ line: [CLLocationCoordinate2D], every step: CLLocationDistance)
        -> (points: [CLLocationCoordinate2D], newIndex: [Int]) {
        guard let first = line.first else { return ([], []) }
        var out = [first], map = [0]
        for (a, b) in zip(line, line.dropFirst()) {
            let parts = max(1, Int((distance(a, b) / step).rounded(.up)))
            for k in 1..<parts {
                let t = Double(k) / Double(parts)
                out.append(CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                                  longitude: a.longitude + (b.longitude - a.longitude) * t))
            }
            out.append(b)
            map.append(out.count - 1)
        }
        return (out, map)
    }

    nonisolated static func densified(_ line: [CLLocationCoordinate2D], every step: CLLocationDistance) -> [CLLocationCoordinate2D] {
        guard let first = line.first else { return [] }
        var out = [first]
        for (a, b) in zip(line, line.dropFirst()) {
            let parts = max(1, Int(distance(a, b) / step))
            for k in 1...parts {
                let t = Double(k) / Double(parts)
                out.append(CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                                  longitude: a.longitude + (b.longitude - a.longitude) * t))
            }
        }
        return out
    }

    /// Metres from a point to the nearest place on a line.
    nonisolated static func distance(from p: CLLocationCoordinate2D, to line: [CLLocationCoordinate2D]) -> CLLocationDistance {
        guard line.count > 1 else { return line.first.map { distance(p, $0) } ?? .infinity }
        let k = cos(p.latitude * .pi / 180)
        var best = CLLocationDistance.infinity
        for (a, b) in zip(line, line.dropFirst()) {
            let ax = (a.longitude - p.longitude) * 111_320 * k, ay = (a.latitude - p.latitude) * 111_320
            let bx = (b.longitude - p.longitude) * 111_320 * k, by = (b.latitude - p.latitude) * 111_320
            let vx = bx - ax, vy = by - ay, l = vx * vx + vy * vy
            let t = l == 0 ? 0 : max(0, min(1, -(ax * vx + ay * vy) / l))
            best = min(best, ((ax + t * vx) * (ax + t * vx) + (ay + t * vy) * (ay + t * vy)).squareRoot())
        }
        return best
    }
}

extension RouteOption {
    /// The same route drawn along `line`: same id, times and instructions. Each turn and each
    /// stop is put back exactly on the new line, as a vertex of its own, so navigation finds it
    /// where it is and not at the nearest corner of a long straight. Traffic spans index the old
    /// line, so they go until worked out again.
    /// Nil when a turn or stop cannot be put back within `maxDeviation` of where it was, in
    /// order: the route is then used as Apple drew it.
    func replacingCoordinates(with line: [CLLocationCoordinate2D]) -> RouteOption? {
        var copy = self
        var points = line
        enum Anchor { case step(Int), stop(Int) }
        // Anchors in route order: each step's start, and each stop. A step's place in the old
        // line is found walking forward from the last, as navigation does, and a stop's is its
        // own index, so a junction passed twice keeps each visit apart.
        var anchors: [(anchor: Anchor, oldIndex: Int, coordinate: CLLocationCoordinate2D)] = []
        // Where the next step should start: the last one's start plus that step's length (a
        // step's line leads from its start to the next). Two steps at one spot (arriving at a
        // stop, then setting off) share a vertex; the way back past an earlier spot is far on.
        var cumulativeOld = [0.0]
        for (a, b) in zip(coordinates, coordinates.dropFirst()) {
            cumulativeOld.append(cumulativeOld[cumulativeOld.count - 1] + RouteRoadMatcher.distance(a, b))
        }
        var from = 0
        var expectedAlong = 0.0
        for (n, step) in steps.enumerated() {
            guard let start = step.startCoordinate, from < coordinates.count else { continue }
            let slack = max(60, (n > 0 ? steps[n - 1].distanceMeters : 0) * 0.2)
            var best = -1, bestDistance = CLLocationDistance.infinity, bestScore = Double.infinity
            for i in from..<coordinates.count {
                if cumulativeOld[i] > expectedAlong + slack { break }
                guard cumulativeOld[i] >= expectedAlong - slack else { continue }
                let d = RouteRoadMatcher.distance(coordinates[i], start)
                // Of the close ones, the one nearest the expected distance along: on a short
                // turnaround the way out and the way back are both in the window.
                let score = d <= 5 ? d + 0.5 * abs(cumulativeOld[i] - expectedAlong) : 1e9 + d
                if score < bestScore { best = i; bestDistance = d; bestScore = score }
            }
            if best < 0 || bestDistance > RouteRoadMatcher.maxDeviation {
                // Not where its length says: the nearest from here on, as navigation does.
                best = from; bestDistance = .infinity
                for i in from..<coordinates.count {
                    let d = RouteRoadMatcher.distance(coordinates[i], start)
                    if d < bestDistance { best = i; bestDistance = d }
                }
            }
            from = best
            expectedAlong = cumulativeOld[best] + step.distanceMeters
            anchors.append((.step(n), best, start))
        }
        for (n, index) in stopIndices.enumerated() where coordinates.indices.contains(index) {
            anchors.append((.stop(n), index, coordinates[index]))
        }
        let order = anchors.indices.sorted { anchors[$0].oldIndex < anchors[$1].oldIndex }
        func cumulative(_ line: [CLLocationCoordinate2D]) -> [Double] {
            var out = [0.0]
            for (a, b) in zip(line, line.dropFirst()) { out.append(out[out.count - 1] + RouteRoadMatcher.distance(a, b)) }
            return out
        }
        let oldAlong = cumulative(coordinates)
        let scale = (oldAlong.last ?? 0) > 0 ? RouteRoadMatcher.length(line) / oldAlong.last! : 1
        // Recomputed as vertices go in.
        func newAlong() -> [Double] { cumulative(points) }
        var floor = 0
        var newStops = stopIndices
        var stepVertices = [Int?](repeating: nil, count: steps.count)
        for i in order {
            let (anchor, oldIndex, target) = anchors[i]
            // Near the same distance along: the new line is about as long as the old, so this
            // tells the way out from the way back where both pass the same spot.
            let expected = oldAlong[oldIndex] * scale
            let window = (expected - 150)...(expected + 150)
            // Near the expected distance first; if nothing there is close (the line ran longer
            // in one place and shorter in another), the nearest from the last anchor on.
            var found = RouteRoadMatcher.nearestSegmentPoint(target, on: points, from: floor, along: newAlong(), within: window)
            if found.map({ RouteRoadMatcher.distance($0.point, target) > RouteRoadMatcher.maxDeviation }) ?? true {
                found = RouteRoadMatcher.nearestSegmentPoint(target, on: points, from: floor)
            }
            guard let (segment, point) = found,
                  RouteRoadMatcher.distance(point, target) <= RouteRoadMatcher.maxDeviation else { return nil }
            let index: Int
            if RouteRoadMatcher.distance(point, points[segment]) < 0.5 {
                index = segment
            } else if segment + 1 < points.count, RouteRoadMatcher.distance(point, points[segment + 1]) < 0.5 {
                index = segment + 1
            } else {
                points.insert(point, at: segment + 1)
                index = segment + 1
            }
            floor = index
            switch anchor {
            case let .step(n):
                copy.steps[n].startCoordinate = points[index]
                stepVertices[n] = index
            case let .stop(n): newStops[n] = index
            }
        }
        copy.coordinates = points
        copy.stopIndices = newStops
        // Anchors go in in route order and each insert lands after `floor`, so no insert moves
        // an index already taken.
        copy.stepVertexIndices = !steps.isEmpty && stepVertices.allSatisfy({ $0 != nil }) ? stepVertices.compactMap { $0 } : nil
        if !congestionSpans.isEmpty { copy.congestionSpans = [] }
        return copy
    }
}

extension RouteRoadMatcher {
    /// The segment of `line` (counting from vertex `from`) nearest `p`, and the nearest point on it.
    nonisolated static func nearestSegmentPoint(_ p: CLLocationCoordinate2D, on line: [CLLocationCoordinate2D], from: Int,
                                                along: [Double]? = nil, within window: ClosedRange<Double>? = nil)
        -> (segment: Int, point: CLLocationCoordinate2D)? {
        guard line.count > 1, from < line.count - 1 else { return nil }
        let k = cos(p.latitude * .pi / 180)
        var best: (Int, CLLocationCoordinate2D, Double)?
        var bestScore = Double.infinity
        for i in max(0, from)..<(line.count - 1) {
            if let along, let window, along.count == line.count,
               along[i + 1] < window.lowerBound || along[i] > window.upperBound { continue }
            let a = line[i], b = line[i + 1]
            let ax = (a.longitude - p.longitude) * 111_320 * k, ay = (a.latitude - p.latitude) * 111_320
            let bx = (b.longitude - p.longitude) * 111_320 * k, by = (b.latitude - p.latitude) * 111_320
            let vx = bx - ax, vy = by - ay, l = vx * vx + vy * vy
            let t = l == 0 ? 0 : max(0, min(1, -(ax * vx + ay * vy) / l))
            let d = ((ax + t * vx) * (ax + t * vx) + (ay + t * vy) * (ay + t * vy)).squareRoot()
            // In a window, of the places close enough the one nearest the expected distance
            // along wins: a short turnaround puts the way out and the way back both in reach.
            let score: Double
            if let along, let window, along.count == line.count {
                let at = along[i] + t * (along[i + 1] - along[i])
                let centre = (window.lowerBound + window.upperBound) / 2
                // Closeness and position together: the true point on a single pass (small d)
                // keeps it against a vertex nearer the expected distance, and on a turnaround the
                // pass at the right distance along wins (Fable 5.2's round 19 blend).
                score = d <= maxDeviation ? d + 0.5 * abs(at - centre) : 1e9 + d
            } else {
                score = d
            }
            if best == nil || score < bestScore {
                bestScore = score
                best = (i, CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                                  longitude: a.longitude + (b.longitude - a.longitude) * t), d)
            }
            // Without a window: the first visit that is close enough, not a later pass.
            if window == nil, let found = best, found.2 <= maneuverTolerance, d > found.2 + 50 { break }
        }
        return best.map { ($0.0, $0.1) }
    }
}

/// For Mapbox map matching and the road lookups made along a drive: the request URL carries the
/// driven trace (and the access token), so nothing is kept. Ephemeral, with no URL cache and no
/// cookie store: `URLSession.shared` wrote each matched trace into the app's on-disk URL cache,
/// where it outlived the trip and the account that drove it.
enum MapMatchingSession {
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()
}
