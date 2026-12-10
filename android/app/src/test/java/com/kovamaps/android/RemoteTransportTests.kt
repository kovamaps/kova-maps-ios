package com.kovamaps.android

import com.kovamaps.android.data.AppConfig
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.remote.ClientReport
import com.kovamaps.android.data.remote.MessageCursor
import com.kovamaps.android.data.remote.RemoteConfigService
import com.kovamaps.android.data.remote.RemoteStorage
import com.kovamaps.android.data.remote.SupabaseRemoteTransport
import com.kovamaps.android.data.sync.Account
import com.kovamaps.android.data.sync.SupabaseBackend
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.IOException

/** The contract's four requests as they leave the app: URLs, headers, bodies and the documented fallbacks. */
class RemoteTransportTests {
    private data class Request(val method: String, val url: String, val headers: Map<String, String>, val body: String?, val contentType: String?)

    private class FakeHttp : HttpFetcher {
        val requests = mutableListOf<Request>()
        var answer: (Request) -> String = { "[]" }
        override suspend fun get(url: String, headers: Map<String, String>, timeoutMs: Long): String =
            Request("GET", url, headers, null, null).also { requests += it }.let(answer)
        override suspend fun post(url: String, body: String, contentType: String, headers: Map<String, String>, timeoutMs: Long): String =
            Request("POST", url, headers, body, contentType).also { requests += it }.let(answer)
    }

    /** Nobody signed in until [userId] and [token] are set. No Supabase client is built for a blank config. */
    private class FakeBackend : SupabaseBackend(AppConfig("", "")) {
        var userId: String? = null
        var token: String? = null
        override fun currentAccount(): Account? = userId?.let { Account(it, null, null, null) }
        override fun accessToken(): String? = token
    }

    private val http = FakeHttp()
    private val backend = FakeBackend()
    private val base = "https://project.supabase.co/rest/v1"
    private val transport = SupabaseRemoteTransport({ http }, { backend }, AppConfig("project.supabase.co", "anon-key"))

    private fun signIn(id: String = "user-1", token: String = "user-token") {
        backend.userId = id
        backend.token = token
    }

    private val report = ClientReport("0e1c2b3a-0000-4000-8000-000000000001", "1.4.2", "7", "Android 15", "production", listOf("maintenance", "features.sync"), utcOffsetMinutes = -300)

    @Test fun everyRequestCarriesTheAnonKeyAndTheRightBearer() = runTest {
        assertTrue(transport.isConfigured)
        transport.config()
        transport.messages(null)
        transport.report(report)
        assertEquals(listOf("GET $base/app_config?select=key,value", "GET $base/app_messages?select=id,title,body,level,url,created_at&order=created_at.asc,id.asc&limit=20", "POST $base/rpc/report_client_hour"), http.requests.map { "${it.method} ${it.url}" })
        for (request in http.requests) {
            assertEquals("anon-key", request.headers["apikey"])
            assertEquals("signed out, the anon key is the bearer too", "Bearer anon-key", request.headers["Authorization"])
            assertEquals("application/json", request.headers["Accept"])
        }
        assertEquals("application/json; charset=utf-8", http.requests.last().contentType)

        http.requests.clear()
        signIn()
        transport.config()
        transport.messages(MessageCursor.of("2026-11-09T10:00:00.123456+00:00", "0E1C2B3A-0000-4000-8000-000000000002"))
        transport.report(report)
        transport.markRead("m-1", "user-1")
        for (request in http.requests) {
            assertEquals("anon-key", request.headers["apikey"])
            assertEquals("Bearer user-token", request.headers["Authorization"])
        }
        // Later pages ask for the rows after the last one seen, in the list's own order. The
        // timestamp is quoted (it holds PostgREST's separators) and its "+" is escaped.
        val at = "%222026-11-09T10%3A00%3A00.123456%2B00%3A00%22"
        assertTrue(
            http.requests[1].url,
            http.requests[1].url.endsWith("&order=created_at.asc,id.asc&limit=20&or=(created_at.gt.$at,and(created_at.eq.$at,id.gt.%220e1c2b3a-0000-4000-8000-000000000002%22))"),
        )
        assertFalse("never a count of rows", http.requests[1].url.contains("offset"))
        // Nothing but a date and a UUID can become part of the filter.
        assertNull(MessageCursor.of("2026-11-09T10:00:00Z),id.gt.0", "0e1c2b3a-0000-4000-8000-000000000002"))
        assertNull(MessageCursor.of("2026-11-09T10:00:00Z", "x),or(id.neq.1"))
        assertNull(MessageCursor.of(null, "0e1c2b3a-0000-4000-8000-000000000002"))

        assertFalse("no Supabase keys, no requests", SupabaseRemoteTransport({ http }, { backend }, AppConfig("", "")).isConfigured)
        assertFalse(SupabaseRemoteTransport({ http }, { backend }, AppConfig("project.supabase.co", " ")).isConfigured)
    }

    @Test fun aRejectedSessionIsRetriedOnceWithTheAnonKey() = runTest {
        signIn()
        http.answer = { if (it.headers["Authorization"] == "Bearer user-token") throw HttpException(401, """{"message":"JWT expired"}""") else "[1]" }
        assertEquals("[1]", transport.config())
        assertEquals(listOf("Bearer user-token", "Bearer anon-key"), http.requests.map { it.headers["Authorization"] })

        // The messages that came back were asked for as nobody, and say so.
        http.requests.clear()
        val reply = transport.messages(null)
        assertEquals("[1]", reply.body)
        assertNull(reply.accountId)
        assertEquals(2, http.requests.size)
        // Without the fallback they belong to the account that asked.
        http.answer = { "[2]" }
        assertEquals("user-1", transport.messages(null).accountId)

        // Once only: a 401 for the anon key too is the answer.
        http.requests.clear()
        http.answer = { throw HttpException(401, "") }
        try { transport.config(); fail("expected the 401") } catch (e: HttpException) { assertEquals(401, e.code) }
        assertEquals(2, http.requests.size)

        // Anything other than 401 is not retried, and neither is a 401 when nobody is signed in.
        for (code in listOf(400, 403, 500)) {
            http.requests.clear()
            http.answer = { throw HttpException(code, "") }
            try { transport.config(); fail("expected $code") } catch (e: HttpException) { assertEquals(code, e.code) }
            assertEquals(1, http.requests.size)
        }
        http.requests.clear()
        http.answer = { throw IOException("offline") }
        try { transport.config(); fail("expected the failure") } catch (e: IOException) { assertEquals("offline", e.message) }
        assertEquals(1, http.requests.size)
        backend.userId = null
        backend.token = null
        http.requests.clear()
        http.answer = { throw HttpException(401, "") }
        try { transport.config(); fail("expected the 401") } catch (e: HttpException) { assertEquals(401, e.code) }
        assertEquals(1, http.requests.size)
    }

    private class MemoryStorage : RemoteStorage {
        val values = mutableMapOf<String, String>()
        override fun get(key: String): String? = values[key]
        override fun put(key: String, value: String?) { if (value == null) values.remove(key) else values[key] = value }
    }

    private fun kotlinx.coroutines.test.TestScope.service() =
        RemoteConfigService(transport, MemoryStorage(), this, appVersion = "1.0.0", build = "7", osVersion = "Android 15", channel = "test", elapsedMillis = { 0L })

    private fun rowId(n: Int) = "0e1c2b3a-0000-4000-9000-${n.toString().padStart(12, '0')}"
    private fun at(n: Int) = java.time.Instant.parse("2026-11-01T00:00:00Z").plusSeconds(n * 60L).toString()
    /** A row the app cannot show (no title) that still has its place in the server's order. */
    private fun unusable(n: Int) = """{"id":"${rowId(n)}","body":"y","created_at":"${at(n)}"}"""
    private fun message(n: Int) = """{"id":"${rowId(n)}","title":"M$n","body":"b","created_at":"${at(n)}"}"""
    private fun rows(range: IntRange) = range.joinToString(",", "[", "]") { unusable(it) }
    private val messageRequests get() = http.requests.filter { "/app_messages?" in it.url }

    @Test fun theMessagesReplySaysHowManyRequestsItTook() = runTest {
        signIn()
        assertEquals(1, transport.messages(null).attempts)
        http.answer = { if (it.headers["Authorization"] == "Bearer user-token") throw HttpException(401, "") else "[]" }
        http.requests.clear()
        assertEquals(2, transport.messages(null).attempts)
        assertEquals(2, http.requests.size)

        // With one request left there is no second attempt: the rejection is the answer.
        http.requests.clear()
        try { transport.messages(null, maxAttempts = 1); fail("expected the 401") } catch (e: HttpException) { assertEquals(401, e.code) }
        assertEquals(1, http.requests.size)
    }

    @Test fun aWalkWhoseEveryPageIsRetriedAsAnonSendsNoMoreThanTheBudget() = runTest {
        signIn()
        // The session is rejected every time. The anon key gets a long run of rows the app
        // cannot show, each page following the last, so the walk has no reason to stop early.
        var page = 0
        http.answer = { request ->
            when {
                "/app_messages?" !in request.url -> "[]"
                request.headers["Authorization"] == "Bearer user-token" -> throw HttpException(401, "")
                else -> rows(page * 20 + 1..page * 20 + 20).also { page++ }
            }
        }
        val service = service()
        service.refresh()
        testScheduler.advanceUntilIdle()
        val budget = RemoteConfigService.MAX_PAGES_PER_FETCH
        assertEquals("every HTTP request counts, the anon retries included", budget, messageRequests.size)
        assertEquals(budget / 2, messageRequests.count { it.headers["Authorization"] == "Bearer anon-key" })
        // Each anon page was asked for after the last row of the one before.
        assertTrue(messageRequests.last().url, messageRequests.last().url.contains("id.gt.%22${rowId((budget / 2 - 1) * 20)}%22"))
    }

    @Test fun aServerThatIgnoresTheCursorIsNotPublishedFrom() = runTest {
        // Whatever is asked after, the same oldest rows come back, an unread message among them.
        http.answer = { request ->
            when {
                "/app_messages?" !in request.url -> "[]"
                "&or=" !in request.url -> rows(1..20)
                else -> "[" + (1..19).joinToString(",") { unusable(it) } + "," + message(20) + "]"
            }
        }
        val service = service()
        service.refresh()
        testScheduler.advanceUntilIdle()
        assertEquals("the walk stops at the page that did not move on", 2, messageRequests.size)
        assertTrue(service.state.value.pendingMessages.isEmpty())

        // The same server with a page that does follow the cursor is shown.
        http.answer = { request ->
            when {
                "/app_messages?" !in request.url -> "[]"
                "&or=" !in request.url -> rows(1..20)
                else -> "[${message(21)}]"
            }
        }
        service.refresh(force = true)
        testScheduler.advanceUntilIdle()
        assertEquals(listOf("M21"), service.state.value.pendingMessages.map { it.title })
    }

    private fun fields(request: Request) = Json.parseToJsonElement(request.body!!).jsonObject
    private fun fresh() = SupabaseRemoteTransport({ http }, { backend }, AppConfig("project.supabase.co", "anon-key"))
    private val missing = """{"code":"PGRST202","details":null,"hint":null,"message":"Could not find the function public.report_client_hour"}"""

    @Test fun theCheckInSendsTheHourlyCallWithTheOffset() = runTest {
        transport.report(report)
        val sent = http.requests.single()
        assertEquals("$base/rpc/report_client_hour", sent.url)
        val full = fields(sent)
        assertEquals(setOf("install_id", "platform", "app_version", "build", "os_version", "channel", "config_keys", "utc_offset_minutes"), full.keys)
        assertEquals("android", full["platform"]!!.jsonPrimitive.content)
        assertEquals("1.4.2", full["app_version"]!!.jsonPrimitive.content)
        assertEquals("production", full["channel"]!!.jsonPrimitive.content)
        assertEquals(listOf("maintenance", "features.sync"), full["config_keys"]!!.jsonArray.map { it.jsonPrimitive.content })
        assertEquals("a number, minutes east of UTC", "-300", full["utc_offset_minutes"]!!.toString())

        // The optional fields are left out, not sent as null.
        http.requests.clear()
        transport.report(report.copy(build = null, osVersion = null, utcOffsetMinutes = 330))
        val short = fields(http.requests.single())
        assertEquals(setOf("install_id", "platform", "app_version", "channel", "config_keys", "utc_offset_minutes"), short.keys)
        assertEquals("330", short["utc_offset_minutes"]!!.toString())

        // Any refusal of the hourly call is Tower's answer: no second attempt, and the next
        // check-in asks for it again. A 404 that is not "no such function" included.
        for ((code, body) in listOf(400 to "Unknown platform", 500 to "", 404 to """{"code":"PGRST205"}""", 404 to "")) {
            http.requests.clear()
            http.answer = { throw HttpException(code, body) }
            try { transport.report(report); fail("expected the $code") } catch (e: HttpException) { assertEquals(code, e.code) }
            assertEquals(listOf("$base/rpc/report_client_hour"), http.requests.map { it.url })
        }
    }

    @Test fun aTowerWithoutTheHourlyCallGetsTheOldOneForTheRestOfTheProcess() = runTest {
        http.answer = { if (it.url.endsWith("/report_client_hour")) throw HttpException(404, missing) else "" }
        transport.report(report)
        assertEquals(listOf("$base/rpc/report_client_hour", "$base/rpc/report_client"), http.requests.map { it.url })
        val old = fields(http.requests[1])
        assertEquals("the same body without the offset", setOf("install_id", "platform", "app_version", "build", "os_version", "channel", "config_keys"), old.keys)
        assertEquals(report.installId, old["install_id"]!!.jsonPrimitive.content)

        // From now on straight to report_client, even once the server would answer.
        http.requests.clear()
        http.answer = { "" }
        transport.report(report)
        transport.report(report)
        assertEquals(listOf("$base/rpc/report_client", "$base/rpc/report_client"), http.requests.map { it.url })

        // A Tower that only knows the five documented arguments answers 404 to the longer call:
        // the old fallback still follows.
        val older = fresh()
        http.requests.clear()
        http.answer = {
            when {
                it.url.endsWith("/report_client_hour") -> throw HttpException(404, missing)
                "config_keys" in it.body!! -> throw HttpException(404, """{"code":"PGRST202"}""")
                else -> ""
            }
        }
        older.report(report)
        assertEquals(listOf("$base/rpc/report_client_hour", "$base/rpc/report_client", "$base/rpc/report_client"), http.requests.map { it.url })
        val documented = fields(http.requests[2])
        assertEquals(setOf("install_id", "platform", "app_version", "build", "os_version"), documented.keys)
        assertEquals("7", documented["build"]!!.jsonPrimitive.content)
        assertEquals("Android 15", documented["os_version"]!!.jsonPrimitive.content)

        // Any other refusal of report_client is the answer.
        http.requests.clear()
        http.answer = { throw HttpException(400, "Unknown platform") }
        try { older.report(report); fail("expected the 400") } catch (e: HttpException) { assertEquals(400, e.code) }
        assertEquals(listOf("$base/rpc/report_client"), http.requests.map { it.url })
    }

    @Test fun anExpiredSessionRetriesTheHourlyCallAsAnon() = runTest {
        signIn()
        http.answer = { if (it.headers["Authorization"] == "Bearer user-token") throw HttpException(401, "") else "" }
        transport.report(report)
        assertEquals(listOf("$base/rpc/report_client_hour", "$base/rpc/report_client_hour"), http.requests.map { it.url })
        assertEquals(listOf("Bearer user-token", "Bearer anon-key"), http.requests.map { it.headers["Authorization"] })
    }

    @Test fun aReadIsPostedForTheSignedInAccountAndADuplicateCountsAsDone() = runTest {
        // Signed out there is nobody to record it for.
        transport.markRead("m-1", "user-1")
        assertTrue(http.requests.isEmpty())

        signIn()
        transport.markRead("m-1", "user-1")
        val request = http.requests.single()
        assertEquals("POST $base/app_message_reads", "${request.method} ${request.url}")
        assertEquals("return=minimal", request.headers["Prefer"])
        assertEquals("Bearer user-token", request.headers["Authorization"])
        assertEquals("anon-key", request.headers["apikey"])
        val body = Json.parseToJsonElement(request.body!!).jsonObject
        assertEquals(setOf("message_id", "user_id"), body.keys)
        assertEquals("m-1", body["message_id"]!!.jsonPrimitive.content)
        assertEquals("user-1", body["user_id"]!!.jsonPrimitive.content)

        // Already recorded, said either way, is success.
        http.answer = { throw HttpException(409, "") }
        transport.markRead("m-1", "user-1")
        http.answer = { throw HttpException(400, """{"code":"23505","message":"duplicate key value violates unique constraint"}""") }
        transport.markRead("m-1", "user-1")
        // Anything else is a failure the caller hears of.
        http.answer = { throw HttpException(403, """{"code":"42501"}""") }
        try { transport.markRead("m-1", "user-1"); fail("expected the 403") } catch (e: HttpException) { assertEquals(403, e.code) }

        // A message fetched for someone else is never recorded under this account's name.
        http.requests.clear()
        transport.markRead("m-2", "someone-else")
        assertTrue(http.requests.isEmpty())
    }
}
