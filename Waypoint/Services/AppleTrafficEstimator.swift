import CoreLocation
import MapKit
import OSLog

/// Amber-and-red traffic for an Apple route, from Apple's own data.
///
/// MapKit hands third-party apps a route and one total ETA — never where along the route the
/// delay is. But it will answer "how long from here to there if I left at time X", and that's
/// enough: the route is cut into chunks, and each chunk's drive time *now* is compared with the
/// same chunk at 3am, when the roads are empty. A chunk taking twice as long as it does at night
/// is a jam; half again as long is slow.
///
/// It's coarser than a per-street feed — a whole chunk turns amber, not the exact block — but
/// it's Apple's live traffic, costs nothing, and lands on the route the app is actually driving.
///
/// MapKit throttles an app at roughly 50 direction requests a minute, so chunks are capped and
/// the 3am baselines (which don't change hour to hour) are remembered for the session.
@MainActor
final class AppleTrafficEstimator {
    static let shared = AppleTrafficEstimator()

    /// Tuning from live probes in Los Angeles: city chunks run 1.1–1.4x their night time from
    /// signals and ordinary load alone, so that much stays blue. Above it the scale steps
    /// through moderate (yellow), heavy (orange), jam (red) and standing (dark red).
    nonisolated static let moderateRatio = 1.4
    nonisolated static let slowRatio = 1.7
    nonisolated static let jamRatio = 2.2
    nonisolated static let severeRatio = 3.0

    private let maxChunks = 8
    private let minChunkMeters = 1_200.0
    /// 3am drive times per chunk. Saved between launches: empty-road times barely change, and
    /// every remembered one is a MapKit request not spent, so colours appear sooner.
    private var baselines: [String: Double]
    private let baselinesKey = "com.danielguzman.waypoint.trafficBaselines"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        baselines = defaults.dictionary(forKey: baselinesKey) as? [String: Double] ?? [:]
    }

    private func rememberBaseline(_ seconds: Double, forKey key: String) {
        // Bounded so a year of driving doesn't grow this forever; starting over just costs a
        // few extra requests on the next routes.
        if baselines.count >= 2_000 { baselines.removeAll() }
        baselines[key] = seconds
        defaults.set(baselines, forKey: baselinesKey)
    }

    /// Congestion spans for `coordinates`, from `startIndex` to the end — or nil if MapKit
    /// answered for none of the chunks (offline or throttled), so a caller can keep what it
    /// already shows instead of mistaking "couldn't check" for "clear road".
    ///
    /// `departureDate` is when the trip is planned for (nil for now); planned trips are compared
    /// with Apple's predicted traffic for that time rather than with right now.
    func spans(
        along coordinates: [CLLocationCoordinate2D],
        from startIndex: Int = 0,
        departureDate: Date? = nil
    ) async -> [CongestionSpan]? {
        let chunks = Self.chunks(of: coordinates, from: startIndex, maxChunks: maxChunks, minMeters: minChunkMeters)
        guard !chunks.isEmpty else { return [] }

        var intervals: [(start: Int, end: Int, level: CongestionLevel)] = []
        // Two at a time: fast enough to colour a route in a couple of seconds, gentle enough on
        // MapKit's per-minute limit that search and rerouting still get through.
        var index = 0
        while index < chunks.count {
            if Task.isCancelled { return nil }
            let first = chunks[index]
            let second = index + 1 < chunks.count ? chunks[index + 1] : nil
            async let firstLevel = level(of: first, on: coordinates, departureDate: departureDate)
            async let secondLevel = second.asyncMap { await self.level(of: $0, on: coordinates, departureDate: departureDate) }
            if let level = await firstLevel { intervals.append((first.start, first.end, level)) }
            if let second, let level = await secondLevel ?? nil { intervals.append((second.start, second.end, level)) }
            index += 2
        }
        guard !intervals.isEmpty else { return nil }
        return CongestionSpan.spans(from: intervals.sorted { $0.start < $1.start }, on: coordinates)
    }

    // MARK: - Chunking

    struct Chunk: Equatable {
        let start: Int
        let end: Int
        let meters: Double
    }

    /// Splits the route into equal-length chunks on point boundaries, at least `minMeters` long and
    /// no more than `maxChunks` of them.
    nonisolated static func chunks(
        of coordinates: [CLLocationCoordinate2D],
        from startIndex: Int,
        maxChunks: Int,
        minMeters: Double
    ) -> [Chunk] {
        let start = max(0, startIndex)
        guard coordinates.count - start > 1 else { return [] }
        var cumulative = [0.0]
        for i in (start + 1)..<coordinates.count {
            let a = CLLocation(latitude: coordinates[i - 1].latitude, longitude: coordinates[i - 1].longitude)
            let b = CLLocation(latitude: coordinates[i].latitude, longitude: coordinates[i].longitude)
            cumulative.append(cumulative[cumulative.count - 1] + a.distance(from: b))
        }
        let total = cumulative.last ?? 0
        guard total >= minMeters / 2 else { return [] }
        let count = max(1, min(maxChunks, Int(total / minMeters)))
        let target = total / Double(count)

        var chunks: [Chunk] = []
        var chunkStart = 0
        for i in 1..<cumulative.count {
            let isLast = i == cumulative.count - 1
            if cumulative[i] - cumulative[chunkStart] >= target || isLast {
                chunks.append(Chunk(start: start + chunkStart, end: start + i, meters: cumulative[i] - cumulative[chunkStart]))
                chunkStart = i
            }
        }
        return chunks
    }

    /// Ratio of drive time now to drive time on empty roads, as a level.
    nonisolated static func level(nowSeconds: Double, freeFlowSeconds: Double) -> CongestionLevel? {
        guard freeFlowSeconds > 0, nowSeconds > 0 else { return nil }
        let ratio = nowSeconds / freeFlowSeconds
        // Below 0.8 means the two answers didn't drive the same road; say nothing rather than guess.
        guard ratio >= 0.8 else { return nil }
        if ratio >= severeRatio { return .severe }
        if ratio >= jamRatio { return .jam }
        if ratio >= slowRatio { return .slow }
        if ratio >= moderateRatio { return .moderate }
        return .normal
    }

    // MARK: - MapKit

    private func level(of chunk: Chunk, on coordinates: [CLLocationCoordinate2D], departureDate: Date?) async -> CongestionLevel? {
        await level(from: coordinates[chunk.start], to: coordinates[chunk.end], alongRouteMeters: chunk.meters, departureDate: departureDate)
    }

    private func level(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        alongRouteMeters: Double,
        departureDate: Date?
    ) async -> CongestionLevel? {
        let key = String(format: "%.4f,%.4f>%.4f,%.4f", start.latitude, start.longitude, end.latitude, end.longitude)
        let freeFlow: Double
        if let cached = baselines[key] {
            freeFlow = cached
        } else {
            guard let night = await eta(from: start, to: end, departing: Self.nextEmptyRoadTime(after: departureDate ?? Date())),
                  Self.followsRoute(night.distance, alongRouteMeters) else { return nil }
            freeFlow = night.expectedTravelTime
            rememberBaseline(freeFlow, forKey: key)
        }
        guard let now = await eta(from: start, to: end, departing: departureDate),
              Self.followsRoute(now.distance, alongRouteMeters) else { return nil }
        return Self.level(nowSeconds: now.expectedTravelTime, freeFlowSeconds: freeFlow)
    }

    /// An ETA between two points on the route only describes the route if MapKit drove roughly
    /// the same distance to get there — otherwise it took some other road.
    nonisolated static func followsRoute(_ etaMeters: Double, _ routeMeters: Double) -> Bool {
        guard routeMeters > 0 else { return false }
        return abs(etaMeters - routeMeters) / routeMeters <= 0.25
    }

    /// 3am local the next day — the hour MapKit's predicted traffic is closest to empty roads.
    nonisolated static func nextEmptyRoadTime(after date: Date) -> Date {
        let calendar = Calendar.current
        let nextDay = calendar.date(byAdding: .day, value: 1, to: date) ?? date
        return calendar.date(bySettingHour: 3, minute: 0, second: 0, of: nextDay) ?? nextDay
    }

    private func eta(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D, departing: Date?) async -> MKDirections.ETAResponse? {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: start))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: end))
        request.transportType = .automobile
        request.departureDate = departing
        do {
            return try await MKDirections(request: request).calculateETA()
        } catch {
            Logger.navigation.debug("Traffic chunk ETA failed: \(error.localizedDescription)")
            return nil
        }
    }
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async -> T) async -> T? {
        guard let self else { return nil }
        return await transform(self)
    }
}
