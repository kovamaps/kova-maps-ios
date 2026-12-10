package com.kovamaps.android.data.reports

import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.remote.FeaturePaused
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.data.secure.SecureStore
import com.kovamaps.android.data.store.LocalStore
import com.kovamaps.android.data.sync.SupabaseBackend
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter

enum class IncidentKind(val rawValue: String, val emoji: String) {
    ACCIDENT("Accident", "💥"),
    HAZARD("Hazard", "⚠️"),
    ROAD_CLOSED("Road Closed", "🚧"),
    SLOW_TRAFFIC("Slow Traffic", "🐢");

    companion object {
        fun from(raw: String) = entries.firstOrNull { it.rawValue == raw } ?: HAZARD
    }
}

data class ReportedIncident(
    val id: String,
    val kind: IncidentKind,
    val coordinate: LatLng,
    val createdAt: String,
    val isMine: Boolean,
)

/**
 * Which reports this person filed, by id, per account. The map needs to know only that (to offer
 * "remove" instead of "flag"), and knowing it from its own record means it never needs anyone's
 * account id from the server.
 */
interface FiledReports {
    fun ids(accountId: String): Set<String>
    fun add(accountId: String, id: String)
    fun remove(accountId: String, id: String)
    /** The account was signed out or deleted here: its record leaves the phone. */
    fun forget(accountId: String)

    /** For tests, and when no sealed storage is at hand. */
    class InMemory : FiledReports {
        private val byAccount = java.util.concurrent.ConcurrentHashMap<String, MutableSet<String>>()
        override fun ids(accountId: String): Set<String> = byAccount[accountId].orEmpty().toSet()
        override fun add(accountId: String, id: String) { byAccount.getOrPut(accountId) { java.util.concurrent.ConcurrentHashMap.newKeySet() } += id }
        override fun remove(accountId: String, id: String) { byAccount[accountId]?.remove(id) }
        override fun forget(accountId: String) { byAccount.remove(accountId) }
    }

    /**
     * Kept sealed ([SecureStore]) so a report stays removable after the app restarts. Reports
     * are shown for two hours; ids older than a day are dropped, and at most [MAX] are kept.
     */
    class Sealed(private val store: SecureStore, private val now: () -> Long = System::currentTimeMillis) : FiledReports {
        /** Named by a hash of the account id, so the id itself is not written in the key. */
        private fun key(accountId: String) = "reports.filed.${hash(accountId)}"

        private fun read(accountId: String): Map<String, Long> =
            store.get(key(accountId)).orEmpty().split(',').mapNotNull { entry ->
                val (id, at) = entry.split('@', limit = 2).takeIf { it.size == 2 } ?: return@mapNotNull null
                at.toLongOrNull()?.let { id to it }
            }.toMap().filterValues { now() - it < DAY }

        private fun write(accountId: String, entries: Map<String, Long>) {
            val kept = entries.entries.sortedByDescending { it.value }.take(MAX)
            store.put(key(accountId), kept.joinToString(",") { "${it.key}@${it.value}" }.ifEmpty { null })
        }

        @Synchronized override fun ids(accountId: String): Set<String> = read(accountId).keys
        @Synchronized override fun add(accountId: String, id: String) {
            if (id.any { it == ',' || it == '@' }) return
            write(accountId, read(accountId) + (id to now()))
        }
        @Synchronized override fun remove(accountId: String, id: String) = write(accountId, read(accountId) - id)
        @Synchronized override fun forget(accountId: String) {
            store.put(key(accountId), null)
            // What a pre-release build of this branch named by the plain id.
            store.put("reports.filed.$accountId", null)
        }

        private companion object {
            fun hash(accountId: String): String =
                java.security.MessageDigest.getInstance("SHA-256").digest(accountId.toByteArray()).joinToString("") { "%02x".format(it) }.take(32)
            const val DAY = 24 * 3_600_000L
            const val MAX = 100
        }
    }
}

/** The incident layer shared with the iPhone app through the `traffic_reports` table. */
class TrafficReportsRepository(
    private val backend: SupabaseBackend,
    private val filed: FiledReports = FiledReports.InMemory(),
) {
    val isAvailable: Boolean get() = backend.isConfigured

    /** Guards [generation] and every write to [filed] that follows a request. */
    private val lock = Any()
    /** Goes up each time an account's record is forgotten. Guarded by [lock]. */
    private var generation = 0L

    /** An account signed out or deleted here takes its record of filed reports with it. */
    fun forget(accountId: String) = synchronized(lock) {
        generation++
        filed.forget(accountId)
    }

    /**
     * Records [id] for the session a request was made in, only if that session is still the one
     * held and no account was forgotten while the request was in the air: a reply that lands
     * after a sign-out does not write the signed-out account's record back.
     */
    private fun recordIfStill(session: com.kovamaps.android.data.sync.AuthSession, startedAt: Long, write: (String) -> Unit) = synchronized(lock) {
        if (generation == startedAt && backend.currentSession() == session) write(session.account.id)
    }

    suspend fun recent(around: LatLng, radiusDegrees: Double = 0.15): List<ReportedIncident> {
        if (!backend.isConfigured || !allowed) return emptyList()
        val since = DateTimeFormatter.ISO_INSTANT.format(Instant.now().minusSeconds(2 * 3600))
        val mine = backend.currentAccount()?.id?.let(filed::ids).orEmpty()
        val rows = backend.trafficReports(
            minLat = around.latitude - radiusDegrees,
            maxLat = around.latitude + radiusDegrees,
            minLng = around.longitude - radiusDegrees,
            maxLng = around.longitude + radiusDegrees,
            sinceIso = since,
        )
        // Switched off while the request was in the air: its reports are not put on the map.
        if (!allowed) return emptyList()
        return rows.mapNotNull { row ->
            val id = row.id ?: return@mapNotNull null
            ReportedIncident(
                id = id,
                kind = IncidentKind.from(row.kind),
                coordinate = LatLng(row.latitude, row.longitude),
                createdAt = row.createdAt,
                isMine = id in mine,
            )
        }
    }

    suspend fun report(kind: IncidentKind, at: LatLng) {
        requireAllowed()
        val session = backend.currentSession()
        val startedAt = synchronized(lock) { generation }
        val id = backend.postTrafficReport(kind.rawValue, at.latitude, at.longitude, LocalStore.isoNow())
        if (session != null && id != null) recordIfStill(session, startedAt) { account -> filed.add(account, id) }
    }

    suspend fun delete(id: String) {
        requireAllowed()
        val session = backend.currentSession()
        val startedAt = synchronized(lock) { generation }
        backend.deleteTrafficReport(id)
        if (session != null) recordIfStill(session, startedAt) { account -> filed.remove(account, id) }
    }

    suspend fun flag(id: String) {
        requireAllowed()
        backend.flagTrafficReport(id)
    }

    /** Tower's `traffic_reports` switch, checked where each request starts. Maintenance turns it off too. */
    private val allowed: Boolean get() = RemoteFlags.allows(RemoteConfig.Feature.TRAFFIC_REPORTS)

    private fun requireAllowed() {
        if (!allowed) throw FeaturePaused("Traffic reports are paused right now")
    }

    @Suppress("unused")
    private val utc = ZoneOffset.UTC
}
