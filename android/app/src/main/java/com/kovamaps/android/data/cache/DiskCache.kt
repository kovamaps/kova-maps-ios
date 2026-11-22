package com.kovamaps.android.data.cache

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * A small on-disk cache with two ages: an entry is *fresh* for [ttlMs] and *kept* for
 * [retentionMs]. Past its TTL an entry reads as a miss unless the caller asks for stale values,
 * which is what lets a dead zone fall back to an old answer instead of none.
 *
 * One file per key, so a write never rewrites the rest of the cache. Several instances may point
 * at one directory (the phone's trip and the car's): every read, write and delete in a directory
 * takes that directory's lock, and a write lands by an atomic rename from its own temp file.
 */
class DiskCache<T>(
    private val directory: File,
    private val serializer: KSerializer<T>,
    private val ttlMs: Long,
    private val retentionMs: Long = ttlMs,
    private val now: () -> Long = System::currentTimeMillis,
    private val io: CoroutineDispatcher = Dispatchers.IO,
) {
    data class Hit<T>(
        val value: T,
        val isFresh: Boolean,
        /** When the entry was written, by the cache's clock. */
        val storedAt: Long = 0,
        /** This very write's own name: two writes in the same millisecond still differ. Empty for an entry from before ids. */
        val id: String = "",
    )

    /**
     * A writer's right to commit, for a write that may be overtaken while it is on its way to
     * the disk. [void] and the commit exclude each other: once [void] has returned, no write
     * made under this claim lands.
     *
     * A write that did land leaves its id in [committedId], set under the same lock as the
     * rename. The writer's coroutine can be cancelled while the write is on its way back, and
     * then never sees what `store` returned: this is how its cleanup still knows which entry
     * to take back.
     */
    class Claim {
        @Volatile var held = true
            private set

        /** The id of the entry written under this claim, once one has landed. */
        @Volatile var committedId: String? = null
            internal set

        fun void() = synchronized(this) { held = false }
    }

    @Serializable
    private data class Entry<V>(val storedAt: Long, val value: V, val id: String = "")

    private val json = Json { ignoreUnknownKeys = true }
    private val entrySerializer = Entry.serializer(serializer)
    private val lock: Any = locks.getOrPut(directory.absoluteFile.normalize().path) { Any() }
    private var prunedAt = Long.MIN_VALUE / 4

    /** The stored value and whether it is still fresh, or null when there is none worth keeping. */
    suspend fun cached(key: String): Hit<T>? = withContext(io) {
        synchronized(lock) {
            pruneOnce()
            val file = file(key)
            val entry = runCatching { json.decodeFromString(entrySerializer, file.readText()) }.getOrNull() ?: return@synchronized null
            val age = now() - entry.storedAt
            // A stamp from the future (the clock was wrong when it was written) is not trusted.
            if (age < 0 || age > maxOf(ttlMs, retentionMs)) {
                file.delete()
                return@synchronized null
            }
            Hit(entry.value, age <= ttlMs, entry.storedAt, entry.id)
        }
    }

    suspend fun value(key: String, allowingStale: Boolean = false): T? =
        cached(key)?.takeIf { it.isFresh || allowingStale }?.value

    /**
     * Writes [value] under [key] and returns the new entry's id, or null when nothing was
     * written. With a [claim], the entry lands only if the claim is still held at the moment of
     * the rename: a writer whose answer was overtaken while this was on its way to the disk
     * leaves what is there alone.
     */
    suspend fun store(value: T, key: String, claim: Claim? = null): String? = withContext(io) {
        val id = UUID.randomUUID().toString()
        val text = json.encodeToString(entrySerializer, Entry(now(), value, id))
        synchronized(lock) {
            runCatching {
                directory.mkdirs()
                // Written to a temp file of its own and renamed over the target in one step, so
                // a kill mid-write, or another writer, never leaves half an entry.
                val temp = File(directory, UUID.randomUUID().toString() + ".tmp")
                temp.writeText(text)
                try {
                    fun commit() { Files.move(temp.toPath(), file(key).toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE) }
                    if (claim == null) {
                        commit(); id
                    } else synchronized(claim) {
                        if (claim.held) { commit(); claim.committedId = id; id } else { temp.delete(); null }
                    }
                } catch (e: Exception) {
                    temp.delete()
                    throw e
                }
            }.getOrNull()
        }
    }

    /**
     * Forgets [key], so not even a stale read brings it back. With [onlyIfId], only the entry
     * that was read (or written) under that id: one another user of the folder has written
     * since is left alone, even if it was written in the same millisecond.
     */
    suspend fun remove(key: String, onlyIfId: String? = null) = withContext(io) {
        synchronized(lock) {
            val file = file(key)
            if (onlyIfId != null) {
                val current = runCatching { json.decodeFromString(entrySerializer, file.readText()) }.getOrNull()
                if (current != null && current.id != onlyIfId) return@synchronized
            }
            file.delete()
        }
        Unit
    }

    /**
     * About once an hour: files past retention, and temp files a killed write left behind, go.
     * Entries for places never revisited would otherwise stay on disk for good.
     */
    private fun pruneOnce() {
        // At most hourly, by a clock that cannot be set back.
        val uptime = System.nanoTime() / 1_000_000
        if (uptime - prunedAt < 3_600_000) return
        prunedAt = uptime
        val cutoff = now() - maxOf(ttlMs, retentionMs)
        directory.listFiles()?.forEach { file ->
            val abandonedTemp = file.name.endsWith(".tmp") && file.lastModified() < now() - 3_600_000
            if (file.name.endsWith(".json") && file.lastModified() < cutoff || abandonedTemp) file.delete()
        }
    }

    private fun file(key: String): File {
        val digest = MessageDigest.getInstance("SHA-1").digest(key.toByteArray())
        return File(directory, digest.joinToString("") { "%02x".format(it) } + ".json")
    }

    private companion object {
        /** One lock per cache directory, shared by every instance in the process. */
        val locks = ConcurrentHashMap<String, Any>()
    }
}
