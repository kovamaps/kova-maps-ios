package com.kovamaps.android.data.sync

import com.kovamaps.android.data.model.FavoritePlace
import com.kovamaps.android.data.model.RecentSearch
import kotlinx.serialization.Serializable

/**
 * The user data worth carrying between devices, and the three-way merge from
 * `SyncBackend.swift` so an Android phone and an iPhone editing the same account converge
 * instead of overwriting each other.
 */
@Serializable
data class SyncSnapshot(
    val favorites: List<FavoritePlace>,
    val recents: List<RecentSearch>,
    val updatedAt: String,
    /** Database-issued version of the pulled row, or null when no row exists. */
    val version: Long? = null,
) {
    fun hasSameContent(other: SyncSnapshot) = favorites == other.favorites && recents == other.recents

    companion object {
        val empty = SyncSnapshot(emptyList(), emptyList(), "1970-01-01T00:00:00.000Z")

        private fun instant(text: String): java.time.Instant? =
            runCatching { java.time.OffsetDateTime.parse(text).toInstant() }.getOrNull()
                ?: runCatching { java.time.Instant.parse(text) }.getOrNull()

        private fun iso(instant: java.time.Instant): String =
            java.time.format.DateTimeFormatter.ISO_INSTANT.format(instant.truncatedTo(java.time.temporal.ChronoUnit.MILLIS))

        /** One millisecond after [stored], the server copy's stamp: newer than it, and never in the future. */
        fun justAfter(stored: String): String = iso((instant(stored) ?: java.time.Instant.EPOCH).plusMillis(1))

        /**
         * The stamp for a push: [now], or just after [stored] when the phone's clock is behind
         * the copy on the server (the server refuses a write older than the copy it keeps).
         */
        fun stamp(now: String, stored: String): String {
            val n = instant(now) ?: return justAfter(stored)
            val s = instant(stored) ?: return now
            return if (n.isAfter(s)) now else justAfter(stored)
        }
        /** Retry using the database clock, while still advancing beyond the pulled copy. */
        fun retryStamp(serverTime: String?, stored: String): String? =
            serverTime?.takeIf { instant(it) != null }?.let { stamp(it, stored) }

        private const val MAX_RECENTS = 10

        /**
         * Merge this device's data with the server's, against `base`, the snapshot this device
         * last agreed on with the server. The base is what tells an item *added* on one side
         * apart from an item *deleted* on the other. Conflicts resolve toward keeping data.
         */
        fun merged(local: SyncSnapshot, remote: SyncSnapshot, base: SyncSnapshot, now: String): SyncSnapshot {
            val favorites = mergeItems(local.favorites, remote.favorites, base.favorites) { it.id }
                .distinctBy { "${it.title}\u0001${it.subtitle}" }
            val recents = mergeItems(local.recents, remote.recents, base.recents) { it.id }
                .sortedByDescending { it.date }
                .distinctBy { "${it.title}\u0001${it.subtitle}" }
                .take(MAX_RECENTS)
            return SyncSnapshot(favorites, recents, now)
        }

        /**
         * Puts back a copy that was unreadable for a while ([recovered], with the [base] it last
         * agreed on with the server) into the lists as they are now ([current]): a three-way merge
         * in which [current] wins every conflict. An item [current] changed since [base] (added,
         * edited or deleted) stays as [current] has it; an item it left alone takes [recovered]'s
         * change (an edit, a deletion, or an addition). Newer edits are never overwritten by
         * older ones coming back.
         */
        fun restored(recovered: SyncSnapshot, current: SyncSnapshot, base: SyncSnapshot, now: String): SyncSnapshot {
            val favorites = restoreItems(recovered.favorites, current.favorites, base.favorites, { it.id }) { placeKey(it.title, it.subtitle) }
            // Deduplicated before the time sort: [restoreItems] lists the entries current holds
            // first, so a current recent beats a recovered one for the same place (title and
            // address) whatever their timestamps. Sorting first would let an older copy's clock
            // pick the winner.
            val recents = restoreItems(recovered.recents, current.recents, base.recents, { it.id }) { placeKey(it.title, it.subtitle) }
                .sortedByDescending { it.date }
                .take(MAX_RECENTS)
            return SyncSnapshot(favorites, recents, now)
        }

        /** A place as recovery compares it: title and address, case, width and spacing aside. */
        internal fun placeKey(title: String, subtitle: String): Pair<String, String> {
            fun norm(text: String) = java.text.Normalizer.normalize(text, java.text.Normalizer.Form.NFKC)
                .lowercase().trim().replace(Regex("\\s+"), " ")
            return norm(title) to norm(subtitle)
        }

        private fun <T> restoreItems(
            recovered: List<T>, current: List<T>, base: List<T>,
            id: (T) -> String, place: (T) -> Pair<String, String>,
        ): List<T> {
            val baseById = base.associateBy(id)
            val recoveredById = recovered.associateBy(id)
            val currentIds = current.map(id).toSet()
            val recoveredIdsByPlace = recovered.groupBy(place).mapValues { (_, items) -> items.map(id).toSet() }
            val currentPlaces = current.map(place).toSet()
            // Places current deleted since the base. Matched by place as well as by id: the
            // recovered copy may hold the same place re-saved under a new id, which must not
            // bring back a place deleted elsewhere.
            val deletedPlaces = base.map(place).toSet() - currentPlaces
            val result = ArrayList<T>()
            // In the current order: current's own value when it changed since the base, else
            // recovered's (which may be a deletion).
            for (item in current) {
                val key = id(item)
                val recreated = recoveredIdsByPlace[place(item)].orEmpty().any { it != key }
                if (recreated || item != baseById[key]) result += item
                else recoveredById[key]?.let {
                    if (place(it) == place(item) || place(it) !in currentPlaces) result += it
                }
            }
            // Items current does not have: added in recovered (current never had them), or
            // deleted by current since the base, by id or by place (current wins).
            for (item in recovered) {
                val key = id(item)
                if (place(item) in currentPlaces || place(item) in deletedPlaces || key in currentIds || key in baseById) continue
                result += item
            }
            return result.distinctBy(place)
        }

        private fun <T> mergeItems(local: List<T>, remote: List<T>, base: List<T>, id: (T) -> String): List<T> {
            val baseById = base.associateBy(id)
            val remoteById = remote.associateBy(id)
            val localIds = local.map(id).toSet()
            val merged = ArrayList<T>()
            for (item in local) {
                val key = id(item)
                val theirs = remoteById[key]
                val original = baseById[key]
                when {
                    theirs != null -> merged += if (item == original) theirs else item
                    original != null && original == item -> Unit // deleted elsewhere
                    else -> merged += item // added here, or edited after a remote delete
                }
            }
            for (item in remote) {
                val key = id(item)
                if (key in localIds) continue
                val original = baseById[key]
                if (original != null && original == item) continue // deleted here
                merged += item
            }
            return merged
        }
    }
}
