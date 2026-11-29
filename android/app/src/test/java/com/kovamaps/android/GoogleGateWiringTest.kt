package com.kovamaps.android

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.kovamaps.android.data.AppGraph
import com.kovamaps.android.data.net.GoogleCallGate
import com.kovamaps.android.data.net.GoogleCallRefused
import okhttp3.Request
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The app's real graph and HTTP client, not a stand-in: in a test run (and a debug build, and on
 * an emulator) no Google Places request, and no request to Kova's photo cache, leaves the phone.
 * Every request here is refused before any connection is made.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class GoogleGateWiringTest {
    private val graph = AppGraph(ApplicationProvider.getApplicationContext<Context>())

    /**
     * Every request goes through a local server as its proxy, so a broken gate could reach only
     * that server, never Google (an https address becomes a CONNECT the server would see).
     */
    @Test fun theAppsOwnClientRefusesGoogleInATestRun() {
        assertEquals(GoogleCallGate.Answer.OFF_IN_THIS_BUILD, graph.googleGate.check(GoogleCallGate.Kind.DATA))
        val server = okhttp3.mockwebserver.MockWebServer()
        // An empty queue answers at once rather than waiting: a broken gate fails, never hangs.
        server.dispatcher = okhttp3.mockwebserver.QueueDispatcher().apply { setFailFast(true) }
        server.start()
        try {
            val client = graph.http.client.newBuilder().proxy(server.toProxyAddress()).build()
            for (url in listOf(
                "https://places.googleapis.com/v1/places:searchNearby",
                "https://places.googleapis.com/v1/places:autocomplete",
                "https://places.googleapis.com/v1/places/ChIJ1",
                "https://places.googleapis.com/v1/places/ChIJ1/photos/AbC/media?maxWidthPx=400&key=k",
            )) {
                val e = assertThrows(url, GoogleCallRefused::class.java) { client.newCall(Request.Builder().url(url).build()).execute() }
                assertEquals(url, GoogleCallGate.Answer.OFF_IN_THIS_BUILD, e.answer)
            }
            // Kova's photo cache, off by default: it goes to Google's own photo instead, refused the
            // same way, or (in a checkout with no Maps key) has nothing to ask at all.
            assertThrows(java.io.IOException::class.java) {
                client.newCall(Request.Builder().url("https://abc.supabase.co/functions/v1/google/places/photo-cached?place=ChIJ1&w=400&kova_photo=places/ChIJ1/photos/AbC").build()).execute()
            }
            assertEquals("nothing left the machine", 0, server.requestCount)
        } finally {
            server.shutdown()
        }
        // Nothing was counted against the phone's budgets.
        assertEquals(0, graph.googleGate.usedToday + graph.googleGate.dataUsedToday + graph.googleGate.autocompleteUsedToday)
    }

    /**
     * A redirect to Google from somewhere else never reaches the application-level gate; the
     * network guard catches it. A local server stands in as the HTTP proxy, so the redirect's
     * "Google" request has nowhere real to go: it either reaches this server or nothing.
     */
    @Test fun aRedirectToGoogleIsRefusedToo() {
        val server = okhttp3.mockwebserver.MockWebServer()
        server.enqueue(okhttp3.mockwebserver.MockResponse().setResponseCode(302)
            .setHeader("Location", "http://places.googleapis.com/v1/places/ChIJ1/photos/AbC/media?maxWidthPx=400"))
        server.enqueue(okhttp3.mockwebserver.MockResponse().setBody("should never be asked for"))
        server.start()
        try {
            val client = graph.http.client.newBuilder().proxy(server.toProxyAddress()).build()
            val e = assertThrows(GoogleCallRefused::class.java) {
                client.newCall(Request.Builder().url("http://images.kova.test/photo.jpg").build()).execute()
            }
            assertEquals(GoogleCallGate.Answer.OFF_IN_THIS_BUILD, e.answer)
            assertEquals(1, server.requestCount)
        } finally {
            server.shutdown()
        }
    }

    @Test fun firebaseTestLabIsToldApart() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        assertFalse(GoogleCallGate.Environment.isTestLab(context))
        android.provider.Settings.System.putString(context.contentResolver, "firebase.test.lab", "true")
        assertTrue(GoogleCallGate.Environment.isTestLab(context))
    }

    @Test fun thisProcessIsSeenAsATestRun() {
        assertTrue(GoogleCallGate.Environment.current(ApplicationProvider.getApplicationContext(), isDebugBuild = false, forceEnabled = true).blocks)
    }
}
