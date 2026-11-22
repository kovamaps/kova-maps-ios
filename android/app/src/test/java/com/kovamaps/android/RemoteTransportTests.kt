package com.kovamaps.android

import com.kovamaps.android.data.AppConfig
import com.kovamaps.android.data.net.HttpException
import com.kovamaps.android.data.net.HttpFetcher
import com.kovamaps.android.data.remote.ClientReport
import com.kovamaps.android.data.remote.MessageCursor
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
    private class FakeBackend : SupabaseBackend(AppConfig("", "", "", "")) {
        var userId: String? = null
        var token: String? = null
        override fun currentAccount(): Account? = userId?.let { Account(it, null, null, null) }
        override fun accessToken(): String? = token
    }

    private val http = FakeHttp()
    private val backend = FakeBackend()
    private val base = "https://project.supabase.co/rest/v1"
    private val transport = SupabaseRemoteTransport({ http }, { backend }, AppConfig("", "", "project.supabase.co", "anon-key"))

    private fun signIn(id: String = "user-1", token: String = "user-token") {
        backend.userId = id
        backend.token = token
    }

    private val report = ClientReport("0e1c2b3a-0000-4000-8000-000000000001", "1.4.2", "7", "Android 15", "production", listOf("maintenance", "features.sync"))

    @Test fun everyRequestCarriesTheAnonKeyAndTheRightBearer() = runTest {
        assertTrue(transport.isConfigured)
        transport.config()
        transport.messages(null)
        transport.report(report)
        assertEquals(listOf("GET $base/app_config?select=key,value", "GET $base/app_messages?select=id,title,body,level,url,created_at&order=created_at.asc,id.asc&limit=20", "POST $base/rpc/report_client"), http.requests.map { "${it.method} ${it.url}" })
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

        assertFalse("no Supabase keys, no requests", SupabaseRemoteTransport({ http }, { backend }, AppConfig("", "", "", "")).isConfigured)
        assertFalse(SupabaseRemoteTransport({ http }, { backend }, AppConfig("", "", "project.supabase.co", " ")).isConfigured)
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

    @Test fun theCheckInFallsBackToTheDocumentedFieldsOnA404() = runTest {
        fun fields(request: Request) = Json.parseToJsonElement(request.body!!).jsonObject
        transport.report(report)
        val full = fields(http.requests.single())
        assertEquals(setOf("install_id", "platform", "app_version", "build", "os_version", "channel", "config_keys"), full.keys)
        assertEquals("android", full["platform"]!!.jsonPrimitive.content)
        assertEquals("1.4.2", full["app_version"]!!.jsonPrimitive.content)
        assertEquals("production", full["channel"]!!.jsonPrimitive.content)
        assertEquals(listOf("maintenance", "features.sync"), full["config_keys"]!!.jsonArray.map { it.jsonPrimitive.content })

        // A Tower that only knows the five documented arguments answers 404 to the longer call.
        http.requests.clear()
        http.answer = { if ("config_keys" in it.body!!) throw HttpException(404, """{"code":"PGRST202"}""") else "" }
        transport.report(report)
        assertEquals(2, http.requests.size)
        val documented = fields(http.requests[1])
        assertEquals(setOf("install_id", "platform", "app_version", "build", "os_version"), documented.keys)
        assertEquals(report.installId, documented["install_id"]!!.jsonPrimitive.content)
        assertEquals("7", documented["build"]!!.jsonPrimitive.content)
        assertEquals("Android 15", documented["os_version"]!!.jsonPrimitive.content)

        // The optional fields are left out, not sent as null.
        http.requests.clear()
        http.answer = { "" }
        transport.report(report.copy(build = null, osVersion = null))
        assertEquals(setOf("install_id", "platform", "app_version", "channel", "config_keys"), fields(http.requests.single()).keys)

        // Any other refusal is Tower's answer: no second attempt.
        http.requests.clear()
        http.answer = { throw HttpException(400, "Unknown platform") }
        try { transport.report(report); fail("expected the 400") } catch (e: HttpException) { assertEquals(400, e.code) }
        assertEquals(1, http.requests.size)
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
