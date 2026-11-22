package com.kovamaps.android.data.speed

import com.kovamaps.android.data.cache.DiskCache
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.geo.ServiceRegion
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.HttpFetcher
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import okhttp3.HttpUrl.Companion.toHttpUrl
import java.io.File
import java.net.URLEncoder
import java.util.Locale
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.roundToInt

/**
 * Posted speed limits, from real sources only, never inferred. A port of the iOS
 * `SpeedLimitService`, rule for rule.
 *
 * 1. **Our own database** (`speed_limits_in_box`): state and federal records across the United
 *    States, plus county and city street layers in Florida.
 * 2. **NYC DOT** (NYC Open Data): the city's own posted limits, which cover the residential
 *    streets OpenStreetMap leaves blank. Only asked inside the New York box.
 * 3. **OpenStreetMap** (Overpass): worldwide, free, keyless; good on highways and arterials.
 * 4. **Mapbox Map Matching** along the route: fast, so it puts the sign up while the others load.
 *
 * When no source has data the sign does not appear. Starting a trip pulls the limits for the road
 * ahead in one go ([prefetch]) and keeps them in a table, which is what lets the sign survive a
 * tunnel or a dead zone. Live lookups run for anything the table missed.
 *
 * Every member is confined to [scope]'s dispatcher (the main thread in the app); only the network
 * and disk work leaves it.
 */
class SpeedLimitService(
    private val scope: CoroutineScope,
    private val http: HttpFetcher,
    cacheDirectory: File,
    private val mapboxToken: String,
    supabaseUrl: String?,
    private val supabaseAnonKey: String,
    /** Kova Tower's switch. Off: no sign, and nothing fetched. */
    private val allowed: () -> Boolean = { true },
    /** Wall clock in milliseconds, injectable so tests can step time. */
    private val now: () -> Long = System::currentTimeMillis,
    /**
     * Milliseconds on a clock that only runs forward (time since boot), which a fix's own
     * monotonic stamp is compared against and every wait in here is counted on: the wall clock
     * can be set wrong, or change mid-trip. Injectable so tests can step time.
     */
    private val monotonicNow: () -> Long = { android.os.SystemClock.elapsedRealtime() },
    parseDispatcher: CoroutineDispatcher = Dispatchers.Default,
    segmentCache: DiskCache<List<CachedSegment>>? = null,
    matchingCache: DiskCache<String>? = null,
) {
    /**
     * A location fix, free of Android types. [accuracy] and [speed] are negative when unknown.
     * [elapsedMs] is when it was taken by the monotonic clock (`Location.elapsedRealtimeNanos`,
     * in milliseconds), or null for a fix that carries no such stamp: its age and its order
     * among other fixes are judged by that when it is there, and by the wall-clock [timeMs] only
     * when it is not.
     */
    data class Fix(val coordinate: LatLng, val accuracy: Double, val speed: Double, val timeMs: Long, val elapsedMs: Long? = null)

    private val _speedLimitKph = MutableStateFlow<Int?>(null)
    val speedLimitKph: StateFlow<Int?> = _speedLimitKph.asStateFlow()

    private val kovaBase = supabaseUrl?.trimEnd('/')
    /** Replies run to megabytes; they are turned into roads off the main thread. */
    private val parsing: CoroutineDispatcher = parseDispatcher

    // Fresh for 30 days, kept for 90. Past 30 days a tile goes back to the network like one never
    // seen, but the old copy stays so a dead zone on a road driven two months ago still shows a sign.
    private val segmentCache = segmentCache ?: DiskCache(
        File(cacheDirectory, "speed-limits-v2"), ListSerializer(CachedSegment.serializer()), 30 * DAY_MS, 90 * DAY_MS, now,
    )
    // The original reply is kept, so restoring it goes through the same parser. A match covers
    // only its own trace, so it is filed apart from the whole-tile sources.
    private val matchingCache = matchingCache ?: DiskCache(
        File(cacheDirectory, "mapbox-speed-limits-v1"), String.serializer(), 30 * DAY_MS, 90 * DAY_MS, now,
    )

    // Metres driven this session, from accepted fixes, and how far along that count the limit on
    // show was last confirmed. Every time kept here is a reading of the monotonic clock. A number nobody has confirmed for 400 m of driving is taken down.
    // Driven distance, not straight-line, so a loop still counts.
    private var travelled = 0.0
    private var confirmedTravel = 0.0
    private var lastFix: Fix? = null
    /** Whether the last fix the table or a lookup was asked about was matched to the route: its reach in the table. */
    private var lastFixMatched = true
    private var confirmedAt = NEVER
    private var lastJumpReask = NEVER
    private var jumpReaskPending = false
    /** Bumped whenever a newer answer lands, so a slow lookup cannot overwrite it. */
    private var answerGeneration = 0

    private var lastFetch = NEVER
    private var lastCoordinate: LatLng? = null
    private var inFlight: Job? = null
    /** Whether the lookup out was asked for a fix matched to the route: its wider reach is not an unmatched fix's. */
    private var inFlightMatched = false

    /** Posted limits for the stretch of route already pulled down. */
    private var table: List<RoadSegment> = emptyList()
    /** Where the prefetched stretch runs out, as metres remaining on the route it was built for. */
    private var tableValidUntilMetresRemaining: Double? = null
    private var prefetchJob: Job? = null
    private var prefetchNotBefore = NEVER
    private var failedTiles: Set<String> = emptySet()
    /** The stretch the table was last built for: its tiles and its Mapbox matches, for a retry to rebuild from. */
    private var windowTiles: Set<String> = emptySet()
    private var windowMatched: List<RoadSegment> = emptyList()
    /** Source-and-tile keys that filled their source's cap on their own, and the partial roads they gave: reused by a retry, never asked for again. */
    private var windowCapped: Set<String> = emptySet()
    private var windowCappedSegments: List<RoadSegment> = emptyList()
    /** Set while the window on show fetched nothing at all, with the metres remaining it was asked at: a retry that recovers roads books the whole window. */
    private var emptyWindowAskedAt: Double? = null
    private var retryJob: Job? = null

    /**
     * One road and its posted limit, kept as its own geometry so a lookup is "which road am I on".
     * [kph] is null for a road whose owner says nothing is posted on it (a city centreline with
     * no limit): it is in the table so that, when it is the road under the car, the answer is
     * "no limit" and not the limit of the posted street beside it.
     */
    class RoadSegment(
        val coordinates: List<LatLng>,
        val kph: Int?,
        /** The road owner's own record, as against an estimate of it. */
        val isAuthoritative: Boolean,
        tier: Int? = null,
    ) {
        /** Which source to believe when roads overlap: the owner's record (2), Mapbox's matched limits (1), the rest (0). */
        val tier: Int = tier ?: if (isAuthoritative) 2 else 0
        // Precomputed so the per-fix lookup can reject a road nowhere near the car with four comparisons.
        val south = coordinates.minOfOrNull { it.latitude } ?: 0.0
        val north = coordinates.maxOfOrNull { it.latitude } ?: 0.0
        val west = coordinates.minOfOrNull { it.longitude } ?: 0.0
        val east = coordinates.maxOfOrNull { it.longitude } ?: 0.0
    }

    /** Disk form of [RoadSegment]: two flat arrays rather than pairs, since this file gets big. */
    @Serializable
    data class CachedSegment(val latitudes: List<Double>, val longitudes: List<Double>, val kph: Int?, val isAuthoritative: Boolean) {
        constructor(segment: RoadSegment) : this(
            segment.coordinates.map { it.latitude }, segment.coordinates.map { it.longitude }, segment.kph, segment.isAuthoritative,
        )

        val roadSegment get() = RoadSegment(latitudes.zip(longitudes) { lat, lon -> LatLng(lat, lon) }, kph, isAuthoritative)
    }

    /** Each source is filed under its own key, because they fail independently. */
    private enum class Source(val raw: String) {
        // In the order they are asked: our own database and the city answer in about a second,
        // the shared OpenStreetMap server can take a minute.
        // The city's key was "nyc" while its tiles were filed without their unposted streets:
        // those entries are not whole by today's rule, so they are left behind and asked for again.
        KOVA("kova"), NYC_DOT("nyc2"), OPEN_STREET_MAP("osm");

        fun key(tile: String) = "$raw:$tile"
    }

    /** One source's reply for a batch of tiles, and whether it can be trusted as the whole reply. */
    private class Answer(
        val segments: List<RoadSegment>,
        val isComplete: Boolean,
        /** Incomplete because it sat on the source's cap, not because it failed. */
        val capped: Boolean = false,
        /** The tiles of the batch still not whole, when only some are (a split batch); null means all of them. */
        val incompleteTiles: List<String>? = null,
        /** In a split batch, the tiles that still filled the cap on their own, and the partial roads they gave. */
        val cappedTiles: List<String>? = null,
        val cappedSegments: List<RoadSegment>? = null,
    ) {
        companion object {
            val failed = Answer(emptyList(), false)
            val nothingToAsk = Answer(emptyList(), true)
        }
    }

    private sealed interface Lookup {
        data class Found(val kph: Int) : Lookup
        /** The source knows the road under the car and says nothing is posted on it: its answer, not a gap in it. */
        data object Unposted : Lookup
        data object NoData : Lookup
        data object Failed : Lookup
    }

    // MARK: Expiry

    /**
     * Counts driven distance and takes down a limit nobody has confirmed for a while. Cheap and
     * synchronous, for every fix, so a lookup that hangs cannot hold an old number up. Returns
     * whether the fix was taken: only a taken fix may confirm a limit or start a lookup. The very
     * fix taken last counts as taken again.
     */
    fun expireIfUnconfirmed(fix: Fix): Boolean {
        if (fix.accuracy < 0 || fix.accuracy >= 100) return reject()
        // Over 10 s old or 5 s in the future by the clock: not about where the car is now. By the
        // monotonic clock when the fix was stamped with it: a device clock set an hour wrong
        // would otherwise make every fix look stale (or new), and the sign would never come up.
        val age = fix.elapsedMs?.let { monotonicNow() - it } ?: (now() - fix.timeMs)
        if (age >= 10_000 || age <= -5_000) return reject()
        val last = lastFix
        if (last != null) {
            // Two fixes are put in order on one clock: the monotonic one when both carry its
            // stamp, the wall clock only when either does not.
            val stamped = fix.elapsedMs != null && last.elapsedMs != null
            val fixAt = if (stamped) fix.elapsedMs!! else fix.timeMs
            val lastAt = if (stamped) last.elapsedMs!! else last.timeMs
            if (fixAt == lastAt && fix.coordinate == last.coordinate) return true
            val seconds = (fixAt - lastAt) / 1000.0
            // The last fix was stamped in the future (a clock fault): start again from this one,
            // and nothing asked for since then stands.
            if (seconds < -5 && lastAt > (if (stamped) monotonicNow() else now()) + 5_000) {
                lastFix = fix
                answerGeneration++
                lastFetch = NEVER
                lastCoordinate = null
                lastJumpReask = NEVER
                // Times set under the faulty clock must not hold the sign up past its time.
                confirmedAt = minOf(confirmedAt, monotonicNow())
                return true
            }
            // Not newer, or too close in time to judge: ignored, apart from the clock.
            if (seconds < 0.2) return reject()
            val step = Geo.distance(fix.coordinate, last.coordinate)
            val pace = step / seconds
            // Standing still, the position jitters along the road; that is not driving. A fix's
            // own speed decides when it has one; otherwise the step must exceed either fix's uncertainty.
            val moving = if (fix.speed >= 0) fix.speed > 1 else step > maxOf(fix.accuracy, last.accuracy)
            if (pace < 70) {
                if (moving) travelled += step
            } else if (step > maxOf(30.0, fix.accuracy, last.accuracy)) {
                // A jump (GPS, or snapping to a new route): the distance is not counted, and
                // answers asked for before it describe a road the car may not be on. A fresh
                // lookup is owed; inside the cooldown it is paid when that ends.
                answerGeneration++
                jumpReaskPending = true
            }
        }
        // At most one re-ask every 10 s: GPS bouncing in a city canyon must not cancel every
        // lookup before it can answer.
        if (jumpReaskPending && monotonicNow() - lastJumpReask >= 10_000) {
            jumpReaskPending = false
            lastJumpReask = monotonicNow()
            inFlight?.cancel()
            lastFetch = NEVER
            lastCoordinate = null
        }
        lastFix = fix
        if (_speedLimitKph.value != null && isStale(confirmedTravel, confirmedAt)) expire()
        return true
    }

    /**
     * A fix not fit to judge by still counts the clock: a stream of poor or oddly stamped fixes
     * (a long tunnel, a simulated route) otherwise held the first limit up for the whole drive,
     * since nothing ever confirmed or expired it.
     */
    private fun reject(): Boolean {
        if (_speedLimitKph.value != null && monotonicNow() - confirmedAt > UNJUDGED_FIX_EXPIRY_MS) expire()
        return false
    }

    /**
     * Over 400 m and 25 s since the limit was asked for, or over 60 s and 200 m: by time as well
     * as distance, so braking for an exit does not clear the sign, a crawl still clears it
     * eventually, and two lookups (80 m apart) get their chance first.
     */
    private fun isStale(askedAtTravel: Double, askedAtTime: Long): Boolean {
        val seconds = (monotonicNow() - askedAtTime) / 1000.0
        val metres = travelled - askedAtTravel
        return (metres > 400 && seconds > 25) || (seconds > 60 && metres > 200)
    }

    /** Takes the sign down without disturbing answers on their way: a recent one can still put it back. */
    private fun expire() {
        _speedLimitKph.value = null
        confirmedTravel = travelled
        confirmedAt = monotonicNow()
    }

    /**
     * Puts a limit up (or down) as confirmed when and where it was asked for, judged by the same
     * rule as the sign on show: a late answer neither restarts the clock nor comes back once it
     * would already be stale.
     */
    private fun accept(kph: Int?, askedAtTravel: Double, askedAtTime: Long, generation: Int) {
        if (generation != answerGeneration) return
        if (isStale(askedAtTravel, askedAtTime)) return
        answerGeneration++
        _speedLimitKph.value = kph
        confirmedTravel = askedAtTravel
        confirmedAt = askedAtTime
    }

    /** Confirms the limit from the prefetched table, synchronously, so a hanging live lookup cannot let a known road go blank. */
    fun confirmFromTable(fix: Fix, matchedToRoute: Boolean = true) {
        if (!allowed() || !expireIfUnconfirmed(fix)) return
        if (!matchedToRoute) voidMatchedLookup()
        lastFixMatched = matchedToRoute
        val known = localLimit(fix.coordinate, if (matchedToRoute) TABLE_MATCH_METRES else UNMATCHED_TABLE_METRES) ?: return
        accept(known, travelled, monotonicNow(), answerGeneration)
    }

    /**
     * The car has left the route's line (an accepted fix that could not be matched to it) while
     * a lookup asked for a matched fix is still out. That lookup may answer with a road up to
     * 40 m away, which the route vouched for and nothing vouches for now: its answer must not
     * land, and the fix in hand may ask afresh, by the unmatched rule.
     */
    private fun voidMatchedLookup() {
        if (!inFlightMatched || inFlight?.isActive != true) return
        inFlight?.cancel(); inFlight = null
        inFlightMatched = false
        answerGeneration++
        lastFetch = NEVER
        lastCoordinate = null
    }

    /** Converted for display. Null when there is no limit to show or the feature is switched off. */
    fun display(usesMiles: Boolean, kph: Int? = _speedLimitKph.value): Pair<Int, String>? {
        if (!allowed() || kph == null) return null
        return inUnits(kph, usesMiles) to if (usesMiles) "mph" else "km/h"
    }

    fun reset() {
        inFlight?.cancel(); inFlight = null
        prefetchJob?.cancel(); prefetchJob = null
        table = emptyList()
        tableValidUntilMetresRemaining = null
        prefetchNotBefore = NEVER
        failedTiles = emptySet()
        windowTiles = emptySet()
        windowMatched = emptyList()
        windowCapped = emptySet()
        windowCappedSegments = emptyList()
        emptyWindowAskedAt = null
        retryJob?.cancel(); retryJob = null
        _speedLimitKph.value = null
        answerGeneration++
        travelled = 0.0
        confirmedTravel = 0.0
        confirmedAt = NEVER
        lastJumpReask = NEVER
        jumpReaskPending = false
        lastFix = null
        lastFixMatched = true
        lastFetch = NEVER
        lastCoordinate = null
    }

    // MARK: Live lookups

    /**
     * Call on every fix while driving. Answers from the table when it can; otherwise asks the
     * network at most once every 10 s, and only after moving 80 m (about a city block), since
     * Overpass is a free, shared, community-run endpoint. Returns the lookup it started, if any.
     */
    fun refreshIfNeeded(fix: Fix, matchedToRoute: Boolean = true): Job? {
        if (!allowed()) return null
        // A rejected fix (older, or poor) neither confirms a limit nor starts a lookup.
        if (!expireIfUnconfirmed(fix)) return null
        if (!matchedToRoute) voidMatchedLookup()
        lastFixMatched = matchedToRoute
        // The table answers instantly and works with no signal, so it goes first and
        // short-circuits the throttle too. A fix that could not be matched to the route is
        // given only a road it is practically on: the table is mostly the route's own roads,
        // and a frontage road 20 m from the planned motorway must not be handed its limit.
        // Where the road under the car is one the city posts nothing on, the table has no limit
        // to give (not the posted street's beside it), and the live lookup below decides.
        localLimit(fix.coordinate, if (matchedToRoute) TABLE_MATCH_METRES else UNMATCHED_TABLE_METRES)?.let { known ->
            accept(known, travelled, monotonicNow(), answerGeneration)
            lastCoordinate = fix.coordinate
            return null
        }
        val current = monotonicNow()
        if (current - lastFetch < 10_000) return null
        lastCoordinate?.let { if (Geo.distance(fix.coordinate, it) < 80) return null }
        lastFetch = current
        // A lookup from where the car is now pays any re-ask a jump was owed.
        jumpReaskPending = false
        lastCoordinate = fix.coordinate

        inFlight?.cancel()
        val askedAt = travelled
        // A new request supersedes the one it replaces at dispatch, not when either answers.
        answerGeneration++
        val generation = answerGeneration
        inFlightMatched = matchedToRoute
        return scope.launch { fetch(fix.coordinate, askedAt, current, generation, matchedToRoute) }.also { inFlight = it }
    }

    private suspend fun fetch(coordinate: LatLng, askedAt: Double, askedTime: Long, generation: Int, matched: Boolean) {
        var matchedToRoute = matched
        val results = ArrayList<Lookup>()
        // NYC DOT is authoritative and complete inside the city, and answers far faster than Overpass.
        if (ServiceRegion.isWithinNYC(coordinate)) {
            val city = nycSpeedLimit(coordinate, matchedToRoute)
            currentCoroutineContext().ensureActive()
            if (city is Lookup.Found) return accept(city.kph, askedAt, askedTime, generation)
            // The car's own street, and the city posts nothing on it. That stands against the
            // limit of any other road: the sources below are given only a road the fix is
            // practically on (12 m, the unmatched rule), not the tagged street 20 m off. They
            // are still asked, because the city leaves the state's roads (the FDR) unposted
            // and OpenStreetMap has their limits. If they have nothing, the sign comes down
            // on the city's word, whether or not they could be reached.
            // A reply with no street near the fix at all (the box takes in New Jersey and
            // Nassau) says nothing of the kind, and the other sources keep their usual reach.
            if (city is Lookup.Unposted) matchedToRoute = false
            results += if (city is Lookup.Unposted) Lookup.NoData else city
        }
        // The road owner's own record, from our database, ahead of the shared OSM server.
        if (kovaBase != null && ServiceRegion.hasKovaSpeedLimits(coordinate)) {
            val state = kovaSpeedLimit(coordinate, matchedToRoute)
            currentCoroutineContext().ensureActive()
            if (state is Lookup.Found) return accept(state.kph, askedAt, askedTime, generation)
            // A miss here only means the road isn't one we hold; OSM still gets its say, and must
            // be the one to clear the sign.
            if (state is Lookup.Failed) results += state
        }
        val osm = openStreetMapSpeedLimit(coordinate, matchedToRoute)
        currentCoroutineContext().ensureActive()
        if (osm is Lookup.Found) return accept(osm.kph, askedAt, askedTime, generation)
        results += osm
        // Only clear once a source actually said there is nothing here.
        if (results.any { it is Lookup.NoData }) accept(null, askedAt, askedTime, generation)
    }

    // MARK: Prefetching the road ahead

    /**
     * Pulls the posted limits for the next stretch of a trip, ahead of needing them. Call when a
     * trip starts and on each fix: it does nothing while the driver is well inside the stretch
     * already pulled. [coordinates] is the route from the car onward.
     */
    fun prefetch(coordinates: List<LatLng>, metresRemaining: Double) {
        if (!allowed()) return
        if (prefetchJob?.isActive == true) return
        tableValidUntilMetresRemaining?.let { until ->
            // Covered through the destination: nothing further to pull, however many fixes
            // arrive. (Without this every fix of the last two kilometres asked again.)
            if (until <= 0.0 || metresRemaining > until + 2_000) {
                // Still inside the window: what a source failed on in it is asked for again
                // after a wait that grows, without billing Mapbox for a fresh match each time.
                if (failedTiles.isNotEmpty() && monotonicNow() >= prefetchNotBefore) retryFailedTiles()
                return
            }
        }
        if (coordinates.size < 2) return
        // The stretch itself, cut at the window's end, so the tiles asked for are the ones the
        // road really passes through, corners included, and not just those a sample fell in.
        val window = window(coordinates, PREFETCH_WINDOW)
        val samples = sample(window, PREFETCH_SAMPLE_SPACING, PREFETCH_WINDOW)
        if (samples.size < 2) return
        val tiles = tilesCrossed(window)
        // A retry for the old window must not land on the new one's table.
        retryJob?.cancel(); retryJob = null

        // What the last window knew stays in the table until this one is whole: its roads are
        // still under the car, and the owner's records in it outrank what lands first here.
        val previous = table
        var tiled: List<RoadSegment> = emptyList()
        var matched: List<RoadSegment> = emptyList()
        // Mapbox matches are kept by trace, not by tile: if this window gets none (a dead
        // zone), the last window's are all there is for a road only Mapbox knows, and they stay
        // rather than letting the sign go blank at the old window's end. Only when the match
        // went unanswered, though: where Mapbox matched this window and says it has no limits
        // (a limit withdrawn), the old ones go, or the withdrawn number would ride along in
        // memory for the rest of the trip.
        var carried: List<RoadSegment> = previous.filter { it.tier == 1 }
        // Set once Mapbox has matched this window and said it has no limits: from then on no
        // table, interim or final, holds the last window's Mapbox numbers. They go at once, not
        // when the slow tiles finish (a minute, on a road never driven), and a tile batch
        // answering later does not put them back.
        var withdrawn = false
        fun publish(final: Boolean) {
            val fresh = tiled + matched
            when {
                final -> table = if (matched.isEmpty()) fresh + carried else fresh
                withdrawn -> table = previous.filter { it.tier != 1 } + fresh
                fresh.isNotEmpty() -> table = previous + fresh
            }
        }
        prefetchJob = scope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            val self = currentCoroutineContext()[Job]
            try {
                coroutineScope {
                    // Roads are published as each source answers: what is on disk at once, then
                    // each batch, so a slow OpenStreetMap server never holds back the rest.
                    val loading = async { loadSegments(tiles) { tiled = it; publish(final = false) } }
                    // Mapbox answers in about a second; the OpenStreetMap tiles can take a minute
                    // on a phone that has never driven this road.
                    val match = mapboxMatch(samples)
                    matched = match.segments
                    if (match.confirmedNoLimits) { carried = emptyList(); withdrawn = true }
                    publish(final = false)
                    // Numbers were just taken out of the table: the one on show may be one of them.
                    if (withdrawn && previous.any { it.tier == 1 }) reconsiderSign(previous)
                    val loaded = loading.await()
                    tiled = loaded.segments
                    publish(final = true)
                    // The stretch has been asked about: the next one is pulled when the car nears
                    // its end. Where nothing at all came back (a rural road, or no signal) the
                    // whole stretch, Mapbox included, is asked for again a kilometre on, as on iOS.
                    // Judged by what this window fetched, not by what the table still holds from the last one.
                    val fetchedNothing = tiled.isEmpty() && matched.isEmpty()
                    tableValidUntilMetresRemaining = maxOf(0.0, metresRemaining - if (fetchedNothing) 3_000.0 else PREFETCH_WINDOW)
                    emptyWindowAskedAt = if (fetchedNothing) metresRemaining else null
                    // What a source failed on is not forgotten: it is asked for again in a
                    // minute (see `prefetch`), so a trip that started with no signal still gets
                    // its limits.
                    windowTiles = tiles
                    windowMatched = if (matched.isEmpty()) carried else matched
                    windowCapped = loaded.capped
                    windowCappedSegments = loaded.cappedSegments
                    failedTiles = loaded.failedTiles
                    if (failedTiles.isNotEmpty()) prefetchNotBefore = monotonicNow() + FAILED_PREFETCH_RETRY_MS
                }
            } finally {
                if (prefetchJob === self) prefetchJob = null
            }
        }.also { it.start() }
    }

    /**
     * Judges the limit on show against the table as it now stands, after Mapbox's limits were
     * withdrawn from it, but only when the number on show was Mapbox's: the old table, read at
     * the last fix, gave that number from a Mapbox line and would not have without one. A sign
     * put up by a live lookup (the city, our database, OpenStreetMap) or by another table line
     * is left alone, with its throttle and any lookup already out. Left alone, a withdrawn
     * number stayed up until it expired by distance, which for a car standing still is never:
     * so where the table now says nothing the sign comes down and the throttle is let go, so
     * the very next fix, from the same spot, may ask the live sources.
     */
    private fun reconsiderSign(previous: List<RoadSegment>) {
        val shown = _speedLimitKph.value ?: return
        val at = lastFix?.coordinate ?: return
        val within = if (lastFixMatched) TABLE_MATCH_METRES else UNMATCHED_TABLE_METRES
        val now = table
        val before = try { table = previous; localLimit(at, within) } finally { table = now }
        val withoutMapbox = try { table = previous.filter { it.tier != 1 }; localLimit(at, within) } finally { table = now }
        if (before != shown || withoutMapbox == before) return
        val known = localLimit(at, within)
        if (known != null) return accept(known, travelled, monotonicNow(), answerGeneration)
        expire()
        lastFetch = NEVER
        lastCoordinate = null
    }

    /**
     * Asks again for what a source failed on, a minute after the failure and then every five.
     * The whole window is loaded again (the tiles that answered come off disk at no cost) and
     * the table is rebuilt from it with the window's Mapbox matches, exactly as the first pass
     * built it: adding to the table instead would keep an expired copy ahead of its fresh
     * replacement, and grow the table with every retry. It runs beside the forward prefetch,
     * never in its place.
     */
    private fun retryFailedTiles() {
        if (retryJob?.isActive == true) return
        val tiles = windowTiles
        val matched = windowMatched
        val capped = windowCapped
        val cappedSegments = windowCappedSegments
        retryJob = scope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            val self = currentCoroutineContext()[Job]
            try {
                // Tiles that filled a cap on their own are not asked for again: what they gave is reused.
                val loaded = loadSegments(tiles, skip = capped)
                // A tile that filled its cap in this retry joins the ones left alone from now on.
                windowCapped = capped + loaded.capped
                windowCappedSegments = cappedSegments + loaded.cappedSegments
                table = loaded.segments + cappedSegments + matched
                failedTiles = loaded.failedTiles
                // The window had fetched nothing, so it was booked for a kilometre only and the
                // whole stretch, Mapbox included, was to be asked again. Now that the retry has
                // its roads it is a window like any other: booked to its end, and not asked twice.
                val askedAt = emptyWindowAskedAt
                if (askedAt != null && loaded.segments.isNotEmpty()) {
                    tableValidUntilMetresRemaining = maxOf(0.0, askedAt - PREFETCH_WINDOW)
                    emptyWindowAskedAt = null
                }
                if (failedTiles.isNotEmpty()) prefetchNotBefore = monotonicNow() + FAILED_PREFETCH_LATER_RETRY_MS
            } finally {
                if (retryJob === self) retryJob = null
            }
        }.also { it.start() }
    }

    /**
     * Throws away the prefetched table without clearing the sign. Used on a reroute: the table
     * describes roads no longer being driven, but the number on screen is still the limit for the
     * road under the car, and blinking it off is worse than a moment of staleness.
     */
    fun invalidatePrefetch() {
        prefetchJob?.cancel(); prefetchJob = null
        table = emptyList()
        tableValidUntilMetresRemaining = null
        prefetchNotBefore = NEVER
        failedTiles = emptySet()
        windowTiles = emptySet()
        windowMatched = emptyList()
        windowCapped = emptySet()
        windowCappedSegments = emptyList()
        emptyWindowAskedAt = null
        retryJob?.cancel(); retryJob = null
        // A live lookup asked from the old route describes a road the car may have left with it:
        // its answer must not land, and the next fix may ask afresh.
        inFlight?.cancel(); inFlight = null
        answerGeneration++
        lastFetch = NEVER
        lastCoordinate = null
    }

    /** Builds the road table tile by tile: anything a previous drive put on disk costs nothing. */
    private class Loaded(
        val segments: List<RoadSegment>,
        /** Tiles some source failed on; empty when every source answered. */
        val failedTiles: Set<String>,
        /** Source-and-tile keys that filled the source's cap on their own, and the partial roads they gave. */
        val capped: Set<String> = emptySet(),
        val cappedSegments: List<RoadSegment> = emptyList(),
    ) {
        val complete get() = failedTiles.isEmpty()
    }

    private suspend fun loadSegments(tiles: Collection<String>, skip: Set<String> = emptySet(), onProgress: (List<RoadSegment>) -> Unit = {}): Loaded {
        val known = ArrayList<RoadSegment>()
        val needed = LinkedHashMap<Source, MutableList<String>>()
        for (tile in tiles) {
            for (source in Source.entries) {
                val applies = when (source) {
                    Source.KOVA -> kovaBase != null && tileHasKovaLimits(tile)
                    Source.NYC_DOT -> tileTouchesNYC(tile)
                    Source.OPEN_STREET_MAP -> true
                }
                if (!applies || source.key(tile) in skip) continue
                // Fresh only. The expired copy is not discarded: if the network can't answer, it
                // comes back below.
                val hit = segmentCache.value(source.key(tile))
                if (hit != null) known += hit.map { it.roadSegment } else needed.getOrPut(source) { ArrayList() } += tile
            }
        }

        if (known.isNotEmpty()) onProgress(known.toList())
        val fetched = ArrayList<RoadSegment>()
        val failedTiles = LinkedHashSet<String>()
        val capped = LinkedHashSet<String>()
        val cappedSegments = ArrayList<RoadSegment>()
        // The sources are asked side by side, each in its own batches: our database and the
        // city answer in a second and are on the sign before OpenStreetMap has replied.
        coroutineScope {
            for (source in Source.entries) {
                val wanted = needed[source] ?: continue
                launch {
                    for (batch in wanted.chunked(TILE_BATCH_SIZE)) {
                        currentCoroutineContext().ensureActive()
                        val answer = splittingACappedBatch(batch, file = { segments, tile -> store(segments, listOf(tile), source) }) { tiles ->
                            when (source) {
                                Source.OPEN_STREET_MAP -> openStreetMapSegments(tiles)
                                Source.NYC_DOT -> nycSegments(tiles)
                                Source.KOVA -> kovaBox(tiles)
                            }
                        }
                        // A timeout is not an answer, and neither is a truncated one. Recording
                        // either would blank signs on real roads for a month, so the partial
                        // result is used for this trip only, and any expired copy is put back.
                        // Only for the tiles still not whole: a split batch has already filed the rest.
                        val unfinished = if (answer.isComplete) emptyList() else answer.incompleteTiles ?: batch
                        val staleByTile = unfinished.associateWith { staleSegments(listOf(it), source) }
                        val stale = staleByTile.values.flatten()
                        if (answer.isComplete && answer.incompleteTiles == null) store(answer.segments, batch, source)
                        // The sources run side by side: what they add is merged under a lock.
                        val soFar = synchronized(fetched) {
                            // A tile that fills the cap on its own is answered as fully as the
                            // source ever will: used for this trip, not written down, and not
                            // asked for again every few minutes. Only real failures are retried.
                            // In a split batch each tile is one or the other.
                            val cappedHere = answer.cappedTiles ?: if (answer.capped) unfinished else emptyList()
                            capped += cappedHere.map { source.key(it) }
                            if (cappedHere.isNotEmpty()) cappedSegments += answer.cappedSegments ?: answer.segments
                            // With the kept copy that went into the table beside the partial
                            // reply: a retry rebuilds the table from these, and the tile is not
                            // read again, so what is not kept here would drop out of it.
                            cappedSegments += cappedHere.flatMap { staleByTile[it].orEmpty() }
                            failedTiles += unfinished - cappedHere.toSet()
                            fetched += answer.segments
                            fetched += stale
                            known + fetched
                        }
                        if (soFar.isNotEmpty()) onProgress(soFar)
                    }
                }
            }
        }
        return synchronized(fetched) { Loaded(known + fetched, failedTiles, capped, cappedSegments) }
    }

    private suspend fun staleSegments(tiles: List<String>, source: Source): List<RoadSegment> =
        tiles.flatMap { tile -> segmentCache.value(source.key(tile), allowingStale = true)?.map { it.roadSegment } ?: emptyList() }

    /**
     * Files fetched roads under every tile they touch, and writes an empty entry for tiles that
     * came back with nothing: "no posted limit here" is a real answer, and without recording it
     * that stretch would be re-asked on every drive.
     */
    private suspend fun store(segments: List<RoadSegment>, tiles: List<String>, source: Source) {
        val byTile = LinkedHashMap<String, MutableList<CachedSegment>>()
        for (key in tiles) byTile[key] = ArrayList()
        for (segment in segments) {
            val cacheable = CachedSegment(segment)
            // Only tiles actually asked about get written. A road running off into a tile the
            // query never covered would leave a half-filled entry there that later reads trust.
            for (key in tilesCrossed(segment.coordinates)) byTile[key]?.add(cacheable)
        }
        for ((key, value) in byTile) segmentCache.store(value, source.key(key))
    }

    /**
     * The posted limit for the road the driver is on, from the table, or null when nothing in it
     * is near enough, or the road under the car is one with nothing posted.
     */
    internal fun localLimit(coordinate: LatLng, within: Double = TABLE_MATCH_METRES): Int? {
        if (table.isEmpty()) return null
        // The 25 m tolerance below in degrees, padded, so the box test cannot reject a road the exact test would match.
        val latPad = 30 / Geo.METRES_PER_DEGREE
        val lonPad = 30 / (Geo.METRES_PER_DEGREE * maxOf(0.01, cos(Math.toRadians(coordinate.latitude))))
        var nearest: RoadSegment? = null
        var nearestDistance = Double.MAX_VALUE
        val near = ArrayList<Pair<Double, RoadSegment>>()
        for (segment in table) {
            if (coordinate.latitude < segment.south - latPad || coordinate.latitude > segment.north + latPad ||
                coordinate.longitude < segment.west - lonPad || coordinate.longitude > segment.east + lonPad
            ) continue
            val distance = Geo.distanceToLine(coordinate, segment.coordinates)
            if (distance > within) continue
            near += distance to segment
            if (distance < nearestDistance) { nearestDistance = distance; nearest = segment }
        }
        val under = nearest ?: return null
        // The road under the car is the nearest line. Only lines within a few metres of *that*
        // one and running the same way (line to line, see `sameRoad`) are the same road drawn
        // again, and among those the better source wins. A road clearly farther away, or one
        // crossing it, is a different road, however good its data: a highway beside a frontage
        // road never lends the frontage road its limit, a cross street never lends its own at a
        // junction, and the answer does not depend on the order the roads were loaded in.
        // A line of that same road with a limit comes before one with none, whatever its source:
        // the city draws a street as overlapping pieces, and leaves the state's roads (the FDR)
        // unposted where OpenStreetMap has their limit. Only when no line of the car's own road
        // has a limit is the answer none, and never the posted street beside it.
        return near.filter { sameRoad(coordinate, under.coordinates, it.second.coordinates) }
            .sortedWith(compareBy<Pair<Double, RoadSegment>> { it.second.kph == null }.thenByDescending { it.second.tier }.thenBy { it.first })
            .firstOrNull()?.second?.kph
    }

    internal val tableSizeForTesting get() = table.size
    internal fun setTableForTesting(segments: List<RoadSegment>) { table = segments }
    internal val jumpReaskPendingForTesting get() = jumpReaskPending
    /** Puts a limit up as confirmed now, for tests. */
    internal fun setLimitForTesting(kph: Int) = accept(kph, travelled, monotonicNow(), answerGeneration)

    // MARK: OpenStreetMap

    /** Every OSM way with a `maxspeed` in the given tiles, with geometry, in one union query. */
    private suspend fun openStreetMapSegments(tiles: List<String>): Answer {
        // Whole tiles, not circles around the route's samples: the tile is what gets written to
        // the cache, so the tile is what has to be asked about, or a parallel street in the same
        // tile would later trust an entry that never covered it.
        val clauses = tiles.mapNotNull { bounds(it) }
            .joinToString("") { "way(${it.south},${it.west},${it.north},${it.east})[\"maxspeed\"];" }
        if (clauses.isEmpty()) return Answer.nothingToAsk
        val query = "[out:json][timeout:40];($clauses);out tags geom $OVERPASS_ELEMENT_CAP;"
        // The main server rate-limits and 504s under load, so a second instance gets a turn.
        for (endpoint in OVERPASS_ENDPOINTS) {
            try {
                val text = http.post(endpoint, "data=" + URLEncoder.encode(query, "UTF-8"), FORM, timeoutMs = 45_000)
                val answer = withContext(parsing) {
                    val ways = parseOverpassWays(text) ?: return@withContext null
                    // Counted before filtering: the cap applies to what Overpass sent. A reply
                    // with ways that could not be read is used, but not written down as the
                    // whole tile: it would replace an older whole copy for a month.
                    val capped = ways.rows >= OVERPASS_ELEMENT_CAP
                    Answer(ways.segments, !capped && ways.faulty == 0, capped)
                }
                return answer ?: continue
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                continue
            }
        }
        return Answer.failed
    }

    private suspend fun openStreetMapSpeedLimit(coordinate: LatLng, matchedToRoute: Boolean): Lookup {
        // 25 m keeps this to the road being driven rather than pulling in the cross street.
        val query = "[out:json][timeout:10];way(around:25,${coordinate.latitude},${coordinate.longitude})[\"maxspeed\"];out tags geom $OVERPASS_LIVE_CAP;"
        return try {
            // Overpass answers 429 / 504 under load. That is a failure to consult it, not
            // evidence the road is untagged.
            val text = http.post(OVERPASS_ENDPOINTS[0], "data=" + URLEncoder.encode(query, "UTF-8"), FORM, timeoutMs = 12_000)
            val elements = overpassElements(text) ?: return Lookup.Failed
            // A reply sitting on the limit asked for is a prefix: the car's own road may be in
            // the part that was cut off, so it is not an answer in either direction.
            if (elements.size >= OVERPASS_LIVE_CAP) return Lookup.Failed
            // A way that cannot be read (not an object, no `maxspeed` though the query asks only
            // for ways that have one, a `maxspeed` that is not text, a broken line or one of a
            // single point) is not a way with no limit: a reply with any such and no road to
            // show is a failure to consult, and clears nothing.
            var faulty = 0
            val candidates = elements.mapNotNull { element ->
                val o = element as? JsonObject
                val tag = o?.tag("maxspeed")
                if (o == null || tag == null) { faulty++; return@mapNotNull null }
                // A tag with no number in it ("signals") is a real tag we do not use.
                val kph = parseMaxspeed(tag) ?: return@mapNotNull null
                val line = o.geometry()
                if (line == null || line.size < 2) { faulty++; null } else LiveRoad(Geo.distanceToLine(coordinate, line), roadRank(o.tag("highway")), kph, line)
            }
            // A fix that could not be matched to the route is only given a road it is practically
            // on, as with the table: the tagged highway 20 m away is not the frontage road's limit.
            val near = if (matchedToRoute) candidates else candidates.filter { it.distance <= UNMATCHED_TABLE_METRES }
            pickLiveRoad(near, coordinate)?.let { Lookup.Found(it.kph) } ?: if (faulty > 0) Lookup.Failed else Lookup.NoData
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Lookup.Failed
        }
    }

    // MARK: Mapbox Map Matching

    /**
     * Fresh matches avoid another request on a repeat trip. A failed refresh can use a retained
     * match for up to 90 days, like the tile cache.
     */
    internal suspend fun mapboxSegments(samples: List<LatLng>): List<RoadSegment> = mapboxMatch(samples).segments

    /** A trace's matched limits, and whether having none is Mapbox's own answer rather than a match that never came. */
    internal class Match(val segments: List<RoadSegment>, val confirmedNoLimits: Boolean = false)

    internal suspend fun mapboxMatch(samples: List<LatLng>): Match {
        if (samples.size < 2) return Match(emptyList())
        val key = mapboxMatchingCacheKey(samples)
        val cached = matchingCache.cached(key)
        if (cached != null && cached.isFresh) return Match(withContext(parsing) { parseMapboxMatching(cached.value) })
        val fallback = Match(cached?.let { withContext(parsing) { parseMapboxMatching(it.value) } } ?: emptyList())
        val url = mapboxMatchingUrl(samples, mapboxToken) ?: return fallback
        return try {
            val text = http.get(url, timeoutMs = 15_000)
            // Read once: the limits, whether it may be kept, and whether it withdraws, all from one reading.
            val reply = withContext(parsing) { decodeMapboxMatching(text) }
            when {
                // Never record an error, a malformed reply or an unknown limit as month-long
                // coverage. A reply with good stretches beside malformed ones is used for this
                // trip and not written down: stored, it would hide the limits it garbled for a month.
                // Limits are only taken from a reply that says `Ok`: `segments` is empty otherwise.
                reply.segments.isNotEmpty() -> { if (reply.cacheable) matchingCache.store(text, key); Match(reply.segments) }
                // Mapbox matched the road (`code: Ok`, with a matching to show for it) and has no
                // posted limit for it (every entry unknown, the usual way a limit is withdrawn).
                // A reply with no matching at all, or any other code, matched nothing and so says
                // nothing about this road: that is the last case. This trip's result is
                // cleared and the kept copy goes too (the very entry that was read, not a newer
                // one another trip has since written), or a later failed refresh would bring
                // withdrawn limits back.
                reply.answeredNoLimits -> { if (cached != null) matchingCache.remove(key, onlyIfId = cached.id); Match(emptyList(), confirmedNoLimits = true) }
                // Anything else is not an answer: the kept copy stands.
                else -> fallback
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            fallback
        }
    }

    // MARK: NYC DOT

    /** NYC DOT's centrelines for the box the route runs through. */
    private suspend fun nycSegments(tiles: List<String>): Answer {
        val boxes = tiles.mapNotNull { bounds(it) }.filter { box -> box.corners.any(ServiceRegion::isWithinNYC) }
        if (boxes.isEmpty()) return Answer.nothingToAsk
        // A hair wider than the tiles themselves, so a street that only clips a corner comes back.
        val pad = 0.002
        val url = "https://data.cityofnewyork.us/resource/5mad-ntua.geojson".toHttpUrl().newBuilder()
            .addQueryParameter(
                "\$where",
                "within_box(the_geom, ${boxes.maxOf { it.north } + pad}, ${boxes.minOf { it.west } - pad}, ${boxes.minOf { it.south } - pad}, ${boxes.maxOf { it.east } + pad})",
            )
            .addQueryParameter("\$select", "postvz_sl,the_geom")
            .addQueryParameter("\$limit", "$NYC_FEATURE_CAP")
            .build().toString()
        return try {
            val text = http.get(url, timeoutMs = 30_000)
            withContext(parsing) {
                val streets = parseNycFeatures(text) ?: return@withContext Answer.failed
                // Socrata stops at `$limit` without saying so, so a reply sitting on it is a prefix.
                // One with streets that could not be read is used, but is not the whole tile either.
                val capped = streets.rows >= NYC_FEATURE_CAP
                Answer(streets.segments, !capped && streets.faulty == 0, capped)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Answer.failed
        }
    }

    /**
     * NYC DOT posts limits per centreline segment. The streets asked for are those that cross a
     * small box about the fix (some 45 m a side): `within_circle` is not used, because it
     * came back empty for a fix standing on a street's own line in the middle of a block
     * (40.63511, -74.02925, on Ridge Boulevard, posted 25). The lines come back too, so what is kept is
     * judged here, by distance to the line: 20 m reaches the centreline from a position on the
     * road without taking in the next street over (60 m did, and the lowest limit among them
     * could be another street's). Which street the car is on is then judged as for every other
     * source: see [pickNycRoad].
     */
    private suspend fun nycSpeedLimit(coordinate: LatLng, matchedToRoute: Boolean): Lookup {
        val url = "https://data.cityofnewyork.us/resource/5mad-ntua.json".toHttpUrl().newBuilder()
            .addQueryParameter("\$where", nycLiveWhere(coordinate))
            .addQueryParameter("\$select", "postvz_sl,the_geom")
            .addQueryParameter("\$limit", "$NYC_LIVE_ROW_CAP")
            .build().toString()
        return try {
            val streets = parseNycRows(http.get(url, timeoutMs = 12_000), coordinate) ?: return Lookup.Failed
            // Socrata stops at `$limit` without saying so: a reply sitting on it is a prefix, and
            // the car's own street may be in the part that was cut off.
            if (streets.rows >= NYC_LIVE_ROW_CAP) return Lookup.Failed
            val street = pickNycRoad(streets.roads, coordinate, matchedToRoute)
            when {
                // The car's street, and what the city posts on it.
                street?.kph != null -> Lookup.Found(street.kph)
                // The car's street, with nothing posted: the city's answer, though a cross street nearby has a limit.
                street != null -> Lookup.Unposted
                // Rows that could not be read are not streets with no limit: with no street to show,
                // the city was not really consulted, and the sign is not cleared on its word.
                else -> if (streets.faulty > 0) Lookup.Failed else Lookup.NoData
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Lookup.Failed
        }
    }

    // MARK: Our own database

    /**
     * Every stored road whose box overlaps the given one, through the `speed_limits_in_box`
     * function rather than the table: a city square holds thousands of roads, and the function
     * answers in one value, the owner's records first, where a table read stops at 1,000 rows.
     */
    private suspend fun kovaRows(south: Double, west: Double, north: Double, east: Double, limit: Int): String {
        val body = "{\"p_south\":$south,\"p_west\":$west,\"p_north\":$north,\"p_east\":$east,\"p_max\":$limit}"
        return http.post(
            "$kovaBase/rest/v1/rpc/speed_limits_in_box", body, "application/json",
            mapOf("apikey" to supabaseAnonKey, "Authorization" to "Bearer $supabaseAnonKey"), timeoutMs = 20_000,
        )
    }

    /**
     * Asks a source for a batch of tiles; if the reply sits on the source's cap (a prefix, not an
     * answer), asks once more for each tile alone, as the contract says to. Only for a cap: a
     * request that failed is not repeated four times over. Tiles that then answer whole are
     * written down even if another still fills the cap.
     */
    private suspend fun splittingACappedBatch(
        batch: List<String>,
        file: suspend (List<RoadSegment>, String) -> Unit,
        ask: suspend (List<String>) -> Answer,
    ): Answer {
        val whole = ask(batch)
        if (!whole.capped || batch.size == 1) return whole
        val segments = ArrayList<RoadSegment>()
        val cappedSegments = ArrayList<RoadSegment>()
        val unfinished = ArrayList<String>()
        val cappedTiles = ArrayList<String>()
        for (tile in batch) {
            currentCoroutineContext().ensureActive()
            val one = ask(listOf(tile))
            segments += one.segments
            when {
                // Each whole tile is written down with its own answer, not the batch's.
                one.isComplete -> file(one.segments, tile)
                one.capped -> { unfinished += tile; cappedTiles += tile; cappedSegments += one.segments }
                else -> unfinished += tile
            }
        }
        return Answer(
            segments, unfinished.isEmpty(), capped = unfinished.isNotEmpty() && cappedTiles.size == unfinished.size,
            incompleteTiles = unfinished, cappedTiles = cappedTiles, cappedSegments = cappedSegments,
        )
    }

    private suspend fun kovaBox(tiles: List<String>): Answer {
        val boxes = tiles.mapNotNull { bounds(it) }.filter { box -> box.corners.any(ServiceRegion::hasKovaSpeedLimits) }
        if (boxes.isEmpty() || kovaBase == null) return Answer.nothingToAsk
        val pad = 0.002
        return try {
            val text = kovaRows(boxes.minOf { it.south } - pad, boxes.minOf { it.west } - pad, boxes.maxOf { it.north } + pad, boxes.maxOf { it.east } + pad, KOVA_ROW_CAP)
            val parsed = withContext(parsing) { parseKovaRows(text) } ?: return Answer.failed
            val capped = parsed.rows >= KOVA_ROW_CAP
            // A reply with rows that could not be read is used, but not written down as the whole tile.
            Answer(parsed.segments, !capped && parsed.faulty == 0, capped)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Answer.failed
        }
    }

    /**
     * The single-point version, for a road the table does not know. One line is drawn down the
     * middle of a road, so a wide highway's line can be a few lanes from the car: 40 m, where the
     * route table uses 25. That reach is for a fix matched to the route; see [pickKovaRoad].
     */
    private suspend fun kovaSpeedLimit(coordinate: LatLng, matchedToRoute: Boolean): Lookup {
        val pad = 0.0006
        return try {
            val text = kovaRows(coordinate.latitude - pad, coordinate.longitude - pad, coordinate.latitude + pad, coordinate.longitude + pad, 200)
            val parsed = parseKovaRows(text) ?: return Lookup.Failed
            pickKovaRoad(parsed.segments, coordinate, matchedToRoute)?.kph?.let { Lookup.Found(it) } ?: Lookup.NoData
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Lookup.Failed
        }
    }

    /** One source's reply turned into roads: [rows] is what the source sent, before filtering, and [faulty] how many of them could not be read. */
    class KovaRows(val segments: List<RoadSegment>, val rows: Int, /** Rows that could not be read in full: a batch with any is not the whole answer. */ val faulty: Int = 0)
    class TileBounds(val south: Double, val west: Double, val north: Double, val east: Double) {
        val corners get() = listOf(LatLng(south, west), LatLng(south, east), LatLng(north, west), LatLng(north, east))
    }
    /** A tagged way near a fix: its distance from it, its class, its limit, and its line, by which "the same road" is judged. */
    data class LiveRoad(val distance: Double, val rank: Int, val kph: Int, val line: List<LatLng>)
    /** One of the city's centrelines near a fix: its distance from it, its lines, and the posted limit, null where the city posts none. */
    class NycStreet(val distance: Double, val kph: Int?, val lines: List<List<LatLng>>)
    /** The city's streets near a fix, how many rows could not be read, and how many rows the city sent in all. */
    class NycRows(val roads: List<NycStreet>, val faulty: Int, val rows: Int = 0)

    companion object {
        private const val DAY_MS = 24L * 3600 * 1000
        /** Long enough ago that nothing is throttled by it, without overflowing a subtraction. */
        private const val NEVER = Long.MIN_VALUE / 4
        private const val FORM = "application/x-www-form-urlencoded"
        private val json = Json { ignoreUnknownKeys = true; isLenient = true }

        /** About 1.1 km of latitude: a short trip doesn't drag in half a borough, a commute is a handful of keys. */
        private const val TILE_DEGREES = 0.01
        /** Tiles per request, small enough that a batch over dense city stays under the element caps. */
        private const val TILE_BATCH_SIZE = 4
        const val OVERPASS_ELEMENT_CAP = 4_000
        /** Ways asked for in a live lookup: 25 m about a fix holds a few, so a reply this long was cut short. */
        const val OVERPASS_LIVE_CAP = 10
        const val NYC_FEATURE_CAP = 5_000
        /** Rows asked for in a live lookup: a 45 m box holds a handful of centrelines, so a reply this long was cut short. */
        const val NYC_LIVE_ROW_CAP = 100
        /** Half the height of the live lookup's box, in degrees of latitude: about 22 m. */
        const val NYC_LIVE_BOX_HALF_DEGREES = 0.0002
        /** How far a city centreline may be from a fix matched to the route in a live lookup. */
        const val NYC_LIVE_METRES = 20.0
        /** A batch of four tiles over dense Miami holds about 3,600 roads; the function itself stops at 8,000. */
        const val KOVA_ROW_CAP = 6_000
        /** Road ahead pulled per prefetch: a motorway stretch between towns, yet one query's worth. */
        private const val PREFETCH_WINDOW = 15_000.0
        /** Tighter than a city block, so a turn onto a side street lands on a road the table knows. */
        private const val PREFETCH_SAMPLE_SPACING = 200.0
        /** How long a limit stands while every fix is unfit to judge it by. */
        const val UNJUDGED_FIX_EXPIRY_MS = 45_000L
        /** How near a table road must be to a fix matched to the route, and to one that was not. */
        const val TABLE_MATCH_METRES = 25.0
        const val UNMATCHED_TABLE_METRES = 12.0
        /** How long a stretch whose sources failed waits before it is asked for again. */
        const val FAILED_PREFETCH_RETRY_MS = 60_000L
        const val FAILED_PREFETCH_LATER_RETRY_MS = 300_000L
        /** Two lines this close to each other are taken to be the same road drawn twice. */
        const val SAME_ROAD_METRES = 6.0
        /** And only if they run within this many degrees of the same way, or of opposite ways. */
        const val SAME_ROAD_DEGREES = 30.0
        /** Map Matching takes at most 100 coordinates per request. */
        const val MAPBOX_MAX_COORDINATES = 100

        private val OVERPASS_ENDPOINTS = listOf(
            "https://overpass-api.de/api/interpreter",
            "https://overpass.kumi.systems/api/interpreter",
        )

        /** A limit held in km/h as the whole number a sign in miles (or kilometres) an hour carries. */
        fun inUnits(kph: Int, miles: Boolean): Int = if (miles) (kph * 0.621371).roundToInt() else kph

        fun tile(c: LatLng) = "${floor(c.latitude / TILE_DEGREES).toInt()},${floor(c.longitude / TILE_DEGREES).toInt()}"

        fun bounds(tile: String): TileBounds? {
            val parts = tile.split(",")
            if (parts.size != 2) return null
            val south = (parts[0].toIntOrNull() ?: return null) * TILE_DEGREES
            val west = (parts[1].toIntOrNull() ?: return null) * TILE_DEGREES
            return TileBounds(south, west, south + TILE_DEGREES, west + TILE_DEGREES)
        }

        /**
         * Every tile a line passes through, exactly: each stretch is cut where it crosses a tile
         * edge and each piece filed by its middle, so a road that only clips a tile's corner, or
         * runs straight through one with no point inside, is still filed under it. Otherwise that
         * tile's entry would claim to be whole while missing the road.
         */
        fun tilesCrossed(line: List<LatLng>): Set<String> {
            val tiles = LinkedHashSet<String>()
            for (i in line.indices) {
                tiles += tile(line[i])
                if (i == 0) continue
                val a = line[i - 1]
                val b = line[i]
                val cuts = sortedSetOf(0.0, 1.0)
                fun edges(from: Double, to: Double) {
                    if (from == to) return
                    var k = floor(minOf(from, to) / TILE_DEGREES).toInt() + 1
                    while (k * TILE_DEGREES < maxOf(from, to)) { cuts += (k * TILE_DEGREES - from) / (to - from); k++ }
                }
                edges(a.latitude, b.latitude)
                edges(a.longitude, b.longitude)
                val ordered = cuts.filter { it in 0.0..1.0 }
                for (j in 1 until ordered.size) {
                    val t = (ordered[j - 1] + ordered[j]) / 2
                    tiles += tile(LatLng(a.latitude + (b.latitude - a.latitude) * t, a.longitude + (b.longitude - a.longitude) * t))
                }
            }
            return tiles
        }

        /** The first [metres] of a line, ending exactly there (a point is added where the line is cut). */
        fun window(line: List<LatLng>, metres: Double): List<LatLng> {
            if (line.size < 2) return line
            val out = arrayListOf(line[0])
            var travelled = 0.0
            for (i in 1 until line.size) {
                val length = Geo.distance(line[i - 1], line[i])
                if (travelled + length >= metres) {
                    val t = if (length > 0) (metres - travelled) / length else 0.0
                    out += LatLng(line[i - 1].latitude + (line[i].latitude - line[i - 1].latitude) * t, line[i - 1].longitude + (line[i].longitude - line[i - 1].longitude) * t)
                    return out
                }
                travelled += length
                out += line[i]
            }
            return out
        }

        fun tileTouchesNYC(tile: String) = bounds(tile)?.corners?.any(ServiceRegion::isWithinNYC) ?: false
        fun tileTouchesFlorida(tile: String) = bounds(tile)?.corners?.any(ServiceRegion::isWithinFlorida) ?: false
        fun tileHasKovaLimits(tile: String) = bounds(tile)?.corners?.any(ServiceRegion::hasKovaSpeedLimits) ?: false

        /** Points along a line at a fixed spacing, stopping after a given distance. */
        fun sample(coordinates: List<LatLng>, everyMetres: Double, upToMetres: Double): List<LatLng> {
            val first = coordinates.firstOrNull() ?: return emptyList()
            val samples = arrayListOf(first)
            var travelled = 0.0
            var sinceLast = 0.0
            var previous = first
            for (i in 1 until coordinates.size) {
                val next = coordinates[i]
                val length = Geo.distance(previous, next)
                // A long straight stretch has no points of its own: samples are placed along it,
                // so neither a tile it crosses nor the trace sent for matching skips it.
                var along = everyMetres - sinceLast
                while (along < length && travelled + along < upToMetres) {
                    val t = along / length
                    samples += LatLng(previous.latitude + (next.latitude - previous.latitude) * t, previous.longitude + (next.longitude - previous.longitude) * t)
                    along += everyMetres
                }
                val lastPlaced = along - everyMetres
                sinceLast = if (lastPlaced > 0) length - lastPlaced else sinceLast + length
                if (travelled + length >= upToMetres) {
                    // The window ends inside this stretch: its end is a sample too, so the
                    // matched trace reaches as far as the coverage that is booked for it.
                    val t = if (length > 0) (upToMetres - travelled) / length else 0.0
                    val end = LatLng(previous.latitude + (next.latitude - previous.latitude) * t, previous.longitude + (next.longitude - previous.longitude) * t)
                    if (Geo.distance(samples.last(), end) > 1) samples += end
                    return samples
                }
                travelled += length
                previous = next
            }
            // The end of the line, when the window reaches it: a route shorter than the spacing
            // still has two points to match.
            if (samples.last() != previous) samples += previous
            return samples
        }

        /**
         * OSM stores this as free text: "50" (km/h), "25 mph", "30 knots", or presets like
         * "US:urban" that carry no number. Only forms with a real number are used.
         */
        fun parseMaxspeed(raw: String): Int? {
            val value = raw.trim().lowercase()
            val magnitude = value.takeWhile { it.isDigit() }.toIntOrNull() ?: return null
            if (magnitude <= 0) return null
            if (value.contains("mph")) return (magnitude * 1.60934).roundToInt()
            if (value.contains("knot")) return null
            return magnitude
        }

        /**
         * The road under the car among nearby tagged ways: the nearest one, and only among ways
         * that are that road drawn again (see [sameRoad]: line to line, running the same way)
         * the higher-class one. Not by comparing distances from the fix: a way 1 m to one side
         * and a bigger road 6 m to the other are 7 m apart, two roads, and a road crossing the
         * car's own at a junction is another road however near its line passes.
         */
        fun pickLiveRoad(candidates: List<LiveRoad>, coordinate: LatLng): LiveRoad? {
            val nearest = candidates.minByOrNull { it.distance } ?: return null
            return candidates.filter { sameRoad(coordinate, nearest.line, it.line) }
                .sortedWith(compareByDescending<LiveRoad> { it.rank }.thenBy { it.distance })
                .firstOrNull()
        }

        /**
         * The live lookup's filter: the centrelines that cross a box about the fix, as tall as
         * it is wide on the ground. Well-known text is written longitude first.
         */
        fun nycLiveWhere(coordinate: LatLng): String {
            val dLat = NYC_LIVE_BOX_HALF_DEGREES
            val dLon = dLat / maxOf(0.01, cos(Math.toRadians(coordinate.latitude)))
            fun corner(lat: Double, lon: Double) = String.format(Locale.US, "%.6f %.6f", lon, lat)
            val south = coordinate.latitude - dLat
            val north = coordinate.latitude + dLat
            val west = coordinate.longitude - dLon
            val east = coordinate.longitude + dLon
            val ring = listOf(corner(south, west), corner(south, east), corner(north, east), corner(north, west), corner(south, west))
            return "intersects(the_geom, 'POLYGON((${ring.joinToString(", ")}))')"
        }

        /**
         * Whether [other] is the road [nearest] drawn again: within [SAME_ROAD_METRES] of it,
         * line to line, measured where [nearest] passes the fix, and running the same way
         * there. Not by comparing each line's distance from the fix: lines 1 m and 6 m from it
         * on opposite sides are 7 m apart, two roads, though their distances differ by 5. And
         * not by distance alone: a street crossing the car's own passes within a metre of it at
         * the junction and is still another street. The same way is within
         * [SAME_ROAD_DEGREES] of it, or of its reverse (one road drawn in each direction). A
         * line whose direction cannot be told is not taken for the same road.
         */
        fun sameRoad(fix: LatLng, nearest: List<LatLng>, other: List<LatLng>): Boolean {
            if (other === nearest) return true
            val under = Geo.project(nearest, fix) ?: return false
            if (Geo.distanceToLine(under.point, other) > SAME_ROAD_METRES) return false
            val beside = Geo.project(other, under.point) ?: return false
            val heading = heading(nearest, under.segmentIndex) ?: return false
            val otherHeading = heading(other, beside.segmentIndex) ?: return false
            val apart = abs(Geo.headingDelta(heading, otherHeading))
            return apart < SAME_ROAD_DEGREES || apart > 180 - SAME_ROAD_DEGREES
        }

        /** Which way a line runs along its stretch [index]; a doubled point has no direction, so the nearest stretch that has one stands in. */
        private fun heading(line: List<LatLng>, index: Int): Double? {
            for (offset in 0 until line.size - 1) {
                for (i in intArrayOf(index + offset, index - offset)) {
                    if (i in 0..line.size - 2 && line[i] != line[i + 1]) return Geo.bearing(line[i], line[i + 1])
                }
            }
            return null
        }

        /**
         * The street under the car among the city's centrelines near a fix: the nearest, and
         * among lines that are the same street (drawn as overlapping segments, 6 m apart at
         * most and running the same way) the lowest limit, which is the safe one to show. A street the city posts no
         * limit on takes part too: when it is the car's own, the answer is that street and its
         * `kph` is null, not the limit of a cross street 20 m off. A fix matched to the route
         * reaches 20 m; one that could not be matched is only given a street it is practically
         * on (12 m), as with the table and the other sources.
         */
        fun pickNycRoad(roads: List<NycStreet>, coordinate: LatLng, matchedToRoute: Boolean): NycStreet? {
            val near = roads.filter { it.distance <= if (matchedToRoute) NYC_LIVE_METRES else UNMATCHED_TABLE_METRES }
            val nearest = near.minByOrNull { it.distance } ?: return null
            val line = nearest.lines.minByOrNull { Geo.distanceToLine(coordinate, it) } ?: return nearest
            val same = near.filter { street -> street === nearest || street.lines.any { sameRoad(coordinate, line, it) } }
            // Among segments of one street, a posted limit is the street's; none posted on any is its answer.
            return same.filter { it.kph != null }.minByOrNull { it.kph!! } ?: nearest
        }

        /**
         * A street's posted limit as the city writes it: a whole number of miles an hour, as a
         * number or as text. Returns null for a street with none posted (the field left out,
         * null, or zero), and [faulty] for anything else: an object or text that is no number
         * is a row that did not arrive whole, not a street without a limit.
         */
        private fun nycPostedMph(value: JsonElement?, faulty: () -> Unit): Int? {
            if (value == null || value is kotlinx.serialization.json.JsonNull) return null
            val mph = (value as? JsonPrimitive)?.content?.trim()?.toIntOrNull()
            if (mph == null || mph < 0) { faulty(); return null }
            return mph.takeIf { it > 0 }
        }

        /**
         * The rows of a live NYC DOT reply as streets with their distance from [coordinate], or
         * null when the reply is not a list of rows. A row that is not an object, whose limit
         * is not a number, or whose line cannot be read counts as faulty. A street with no
         * limit posted is a street all the same, with a null `kph`.
         */
        fun parseNycRows(text: String, coordinate: LatLng): NycRows? {
            val rows = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonArray ?: return null
            val roads = ArrayList<NycStreet>()
            var faulty = 0
            for (r in rows) {
                val row = r as? JsonObject
                if (row == null) { faulty++; continue }
                var unread = false
                val mph = nycPostedMph(row["postvz_sl"]) { faulty++; unread = true }
                // A limit that could not be read is neither a limit nor "none posted".
                if (unread) continue
                val (lines, unreadable) = lineStrings(row["the_geom"] as? JsonObject)
                if (unreadable > 0 || lines.isEmpty()) faulty++
                val distance = lines.minOfOrNull { Geo.distanceToLine(coordinate, it) } ?: continue
                // A street with nothing posted is kept, with no limit: it may be the car's own.
                roads += NycStreet(distance, mph?.let { (it * 1.60934).roundToInt() }, lines)
            }
            return NycRows(roads, faulty, rows.size)
        }

        /** How far our database's line may be from a fix matched to the route in a live lookup. */
        const val LIVE_MATCH_METRES = 40.0

        /**
         * The road under the car among our database's lines near a fix.
         *
         * Matched to the route: any line within 40 m, the owner's record first (it beats a
         * county's estimate of the street beside it), as on iOS. The route says which road this is.
         *
         * Not matched: nothing says which road this is but the fix itself, so only a line it is
         * practically on (12 m, as with the table) and the nearest one first. The owner's record
         * is preferred only between lines that are the same road drawn twice (6 m apart at
         * most, running the same way): a highway beside a frontage road never lends the frontage road its limit.
         */
        fun pickKovaRoad(segments: List<RoadSegment>, coordinate: LatLng, matchedToRoute: Boolean): RoadSegment? {
            val near = segments.map { Geo.distanceToLine(coordinate, it.coordinates) to it }
                .filter { it.first <= if (matchedToRoute) LIVE_MATCH_METRES else UNMATCHED_TABLE_METRES }
            if (matchedToRoute) return (near.filter { it.second.isAuthoritative }.minByOrNull { it.first } ?: near.minByOrNull { it.first })?.second
            val nearest = near.minByOrNull { it.first }?.second ?: return null
            return near.filter { sameRoad(coordinate, nearest.coordinates, it.second.coordinates) }
                .sortedWith(compareByDescending<Pair<Double, RoadSegment>> { it.second.isAuthoritative }.thenBy { it.first })
                .firstOrNull()?.second
        }

        private fun roadRank(highway: String?) = when (highway) {
            "motorway", "motorway_link" -> 6
            "trunk", "trunk_link" -> 5
            "primary", "primary_link" -> 4
            "secondary", "secondary_link" -> 3
            "tertiary", "tertiary_link" -> 2
            "residential", "unclassified", "living_street" -> 1
            else -> 0
        }

        /** The Map Matching request for a run of route samples, or null with no token or nothing to match. */
        fun mapboxMatchingUrl(samples: List<LatLng>, token: String): String? {
            val points = samples.take(MAPBOX_MAX_COORDINATES)
            if (points.size < 2 || token.isBlank() || token.startsWith("$")) return null
            return "https://api.mapbox.com/matching/v5/mapbox/driving/${path(points)}?annotations=maxspeed&geometries=geojson" +
                "&overview=full&tidy=false&radiuses=${points.joinToString(";") { "25" }}&access_token=$token"
        }

        /** Only the exact ordered trace sent to Mapbox is reused. The key holds no access token. */
        fun mapboxMatchingCacheKey(samples: List<LatLng>) = "driving-maxspeed-v1:" + path(samples.take(MAPBOX_MAX_COORDINATES))

        private fun path(points: List<LatLng>) = points.joinToString(";") { String.format(Locale.US, "%.6f,%.6f", it.longitude, it.latitude) }

        /**
         * A Map Matching reply, read once. Everything done with a reply (the limits put in the
         * table, whether it is written down, whether it withdraws limits) is derived from this
         * one reading, so the three cannot disagree about what the reply said.
         */
        class MapboxReply(
            /** The limits it gives. None unless Mapbox said `Ok`: an error reply's body is not a match. */
            val segments: List<RoadSegment>,
            /**
             * In good order from end to end: every matching has a line of real coordinates, its
             * limits line up with that line, and each limit is either marked `unknown` / `none`
             * (as JSON `true`, not the text "true") or is a number with a unit we know. Only
             * such a reply is written down, and only such a reply can say "no limits here": an
             * entry like `{}` says nothing.
             */
            val wellFormed: Boolean,
            /**
             * Mapbox saying, in good order, that it has no limits here: `Ok`, the trace matched
             * (at least one matching), every entry in order, and none carries a number. A reply
             * with no matchings or another code (`NoMatch`, `NoSegment`, an error) matched
             * nothing: it tells nothing about the road, and must not withdraw limits a good
             * match gave it.
             */
            val answeredNoLimits: Boolean,
        ) {
            /** Fit to be kept as a month's answer. */
            val cacheable get() = segments.isNotEmpty() && wellFormed
        }

        private val notAMapboxReply = MapboxReply(emptyList(), wellFormed = false, answeredNoLimits = false)

        /**
         * Reads a Map Matching reply into per-stretch limits. `unknown` and `none` entries are
         * skipped rather than guessed. If the annotation count does not line up with the geometry
         * the whole matching is dropped, since a misaligned limit would land on the wrong road.
         */
        fun decodeMapboxMatching(text: String): MapboxReply {
            val root = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonObject ?: return notAMapboxReply
            val ok = (root["code"] as? JsonPrimitive)?.takeIf { it.isString }?.content == "Ok"
            val matchings = root["matchings"] as? JsonArray ?: return notAMapboxReply
            var wellFormed = true
            val segments = ArrayList<RoadSegment>()
            for (m in matchings) {
                val matching = m as? JsonObject
                val coordinates = ((matching?.get("geometry") as? JsonObject)?.get("coordinates") as? JsonArray)?.map { it.pair() }
                val legs = matching?.get("legs") as? JsonArray
                if (coordinates == null || legs == null || coordinates.size < 2) { wellFormed = false; continue }
                val entries = legs.flatMap { leg ->
                    ((leg as? JsonObject)?.get("annotation") as? JsonObject)?.get("maxspeed") as? JsonArray ?: run { wellFormed = false; emptyList() }
                }
                if (entries.size != coordinates.size - 1) { wellFormed = false; continue }
                entries.forEachIndexed { index, entry ->
                    val kph = mapboxEntryKph(entry)
                    val a = coordinates[index]
                    val b = coordinates[index + 1]
                    if (kph == null || a == null || b == null) wellFormed = false
                    else if (kph != MAPBOX_NO_LIMIT) segments += RoadSegment(listOf(a, b), kph, isAuthoritative = false, tier = 1)
                }
            }
            return MapboxReply(
                if (ok) segments else emptyList(), wellFormed,
                answeredNoLimits = ok && wellFormed && matchings.isNotEmpty() && segments.isEmpty(),
            )
        }

        fun parseMapboxMatching(text: String): List<RoadSegment> = decodeMapboxMatching(text).segments
        fun mapboxWellFormed(text: String): Boolean = decodeMapboxMatching(text).wellFormed
        fun mapboxAnsweredNoLimits(text: String): Boolean = decodeMapboxMatching(text).answeredNoLimits

        /** What [mapboxEntryKph] gives for a stretch Mapbox marks `unknown` or `none`. */
        private const val MAPBOX_NO_LIMIT = 0

        /**
         * One stretch's limit in km/h, [MAPBOX_NO_LIMIT] where Mapbox marks it `unknown` or
         * `none`, or null for an entry that is not in order. The marks are JSON booleans: text
         * in their place ("true") is a reply we do not understand, not a mark, and neither a
         * limit beside it nor the mark itself is taken on its word.
         */
        private fun mapboxEntryKph(e: JsonElement): Int? {
            val entry = e as? JsonObject ?: return null
            var marked = false
            for (name in listOf("unknown", "none")) {
                val flag = entry[name] ?: continue
                marked = marked or ((flag as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull ?: return null)
            }
            if (marked) return MAPBOX_NO_LIMIT
            val speed = (entry["speed"] as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull ?: return null
            if (!speed.isFinite() || speed <= 0) return null
            val unit = (entry["unit"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            return when (unit) {
                "mph" -> (speed * 1.60934).roundToInt()
                "km/h" -> speed.roundToInt()
                else -> null
            }.takeIf { it == null || it > 0 }
        }

        /**
         * Turns the function's rows into roads. Returns null when the reply isn't that shape at
         * all. County and city street rows (`authoritative: false`) estimate the posted limit and
         * rank with OpenStreetMap; a missing flag means the owner's own record.
         */
        fun parseKovaRows(text: String): KovaRows? {
            val rows = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonArray ?: return null
            val segments = ArrayList<RoadSegment>()
            var faulty = 0
            for (r in rows) {
                val row = r as? JsonObject ?: return null
                val mph = (row["mph"] as? JsonPrimitive)?.intOrNull ?: return null
                val path = row["path"] as? JsonArray ?: return null
                // A path with an unreadable point is dropped, not joined across the gap.
                val points = path.map { it.pair() }
                if (points.any { it == null }) { faulty++; continue }
                val line = points.filterNotNull()
                if (mph <= 0) continue
                // A road is a line: fewer than two points is a row that did not arrive whole.
                if (line.size < 2) { faulty++; continue }
                // Missing means the owner's own record. Present but not true or false (a null, a
                // string) is a fault in the row: it is not promoted to the top source, and the
                // batch it came in is not written down as the whole answer.
                val flag = if ("authoritative" !in row) true else (row["authoritative"] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull
                if (flag == null) faulty++
                segments += RoadSegment(line, (mph * 1.60934).roundToInt(), flag ?: false)
            }
            return KovaRows(segments, rows.size, faulty)
        }

        /** `[longitude, latitude]` as a coordinate, or null unless both are numbers (not text that reads as one) on the globe. */
        private fun JsonElement.pair(): LatLng? {
            val a = this as? JsonArray ?: return null
            if (a.size < 2) return null
            val lon = (a[0] as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull ?: return null
            val lat = (a[1] as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull ?: return null
            if (!lat.isFinite() || !lon.isFinite() || lat < -90 || lat > 90 || lon < -180 || lon > 180) return null
            return LatLng(lat, lon)
        }

        /** A tag's value, which OSM only ever writes as text: a `null`, a number or anything else in its place is not a value. */
        private fun JsonObject.tag(name: String): String? = ((this["tags"] as? JsonObject)?.get(name) as? JsonPrimitive)?.takeIf { it.isString }?.content

        /** A way's line, or null if any point of it is unreadable: joining across a gap would draw a road that isn't there. */
        private fun JsonObject.geometry(): List<LatLng>? {
            val points = this["geometry"] as? JsonArray ?: return null
            return points.map { p ->
                val o = p as? JsonObject ?: return null
                val lat = (o["lat"] as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull ?: return null
                val lon = (o["lon"] as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull ?: return null
                if (!lat.isFinite() || !lon.isFinite() || lat < -90 || lat > 90 || lon < -180 || lon > 180) return null
                LatLng(lat, lon)
            }
        }

        /**
         * The tagged ways of an Overpass tile reply as roads, or null when the reply is no
         * answer. A way that is not an object, has no `maxspeed` in text (the query asks only for
         * ways that have one), or has a line that cannot be read counts as faulty. A `maxspeed` with no
         * number in it ("signals", "US:urban") is a real tag we do not use, not a fault.
         */
        fun parseOverpassWays(text: String): KovaRows? {
            val elements = overpassElements(text) ?: return null
            val segments = ArrayList<RoadSegment>()
            var faulty = 0
            for (element in elements) {
                val o = element as? JsonObject
                val tag = o?.tag("maxspeed")
                if (o == null || tag == null) { faulty++; continue }
                val kph = parseMaxspeed(tag) ?: continue
                val line = o.geometry()
                if (line == null || line.size < 2) { faulty++; continue }
                segments += RoadSegment(line, kph, isAuthoritative = false)
            }
            return KovaRows(segments, elements.size, faulty)
        }

        /**
         * NYC DOT's centrelines as roads, or null when the reply is not a feature collection. A
         * street with no posted limit is a road all the same, with a null `kph`: left out, the
         * posted street beside it would answer for it from the table. A street whose limit is
         * not a number (an object, text that is no number), or whose line (or any part of it)
         * cannot be read, is faulty, posted or not.
         */
        fun parseNycFeatures(text: String): KovaRows? {
            val features = (runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonObject)?.get("features") as? JsonArray ?: return null
            val segments = ArrayList<RoadSegment>()
            var faulty = 0
            for (feature in features) {
                val o = feature as? JsonObject
                if (o == null) { faulty++; continue }
                val properties = o["properties"] as? JsonObject
                if (properties == null) { faulty++; continue }
                var unread = false
                val mph = nycPostedMph(properties["postvz_sl"]) { faulty++; unread = true }
                // A limit that could not be read is neither a limit nor "none posted".
                if (unread) continue
                val kph = mph?.let { (it * 1.60934).roundToInt() }
                val (lines, unreadable) = lineStrings(o["geometry"] as? JsonObject)
                if (unreadable > 0 || lines.isEmpty()) faulty++
                lines.forEach { segments += RoadSegment(it, kph, isAuthoritative = true) }
            }
            return KovaRows(segments, features.size, faulty)
        }

        /**
         * The elements of an Overpass reply, or null when it is no answer. Overpass reports a
         * query that ran out of time or memory with a 200 and a `remark`, and a short or empty
         * list: read as "nothing posted here" it would blank real signs for a month.
         */
        fun overpassElements(text: String): JsonArray? {
            val root = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonObject ?: return null
            // Overpass adds a remark only when the query did not run to its end, whatever it
            // says: an empty one, or one that is not text, is still not a clean answer.
            if ("remark" in root) return null
            return root["elements"] as? JsonArray
        }

        /** One line, or null if any point of it is unreadable: joining across a gap would draw a road that isn't there. */
        private fun line(points: JsonArray?): List<LatLng>? = points?.map { it.pair() ?: return null }

        /**
         * A GeoJSON LineString or MultiLineString, flattened to plain lines of two points or
         * more, with how many of its lines could not be read (a geometry of no known shape counts as one).
         */
        private fun lineStrings(geometry: JsonObject?): Pair<List<List<LatLng>>, Int> {
            val coordinates = geometry?.get("coordinates") as? JsonArray ?: return emptyList<List<LatLng>>() to 1
            val lines = when ((geometry["type"] as? JsonPrimitive)?.content) {
                "LineString" -> listOf(line(coordinates))
                "MultiLineString" -> coordinates.map { line(it as? JsonArray) }
                else -> return emptyList<List<LatLng>>() to 1
            }
            val readable = lines.filterNotNull().filter { it.size > 1 }
            return readable to lines.size - readable.size
        }
    }
}
