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
    nonisolated static let maxDeviation: CLLocationDistance = 45
    /// The whole matching may take this long before Apple's line is used as it is.
    nonisolated static let timeout: TimeInterval = 4

    private static let token: String = Bundle.main.object(forInfoDictionaryKey: "MBXAccessToken") as? String ?? ""

    /// Each route with its line on Mapbox's roads where that could be done safely.
    static func matched(_ routes: [RouteOption]) async -> [RouteOption] {
        guard RemoteFlags.allows(.routeRoadMatching), !token.isEmpty, !token.hasPrefix("$(") else { return routes }
        return await withTaskGroup(of: (Int, RouteOption).self) { group in
            for (index, route) in routes.enumerated() {
                group.addTask { (index, await matched(route)) }
            }
            var out = routes
            for await (index, route) in group { out[index] = route }
            return out
        }
    }

    static func matched(_ route: RouteOption) async -> RouteOption {
        let original = route.coordinates
        guard original.count > 1 else { return route }
        // Stops are where legs join and where the trip pauses: each one ends a stretch, so it
        // keeps Apple's exact point and its place on the line.
        let stops = Set(route.stopIndices.filter { original.indices.contains($0) })
        let samples = Array(Set(Self.samples(of: original)).union(stops)).sorted()
        let chunks = Self.chunks(of: samples, breakingAt: stops)
        let token = Self.token
        let pieces: [[CLLocationCoordinate2D]?] = await withTaskGroup(of: (Int, [CLLocationCoordinate2D]?).self) { group in
            for (index, chunk) in chunks.enumerated() {
                let points = chunk.map { original[$0] }
                group.addTask { (index, await fetch(points, token: token)) }
            }
            var pieces = [[CLLocationCoordinate2D]?](repeating: nil, count: chunks.count)
            let deadline = Date().addingTimeInterval(timeout)
            for await (index, piece) in group {
                if Date() < deadline { pieces[index] = piece }
            }
            return pieces
        }
        let assembled = assemble(original: original, samples: samples, chunks: chunks, pieces: pieces)
        guard assembled.count > 1, assembled != original else { return route }
        return route.replacingCoordinates(with: assembled)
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
            if travelled >= sampleSpacing || turns || index == line.count - 1 {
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
    /// Apple's vertices when its match is missing or strays from Apple's line.
    nonisolated static func assemble(original: [CLLocationCoordinate2D], samples: [Int], chunks: [[Int]],
                                     pieces: [[CLLocationCoordinate2D]?]) -> [CLLocationCoordinate2D] {
        var out: [CLLocationCoordinate2D] = []
        for (index, chunk) in chunks.enumerated() {
            guard let first = chunk.first, let last = chunk.last, last > first else { continue }
            let apple = Array(original[first...last])
            var piece = apple
            if index < pieces.count, let matched = pieces[index], accepts(matched, against: apple) {
                // The ends stay Apple's: that is where the route starts, stops and joins the next stretch.
                piece = [apple[0]] + matched.dropFirst().dropLast() + [apple[apple.count - 1]]
            }
            if let previous = out.last, let head = piece.first, distance(previous, head) < 0.5 {
                out.append(contentsOf: piece.dropFirst())
            } else {
                out.append(contentsOf: piece)
            }
        }
        return out
    }

    /// A match is used only if it never strays far from Apple's line, Apple's line never strays
    /// far from it (so it skipped nothing and added no detour), and the two are about as long.
    nonisolated static func accepts(_ matched: [CLLocationCoordinate2D], against apple: [CLLocationCoordinate2D]) -> Bool {
        guard matched.count > 1, apple.count > 1 else { return false }
        let appleLength = length(apple), matchedLength = length(matched)
        guard appleLength > 0, abs(matchedLength - appleLength) <= max(60, appleLength * 0.05) else { return false }
        let densMatched = densified(matched, every: 20), densApple = densified(apple, every: 20)
        return densMatched.allSatisfy { distance(from: $0, to: apple) <= maxDeviation }
            && densApple.allSatisfy { distance(from: $0, to: matched) <= maxDeviation }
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

    /// One unbroken, confident match for a stretch, or nil.
    private static func fetch(_ points: [CLLocationCoordinate2D], token: String) async -> [CLLocationCoordinate2D]? {
        guard let url = url(for: points, token: token) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            let decoded = try JSONDecoder().decode(Response.self, from: data)
            // Split into several matchings means a gap Mapbox could not join: keep Apple's.
            guard decoded.code == "Ok", let matchings = decoded.matchings, matchings.count == 1,
                  matchings[0].confidence >= 0.2 else { return nil }
            let line = matchings[0].geometry.coordinates.compactMap { pair -> CLLocationCoordinate2D? in
                pair.count >= 2 ? CLLocationCoordinate2D(latitude: pair[1], longitude: pair[0]) : nil
            }
            return line.count > 1 ? line : nil
        } catch {
            log.info("Route matching failed: \(error.localizedDescription, privacy: .public)")
            return nil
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
    /// The same route drawn along `line`: same id, times and steps, with each stop's place on
    /// the line found again. Traffic spans index the old line, so they go until worked out again.
    func replacingCoordinates(with line: [CLLocationCoordinate2D]) -> RouteOption {
        var copy = self
        let old = coordinates
        copy.coordinates = line
        var floor = 0
        copy.stopIndices = stopIndices.map { index in
            guard old.indices.contains(index) else { return min(index, line.count - 1) }
            let target = old[index]
            var best = floor, bestDistance = CLLocationDistance.infinity
            for candidate in floor..<line.count {
                let d = RouteRoadMatcher.distance(line[candidate], target)
                if d < bestDistance { best = candidate; bestDistance = d }
            }
            floor = best
            return best
        }
        if !congestionSpans.isEmpty { copy.congestionSpans = [] }
        return copy
    }
}
