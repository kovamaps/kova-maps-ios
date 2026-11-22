package com.kovamaps.android.data.cache

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File
import java.security.MessageDigest

/**
 * A small on-disk cache with two ages: an entry is *fresh* for [ttlMs] and *kept* for
 * [retentionMs]. Past its TTL an entry reads as a miss unless the caller asks for stale values,
 * which is what lets a dead zone fall back to an old answer instead of none.
 *
 * One file per key, so a write never rewrites the rest of the cache.
 */
class DiskCache<T>(
    private val directory: File,
    private val serializer: KSerializer<T>,
    private val ttlMs: Long,
    private val retentionMs: Long = ttlMs,
    private val now: () -> Long = System::currentTimeMillis,
    private val io: CoroutineDispatcher = Dispatchers.IO,
) {
    data class Hit<T>(val value: T, val isFresh: Boolean)

    @Serializable
    private data class Entry<V>(val storedAt: Long, val value: V)

    private val json = Json { ignoreUnknownKeys = true }
    private val entrySerializer = Entry.serializer(serializer)

    /** The stored value and whether it is still fresh, or null when there is none worth keeping. */
    suspend fun cached(key: String): Hit<T>? = withContext(io) {
        val file = file(key)
        val entry = runCatching { json.decodeFromString(entrySerializer, file.readText()) }.getOrNull() ?: return@withContext null
        val age = now() - entry.storedAt
        // A stamp from the future (the clock was wrong when it was written) is not trusted.
        if (age < 0 || age > maxOf(ttlMs, retentionMs)) {
            file.delete()
            return@withContext null
        }
        Hit(entry.value, age <= ttlMs)
    }

    suspend fun value(key: String, allowingStale: Boolean = false): T? =
        cached(key)?.takeIf { it.isFresh || allowingStale }?.value

    suspend fun store(value: T, key: String) = withContext(io) {
        runCatching {
            directory.mkdirs()
            val target = file(key)
            // Written beside the target and renamed, so a kill mid-write leaves the old entry.
            val temp = File(directory, target.name + ".tmp")
            temp.writeText(json.encodeToString(entrySerializer, Entry(now(), value)))
            if (!temp.renameTo(target)) { target.delete(); temp.renameTo(target) }
        }
        Unit
    }

    private fun file(key: String): File {
        val digest = MessageDigest.getInstance("SHA-1").digest(key.toByteArray())
        return File(directory, digest.joinToString("") { "%02x".format(it) } + ".json")
    }
}
