package com.kovamaps.android.data.model

import kotlinx.serialization.Serializable
import java.util.UUID

/**
 * Mirrors `FavoritePlace.swift` field for field: the iOS, web and Android apps all read and
 * write the same `sync_snapshots` row. Swift writes UUIDs upper-cased, so [newId] does too.
 */
@Serializable
data class FavoritePlace(
    val id: String,
    val title: String,
    val subtitle: String,
    val latitude: Double,
    val longitude: Double,
    val customTitle: String? = null,
    val emoji: String? = null,
    val colorHex: String? = null,
) {
    val displayTitle: String get() = customTitle?.takeIf { it.isNotBlank() } ?: title
    val coordinate: LatLng get() = LatLng(latitude, longitude)

    companion object {
        fun newId(): String = UUID.randomUUID().toString().uppercase()
    }
}

/** Mirrors `RecentSearch.swift`. [date] is ISO 8601 with fractional seconds, as Swift writes it. */
@Serializable
data class RecentSearch(
    val id: String,
    val title: String,
    val subtitle: String,
    val latitude: Double,
    val longitude: Double,
    val date: String,
) {
    val coordinate: LatLng get() = LatLng(latitude, longitude)
}
