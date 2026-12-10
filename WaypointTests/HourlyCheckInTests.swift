import Foundation
import Supabase
import Testing
@testable import Waypoint

/// The install check-in: once per UTC clock hour, at launch and on every return to the
/// foreground, with the phone's UTC offset, and never when Share Install Count is off.
@MainActor
struct HourlyCheckInTests {
    /// Records each check-in and answers with whatever `answer` says.
    @MainActor final class Recorder {
        var routes: [HourlyCheckIn.Route] = []
        var answer: (HourlyCheckIn.Route) throws -> Void = { _ in }

        var send: HourlyCheckIn.Send {
            { route in
                self.routes.append(route)
                try self.answer(route)
            }
        }
    }

    @MainActor final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    static let newYork = TimeZone(identifier: "America/New_York")!
    /// 2026-01-15 15:20 UTC: winter in New York (UTC-5).
    static let winter = Date(timeIntervalSince1970: 1_768_490_400)

    static func defaults(sharesUsageCount: Bool = true) -> UserDefaults {
        let defaults = UserDefaults(suiteName: "HourlyCheckInTests-\(UUID().uuidString)")!
        defaults.set(sharesUsageCount, forKey: Preferences.sharesUsageCountKey)
        return defaults
    }

    static func checkIn(_ recorder: Recorder, clock: Clock, defaults: UserDefaults = HourlyCheckInTests.defaults(),
                        zone: TimeZone = newYork) -> HourlyCheckIn {
        HourlyCheckIn(defaults: defaults, now: { clock.now }, timeZone: { zone }, send: recorder.send)
    }

    @Test func checksInOncePerUTCHour() async {
        let recorder = Recorder(), clock = Clock(Self.winter)
        let checkIn = Self.checkIn(recorder, clock: clock)

        await checkIn.checkInIfDue()?.value
        #expect(recorder.routes == [.hourly(utcOffsetMinutes: -300)])
        #expect(checkIn.lastHour == HourlyCheckIn.utcHour(Self.winter))

        // Back to the foreground later in the same UTC hour: nothing.
        clock.now = Self.winter.addingTimeInterval(30 * 60)
        #expect(checkIn.checkInIfDue() == nil)
        #expect(recorder.routes.count == 1)

        // The next UTC hour: again.
        clock.now = Self.winter.addingTimeInterval(45 * 60)
        await checkIn.checkInIfDue()?.value
        #expect(recorder.routes.count == 2)
        #expect(checkIn.lastHour == HourlyCheckIn.utcHour(Self.winter) + 1)
    }

    @Test func theHourOutlivesTheProcess() async {
        let recorder = Recorder(), clock = Clock(Self.winter), defaults = Self.defaults()
        await Self.checkIn(recorder, clock: clock, defaults: defaults).checkInIfDue()?.value
        // A relaunch in the same hour (same UserDefaults, new object).
        #expect(Self.checkIn(recorder, clock: clock, defaults: defaults).checkInIfDue() == nil)
        #expect(recorder.routes.count == 1)
    }

    @Test func optOutSendsNothing() async {
        let recorder = Recorder(), clock = Clock(Self.winter), defaults = Self.defaults(sharesUsageCount: false)
        let checkIn = Self.checkIn(recorder, clock: clock, defaults: defaults)
        #expect(checkIn.checkInIfDue() == nil)
        clock.now = Self.winter.addingTimeInterval(3600)
        #expect(checkIn.checkInIfDue() == nil)
        #expect(recorder.routes.isEmpty)
        #expect(checkIn.lastHour == nil)

        // Turned back on: the next foreground checks in.
        defaults.set(true, forKey: Preferences.sharesUsageCountKey)
        await checkIn.checkInIfDue()?.value
        #expect(recorder.routes.count == 1)
    }

    @Test func aMissingHourlyRPCFallsBackToReportClientForTheRestOfTheRun() async {
        let recorder = Recorder(), clock = Clock(Self.winter)
        recorder.answer = { route in
            if route != .legacy { throw ClientCheckInError.hourlyRPCMissing }
        }
        let checkIn = Self.checkIn(recorder, clock: clock)

        await checkIn.checkInIfDue()?.value
        #expect(recorder.routes == [.hourly(utcOffsetMinutes: -300), .legacy])
        #expect(checkIn.usesLegacyRPC)
        #expect(checkIn.lastHour == HourlyCheckIn.utcHour(Self.winter), "the fallback counts as the check-in")

        clock.now = Self.winter.addingTimeInterval(3600)
        await checkIn.checkInIfDue()?.value
        #expect(recorder.routes == [.hourly(utcOffsetMinutes: -300), .legacy, .legacy], "not asked again")
    }

    @Test func aFailedCheckInLeavesTheHourOpen() async {
        let recorder = Recorder(), clock = Clock(Self.winter)
        recorder.answer = { _ in throw URLError(.notConnectedToInternet) }
        let checkIn = Self.checkIn(recorder, clock: clock)

        await checkIn.checkInIfDue()?.value
        #expect(checkIn.lastHour == nil)
        #expect(!checkIn.usesLegacyRPC, "only PGRST202 means the function is missing")

        // Next foreground, same hour: tried again, and this time it lands.
        recorder.answer = { _ in }
        await checkIn.checkInIfDue()?.value
        #expect(recorder.routes == [.hourly(utcOffsetMinutes: -300), .hourly(utcOffsetMinutes: -300)])
        #expect(checkIn.lastHour == HourlyCheckIn.utcHour(Self.winter))
    }

    @Test func aFailedFallbackLeavesTheHourOpenButStaysOnReportClient() async {
        let recorder = Recorder(), clock = Clock(Self.winter)
        recorder.answer = { route in
            if route == .legacy { throw URLError(.timedOut) }
            throw ClientCheckInError.hourlyRPCMissing
        }
        let checkIn = Self.checkIn(recorder, clock: clock)
        await checkIn.checkInIfDue()?.value
        #expect(checkIn.lastHour == nil)
        #expect(checkIn.usesLegacyRPC)

        recorder.answer = { _ in }
        await checkIn.checkInIfDue()?.value
        #expect(recorder.routes == [.hourly(utcOffsetMinutes: -300), .legacy, .legacy])
        #expect(checkIn.lastHour == HourlyCheckIn.utcHour(Self.winter))
    }

    @Test func concurrentTriggersSendOneRequest() async {
        let recorder = Recorder(), clock = Clock(Self.winter)
        let checkIn = Self.checkIn(recorder, clock: clock)
        // Launch and the first `.active` arrive together.
        let first = checkIn.checkInIfDue()
        let second = checkIn.checkInIfDue()
        #expect(first != nil)
        await first?.value
        await second?.value
        #expect(recorder.routes.count == 1)
        #expect(checkIn.checkInIfDue() == nil)
    }

    @Test func offsetIsMinutesEastOfUTC() {
        let summer = Date(timeIntervalSince1970: 1_783_000_000) // 2026-07-02
        #expect(HourlyCheckIn.utcOffsetMinutes(Self.newYork, at: Self.winter) == -300)
        #expect(HourlyCheckIn.utcOffsetMinutes(Self.newYork, at: summer) == -240)
        #expect(HourlyCheckIn.utcOffsetMinutes(TimeZone(identifier: "Asia/Tokyo")!, at: Self.winter) == 540)
        #expect(HourlyCheckIn.utcOffsetMinutes(TimeZone(identifier: "Asia/Kolkata")!, at: Self.winter) == 330)
        #expect(HourlyCheckIn.utcOffsetMinutes(TimeZone(identifier: "UTC")!, at: Self.winter) == 0)
    }

    @Test func offsetIsTakenAtTheCheckIn() async {
        let recorder = Recorder(), clock = Clock(Self.winter)
        await Self.checkIn(recorder, clock: clock, zone: TimeZone(identifier: "Asia/Tokyo")!).checkInIfDue()?.value
        #expect(recorder.routes == [.hourly(utcOffsetMinutes: 540)])
    }

    /// The offset is read from the zone the check-in is given at each check-in, so a time zone
    /// change while the app was in the background is in the next hour's offset.
    @Test func offsetComesFromTheZoneItIsGivenEachTime() async {
        @MainActor final class Zone { var current = TimeZone(identifier: "Asia/Tokyo")! }
        let recorder = Recorder(), clock = Clock(Self.winter), zone = Zone()
        let checkIn = HourlyCheckIn(defaults: Self.defaults(), now: { clock.now }, timeZone: { zone.current }, send: recorder.send)

        await checkIn.checkInIfDue()?.value
        zone.current = Self.newYork
        clock.now = Self.winter.addingTimeInterval(3600)
        await checkIn.checkInIfDue()?.value
        #expect(recorder.routes == [.hourly(utcOffsetMinutes: 540), .hourly(utcOffsetMinutes: -300)])
    }

    /// The default zone is the system's as it is now, not a copy cached at launch.
    @Test func theDefaultZoneIsTheSystemsCurrentOne() {
        NSTimeZone.resetSystemTimeZone()
        let system = TimeZone.current.secondsFromGMT(for: Self.winter)
        #expect(HourlyCheckIn.systemTimeZone().secondsFromGMT(for: Self.winter) == system)
    }

    @Test func utcHourBoundaries() {
        let hour = 493_000
        let start = Date(timeIntervalSince1970: TimeInterval(hour) * 3600)
        #expect(HourlyCheckIn.utcHour(start) == hour)
        #expect(HourlyCheckIn.utcHour(start.addingTimeInterval(3599.9)) == hour)
        #expect(HourlyCheckIn.utcHour(start.addingTimeInterval(3600)) == hour + 1)
        #expect(HourlyCheckIn.utcHour(start.addingTimeInterval(-0.1)) == hour - 1)
    }
}

// MARK: - Over the wire

/// The real backend and `RemoteConfigService` against a stubbed PostgREST: the request bodies,
/// PGRST202 handling, and the opt-out at refresh.
@MainActor
@Suite(.serialized)
struct HourlyCheckInWireTests {
    static func connection() -> SupabaseBackend.Connection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CheckInFixture.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        let transport = URLSession(configuration: configuration)
        let storage = MemoryAuthStorage()
        let url = URL(string: "https://check-in-test.supabase.co")!
        let client = SupabaseClient(
            supabaseURL: url,
            supabaseKey: "anon-key",
            options: SupabaseClientOptions(auth: .init(storage: storage, autoRefreshToken: false, emitLocalSessionAsInitialSession: true),
                                           global: .init(session: transport))
        )
        return .init(client: client, projectURL: url, authStorage: storage, transport: transport)
    }

    static func service(defaults: UserDefaults) -> RemoteConfigService {
        let backend = SupabaseBackend(connection: connection(), appAccountID: { nil })
        return RemoteConfigService(backend: backend, defaults: defaults, fetchMessages: { Data("[]".utf8) })
    }

    static func json(_ request: URLRequest) -> [String: Any] {
        (request.bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    nonisolated static let missingFunction = Data(#"{"code":"PGRST202","details":null,"hint":null,"message":"Could not find the function public.report_client_hour in the schema cache"}"#.utf8)

    @Test func hourlyBodyIsReportClientsPlusTheOffset() async throws {
        CheckInFixture.reset { _ in (204, Data()) }
        defer { CheckInFixture.reset(nil) }
        let backend = SupabaseBackend(connection: Self.connection(), appAccountID: { nil })
        let id = UUID()
        try await backend.reportClientHour(installID: id, version: "1.2.3", build: "90", osVersion: "iOS 26.1", utcOffsetMinutes: -300)
        try await backend.reportClient(installID: id, version: "1.2.3", build: "90", osVersion: "iOS 26.1")

        let requests = CheckInFixture.requests
        try #require(requests.count == 2)
        #expect(requests[0].url?.path == "/rest/v1/rpc/report_client_hour")
        #expect(requests[1].url?.path == "/rest/v1/rpc/report_client")
        #expect(requests[0].httpMethod == "POST")
        let hourly = Self.json(requests[0]), legacy = Self.json(requests[1])
        #expect(hourly["utc_offset_minutes"] as? Int == -300)
        #expect(legacy["utc_offset_minutes"] == nil)
        #expect(Set(hourly.keys) == Set(legacy.keys).union(["utc_offset_minutes"]), "nothing new but the offset")
        #expect(hourly["install_id"] as? String == id.uuidString.lowercased())
        #expect(hourly["platform"] as? String == "ios")
        #expect(hourly["app_version"] as? String == "1.2.3")
        #expect(hourly["build"] as? String == "90")
        #expect(hourly["os_version"] as? String == "iOS 26.1")
        #expect(hourly["channel"] as? String == "test")
        #expect(hourly["config_keys"] as? [String] == ClientCheckIn.configKeys)
    }

    @Test func pgrst202IsTheMissingFunctionAndNothingElseIs() async throws {
        let backend = SupabaseBackend(connection: Self.connection(), appAccountID: { nil })
        CheckInFixture.reset { _ in (404, Self.missingFunction) }
        defer { CheckInFixture.reset(nil) }
        await #expect(throws: ClientCheckInError.hourlyRPCMissing) {
            try await backend.reportClientHour(installID: UUID(), version: "1", build: nil, osVersion: "iOS 26.1", utcOffsetMinutes: 0)
        }
        // A 404 for another reason (a table, a proxy page) is an ordinary failure.
        CheckInFixture.reset { _ in (404, Data(#"{"code":"PGRST205","message":"Could not find the table"}"#.utf8)) }
        do {
            try await backend.reportClientHour(installID: UUID(), version: "1", build: nil, osVersion: "iOS 26.1", utcOffsetMinutes: 0)
            Issue.record("expected a failure")
        } catch {
            #expect(error as? ClientCheckInError == nil)
        }
        CheckInFixture.reset { _ in (500, Data("oops".utf8)) }
        do {
            try await backend.reportClientHour(installID: UUID(), version: "1", build: nil, osVersion: "iOS 26.1", utcOffsetMinutes: 0)
            Issue.record("expected a failure")
        } catch {
            #expect(error as? ClientCheckInError == nil)
        }
    }

    @Test func refreshFallsBackOnPGRST202AndStaysOnReportClient() async throws {
        CheckInFixture.reset { request in
            switch request.url?.path {
            case "/rest/v1/rpc/report_client_hour": (404, Self.missingFunction)
            case "/rest/v1/rpc/report_client": (204, Data())
            default: (500, Data()) // app_config: keep the cached config
            }
        }
        defer { CheckInFixture.reset(nil) }
        let defaults = HourlyCheckInTests.defaults()
        let service = Self.service(defaults: defaults)
        await service.refresh(force: true)
        await service.checkIn.checkInIfDue()?.value // whatever is still out
        #expect(CheckInFixture.rpcPaths == ["/rest/v1/rpc/report_client_hour", "/rest/v1/rpc/report_client"])
        #expect(Self.json(CheckInFixture.requests.last { $0.url?.path == "/rest/v1/rpc/report_client" }!)["utc_offset_minutes"] == nil)
        #expect(service.checkIn.usesLegacyRPC)
        #expect(service.checkIn.lastHour == HourlyCheckIn.utcHour(Date()))

        // A later hour in the same run goes straight to report_client.
        defaults.removeObject(forKey: HourlyCheckIn.lastHourKey)
        service.checkInIfDue()
        await service.checkIn.checkInIfDue()?.value
        #expect(CheckInFixture.rpcPaths == ["/rest/v1/rpc/report_client_hour", "/rest/v1/rpc/report_client", "/rest/v1/rpc/report_client"])
    }

    @Test func refreshWithShareInstallCountOffSendsNoCheckIn() async {
        CheckInFixture.reset { _ in (500, Data()) }
        defer { CheckInFixture.reset(nil) }
        let service = Self.service(defaults: HourlyCheckInTests.defaults(sharesUsageCount: false))
        await service.refresh(force: true)
        await service.refresh(force: true)
        #expect(CheckInFixture.rpcPaths.isEmpty)
        #expect(CheckInFixture.requests.contains { $0.url?.path == "/rest/v1/app_config" }, "config still loads")
    }

    @Test func launchAndForegroundTogetherSendOneCheckIn() async {
        CheckInFixture.reset { request in request.url?.path.hasPrefix("/rest/v1/rpc/") == true ? (204, Data()) : (500, Data()) }
        defer { CheckInFixture.reset(nil) }
        let service = Self.service(defaults: HourlyCheckInTests.defaults())
        async let launch: Void = service.refresh(force: true)
        async let foreground: Void = service.refresh()
        _ = await (launch, foreground)
        await service.checkIn.checkInIfDue()?.value
        // A foreground inside the 30-second throttle still asks, and the hour is already done.
        await service.refresh()
        #expect(CheckInFixture.rpcPaths == ["/rest/v1/rpc/report_client_hour"])
        #expect(Self.json(CheckInFixture.requests.first { $0.url?.path == "/rest/v1/rpc/report_client_hour" }!)["utc_offset_minutes"] as? Int
                == TimeZone.current.secondsFromGMT() / 60)
    }
}

/// Answers every request to the test project and records it. Used only by
/// `HourlyCheckInWireTests`, which runs serialized.
final class CheckInFixture: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (URLRequest) -> (Int, Data))?
    nonisolated(unsafe) private static var recorded: [URLRequest] = []

    static func reset(_ handler: (@Sendable (URLRequest) -> (Int, Data))?) {
        lock.withLock {
            self.handler = handler
            recorded = []
        }
    }

    static var requests: [URLRequest] { lock.withLock { recorded } }
    static var rpcPaths: [String] { requests.compactMap { $0.url?.path }.filter { $0.hasPrefix("/rest/v1/rpc/") } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "check-in-test.supabase.co" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var copy = request
        copy.httpBody = request.bodyData
        let handler = Self.lock.withLock { () -> (@Sendable (URLRequest) -> (Int, Data))? in
            Self.recorded.append(copy)
            return Self.handler
        }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let (status, data) = handler(copy)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
