package com.kovamaps.android.data.cameras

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
 * pocket still gets its warnings. Main thread only.
 */
class CameraAlertCenter(
    private val cameras: CameraSource,
    /** The driver's own setting. Off: nothing is fetched, shown or said. */
    private val enabled: () -> Boolean = { true },
    private val now: () -> Long = System::currentTimeMillis,
) {
    enum class Surface { PHONE, CAR }

    private class Listener(val surface: Surface, val speak: (String) -> Unit, val onNewAlert: (SpeedCameraAlert) -> Unit)

    private val _current = MutableStateFlow<SpeedCameraAlert?>(null)

    /** What to show right now, if anything. */
    val current: StateFlow<SpeedCameraAlert?> = _current.asStateFlow()

    private val listeners = LinkedHashMap<Any, Listener>()
    /** When each camera was last announced. A warning that drops out at a bend and comes back is not said again. */
    private val announced = HashMap<String, Long>()
    private val overLimitAnnounced = HashSet<String>()
    private var lastFixMs: Long? = null

    /**
     * A trip surface joins for the length of its driving trip. [speak] is that surface's voice;
     * [onNewAlert] is called once when a camera first comes up, on every surface, so the car can
     * put up its own banner.
     */
    fun attach(owner: Any, surface: Surface, speak: (String) -> Unit, onNewAlert: (SpeedCameraAlert) -> Unit = {}) {
        listeners[owner] = Listener(surface, speak, onNewAlert)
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

        val alert = SpeedCameraAlertEvaluator.evaluate(fix, cameras.cameras.value)
        _current.value = alert
        alert ?: return
        val id = alert.camera.id
        val time = now()
        val last = announced[id]
        if (last == null || time - last >= REANNOUNCE_AFTER_MS || time < last) {
            announced[id] = time
            overLimitAnnounced.remove(id)
            speaker()?.speak?.invoke(alert.spokenWarning)
            listeners.values.toList().forEach { it.onNewAlert(alert) }
        } else if (alert.level == SpeedCameraAlert.Level.IN_ZONE && alert.isOverLimit && overLimitAnnounced.add(id)) {
            speaker()?.speak?.invoke("You're over the limit")
        }
    }

    /** End of every trip, or the setting switched off. */
    fun clear() {
        _current.value = null
        announced.clear()
        overLimitAnnounced.clear()
        lastFixMs = null
    }

    /** The car's voice when the car has a trip (the driver is listening to the car), else the phone's. */
    private fun speaker(): Listener? =
        listeners.values.firstOrNull { it.surface == Surface.CAR } ?: listeners.values.firstOrNull()

    companion object {
        /** Long enough that one pass of a gantry is one warning, short enough that the drive home is warned again. */
        const val REANNOUNCE_AFTER_MS = 10 * 60_000L
    }
}
