import CoreLocation
import UIKit
import XCTest
@testable import Waypoint

/// What goes on asking the network once the phone is locked, and what it does on coming back.
/// Answers are held back and time is moved by hand, so nothing here waits on a real clock.
@MainActor
final class ForegroundRequestTests: XCTestCase {
    private typealias Conditions = WeatherService.Conditions
    private struct Unreachable: Error {}

    private let here = CLLocation(latitude: 40.75, longitude: -73.98)
    private let sunny = Conditions(temperature: "70°", symbolName: "sun.max.fill")
    private let rainy = Conditions(temperature: "50°", symbolName: "cloud.rain.fill")

    /// A source that answers when told to, and takes no notice of being cancelled.
    @MainActor private final class Source<Answer: Sendable> {
        private(set) var asked = 0
        private var waiting: [CheckedContinuation<Result<Answer, Unreachable>, Never>] = []

        func ask() async -> Result<Answer, Unreachable> {
            asked += 1
            return await withCheckedContinuation { waiting.append($0) }
        }

        /// Answers the request that has waited longest.
        func answer(_ answer: Answer) { end(.success(answer)) }
        func fail() { end(.failure(Unreachable())) }

        private func end(_ result: Result<Answer, Unreachable>) {
            guard !waiting.isEmpty else { return XCTFail("Nothing was asked") }
            waiting.removeFirst().resume(returning: result)
        }
    }

    @MainActor private final class Clock {
        private(set) var now = Date(timeIntervalSince1970: 1_000_000)
        private var sleepers: [(until: Date, end: AsyncStream<Void>.Continuation)] = []

        func sleep(_ seconds: TimeInterval) async throws {
            let until = now.addingTimeInterval(seconds)
            guard until > now else { return }
            let (stream, end) = AsyncStream<Void>.makeStream()
            sleepers.append((until, end))
            for await _ in stream {}
            try Task.checkCancellation()
        }

        func advance(_ seconds: TimeInterval) {
            now += seconds
            let due = sleepers.filter { $0.until <= now }
            sleepers.removeAll { $0.until <= now }
            due.forEach { $0.end.finish() }
        }
    }

    @MainActor private final class Weather {
        let primary = Source<Conditions>()
        let fallback = Source<Conditions?>()
        let airQuality = Source<Int?>()
        let clock = Clock()
        let service: WeatherService

        init() {
            service = WeatherService(
                sources: .init(
                    weather: { [primary] _ in try await primary.ask().get() },
                    fallback: { [fallback] _ in try? await fallback.ask().get() },
                    airQuality: { [airQuality] _ in try? await airQuality.ask().get() }
                ),
                now: { [clock] in clock.now },
                sleep: { [clock] in try await clock.sleep($0) }
            )
        }

        var asked: [Int] { [primary.asked, fallback.asked, airQuality.asked] }
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                      until isTrue: () -> Bool) async {
        for _ in 0..<2_000 where !isTrue() { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(isTrue(), what, file: file, line: line)
    }

    /// Time for something that shouldn't happen to happen.
    private func settle() async {
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(1)) }
    }

    /// A service with a reading up, air quality and all.
    private func showingWeather() async -> Weather {
        let weather = Weather()
        weather.service.locationChanged(here)
        await wait("first request") { weather.primary.asked == 1 }
        weather.primary.answer(sunny)
        await wait("air quality") { weather.airQuality.asked == 1 }
        weather.airQuality.answer(40)
        await wait("reading") { weather.service.airQualityIndex == 40 }
        return weather
    }

    // MARK: Weather

    func testLockingBeforeTheRequestStartsAsksNothing() async {
        let weather = Weather()
        weather.service.locationChanged(here)
        weather.service.foregroundChanged(false)
        await settle()
        XCTAssertEqual(weather.asked, [0, 0, 0])
        XCTAssertNil(weather.service.wakesAt)
    }

    func testWeatherKitFailingBehindTheLockScreenAsksNoFallback() async {
        let weather = Weather()
        weather.service.locationChanged(here)
        await wait("first request") { weather.primary.asked == 1 }
        weather.service.foregroundChanged(false)
        weather.primary.fail()
        await settle()
        XCTAssertEqual(weather.asked, [1, 0, 0])
        XCTAssertNil(weather.service.errorMessage)

        weather.service.foregroundChanged(true)
        await wait("asked again at once, with no wait for a failure") { weather.primary.asked == 2 }
        weather.primary.fail()
        await wait("fallback") { weather.fallback.asked == 1 }
        weather.fallback.answer(rainy)
        await wait("air quality") { weather.airQuality.asked == 1 }
        weather.airQuality.answer(nil)
        XCTAssertEqual(weather.service.temperature, "50°")
    }

    func testWeatherKitAnsweringBehindTheLockScreenAsksNoAirQuality() async {
        let weather = Weather()
        weather.service.locationChanged(here)
        await wait("first request") { weather.primary.asked == 1 }
        weather.service.foregroundChanged(false)
        weather.primary.answer(sunny)
        await settle()
        XCTAssertEqual(weather.asked, [1, 0, 0])
    }

    func testTheFallbackAnsweringBehindTheLockScreenAsksNoAirQuality() async {
        let weather = Weather()
        weather.service.locationChanged(here)
        await wait("first request") { weather.primary.asked == 1 }
        weather.primary.fail()
        await wait("fallback") { weather.fallback.asked == 1 }
        weather.service.foregroundChanged(false)
        weather.fallback.answer(rainy)
        await settle()
        XCTAssertEqual(weather.asked, [1, 1, 0])
        XCTAssertNil(weather.service.temperature)
    }

    func testLosingTheConnectionCallsTheRequestOff() async {
        let weather = Weather()
        weather.service.locationChanged(here)
        await wait("first request") { weather.primary.asked == 1 }
        weather.service.connectionChanged(false)
        weather.primary.fail()
        await settle()
        XCTAssertEqual(weather.asked, [1, 0, 0])
        weather.service.connectionChanged(true)
        await wait("asked again") { weather.primary.asked == 2 }
        weather.primary.answer(sunny)
        await wait("air quality") { weather.airQuality.asked == 1 }
        weather.airQuality.answer(nil)
    }

    /// Locked and unlocked before the first answer came.
    func testAnOvertakenAnswerIsLeftOut() async {
        let weather = Weather()
        weather.service.locationChanged(here)
        await wait("first request") { weather.primary.asked == 1 }
        weather.service.foregroundChanged(false)
        weather.service.foregroundChanged(true)
        await wait("its replacement") { weather.primary.asked == 2 }
        weather.primary.answer(sunny)
        await settle()
        XCTAssertNil(weather.service.temperature)
        weather.service.locationChanged(here)
        await settle()
        XCTAssertEqual(weather.asked, [2, 0, 0], "The replacement is still the one request out")
        weather.primary.answer(rainy)
        await wait("air quality") { weather.airQuality.asked == 1 }
        weather.airQuality.answer(12)
        await wait("reading") { weather.service.airQualityIndex == 12 }
        XCTAssertEqual(weather.service.temperature, "50°")
    }

    func testLockingDuringTheAirQualityKeepsTheTemperatureAndAsksAgain() async {
        let weather = Weather()
        weather.service.locationChanged(here)
        await wait("first request") { weather.primary.asked == 1 }
        weather.primary.answer(sunny)
        await wait("air quality") { weather.airQuality.asked == 1 }
        weather.service.foregroundChanged(false)
        weather.airQuality.answer(40)
        await settle()
        XCTAssertNil(weather.service.airQualityIndex)
        weather.service.foregroundChanged(true)
        XCTAssertEqual(weather.service.temperature, "70°")
        await wait("asked again") { weather.primary.asked == 2 }
        weather.primary.answer(sunny)
        await wait("air quality again") { weather.airQuality.asked == 2 }
        weather.airQuality.answer(41)
        await wait("reading") { weather.service.airQualityIndex == 41 }
    }

    /// A phone lying still: one fix, then nothing but the clock.
    func testRetriesAndRefreshesComeWithoutAnotherFix() async {
        let weather = Weather()
        weather.service.locationChanged(here)
        await wait("first request") { weather.primary.asked == 1 }
        weather.primary.fail()
        await wait("fallback") { weather.fallback.asked == 1 }
        weather.fallback.answer(nil)
        await wait("retry set") { weather.service.wakesAt == weather.clock.now.addingTimeInterval(20) }
        await settle()
        weather.clock.advance(19)
        await settle()
        XCTAssertEqual(weather.primary.asked, 1)
        weather.clock.advance(1)
        await wait("retry") { weather.primary.asked == 2 }
        weather.primary.answer(sunny)
        await wait("air quality") { weather.airQuality.asked == 1 }
        weather.airQuality.answer(40)
        await wait("refresh set") { weather.service.wakesAt == weather.clock.now.addingTimeInterval(1_800) }
        await settle()
        weather.clock.advance(1_800)
        await wait("refresh") { weather.primary.asked == 3 }
        weather.primary.answer(rainy)
        await wait("air quality") { weather.airQuality.asked == 2 }
        weather.airQuality.answer(nil)
    }

    func testAnOldReadingGoesEvenWhileARefreshIsOut() async {
        let weather = await showingWeather()
        await settle()
        weather.clock.advance(1_800)
        await wait("refresh") { weather.primary.asked == 2 }
        await settle()
        weather.clock.advance(5_399)
        await settle()
        XCTAssertEqual(weather.service.temperature, "70°")
        weather.clock.advance(1)
        await wait("expired at two hours") { weather.service.temperature == nil }
        XCTAssertNil(weather.service.airQualityIndex)
        XCTAssertEqual(weather.primary.asked, 2, "with the same request still out")
        weather.primary.answer(rainy)
        await wait("the slow answer") { weather.service.temperature == "50°" }
        await wait("air quality") { weather.airQuality.asked == 2 }
        weather.airQuality.answer(nil)
    }

    func testNothingIsAskedOfflineOrInTheBackground() async {
        let weather = Weather()
        weather.service.connectionChanged(false)
        weather.service.foregroundChanged(false)
        weather.service.locationChanged(here)
        weather.service.connectionChanged(true)
        await settle()
        XCTAssertEqual(weather.asked, [0, 0, 0])
        XCTAssertNil(weather.service.wakesAt)
        weather.service.foregroundChanged(true)
        await wait("caught up on coming back, with no new fix") { weather.primary.asked == 1 }
        weather.primary.answer(sunny)
        await wait("air quality") { weather.airQuality.asked == 1 }
        weather.airQuality.answer(nil)
    }

    // MARK: Traffic camera

    func testACameraOpenedInTheBackgroundLoadsNothingUntilTheReturn() throws {
        let picture = try XCTUnwrap(URL(string: "https://example.com/camera/1?size=big"))
        let start = Date(timeIntervalSince1970: 1_000)
        var frames = TrafficCameraFrames(isShowing: false, at: start)
        XCTAssertNil(frames.url(for: picture))
        frames.next(at: start.addingTimeInterval(4))
        XCTAssertNil(frames.url(for: picture))
        frames.show(true, at: start.addingTimeInterval(8))
        XCTAssertEqual(frames.url(for: picture)?.absoluteString, "https://example.com/camera/1?size=big&t=1008000")
        XCTAssertNil(frames.url(for: nil))
    }

    func testACameraAsksForOneNewPictureOnReturnThenOnePerInterval() throws {
        let picture = try XCTUnwrap(URL(string: "https://example.com/camera/1"))
        let start = Date(timeIntervalSince1970: 1_000)
        var frames = TrafficCameraFrames(isShowing: true, at: start)
        let first = try XCTUnwrap(frames.url(for: picture))
        frames.show(false, at: start.addingTimeInterval(1))
        XCTAssertNil(frames.url(for: picture))
        frames.show(true, at: start.addingTimeInterval(60))
        let returned = try XCTUnwrap(frames.url(for: picture))
        XCTAssertNotEqual(returned, first)
        // The scene coming forward, then its being active: one return.
        frames.show(true, at: start.addingTimeInterval(61))
        XCTAssertEqual(frames.url(for: picture), returned)
        frames.next(at: start.addingTimeInterval(64))
        XCTAssertNotEqual(frames.url(for: picture), returned)
    }

    // MARK: The phone's screen

    /// What a sheet starts from, put up in the background or not, with the car connected or not.
    func testTheAppShowsOnlyWithAPhoneWindowInFront() {
        XCTAssertTrue(PhoneScreen.shows([(true, .foregroundActive)]))
        XCTAssertTrue(PhoneScreen.shows([(true, .foregroundInactive)]))
        XCTAssertTrue(PhoneScreen.shows([(true, .background), (true, .foregroundActive)]))
        XCTAssertFalse(PhoneScreen.shows([(true, .background)]))
        XCTAssertFalse(PhoneScreen.shows([(true, .unattached)]))
        XCTAssertFalse(PhoneScreen.shows([(true, .background), (false, .foregroundActive)]),
                       "Locked, with CarPlay in front")
        XCTAssertFalse(PhoneScreen.shows([(false, .foregroundActive)]), "Only the car's screen is up")
    }

    // MARK: Subway board

    /// The phone locked and unlocked while the feed was slow: the first load ends after the
    /// second has begun.
    func testACancelledLoadLeavesItsReplacementAlone() async {
        let feed = Source<Data?>()
        let service = MTARealtimeService { _ in try? await feed.ask().get() }
        func load(force: Bool) -> Task<Data?, Never> {
            Task {
                await service.load(line: "J", boardingStop: "Flushing Av", exitStop: "Fulton St",
                                   force: force, wantsDepartures: false)
            }
        }
        let first = load(force: false)
        await wait("first load") { feed.asked == 1 }
        first.cancel()
        let second = load(force: true)
        await wait("its replacement") { feed.asked == 2 }
        feed.answer(nil)
        _ = await first.value
        XCTAssertTrue(service.isLoading, "The replacement is still loading")
        XCTAssertFalse(service.alertsChecked, "and the cancelled one reports nothing")
        feed.answer(nil)
        _ = await second.value
        XCTAssertFalse(service.isLoading)
        XCTAssertTrue(service.alertsChecked)
        // The replacement's answer still counts as this ride's, so it isn't asked for again.
        let third = load(force: false)
        await settle()
        XCTAssertEqual(feed.asked, 2)
        if feed.asked > 2 { feed.answer(nil) }
        _ = await third.value
    }
}
