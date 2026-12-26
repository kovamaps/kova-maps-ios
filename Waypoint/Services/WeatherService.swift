import CoreLocation
import Observation
import OSLog
import WeatherKit

@Observable
@MainActor
final class WeatherService {
    private(set) var temperature: String?
    private(set) var symbolName: String?
    private(set) var errorMessage: String?
    private(set) var airQualityIndex: Int?

    /// What a source says of the weather now.
    struct Conditions: Equatable, Sendable {
        let temperature: String
        let symbolName: String
    }

    /// Who is asked, in the order they are. Tests hand in their own.
    struct Sources {
        var weather: @MainActor (CLLocation) async throws -> Conditions
        /// Asked when `weather` fails. Nil when it has no answer either.
        var fallback: @MainActor (CLLocation) async -> Conditions?
        var airQuality: @MainActor (CLLocation) async -> Int?

        @MainActor static let live = Sources(
            weather: { try await WeatherService.askWeatherKit(for: $0) },
            fallback: { await WeatherService.askOpenMeteo(for: $0) },
            airQuality: { await WeatherService.askAirQuality(for: $0) }
        )
    }

    private let sources: Sources
    private let now: @MainActor () -> Date
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    @ObservationIgnored private var schedule = WeatherSchedule()

    @ObservationIgnored private var location: CLLocation?
    @ObservationIgnored private var isConnected = true
    @ObservationIgnored private var isForeground = true
    /// The one request out, from the first source to the air quality.
    @ObservationIgnored private(set) var request: Task<Void, Never>?
    /// Waits for `wakesAt`, the next time there is something to do.
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private(set) var wakesAt: Date?

    init(sources: Sources = .live,
         now: @escaping @MainActor () -> Date = { Date() },
         sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.sources = sources
        self.now = now
        self.sleep = sleep
    }

    /// Called on every fix; almost always a few comparisons.
    func locationChanged(_ location: CLLocation) {
        self.location = location
        advance()
    }

    func connectionChanged(_ isConnected: Bool) {
        // The connection is back: no waiting out a delay earned while it was gone.
        if isConnected, !self.isConnected { schedule.connectionReturned() }
        self.isConnected = isConnected
        advance()
    }

    /// Nothing is asked for behind the lock screen, and what was being asked is called off.
    /// Coming back catches up at once.
    func foregroundChanged(_ isForeground: Bool) {
        self.isForeground = isForeground
        advance()
    }

    /// Does what is due and sets the timer for what isn't yet, so a phone lying still, with no
    /// fix and no change of connection to call this, still retries, refreshes and stops showing
    /// a reading gone old.
    private func advance() {
        let now = self.now()
        if !isForeground || !isConnected, schedule.isLoading {
            // Everything here is on the main actor, so once cancelled the request does nothing
            // more: it looks before each source it asks and before each answer it takes.
            request?.cancel()
            request = nil
            schedule.interrupted()
        }
        if temperature != nil, schedule.hasExpired(at: now) {
            temperature = nil
            symbolName = nil
            airQualityIndex = nil
        }
        if isForeground, let location, schedule.isDue(at: now, location: location, isConnected: isConnected) {
            schedule.began()
            request = Task { await refresh(for: location) }
        }
        let next = isForeground ? schedule.nextWake(after: now, isConnected: isConnected) : nil
        guard next != wakesAt else { return }
        wakesAt = next
        timer?.cancel()
        timer = next.map { next in
            Task { [weak self, sleep, clock = self.now] in
                do { try await sleep(max(0, next.timeIntervalSince(clock()))) } catch { return }
                guard let self, !Task.isCancelled else { return }
                wakesAt = nil
                advance()
            }
        }
    }

    /// Asks one source after another. Cancelled (the phone locked, the connection gone), it asks
    /// no further one and leaves everything as it was, for the request that replaces it. When no
    /// source answers, whatever was showing is left too.
    private func refresh(for location: CLLocation) async {
        guard !Task.isCancelled else { return }
        var conditions: Conditions?
        do {
            conditions = try await sources.weather(location)
        } catch {
            guard !Task.isCancelled else { return }
            // WeatherKit needs a working service token, and it fails outright in the simulator
            // and intermittently on device. Open-Meteo is free, keyless and unmetered, so it
            // backs the widget up rather than leaving it blank — the app already had the widget,
            // the service, and the entitlement, and still showed nothing when this threw.
            Logger.places.error("WeatherKit failed, falling back: \(error.localizedDescription)")
            conditions = await sources.fallback(location)
        }
        guard !Task.isCancelled else { return }
        if let conditions {
            temperature = conditions.temperature
            symbolName = conditions.symbolName
            errorMessage = nil
            schedule.showed(at: now())
            // The expiry counts from here, not from when the air quality has come too.
            advance()
            // WeatherKit doesn't expose air quality, and this used to be dropped entirely to
            // avoid Google's billed API. Open-Meteo publishes US AQI free and keyless.
            let index = await sources.airQuality(location)
            guard !Task.isCancelled else { return }
            // Unless it took so long that the temperature it goes with has gone.
            if temperature != nil { airQualityIndex = index }
        } else {
            errorMessage = "Weather unavailable"
        }
        request = nil
        schedule.finished(at: now(), location: location, succeeded: conditions != nil)
        advance()
    }

    private static func askWeatherKit(for location: CLLocation) async throws -> Conditions {
        let current = try await WeatherKit.WeatherService.shared.weather(for: location).currentWeather
        return Conditions(
            temperature: current.temperature.formatted(
                .measurement(width: .narrow, numberFormatStyle: .number.precision(.fractionLength(0)))
            ),
            symbolName: current.symbolName
        )
    }

    static func forecastCoordinate(_ coordinate: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), coordinate)
    }

    private static func askOpenMeteo(for location: CLLocation) async -> Conditions? {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
        components?.queryItems = [
            URLQueryItem(name: "latitude", value: Self.forecastCoordinate(location.coordinate.latitude)),
            URLQueryItem(name: "longitude", value: Self.forecastCoordinate(location.coordinate.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code"),
            URLQueryItem(name: "temperature_unit", value: Preferences.usesFahrenheit() ? "fahrenheit" : "celsius"),
        ]
        guard let url = components?.url,
              let data = try? await URLSession.shared.data(from: url).0,
              let decoded = try? JSONDecoder().decode(OpenMeteoResponse.self, from: data),
              let reading = decoded.current else { return nil }

        return Conditions(temperature: "\(Int(reading.temperature_2m.rounded()))°",
                          symbolName: Self.symbol(forWMOCode: reading.weather_code))
    }

    private static func askAirQuality(for location: CLLocation) async -> Int? {
        var components = URLComponents(string: "https://air-quality-api.open-meteo.com/v1/air-quality")
        components?.queryItems = [
            URLQueryItem(name: "latitude", value: Self.forecastCoordinate(location.coordinate.latitude)),
            URLQueryItem(name: "longitude", value: Self.forecastCoordinate(location.coordinate.longitude)),
            URLQueryItem(name: "current", value: "us_aqi"),
        ]
        guard let url = components?.url,
              let data = try? await URLSession.shared.data(from: url).0,
              let decoded = try? JSONDecoder().decode(AirQualityResponse.self, from: data),
              let aqi = decoded.current?.us_aqi else { return nil }
        return Int(aqi.rounded())
    }

    private struct AirQualityResponse: Decodable {
        let current: Current?
        struct Current: Decodable { let us_aqi: Double? }
    }

    /// WMO weather codes mapped to the SF Symbols the widget already draws.
    private static func symbol(forWMOCode code: Int) -> String {
        switch code {
        case 0: "sun.max.fill"
        case 1, 2: "cloud.sun.fill"
        case 3: "cloud.fill"
        case 45, 48: "cloud.fog.fill"
        case 51, 53, 55, 56, 57: "cloud.drizzle.fill"
        case 61, 63, 65, 66, 67, 80, 81, 82: "cloud.rain.fill"
        case 71, 73, 75, 77, 85, 86: "cloud.snow.fill"
        case 95, 96, 99: "cloud.bolt.rain.fill"
        default: "cloud.fill"
        }
    }

    private struct OpenMeteoResponse: Decodable {
        let current: Current?
        struct Current: Decodable {
            let temperature_2m: Double
            let weather_code: Int
        }
    }
}

/// When the weather is worth asking for again. One request at a time; a failure waits longer
/// each time, and a reading lasts until it is old or the phone is somewhere else.
struct WeatherSchedule {
    static let firstRetry: TimeInterval = 20
    static let longestRetry: TimeInterval = 600
    static let freshFor: TimeInterval = 30 * 60
    static let freshWithin: CLLocationDistance = 10_000
    /// How old a reading may get while refreshing it fails.
    static let expiresAfter: TimeInterval = 2 * 3600

    private(set) var isLoading = false
    private var retryDelay = Self.firstRetry
    private var nextAttempt = Date.distantPast
    /// The last whole answer, dated by its temperature: a slow air quality doesn't make it newer.
    private var reading: (at: Date, location: CLLocation)?
    /// When the temperature on screen came, which is before its air quality has.
    private var shownAt: Date?

    /// The next time, after `now`, that a retry or a refresh comes due or the reading expires. Nil
    /// with nothing to wait for: what's due needs a place or a connection. While a request is out
    /// only the expiry counts, so a slow one doesn't keep an old reading up.
    func nextWake(after now: Date, isConnected: Bool) -> Date? {
        var times: [Date] = []
        if let shownAt { times.append(shownAt.addingTimeInterval(Self.expiresAfter)) }
        if isConnected, !isLoading {
            times.append(nextAttempt)
            if let reading { times.append(reading.at.addingTimeInterval(Self.freshFor)) }
        }
        return times.filter { $0 > now }.min()
    }

    func isDue(at now: Date, location: CLLocation, isConnected: Bool) -> Bool {
        guard isConnected, !isLoading, now >= nextAttempt else { return false }
        guard let reading else { return true }
        return now.timeIntervalSince(reading.at) >= Self.freshFor
            || location.distance(from: reading.location) >= Self.freshWithin
    }

    func hasExpired(at now: Date) -> Bool {
        shownAt.map { now.timeIntervalSince($0) >= Self.expiresAfter } ?? true
    }

    mutating func began() { isLoading = true }

    /// Called off, not failed: due again as soon as it may ask, with no longer wait.
    mutating func interrupted() { isLoading = false }

    /// A new temperature is on screen.
    mutating func showed(at now: Date) { shownAt = now }

    /// The request is over. One that succeeded has `showed` its temperature by now.
    mutating func finished(at now: Date, location: CLLocation, succeeded: Bool) {
        isLoading = false
        if succeeded {
            reading = (shownAt ?? now, location)
            connectionReturned()
        } else {
            nextAttempt = now.addingTimeInterval(retryDelay)
            retryDelay = min(Self.longestRetry, retryDelay * 2)
        }
    }

    mutating func connectionReturned() {
        nextAttempt = .distantPast
        retryDelay = Self.firstRetry
    }
}
