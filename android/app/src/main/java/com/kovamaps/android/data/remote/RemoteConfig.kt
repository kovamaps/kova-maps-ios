package com.kovamaps.android.data.remote

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.net.URI
import java.time.Instant
import java.time.OffsetDateTime

/**
 * The switches Kova Tower controls, read from the public `app_config` table (the contract is
 * `docs/app-controls-contract.md` in the kova-admin repo). Plain values and pure functions, so
 * every decision made from it can be tested; fetching and caching live in [RemoteConfigService].
 *
 * Every field defaults to "the app works normally". A missing row, a missing key, a malformed
 * value or no network at all must never turn a feature off or lock anyone out: the remote config
 * can only take things away deliberately.
 */
data class RemoteConfig(
    /** The global maintenance switch as Tower sent it. Act on [maintenance]. */
    val globalMaintenance: Maintenance = Maintenance(),
    /** The global announcement as Tower sent it. Act on [announcement]. */
    val globalAnnouncement: Announcement = Announcement(),
    val minimumVersion: MinimumVersion = MinimumVersion(),
    val latestVersion: LatestVersion = LatestVersion(),
    /** Keys of the global feature switches stored as an explicit `false`. Anything else is on. */
    val disabledFeatures: Set<String> = emptySet(),
    /** Null when Tower sends no entry for Android, or a malformed one. */
    val platformOverride: PlatformOverride? = null,
) {
    data class Maintenance(val enabled: Boolean = false, val message: String = "")

    data class MinimumVersion(val android: String? = null, val message: String = "")

    /** The newest release. Below it the app shows a dismissible nudge; it never blocks. */
    data class LatestVersion(val android: String? = null, val message: String = "", val storeUrl: String? = null)

    enum class Level { INFO, WARNING, CRITICAL }

    data class Announcement(
        val enabled: Boolean = false,
        val title: String = "",
        val body: String = "",
        val level: Level = Level.INFO,
        val url: String? = null,
        val startsAt: Instant? = null,
        val endsAt: Instant? = null,
    ) {
        /** A stable identity for "the user dismissed this one": editing the text shows it again. */
        val dismissalKey: String get() = "$title|$body|${startsAt?.epochSecond ?: 0}"

        /** `starts_at <= now < ends_at`, a null bound being open; an empty banner is never live. */
        fun isLive(now: Instant): Boolean {
            if (!enabled || (title.isEmpty() && body.isEmpty())) return false
            if (startsAt != null && now.isBefore(startsAt)) return false
            if (endsAt != null && !now.isBefore(endsAt)) return false
            return true
        }
    }

    /**
     * Tower's switches for this platform alone (`platform_overrides.android`). They can only take
     * more away: a feature runs when neither the global switch nor this one says false, and the
     * app is in maintenance when either says so.
     */
    data class PlatformOverride(
        /** Only the switches stored as false; a missing key follows the global switch. */
        val disabledFeatures: Set<String> = emptySet(),
        val maintenance: Maintenance = Maintenance(),
        val announcement: Announcement = Announcement(),
    )

    /**
     * Each switch with the key Tower stores it under. [pausesInMaintenance] marks the features
     * that talk to our servers: maintenance pauses those. It does not silence the voice, hide the
     * speed limit, strip the route colours or blank the car screen. Those follow only their own
     * switch, so a maintenance flag can never take guidance away from someone mid-drive.
     */
    enum class Feature(val key: String, val pausesInMaintenance: Boolean) {
        INDOOR_MAPS("indoor_maps", true),
        TRAFFIC_REPORTS("traffic_reports", true),
        FEEDBACK("feedback", true),
        INCIDENT_FEEDS("incident_feeds", true),
        SYNC("sync", true),
        TRANSIT("transit", true),
        SPEED_LIMITS("speed_limits", false),
        TRAFFIC_COLORING("traffic_coloring", false),
        VOICE_GUIDANCE("voice_guidance", false),
        /** The Android Auto screen: the counterpart of the iPhone app's CarPlay switch. */
        ANDROID_AUTO("android_auto", false),
    }

    /**
     * Maintenance as it applies to this app: the platform's own when that is on (with its
     * message, or the global one if it has none), otherwise the global one.
     */
    val maintenance: Maintenance
        get() {
            val own = platformOverride?.maintenance
            if (own == null || !own.enabled) return globalMaintenance
            return Maintenance(enabled = true, message = own.message.ifEmpty { globalMaintenance.message })
        }

    /** The platform's announcement when it is live, otherwise the global one. */
    fun announcement(now: Instant): Announcement {
        val own = platformOverride?.announcement
        return if (own != null && own.isLive(now)) own else globalAnnouncement
    }

    /** Whether a feature may run: neither Tower's global switch nor its Android one says false. */
    fun allows(feature: Feature): Boolean {
        if (feature.pausesInMaintenance && maintenance.enabled) return false
        if (feature.key in disabledFeatures) return false
        return platformOverride?.disabledFeatures?.contains(feature.key) != true
    }

    /**
     * True when [currentVersion] is older than the configured minimum. An unparseable minimum
     * never blocks: locking every user out over a typo in Tower would be far worse.
     */
    fun requiresUpdate(currentVersion: String): Boolean {
        val minimum = minimumVersion.android ?: return false
        return isVersionBelow(currentVersion, minimum)
    }

    /** True when a newer release exists but this build is still allowed to run. */
    fun updateAvailable(currentVersion: String): Boolean {
        val latest = latestVersion.android ?: return false
        return !requiresUpdate(currentVersion) && isVersionBelow(currentVersion, latest)
    }

    /** Where the update buttons go: the configured store link, or the known Play listing. */
    val storeUrl: String get() = latestVersion.storeUrl ?: DEFAULT_STORE_URL

    companion object {
        const val PLATFORM = "android"
        const val DEFAULT_STORE_URL = "https://play.google.com/store/apps/details?id=com.kovamaps.android"

        val NORMAL = RemoteConfig()

        /**
         * Builds a config from the REST response: an array of `{key, value}` rows. Unknown keys
         * are ignored and each known key is read on its own, so one bad value can't spoil the
         * rest. Null only when the response is not a JSON array at all.
         */
        fun parse(text: String): RemoteConfig? {
            val rows = runCatching { Json.parseToJsonElement(text) }.getOrNull() as? JsonArray ?: return null
            var config = RemoteConfig()
            for (row in rows) {
                val obj = row as? JsonObject ?: continue
                val key = obj["key"].string() ?: continue
                val value = obj["value"] as? JsonObject ?: continue
                config = when (key) {
                    "maintenance" -> config.copy(globalMaintenance = maintenance(value))
                    "min_version" -> config.copy(
                        minimumVersion = MinimumVersion(
                            android = value[PLATFORM].string()?.takeIf { it.isNotEmpty() },
                            message = value["message"].string().orEmpty(),
                        ),
                    )
                    "latest_version" -> config.copy(
                        latestVersion = LatestVersion(
                            android = value[PLATFORM].string()?.takeIf { it.isNotEmpty() },
                            message = value["message"].string().orEmpty(),
                            storeUrl = (value["store_urls"] as? JsonObject)?.get(PLATFORM).string()?.let(::webUrl),
                        ),
                    )
                    "features" -> config.copy(disabledFeatures = explicitlyOff(value))
                    "announcement" -> config.copy(globalAnnouncement = announcement(value))
                    "platform_overrides" -> {
                        // Only our own platform's entry; anything malformed in it is ignored piece by piece.
                        val own = value[PLATFORM] as? JsonObject ?: continue
                        config.copy(
                            platformOverride = PlatformOverride(
                                disabledFeatures = (own["features"] as? JsonObject)?.let(::explicitlyOff).orEmpty(),
                                maintenance = (own["maintenance"] as? JsonObject)?.let(::maintenance) ?: Maintenance(),
                                announcement = (own["announcement"] as? JsonObject)?.let(::announcement) ?: Announcement(),
                            ),
                        )
                    }
                    else -> config
                }
            }
            return config
        }

        private fun maintenance(value: JsonObject) = Maintenance(
            enabled = value["enabled"].bool() ?: false,
            message = value["message"].string().orEmpty(),
        )

        private fun announcement(value: JsonObject) = Announcement(
            enabled = value["enabled"].bool() ?: false,
            title = value["title"].string().orEmpty(),
            body = value["body"].string().orEmpty(),
            level = level(value["level"].string()),
            url = value["url"].string()?.let(::webUrl),
            startsAt = value["starts_at"].string()?.let(::date),
            endsAt = value["ends_at"].string()?.let(::date),
        )

        /** Only a real JSON `false` switches something off; `"no"`, `0` and `null` do not. */
        private fun explicitlyOff(switches: JsonObject): Set<String> =
            switches.filterValues { it.bool() == false }.keys

        fun level(raw: String?): Level = when (raw) {
            "warning" -> Level.WARNING
            "critical" -> Level.CRITICAL
            else -> Level.INFO
        }

        /**
         * Dotted-integer comparison: `1.10 > 1.9`, `1.2 == 1.2.0`, missing parts count as 0.
         * False whenever either side is empty or holds anything other than digits and dots.
         */
        fun isVersionBelow(current: String, target: String): Boolean {
            val c = versionParts(current) ?: return false
            val t = versionParts(target) ?: return false
            for (i in 0 until maxOf(c.size, t.size)) {
                val a = c.getOrElse(i) { 0L }
                val b = t.getOrElse(i) { 0L }
                if (a != b) return a < b
            }
            return false
        }

        fun versionParts(raw: String): List<Long>? {
            val s = raw.trim()
            if (s.isEmpty() || s.any { it != '.' && it !in '0'..'9' }) return null
            val parts = s.split('.').filter { it.isNotEmpty() }.map { it.toLongOrNull() ?: return null }
            return parts.takeIf { it.isNotEmpty() }
        }

        /** ISO-8601 with an offset or `Z`, with or without fractional seconds. */
        fun date(raw: String): Instant? =
            runCatching { OffsetDateTime.parse(raw.trim()).toInstant() }.getOrNull()
                ?: runCatching { Instant.parse(raw.trim()) }.getOrNull()

        /** The link as given when it is a well-formed `http` or `https` URL, otherwise null. */
        fun webUrl(raw: String): String? {
            val s = raw.trim()
            val uri = runCatching { URI(s) }.getOrNull() ?: return null
            val scheme = uri.scheme?.lowercase() ?: return null
            if (scheme != "http" && scheme != "https") return null
            if (uri.host.isNullOrEmpty()) return null
            return s
        }
    }
}

/**
 * A message sent from Tower to everyone or to this user. Row-level security already limits the
 * rows to live ones, so the app only has to remember which it has shown.
 */
data class RemoteMessage(
    /** Lower-case UUID. */
    val id: String,
    val title: String,
    val body: String,
    val level: RemoteConfig.Level,
    val url: String?,
    val createdAt: Instant,
) {
    companion object {
        /** How many shown ids the device remembers. */
        const val SHOWN_CAP = 500

        private val UUID_PATTERN = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

        /** The id in canonical lower-case form, or null when it is not a UUID. */
        fun uuid(raw: String): String? = raw.trim().lowercase().takeIf { UUID_PATTERN.matches(it) }

        /** Usable rows, oldest first. Anything that is not a list of rows gives no messages. */
        fun parse(text: String): List<RemoteMessage> {
            val rows = runCatching { Json.parseToJsonElement(text) }.getOrNull() as? JsonArray ?: return emptyList()
            return rows.mapNotNull { row ->
                val obj = row as? JsonObject ?: return@mapNotNull null
                RemoteMessage(
                    id = obj["id"].string()?.let(::uuid) ?: return@mapNotNull null,
                    title = obj["title"].string() ?: return@mapNotNull null,
                    body = obj["body"].string() ?: return@mapNotNull null,
                    level = RemoteConfig.level(obj["level"].string()),
                    url = obj["url"].string()?.let(RemoteConfig::webUrl),
                    createdAt = obj["created_at"].string()?.let(RemoteConfig::date) ?: Instant.EPOCH,
                )
            }.distinctBy { it.id }.sortedBy { it.createdAt }
        }

        /** The messages not yet shown on this device, in the order given (oldest first). */
        fun unread(messages: List<RemoteMessage>, shown: Collection<String>): List<RemoteMessage> {
            val seen = shown.toHashSet()
            return messages.filter { it.id !in seen }
        }

        /** [shown] with [id] as the newest entry, keeping only the last [cap]. */
        fun remember(shown: List<String>, id: String, cap: Int = SHOWN_CAP): List<String> =
            (shown.filter { it != id } + id).takeLast(cap)
    }
}

/** What this build tells Tower about itself at check-in (`report_client`, contract section 3). */
object ClientCheckIn {
    /**
     * Every `app_config` key and feature switch this build reads, so Tower can show which builds
     * a switch actually reaches before someone flips it.
     */
    val configKeys: List<String> =
        listOf("maintenance", "min_version", "latest_version", "announcement", "platform_overrides") +
            RemoteConfig.Feature.entries.map { "features.${it.key}" }

    /** Only `production` and `beta` count as installs in Tower; a debuggable build is `dev`. */
    fun channel(isDebugBuild: Boolean): String = if (isDebugBuild) "dev" else "production"
}

private fun JsonElement?.string(): String? =
    (this as? JsonPrimitive)?.takeIf { it.isString }?.content

private fun JsonElement?.bool(): Boolean? {
    val p = this as? JsonPrimitive ?: return null
    if (p is JsonNull || p.isString) return null
    return when (p.content) {
        "true" -> true
        "false" -> false
        else -> null
    }
}
