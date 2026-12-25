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

    private let weatherKitService = WeatherKit.WeatherService.shared
    @ObservationIgnored private var schedule = WeatherSchedule()

    /// Called on every fix; almost always one comparison. Asks when there is no reading yet, or
    /// the one shown has aged or is from somewhere else (`WeatherSchedule`).
    func refreshIfNeeded(for location: CLLocation, isConnected: Bool) {
        guard schedule.isDue(at: Date(), location: location, isConnected: isConnected) else { return }
        schedule.began()
        Task {
            let succeeded = await refresh(for: location)
            schedule.finished(at: Date(), location: location, succeeded: succeeded)
            // A failed refresh leaves the reading up for a while, not for the rest of the day.
            if !succeeded, schedule.hasExpired(at: Date()) {
                temperature = nil
                symbolName = nil
                airQualityIndex = nil
            }
        }
    }

    /// The connection is back: no waiting out a delay earned while it was gone.
    func connectionReturned() { schedule.connectionReturned() }

    /// False when neither source answered; whatever was showing is left as it was.
    private func refresh(for location: CLLocation) async -> Bool {
        do {
            let weather = try await weatherKitService.weather(for: location)
            temperature = weather.currentWeather.temperature.formatted(
                .measurement(width: .narrow, numberFormatStyle: .number.precision(.fractionLength(0)))
            )
            symbolName = weather.currentWeather.symbolName
            errorMessage = nil
            // WeatherKit doesn't expose air quality, and this used to be dropped entirely to
            // avoid Google's billed API. Open-Meteo publishes US AQI free and keyless.
            airQualityIndex = await fetchAirQuality(for: location)
            return true
        } catch {
            // WeatherKit needs a working service token, and it fails outright in the simulator
            // and intermittently on device. Open-Meteo is free, keyless and unmetered, so it
            // backs the widget up rather than leaving it blank — the app already had the widget,
            // the service, and the entitlement, and still showed nothing when this threw.
            Logger.places.error("WeatherKit failed, falling back: \(error.localizedDescription)")
            return await loadFallback(for: location)
        }
    }

    static func forecastCoordinate(_ coordinate: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), coordinate)
    }

    private func loadFallback(for location: CLLocation) async -> Bool {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
        components?.queryItems = [
            URLQueryItem(name: "latitude", value: Self.forecastCoordinate(location.coordinate.latitude)),
            URLQueryItem(name: "longitude", value: Self.forecastCoordinate(location.coordinate.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code"),
            URLQueryItem(name: "temperature_unit", value: usesFahrenheit ? "fahrenheit" : "celsius"),
        ]
        guard let url = components?.url,
              let data = try? await URLSession.shared.data(from: url).0,
              let decoded = try? JSONDecoder().decode(OpenMeteoResponse.self, from: data),
              let reading = decoded.current else {
            errorMessage = "Weather unavailable"
            return false
        }

        temperature = "\(Int(reading.temperature_2m.rounded()))°"
        symbolName = Self.symbol(forWMOCode: reading.weather_code)
        errorMessage = nil
        airQualityIndex = await fetchAirQuality(for: location)
        return true
    }

    private func fetchAirQuality(for location: CLLocation) async -> Int? {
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

    private var usesFahrenheit: Bool {
        Preferences.usesFahrenheit()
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

    private var isLoading = false
    private var retryDelay = firstRetry
    private var nextAttempt = Date.distantPast
    private var reading: (at: Date, location: CLLocation)?

    func isDue(at now: Date, location: CLLocation, isConnected: Bool) -> Bool {
        guard isConnected, !isLoading, now >= nextAttempt else { return false }
        guard let reading else { return true }
        return now.timeIntervalSince(reading.at) >= Self.freshFor
            || location.distance(from: reading.location) >= Self.freshWithin
    }

    func hasExpired(at now: Date) -> Bool {
        reading.map { now.timeIntervalSince($0.at) >= Self.expiresAfter } ?? true
    }

    mutating func began() { isLoading = true }

    mutating func finished(at now: Date, location: CLLocation, succeeded: Bool) {
        isLoading = false
        if succeeded {
            reading = (now, location)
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
