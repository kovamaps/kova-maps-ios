package com.kovamaps.android.data.remote

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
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
    /** Tower's limits on billed Google requests (`app_config` key `google`). */
    val googleSpend: GoogleSpend = GoogleSpend(),
) {
    /**
     * `{"enabled": true, "daily_budget": 300, "daily_photo_budget": 300}`, the row the iPhone app
     * reads too. `enabled: false` stops every Google Places request (searches, place cards,
     * photos); [dailyBudget] is how many billed searches and place cards one phone may make in a
     * local day, and [dailyPhotoBudget] how many photos it may buy straight from Google. Photos
     * from Kova's own photo cache are not counted. [photoCache] (`"photo_cache": true`) turns on
     * Kova's shared photo cache; it is off until Tower says so, so a build never depends on an
     * endpoint that is not deployed yet. See `GoogleCallGate` and `PlacePhotos`.
     */
    data class GoogleSpend(
        val enabled: Boolean = true,
        val dailyPhotoBudget: Int = DEFAULT_DAILY_PHOTO_BUDGET,
        val dailyBudget: Int = DEFAULT_DAILY_BUDGET,
        val photoCache: Boolean = false,
    ) {
        companion object {
            /** A day of normal browsing with photos on every visible card, once Kova's cache is in front. */
            const val DEFAULT_DAILY_PHOTO_BUDGET = 300
            /** Same as iOS: a heavy real user makes a few dozen; this caps a runaway loop at a few dollars. */
            const val DEFAULT_DAILY_BUDGET = 300
        }
    }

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
        /**
         * A stable identity for "the user dismissed this one": editing the text or the start
         * shows it again. A JSON array, so no title can run into a body and look like another
         * banner, and the start is kept whole, fractions of a second included.
         */
        val dismissalKey: String
            get() = buildJsonArray {
                add(JsonPrimitive(title))
                add(JsonPrimitive(body))
                add(startsAt?.let { JsonPrimitive(it.toString()) } ?: JsonNull)
            }.toString()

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
     * Each switch this build reads, with the key Tower stores it under. Tower has others
     * (`feedback`, `incident_feeds`) for features Android does not have; they are not listed, so
     * the check-in never claims a switch reaches this build when it does not.
     *
     * [pausesInMaintenance] marks the features that talk to our servers: maintenance pauses
     * those. It does not silence the voice, hide the speed limit, strip the route colours or
     * blank the car screen. Those follow only their own switch, so a maintenance flag can never
     * take guidance away from someone mid-drive.
     */
    enum class Feature(val key: String, val pausesInMaintenance: Boolean) {
        INDOOR_MAPS("indoor_maps", true),
        TRAFFIC_REPORTS("traffic_reports", true),
        SYNC("sync", true),
        TRANSIT("transit", true),
        SPEED_LIMITS("speed_limits", false),
        TRAFFIC_COLORING("traffic_coloring", false),
        VOICE_GUIDANCE("voice_guidance", false),
        /** The Android Auto screen: the counterpart of the iPhone app's CarPlay switch. */
        ANDROID_AUTO("android_auto", false),
        /** Toll points and NYC DOT's traffic cameras on a drive. They ask OpenStreetMap and NYC DOT, not our servers. */
        TOLL_TRAFFIC_CAMERAS("toll_traffic_cameras", false),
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

    /**
     * The next moment after [now] at which a banner's window opens or closes, or null when
     * nothing is scheduled: the screen re-evaluates then instead of polling a clock.
     */
    fun nextAnnouncementChange(now: Instant): Instant? =
        listOfNotNull(globalAnnouncement, platformOverride?.announcement)
            .filter { it.enabled }
            .flatMap { listOfNotNull(it.startsAt, it.endsAt) }
            .filter { it.isAfter(now) }
            .minOrNull()

    /**
     * Whether a feature may run: neither Tower's global switch nor its Android one says false,
     * and the app is not in maintenance. [maintenanceConfirmed] false leaves maintenance out: a
     * maintenance flag read from the copy on disk pauses nothing until Tower repeats it during
     * this launch (see [RemoteFlags]). An explicit `false` switch applies either way.
     */
    /** This config with maintenance off everywhere: what an unconfirmed maintenance flag amounts to. */
    fun withoutMaintenance(): RemoteConfig =
        copy(globalMaintenance = Maintenance(), platformOverride = platformOverride?.copy(maintenance = Maintenance()))

    /** This config with no minimum version: what an unconfirmed minimum amounts to. */
    fun withoutMinimum(): RemoteConfig = copy(minimumVersion = MinimumVersion())

    fun allows(feature: Feature, maintenanceConfirmed: Boolean = true): Boolean {
        if (maintenanceConfirmed && feature.pausesInMaintenance && maintenance.enabled) return false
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

        /** A parsed reply: the config to use, and whether Tower actually said anything in it. */
        data class Reply(
            val config: RemoteConfig,
            /** How many known keys were read whole, with nothing kept from the last good copy. */
            val parsedKeys: Int,
            /**
             * Whether what this reply says about maintenance is Tower's own word: false when the
             * `maintenance` row, or the platform entry's maintenance, did not parse and the last
             * good value was kept in its place. A kept value is as unconfirmed as the cache it came from.
             */
            val maintenanceRead: Boolean = true,
            /**
             * Whether this reply carries Tower's own `min_version` row, read whole. False when the
             * row did not parse and the last good minimum was kept, and false when there is no
             * such row (then there is no minimum to act on either). A minimum only blocks once
             * this has been true during the launch: another row parsing does not vouch for it.
             */
            val minimumRead: Boolean = false,
        )

        /** [parseReply] with nothing to fall back on: a key that does not parse takes its default. */
        fun parse(text: String): RemoteConfig? = parseReply(text, previous = null)?.config

        /**
         * Builds a config from the REST response: an array of `{key, value}` rows. Unknown keys
         * are ignored and each known key is read on its own, so one bad value can't spoil the
         * rest. Null only when the response is not a JSON array at all.
         *
         * A key that is missing takes its default. A key that is there but does not parse (the
         * wrong shape, a switch that is not a JSON boolean, a version that is not digits and
         * dots, a date that is not a date) keeps its value from [previous], the last good copy,
         * so a broken row can neither lift a minimum version nor switch something back on.
         */
        fun parseReply(text: String, previous: RemoteConfig?): Reply? {
            val rows = runCatching { Json.parseToJsonElement(text) }.getOrNull() as? JsonArray ?: return null
            val last = previous ?: NORMAL
            var config = RemoteConfig()
            // Per key: true when the row was read whole, false when anything in it was kept.
            val readWhole = HashMap<String, Boolean>()
            var maintenanceKept = false
            for (row in rows) {
                val obj = row as? JsonObject ?: continue
                val key = obj["key"].string() ?: continue
                val value = obj["value"] as? JsonObject
                var whole = true
                fun <T> T.kept(): T = also { whole = false }
                config = when (key) {
                    "maintenance" -> config.copy(globalMaintenance = value?.let(::maintenance) ?: last.globalMaintenance.kept())
                    "min_version" -> config.copy(minimumVersion = value?.let(::minimumVersion) ?: last.minimumVersion.kept())
                    "latest_version" -> config.copy(latestVersion = value?.let(::latestVersion) ?: last.latestVersion.kept())
                    "features" -> {
                        val switches = value?.let { switches(it, last.disabledFeatures) }
                        if (switches?.whole != true) whole = false
                        config.copy(disabledFeatures = switches?.off ?: last.disabledFeatures)
                    }
                    "announcement" -> config.copy(globalAnnouncement = value?.let(::announcement) ?: last.globalAnnouncement.kept())
                    "google" -> config.copy(
                        googleSpend = value?.let(::googleSpend)
                            // An explicit off (Google, or the photo cache) is obeyed even when the
                            // rest of the row has a typo: a switch must never depend on the budgets parsing.
                            ?: last.googleSpend.let { kept ->
                                kept.copy(
                                    enabled = kept.enabled && value?.get("enabled").bool() != false,
                                    photoCache = kept.photoCache && value?.get("photo_cache").bool() != false,
                                )
                            }.kept(),
                    )
                    "platform_overrides" -> {
                        val own = value?.get(PLATFORM)
                        val entry = own as? JsonObject
                        config.copy(
                            platformOverride = when {
                                value == null -> last.platformOverride.kept().also { maintenanceKept = true }
                                // No entry for Android: the global values stand.
                                own == null || own is JsonNull -> null
                                entry == null -> last.platformOverride.kept().also { maintenanceKept = true }
                                else -> {
                                    val before = last.platformOverride ?: PlatformOverride()
                                    // Each piece on its own: missing is its default, broken keeps the last good one.
                                    fun <T> piece(name: String, default: T, kept: T, read: (JsonObject) -> T?): T {
                                        val raw = entry[name]
                                        if (raw == null || raw is JsonNull) return default
                                        return (raw as? JsonObject)?.let(read) ?: kept.kept()
                                    }
                                    PlatformOverride(
                                        disabledFeatures = piece("features", emptySet(), before.disabledFeatures) { f ->
                                            switches(f, before.disabledFeatures).also { if (!it.whole) whole = false }.off
                                        },
                                        maintenance = run {
                                            val soFar = whole
                                            whole = true
                                            piece("maintenance", Maintenance(), before.maintenance, ::maintenance).also {
                                                if (!whole) maintenanceKept = true
                                                whole = whole && soFar
                                            }
                                        },
                                        announcement = piece("announcement", Announcement(), before.announcement, ::announcement),
                                    )
                                }
                            },
                        )
                    }
                    else -> continue
                }
                readWhole[key] = whole
                if (key == "maintenance" && !whole) maintenanceKept = true
            }
            return Reply(
                config,
                readWhole.count { it.value },
                maintenanceRead = !maintenanceKept,
                minimumRead = readWhole["min_version"] == true,
            )
        }

        /**
         * A missing `enabled` is on, and a missing budget is the default. One that is there and
         * is not a JSON boolean, or not a whole number above zero, does not parse: a typo in
         * Tower must neither switch photos off for everyone nor lift the limit.
         */
        private fun googleSpend(value: JsonObject): GoogleSpend? {
            val enabled = value["enabled"].let { if (it == null || it is JsonNull) true else it.bool() ?: return null }
            val photos = budget(value["daily_photo_budget"], GoogleSpend.DEFAULT_DAILY_PHOTO_BUDGET) ?: return null
            val data = budget(value["daily_budget"], GoogleSpend.DEFAULT_DAILY_BUDGET) ?: return null
            val photoCache = value["photo_cache"].let { if (it == null || it is JsonNull) false else it.bool() ?: return null }
            return GoogleSpend(enabled, photos, data, photoCache)
        }

        /** Missing is [default]; there but not a whole number above zero is null (does not parse). */
        private fun budget(raw: kotlinx.serialization.json.JsonElement?, default: Int): Int? {
            if (raw == null || raw is JsonNull) return default
            return (raw as? JsonPrimitive)?.takeIf { !it.isString }?.content?.toIntOrNull()?.takeIf { it > 0 }
        }

        private fun minimumVersion(value: JsonObject): MinimumVersion? {
            val version = version(value[PLATFORM]) ?: return null
            val message = text(value["message"]) ?: return null
            return MinimumVersion(android = version.value, message = message)
        }

        private fun latestVersion(value: JsonObject): LatestVersion? {
            val version = version(value[PLATFORM]) ?: return null
            val message = text(value["message"]) ?: return null
            val storeUrl = storeUrl(value["store_urls"]) ?: return null
            return LatestVersion(android = version.value, message = message, storeUrl = storeUrl.value)
        }

        /**
         * No `store_urls`, or none for Android, is "use the known listing". One that is there
         * and is not an object holding an `http(s)` string does not parse: the update button
         * keeps the last good link instead of quietly falling back to another page.
         */
        private fun storeUrl(raw: JsonElement?): Read<String?>? {
            if (raw == null || raw is JsonNull) return Read(null)
            return link((raw as? JsonObject ?: return null)[PLATFORM])
        }

        /**
         * A missing, null or empty link is "none", which is how Tower clears one. Anything else
         * must be a string holding a well-formed `http` or `https` URL, or it does not parse.
         */
        private fun link(raw: JsonElement?): Read<String?>? {
            if (raw == null || raw is JsonNull) return Read(null)
            val text = raw.string() ?: return null
            if (text.isBlank()) return Read(null)
            return webUrl(text)?.let { Read(it) }
        }

        /**
         * The same rows [parse] reads, for the copy kept on disk. What is stored is the config
         * in force, kept values included, not Tower's raw text: a broken row must not replace
         * the last good one on disk either. Keys at their default are left out.
         */
        fun encode(config: RemoteConfig): String = buildJsonArray {
            fun row(key: String, value: JsonObject) = add(buildJsonObject { put("key", key); put("value", value) })
            fun maintenance(m: Maintenance) = buildJsonObject { put("enabled", m.enabled); put("message", m.message) }
            fun switches(off: Set<String>) = buildJsonObject { off.sorted().forEach { put(it, false) } }
            fun announcement(a: Announcement) = buildJsonObject {
                put("enabled", a.enabled)
                put("title", a.title)
                put("body", a.body)
                put("level", a.level.name.lowercase())
                put("url", a.url)
                put("starts_at", a.startsAt?.toString())
                put("ends_at", a.endsAt?.toString())
            }
            if (config.globalMaintenance != Maintenance()) row("maintenance", maintenance(config.globalMaintenance))
            if (config.minimumVersion != MinimumVersion()) {
                row("min_version", buildJsonObject { put(PLATFORM, config.minimumVersion.android); put("message", config.minimumVersion.message) })
            }
            if (config.latestVersion != LatestVersion()) {
                row("latest_version", buildJsonObject {
                    put(PLATFORM, config.latestVersion.android)
                    put("message", config.latestVersion.message)
                    config.latestVersion.storeUrl?.let { put("store_urls", buildJsonObject { put(PLATFORM, it) }) }
                })
            }
            if (config.disabledFeatures.isNotEmpty()) row("features", switches(config.disabledFeatures))
            if (config.globalAnnouncement != Announcement()) row("announcement", announcement(config.globalAnnouncement))
            if (config.googleSpend != GoogleSpend()) {
                row("google", buildJsonObject {
                    put("enabled", config.googleSpend.enabled)
                    put("daily_photo_budget", config.googleSpend.dailyPhotoBudget)
                    put("daily_budget", config.googleSpend.dailyBudget)
                    put("photo_cache", config.googleSpend.photoCache)
                })
            }
            config.platformOverride?.let { own ->
                row("platform_overrides", buildJsonObject {
                    put(PLATFORM, buildJsonObject {
                        put("features", switches(own.disabledFeatures))
                        put("maintenance", maintenance(own.maintenance))
                        put("announcement", announcement(own.announcement))
                    })
                })
            }
        }.toString()

        /**
         * Null when `enabled` is there and is not a JSON boolean, or `message` is there and is
         * not a string; a missing one is off, with no message.
         */
        private fun maintenance(value: JsonObject): Maintenance? {
            val enabled = flag(value["enabled"]) ?: return null
            val message = text(value["message"]) ?: return null
            return Maintenance(enabled = enabled, message = message)
        }

        /**
         * Null when `enabled` is not a JSON boolean, a bound is there and is not a date, a text
         * is there and is not a string, the level is there and is not one this build knows, or
         * the link is there and is not an `http(s)` string. A banner drawn at the wrong level,
         * or with its text or its link gone, is not what Tower wrote.
         */
        private fun announcement(value: JsonObject): Announcement? {
            val enabled = flag(value["enabled"]) ?: return null
            val startsAt = bound(value["starts_at"]) ?: return null
            val endsAt = bound(value["ends_at"]) ?: return null
            val title = text(value["title"]) ?: return null
            val body = text(value["body"]) ?: return null
            val level = knownLevel(value["level"]) ?: return null
            val url = link(value["url"]) ?: return null
            return Announcement(
                enabled = enabled,
                title = title,
                body = body,
                level = level,
                url = url.value,
                startsAt = startsAt.value,
                endsAt = endsAt.value,
            )
        }

        /** A value that was read, null included; a null [Read] itself means "did not parse". */
        private class Read<T>(val value: T)

        /** A missing or null flag is false; anything but a JSON boolean does not parse. */
        private fun flag(raw: JsonElement?): Boolean? =
            if (raw == null || raw is JsonNull) false else raw.bool()

        /** A missing, null or empty version is "none"; otherwise it must be digits and dots. */
        private fun version(raw: JsonElement?): Read<String?>? {
            if (raw == null || raw is JsonNull) return Read(null)
            val text = raw.string() ?: return null
            if (text.isEmpty()) return Read(null)
            return if (versionParts(text) != null) Read(text) else null
        }

        /** A missing or null bound is open; otherwise it must be an ISO-8601 date. */
        private fun bound(raw: JsonElement?): Read<Instant?>? {
            if (raw == null || raw is JsonNull) return Read(null)
            return raw.string()?.let(::date)?.let { Read(it) }
        }

        private class Switches(val off: Set<String>, val whole: Boolean)

        /**
         * Only a real JSON `false` switches something off and only a real `true` switches it
         * on. Anything else (`"false"`, `0`, `null`) is not an answer, so that switch stays as
         * [before] had it: off if it was explicitly off, otherwise on.
         */
        private fun switches(value: JsonObject, before: Set<String>): Switches {
            val off = HashSet<String>()
            var whole = true
            for ((key, raw) in value) {
                when (raw.bool()) {
                    false -> off += key
                    true -> Unit
                    null -> { whole = false; if (key in before) off += key }
                }
            }
            return Switches(off, whole)
        }

        /** A missing or null text is empty; anything but a JSON string does not parse. */
        private fun text(raw: JsonElement?): String? =
            if (raw == null || raw is JsonNull) "" else raw.string()

        /** A missing or null level is the default; otherwise it must be one of the three names. */
        private fun knownLevel(raw: JsonElement?): Level? {
            if (raw == null || raw is JsonNull) return Level.INFO
            return when (raw.string()) {
                "info" -> Level.INFO
                "warning" -> Level.WARNING
                "critical" -> Level.CRITICAL
                else -> null
            }
        }

        /** The lenient reading, for a message card: an unknown level is shown as plain information. */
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

        /**
         * The numbers between the dots, or null for anything that is not a version: other
         * characters, or an empty component (`1..2`, `.5`, `1.`), which is a typo and not a zero.
         */
        fun versionParts(raw: String): List<Long>? {
            val s = raw.trim()
            if (s.isEmpty() || s.any { it != '.' && it !in '0'..'9' }) return null
            return s.split('.').map { it.toLongOrNull() ?: return null }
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

        /** Rows per request; a full page means there may be more behind it. */
        const val PAGE_SIZE = 20

        private val UUID_PATTERN = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

        /** The id in canonical lower-case form, or null when it is not a UUID. */
        fun uuid(raw: String): String? = raw.trim().lowercase().takeIf { UUID_PATTERN.matches(it) }

        /**
         * One page of the messages request: the usable rows, how many rows came back at all,
         * and the place of every row that has one (usable as a message or not), in the order
         * the server sent them. The last of them is where the next page starts.
         */
        data class Page(val messages: List<RemoteMessage>, val rows: Int, val places: List<MessageCursor> = emptyList()) {
            val first: MessageCursor? get() = places.firstOrNull()
            val last: MessageCursor? get() = places.lastOrNull()

            /**
             * Whether every row with a place lies strictly after [cursor]: the test of a page
             * asked for after it. All of them, not the two ends: a page whose ends are in range
             * can still carry a row from before the cursor in its middle.
             */
            fun liesAfter(cursor: MessageCursor): Boolean = places.all { it.isAfter(cursor) }
        }

        /** Usable rows, oldest first. Anything that is not a list of rows gives no messages. */
        fun parse(text: String): List<RemoteMessage> = parsePage(text)?.messages.orEmpty()

        /** Null when the reply is not a list of rows at all. */
        fun parsePage(text: String): Page? {
            val rows = runCatching { Json.parseToJsonElement(text) }.getOrNull() as? JsonArray ?: return null
            fun place(row: JsonElement): MessageCursor? {
                val obj = row as? JsonObject ?: return null
                return MessageCursor.of(obj["created_at"].string(), obj["id"].string())
            }
            // A row is shown only when it has a place in the list: a real date and a real id.
            // One whose `created_at` cannot be read has no known order, so it can neither be
            // sorted among the others nor be checked against the place a page was asked after.
            // It still counts as a row received.
            val messages = rows.mapNotNull { row ->
                val obj = row as? JsonObject ?: return@mapNotNull null
                val at = place(row) ?: return@mapNotNull null
                RemoteMessage(
                    id = at.id,
                    title = obj["title"].string() ?: return@mapNotNull null,
                    body = obj["body"].string() ?: return@mapNotNull null,
                    level = RemoteConfig.level(obj["level"].string()),
                    url = obj["url"].string()?.let(RemoteConfig::webUrl),
                    createdAt = RemoteConfig.date(at.createdAt) ?: return@mapNotNull null,
                )
            }.distinctBy { it.id }.sortedBy { it.createdAt }
            return Page(messages, rows.size, places = rows.mapNotNull(::place))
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

/**
 * A place in the messages list, which is ordered by `(created_at, id)`: the row a page ended on.
 * The next page asks for the rows after it. Counting rows from the start instead (an offset)
 * skips a message whenever an earlier row expires between two requests, because every later
 * row then moves up one.
 *
 * [createdAt] is the server's own text, sent back as it came, so no precision is lost on the
 * way; it has been checked to be a date and [id] to be a UUID, so neither can break the filter.
 */
data class MessageCursor(val createdAt: String, val id: String) {
    /**
     * Whether this place comes strictly after [other] in the list's order: a later instant, or
     * the same instant and a greater id. Instants are compared, not their text, since the
     * server may write the same moment with another offset or fewer digits.
     */
    fun isAfter(other: MessageCursor): Boolean {
        val mine = RemoteConfig.date(createdAt) ?: return false
        val theirs = RemoteConfig.date(other.createdAt) ?: return false
        return mine > theirs || (mine == theirs && id > other.id)
    }

    companion object {
        fun of(createdAt: String?, id: String?): MessageCursor? {
            val at = createdAt?.trim() ?: return null
            if (RemoteConfig.date(at) == null) return null
            return MessageCursor(at, id?.let(RemoteMessage::uuid) ?: return null)
        }
    }
}

/** What this build tells Tower about itself at check-in (`report_client`, contract section 3). */
object ClientCheckIn {
    /**
     * Every `app_config` key and feature switch this build reads, and no other, so Tower can show
     * which builds a switch actually reaches before someone flips it.
     */
    val configKeys: List<String> =
        listOf("maintenance", "min_version", "latest_version", "announcement", "platform_overrides", "google") +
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
