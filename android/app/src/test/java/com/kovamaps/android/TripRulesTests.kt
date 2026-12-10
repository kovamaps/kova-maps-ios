package com.kovamaps.android

import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.async
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CompletableDeferred
import com.kovamaps.android.data.navigation.TripResume
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.RouteLeg
import com.kovamaps.android.data.model.RouteStep
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.navigation.NavigationEngine
import com.kovamaps.android.data.navigation.SavedTrip
import com.kovamaps.android.data.navigation.TripLedger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** Who may act on the running trip, which fixes may say the car is somewhere, and the release script's checks. */
class TripRulesTests {
    @get:Rule val folder = TemporaryFolder()

    // MARK: Resuming a saved trip

    @Test fun aResumeIsDroppedOnceAnyTripHasStartedOrEnded() {
        val trips = TripLedger()
        // The app opens with a saved trip and waits for a location and a route.
        val resume = trips.trip
        assertTrue(trips.isCurrent(resume))
        // The driver starts another trip meanwhile: the resume must not replace it.
        trips.tripChanged()
        assertFalse(trips.isCurrent(resume))
        // Nor if that trip has already ended again: ending it was the driver's last word.
        trips.tripChanged()
        assertFalse(trips.isCurrent(resume))
        // A resume asked now is its own request.
        assertTrue(trips.isCurrent(trips.trip))
    }

    @Test fun aSavedTripIsOnlyResumedWithinThreeHours() {
        val now = 1_700_000_000_000L
        assertTrue(SavedTrip.isResumable(now - 60_000, now))
        assertFalse(SavedTrip.isResumable(now - 3 * 3_600_000L - 1, now))
        assertFalse(SavedTrip.isResumable(now + 60_000, now)) // stamped in the future
        assertFalse(SavedTrip.isResumable(0L, now)) // none saved
    }

    // MARK: The reroute slot

    @Test fun anOlderFailedRerouteDoesNotClearANewerOnesSlot() {
        val trips = TripLedger()
        trips.tripChanged()
        // A reroute is asked for, fails, and waits ten seconds before letting go.
        val older = trips.beginReroute()
        assertTrue(trips.rerouting)
        // Meanwhile a stop is added (its route is installed, which frees the slot) and the car leaves that route too.
        trips.routeInstalled()
        assertFalse(trips.rerouting)
        val newer = trips.beginReroute()
        // The older request's wait is over: the slot is not its to clear.
        assertFalse(trips.release(older))
        assertTrue(trips.rerouting)
        assertFalse(trips.holds(older))
        assertFalse(trips.mayInstall(older))
        // The newer one still installs its route, and clears its own slot.
        assertTrue(trips.mayInstall(newer))
        assertTrue(trips.release(newer))
        assertFalse(trips.rerouting)
        assertFalse(trips.release(newer)) // once
    }

    @Test fun aRerouteWorkedOutBeforeAStopWasReachedIsNotInstalledButFreesItsSlot() {
        val trips = TripLedger()
        trips.tripChanged()
        val request = trips.beginReroute()
        trips.stopsChanged() // the stop this route was asked through has been reached
        assertTrue(trips.holds(request))
        assertFalse(trips.mayInstall(request))
        assertTrue(trips.release(request))
    }

    @Test fun aRerouteForATripThatEndedActsOnNothing() {
        val trips = TripLedger()
        trips.tripChanged()
        val request = trips.beginReroute()
        trips.tripChanged() // ended
        trips.tripChanged() // another started
        assertFalse(trips.rerouting) // the new trip starts with a free slot
        assertFalse(trips.isCurrent(request.trip))
        assertFalse(trips.holds(request))
        assertFalse(trips.mayInstall(request))
        val fresh = trips.beginReroute()
        assertFalse(trips.release(request)) // and cannot clear the new trip's request
        assertTrue(trips.holds(fresh))
    }

    // MARK: Fixes that may say the car is somewhere

    // Due east, a point every 17 m or so, with two stops next to each other and one further on.
    private val points = (0..40).map { LatLng(40.0, -74.0 + it * 0.0002) }
    private fun route(stops: List<Int> = emptyList()): Route {
        fun step(text: String, start: Int) = RouteStep(text, null, 340, 60, points, TravelMode.DRIVE, start)
        val legs = (stops + 40).map { RouteLeg(60, 340, it) }
        return Route("r", TravelMode.DRIVE, points, 120, 120, 680, "Main St", listOf(step("Head east", 0), step("Turn left", 20)), emptyList(), legs)
    }

    @Test fun onlyAFreshFixWithAKnownErrorRadiusSaysTheCarHasArrived() {
        val end = points.last()
        // The provider's cached fix from a minute ago, however sharp.
        assertFalse(NavigationEngine(route()).update(end, null, accuracyMeters = 5.0, fixAgeMs = 60_000).arrived)
        assertFalse(NavigationEngine(route()).update(end, null, accuracyMeters = 5.0, fixAgeMs = 10_000).arrived)
        // Stamped well into the future, or with no time at all.
        assertFalse(NavigationEngine(route()).update(end, null, accuracyMeters = 5.0, fixAgeMs = -6_000).arrived)
        assertFalse(NavigationEngine(route()).update(end, null, accuracyMeters = 5.0, fixAgeMs = null).arrived)
        // No error radius (iOS refuses these too), a negative one, or one over 50 m.
        assertFalse(NavigationEngine(route()).update(end, null, accuracyMeters = null, fixAgeMs = 0).arrived)
        assertFalse(NavigationEngine(route()).update(end, null, accuracyMeters = -1.0, fixAgeMs = 0).arrived)
        assertFalse(NavigationEngine(route()).update(end, null, accuracyMeters = 51.0, fixAgeMs = 0).arrived)
        // Fresh and sure of itself.
        assertTrue(NavigationEngine(route()).update(end, null, accuracyMeters = 50.0, fixAgeMs = 9_999).arrived)
        // A poor fix still moves the trip along the route; it only cannot end it.
        val vague = NavigationEngine(route()).update(end, null, accuracyMeters = 80.0, fixAgeMs = 0)
        assertEquals(0.0, vague.remainingMeters, 1.0)
        assertFalse(vague.arrived)
    }

    @Test fun aStaleOrVagueFixDoesNotTickOffAStop() {
        val withStop = route(listOf(10))
        for ((accuracy, age) in listOf(null to 0L, 80.0 to 0L, 5.0 to 30_000L, 5.0 to null)) {
            val engine = NavigationEngine(withStop)
            assertTrue(engine.update(points[10], null, accuracy, age).reachedStopIndices.isEmpty())
            assertEquals(listOf(points[10]), engine.remainingStops()) // still on the trip for a reroute
        }
        val engine = NavigationEngine(withStop)
        assertEquals(listOf(0), engine.update(points[10], null, 5.0, 0L).reachedStopIndices)
        assertTrue(engine.remainingStops().isEmpty())
        // Reported once.
        assertTrue(engine.update(points[10], null, 5.0, 500L).reachedStopIndices.isEmpty())
    }

    @Test fun oneFixThatReachesTwoStopsReportsBoth() {
        // Two stops 17 m apart (a petrol station and the shop beside it), a third far on.
        val engine = NavigationEngine(route(listOf(10, 11, 30)))
        val between = LatLng(40.0, (points[10].longitude + points[11].longitude) / 2)
        val progress = engine.update(between, null, accuracyMeters = 5.0, fixAgeMs = 0L)
        assertEquals(listOf(0, 1), progress.reachedStopIndices)
        // The count a screen keeps comes down by two, in step with what a reroute would still visit.
        assertEquals(3 - progress.reachedStopIndices.size, engine.remainingStops().size)
        assertEquals(listOf(points[30]), engine.remainingStops())
    }

    // MARK: release.sh

    /** Runs the script's own heading check (the lines as written in release.sh) against a changelog. */
    private fun headingAccepted(name: String, build: Int, changelog: String): Boolean {
        val script = listOf(File("../scripts/release.sh"), File("scripts/release.sh")).first { it.exists() }.readLines()
        val from = script.indexOfFirst { it.startsWith("heading=") }
        val to = script.indexOfFirst { it.startsWith("changelog_has_heading CHANGELOG.md") }
        assertTrue(from in 0 until to)
        val file = folder.newFile().apply { writeText(changelog) }
        val check = folder.newFile().apply {
            writeText("set -euo pipefail\nname=\"\$1\"; build=\"\$2\"\n" + script.subList(from, to).joinToString("\n") + "\nchangelog_has_heading \"\$3\"\n")
        }
        val process = ProcessBuilder("bash", check.path, name, "$build", file.path).redirectErrorStream(true).start()
        process.inputStream.readBytes()
        return process.waitFor() == 0
    }

    @Test fun theChangelogHeadingMustBeThisReleasesExactly() {
        assumeTrue(File("/bin/bash").exists() || File("/usr/bin/bash").exists())
        assertTrue(headingAccepted("1.0.0", 2, "# Changelog\n\n## [1.0.0] (build 2)\n- x\n"))
        assertTrue(headingAccepted("1.0.0", 2, "## [Unreleased]\n\n## [1.0.0] (build 2) — November 9, 2026\n- x\n")) // as the changelog dates them
        // The version is text, not a pattern: its dots match only dots.
        assertFalse(headingAccepted("1.0.0", 2, "## [1x0y0] (build 2)\n"))
        assertFalse(headingAccepted("1.0.0", 2, "## [1x0y0] (build 2) trailing\n"))
        // The whole line: nothing but a date may follow, and another build is another build.
        assertFalse(headingAccepted("1.0.0", 2, "## [1.0.0] (build 2) trailing\n"))
        assertFalse(headingAccepted("1.0.0", 2, "## [1.0.0] (build 21)\n"))
        assertFalse(headingAccepted("1.0.0", 2, "## [1.0.0] (build 21) — November 9, 2026\n"))
        assertFalse(headingAccepted("1.0.0", 2, "### [1.0.0] (build 2)\n"))
        assertFalse(headingAccepted("1.0.0", 2, "see ## [1.0.0] (build 2)\n"))
        assertFalse(headingAccepted("1.0.0", 2, "## [1.0.0] (build 1)\n"))
    }

    @Test fun onlyADateMayFollowTheChangelogHeading() {
        assumeTrue(File("/bin/bash").exists() || File("/usr/bin/bash").exists())
        fun accepted(line: String) = headingAccepted("1.0.0", 2, "## [Unreleased]\n\n$line\n- x\n")
        assertTrue(accepted("## [1.0.0] (build 2) — November 9, 2026"))
        assertTrue(accepted("## [1.0.0] (build 2) — May 31, 2027"))
        // The dash with nothing after it, or with only spaces.
        assertFalse(accepted("## [1.0.0] (build 2) — "))
        assertFalse(accepted("## [1.0.0] (build 2) —"))
        assertFalse(accepted("## [1.0.0] (build 2) —  "))
        // Anything that is not a date in the changelog's own form.
        assertFalse(accepted("## [1.0.0] (build 2) — draft"))
        assertFalse(accepted("## [1.0.0] (build 2) — (build 3)"))
        assertFalse(accepted("## [1.0.0] (build 2) — 2026-11-09"))
        assertFalse(accepted("## [1.0.0] (build 2) — Nov 9, 2026"))
        assertFalse(accepted("## [1.0.0] (build 2) — November 0, 2026"))
        assertFalse(accepted("## [1.0.0] (build 2) — November 32, 2026"))
        assertFalse(accepted("## [1.0.0] (build 2) — November 9, 2026 and more"))
        assertFalse(accepted("## [1.0.0] (build 2) - November 9, 2026")) // a hyphen is not the dash
    }

    @Test fun theDirtyCheckListsUntrackedFilesWhateverGitIsConfiguredToShow() {
        val script = listOf(File("../scripts/release.sh"), File("scripts/release.sh")).first { it.exists() }.readText()
        assertTrue(script.contains("git status --porcelain --untracked-files=all"))
    }

    // MARK: Resuming from a fresh fix, and End while a resume is pending

    /** A fix as the resume sees it: where, and whether it is about now. */
    private data class Seen(val where: String, val fresh: Boolean)

    @Test fun aResumeWaitsForAFreshFixAndRoutesFromIt() = runBlocking {
        val trips = TripLedger()
        // The app opens with the provider's cached fix, minutes old and from somewhere else.
        val locations = MutableStateFlow<Seen?>(Seen("where the phone was", fresh = false))
        val routedFrom = ArrayList<String>()
        val resume = async(Dispatchers.Unconfined) {
            TripResume.route(trips, trips.trip, locations, isFresh = { it.fresh }) { routedFrom += it.where; "route from ${it.where}" }
        }
        assertTrue(routedFrom.isEmpty()) // not from the stale one
        locations.value = Seen("still old", fresh = false)
        assertTrue(routedFrom.isEmpty())
        locations.value = Seen("here", fresh = true)
        assertEquals("route from here", resume.await())
        assertEquals(listOf("here"), routedFrom)
    }

    @Test fun aResumeWithNoFreshFixInTimeResumesNothing() = runBlocking {
        val trips = TripLedger()
        var asked = 0
        val resumed = TripResume.route(trips, trips.trip, MutableStateFlow<Seen?>(Seen("old", fresh = false)), isFresh = { it.fresh }, timeoutMs = 50) { asked++; "route" }
        assertEquals(null, resumed)
        assertEquals(0, asked)
        assertEquals(15_000L, TripResume.FIX_TIMEOUT_MS) // the wait the app has always given a resume
    }

    @Test fun endInTheNotificationCancelsAResumeStillWaitingForItsFix() = runBlocking {
        val trips = TripLedger()
        val locations = MutableStateFlow<Seen?>(null)
        var asked = 0
        val resume = async(Dispatchers.Unconfined) { TripResume.route(trips, trips.trip, locations, isFresh = { it.fresh }) { asked++; "route" } }
        // No trip is running yet, so there is nothing to end: the pending resume is what End stops.
        trips.endRequested()
        locations.value = Seen("here", fresh = true)
        assertEquals(null, resume.await())
        assertEquals(0, asked) // not even routed
    }

    @Test fun endInTheNotificationCancelsAResumeStillWaitingForItsRoute() = runBlocking {
        val trips = TripLedger()
        val reply = CompletableDeferred<String>()
        val resume = async(Dispatchers.Unconfined) {
            TripResume.route(trips, trips.trip, MutableStateFlow<Seen?>(Seen("here", fresh = true)), isFresh = { it.fresh }) { reply.await() }
        }
        trips.endRequested()
        reply.complete("route")
        assertEquals(null, resume.await())
        // Left alone, the same resume goes through; and one decided on after End is its own request.
        val again = TripLedger()
        assertEquals("route", TripResume.route(again, again.trip, MutableStateFlow<Seen?>(Seen("here", fresh = true)), isFresh = { it.fresh }) { "route" })
        assertEquals("route", TripResume.route(trips, trips.trip, MutableStateFlow<Seen?>(Seen("here", fresh = true)), isFresh = { it.fresh }) { "route" })
    }

    @Test fun aRouteThatCannotBeWorkedOutResumesNothing() = runBlocking {
        val trips = TripLedger()
        assertEquals(null, TripResume.route<Seen, String>(trips, trips.trip, MutableStateFlow<Seen?>(Seen("here", fresh = true)), isFresh = { it.fresh }) { null })
    }
}
