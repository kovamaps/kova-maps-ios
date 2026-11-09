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

    func testMaintenancePausesEveryFeature() {
        var config = RemoteConfig()
        XCTAssertTrue(config.allows(.sync))
        config.features.feedback = false
        XCTAssertFalse(config.allows(.feedback))
        XCTAssertTrue(config.allows(.trafficReports))
        config.maintenance.enabled = true
        for feature in [RemoteConfig.Feature.indoorMaps, .trafficReports, .feedback, .incidentFeeds, .sync] {
            XCTAssertFalse(config.allows(feature))
        }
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
}
