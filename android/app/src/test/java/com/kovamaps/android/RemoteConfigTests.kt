package com.kovamaps.android

import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.remote.ClientCheckIn
import com.kovamaps.android.data.remote.ClientReport
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteConfig.Feature
import com.kovamaps.android.data.remote.RemoteConfigService
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.data.remote.RemoteMessage
import com.kovamaps.android.data.remote.RemoteState
import com.kovamaps.android.data.remote.RemoteState.Gate
import com.kovamaps.android.data.remote.RemoteStorage
import com.kovamaps.android.data.remote.RemoteTransport
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.IOException
import java.time.Instant

/** Kova Tower's app controls: the same cases the iPhone app's RemoteConfigTests cover, and the service's fail-safes. */
@OptIn(ExperimentalCoroutinesApi::class)
class RemoteConfigTests {
    @Before fun resetBefore() = RemoteFlags.set(RemoteConfig.NORMAL)
    @After fun resetAfter() = RemoteFlags.set(RemoteConfig.NORMAL)

    private fun config(json: String): RemoteConfig = RemoteConfig.parse(json) ?: error("did not parse: $json")
    private val now: Instant = Instant.parse("2026-11-22T12:00:00Z")

    // MARK: - Parsing

    @Test fun parsesAllKeys() {
        val c = config(
            """
            [{"key":"maintenance","value":{"enabled":true,"message":"Down"}},
             {"key":"min_version","value":{"android":"1.2","ios":"9.0","web":"0.1","message":"Update please"}},
             {"key":"features","value":{"indoor_maps":false,"traffic_reports":true}},
             {"key":"announcement","value":{"enabled":true,"title":"Hi","body":"There","level":"warning","url":"https://kovamaps.com","starts_at":null,"ends_at":"2999-01-01T00:00:00+00:00"}},
             {"key":"future_thing","value":{"x":1}}]
            """,
        )
        assertTrue(c.maintenance.enabled)
        assertEquals("Down", c.maintenance.message)
        assertEquals("1.2", c.minimumVersion.android)
        assertEquals("Update please", c.minimumVersion.message)
        assertTrue("indoor_maps" in c.disabledFeatures)
        assertFalse("traffic_reports" in c.disabledFeatures)
        assertFalse("missing keys mean enabled", "sync" in c.disabledFeatures)
        val a = c.announcement(now)
        assertEquals(RemoteConfig.Level.WARNING, a.level)
        assertEquals("https://kovamaps.com", a.url)
        assertNull(a.startsAt)
        assertEquals(Instant.parse("2999-01-01T00:00:00Z"), a.endsAt)
        assertTrue(a.isLive(now))
    }

    @Test fun garbageFallsBackToNormal() {
        for (notRows in listOf("not json", "", "{}", "\"text\"", "null", "42", "{\"message\":\"JWT expired\"}")) {
            assertNull(notRows, RemoteConfig.parse(notRows))
        }
        // An empty table is a valid answer: every default.
        assertEquals(RemoteConfig.NORMAL, config("[]"))
        val c = config(
            """
            [{"key":"features","value":"nope"},
             {"key":"maintenance","value":{"enabled":"true","message":7}},
             {"key":"min_version","value":{"android":12,"message":null}},
             {"key":"latest_version","value":[1,2]},
             {"key":"announcement","value":{"enabled":1,"level":"loud","url":"javascript:alert(1)","starts_at":"soon","ends_at":5}},
             {"key":7,"value":{}}, {"value":{"enabled":true}}, {"key":"maintenance"}, "row", null, 3]
            """,
        )
        assertEquals(RemoteConfig.NORMAL, c)
        for (feature in Feature.entries) assertTrue(c.allows(feature))
        assertFalse(c.requiresUpdate("0.0.1"))
        assertFalse(c.updateAvailable("0.0.1"))
        // An unknown level is "info", and a link that is not http(s) is dropped, without losing the rest.
        val a = config("""[{"key":"announcement","value":{"enabled":true,"title":"T","level":"loud","url":"javascript:alert(1)"}}]""").announcement(now)
        assertTrue(a.enabled)
        assertEquals(RemoteConfig.Level.INFO, a.level)
        assertNull("only http(s) links are accepted", a.url)
    }

    @Test fun oneBadKeyDoesNotSpoilTheOthers() {
        val c = config(
            """
            [{"key":"maintenance","value":"broken"},
             {"key":"features","value":{"sync":false,"feedback":"off"}},
             {"key":"min_version","value":{"android":"2.0"}}]
            """,
        )
        assertFalse(c.maintenance.enabled)
        assertFalse(c.allows(Feature.SYNC))
        assertTrue(c.allows(Feature.FEEDBACK))
        assertTrue(c.requiresUpdate("1.9"))
    }

    @Test fun onlyWebLinksAreAccepted() {
        assertEquals("https://kovamaps.com/a?b=1", RemoteConfig.webUrl("https://kovamaps.com/a?b=1"))
        assertEquals("HTTP://kovamaps.com", RemoteConfig.webUrl("HTTP://kovamaps.com"))
        for (bad in listOf("", "kovamaps.com", "javascript:alert(1)", "intent://x#Intent;end", "market://details?id=x", "file:///etc/hosts", "https://", "https:kovamaps.com", "ht tp://x.com")) {
            assertNull(bad, RemoteConfig.webUrl(bad))
        }
    }

    // MARK: - Versions

    @Test fun versionComparison() {
        fun below(current: String, target: String) = RemoteConfig.isVersionBelow(current, target)
        assertTrue(below("1.1.9", "1.2"))
        assertFalse(below("1.2", "1.2"))
        assertFalse("1.2 == 1.2.0", below("1.2.0", "1.2"))
        assertFalse(below("1.2", "1.2.0"))
        assertTrue(below("1.2", "1.2.1"))
        assertTrue("1.10 > 1.9", below("1.9", "1.10"))
        assertFalse(below("1.10", "1.9"))
        assertFalse(below("1.10", "1.2"))
        assertTrue(below("0.9.9", "1"))
        assertFalse(below("2", "1.9.9"))
        assertTrue("surrounding spaces are not a typo", below(" 1.0 ", " 1.1 "))
        assertTrue("leading zeros", below("1.02", "1.10"))
        // Empty, missing or anything other than digits and dots never blocks or nudges.
        for (bad in listOf("", " ", ".", "..", "banana", "1.2-beta", "v1.2", "1.2a", "1,2", "-1", "+1.2", "1.2 (5)", "１.２", "99999999999999999999999.1")) {
            assertFalse("target '$bad'", below("0.1", bad))
            assertFalse("current '$bad'", below(bad, "9.9"))
        }
    }

    @Test fun minimumVersion() {
        var c = RemoteConfig(minimumVersion = RemoteConfig.MinimumVersion(android = "1.2"))
        assertTrue(c.requiresUpdate("1.1.9"))
        assertFalse(c.requiresUpdate("1.2"))
        assertFalse(c.requiresUpdate("1.2.0"))
        assertFalse(c.requiresUpdate("1.10"))
        assertFalse("an unreadable running version is never locked out", c.requiresUpdate(""))
        c = RemoteConfig(minimumVersion = RemoteConfig.MinimumVersion(android = "banana"))
        assertFalse("a typo in Tower must not lock anyone out", c.requiresUpdate("0.1"))
        assertFalse(RemoteConfig().requiresUpdate("0.1"))
        assertNull("an empty minimum is no minimum", config("""[{"key":"min_version","value":{"android":""}}]""").minimumVersion.android)
    }

    @Test fun latestVersionNudge() {
        val c = config(
            """
            [{"key":"min_version","value":{"ios":"2.0","android":"1.0","web":"0.1"}},
             {"key":"latest_version","value":{"ios":"9.9","android":"1.2.0","message":"New!","store_urls":{"ios":"https://apps.apple.com/app/id42","android":"https://play.google.com/store/apps/details?id=x"}}}]
            """,
        )
        assertEquals("1.2.0", c.latestVersion.android)
        assertEquals("New!", c.latestVersion.message)
        assertEquals("https://play.google.com/store/apps/details?id=x", c.storeUrl)
        assertTrue(c.updateAvailable("1.1"))
        assertFalse(c.updateAvailable("1.2"))
        assertFalse(c.updateAvailable("1.3"))
        assertFalse("the iPhone minimum must not affect Android", c.requiresUpdate("1.1"))
        val blocked = c.copy(minimumVersion = RemoteConfig.MinimumVersion(android = "1.1"))
        assertTrue(blocked.requiresUpdate("1.0"))
        assertFalse("the gate replaces the nudge", blocked.updateAvailable("1.0"))
        assertEquals("falls back to the known listing", RemoteConfig.DEFAULT_STORE_URL, RemoteConfig().storeUrl)
        assertEquals(RemoteConfig.DEFAULT_STORE_URL, config("""[{"key":"latest_version","value":{"android":"2.0","store_urls":{"android":"market://details?id=x"}}}]""").storeUrl)
        assertFalse("a typo in the latest version never nudges", config("""[{"key":"latest_version","value":{"android":"2.0-rc1"}}]""").updateAvailable("1.0"))
    }

    @Test fun updateNudgeIsRememberedPerLatestVersion() {
        val c = config("""[{"key":"latest_version","value":{"android":"1.2.0"}}]""")
        assertTrue(RemoteState(config = c).showsUpdateNudge("1.1", navigating = false))
        assertFalse(RemoteState(config = c).showsUpdateNudge("1.1", navigating = true))
        assertFalse(RemoteState(config = c, dismissedUpdate = "1.2.0").showsUpdateNudge("1.1", navigating = false))
        assertTrue("a newer latest shows it again", RemoteState(config = c, dismissedUpdate = "1.1.5").showsUpdateNudge("1.1", navigating = false))
        assertFalse(RemoteState(config = c).showsUpdateNudge("1.2.0", navigating = false))
    }

    // MARK: - Features and maintenance

    @Test fun maintenancePausesTheServerFeaturesOnly() {
        var c = RemoteConfig()
        assertTrue(c.allows(Feature.SYNC))
        c = c.copy(disabledFeatures = setOf("feedback"))
        assertFalse(c.allows(Feature.FEEDBACK))
        assertTrue(c.allows(Feature.TRAFFIC_REPORTS))
        c = c.copy(globalMaintenance = RemoteConfig.Maintenance(enabled = true))
        for (feature in listOf(Feature.INDOOR_MAPS, Feature.TRAFFIC_REPORTS, Feature.FEEDBACK, Feature.INCIDENT_FEEDS, Feature.SYNC, Feature.TRANSIT)) {
            assertFalse(feature.name, c.allows(feature))
        }
        // Maintenance never silences the voice, hides the limit or blanks the car mid-drive.
        for (feature in listOf(Feature.SPEED_LIMITS, Feature.TRAFFIC_COLORING, Feature.VOICE_GUIDANCE, Feature.ANDROID_AUTO)) {
            assertTrue(feature.name, c.allows(feature))
        }
        assertEquals("every switch is in one list or the other", 10, Feature.entries.size)
    }

    /** Each of Tower's switches: absent means on, true means on, only false means off. */
    @Test fun everySwitchDefaultsOnAndTurnsOffOnlyOnFalse() {
        val keys = mapOf(
            Feature.INDOOR_MAPS to "indoor_maps", Feature.TRAFFIC_REPORTS to "traffic_reports", Feature.FEEDBACK to "feedback",
            Feature.INCIDENT_FEEDS to "incident_feeds", Feature.SYNC to "sync", Feature.SPEED_LIMITS to "speed_limits",
            Feature.TRAFFIC_COLORING to "traffic_coloring", Feature.TRANSIT to "transit",
            Feature.VOICE_GUIDANCE to "voice_guidance", Feature.ANDROID_AUTO to "android_auto",
        )
        assertEquals(Feature.entries.toSet(), keys.keys)
        assertEquals(Feature.entries.size, keys.values.toSet().size)
        val absent = config("""[{"key":"features","value":{}}]""")
        val noRow = config("[]")
        for ((feature, key) in keys) {
            assertEquals(key, feature.key)
            assertTrue("$key absent", absent.allows(feature))
            assertTrue("$key with no features row", noRow.allows(feature))
            assertTrue("$key true", config("""[{"key":"features","value":{"$key":true}}]""").allows(feature))
            val off = config("""[{"key":"features","value":{"$key":false}}]""")
            assertFalse("$key false", off.allows(feature))
            // A wrongly typed value is not an explicit false.
            for (garbage in listOf("\"no\"", "\"false\"", "0", "null", "[]", "{}")) {
                assertTrue("$key $garbage", config("""[{"key":"features","value":{"$key":$garbage}}]""").allows(feature))
            }
            // Switching one off leaves the others on.
            for (other in Feature.entries) if (other != feature) assertTrue(off.allows(other))
        }
    }

    @Test fun androidOverrideCanOnlyTakeAway() {
        val c = config(
            """
            [{"key":"features","value":{"transit":true,"sync":false}},
             {"key":"platform_overrides","value":{
                "android":{"features":{"transit":false,"sync":true,"android_auto":"nope"},"maintenance":{"enabled":false,"message":""}},
                "ios":{"features":{"voice_guidance":false},"maintenance":{"enabled":true,"message":"iPhone only"}}}}]
            """,
        )
        assertFalse("off for Android only", c.allows(Feature.TRANSIT))
        assertFalse("an override can't switch a global off back on", c.allows(Feature.SYNC))
        assertTrue("malformed entry ignored", c.allows(Feature.ANDROID_AUTO))
        assertTrue("another platform's switch", c.allows(Feature.VOICE_GUIDANCE))
        assertFalse("another platform's maintenance", c.maintenance.enabled)

        // No entry, or a malformed one: the global values stand.
        for (value in listOf("{}", """{"android":"broken"}""", """{"android":{"features":[1,2]}}""", """{"android":{"maintenance":true,"announcement":"x"}}""", "\"text\"")) {
            val plain = config("""[{"key":"platform_overrides","value":$value}]""")
            for (feature in Feature.entries) assertTrue(value, plain.allows(feature))
            assertFalse(value, plain.maintenance.enabled)
            assertFalse(value, plain.announcement(now).isLive(now))
        }
    }

    @Test fun androidMaintenanceAndAnnouncementOverrides() {
        val own = config(
            """
            [{"key":"maintenance","value":{"enabled":false,"message":"Global"}},
             {"key":"announcement","value":{"enabled":true,"title":"Everyone","body":""}},
             {"key":"platform_overrides","value":{"android":{
                "maintenance":{"enabled":true,"message":"Android fix in progress"},
                "announcement":{"enabled":true,"title":"Android only","body":""}}}}]
            """,
        )
        assertTrue(own.maintenance.enabled)
        assertEquals("Android fix in progress", own.maintenance.message)
        assertEquals("Android only", own.announcement(now).title)
        assertFalse("maintenance pauses server features", own.allows(Feature.SYNC))
        assertEquals(Gate.MAINTENANCE, RemoteState.gate(own, "1.0.0", confirmed = true, navigating = false))

        // The platform's maintenance borrows the global message when it has none of its own.
        val borrowed = config(
            """[{"key":"maintenance","value":{"enabled":false,"message":"Global"}},
                {"key":"platform_overrides","value":{"android":{"maintenance":{"enabled":true,"message":""}}}}]""",
        )
        assertEquals("Global", borrowed.maintenance.message)

        // Global maintenance still applies when the platform's is off, and a platform
        // announcement that isn't live gives way to the global one.
        val global = config(
            """
            [{"key":"maintenance","value":{"enabled":true,"message":"Global"}},
             {"key":"announcement","value":{"enabled":true,"title":"Everyone","body":""}},
             {"key":"platform_overrides","value":{"android":{"maintenance":{"enabled":false,"message":""},
                "announcement":{"enabled":true,"title":"Later","starts_at":"2999-01-01T00:00:00Z"}}}}]
            """,
        )
        assertTrue(global.maintenance.enabled)
        assertEquals("Global", global.maintenance.message)
        assertEquals("Everyone", global.announcement(now).title)
    }

    // MARK: - Gates

    @Test fun updateRequiredWinsOverMaintenance() {
        val both = config(
            """[{"key":"maintenance","value":{"enabled":true,"message":"Down"}},{"key":"min_version","value":{"android":"1.2.0"}}]""",
        )
        assertEquals(Gate.UPDATE, RemoteState.gate(both, "1.0.0", confirmed = true, navigating = false))
        assertEquals(Gate.MAINTENANCE, RemoteState.gate(both, "1.2.0", confirmed = true, navigating = false))
        assertEquals("an unreadable version falls through to maintenance, never to the update gate", Gate.MAINTENANCE, RemoteState.gate(both, "dev", confirmed = true, navigating = false))
        assertNull(RemoteState.gate(RemoteConfig.NORMAL, "1.0.0", confirmed = true, navigating = false))
    }

    @Test fun gatesNeedTowersWordFromThisLaunchAndNeverCoverATrip() {
        var c = RemoteConfig(globalMaintenance = RemoteConfig.Maintenance(enabled = true))
        assertEquals(Gate.MAINTENANCE, RemoteState.gate(c, "1.0.0", confirmed = true, navigating = false))
        // Only the copy on disk says so (no signal since): the app opens normally.
        assertNull(RemoteState.gate(c, "1.0.0", confirmed = false, navigating = false))
        assertNull(RemoteState.gate(c, "1.0.0", confirmed = true, navigating = true))
        c = c.copy(minimumVersion = RemoteConfig.MinimumVersion(android = "1.2.0"))
        assertEquals(Gate.UPDATE, RemoteState.gate(c, "1.0.0", confirmed = true, navigating = false))
        assertNull(RemoteState.gate(c, "1.0.0", confirmed = false, navigating = false))
        assertNull(RemoteState.gate(c, "1.0.0", confirmed = true, navigating = true))
        c = c.copy(globalMaintenance = RemoteConfig.Maintenance())
        assertNull(RemoteState.gate(c, "1.2.0", confirmed = true, navigating = false))
    }

    // MARK: - Announcement

    @Test fun announcementWindow() {
        var a = RemoteConfig.Announcement(enabled = true, title = "Hello")
        assertTrue(a.isLive(now))
        assertFalse(a.copy(enabled = false).isLive(now))
        a = a.copy(startsAt = now.plusSeconds(60))
        assertFalse(a.isLive(now))
        a = a.copy(startsAt = now)
        assertTrue("starts_at is inclusive", a.isLive(now))
        a = a.copy(startsAt = now.minusSeconds(60), endsAt = now)
        assertFalse("ends_at is exclusive", a.isLive(now))
        assertTrue(a.isLive(now.minusSeconds(1)))
        a = a.copy(endsAt = null, title = "")
        assertFalse("an empty banner is never shown", a.isLive(now))
        assertTrue("a body alone is enough", a.copy(body = "Body").isLive(now))
    }

    @Test fun announcementDatesAcceptEveryIsoForm() {
        val expected = Instant.parse("2026-11-09T10:00:00Z")
        for (form in listOf("2026-11-09T10:00:00Z", "2026-11-09T10:00:00+00:00", "2026-11-09T05:00:00-05:00", "2026-11-09T10:00:00.000Z", "2026-11-09T10:00:00.000000+00:00")) {
            assertEquals(form, expected, RemoteConfig.date(form))
        }
        assertEquals(Instant.parse("2026-11-09T10:00:00.123Z"), RemoteConfig.date("2026-11-09T10:00:00.123+00:00"))
        for (bad in listOf("", "soon", "2026-11-09", "1762682400")) assertNull(bad, RemoteConfig.date(bad))
    }

    @Test fun announcementDismissalIsKeyedOnTitleBodyAndStart() {
        val a = RemoteConfig.Announcement(enabled = true, title = "Hello", body = "World", startsAt = now.minusSeconds(60))
        val c = RemoteConfig(globalAnnouncement = a)
        assertEquals(a, RemoteState(config = c).liveAnnouncement(now, navigating = false))
        assertNull("never over a trip", RemoteState(config = c).liveAnnouncement(now, navigating = true))
        val dismissed = RemoteState(config = c, dismissedAnnouncement = a.dismissalKey)
        assertNull(dismissed.liveAnnouncement(now, navigating = false))
        // Editing the text or the start shows it again; the level, link and end do not.
        for (edited in listOf(a.copy(title = "Hello!"), a.copy(body = "World!"), a.copy(startsAt = now.minusSeconds(30)), a.copy(startsAt = null))) {
            assertNotNull(dismissed.copy(config = RemoteConfig(globalAnnouncement = edited)).liveAnnouncement(now, navigating = false))
        }
        for (same in listOf(a.copy(level = RemoteConfig.Level.CRITICAL), a.copy(url = "https://kovamaps.com"), a.copy(endsAt = now.plusSeconds(60)))) {
            assertNull(dismissed.copy(config = RemoteConfig(globalAnnouncement = same)).liveAnnouncement(now, navigating = false))
        }
    }

    // MARK: - Messages

    private val messagesJson = """
        [{"id":"0E1C2B3A-0000-4000-8000-000000000002","title":"Second","body":"b","level":"critical","url":null,"created_at":"2026-11-09T10:00:00+00:00"},
         {"id":"0e1c2b3a-0000-4000-8000-000000000001","title":"First","body":"a","level":"info","url":"https://x.com","created_at":"2026-11-08T10:00:00.123+00:00"},
         {"id":"0e1c2b3a-0000-4000-8000-000000000003","title":"Third","body":"c","level":"shouty","url":"ftp://x.com","created_at":"2026-11-10T10:00:00Z"},
         {"id":"bad","title":"x","body":"y"},
         {"id":"0e1c2b3a-0000-4000-8000-000000000004","title":"No body"},
         {"id":"0e1c2b3a-0000-4000-8000-000000000001","title":"Duplicate","body":"a","created_at":"2026-11-11T10:00:00Z"},
         "row"]
    """

    @Test fun messagesParseAndSortOldestFirst() {
        val messages = RemoteMessage.parse(messagesJson)
        assertEquals(listOf("First", "Second", "Third"), messages.map { it.title })
        assertEquals("0e1c2b3a-0000-4000-8000-000000000002", messages[1].id)
        assertEquals(RemoteConfig.Level.CRITICAL, messages[1].level)
        assertEquals("https://x.com", messages[0].url)
        assertEquals("an unknown level is info", RemoteConfig.Level.INFO, messages[2].level)
        assertNull("only http(s) links", messages[2].url)
        for (notRows in listOf("not json", "", "{}", "null")) assertTrue(RemoteMessage.parse(notRows).isEmpty())
        // A row with no readable date sorts first rather than being lost.
        val undated = RemoteMessage.parse("""[{"id":"0e1c2b3a-0000-4000-8000-000000000009","title":"t","body":"b","created_at":"??"}]""" )
        assertEquals(Instant.EPOCH, undated.single().createdAt)
    }

    @Test fun shownMessagesAreSkippedAndTheListKeepsTheLast500() {
        val messages = RemoteMessage.parse(messagesJson)
        assertEquals(listOf("First", "Third"), RemoteMessage.unread(messages, listOf(messages[1].id)).map { it.title })
        assertEquals(messages, RemoteMessage.unread(messages, emptyList()))

        var shown = emptyList<String>()
        for (i in 1..600) shown = RemoteMessage.remember(shown, "id-$i")
        assertEquals(500, shown.size)
        assertEquals("id-101", shown.first())
        assertEquals("id-600", shown.last())
        // Showing one again moves it to the newest end instead of storing it twice.
        shown = RemoteMessage.remember(shown, "id-101")
        assertEquals(500, shown.size)
        assertEquals("id-102", shown.first())
        assertEquals("id-101", shown.last())
    }

    // MARK: - Check-in

    @Test fun checkInNamesEveryKeyThisBuildReads() {
        val keys = ClientCheckIn.configKeys
        assertEquals("no key twice", keys.size, keys.toSet().size)
        assertTrue(keys.size <= 64)
        for (key in keys) assertTrue("Tower drops $key", Regex("^[a-z0-9_.]+$").matches(key))
        for (expected in listOf("maintenance", "min_version", "latest_version", "announcement", "platform_overrides", "features.sync", "features.traffic_reports", "features.android_auto", "features.voice_guidance")) {
            assertTrue(expected, expected in keys)
        }
        assertEquals(Feature.entries.size, keys.count { it.startsWith("features.") })
        assertEquals("dev", ClientCheckIn.channel(isDebugBuild = true))
        assertEquals("production", ClientCheckIn.channel(isDebugBuild = false))
    }

    // MARK: - Service

    private class FakeStorage(vararg initial: Pair<String, String>) : RemoteStorage {
        val values = mutableMapOf(*initial)
        override fun get(key: String): String? = values[key]
        override fun put(key: String, value: String?) { if (value == null) values.remove(key) else values[key] = value }
    }

    private class FakeTransport : RemoteTransport {
        override var isConfigured = true
        var config: () -> String = { "[]" }
        var messages: () -> String = { "[]" }
        var report: (ClientReport) -> Unit = {}
        var configCalls = 0
        var messageCalls = 0
        val reports = mutableListOf<ClientReport>()
        val reads = mutableListOf<String>()
        override suspend fun config(): String { configCalls++; return config.invoke() }
        override suspend fun messages(): String { messageCalls++; return messages.invoke() }
        override suspend fun report(report: ClientReport) { reports += report; this.report.invoke(report) }
        override suspend fun markRead(messageId: String) { reads += messageId }
    }

    private var clock = 1_000_000L

    private fun TestScope.service(transport: FakeTransport, storage: FakeStorage = FakeStorage(), version: String = "1.0.0") =
        RemoteConfigService(transport, storage, this, appVersion = version, build = "7", osVersion = "Android 15", channel = "test", elapsedMillis = { clock })

    private val maintenanceOn = """[{"key":"maintenance","value":{"enabled":true,"message":"Down"}},{"key":"features","value":{"voice_guidance":false}}]"""

    @Test fun everythingIsAllowedBeforeAnyConfigIsLoaded() = runTest {
        for (feature in Feature.entries) assertTrue(RemoteFlags.allows(feature))
        val transport = FakeTransport().apply { isConfigured = false }
        val service = service(transport)
        service.refresh()
        advanceUntilIdle()
        assertEquals(RemoteState(), service.state.value)
        assertEquals("a build with no Supabase keys asks for nothing", 0, transport.configCalls + transport.messageCalls + transport.reports.size)
        for (feature in Feature.entries) assertTrue(RemoteFlags.allows(feature))
    }

    @Test fun aFetchedConfigAppliesAndIsCached() = runTest {
        val transport = FakeTransport().apply { config = { maintenanceOn } }
        val storage = FakeStorage()
        val service = service(transport, storage)
        assertNull(service.state.value.gate("1.0.0", navigating = false))
        service.refresh()
        advanceUntilIdle()
        assertTrue(service.state.value.confirmedThisLaunch)
        assertEquals(Gate.MAINTENANCE, service.state.value.gate("1.0.0", navigating = false))
        assertFalse("maintenance pauses sync", RemoteFlags.allows(Feature.SYNC))
        assertFalse(RemoteFlags.allows(Feature.TRAFFIC_REPORTS))
        assertFalse("its own switch is off", RemoteFlags.allows(Feature.VOICE_GUIDANCE))
        assertTrue("maintenance leaves the limit alone", RemoteFlags.allows(Feature.SPEED_LIMITS))
        assertEquals(maintenanceOn, storage.values[RemoteConfigService.KEY_CONFIG])

        // "Try again" after the maintenance ends lifts the gate at once, inside the 30 seconds.
        transport.config = { "[]" }
        service.refresh(force = true)
        advanceUntilIdle()
        assertNull(service.state.value.gate("1.0.0", navigating = false))
        assertTrue(RemoteFlags.allows(Feature.SYNC))
        assertEquals("[]", storage.values[RemoteConfigService.KEY_CONFIG])
    }

    @Test fun theCachedConfigAppliesBeforeTheNetworkAnswersButNeverGates() = runTest {
        val cached = """[{"key":"maintenance","value":{"enabled":true}},{"key":"min_version","value":{"android":"9.0"}},{"key":"features","value":{"speed_limits":false}}]"""
        val service = service(FakeTransport(), FakeStorage(RemoteConfigService.KEY_CONFIG to cached))
        // No fetch yet: the switches are already in force, the full-screen gates are not.
        assertFalse(RemoteFlags.allows(Feature.SPEED_LIMITS))
        assertFalse(RemoteFlags.allows(Feature.SYNC))
        assertTrue(service.state.value.config.maintenance.enabled)
        assertFalse(service.state.value.confirmedThisLaunch)
        assertNull(service.state.value.gate("1.0.0", navigating = false))
        // A corrupt cache is the same as none.
        val corrupt = service(FakeTransport(), FakeStorage(RemoteConfigService.KEY_CONFIG to "{{{"))
        assertEquals(RemoteConfig.NORMAL, corrupt.state.value.config)
        for (feature in Feature.entries) assertTrue(RemoteFlags.allows(feature))
    }

    @Test fun everyKindOfFailureKeepsTheAppWorking() = runTest {
        val failures: List<() -> String> = listOf(
            { throw IOException("no network") },
            { throw java.net.SocketTimeoutException("timeout") },
            { throw HttpException(500, "boom") },
            { throw HttpException(401, """{"message":"JWT expired"}""") },
            { throw IllegalStateException("anything else") },
            { "not json" },
            { "" },
            { """{"code":"PGRST301","message":"JWT expired"}""" },
        )
        // With no cache: the defaults.
        for (failure in failures) {
            val transport = FakeTransport().apply { config = failure }
            val storage = FakeStorage()
            val service = service(transport, storage)
            service.refresh(force = true)
            advanceUntilIdle()
            assertEquals(RemoteConfig.NORMAL, service.state.value.config)
            assertFalse(service.state.value.confirmedThisLaunch)
            assertNull(service.state.value.gate("0.0.1", navigating = false))
            for (feature in Feature.entries) assertTrue(RemoteFlags.allows(feature))
            assertNull("nothing unparsed is cached", storage.values[RemoteConfigService.KEY_CONFIG])
        }
        // With a cache: the cache stays, on disk and in force.
        val cached = """[{"key":"features","value":{"sync":false}}]"""
        for (failure in failures) {
            val transport = FakeTransport().apply { config = failure }
            val storage = FakeStorage(RemoteConfigService.KEY_CONFIG to cached)
            val service = service(transport, storage)
            service.refresh(force = true)
            advanceUntilIdle()
            assertEquals(setOf("sync"), service.state.value.config.disabledFeatures)
            assertFalse(RemoteFlags.allows(Feature.SYNC))
            assertTrue(RemoteFlags.allows(Feature.TRAFFIC_REPORTS))
            assertEquals(cached, storage.values[RemoteConfigService.KEY_CONFIG])
        }
    }

    @Test fun aFailedRefetchKeepsTheConfigFromThisLaunch() = runTest {
        val transport = FakeTransport().apply { config = { maintenanceOn } }
        val service = service(transport)
        service.refresh()
        transport.config = { throw IOException("gone") }
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(Gate.MAINTENANCE, service.state.value.gate("1.0.0", navigating = false))
    }

    @Test fun configAndMessagesFailIndependently() = runTest {
        val transport = FakeTransport().apply {
            config = { throw IOException("config down") }
            messages = { messagesJson }
        }
        val service = service(transport)
        service.refresh()
        advanceUntilIdle()
        assertEquals(listOf("First", "Second", "Third"), service.state.value.pendingMessages.map { it.title })
        assertEquals(RemoteConfig.NORMAL, service.state.value.config)

        transport.config = { maintenanceOn }
        transport.messages = { throw IOException("messages down") }
        service.refresh(force = true)
        advanceUntilIdle()
        assertTrue(service.state.value.config.maintenance.enabled)
        assertEquals("a failed fetch keeps the cards already waiting", 3, service.state.value.pendingMessages.size)
    }

    @Test fun refreshesAtMostOnceEvery30Seconds() = runTest {
        val transport = FakeTransport()
        val service = service(transport)
        service.refresh()
        service.refresh()
        clock += 29_999
        service.refresh()
        assertEquals(1, transport.configCalls)
        assertEquals(1, transport.messageCalls)
        clock += 1
        service.refresh()
        assertEquals(2, transport.configCalls)
        service.refresh(force = true)
        assertEquals(3, transport.configCalls)
        // A failed attempt counts too: no hammering a server that is down.
        transport.config = { throw IOException("down") }
        clock += 30_000
        service.refresh()
        service.refresh()
        assertEquals(4, transport.configCalls)
        assertEquals(4, transport.messageCalls)
    }

    @Test fun reportsTheClientOncePerLaunchAfterTheFirstConfigFetch() = runTest {
        val transport = FakeTransport()
        val storage = FakeStorage()
        val service = service(transport, storage, version = "1.4.2")
        assertTrue(transport.reports.isEmpty())
        service.refresh()
        advanceUntilIdle()
        service.refresh(force = true)
        service.refresh(force = true)
        advanceUntilIdle()
        val report = transport.reports.single()
        assertEquals("1.4.2", report.appVersion)
        assertEquals("7", report.build)
        assertEquals("Android 15", report.osVersion)
        assertEquals("test", report.channel)
        assertEquals(ClientCheckIn.configKeys, report.configKeys)
        assertNotNull(RemoteMessage.uuid(report.installId))
        assertEquals("the install id is kept on the device", report.installId, storage.values[RemoteConfigService.KEY_INSTALL_ID])

        // The next launch reports again, with the same id.
        val next = FakeTransport()
        service(next, storage).refresh()
        advanceUntilIdle()
        assertEquals(report.installId, next.reports.single().installId)
    }

    @Test fun theReportGoesOutEvenWhenTheConfigFetchFailsAndFailsQuietly() = runTest {
        val transport = FakeTransport().apply {
            config = { throw HttpException(503, "") }
            report = { throw HttpException(400, "Unknown platform") }
        }
        val service = service(transport)
        service.refresh()
        advanceUntilIdle()
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals("Tower said no: not asked again", 1, transport.reports.size)
        assertEquals(RemoteConfig.NORMAL, service.state.value.config)

        // Offline at launch: the report gets another go on a later refresh, then stops.
        val offline = FakeTransport().apply { report = { throw IOException("offline") } }
        val second = service(offline)
        second.refresh()
        advanceUntilIdle()
        offline.report = {}
        second.refresh(force = true)
        advanceUntilIdle()
        second.refresh(force = true)
        advanceUntilIdle()
        assertEquals(2, offline.reports.size)
    }

    @Test fun overlongVersionStringsAreCutToTheContractsLengths() = runTest {
        val transport = FakeTransport()
        RemoteConfigService(transport, FakeStorage(), this, appVersion = "1".repeat(40), build = "2".repeat(40), osVersion = "3".repeat(80), channel = "test", elapsedMillis = { clock }).refresh()
        advanceUntilIdle()
        val report = transport.reports.single()
        assertEquals(32, report.appVersion.length)
        assertEquals(32, report.build?.length)
        assertEquals(64, report.osVersion?.length)
    }

    @Test fun messagesShowOnceAndTheReadIsPosted() = runTest {
        val transport = FakeTransport().apply { messages = { messagesJson } }
        val storage = FakeStorage()
        val service = service(transport, storage)
        service.refresh()
        advanceUntilIdle()
        val first = service.state.value.pendingMessages.first()
        assertEquals("First", first.title)
        service.markRead(first)
        advanceUntilIdle()
        assertEquals(listOf("Second", "Third"), service.state.value.pendingMessages.map { it.title })
        assertEquals(listOf(first.id), transport.reads)
        assertEquals(first.id, storage.values[RemoteConfigService.KEY_SHOWN_MESSAGES])

        // Still live on the server at the next fetch and the next launch: not shown again.
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(listOf("Second", "Third"), service.state.value.pendingMessages.map { it.title })
        val relaunched = service(FakeTransport().apply { messages = { messagesJson } }, storage)
        relaunched.refresh()
        advanceUntilIdle()
        assertEquals(listOf("Second", "Third"), relaunched.state.value.pendingMessages.map { it.title })
    }

    @Test fun dismissalsAreRememberedAcrossLaunches() = runTest {
        val json = """
            [{"key":"latest_version","value":{"android":"2.0"}},
             {"key":"announcement","value":{"enabled":true,"title":"Hello","body":"World"}}]
        """
        val storage = FakeStorage()
        val service = service(FakeTransport().apply { config = { json } }, storage)
        service.refresh()
        advanceUntilIdle()
        val announcement = service.state.value.liveAnnouncement(now, navigating = false)!!
        assertTrue(service.state.value.showsUpdateNudge("1.0.0", navigating = false))
        service.dismissAnnouncement(announcement)
        service.dismissUpdateNudge()
        assertNull(service.state.value.liveAnnouncement(now, navigating = false))
        assertFalse(service.state.value.showsUpdateNudge("1.0.0", navigating = false))

        val relaunched = service(FakeTransport().apply { config = { json.replace("2.0", "2.1").replace("World", "Everyone") } }, storage)
        assertNull(relaunched.state.value.liveAnnouncement(now, navigating = false))
        assertFalse(relaunched.state.value.showsUpdateNudge("1.0.0", navigating = false))
        // New text and a newer release show both again.
        relaunched.refresh()
        advanceUntilIdle()
        assertEquals("Everyone", relaunched.state.value.liveAnnouncement(now, navigating = false)?.body)
        assertTrue(relaunched.state.value.showsUpdateNudge("1.0.0", navigating = false))
    }
}
