import XCTest
@testable import Waypoint

final class RemoteConfigTests: XCTestCase {
    private func rows(_ json: String) -> Data { Data(json.utf8) }

    func testParsesAllKeys() throws {
        let config = try XCTUnwrap(RemoteConfig.parse(rows("""
        [{"key":"maintenance","value":{"enabled":true,"message":"Down"}},
         {"key":"min_version","value":{"ios":"1.2","web":"0.1","message":"Update please"}},
         {"key":"features","value":{"indoor_maps":false,"traffic_reports":true}},
         {"key":"announcement","value":{"enabled":true,"title":"Hi","body":"There","level":"warning","url":"https://kovamaps.com","starts_at":null,"ends_at":"2999-01-01T00:00:00+00:00"}},
         {"key":"future_thing","value":{"x":1}}]
        """)))
        XCTAssertTrue(config.maintenance.enabled)
        XCTAssertEqual(config.maintenance.message, "Down")
        XCTAssertEqual(config.minimumVersion.ios, "1.2")
        XCTAssertFalse(config.features.indoorMaps)
        XCTAssertTrue(config.features.trafficReports)
        XCTAssertTrue(config.features.sync, "missing keys mean enabled")
        XCTAssertEqual(config.announcement.level, .warning)
        XCTAssertEqual(config.announcement.url?.host, "kovamaps.com")
        XCTAssertNotNil(config.announcement.endsAt)
    }

    func testGarbageFallsBackToNormal() {
        XCTAssertNil(RemoteConfig.parse(rows("not json")))
        let config = RemoteConfig.parse(rows("""
        [{"key":"features","value":"nope"},{"key":"announcement","value":{"level":"loud","url":"javascript:alert(1)"}}]
        """))
        XCTAssertEqual(config?.features, RemoteConfig.Features())
        XCTAssertEqual(config?.announcement.level, .info)
        XCTAssertNil(config?.announcement.url, "only http(s) links are accepted")
    }

    func testVersionComparison() {
        var config = RemoteConfig()
        config.minimumVersion.ios = "1.2"
        XCTAssertTrue(config.requiresUpdate(currentVersion: "1.1.9"))
        XCTAssertFalse(config.requiresUpdate(currentVersion: "1.2"))
        XCTAssertFalse(config.requiresUpdate(currentVersion: "1.2.0"))
        XCTAssertFalse(config.requiresUpdate(currentVersion: "1.10"))
        config.minimumVersion.ios = "banana"
        XCTAssertFalse(config.requiresUpdate(currentVersion: "0.1"), "a typo in Tower must not lock anyone out")
        config.minimumVersion.ios = nil
        XCTAssertFalse(config.requiresUpdate(currentVersion: "0.1"))
    }

    func testLatestVersionNudge() throws {
        let config = try XCTUnwrap(RemoteConfig.parse(Data("""
        [{"key":"min_version","value":{"ios":"1.0","android":"2.0","web":"0.1"}},
         {"key":"latest_version","value":{"ios":"1.2.0","android":"9.9","message":"New!","store_urls":{"ios":"https://apps.apple.com/app/id42","android":"https://play.google.com/x"}}}]
        """.utf8)))
        XCTAssertEqual(config.latestVersion.ios, "1.2.0")
        XCTAssertEqual(config.storeURL.absoluteString, "https://apps.apple.com/app/id42")
        XCTAssertTrue(config.updateAvailable(currentVersion: "1.1"))
        XCTAssertFalse(config.updateAvailable(currentVersion: "1.2"))
        XCTAssertFalse(config.requiresUpdate(currentVersion: "1.1"), "Android's minimum must not affect iOS")
        var blocked = config
        blocked.minimumVersion.ios = "1.1"
        XCTAssertTrue(blocked.requiresUpdate(currentVersion: "1.0"))
        XCTAssertFalse(blocked.updateAvailable(currentVersion: "1.0"), "the gate replaces the nudge")
        XCTAssertEqual(RemoteConfig().storeURL.host, "apps.apple.com", "falls back to the known listing")
    }

    func testMaintenancePausesEveryFeature() {
        var config = RemoteConfig()
        XCTAssertTrue(config.allows(.sync))
        config.features.feedback = false
        XCTAssertFalse(config.allows(.feedback))
        XCTAssertTrue(config.allows(.trafficReports))
        config.maintenance.enabled = true
        for feature in [RemoteConfig.Feature.indoorMaps, .trafficReports, .feedback, .incidentFeeds, .sync, .transit] {
            XCTAssertFalse(config.allows(feature))
        }
        // Maintenance never silences the voice, hides the limit or blanks the car mid-drive.
        for feature in [RemoteConfig.Feature.speedLimits, .trafficColoring, .voiceGuidance, .carPlay, .mapTrees] {
            XCTAssertTrue(config.allows(feature))
        }
    }

    private func config(_ json: String) throws -> RemoteConfig {
        try XCTUnwrap(RemoteConfig.parse(Data(json.utf8)))
    }

    /// Each of Tower's switches: absent means on, true means on, false means off.
    func testEverySwitchDefaultsOnAndTurnsOffOnlyOnFalse() throws {
        let keys: [(RemoteConfig.Feature, String)] = [
            (.indoorMaps, "indoor_maps"), (.trafficReports, "traffic_reports"), (.feedback, "feedback"),
            (.incidentFeeds, "incident_feeds"), (.sync, "sync"), (.speedLimits, "speed_limits"),
            (.trafficColoring, "traffic_coloring"), (.transit, "transit"),
            (.voiceGuidance, "voice_guidance"), (.carPlay, "carplay_b17"), (.mapTrees, "map_trees"),
            (.routeRoadMatching, "route_road_matching"), (.tollTrafficCameras, "toll_traffic_cameras"),
        ]
        XCTAssertEqual(Set(keys.map(\.1)).count, RemoteConfig.Feature.allCases.count)
        let absent = try config(#"[{"key":"features","value":{}}]"#)
        let noRow = try config("[]")
        for (feature, key) in keys {
            XCTAssertTrue(absent.allows(feature), "\(key) absent")
            XCTAssertTrue(noRow.allows(feature), "\(key) with no features row")
            XCTAssertTrue(try config(#"[{"key":"features","value":{"\#(key)":true}}]"#).allows(feature), "\(key) true")
            let off = try config(#"[{"key":"features","value":{"\#(key)":false}}]"#)
            XCTAssertFalse(off.allows(feature), "\(key) false")
            // A wrongly typed value is not an explicit false.
            XCTAssertTrue(try config(#"[{"key":"features","value":{"\#(key)":"no"}}]"#).allows(feature), "\(key) garbage")
            // Switching one off leaves the others on.
            for (other, _) in keys where other != feature { XCTAssertTrue(off.allows(other)) }
            XCTAssertEqual(RemoteConfig.Features.key(for: feature), key)
        }
    }

    func testIOSOverrideCanOnlyTakeAway() throws {
        let overridden = try config(#"""
        [{"key":"features","value":{"transit":true,"sync":false}},
         {"key":"platform_overrides","value":{
            "ios":{"features":{"transit":false,"sync":true,"carplay_b17":"nope"},"maintenance":{"enabled":false,"message":""}},
            "android":{"features":{"voice_guidance":false},"maintenance":{"enabled":true,"message":"Android only"}}}}]
        """#)
        XCTAssertFalse(overridden.allows(.transit))        // off for iOS only
        XCTAssertFalse(overridden.allows(.sync))           // an override can't switch a global off back on
        XCTAssertTrue(overridden.allows(.carPlay))         // malformed entry ignored
        XCTAssertTrue(overridden.allows(.voiceGuidance))   // another platform's switch
        XCTAssertFalse(overridden.maintenance.enabled)     // another platform's maintenance

        // No entry, or a malformed one: the global values stand.
        for value in [#"{}"#, #"{"ios":"broken"}"#, #"{"ios":{"features":[1,2]}}"#, #""text""#] {
            let c = try config(#"[{"key":"platform_overrides","value":\#(value)}]"#)
            for feature in RemoteConfig.Feature.allCases { XCTAssertTrue(c.allows(feature), value) }
            XCTAssertFalse(c.maintenance.enabled)
        }
    }

    func testIOSMaintenanceAndAnnouncementOverrides() throws {
        let own = try config(#"""
        [{"key":"maintenance","value":{"enabled":false,"message":"Global"}},
         {"key":"announcement","value":{"enabled":true,"title":"Everyone","body":""}},
         {"key":"platform_overrides","value":{"ios":{
            "maintenance":{"enabled":true,"message":"iPhone fix in progress"},
            "announcement":{"enabled":true,"title":"iPhone only","body":""}}}}]
        """#)
        XCTAssertTrue(own.maintenance.enabled)
        XCTAssertEqual(own.maintenance.message, "iPhone fix in progress")
        XCTAssertEqual(own.announcement.title, "iPhone only")
        XCTAssertFalse(own.allows(.sync))                  // maintenance pauses server features
        XCTAssertEqual(RemoteConfigService.gate(config: own, appVersion: "1.0.0", confirmed: true, navigating: false), .maintenance)

        // Global maintenance still applies when the platform's is off, and a platform
        // announcement that isn't live gives way to the global one.
        let global = try config(#"""
        [{"key":"maintenance","value":{"enabled":true,"message":"Global"}},
         {"key":"announcement","value":{"enabled":true,"title":"Everyone","body":""}},
         {"key":"platform_overrides","value":{"ios":{"maintenance":{"enabled":false,"message":""},"announcement":{"enabled":false}}}}]
        """#)
        XCTAssertTrue(global.maintenance.enabled)
        XCTAssertEqual(global.maintenance.message, "Global")
        XCTAssertEqual(global.announcement.title, "Everyone")

        // What build 5 saved on disk has no override; it must still load.
        let cached = try JSONDecoder().decode(RemoteConfig.self, from: Data(
            #"{"maintenance":{"enabled":false,"message":""},"minimumVersion":{"message":""},"latestVersion":{"message":""},"features":{"sync":false},"announcement":{"enabled":false,"title":"","body":"","level":"info"}}"#.utf8))
        XCTAssertFalse(cached.allows(.sync))
        XCTAssertTrue(cached.allows(.carPlay))
        // And the new shape survives the cache.
        XCTAssertEqual(try JSONDecoder().decode(RemoteConfig.self, from: JSONEncoder().encode(own)), own)
    }

    func testCarScreenNoticeWording() {
        XCTAssertEqual(CarPlayUnavailableViewController.message, "Kova is unavailable in the car right now")
    }

    func testAnnouncementWindow() {
        var a = RemoteConfig.Announcement()
        a.enabled = true
        a.title = "Hello"
        let now = Date()
        XCTAssertTrue(a.isLive(at: now))
        a.startsAt = now.addingTimeInterval(60)
        XCTAssertFalse(a.isLive(at: now))
        a.startsAt = now.addingTimeInterval(-60)
        a.endsAt = now
        XCTAssertFalse(a.isLive(at: now), "ends_at is exclusive")
        a.endsAt = nil
        a.title = ""
        XCTAssertFalse(a.isLive(at: now), "an empty banner is never shown")
    }

    func testMessagesParseAndSortOldestFirst() {
        let messages = RemoteMessage.parse(rows("""
        [{"id":"0E1C2B3A-0000-4000-8000-000000000002","title":"Second","body":"b","level":"critical","url":null,"created_at":"2026-11-09T10:00:00+00:00"},
         {"id":"0E1C2B3A-0000-4000-8000-000000000001","title":"First","body":"a","level":"info","url":"https://x.com","created_at":"2026-11-08T10:00:00.123+00:00"},
         {"id":"bad","title":"x","body":"y"}]
        """))
        XCTAssertEqual(messages.map(\.title), ["First", "Second"])
        XCTAssertEqual(messages.last?.level, .critical)
    }

    func testConfigRoundTripsThroughCache() throws {
        var config = RemoteConfig()
        config.features.sync = false
        config.announcement.enabled = true
        config.announcement.url = URL(string: "https://kovamaps.com")
        let data = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(RemoteConfig.self, from: data), config)
    }

    func testGatesNeedTowersWordFromThisLaunchAndNeverCoverATrip() {
        var config = RemoteConfig()
        config.maintenance.enabled = true
        typealias Service = RemoteConfigService
        XCTAssertEqual(Service.gate(config: config, appVersion: "1.0.0", confirmed: true, navigating: false), .maintenance)
        // Only the copy on disk says so (no signal since): the app opens normally.
        XCTAssertNil(Service.gate(config: config, appVersion: "1.0.0", confirmed: false, navigating: false))
        XCTAssertNil(Service.gate(config: config, appVersion: "1.0.0", confirmed: true, navigating: true))
        config.minimumVersion.ios = "1.2.0"
        XCTAssertEqual(Service.gate(config: config, appVersion: "1.0.0", confirmed: true, navigating: false), .update)
        XCTAssertNil(Service.gate(config: config, appVersion: "1.0.0", confirmed: false, navigating: false))
        config.maintenance.enabled = false
        XCTAssertNil(Service.gate(config: config, appVersion: "1.2.0", confirmed: true, navigating: false))
    }

    // MARK: - Check-in

    func testCheckInNamesEveryKeyThisBuildHonours() {
        let keys = ClientCheckIn.configKeys
        XCTAssertEqual(Set(keys).count, keys.count, "no key twice")
        XCTAssertLessThanOrEqual(keys.count, 64)
        for key in keys {
            XCTAssertNotNil(key.range(of: "^[a-z0-9_.]+$", options: .regularExpression), "Tower drops \(key)")
        }
        for expected in ["maintenance", "min_version", "latest_version", "announcement", "platform_overrides",
                         "features.speed_limits", "features.carplay_b17", "features.transit",
                         "features.traffic_coloring", "features.voice_guidance", "features.indoor_maps"] {
            XCTAssertTrue(keys.contains(expected), "\(expected) is honoured but not reported")
        }
        XCTAssertEqual(keys.filter { $0.hasPrefix("features.") }.count, RemoteConfig.Feature.allCases.count)
    }

    func testCheckInChannel() {
        XCTAssertEqual(ClientCheckIn.channel(isDebugBuild: false, isSimulator: false, isRunningTests: false, receiptName: "receipt"), "production")
        XCTAssertEqual(ClientCheckIn.channel(isDebugBuild: false, isSimulator: false, isRunningTests: false, receiptName: "sandboxReceipt"), "beta")
        XCTAssertEqual(ClientCheckIn.channel(isDebugBuild: true, isSimulator: false, isRunningTests: false, receiptName: "sandboxReceipt"), "dev")
        XCTAssertEqual(ClientCheckIn.channel(isDebugBuild: false, isSimulator: true, isRunningTests: false, receiptName: nil), "dev")
        XCTAssertEqual(ClientCheckIn.channel(isDebugBuild: true, isSimulator: true, isRunningTests: true, receiptName: nil), "test")
        XCTAssertEqual(ClientCheckIn.channel, "test", "this run must not count as an install")
    }
}
