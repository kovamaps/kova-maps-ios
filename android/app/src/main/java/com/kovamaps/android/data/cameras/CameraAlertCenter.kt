package com.kovamaps.android.data.cameras

import com.kovamaps.android.data.geo.Geo
import com.kovamaps.android.data.model.LatLng
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Where the cameras come from, as the alert centre needs it. */
interface CameraSource {
    val cameras: StateFlow<List<SpeedCamera>>
    fun refresh(around: LatLng)
}

/**
 * The one camera warning, shared by the phone's screen and the car's.
 *
 * The phone and Android Auto each run their own trip, with their own voice. Both feed this
 * every fix; it judges each fix once and speaks each camera once, through one of them: the
 * car's voice while a car trip is running, otherwise the phone's. So the two running together
 * never say "Toll Camera ahead" twice, and a trip started from the car with the phone in a
 * pocket still gets its warnings.
 *
 * A warning waits its turn behind the turn being spoken, and whatever is said next can sweep
 * the queue before it is reached. So the voice reports back: a warning swept away unheard is
 * said again at the next fix (a few times at most), and one that never got said before the
 * camera was passed is not held to have been announced.
 *
 * A toll is known by where it is, not only by its id: the lanes of one gantry are merged under
 * one of their ids, and which one can change when another area's lanes arrive. Main thread only.
 */
class CameraAlertCenter(
    private val cameras: CameraSource,
    /** The driver's own setting. Off: nothing is fetched, shown or said. */
    private val enabled: () -> Boolean = { true },
    private val now: () -> Long = System::currentTimeMillis,
    /** The units the distance is spoken in. */
    private val usesMiles: () -> Boolean = { true },
) {
    enum class Surface { PHONE, CAR }

    private class Listener(val surface: Surface, val speak: (String, (Boolean) -> Unit) -> Unit, val onBanner: (SpeedCameraAlert) -> Unit)

    private val _current = MutableStateFlow<SpeedCameraAlert?>(null)

    /** What to show right now, if anything. */
    val current: StateFlow<SpeedCameraAlert?> = _current.asStateFlow()

    private val listeners = LinkedHashMap<Any, Listener>()
    /** When each camera was last announced. A warning that drops out at a bend and comes back is not said again. */
    private val announced = HashMap<String, Long>()
    private val overLimitAnnounced = HashSet<String>()
    /** Cameras whose zone banner has gone up since they were announced. */
    private val zoneShown = HashSet<String>()
    /** Cameras whose warning was swept from the voice's queue unheard: said again at their next fix. */
    private val unsaid = HashSet<String>()
    /** How many times each camera's warning has been handed to a voice since it was announced. */
    private val attempts = HashMap<String, Int>()
    /** Cameras the voice was asked for [MAX_ATTEMPTS] times and never said: left alone while they are up, then forgotten. */
    private val gaveUp = HashSet<String>()
    /** Each announced toll as it was when announced, by the id it was announced under. */
    private val announcedTolls = HashMap<String, SpeedCamera>()
    /** Bumped by [clear]: a voice reporting on a trip that is over is not listened to. */
    private var generation = 0
    private var lastFixMs: Long? = null

    /**
     * A trip surface joins for the length of its driving trip. [speak] is that surface's voice:
     * it is given the words and a callback it must call, on the main thread, with whether the
     * words were heard (true once they start, or when the voice is muted and nothing is owed)
     * or swept from its queue before a word of them (false).
     *
     * [onBanner] is called on every surface when a camera first comes up and again when the car
     * enters its zone, so the car can put up its own banner for each.
     */
    fun attach(owner: Any, surface: Surface, speak: (String, (Boolean) -> Unit) -> Unit, onBanner: (SpeedCameraAlert) -> Unit = {}) {
        listeners[owner] = Listener(surface, speak, onBanner)
    }

    /** The surface's trip is over. With no trip left anywhere, the warning comes down. */
    fun detach(owner: Any) {
        if (listeners.remove(owner) != null && listeners.isEmpty()) clear()
    }

    /** Fetches the area's cameras and re-judges the warning for this fix. The same fix from both screens is judged once. */
    fun update(fix: SpeedCameraAlertEvaluator.Fix) {
        if (!enabled()) return clear()
        cameras.refresh(fix.coordinate)
        if (lastFixMs == fix.timeMs) return
        lastFixMs = fix.timeMs

        val published = cameras.cameras.value
        val alert = SpeedCameraAlertEvaluator.evaluate(fix, published)
        _current.value = alert
        val id = alert?.camera?.let { identity(it, published) }
        // A camera gone from the warning with its words still unheard was never announced: it
        // is news again the next time it comes up. So is one the voice gave up on.
        (unsaid + gaveUp).filter { it != id }.forEach(::forget)
        if (alert == null || id == null) return
        val time = now()
        val last = announced[id]
        val inZone = alert.level == SpeedCameraAlert.Level.IN_ZONE
        if (last == null || time - last >= REANNOUNCE_AFTER_MS || time < last) {
            announced[id] = time
            overLimitAnnounced.remove(id)
            unsaid.remove(id)
            attempts.remove(id)
            gaveUp.remove(id)
            if (alert.camera.type.isToll) announcedTolls[id] = alert.camera
            // A first fix already inside the zone gets the zone's banner, once.
            if (inZone) zoneShown.add(id) else zoneShown.remove(id)
            say(alert, id)
            listeners.values.toList().forEach { it.onBanner(alert) }
            return
        }
        if (unsaid.remove(id)) say(alert, id)
        // The approach banner told the car what is coming; this one says it is here, with the
        // toll's name or how it bills.
        if (inZone && zoneShown.add(id)) listeners.values.toList().forEach { it.onBanner(alert) }
        if (inZone && alert.isOverLimit && overLimitAnnounced.add(id)) speaker()?.speak?.invoke("You're over the limit") {}
    }

    /** Hands the warning to the voice, and hears back whether it was said. */
    private fun say(alert: SpeedCameraAlert, id: String) {
        val voice = speaker() ?: return
        val attempt = (attempts[id] ?: 0) + 1
        attempts[id] = attempt
        val asked = generation
        voice.speak(alert.spokenWarning(usesMiles())) { heard ->
            // A voice that keeps losing it (or cannot speak at all) is not asked for ever: after
            // the last try the camera is left alone while it is up, and is news again after that.
            if (!heard && asked == generation && id in announced) (if (attempt < MAX_ATTEMPTS) unsaid else gaveUp) += id
        }
    }

    /**
     * The id a camera's warning is kept under. A toll announced under one lane's id is still
     * that toll when the lanes are merged under another: the announced id is no longer
     * published, and this is the toll that took it in. That is the first, in the order the
     * lanes are merged in, of the published tolls of its kind within a gantry's width of where
     * it was announced. Any other toll nearby is a toll of its own, with its own warning.
     */
    private fun identity(camera: SpeedCamera, published: List<SpeedCamera>): String {
        if (!camera.type.isToll || camera.id in announced) return camera.id
        return announcedTolls.entries.firstOrNull { (id, known) ->
            known.type == camera.type && published.none { it.id == id } && absorber(known, published)?.id == camera.id
        }?.key ?: camera.id
    }

    /** The published toll an announced one was merged into, if any. */
    private fun absorber(known: SpeedCamera, published: List<SpeedCamera>): SpeedCamera? =
        published
            .filter { it.type == known.type && Geo.distance(it.coordinate, known.coordinate) <= SpeedCameraService.TOLL_MERGE_METERS }
            .minWithOrNull(SpeedCameraService.STABLE_ORDER)
            // The merge keeps the first lane in that order, so only a toll ahead of the announced
            // one could have taken it in. One behind it that turns up after the announced one's
            // area was dropped is a toll of its own.
            ?.takeIf { SpeedCameraService.STABLE_ORDER.compare(it, known) < 0 }

    /** The camera was never heard: nothing is held against saying it the next time it comes up. */
    private fun forget(id: String) {
        unsaid -= id; gaveUp -= id; announced -= id; attempts -= id; announcedTolls -= id
    }

    /** End of every trip, or the setting switched off. */
    fun clear() {
        generation++
        _current.value = null
        announced.clear()
        overLimitAnnounced.clear()
        zoneShown.clear()
        unsaid.clear()
        attempts.clear()
        gaveUp.clear()
        announcedTolls.clear()
        lastFixMs = null
    }

    /** The car's voice when the car has a trip (the driver is listening to the car), else the phone's. */
    private fun speaker(): Listener? =
        listeners.values.firstOrNull { it.surface == Surface.CAR } ?: listeners.values.firstOrNull()

    companion object {
        /** Long enough that one pass of a gantry is one warning, short enough that the drive home is warned again. */
        const val REANNOUNCE_AFTER_MS = 10 * 60_000L
        /** How many times one warning is handed to a voice that keeps dropping it. */
        const val MAX_ATTEMPTS = 3
    }
}
