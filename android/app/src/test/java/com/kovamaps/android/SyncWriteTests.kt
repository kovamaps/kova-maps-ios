package com.kovamaps.android

import com.kovamaps.android.data.AppConfig
import com.kovamaps.android.data.sync.SupabaseBackend
import com.kovamaps.android.data.sync.SyncSnapshot
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.HttpRequestData
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The synced-places write as it goes over the wire: never over a version it was not merged against. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class SyncWriteTests {
    private val pulledAt = "2026-12-06T12:00:00.123456+00:00"

    private class Server(private val answer: (HttpRequestData) -> Pair<HttpStatusCode, String>) {
        val requests = java.util.concurrent.CopyOnWriteArrayList<HttpRequestData>()
        val engine = MockEngine { request ->
            requests += request
            val (status, body) = answer(request)
            respond(body, status, headersOf(HttpHeaders.ContentType, "application/json"))
        }
    }

    private fun backend(server: Server) =
        SupabaseBackend(AppConfig("https://project.supabase.co", "sb_publishable_test"), httpEngine = server.engine)

    private val snapshot = SyncSnapshot(emptyList(), emptyList(), "2026-12-06T12:05:00.000Z")
    /** What a pull of a row at version 7 returns. */
    private val pulled = SyncSnapshot(emptyList(), emptyList(), pulledAt, version = 7)
    private val none = SyncSnapshot.empty

    @Test fun thePullNamesTheVersionItSaw() = runTest {
        val server = Server { HttpStatusCode.OK to """[{"user_id":"u1","favorites":[],"recents":[],"updated_at":"$pulledAt","version":7}]""" }
        val got = backend(server).pull("u1")
        assertEquals(7L, got.version)
        assertTrue("version is asked for", server.requests.single().url.parameters["select"]!!.contains("version"))
        val empty = Server { HttpStatusCode.OK to "[]" }
        val nothing = backend(empty).pull("u1")
        assertEquals("no row: nothing to replace", null, nothing.version)
    }

    @Test fun anUpdateIsMadeOnlyOverThePulledVersion() = runTest {
        val server = Server { HttpStatusCode.OK to """[{"user_id":"u1"}]""" }
        backend(server).push(snapshot, "u1", pulled)
        val request = server.requests.single()
        assertEquals(HttpMethod.Patch, request.method)
        assertEquals("eq.u1", request.url.parameters["user_id"])
        assertEquals("eq.7", request.url.parameters["version"])
        assertEquals("not by time", null, request.url.parameters["updated_at"])
        val body = (request.body as io.ktor.http.content.OutgoingContent.ByteArrayContent).bytes().decodeToString()
        assertTrue("the version is the database's to issue: $body", !body.contains("version"))
    }

    @Test fun anUpdateThatFindsAnotherVersionIsAConflict() = runTest {
        // Another device wrote since the pull: the filter matches no row.
        val server = Server { HttpStatusCode.OK to "[]" }
        try {
            backend(server).push(snapshot, "u1", pulled)
            fail("nothing was written; that is a conflict")
        } catch (_: SupabaseBackend.SyncConflict) {
        }
    }

    @Test fun aFirstCopyIsOnlyInsertedAndLosingTheRaceIsAConflict() = runTest {
        val server = Server {
            HttpStatusCode.Conflict to """{"code":"23505","message":"duplicate key value violates unique constraint \"sync_snapshots_pkey\"","details":null,"hint":null}"""
        }
        try {
            backend(server).push(snapshot, "u1", none)
            fail("another device's first copy is there now")
        } catch (_: SupabaseBackend.SyncConflict) {
        }
        val request = server.requests.single()
        assertEquals(HttpMethod.Post, request.method)
        assertTrue("an insert, not an upsert: ${request.headers["Prefer"]}", request.headers["Prefer"]?.contains("merge-duplicates") != true)
        assertEquals(null, request.url.parameters["on_conflict"])
        val body = (request.body as io.ktor.http.content.OutgoingContent.ByteArrayContent).bytes().decodeToString()
        assertTrue("no version sent on insert: $body", !body.contains("version"))
    }

    @Test fun theTriggersRefusalsAreMapped() = runTest {
        val stale = Server { HttpStatusCode.InternalServerError to """{"code":"40001","message":"serialization failure"}""" }
        try { backend(stale).push(snapshot, "u1", pulled); fail() } catch (_: SupabaseBackend.SyncConflict) {}
        val fast = Server { HttpStatusCode.BadRequest to """{"code":"23514","message":"check failed","details":"server_time=2026-12-06T12:02:00.000Z"}""" }
        try { backend(fast).push(snapshot, "u1", pulled); fail() } catch (e: SupabaseBackend.ClockAhead) {
            assertEquals("2026-12-06T12:02:00.000Z", e.serverTime)
        }
    }
    @Test fun aCheckViolationWithoutServerTimeIsNotClockSkew() = runTest {
        val server = Server {
            HttpStatusCode.BadRequest to """{"code":"23514","message":"snapshot size check failed","details":null}"""
        }
        try { backend(server).push(snapshot, "u1", pulled); fail() } catch (_: SupabaseBackend.SnapshotRejected) {}
        assertEquals(1, server.requests.size)
    }

}
