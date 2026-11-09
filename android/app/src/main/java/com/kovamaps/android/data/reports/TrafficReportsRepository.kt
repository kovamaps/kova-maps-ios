package com.kovamaps.android.data.reports

import com.kovamaps.android.data.model.LatLng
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

/** The incident layer shared with the iPhone app through the `traffic_reports` table. */
class TrafficReportsRepository(private val backend: SupabaseBackend) {
    val isAvailable: Boolean get() = backend.isConfigured

    suspend fun recent(around: LatLng, radiusDegrees: Double = 0.15): List<ReportedIncident> {
        if (!backend.isConfigured) return emptyList()
        val since = DateTimeFormatter.ISO_INSTANT.format(Instant.now().minusSeconds(2 * 3600))
        val me = backend.currentAccount()?.id
        return backend.trafficReports(
            minLat = around.latitude - radiusDegrees,
            maxLat = around.latitude + radiusDegrees,
            minLng = around.longitude - radiusDegrees,
            maxLng = around.longitude + radiusDegrees,
            sinceIso = since,
        ).mapNotNull { row ->
            ReportedIncident(
                id = row.id ?: return@mapNotNull null,
                kind = IncidentKind.from(row.kind),
                coordinate = LatLng(row.latitude, row.longitude),
                createdAt = row.createdAt,
                isMine = row.userId == me,
            )
        }
    }

    suspend fun report(kind: IncidentKind, at: LatLng) {
        backend.postTrafficReport(kind.rawValue, at.latitude, at.longitude, LocalStore.isoNow())
    }

    suspend fun delete(id: String) = backend.deleteTrafficReport(id)
    suspend fun flag(id: String) = backend.flagTrafficReport(id)

    @Suppress("unused")
    private val utc = ZoneOffset.UTC
}
