package com.kovamaps.android.car

import android.content.Intent
import android.content.pm.ApplicationInfo
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.location.Location
import androidx.car.app.AppManager
import androidx.car.app.CarAppService
import androidx.car.app.CarContext
import androidx.car.app.CarToast
import androidx.car.app.Screen
import androidx.car.app.Session
import androidx.car.app.SurfaceCallback
import androidx.car.app.SurfaceContainer
import androidx.car.app.model.Action
import androidx.car.app.model.ActionStrip
import androidx.car.app.model.CarIcon
import androidx.car.app.model.Distance
import androidx.car.app.model.ItemList
import androidx.car.app.model.ListTemplate
import androidx.car.app.model.MessageTemplate
import androidx.car.app.model.Row
import androidx.car.app.model.SearchTemplate
import androidx.car.app.model.Template
import androidx.car.app.navigation.NavigationManager
import androidx.car.app.navigation.NavigationManagerCallback
import androidx.car.app.navigation.model.Maneuver
import androidx.car.app.navigation.model.NavigationTemplate
import androidx.car.app.navigation.model.RoutePreviewNavigationTemplate
import androidx.car.app.navigation.model.RoutingInfo
import androidx.car.app.navigation.model.Step
import androidx.car.app.navigation.model.TravelEstimate
import androidx.car.app.validation.HostValidator
import androidx.core.graphics.drawable.IconCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.lifecycleScope
import com.kovamaps.android.KovaApp
import com.kovamaps.android.R
import com.kovamaps.android.data.cameras.CameraAlertCenter
import com.kovamaps.android.data.cameras.SpeedCameraAlert
import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.location.cameraFix
import com.kovamaps.android.data.location.ageMs
import com.kovamaps.android.data.location.toLatLng
import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.model.Place
import com.kovamaps.android.data.model.Route
import com.kovamaps.android.data.model.TravelMode
import com.kovamaps.android.data.navigation.NavigationEngine
import com.kovamaps.android.data.navigation.VoiceGuidance
import com.kovamaps.android.data.remote.RemoteConfig
import com.kovamaps.android.data.remote.RemoteFlags
import com.kovamaps.android.ui.common.Format
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.yield
import java.time.ZonedDateTime

/** Android Auto entry point: the car-screen front end, like CarPlay on iOS. */
class KovaCarAppService : CarAppService() {
    override fun createHostValidator(): HostValidator =
        if (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0) HostValidator.ALLOW_ALL_HOSTS_VALIDATOR
        else HostValidator.Builder(this).addAllowedHosts(com.kovamaps.android.R.array.car_hosts_allowlist).build()

    override fun onCreateSession(): Session = KovaCarSession()
}

class KovaCarSession : Session() {
    lateinit var renderer: CarMapRenderer
    override fun onCreateScreen(intent: Intent): Screen {
        carContext.graph.remote.onForeground()
        // Tower's android_auto switch as the session starts. That is the copy on disk: the fetch
        // above has only just left, so the unavailable screen keeps asking and gives way to the
        // app as soon as Tower says "on". The other way round nothing happens: a session
        // already running is left alone, so a switch never blanks the car screen mid-drive.
        if (!RemoteFlags.allows(RemoteConfig.Feature.ANDROID_AUTO)) return CarUnavailableScreen(carContext, ::home)
        return home()
    }

    private fun home(): Screen {
        renderer = CarMapRenderer(carContext)
        carContext.getCarService(AppManager::class.java).setSurfaceCallback(renderer)
        return HomeScreen(carContext, renderer)
    }
}

/**
 * Shown instead of the app when Tower has switched Android Auto off. It replaces itself with
 * [home] the moment the switch allows it, so an "off" remembered from another day does not
 * outlast Tower's answer for this one.
 */
class CarUnavailableScreen(carContext: CarContext, private val home: () -> Screen) : Screen(carContext) {
    init {
        lifecycleScope.launch {
            // Not before the session has put this screen on the stack: there is nothing to replace until then.
            yield()
            RemoteFlags.changes.first { RemoteFlags.allows(RemoteConfig.Feature.ANDROID_AUTO) }
            screenManager.push(home())
            // Home becomes the root, so "End" and back never lead here again. If the host
            // refuses, this screen is merely left underneath; that must not take the app down.
            runCatching { screenManager.remove(this@CarUnavailableScreen) }
        }
    }

    override fun onGetTemplate(): Template =
        MessageTemplate.Builder(MESSAGE).setTitle("Kova Maps").setHeaderAction(Action.APP_ICON).build()

    companion object {
        const val MESSAGE = "Kova is unavailable in the car right now"
    }
}

private val CarContext.graph get() = (applicationContext as KovaApp).graph

/** Draws the route and the car's position on the car display: a simple, legible moving map. */
class CarMapRenderer(private val carContext: CarContext) : SurfaceCallback {
    private var container: SurfaceContainer? = null
    private var visible = Rect()
    var route: List<LatLng> = emptyList(); set(v) { field = v; draw() }
    var traveledIndex = 0; set(v) { field = v; draw() }
    var position: LatLng? = null; set(v) { field = v; draw() }
    var heading = 0.0
    /**
     * The posted limit and its unit ("mph" or "km/h"), drawn as a road sign in the corner. The
     * sign carries no unit, so the number is the one the local sign shows: miles an hour on the
     * US rectangle, kilometres an hour in the ring, whatever the display units ([signLimit]).
     */
    var speedLimit: Pair<Int, String>? = null; set(v) { if (field != v) { field = v; draw() } }
    /** The sign follows the road, not the units, in shape and in number: a rectangle in the United States, a red ring elsewhere. */
    var usSign = true

    override fun onSurfaceAvailable(surfaceContainer: SurfaceContainer) { container = surfaceContainer; draw() }
    override fun onSurfaceDestroyed(surfaceContainer: SurfaceContainer) { container = null }
    override fun onVisibleAreaChanged(visibleArea: Rect) { visible = visibleArea; draw() }

    fun draw() {
        val c = container ?: return
        val surface = c.surface ?: return
        val canvas = runCatching { surface.lockCanvas(null) }.getOrNull() ?: return
        try {
            val dark = carContext.isDarkMode
            canvas.drawColor(if (dark) Color.rgb(20, 26, 38) else Color.rgb(236, 239, 243))
            val area = if (visible.isEmpty) Rect(0, 0, c.width, c.height) else visible
            val pts = if (route.isNotEmpty()) route else listOfNotNull(position)
            val bounds = Geo.bounds(pts + listOfNotNull(position)) ?: return
            // Follow the car at street scale when moving along a route; fit the whole trip otherwise.
            val center = position ?: LatLng((bounds.first.latitude + bounds.second.latitude) / 2, (bounds.first.longitude + bounds.second.longitude) / 2)
            val span = if (position != null && route.isNotEmpty()) 0.012 else maxOf(bounds.second.latitude - bounds.first.latitude, (bounds.second.longitude - bounds.first.longitude) * 0.76, 0.004) * 1.25
            val scale = minOf(area.width(), area.height()) / span
            val cosLat = Math.cos(Math.toRadians(center.latitude))
            fun x(p: LatLng) = (area.centerX() + (p.longitude - center.longitude) * cosLat * scale).toFloat()
            fun y(p: LatLng) = (area.centerY() - (p.latitude - center.latitude) * scale).toFloat()
            val line = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = 14f; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND }
            if (route.size >= 2) {
                line.color = Color.WHITE; line.strokeWidth = 20f
                drawPath(canvas, route, ::x, ::y, line)
                line.color = Color.rgb(10, 132, 255); line.strokeWidth = 13f
                drawPath(canvas, route.drop(traveledIndex.coerceAtMost(route.size - 2)), ::x, ::y, line)
                val end = route.last()
                canvas.drawCircle(x(end), y(end), 16f, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(255, 69, 58) })
            }
            position?.let { p ->
                canvas.drawCircle(x(p), y(p), 20f, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE })
                canvas.drawCircle(x(p), y(p), 14f, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(10, 132, 255) })
            }
            speedLimit?.let { drawSpeedLimit(canvas, area, it) }
        } finally {
            surface.unlockCanvasAndPost(canvas)
        }
    }

    /** A road sign in the bottom-left of the visible area: the US rectangle in the United States, a red ring otherwise. */
    private fun drawSpeedLimit(canvas: android.graphics.Canvas, area: Rect, limit: Pair<Int, String>) {
        val unit = minOf(area.width(), area.height()) / 10f
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        val text = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.BLACK; textAlign = Paint.Align.CENTER; typeface = android.graphics.Typeface.DEFAULT_BOLD }
        val left = area.left + unit * 0.4f
        val bottom = area.bottom - unit * 0.4f
        if (usSign) {
            val sign = android.graphics.RectF(left, bottom - unit * 2.1f, left + unit * 1.6f, bottom)
            paint.color = Color.WHITE; paint.style = Paint.Style.FILL
            canvas.drawRoundRect(sign, unit * 0.2f, unit * 0.2f, paint)
            paint.color = Color.BLACK; paint.style = Paint.Style.STROKE; paint.strokeWidth = unit * 0.08f
            canvas.drawRoundRect(sign, unit * 0.2f, unit * 0.2f, paint)
            text.textSize = unit * 0.32f
            canvas.drawText("SPEED", sign.centerX(), sign.top + unit * 0.5f, text)
            canvas.drawText("LIMIT", sign.centerX(), sign.top + unit * 0.85f, text)
            text.textSize = unit * 0.95f
            canvas.drawText("${limit.first}", sign.centerX(), sign.bottom - unit * 0.25f, text)
        } else {
            val radius = unit * 0.95f
            val cx = left + radius
            val cy = bottom - radius
            paint.color = Color.WHITE; paint.style = Paint.Style.FILL
            canvas.drawCircle(cx, cy, radius, paint)
            paint.color = Color.rgb(211, 47, 47); paint.style = Paint.Style.STROKE; paint.strokeWidth = unit * 0.22f
            canvas.drawCircle(cx, cy, radius - unit * 0.11f, paint)
            text.textSize = unit * 0.8f
            canvas.drawText("${limit.first}", cx, cy + unit * 0.28f, text)
        }
    }

    private fun drawPath(canvas: android.graphics.Canvas, pts: List<LatLng>, x: (LatLng) -> Float, y: (LatLng) -> Float, paint: Paint) {
        if (pts.size < 2) return
        val path = android.graphics.Path()
        path.moveTo(x(pts[0]), y(pts[0]))
        for (i in 1 until pts.size) path.lineTo(x(pts[i]), y(pts[i]))
        canvas.drawPath(path, paint)
    }
}

/** Favorites, recents and quick categories, plus search. */
class HomeScreen(carContext: CarContext, private val renderer: CarMapRenderer) : Screen(carContext) {
    init {
        lifecycleScope.launch { carContext.graph.store.favorites.collect { invalidate() } }
        lifecycleScope.launch { carContext.graph.location.current()?.let { renderer.position = it.toLatLng() } }
    }

    override fun onGetTemplate(): Template {
        val g = carContext.graph
        val items = ItemList.Builder()
        g.store.favorites.value.take(4).forEach { f ->
            items.addItem(Row.Builder().setTitle("${f.emoji ?: "❤️"} ${f.displayTitle}").addText(f.subtitle.ifBlank { " " })
                .setOnClickListener { screenManager.push(PreviewScreen(carContext, renderer, Place.bare(f.displayTitle, f.subtitle, f.coordinate))) }.build())
        }
        listOf("⛽ Gas" to listOf("gas_station"), "☕ Coffee" to listOf("cafe"), "🔌 EV charging" to listOf("electric_vehicle_charging_station"), "🅿️ Parking" to listOf("parking")).forEach { (label, types) ->
            items.addItem(Row.Builder().setTitle(label).setBrowsable(true).setOnClickListener { screenManager.push(ResultsScreen(carContext, renderer, label, types = types)) }.build())
        }
        g.store.recents.value.take(2).forEach { r ->
            items.addItem(Row.Builder().setTitle("🕘 ${r.title}").addText(r.subtitle.ifBlank { " " })
                .setOnClickListener { screenManager.push(PreviewScreen(carContext, renderer, Place.bare(r.title, r.subtitle, r.coordinate))) }.build())
        }
        return ListTemplate.Builder()
            .setTitle("Kova Maps")
            .setSingleList(items.build())
            .setActionStrip(ActionStrip.Builder().addAction(
                Action.Builder().setIcon(CarIcon.Builder(IconCompat.createWithResource(carContext, R.drawable.ic_search_car)).build())
                    .setOnClickListener { screenManager.push(SearchScreen(carContext, renderer)) }.build(),
            ).build())
            .build()
    }
}

class SearchScreen(carContext: CarContext, private val renderer: CarMapRenderer) : Screen(carContext) {
    private var results: List<Place> = emptyList()
    private var loading = false
    private var failed = false
    private var failedText: String? = null
    // Each search is a billed Google request: search once typing pauses, not on every key.
    private val typing = TypingSearch(lifecycleScope, onIdle = { loading = false; invalidate() }) { text -> run(text) }

    override fun onGetTemplate(): Template {
        val list = ItemList.Builder().also { b ->
            results.forEach { p -> b.addItem(placeRow(carContext, p) { screenManager.push(PreviewScreen(carContext, renderer, p)) }) }
            if (results.isEmpty()) b.setNoItemsMessage(when {
                loading -> "Searching…"
                failed -> "Couldn't search right now"
                else -> "Search for a place or address"
            })
        }.build()
        return SearchTemplate.Builder(object : SearchTemplate.SearchCallback {
            override fun onSearchSubmitted(searchText: String) { typing.submitted(searchText) }
            override fun onSearchTextChanged(searchText: String) {
                // A new query takes down an old failure message; the same text again (a host
                // re-sending it as the template is rebuilt) leaves it up.
                if (failed && searchText.trim() != failedText) { failed = false; invalidate() }
                typing.typed(searchText)
            }
        }).setHeaderAction(Action.BACK).setShowKeyboardByDefault(true).setItemList(list).setLoading(false).build()
    }

    /** True when the search came back; a failed one may be typed again and retried. */
    private suspend fun run(text: String): Boolean {
        loading = true
        invalidate()
        val near = carContext.graph.location.lastKnown()?.toLatLng()
        val found = runCatching { carContext.graph.places.searchText(text, near, maxResults = 6) }
            .onFailure { if (it is kotlinx.coroutines.CancellationException) throw it }
        results = found.getOrDefault(emptyList())
        failed = found.isFailure
        failedText = text.takeIf { failed }
        loading = false
        invalidate()
        return found.isSuccess
    }
}

/**
 * The car's search box. Typing searches only once the driver has paused for [pauseMs] with at
 * least [minChars] characters, and never twice in a row for the same text; Search on the
 * keyboard searches at once. A newer search cancels one still waiting or running; [onIdle] is
 * called when one was cancelled and nothing replaced it (the box was cleared), so the screen
 * stops showing "Searching…".
 */
class TypingSearch(
    private val scope: kotlinx.coroutines.CoroutineScope,
    private val pauseMs: Long = PAUSE_MS,
    private val minChars: Int = 3,
    private val onIdle: () -> Unit = {},
    /** True when the search came back; only then is the same text not searched again. */
    private val search: suspend (String) -> Boolean,
) {
    private var job: Job? = null
    /** The text waiting or being searched for. */
    private var pending: String? = null
    /** The text whose search last finished: the results on screen. */
    private var last: String? = null
    /** The text whose last search failed; typing it again doesn't retry, Search does. */
    private var failed: String? = null
    /** True while [pending] is still in its pause, not yet asked for. */
    private var waiting = false

    fun typed(text: String) {
        val t = text.trim()
        if (t == pending && job?.isActive == true) return
        // The text that just failed, sent again (a host replaying it as the screen is rebuilt):
        // not retried by typing, or a failing search could repeat itself. Search retries it.
        if (t == failed) return
        failed = null
        val stopped = cancel()
        if (t.length < minChars || t == last) { if (stopped) onIdle(); return }
        start(t, pauseMs)
    }

    fun submitted(text: String) {
        val t = text.trim()
        failed = null
        // Already asked for: restarting could pay for it twice. Still in its pause: go now.
        if (t == pending && job?.isActive == true && !waiting) return
        val stopped = cancel()
        if (t.isEmpty()) { if (stopped) onIdle(); return }
        start(t, 0)
    }

    /** Cancels what is waiting or running; true when there was something. */
    private fun cancel(): Boolean {
        val active = job?.isActive == true
        job?.cancel()
        pending = null
        waiting = false
        return active
    }

    private fun start(t: String, wait: Long) {
        pending = t
        waiting = wait > 0
        job = scope.launch {
            if (wait > 0) kotlinx.coroutines.delay(wait)
            waiting = false
            // Only a search that came back stands for what is on screen; a cancelled or failed one does not.
            val ok = search(t)
            last = if (ok) t else null
            failed = if (ok) null else t
            if (pending == t) pending = null
        }
    }

    companion object { const val PAUSE_MS = 700L }
}

class ResultsScreen(carContext: CarContext, private val renderer: CarMapRenderer, private val title: String, private val types: List<String>) : Screen(carContext) {
    private var results: List<Place>? = null
    init {
        lifecycleScope.launch {
            val near = carContext.graph.location.current()?.toLatLng()
            results = if (near == null) emptyList() else runCatching { carContext.graph.places.searchNearby(types, near, 5_000.0, 6, true) }.getOrDefault(emptyList())
            invalidate()
        }
    }

    override fun onGetTemplate(): Template {
        val r = results ?: return ListTemplate.Builder().setTitle(title).setHeaderAction(Action.BACK).setLoading(true).build()
        val list = ItemList.Builder().also { b ->
            r.forEach { p -> b.addItem(placeRow(carContext, p) { screenManager.push(PreviewScreen(carContext, renderer, p)) }) }
            if (r.isEmpty()) b.setNoItemsMessage("Nothing found nearby")
        }.build()
        return ListTemplate.Builder().setTitle(title).setHeaderAction(Action.BACK).setSingleList(list).build()
    }
}

private fun placeRow(carContext: CarContext, p: Place, onClick: () -> Unit): Row {
    val here = null as LatLng?
    val meta = listOfNotNull(p.rating?.let { "★ ${Format.rating(it)}" }, p.category, p.shortFormattedAddress ?: p.formattedAddress).joinToString(" · ")
    return Row.Builder().setTitle(p.name).addText(meta.ifBlank { " " }).setOnClickListener(onClick).build().also { here?.let { } }
}

/** Route preview: pick one of the alternatives, then Go. */
class PreviewScreen(carContext: CarContext, private val renderer: CarMapRenderer, private val destination: Place) : Screen(carContext) {
    private var routes: List<Route>? = null
    private var selected = 0
    private var error: String? = null

    init {
        lifecycleScope.launch {
            val here = carContext.graph.location.current()?.toLatLng()
            val dest = destination.coordinate
            if (here == null || dest == null) { error = "Waiting for your location"; invalidate(); return@launch }
            val s = carContext.graph.settings.current
            routes = runCatching { carContext.graph.routes.compute(here, dest, TravelMode.DRIVE, avoidTolls = s.avoidTolls, avoidHighways = s.avoidHighways, avoidFerries = s.avoidFerries) }
                .onFailure { error = "Couldn't get a route" }.getOrDefault(emptyList())
            renderer.position = here
            routes?.firstOrNull()?.let { renderer.route = it.coordinates }
            invalidate()
        }
    }

    override fun onGetTemplate(): Template {
        error?.let { return MessageTemplate.Builder(it).setTitle(destination.name).setHeaderAction(Action.BACK).build() }
        val r = routes ?: return RoutePreviewNavigationTemplate.Builder().setTitle(destination.name).setHeaderAction(Action.BACK).setLoading(true).build()
        if (r.isEmpty()) return MessageTemplate.Builder("No driving route found").setHeaderAction(Action.BACK).build()
        val list = ItemList.Builder()
        r.forEach { route ->
            list.addItem(Row.Builder().setTitle(Format.duration(route.durationSeconds))
                .addText("${Format.distance(route.distanceMeters.toDouble())}${if (route.description.isNotBlank()) " · via ${route.description}" else ""}").build())
        }
        list.setSelectedIndex(selected)
        list.setOnSelectedListener { i -> selected = i; renderer.route = r[i].coordinates; invalidate() }
        return RoutePreviewNavigationTemplate.Builder()
            .setTitle(destination.name)
            .setHeaderAction(Action.BACK)
            .setItemList(list.build())
            .setNavigateAction(Action.Builder().setTitle("Go").setOnClickListener {
                screenManager.push(NavigationScreen(carContext, renderer, destination, r[selected]))
            }.build())
            .build()
    }
}

/** Turn-by-turn on the car screen, driven by the same engine as the phone. */
class NavigationScreen(carContext: CarContext, private val renderer: CarMapRenderer, private val destination: Place, private var route: Route) : Screen(carContext), DefaultLifecycleObserver {
    private var engine = NavigationEngine(route)
    private var progress: NavigationEngine.Progress? = null
    private val spoken = HashSet<String>()
    private val voice = VoiceGuidance(carContext).also { it.muted = !carContext.graph.settings.current.voiceGuidance }
    private val navManager = carContext.getCarService(NavigationManager::class.java)
    private var rerouting = false
    private var rerouteRequest = 0
    private var arrived = false
    private var finished = false
    private var locationJob: Job? = null
    // The car runs its own trip, so it takes its own speed limit and lane lookups.
    private val guidance = carContext.graph.driveGuidance(lifecycleScope)
    // Speed, red-light and toll cameras: the one warning the phone's screen shares. While the
    // car has a trip its voice says it, once, and the car's map gets a banner.
    private val cameraAlerts = carContext.graph.cameraAlerts

    init {
        lifecycle.addObserver(this)
        cameraAlerts.attach(this, CameraAlertCenter.Surface.CAR, speak = { text, heard -> voice.speak(text, afterCurrent = true, onOutcome = heard) }, onBanner = ::showCameraBanner)
        // Redrawn when the limit changes and when the units setting does.
        lifecycleScope.launch {
            kotlinx.coroutines.flow.combine(guidance.speedLimitKph, carContext.graph.settings.settings) { limit, settings ->
                // The car may be running without the phone's screen ever having opened: the
                // units choice is taken from the settings here, not from what that screen set.
                com.kovamaps.android.data.store.SettingsRepository.units = settings.units
                limit
            }.collect { showLimit(it) }
        }
        // Lanes land between fixes; the template is rebuilt when they do.
        lifecycleScope.launch { guidance.lanes.collect { invalidate() } }
        navManager.setNavigationManagerCallback(object : NavigationManagerCallback {
            override fun onStopNavigation() { finishTrip() }
        })
        navManager.navigationStarted()
        renderer.route = route.coordinates
        voice.speak("Starting route to ${destination.name}")
        locationJob = lifecycleScope.launch { carContext.graph.location.updates(navigation = true).collect { onLocation(it) } }
    }

    /** The sign shows the posted number in the local sign's units, not the display units. */
    private fun showLimit(kph: Int?) {
        renderer.speedLimit = if (arrived) null else signLimit(guidance.speed, kph, renderer.usSign)
    }

    private fun onLocation(loc: Location) {
        // Arrival is terminal for the car: the screen says "Arrived" until the trip is closed
        // (by the driver, or on its own ten seconds on), and no later fix (pulling into a car
        // park off the line) moves the trip again.
        if (finished) return
        if (arrived) { renderer.position = loc.toLatLng(); return }
        val p = engine.update(
            loc.toLatLng(), loc.bearing.toDouble().takeIf { loc.hasBearing() },
            loc.accuracy.toDouble().takeIf { loc.hasAccuracy() }, loc.ageMs(),
        )
        progress = p
        renderer.traveledIndex = p.segmentIndex
        renderer.position = p.snapped
        renderer.usSign = com.kovamaps.android.data.geo.ServiceRegion.isWithinUnitedStates(loc.toLatLng())
        guidance.onFix(loc, TravelMode.DRIVE, route, p)
        // Crossing the border changes the sign's number with its shape.
        showLimit(guidance.speedLimitKph.value)
        // Arrival is spoken once, below, with the destination's name.
        if (!p.arrived) engine.announcement(p, spoken)?.let { voice.speak(it) }
        // The phone's screen may feed the same fix; the centre judges each fix once.
        if (!p.arrived) cameraAlerts.update(loc.cameraFix())
        if (p.arrived && !arrived) {
            arrived = true
            cameraAlerts.detach(this)
            // A route still being worked out is not this trip's any more, and its reply must
            // not touch the arrival: it is dropped by number as well as by `arrived`.
            rerouteRequest++
            renderer.speedLimit = null
            voice.speak("You have arrived at ${destination.name}")
            // As on iOS: "Arrived" stays up for ten seconds, then the car's trip closes by
            // itself. Left open, the host kept a navigation session (and this app its 1 Hz
            // fixes) until the driver thought to press End.
            lifecycleScope.launch { kotlinx.coroutines.delay(ARRIVED_CARD_MS); finishTrip(byDriver = false) }
        } else if (p.offRoute && !rerouting) {
            rerouting = true
            val asked = ++rerouteRequest
            lifecycleScope.launch {
                val dest = destination.coordinate ?: return@launch
                val fresh = runCatching { carContext.graph.settings.current.let { prefs -> carContext.graph.routes.compute(loc.toLatLng(), dest, TravelMode.DRIVE, alternatives = false, avoidTolls = prefs.avoidTolls, avoidHighways = prefs.avoidHighways, avoidFerries = prefs.avoidFerries) } }.getOrNull()?.firstOrNull()
                // Arrived meanwhile, or a later request has taken over: not this reply's route.
                if (arrived || asked != rerouteRequest) return@launch
                if (fresh != null) {
                    route = fresh; engine = NavigationEngine(fresh); spoken.clear(); renderer.route = fresh.coordinates
                    // What was worked out on the old route says nothing about this one: the
                    // screen shows "loading" until the next fix places the car on the new line.
                    progress = null
                    renderer.traveledIndex = 0
                    guidance.routeReplaced(fresh)
                } else {
                    // Still "rerouting" through the wait, so the next off-route fix does not ask again at once.
                    kotlinx.coroutines.delay(10_000)
                    // Arrived (or ended) during the wait: "rerouting" is no longer this request's to clear.
                    if (arrived || finished || asked != rerouteRequest) return@launch
                }
                rerouting = false
                invalidate()
            }
        }
        invalidate()
    }

    override fun onGetTemplate(): Template {
        val p = progress
        val builder = NavigationTemplate.Builder()
            .setActionStrip(ActionStrip.Builder().addAction(Action.Builder().setTitle("End").setOnClickListener { finishTrip() }.build()).build())
        if (arrived) {
            builder.setNavigationInfo(androidx.car.app.navigation.model.MessageInfo.Builder("Arrived").setText(destination.name).build())
        } else if (rerouting || p == null) {
            builder.setNavigationInfo(RoutingInfo.Builder().setLoading(true).build())
        } else {
            val next = p.nextStep ?: p.currentStep
            if (p.nextStep == null) {
                // Past the last turn: the destination, not the turn already made.
                val arrive = Step.Builder("Arrive at ${destination.name}").setManeuver(Maneuver.Builder(Maneuver.TYPE_DESTINATION).setIcon(maneuverIcon(null)).build()).build()
                builder.setNavigationInfo(RoutingInfo.Builder().setCurrentStep(arrive, distance(p.remainingMeters)).build())
            } else if (next != null) {
                val step = Step.Builder(next.instruction).setManeuver(Maneuver.Builder(maneuverType(next.maneuver)).setIcon(maneuverIcon(next.maneuver)).build())
                // Lanes belong to the next maneuver only; the host requires the picture with them.
                val lanes = guidance.lanes.value?.takeIf { it.isFor(route, p.nextStep) }?.lanes.orEmpty()
                if (lanes.isNotEmpty()) {
                    lanes.forEach { lane ->
                        val built = androidx.car.app.navigation.model.Lane.Builder()
                        // Only the markings that take the route through this turn are recommended.
                        lane.indications.forEach { built.addDirection(androidx.car.app.navigation.model.LaneDirection.create(CarLanes.shape(it), lane.isRecommended && (lane.serving.isEmpty() || it in lane.serving))) }
                        step.addLane(built.build())
                    }
                    step.setLanesImage(CarIcon.Builder(IconCompat.createWithBitmap(CarLanes.image(lanes))).build())
                }
                builder.setNavigationInfo(RoutingInfo.Builder().setCurrentStep(step.build(), distance(p.distanceToNextManeuverMeters)).build())
            }
            builder.setDestinationTravelEstimate(
                TravelEstimate.Builder(distance(p.remainingMeters), androidx.car.app.model.DateTimeWithZone.create(ZonedDateTime.now().plusSeconds(p.remainingSeconds)))
                    .setRemainingTimeSeconds(p.remainingSeconds).build(),
            )
        }
        return builder.build()
    }

    private fun distance(m: Double): Distance = if (Format.usesMetric()) {
        if (m < 1_000) Distance.create(Math.round(m / 10.0) * 10.0, Distance.UNIT_METERS) else Distance.create(m / 1_000, Distance.UNIT_KILOMETERS_P1)
    } else {
        val ft = m * 3.28084
        if (ft < 1_000) Distance.create(Math.round(ft / 10.0) * 10.0, Distance.UNIT_FEET) else Distance.create(m / 1_609.344, Distance.UNIT_MILES_P1)
    }

    private fun maneuverType(m: String?): Int = when {
        m == null -> Maneuver.TYPE_STRAIGHT
        m.contains("UTURN") -> if (m.contains("RIGHT")) Maneuver.TYPE_U_TURN_RIGHT else Maneuver.TYPE_U_TURN_LEFT
        m.contains("SHARP_LEFT") -> Maneuver.TYPE_TURN_SHARP_LEFT
        m.contains("SHARP_RIGHT") -> Maneuver.TYPE_TURN_SHARP_RIGHT
        m.contains("SLIGHT_LEFT") -> Maneuver.TYPE_TURN_SLIGHT_LEFT
        m.contains("SLIGHT_RIGHT") -> Maneuver.TYPE_TURN_SLIGHT_RIGHT
        m.contains("RAMP_LEFT") -> Maneuver.TYPE_ON_RAMP_NORMAL_LEFT
        m.contains("RAMP_RIGHT") -> Maneuver.TYPE_ON_RAMP_NORMAL_RIGHT
        m.contains("FORK_LEFT") -> Maneuver.TYPE_FORK_LEFT
        m.contains("FORK_RIGHT") -> Maneuver.TYPE_FORK_RIGHT
        m.contains("MERGE") -> Maneuver.TYPE_MERGE_SIDE_UNSPECIFIED
        m.contains("ROUNDABOUT") -> Maneuver.TYPE_ROUNDABOUT_ENTER_CCW
        m.contains("LEFT") -> Maneuver.TYPE_TURN_NORMAL_LEFT
        m.contains("RIGHT") -> Maneuver.TYPE_TURN_NORMAL_RIGHT
        m == "DEPART" -> Maneuver.TYPE_DEPART
        else -> Maneuver.TYPE_STRAIGHT
    }

    private fun maneuverIcon(m: String?): CarIcon {
        val res = when {
            m == null -> R.drawable.ic_turn_straight
            m.contains("UTURN") -> R.drawable.ic_turn_uturn
            m.contains("LEFT") -> R.drawable.ic_turn_left
            m.contains("RIGHT") -> R.drawable.ic_turn_right
            else -> R.drawable.ic_turn_straight
        }
        return CarIcon.Builder(IconCompat.createWithResource(carContext, res)).build()
    }

    /**
     * "Toll Camera ahead · 0.2 mi" over the car's map, and "Passing toll camera" with the toll's
     * name once the car is in the zone. Each is gone by itself after a few seconds: a glance,
     * not a dialog to dismiss at 60 mph. Hosts older than the alert API get a toast.
     */
    private fun showCameraBanner(alert: SpeedCameraAlert) {
        if (finished || arrived) return
        val (title, subtitle) = cameraBanner(alert, usesMiles = !Format.usesMetric())
        val inZone = alert.level == SpeedCameraAlert.Level.IN_ZONE
        val shown = carContext.carAppApiLevel >= 5 && runCatching {
            val manager = carContext.getCarService(AppManager::class.java)
            // The zone's banner takes the approach banner's place if that is still up.
            runCatching { manager.dismissAlert(if (inZone) CAMERA_ALERT_ID else CAMERA_ZONE_ALERT_ID) }
            manager.showAlert(
                androidx.car.app.model.Alert.Builder(if (inZone) CAMERA_ZONE_ALERT_ID else CAMERA_ALERT_ID, androidx.car.app.model.CarText.create(title), CAMERA_BANNER_MS)
                    .setSubtitle(androidx.car.app.model.CarText.create(subtitle))
                    .setIcon(CarIcon.ALERT)
                    .build(),
            )
        }.isSuccess
        if (!shown) runCatching { CarToast.makeText(carContext, "$title · $subtitle", CarToast.LENGTH_LONG).show() }
    }

    internal val cameraAlertsForTesting get() = cameraAlerts

    /** Closes the car's trip, once: End, the host stopping navigation, and the arrival timer can all ask. */
    private fun finishTrip(byDriver: Boolean = true) {
        if (finished) return
        finished = true
        rerouteRequest++
        locationJob?.cancel(); locationJob = null
        guidance.end()
        cameraAlerts.detach(this)
        renderer.speedLimit = null
        runCatching { navManager.navigationEnded() }
        voice.shutdown()
        renderer.route = emptyList()
        // Arriving is not news ten seconds after the card said so.
        if (byDriver) CarToast.makeText(carContext, "Trip ended", CarToast.LENGTH_SHORT).show()
        screenManager.popToRoot()
    }

    internal val finishedForTesting get() = finished
    internal fun locationForTesting(location: Location) = onLocation(location)

    override fun onDestroy(owner: LifecycleOwner) {
        locationJob?.cancel(); locationJob = null
        guidance.end()
        cameraAlerts.detach(this)
        renderer.speedLimit = null
        if (!finished) runCatching { navManager.navigationEnded() }
        finished = true
        voice.shutdown()
    }

    companion object {
        /** How long "Arrived" stays on the car screen before the trip closes itself. */
        const val ARRIVED_CARD_MS = 10_000L
        private const val CAMERA_ALERT_ID = 1
        private const val CAMERA_ZONE_ALERT_ID = 2
        const val CAMERA_BANNER_MS = 6_000L
    }
}

/**
 * The car banner's two lines. Coming up: what it is ("Toll Camera ahead"), then how far and
 * (never for a toll) its limit. In the zone: "Passing toll camera", then the toll's name or
 * "Billed by tag or plate"; for a speed camera "Now" and its limit.
 */
internal fun cameraBanner(alert: SpeedCameraAlert, usesMiles: Boolean): Pair<String, String> =
    alert.title to alert.carSubtitle(usesMiles)

/**
 * What the car's speed limit sign shows: the posted number in the units the local sign uses
 * (miles an hour on the US rectangle, kilometres an hour in the ring), whatever the display
 * units. A sign carries no unit, so a number converted to the rider's units would read as the
 * posted one. Null when there is no limit to show or the feature is switched off.
 */
internal fun signLimit(speed: com.kovamaps.android.data.speed.SpeedLimitService, kph: Int?, usSign: Boolean): Pair<Int, String>? =
    speed.display(usesMiles = usSign, kph)
