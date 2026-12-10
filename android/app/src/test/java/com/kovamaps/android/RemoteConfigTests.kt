package com.kovamaps.android

import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.remote.ClientCheckIn
import com.kovamaps.android.data.remote.ClientReport
import com.kovamaps.android.data.remote.MessageCursor
import com.kovamaps.android.data.remote.MessagesReply
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteConfig.Feature
import com.kovamaps.android.data.remote.RemoteConfigService
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.data.remote.RemoteMessage
import com.kovamaps.android.data.remote.RemoteState
import com.kovamaps.android.data.remote.RemoteState.Gate
import com.kovamaps.android.data.remote.RemoteStorage
import com.kovamaps.android.data.remote.RemoteTransport
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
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
        // A level left out is "info", and a link left out, null or empty is no link.
        for (none in listOf("", ""","url":null""", ""","url":"" """)) {
            val a = config("""[{"key":"announcement","value":{"enabled":true,"title":"T"$none}}]""").announcement(now)
            assertTrue(a.enabled)
            assertEquals(RemoteConfig.Level.INFO, a.level)
            assertNull(a.url)
        }
        // A link that is not http(s) is not what Tower wrote: with nothing to fall back on the banner is not shown.
        assertFalse(config("""[{"key":"announcement","value":{"enabled":true,"title":"T","url":"javascript:alert(1)"}}]""").announcement(now).enabled)
        // A level this build does not know is not read as "info": with nothing to fall back on the banner is not shown.
        assertFalse(config("""[{"key":"announcement","value":{"enabled":true,"title":"T","level":"loud"}}]""").announcement(now).enabled)
    }

    @Test fun oneBadKeyDoesNotSpoilTheOthers() {
        val c = config(
            """
            [{"key":"maintenance","value":"broken"},
             {"key":"features","value":{"sync":false,"transit":"off"}},
             {"key":"min_version","value":{"android":"2.0"}}]
            """,
        )
        assertFalse(c.maintenance.enabled)
        assertFalse(c.allows(Feature.SYNC))
        assertTrue(c.allows(Feature.TRANSIT))
        assertTrue(c.requiresUpdate("1.9"))
    }

    @Test fun onlyWebLinksAreAccepted() {
        assertEquals("https://kovamaps.com/a?b=1", RemoteConfig.webUrl("https://kovamaps.com/a?b=1"))
        assertEquals("HTTPS://kovamaps.com", RemoteConfig.webUrl("HTTPS://kovamaps.com"))
        assertEquals("https://status.kovamaps.com/", RemoteConfig.webUrl("https://status.kovamaps.com/"))
        assertEquals("https://play.google.com/store/apps/details?id=com.kovamaps.android", RemoteConfig.webUrl("https://play.google.com/store/apps/details?id=com.kovamaps.android"))
        for (bad in listOf(
            "", "kovamaps.com", "javascript:alert(1)", "intent://x#Intent;end", "market://details?id=x", "file:///etc/hosts",
            "https://", "https:kovamaps.com", "ht tp://x.com",
            // Plain http, other sites and look-alikes.
            "http://kovamaps.com", "https://x.com", "https://evilkovamaps.com", "https://kovamaps.com.evil.com",
            // The Play Store, but another app's listing or another page.
            "https://play.google.com/store/apps/details?id=com.evil.app", "https://play.google.com/store/apps/details?id=com.kovamaps.android&id=com.evil",
            "https://play.google.com/store/search?q=kova", "https://play.google.com/store/apps/details?id=com.kovamaps.androidx",
            "https://google.com", "https://docs.google.com/x",
            // User info and odd ports.
            "https://kovamaps.com@evil.com", "https://user@kovamaps.com", "https://kovamaps.com:8443/",
        )) {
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
        for (bad in listOf("", " ", ".", "..", "999..0", "1.", ".5", "1.2.", "banana", "1.2-beta", "v1.2", "1.2a", "1,2", "-1", "+1.2", "1.2 (5)", "１.２", "99999999999999999999999.1")) {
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

    @Test fun aWronglyTypedLinkKeepsTheLastGoodRow() {
        val good = config(
            """
            [{"key":"latest_version","value":{"android":"1.2.0","message":"New!","store_urls":{"android":"https://play.google.com/store/apps/details?id=com.kovamaps.android&hl=good"}}},
             {"key":"announcement","value":{"enabled":true,"title":"Old","body":"B","url":"https://kovamaps.com/old"}},
             {"key":"platform_overrides","value":{"android":{"announcement":{"enabled":true,"title":"Ours","url":"https://kovamaps.com/ours"}}}}]
            """,
        )
        fun latest(storeUrls: String) = RemoteConfig.parseReply("""[{"key":"latest_version","value":{"android":"1.3.0","message":"Newer"$storeUrls}}]""", good)!!
        fun banner(url: String) = RemoteConfig.parseReply("""[{"key":"announcement","value":{"enabled":true,"title":"New","body":"B"$url}}]""", good)!!

        // Present and wrong (a number, an object, a list, another scheme, no host): the whole row stays as it was.
        for (bad in listOf("7", "true", """{"href":"https://x.com"}""", """["https://x.com"]""", "\"market://details?id=x\"", "\"javascript:alert(1)\"", "\"https://\"", "\"not a link\"")) {
            val l = latest(""","store_urls":{"android":$bad}""")
            assertEquals("store url $bad", good.latestVersion, l.config.latestVersion)
            assertEquals("https://play.google.com/store/apps/details?id=com.kovamaps.android&hl=good", l.config.storeUrl)
            assertEquals("the row was not read whole", 0, l.parsedKeys)
            val b = banner(""","url":$bad""")
            assertEquals("announcement url $bad", good.globalAnnouncement, b.config.globalAnnouncement)
            assertEquals(0, b.parsedKeys)
            // The Android banner the same, and the row it sits in is not whole either.
            val own = RemoteConfig.parseReply("""[{"key":"platform_overrides","value":{"android":{"announcement":{"enabled":true,"title":"New","url":$bad}}}}]""", good)!!
            assertEquals(good.platformOverride!!.announcement, own.config.platformOverride!!.announcement)
            assertEquals(0, own.parsedKeys)
        }
        // `store_urls` itself of the wrong type is no different.
        for (bad in listOf("7", "\"https://x.com\"", "[]")) {
            assertEquals(good.latestVersion, latest(""","store_urls":$bad""").config.latestVersion)
        }

        // Left out, or an explicit null: that is Tower clearing the link, and the rest of the row is new.
        for (cleared in listOf("", ""","store_urls":null""", ""","store_urls":{}""", ""","store_urls":{"android":null}""", ""","store_urls":{"ios":"https://apps.apple.com/app/id42"}""")) {
            val l = latest(cleared)
            assertEquals(RemoteConfig.LatestVersion(android = "1.3.0", message = "Newer", storeUrl = null), l.config.latestVersion)
            assertEquals(RemoteConfig.DEFAULT_STORE_URL, l.config.storeUrl)
            assertEquals(1, l.parsedKeys)
        }
        for (cleared in listOf("", ""","url":null""")) {
            val b = banner(cleared)
            assertEquals("New", b.config.globalAnnouncement.title)
            assertNull(b.config.globalAnnouncement.url)
            assertEquals(1, b.parsedKeys)
        }
        // A good new link replaces the old one.
        assertEquals("https://kovamaps.com/new", banner(""","url":"https://kovamaps.com/new"""").config.globalAnnouncement.url)
        assertEquals("https://kovamaps.com/app", latest(""","store_urls":{"android":"https://kovamaps.com/app"}""").config.storeUrl)
        // What is cached is what is in force, and it reads back the same.
        assertEquals(good, config(RemoteConfig.encode(good)))
    }

    @Test fun latestVersionNudge() {
        val c = config(
            """
            [{"key":"min_version","value":{"ios":"2.0","android":"1.0","web":"0.1"}},
             {"key":"latest_version","value":{"ios":"9.9","android":"1.2.0","message":"New!","store_urls":{"ios":"https://apps.apple.com/app/id42","android":"https://play.google.com/store/apps/details?id=com.kovamaps.android"}}}]
            """,
        )
        assertEquals("1.2.0", c.latestVersion.android)
        assertEquals("New!", c.latestVersion.message)
        assertEquals("https://play.google.com/store/apps/details?id=com.kovamaps.android", c.storeUrl)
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
        c = c.copy(disabledFeatures = setOf("transit"))
        assertFalse(c.allows(Feature.TRANSIT))
        assertTrue(c.allows(Feature.TRAFFIC_REPORTS))
        c = c.copy(globalMaintenance = RemoteConfig.Maintenance(enabled = true))
        for (feature in listOf(Feature.INDOOR_MAPS, Feature.TRAFFIC_REPORTS, Feature.SYNC, Feature.TRANSIT)) {
            assertFalse(feature.name, c.allows(feature))
            // Until Tower has confirmed the maintenance this launch, only the feature's own switch counts.
            assertEquals(feature.name, feature != Feature.TRANSIT, c.allows(feature, maintenanceConfirmed = false))
        }
        // Maintenance never silences the voice, hides the limit or blanks the car mid-drive.
        for (feature in listOf(Feature.SPEED_LIMITS, Feature.TRAFFIC_COLORING, Feature.VOICE_GUIDANCE, Feature.ANDROID_AUTO, Feature.TOLL_TRAFFIC_CAMERAS)) {
            assertTrue(feature.name, c.allows(feature))
        }
        assertEquals("every switch is in one list or the other", 9, Feature.entries.size)
    }

    /** Each of Tower's switches: absent means on, true means on, only false means off. */
    @Test fun everySwitchDefaultsOnAndTurnsOffOnlyOnFalse() {
        val keys = mapOf(
            Feature.INDOOR_MAPS to "indoor_maps", Feature.TRAFFIC_REPORTS to "traffic_reports",
            Feature.SYNC to "sync", Feature.SPEED_LIMITS to "speed_limits",
            Feature.TRAFFIC_COLORING to "traffic_coloring", Feature.TRANSIT to "transit",
            Feature.VOICE_GUIDANCE to "voice_guidance", Feature.ANDROID_AUTO to "android_auto",
            Feature.TOLL_TRAFFIC_CAMERAS to "toll_traffic_cameras",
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
         {"id":"0e1c2b3a-0000-4000-8000-000000000001","title":"First","body":"a","level":"info","url":"https://kovamaps.com/news","created_at":"2026-11-08T10:00:00.123+00:00"},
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
        assertEquals("https://kovamaps.com/news", messages[0].url)
        assertEquals("an unknown level is info", RemoteConfig.Level.INFO, messages[2].level)
        assertNull("only http(s) links", messages[2].url)
        for (notRows in listOf("not json", "", "{}", "null")) assertTrue(RemoteMessage.parse(notRows).isEmpty())
        // A row with no readable date has no place in the list: it is not shown, and still counts as a row.
        for (date in listOf(""""created_at":"??"""", """"created_at":null""", """"created_at":7""", """"x":1""")) {
            val undated = RemoteMessage.parsePage("""[{"id":"0e1c2b3a-0000-4000-8000-000000000009","title":"t","body":"b",$date}]""")!!
            assertTrue(date, undated.messages.isEmpty())
            assertEquals(date, 1, undated.rows)
            assertTrue(date, undated.places.isEmpty())
        }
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
        // Switches Tower has for features this app does not have: claiming them would tell Tower they reach Android.
        for (absent in listOf("features.feedback", "features.incident_feeds")) assertFalse(absent, absent in keys)
        assertEquals(
            setOf("indoor_maps", "traffic_reports", "sync", "transit", "speed_limits", "traffic_coloring", "voice_guidance", "android_auto", "toll_traffic_cameras"),
            keys.filter { it.startsWith("features.") }.map { it.removePrefix("features.") }.toSet(),
        )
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
        var config: suspend () -> String = { "[]" }
        /** The whole reply, whatever is asked for; [server] answers page by page instead when set. */
        var messages: suspend () -> String = { "[]" }
        /** The live rows in the server's order. A page is the 20 that follow the row asked after, as they are at that moment. */
        var server: List<String>? = null
        /** Runs before each request is answered, with how many came before it: a row can expire between two pages. */
        var beforeRequest: (Int) -> Unit = {}
        var report: suspend (ClientReport) -> Unit = {}
        /** Who is signed in; null is signed out. */
        var account: String? = "user-1"
        override var accountChanges: Flow<String?> = emptyFlow()
        var configCalls = 0
        var messageCalls = 0
        /** Where each request started: how many of the server's rows lie at or before the row it asked after. */
        val offsets = mutableListOf<Int>()
        val cursors = mutableListOf<MessageCursor?>()
        val reports = mutableListOf<ClientReport>()
        val reads = mutableListOf<String>()
        val readsBy = mutableListOf<Pair<String, String>>()
        override suspend fun config(): String { configCalls++; return config.invoke() }
        /** How many HTTP requests each call is said to have taken. */
        var attemptsPerCall = 1
        val allowed = mutableListOf<Int>()
        override suspend fun messages(after: MessageCursor?, maxAttempts: Int): MessagesReply {
            allowed += maxAttempts
            beforeRequest(messageCalls)
            messageCalls++
            cursors += after
            val asked = account
            val rows = server
            if (rows == null) {
                offsets += if (after == null) 0 else -1
                return MessagesReply(messages.invoke(), asked, attemptsPerCall)
            }
            // The keyset filter as the database applies it: (created_at, id) greater than the cursor's.
            val later = rows.filter { row ->
                if (after == null) return@filter true
                val place = place(row)
                val cursor = RemoteConfig.date(after.createdAt)!! to after.id
                place.first > cursor.first || (place.first == cursor.first && place.second > cursor.second)
            }
            offsets += rows.size - later.size
            return MessagesReply(later.take(RemoteMessage.PAGE_SIZE).joinToString(",", "[", "]"), asked, attemptsPerCall)
        }
        private fun place(row: String): Pair<Instant, String> {
            val obj = kotlinx.serialization.json.Json.parseToJsonElement(row) as kotlinx.serialization.json.JsonObject
            fun text(key: String) = (obj[key] as kotlinx.serialization.json.JsonPrimitive).content
            return RemoteConfig.date(text("created_at"))!! to text("id")
        }
        override suspend fun report(report: ClientReport) { reports += report; this.report.invoke(report) }
        override fun accountId(): String? = account
        override suspend fun markRead(messageId: String, accountId: String) {
            if (account != accountId) return
            reads += messageId
            readsBy += messageId to accountId
        }
    }

    private var clock = 1_000_000L
    /** The wall clock the check-in reads its UTC hour from. */
    private var wall = Instant.parse("2026-12-10T15:20:00Z").toEpochMilli()
    /** Settings → Share install count. */
    private var shareInstallCount = true

    private fun TestScope.service(transport: FakeTransport, storage: FakeStorage = FakeStorage(), version: String = "1.0.0") =
        RemoteConfigService(
            transport, storage, this, appVersion = version, build = "7", osVersion = "Android 15", channel = "test",
            elapsedMillis = { clock }, wallMillis = { wall }, utcOffsetMinutes = { -300 }, shareInstallCount = { shareInstallCount },
        )

    private fun at(utc: String) = Instant.parse(utc).toEpochMilli()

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
        assertEquals("the copy on disk reads back as the config in force", config(maintenanceOn), config(storage.values[RemoteConfigService.KEY_CONFIG]!!))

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
        // No fetch yet: the explicit switches are already in force; the full-screen gates and
        // the maintenance pause are not.
        assertFalse(RemoteFlags.allows(Feature.SPEED_LIMITS))
        assertTrue(RemoteFlags.allows(Feature.SYNC))
        assertTrue(service.state.value.config.maintenance.enabled)
        assertFalse(service.state.value.confirmedThisLaunch)
        assertNull(service.state.value.gate("1.0.0", navigating = false))
        // A corrupt cache is the same as none.
        val corrupt = service(FakeTransport(), FakeStorage(RemoteConfigService.KEY_CONFIG to "{{{"))
        assertEquals(RemoteConfig.NORMAL, corrupt.state.value.config)
        for (feature in Feature.entries) assertTrue(RemoteFlags.allows(feature))
    }

    @Test fun everyKindOfFailureKeepsTheAppWorking() = runTest {
        val failures: List<suspend () -> String> = listOf(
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

    @Test fun checksInOncePerUtcHourAfterTheConfigFetch() = runTest {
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
        assertEquals(-300, report.utcOffsetMinutes)
        assertNotNull(RemoteMessage.uuid(report.installId))
        assertEquals("the install id is kept on the device", report.installId, storage.values[RemoteConfigService.KEY_INSTALL_ID])
        assertEquals(ClientCheckIn.utcHour(wall).toString(), storage.values[RemoteConfigService.KEY_CHECK_IN_HOUR])

        // Later in the same UTC hour: nothing more.
        wall = at("2026-12-10T15:59:59Z")
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(1, transport.reports.size)

        // The hour turns while the app is in use: the next return to the foreground checks in,
        // even when it comes inside the 30-second throttle and fetches nothing else.
        wall = at("2026-12-10T16:00:01Z")
        val configCalls = transport.configCalls
        service.refresh()
        advanceUntilIdle()
        assertEquals(configCalls, transport.configCalls)
        assertEquals(2, transport.reports.size)

        // A relaunch in an hour already counted sends nothing; the next hour, the same id.
        val next = FakeTransport()
        service(next, storage).refresh()
        advanceUntilIdle()
        assertTrue(next.reports.isEmpty())
        wall = at("2026-12-10T17:05:00Z")
        service(next, storage).refresh()
        advanceUntilIdle()
        assertEquals(report.installId, next.reports.single().installId)
    }

    @Test fun aFailedCheckInLeavesTheHourForTheNextForeground() = runTest {
        val transport = FakeTransport().apply {
            config = { throw HttpException(503, "") }
            report = { throw HttpException(400, "Unknown platform") }
        }
        val storage = FakeStorage()
        val service = service(transport, storage)
        service.refresh()
        advanceUntilIdle()
        assertEquals("goes out even when the config fetch fails", 1, transport.reports.size)
        assertNull("a refusal does not count the hour", storage.values[RemoteConfigService.KEY_CHECK_IN_HOUR])
        assertEquals(RemoteConfig.NORMAL, service.state.value.config)

        transport.report = { throw IOException("offline") }
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(2, transport.reports.size)
        assertNull(storage.values[RemoteConfigService.KEY_CHECK_IN_HOUR])

        // The first 2xx counts the hour; after that this hour sends nothing more.
        transport.report = {}
        service.refresh(force = true)
        advanceUntilIdle()
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(3, transport.reports.size)
        assertEquals(ClientCheckIn.utcHour(wall).toString(), storage.values[RemoteConfigService.KEY_CHECK_IN_HOUR])
    }

    @Test fun switchedOffNoCheckInIsSentButConfigAndMessagesStillLoad() = runTest {
        shareInstallCount = false
        val transport = FakeTransport().apply { messages = { messagesJson } }
        val storage = FakeStorage()
        val service = service(transport, storage)
        service.refresh()
        advanceUntilIdle()
        wall = at("2026-12-10T18:00:00Z")
        service.refresh(force = true)
        advanceUntilIdle()
        assertTrue(transport.reports.isEmpty())
        assertNull("no install id is made for it either", storage.values[RemoteConfigService.KEY_INSTALL_ID])
        assertNull(storage.values[RemoteConfigService.KEY_CHECK_IN_HOUR])
        assertEquals(2, transport.configCalls)
        assertEquals(3, service.state.value.pendingMessages.size)

        // Back on: the next foreground checks in.
        shareInstallCount = true
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(1, transport.reports.size)
    }

    @Test fun triggersWhileACheckInIsInTheAirSendOneRequest() = runTest {
        val answer = CompletableDeferred<Unit>()
        val transport = FakeTransport().apply { report = { answer.await() } }
        val storage = FakeStorage()
        val service = service(transport, storage)
        // Launch and the car screen at once, then a quick return to the foreground.
        service.onForeground()
        service.onForeground()
        service.onForeground()
        advanceUntilIdle()
        service.refresh(force = true)
        service.retry()
        advanceUntilIdle()
        assertEquals(1, transport.reports.size)
        answer.complete(Unit)
        advanceUntilIdle()
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(1, transport.reports.size)
        assertEquals(ClientCheckIn.utcHour(wall).toString(), storage.values[RemoteConfigService.KEY_CHECK_IN_HOUR])
    }

    @Test fun theOffsetIsMinutesEastOfUtcAndTheHourIsUtc() {
        val winter = at("2026-01-15T12:00:00Z")
        val summer = at("2026-07-15T12:00:00Z")
        assertEquals(-300, ClientCheckIn.utcOffsetMinutes(java.util.TimeZone.getTimeZone("America/New_York"), winter))
        assertEquals(-240, ClientCheckIn.utcOffsetMinutes(java.util.TimeZone.getTimeZone("America/New_York"), summer))
        assertEquals(330, ClientCheckIn.utcOffsetMinutes(java.util.TimeZone.getTimeZone("Asia/Kolkata"), winter))
        assertEquals(0, ClientCheckIn.utcOffsetMinutes(java.util.TimeZone.getTimeZone("UTC"), winter))
        // The hour is the UTC clock's, whatever the phone's zone.
        assertEquals(ClientCheckIn.utcHour(at("2026-12-10T15:00:00Z")), ClientCheckIn.utcHour(at("2026-12-10T15:59:59.999Z")))
        assertEquals(ClientCheckIn.utcHour(at("2026-12-10T15:00:00Z")) + 1, ClientCheckIn.utcHour(at("2026-12-10T16:00:00Z")))
        assertEquals(at("2026-12-10T15:00:00Z") / 3_600_000, ClientCheckIn.utcHour(at("2026-12-10T15:30:00Z")))

        // Left to the service, the offset is the phone's own zone at the moment of the check-in.
        val transport = FakeTransport()
        runTest {
            RemoteConfigService(transport, FakeStorage(), this, appVersion = "1", build = null, osVersion = null, channel = "test", elapsedMillis = { clock }, wallMillis = { winter }).refresh()
            advanceUntilIdle()
        }
        assertEquals(ClientCheckIn.utcOffsetMinutes(java.util.TimeZone.getDefault(), winter), transport.reports.single().utcOffsetMinutes)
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

    // MARK: - Cached maintenance

    @Test fun aCachedMaintenanceFlagPausesNothingUntilTowerConfirmsItThisLaunch() = runTest {
        val cached = """[{"key":"maintenance","value":{"enabled":true,"message":"Down"}},{"key":"features","value":{"transit":false}},
            {"key":"platform_overrides","value":{"android":{"maintenance":{"enabled":true,"message":""}}}}]"""
        val transport = FakeTransport().apply { config = { throw IOException("offline") } }
        val service = service(transport, FakeStorage(RemoteConfigService.KEY_CONFIG to cached))
        fun paused() = listOf(Feature.SYNC, Feature.TRAFFIC_REPORTS, Feature.INDOOR_MAPS).filterNot(RemoteFlags::allows)

        // At launch, and for as long as Tower cannot be reached: nothing is paused, nothing gated.
        assertTrue(service.state.value.config.maintenance.enabled)
        assertEquals(emptyList<Feature>(), paused())
        assertFalse("a cached explicit false applies at once", RemoteFlags.allows(Feature.TRANSIT))
        service.refresh()
        advanceUntilIdle()
        assertEquals(emptyList<Feature>(), paused())
        assertFalse(RemoteFlags.allows(Feature.TRANSIT))
        assertNull(service.state.value.gate("1.0.0", navigating = false))

        // Tower repeats it: now there is a screen to explain the pause, and the pause applies.
        val ticks = RemoteFlags.changes.value
        transport.config = { cached }
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(3, paused().size)
        assertEquals(Gate.MAINTENANCE, service.state.value.gate("1.0.0", navigating = false))
        assertTrue("the confirmation alone is a change observers hear of", RemoteFlags.changes.value > ticks)

        // And lifts it.
        transport.config = { """[{"key":"maintenance","value":{"enabled":false}}]""" }
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(emptyList<Feature>(), paused())
        assertTrue("a missing features row is every switch on", RemoteFlags.allows(Feature.TRANSIT))
    }

    // MARK: - Observing the switches

    @Test fun changesTicksWheneverAnAnswerMayHaveChanged() {
        val start = RemoteFlags.changes.value
        RemoteFlags.set(RemoteConfig.NORMAL)
        assertEquals("the same config again is not a change", start, RemoteFlags.changes.value)
        val off = RemoteConfig(disabledFeatures = setOf("traffic_coloring"))
        RemoteFlags.set(off)
        assertEquals(start + 1, RemoteFlags.changes.value)
        assertFalse("the tick comes after the value", RemoteFlags.allows(Feature.TRAFFIC_COLORING))
        RemoteFlags.set(off)
        assertEquals(start + 1, RemoteFlags.changes.value)
        RemoteFlags.set(off, confirmed = false)
        assertEquals(start + 2, RemoteFlags.changes.value)
        RemoteFlags.set(RemoteConfig.NORMAL)
        assertEquals(start + 3, RemoteFlags.changes.value)
        assertTrue(RemoteFlags.allows(Feature.TRAFFIC_COLORING))
    }

    // MARK: - A broken row keeps the last good value

    private val good = """
        [{"key":"maintenance","value":{"enabled":true,"message":"Down"}},
         {"key":"min_version","value":{"android":"2.0","message":"Old"}},
         {"key":"latest_version","value":{"android":"3.0","message":"New","store_urls":{"android":"https://play.google.com/store/apps/details?id=com.kovamaps.android"}}},
         {"key":"features","value":{"sync":false,"transit":false}},
         {"key":"announcement","value":{"enabled":true,"title":"Hi","body":"There","level":"critical","url":"https://kovamaps.com","starts_at":"2026-11-09T10:00:00.250Z","ends_at":null}},
         {"key":"platform_overrides","value":{"android":{"features":{"android_auto":false},"maintenance":{"enabled":true,"message":"Android"},"announcement":{"enabled":true,"title":"Droid","body":""}}}}]
    """

    @Test fun aKeyThatDoesNotParseKeepsItsLastGoodValue() {
        val last = config(good)
        fun reply(json: String) = RemoteConfig.parseReply(json, last) ?: error("did not parse: $json")

        // Every key broken in its own way: nothing is lost and nothing counts as Tower's word.
        val broken = reply(
            """
            [{"key":"maintenance","value":{"enabled":"false"}},
             {"key":"min_version","value":[]},
             {"key":"latest_version","value":{"android":"3..1"}},
             {"key":"features","value":"none"},
             {"key":"announcement","value":{"enabled":true,"title":"Now","starts_at":"soon"}},
             {"key":"platform_overrides","value":{"android":"broken"}}]
            """,
        )
        assertEquals(last, broken.config)
        assertEquals(0, broken.parsedKeys)

        // The reviewers' two rows: a minimum that is an array, a switch that is the string "false".
        val mixed = reply("""[{"key":"min_version","value":[]},{"key":"features","value":{"sync":"false","transit":true,"indoor_maps":false}}]""")
        assertEquals("the cached minimum survives", "2.0", mixed.config.minimumVersion.android)
        assertTrue(mixed.config.requiresUpdate("1.0"))
        assertEquals("sync stays off, transit is switched on, indoor maps off", setOf("sync", "indoor_maps"), mixed.config.disabledFeatures)
        assertEquals("a row with a kept switch was not read whole", 0, mixed.parsedKeys)
        // The keys that were not in the reply at all are at their defaults.
        assertFalse(mixed.config.maintenance.enabled)
        assertNull(mixed.config.latestVersion.android)
        assertNull(mixed.config.platformOverride)

        // A good row replaces the old value and counts.
        val fixed = reply("""[{"key":"min_version","value":{"android":"1.0"}},{"key":"features","value":{"sync":true}},{"key":"maintenance","value":"x"}]""")
        assertEquals("1.0", fixed.config.minimumVersion.android)
        assertTrue(fixed.config.allows(Feature.SYNC, maintenanceConfirmed = false))
        assertTrue("maintenance kept", fixed.config.maintenance.enabled)
        assertEquals(2, fixed.parsedKeys)

        // Inside the Android entry each piece is kept on its own.
        val pieces = reply("""[{"key":"platform_overrides","value":{"android":{"features":{"android_auto":"off","sync":false},"maintenance":true,"announcement":{"enabled":false}}}}]""").config.platformOverride!!
        assertEquals(setOf("android_auto", "sync"), pieces.disabledFeatures)
        assertEquals(RemoteConfig.Maintenance(enabled = true, message = "Android"), pieces.maintenance)
        assertEquals(RemoteConfig.Announcement(), pieces.announcement)
        assertNull("no entry for Android is a valid answer", reply("""[{"key":"platform_overrides","value":{"ios":{}}}]""").config.platformOverride)

        // With nothing to fall back on, a broken key is its default: the app works normally.
        assertEquals(RemoteConfig.NORMAL, RemoteConfig.parseReply("""[{"key":"min_version","value":[]},{"key":"features","value":{"sync":"false"}}]""", null)!!.config)
    }

    @Test fun aVersionWithAnEmptyComponentNeverBlocksOrNudges() {
        for (typo in listOf("999..0", "999.", ".999", "9.9.")) {
            val fresh = config("""[{"key":"min_version","value":{"android":"$typo"}},{"key":"latest_version","value":{"android":"$typo"}}]""")
            assertFalse(typo, fresh.requiresUpdate("1.0"))
            assertFalse(typo, fresh.updateAvailable("1.0"))
            assertNull(typo, RemoteState.gate(fresh, "1.0", confirmed = true, navigating = false))
            // Even set directly, the comparison refuses it.
            assertFalse(typo, RemoteConfig(minimumVersion = RemoteConfig.MinimumVersion(android = typo)).requiresUpdate("1.0"))
        }
        // It is a row that did not parse, so the last good minimum stays in force.
        val kept = RemoteConfig.parseReply("""[{"key":"min_version","value":{"android":"999..0"}}]""", config("""[{"key":"min_version","value":{"android":"1.5"}}]"""))!!
        assertEquals("1.5", kept.config.minimumVersion.android)
        assertEquals(0, kept.parsedKeys)
    }

    @Test fun theCopyOnDiskReadsBackAsTheSameConfig() {
        for (json in listOf(good, "[]", maintenanceOn, """[{"key":"platform_overrides","value":{"android":{}}}]""", """[{"key":"latest_version","value":{"android":"2.0"}}]""")) {
            val c = config(json)
            assertEquals(json, c, config(RemoteConfig.encode(c)))
        }
        assertEquals("[]", RemoteConfig.encode(RemoteConfig.NORMAL))
    }

    @Test fun aBrokenReplyNeitherReplacesTheCacheNorCountsAsConfirmation() = runTest {
        val cached = """[{"key":"min_version","value":{"android":"9.0"}},{"key":"features","value":{"sync":false}},{"key":"maintenance","value":{"enabled":true}}]"""
        val broken = """[{"key":"min_version","value":[]},{"key":"features","value":{"sync":"false"}},{"key":"maintenance","value":{"enabled":1}}]"""
        val storage = FakeStorage(RemoteConfigService.KEY_CONFIG to cached)
        val transport = FakeTransport().apply { config = { broken } }
        val service = service(transport, storage)
        service.refresh()
        advanceUntilIdle()
        assertEquals("the minimum and the off switch survive in memory", config(cached), service.state.value.config)
        assertEquals("and on disk", config(cached), config(storage.values[RemoteConfigService.KEY_CONFIG]!!))
        assertFalse(RemoteFlags.allows(Feature.SYNC))
        assertFalse("no key parsed: not Tower's word", service.state.value.confirmedThisLaunch)
        assertNull(service.state.value.gate("1.0.0", navigating = false))
        assertTrue("nor does the kept maintenance flag pause anything", RemoteFlags.allows(Feature.TRAFFIC_REPORTS))

        // The next launch still has them.
        val relaunched = service(FakeTransport().apply { config = { throw IOException("offline") } }, storage)
        assertEquals("9.0", relaunched.state.value.config.minimumVersion.android)
        assertFalse(RemoteFlags.allows(Feature.SYNC))

        // One key that parses is Tower's word, but not on the minimum: that row is still
        // broken, so the minimum kept from the cache locks nobody out.
        transport.config = { """[{"key":"min_version","value":[]},{"key":"announcement","value":{"enabled":false}}]""" }
        service.refresh(force = true)
        advanceUntilIdle()
        assertTrue(service.state.value.confirmedThisLaunch)
        assertEquals("the minimum is still kept", "9.0", service.state.value.config.minimumVersion.android)
        assertFalse(service.state.value.minimumConfirmed)
        assertNull(service.state.value.gate("1.0.0", navigating = false))
        assertTrue("sync was not in this reply: back to its default", RemoteFlags.allows(Feature.SYNC))
    }

    @Test fun aCachedMinimumBlocksOnlyOnceTowersOwnMinVersionRowIsRead() = runTest {
        val cached = """[{"key":"min_version","value":{"android":"9.0","message":"Update"}},{"key":"latest_version","value":{"android":"9.5"}}]"""
        val transport = FakeTransport()
        val service = service(transport, FakeStorage(RemoteConfigService.KEY_CONFIG to cached))
        assertNull("the copy on disk alone gates nothing", service.state.value.gate("1.0.0", navigating = false))

        // Tower answers, and every row but the minimum's is fine. An unrelated valid row does
        // not vouch for a minimum this launch has not read.
        transport.config = { """[{"key":"min_version","value":{"android":"nine"}},{"key":"latest_version","value":{"android":"9.5"}},{"key":"features","value":{"sync":true}}]""" }
        service.refresh()
        advanceUntilIdle()
        val kept = service.state.value
        assertTrue(kept.confirmedThisLaunch)
        assertFalse(kept.minimumConfirmed)
        assertEquals("9.0", kept.config.minimumVersion.android)
        assertNull("a kept minimum is not Tower's word", kept.gate("1.0.0", navigating = false))
        assertTrue("so the build is nudged, not locked out", kept.showsUpdateNudge("1.0.0", navigating = false))

        // The row read whole: now it blocks.
        transport.config = { """[{"key":"min_version","value":{"android":"9.0","message":"Update"}}]""" }
        service.refresh(force = true)
        advanceUntilIdle()
        assertTrue(service.state.value.minimumConfirmed)
        assertEquals(Gate.UPDATE, service.state.value.gate("1.0.0", navigating = false))
        assertNull("never over a trip", service.state.value.gate("1.0.0", navigating = true))

        // Read once this launch, it stays confirmed through a later broken row, which keeps it.
        transport.config = { """[{"key":"min_version","value":7},{"key":"features","value":{"sync":true}}]""" }
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(Gate.UPDATE, service.state.value.gate("1.0.0", navigating = false))

        // And a reply with no minimum row at all lifts it: there is no minimum.
        transport.config = { """[{"key":"features","value":{"sync":true}}]""" }
        service.refresh(force = true)
        advanceUntilIdle()
        assertNull(service.state.value.gate("1.0.0", navigating = false))
    }

    @Test fun whetherTheMinimumRowWasReadIsReportedPerReply() {
        val cached = config("""[{"key":"min_version","value":{"android":"9.0"}}]""")
        assertTrue(RemoteConfig.parseReply("""[{"key":"min_version","value":{"android":"2.0"}}]""", cached)!!.minimumRead)
        // Kept, missing, or a reply with only other rows: not read.
        for (reply in listOf(
            """[{"key":"min_version","value":{"android":"two"}},{"key":"maintenance","value":{"enabled":false}}]""",
            """[{"key":"min_version","value":{"android":"2.0","message":5}}]""",
            """[{"key":"maintenance","value":{"enabled":false}}]""",
            "[]",
        )) assertFalse(reply, RemoteConfig.parseReply(reply, cached)!!.minimumRead)
    }

    @Test fun aMalformedLevelOrMessageKeepsTheLastGoodRow() {
        val good = config(
            """[{"key":"announcement","value":{"enabled":true,"title":"Storm","body":"Roads closed","level":"critical"}},
                {"key":"maintenance","value":{"enabled":true,"message":"Back at noon"}},
                {"key":"platform_overrides","value":{"android":{"announcement":{"enabled":true,"title":"Android","level":"warning"},"maintenance":{"enabled":true,"message":"Android down"}}}}]""",
        )
        // A level this build does not know, and a message that is not text.
        val reply = RemoteConfig.parseReply(
            """[{"key":"announcement","value":{"enabled":true,"title":"Storm over","body":"","level":"urgent"}},
                {"key":"maintenance","value":{"enabled":false,"message":{"en":"hi"}}},
                {"key":"platform_overrides","value":{"android":{"announcement":{"enabled":false,"level":3},"maintenance":{"enabled":false,"message":12}}}}]""",
            good,
        )!!
        assertEquals("the whole announcement row is the last good one", good.globalAnnouncement, reply.config.globalAnnouncement)
        assertEquals(RemoteConfig.Level.CRITICAL, reply.config.globalAnnouncement.level)
        assertEquals(good.globalMaintenance, reply.config.globalMaintenance)
        assertEquals(good.platformOverride, reply.config.platformOverride)
        assertEquals("no row was read whole", 0, reply.parsedKeys)
        assertFalse("and a kept maintenance row is not Tower's word", reply.maintenanceRead)

        // The three known levels, in the row and in the platform entry, are read as written.
        for ((name, level) in listOf("info" to RemoteConfig.Level.INFO, "warning" to RemoteConfig.Level.WARNING, "critical" to RemoteConfig.Level.CRITICAL)) {
            val read = RemoteConfig.parseReply("""[{"key":"announcement","value":{"enabled":true,"title":"T","level":"$name"}}]""", good)!!
            assertEquals(level, read.config.globalAnnouncement.level)
            assertEquals(1, read.parsedKeys)
        }
        // Left out, or null, the optional values take their defaults and the row is whole.
        val bare = RemoteConfig.parseReply(
            """[{"key":"announcement","value":{"enabled":true,"title":"T","level":null}},{"key":"maintenance","value":{"enabled":true}},{"key":"min_version","value":{"android":"1.0","message":null}}]""",
            good,
        )!!
        assertEquals(3, bare.parsedKeys)
        assertEquals(RemoteConfig.Level.INFO, bare.config.globalAnnouncement.level)
        assertEquals("", bare.config.globalAnnouncement.body)
        assertEquals(RemoteConfig.Maintenance(enabled = true, message = ""), bare.config.globalMaintenance)
        assertTrue(bare.maintenanceRead)
        // A message card is more forgiving: an unknown level there is still shown, as information.
        assertEquals(RemoteConfig.Level.INFO, RemoteMessage.parse("[${row(1).dropLast(1)},\"level\":\"urgent\"}]").single().level)
        // What is cached is what is in force, and it reads back the same.
        assertEquals(reply.config, config(RemoteConfig.encode(reply.config)))
    }

    @Test fun theMessageBehindFiveHundredShownOnesIsReached() = runTest {
        val shown = (1..500).joinToString(",", transform = ::rowId)
        // Exactly 500 live rows, every one shown here: the walk reaches the end and shows nothing.
        val all = FakeTransport().apply { server = (1..500).map { row(it) } }
        val quiet = service(all, FakeStorage(RemoteConfigService.KEY_SHOWN_MESSAGES to shown))
        quiet.refresh()
        advanceUntilIdle()
        assertTrue(quiet.state.value.pendingMessages.isEmpty())
        assertEquals("25 full pages, then the empty one that says it is over", (0..500 step 20).toList(), all.offsets)

        // One more, behind them: the 501st is the 26th page's only row.
        val transport = FakeTransport().apply { server = (1..501).map { row(it) } }
        val storage = FakeStorage(RemoteConfigService.KEY_SHOWN_MESSAGES to shown)
        val service = service(transport, storage)
        service.refresh()
        advanceUntilIdle()
        assertEquals(listOf("M501"), service.state.value.pendingMessages.map { it.title })
        assertEquals((0..500 step 20).toList(), transport.offsets)
        service.markRead(service.state.value.pendingMessages.single())
        advanceUntilIdle()
        assertEquals(listOf(rowId(501)), transport.reads)
    }

    @Test fun aWalkLongerThanOneFetchCarriesOnWhereItStopped() = runTest {
        // Rows the app cannot use still take up the server's pages: 1,030 of them, then one real message.
        val transport = FakeTransport().apply { server = (1..1_030).map(::unusable) + row(2_000) }
        val service = service(transport)
        service.refresh()
        advanceUntilIdle()
        val budget = RemoteConfigService.MAX_PAGES_PER_FETCH
        assertEquals("one fetch asks for a bounded number of pages", budget, transport.offsets.size)
        assertEquals("counted in rows received, usable or not", (0 until budget).map { it * 20 }, transport.offsets)
        assertTrue(service.state.value.pendingMessages.isEmpty())

        // The next refresh does not start over: it carries on, and reaches the message.
        transport.offsets.clear()
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(listOf(budget * 20, budget * 20 + 20), transport.offsets)
        assertEquals(listOf("M2000"), service.state.value.pendingMessages.map { it.title })

        // Found: the place is not kept, so rows that have since expired cannot hide a message.
        transport.offsets.clear()
        transport.server = listOf(row(2))
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(listOf(0), transport.offsets)
        assertEquals(listOf("M2"), service.state.value.pendingMessages.map { it.title })
    }

    @Test fun aPlaceKeptForOneAccountIsNotUsedForAnother() = runTest {
        val transport = FakeTransport().apply { account = "alice"; server = (1..1_030).map(::unusable) + row(2_000) }
        val service = service(transport)
        service.refresh()
        advanceUntilIdle()
        // Bob's rows are his own list: his walk starts from the oldest.
        transport.account = "bob"
        transport.server = listOf(row(7, "For Bob"))
        transport.offsets.clear()
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(0, transport.offsets.last())
        assertEquals(listOf("For Bob"), service.state.value.pendingMessages.map { it.title })
        assertEquals("bob", service.state.value.messagesAccount)
    }

    // MARK: - Announcement clock and dismissal key

    @Test fun theNextAnnouncementBoundaryIsTheEarliestOneStillAhead() {
        fun a(start: Long?, end: Long?, enabled: Boolean = true) =
            RemoteConfig.Announcement(enabled = enabled, title = "T", startsAt = start?.let(now::plusSeconds), endsAt = end?.let(now::plusSeconds))
        assertNull(RemoteConfig.NORMAL.nextAnnouncementChange(now))
        assertNull("open on both sides", RemoteConfig(globalAnnouncement = a(null, null)).nextAnnouncementChange(now))
        // A window ten seconds long that opens in five: both edges are waited for, one after the other.
        val short = RemoteConfig(globalAnnouncement = a(5, 15))
        assertEquals(now.plusSeconds(5), short.nextAnnouncementChange(now))
        assertFalse(short.announcement(now).isLive(now))
        assertTrue(short.announcement(now.plusSeconds(5)).isLive(now.plusSeconds(5)))
        assertEquals(now.plusSeconds(15), short.nextAnnouncementChange(now.plusSeconds(5)))
        assertFalse(short.announcement(now.plusSeconds(15)).isLive(now.plusSeconds(15)))
        assertNull(short.nextAnnouncementChange(now.plusSeconds(15)))
        // The Android banner's edges count as well; a banner that is switched off has none.
        val both = RemoteConfig(globalAnnouncement = a(-60, 600), platformOverride = RemoteConfig.PlatformOverride(announcement = a(30, 90)))
        assertEquals(now.plusSeconds(30), both.nextAnnouncementChange(now))
        assertEquals(now.plusSeconds(90), both.nextAnnouncementChange(now.plusSeconds(30)))
        assertEquals(now.plusSeconds(600), both.nextAnnouncementChange(now.plusSeconds(90)))
        assertNull(RemoteConfig(globalAnnouncement = a(5, 15, enabled = false)).nextAnnouncementChange(now))
    }

    @Test fun theDismissalKeyCannotCollideAndKeepsTheWholeStart() {
        fun key(title: String, body: String, start: Instant? = null) = RemoteConfig.Announcement(enabled = true, title = title, body = body, startsAt = start).dismissalKey
        assertTrue(key("a|b", "c") != key("a", "b|c"))
        assertTrue(key("a\",\"b", "c") != key("a", "b\",\"c"))
        assertTrue(key("a", "") != key("", "a"))
        assertTrue(key("a", "b", null) != key("a", "b", Instant.EPOCH))
        assertTrue("fractions of a second are part of starts_at", key("a", "b", now) != key("a", "b", now.plusMillis(250)))
        assertEquals(key("a", "b", now), key("a", "b", Instant.parse("2026-11-22T07:00:00-05:00")))
    }

    // MARK: - Messages: dismissal race, accounts, backlog

    @Test fun aMessageDismissedWhileAFetchIsOutDoesNotComeBack() = runTest {
        val gate = CompletableDeferred<Unit>()
        var hold = false
        val transport = FakeTransport().apply { messages = { if (hold) gate.await(); messagesJson } }
        val storage = FakeStorage()
        val service = service(transport, storage)
        service.refresh()
        advanceUntilIdle()
        val first = service.state.value.pendingMessages.first()

        // A second fetch is in the air, holding the same three rows, when "Got it" lands.
        hold = true
        val fetch = launch { service.refresh(force = true) }
        runCurrent()
        assertEquals(2, transport.messageCalls)
        service.markRead(first)
        assertEquals(listOf("Second", "Third"), service.state.value.pendingMessages.map { it.title })
        gate.complete(Unit)
        advanceUntilIdle()
        fetch.join()
        assertEquals("the reply is filtered against the shown ids as they are now", listOf("Second", "Third"), service.state.value.pendingMessages.map { it.title })
        assertEquals(first.id, storage.values[RemoteConfigService.KEY_SHOWN_MESSAGES])
    }

    private fun rowId(n: Int) = "0e1c2b3a-0000-4000-9000-${n.toString().padStart(12, '0')}"

    /** A row the app cannot show (no title) that still has its place in the server's order. */
    private fun unusable(n: Int) =
        """{"id":"${rowId(n)}","body":"y","created_at":"${Instant.parse("2026-11-01T00:00:00Z").plusSeconds(n * 60L)}"}"""

    @Test fun aRowThatExpiresBetweenTwoPagesHidesNoMessage() = runTest {
        // 20 rows already shown here, then the unread one. While the second page is being asked
        // for, the oldest row expires: counted from the start, every row has moved up one and
        // the 21st would be stepped over.
        val rows = (1..21).map { row(it) }
        val transport = FakeTransport().apply { server = rows }
        transport.beforeRequest = { before -> if (before == 1) transport.server = rows.drop(1) }
        val service = service(transport, FakeStorage(RemoteConfigService.KEY_SHOWN_MESSAGES to (1..20).joinToString(",", transform = ::rowId)))
        service.refresh()
        advanceUntilIdle()
        assertEquals(listOf("M21"), service.state.value.pendingMessages.map { it.title })
        assertEquals("the second page asks for what follows the last row seen", listOf(null, rowId(20)), transport.cursors.map { it?.id })
        assertEquals(Instant.parse("2026-11-01T00:20:00Z"), Instant.parse(transport.cursors[1]!!.createdAt))
    }

    @Test fun rowsCreatedInTheSameInstantArePagedByTheirId() = runTest {
        val at = "2026-11-01T00:00:00.123456+00:00"
        fun same(n: Int) = """{"id":"${rowId(n)}","title":"M$n","body":"b","created_at":"$at"}"""
        val transport = FakeTransport().apply { server = (1..45).map(::same) }
        val service = service(transport, FakeStorage(RemoteConfigService.KEY_SHOWN_MESSAGES to (1..40).joinToString(",", transform = ::rowId)))
        service.refresh()
        advanceUntilIdle()
        assertEquals((41..45).map { "M$it" }, service.state.value.pendingMessages.map { it.title })
        assertEquals(listOf(0, 20, 40), transport.offsets)
        assertEquals("the server's own text goes back as it came", at, transport.cursors[1]!!.createdAt)
    }

    @Test fun aFullPageWithNoPlaceToCarryOnFromIsNotAnAnswer() = runTest {
        val transport = FakeTransport().apply { messages = { messagesJson } }
        val service = service(transport)
        service.refresh()
        advanceUntilIdle()
        assertEquals(3, service.state.value.pendingMessages.size)
        // Twenty rows with neither a usable id nor a date: nothing to ask after, so no second request and no change.
        transport.messages = { List(20) { """{"id":"not-a-uuid","title":"x","body":"y"}""" }.joinToString(",", "[", "]") }
        transport.messageCalls = 0
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(1, transport.messageCalls)
        assertEquals(3, service.state.value.pendingMessages.size)
        // The same page again and again (a server that ignores the filter) is not walked for ever either.
        transport.messages = { (1..20).joinToString(",", "[", "]") { unusable(it) } }
        transport.messageCalls = 0
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(2, transport.messageCalls)
        assertEquals(3, service.state.value.pendingMessages.size)
    }

    @Test fun aPageThatDoesNotLieAfterThePlaceAskedForIsNotShown() = runTest {
        // The second request asks for the rows after the 20th. A server that ignores that and
        // answers from the start again sends a full page that happens to hold an unread row.
        val transport = FakeTransport().apply {
            messages = { if (cursors.last() == null) (1..20).joinToString(",", "[", "]") { unusable(it) } else ((1..19).map(::unusable) + row(20, "Not after")).joinToString(",", "[", "]") }
        }
        val service = service(transport)
        service.refresh()
        advanceUntilIdle()
        assertEquals(2, transport.messageCalls)
        assertTrue("nothing is shown from a page the cursor did not move past", service.state.value.pendingMessages.isEmpty())

        // The same for a page that starts after the place but ends before it (out of order).
        transport.messages = { if (transport.cursors.last() == null) (1..20).joinToString(",", "[", "]") { unusable(it) } else (listOf(row(30, "After")) + (1..19).map(::unusable)).joinToString(",", "[", "]") }
        transport.messageCalls = 0
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(2, transport.messageCalls)
        assertTrue(service.state.value.pendingMessages.isEmpty())

        // A page that does lie after it is shown as before.
        transport.messages = { if (transport.cursors.last() == null) (1..20).joinToString(",", "[", "]") { unusable(it) } else "[${row(30, "After")}]" }
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(listOf("After"), service.state.value.pendingMessages.map { it.title })
    }

    @Test fun aCarriedOnWalkRejectsAPageThatIsNotAfterThePlaceItKept() = runTest {
        val budget = RemoteConfigService.MAX_PAGES_PER_FETCH
        val transport = FakeTransport().apply { server = (1..1_030).map(::unusable) + row(2_000) }
        val service = service(transport)
        service.refresh()
        advanceUntilIdle()
        assertEquals(budget, transport.messageCalls)

        // The next fetch asks from the kept place and is answered with a short page from before it.
        transport.server = null
        transport.messages = { "[${row(3, "From before")}]" }
        transport.messageCalls = 0
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(1, transport.messageCalls)
        assertNotNull(transport.cursors.last())
        assertTrue(service.state.value.pendingMessages.isEmpty())

        // The place is still kept: a proper answer from there is carried on from.
        transport.server = (1..1_030).map(::unusable) + row(2_000)
        transport.offsets.clear()
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(listOf(budget * 20, budget * 20 + 20), transport.offsets)
        assertEquals(listOf("M2000"), service.state.value.pendingMessages.map { it.title })
    }

    @Test fun secondAttemptsCountAgainstTheFetchBudget() = runTest {
        val budget = RemoteConfigService.MAX_PAGES_PER_FETCH
        // Every page takes two requests: the session is rejected and the anon key answers.
        val transport = FakeTransport().apply { attemptsPerCall = 2; server = (1..3_000).map(::unusable) }
        val service = service(transport)
        service.refresh()
        advanceUntilIdle()
        assertEquals("half as many pages when each costs two requests", budget / 2, transport.messageCalls)
        assertEquals("each call is told what is left of the budget", (0 until budget / 2).map { budget - 2 * it }, transport.allowed)
        // And the walk carries on from where it stopped.
        transport.offsets.clear()
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(budget / 2 * 20, transport.offsets.first())
    }

    @Test fun startingOverForAnotherAccountSpendsTheSameBudget() = runTest {
        val budget = RemoteConfigService.MAX_PAGES_PER_FETCH
        val transport = FakeTransport().apply { account = "alice"; server = (1..3_000).map(::unusable) }
        val service = service(transport)
        service.refresh()
        advanceUntilIdle()
        assertEquals(budget, transport.messageCalls)
        // Bob signs in. The first request, made from Alice's place, comes back as his: the walk
        // starts over from his oldest row, and that first request is one of the fetch's fifty.
        transport.account = "bob"
        transport.messageCalls = 0
        transport.offsets.clear()
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals("one budget for the fetch, the start-over included", budget, transport.messageCalls)
        assertEquals(listOf(budget * 20) + (0 until budget - 1).map { it * 20 }, transport.offsets)
        // And the place kept is Bob's, from where his walk stopped.
        transport.offsets.clear()
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals((budget - 1) * 20, transport.offsets.first())
    }

    private fun row(n: Int, title: String = "M$n") =
        """{"id":"${rowId(n)}","title":"$title","body":"b","created_at":"${Instant.parse("2026-11-01T00:00:00Z").plusSeconds(n * 60L)}"}"""

    @Test fun pendingMessagesBelongToTheAccountTheyWereFetchedFor() = runTest {
        val accounts = MutableSharedFlow<String?>(extraBufferCapacity = 8)
        val transport = FakeTransport().apply {
            account = "alice"
            accountChanges = accounts
            messages = { if (account == "alice") "[${row(1, "For Alice")},${row(2, "For everyone")}]" else "[${row(2, "For everyone")}]" }
        }
        // The account watch never ends, so this service lives on the background scope.
        val service = RemoteConfigService(transport, FakeStorage(), backgroundScope, appVersion = "1.0.0", build = "7", osVersion = "Android 15", channel = "test", elapsedMillis = { clock })
        service.refresh()
        runCurrent()
        assertEquals(listOf("For Alice", "For everyone"), service.state.value.pendingMessages.map { it.title })
        assertEquals("alice", service.state.value.messagesAccount)

        // Bob signs in on the same phone: Alice's card is gone at once, and Bob gets his own fetch.
        transport.account = "bob"
        accounts.emit("bob")
        runCurrent()
        assertEquals(listOf("For everyone"), service.state.value.pendingMessages.map { it.title })
        assertEquals("bob", service.state.value.messagesAccount)
        service.markRead(service.state.value.pendingMessages.single())
        runCurrent()
        assertEquals("the read is Bob's", listOf("bob"), transport.readsBy.map { it.second })

        // Signing out drops what was fetched for Bob and fetches again for nobody.
        clock += 60_000
        transport.messages = { "[${row(3, "Private")},${row(4, "Public")}]" }
        service.refresh()
        runCurrent()
        assertEquals("bob", service.state.value.messagesAccount)
        assertEquals(2, service.state.value.pendingMessages.size)
        transport.account = null
        transport.messages = { "[${row(4, "Public")}]" }
        accounts.emit(null)
        runCurrent()
        assertNull(service.state.value.messagesAccount)
        assertEquals(listOf("Public"), service.state.value.pendingMessages.map { it.title })
        // Fetched signed out: shown and remembered here, never posted under a name.
        service.markRead(service.state.value.pendingMessages.single())
        runCurrent()
        assertEquals(1, transport.reads.size)
        assertTrue(service.state.value.pendingMessages.isEmpty())
    }

    @Test fun aReplyForAnAccountThatHasSinceLeftIsDropped() = runTest {
        val gate = CompletableDeferred<Unit>()
        val transport = FakeTransport().apply {
            account = "alice"
            messages = { gate.await(); "[${row(1, "For Alice")}]" }
        }
        val service = service(transport)
        val fetch = launch { service.refresh() }
        runCurrent()
        // Alice signs out while her request is still out.
        transport.account = null
        gate.complete(Unit)
        advanceUntilIdle()
        fetch.join()
        assertTrue(service.state.value.pendingMessages.isEmpty())
        assertNull(service.state.value.messagesAccount)

        // And a card of hers already on screen is not posted as someone else's read.
        val shown = FakeTransport().apply { account = "alice"; messages = { "[${row(1, "For Alice")}]" } }
        val second = service(shown)
        second.refresh()
        advanceUntilIdle()
        shown.account = "bob"
        second.markRead(second.state.value.pendingMessages.single())
        advanceUntilIdle()
        assertTrue("no read under Bob's name", shown.reads.isEmpty())
    }

    @Test fun aBacklogLongerThanOnePageIsReachedAsCardsAreDismissed() = runTest {
        // 45 live messages; the server hands out 20 a request, oldest first, from the offset asked for.
        val transport = FakeTransport().apply { server = (1..45).map { row(it) } }
        val storage = FakeStorage()
        val service = service(transport, storage)
        service.refresh()
        advanceUntilIdle()
        assertEquals("one request while the first page has unread rows", listOf(0), transport.offsets)
        assertEquals((1..20).map { "M$it" }, service.state.value.pendingMessages.map { it.title })

        val seen = mutableListOf<String>()
        while (true) {
            val next = service.state.value.pendingMessages.firstOrNull() ?: break
            seen += next.title
            service.markRead(next)
            advanceUntilIdle()
        }
        assertEquals("every message, oldest first, each once", (1..45).map { "M$it" }, seen)
        // Dismissing the 20th and the 40th card went back for more, skipping the pages already shown.
        assertEquals(listOf(0, 0, 20, 0, 20, 40), transport.offsets)
        assertEquals(45, transport.reads.size)

        // Nothing left: the next launch asks its way to the end once and shows nothing.
        val relaunched = service(FakeTransport().apply { server = (1..45).map { row(it) } }, storage)
        relaunched.refresh()
        advanceUntilIdle()
        assertTrue(relaunched.state.value.pendingMessages.isEmpty())
    }

    @Test fun aContinuationPageWithARowFromBeforeTheCursorInItsMiddleIsNotAnAnswer() = runTest {
        // The first 20 are shown, so the walk asks for the rows after the 20th.
        val shown = (1..20).joinToString(",", transform = ::rowId)
        fun secondPage(middle: String) = (listOf(row(21), middle) + (23..40).map { row(it) }).joinToString(",", "[", "]")
        // Both ends of the second page lie after the cursor. One row in its middle does not:
        // an old row, the cursor's own row, or a row at the cursor's instant with a smaller id.
        val atCursorInstantSmallerId = """{"id":"${rowId(3)}","title":"Same instant","body":"b","created_at":"${Instant.parse("2026-11-01T00:00:00Z").plusSeconds(20 * 60L)}"}"""
        for (stray in listOf(row(5, "Old news"), row(20), atCursorInstantSmallerId)) {
            var calls = 0
            val transport = FakeTransport().apply {
                messages = { if (calls++ == 0) (1..20).joinToString(",", "[", "]") { row(it) } else secondPage(stray) }
            }
            val service = service(transport, FakeStorage(RemoteConfigService.KEY_SHOWN_MESSAGES to shown))
            service.refresh()
            advanceUntilIdle()
            assertEquals(2, transport.messageCalls)
            assertEquals(rowId(20), transport.cursors[1]?.id)
            assertTrue("nothing is shown from a page that strays before its cursor: $stray", service.state.value.pendingMessages.isEmpty())
        }
        // The same page with every row in range is an answer.
        var calls = 0
        val transport = FakeTransport().apply {
            messages = { if (calls++ == 0) (1..20).joinToString(",", "[", "]") { row(it) } else secondPage(row(22)) }
        }
        val service = service(transport, FakeStorage(RemoteConfigService.KEY_SHOWN_MESSAGES to shown))
        service.refresh()
        advanceUntilIdle()
        assertEquals((21..40).map { "M$it" }, service.state.value.pendingMessages.map { it.title })
    }

    @Test fun aRowWithAnUnreadableDateIsCountedAndNotShown() = runTest {
        // A full first page, all shown, whose 7th row has a broken date: still 20 rows, so the
        // walk goes on from the last row that has a place.
        val shown = (1..20).joinToString(",", transform = ::rowId)
        val broken = """{"id":"${rowId(99)}","title":"Undated","body":"b","created_at":"yesterday"}"""
        var calls = 0
        val transport = FakeTransport().apply {
            messages = {
                if (calls++ == 0) ((1..6).map { row(it) } + broken + (8..20).map { row(it) }).joinToString(",", "[", "]")
                else "[${row(21)},$broken,${row(22)}]"
            }
        }
        val service = service(transport, FakeStorage(RemoteConfigService.KEY_SHOWN_MESSAGES to shown))
        service.refresh()
        advanceUntilIdle()
        assertEquals("the undated row counted towards a full page", 2, transport.messageCalls)
        assertEquals(listOf("M21", "M22"), service.state.value.pendingMessages.map { it.title })
    }

    @Test fun aFailedLaterPageKeepsTheCardsAlreadyWaiting() = runTest {
        val transport = FakeTransport().apply { messages = { messagesJson } }
        val storage = FakeStorage(RemoteConfigService.KEY_SHOWN_MESSAGES to (1..20).joinToString(",", transform = ::rowId))
        val service = service(transport, storage)
        service.refresh()
        advanceUntilIdle()
        assertEquals(3, service.state.value.pendingMessages.size)
        // Page one is all shown rows; page two fails.
        var calls = 0
        transport.messages = { if (calls++ == 0) (1..20).joinToString(",", "[", "]") { row(it) } else throw IOException("dropped") }
        service.refresh(force = true)
        advanceUntilIdle()
        assertEquals(3, service.state.value.pendingMessages.size)
    }

    @Test fun aKeptMaintenanceFlagIsNotTowersWordEvenWhenAnotherRowParses() {
        val cached = RemoteConfig.parse("""[{"key":"maintenance","value":{"enabled":true,"message":"Back soon"}}]""")!!
        assertTrue(cached.maintenance.enabled)
        // This launch the maintenance row is broken, and another row is fine.
        val reply = RemoteConfig.parseReply("""[{"key":"maintenance","value":[]},{"key":"features","value":{"sync":true}}]""", cached)!!
        assertTrue(reply.config.maintenance.enabled) // the last good value is kept
        assertTrue(reply.parsedKeys > 0)
        assertFalse(reply.maintenanceRead) // but it is not confirmed by this reply
        assertFalse(reply.config.withoutMaintenance().maintenance.enabled)
        // A whole maintenance row is Tower's word; so is a reply that leaves maintenance at its default.
        assertTrue(RemoteConfig.parseReply("""[{"key":"maintenance","value":{"enabled":true,"message":"x"}}]""", cached)!!.maintenanceRead)
        assertTrue(RemoteConfig.parseReply("""[{"key":"features","value":{"sync":true}}]""", cached)!!.maintenanceRead)
    }
}
